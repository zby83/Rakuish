unit module Rakuish::Snapshot;

# Rakuish::Snapshot —— 会话快照的判定 / 捕获 / 落盘（0.84.0 / ADR-0022）。
#
# 为什么能做这件事：Rakuish 刻意把 REPL 的 `my` 变量收进一个哈希
# （`%!state<$x>`），每格再用 `my $x := %STATE<$x>` 别名注入。于是
# **可快照的边界本来就已经存在** —— 不是「给 Raku 做镜像」，而是
# 「把已有的两个容器（%STATE 与 @decls）写出去」。
#
# 边界（ADR-0022 §2，实测得出）：
#   · 纯值（Bool / Int / Num / Rat / Str / DateTime / Date / IO::Path /
#     Version / Array / List / Hash）→ 存**自描述的数据**（`kind=data`），
#     恢复时按白名单构造，绝不 `EVAL` 快照文本（ADR-0022 §12）；
#     用户类实例不在白名单里 —— 要跨会话就注册 freeze/thaw（§11）；
#   · 资源（连接 / 句柄 / 进程 / 锁）→ **标记失效**，不存 `.raku`。
#     它们能「恢复成功」但语义是全新的（`DB::SQLite.new(...)` 重连空库），
#     比起崩溃，静默的错误状态更难查；
#   · 闭包 / Code → 标记失效（`.raku` 只能给出 `<anon>` 之类，无反序列化）；
#   · 超大值 → 标记失效（避免每格写一个几十 MB 的 JSON）；
#   · 注册过 freeze/thaw 的类型 → 存 freeze 产出的 JSON 数据，恢复时用
#     thaw 重建（资源类可以借此救回，ADR-0022 §11）。
#
# 本模块**不碰 REPL 状态**：只吃 Hash / List，产出 Hash。副作用只有落盘。

use JSON::Fast;
use NativeCall;        # T2：Windows 原子替换（MoveFileExW），非 Windows 分支永不调用
use Rakuish::Sys::FS;  # mtime-instant：Windows 上 .modified 的伪 Instant 兜底

# 资源类类型名的前缀。用类型名而不是 `~~ 类型` 逐个列举，是因为
# 可选依赖（DB::SQLite / DuckDB）在没装时不能出现在 `~~` 里，
# 而字符串匹配对「装了但没 require」的情况同样成立。
# 不用 regex：`Proc::Async` 里的 `::` 在 regex 里是语法（`:: not yet implemented`），
# 转义又容易漏。前缀 + 精确匹配更好读，也更好加条目。
my constant RESOURCE-PREFIX = <
    Proc IO::Handle IO::Socket IO::Pipe IO::CatHandle
    Supply Channel Promise Lock Semaphore Thread Tap
    DB:: DBIish:: DuckDB Rakuish::Data::Engine
>;

# `.raku` 里出现这些就说明它不是一个可重建的构造表达式。
my constant OPAQUE-MARKERS = <
    '<object>' '<anon>' '(closed)' '<closed>'
>;

sub resource-type(Str $t --> Bool) {
    RESOURCE-PREFIX.first({ $t eq $_ || $t.starts-with($_) }).defined;
}

sub opaque-repr(Str $r --> Bool) {
    OPAQUE-MARKERS.first({ $r.contains($_) }).defined;
}

# 单值上限：超过就当失效。REPL 里真的会有 50MB 的数组，
# 每格把它 `.raku` 一遍再写盘，手感会直接烂掉。
#
# 0.87.0：默认值仍是 1e6，但**可配置**（`RAKUISH_SNAPSHOT_MAX`）。
# 理由：上限是「手感 vs 能救回多少」的取舍，不同人差很多 ——
# 有人整天摆弄几十万元素的数组，1e6 字符全判失效等于快照没意义；
# 也有人希望快照永远别超过几 KB。硬编码一个数字就是把我的取舍
# 当成所有人的。
our constant DEFAULT-MAX-VALUE-CHARS = 1_000_000;

# 运行时上限。`0` / `off` / `none` / `unlimited` = 不限制。
# 非法值（负数、非数字）**回落到默认**而不是当成 0 —— 「写错了」不该
# 变成「关掉保护」，那是最糟的失败方向。
our sub max-value-chars(--> Int) {
    my Str $raw = (%*ENV<RAKUISH_SNAPSHOT_MAX> // '').Str.trim.lc;
    return DEFAULT-MAX-VALUE-CHARS unless $raw.chars;
    return 0 if $raw (elem) <0 off none unlimited no-limit>;
    my $n = try { $raw.Int };
    return DEFAULT-MAX-VALUE-CHARS unless $n.defined && $n >= 0;
    $n;
}

# 单值上限挡不住「很多个都接近上限的变量」：每个成功格都会对全部变量
# `.raku` + `to-json` + 落盘，几十个大值就能把每格推到上百 MB（审查 P1）。
# 这里给**整份快照**一个总预算：超出的变量标成 invalid（恢复时跳过），
# 单格成本因此有上界。语义同单值上限：0 = 不限制，非法值回落默认。
our constant DEFAULT-MAX-TOTAL-CHARS = 4_000_000;

our sub max-total-chars(--> Int) {
    my Str $raw = (%*ENV<RAKUISH_SNAPSHOT_TOTAL_MAX> // '').Str.trim.lc;
    return DEFAULT-MAX-TOTAL-CHARS unless $raw.chars;
    return 0 if $raw (elem) <0 off none unlimited no-limit>;
    my $n = try { $raw.Int };
    return DEFAULT-MAX-TOTAL-CHARS unless $n.defined && $n >= 0;
    $n;
}

# 变量条数上限（T3）。体积上限挡不住「几千个很小的变量」：每个变量都要
# 参与每格的别名 / 判定 / 增量写，条数本身就是成本。超限时**不淘汰已有
# 变量**（ADR-0080 §3 已排除 LRU），而是按名字序保留前 N 个、其余标失效
# 并让调用方提示用户。0 / off / none / unlimited = 不限制；非法值回落默认。
our constant DEFAULT-MAX-VARS = 2000;

our sub max-vars(--> Int) {
    my Str $raw = (%*ENV<RAKUISH_SNAPSHOT_MAX_VARS> // '').Str.trim.lc;
    return DEFAULT-MAX-VARS unless $raw.chars;
    return 0 if $raw (elem) <0 off none unlimited no-limit>;
    my $n = try { $raw.Int };
    return DEFAULT-MAX-VARS unless $n.defined && $n >= 0;
    $n;
}

# ── 用户自定义 freeze / thaw（ADR-0022 §11）──────────────────────
#
# 资源（连接 / 句柄）不能靠 `.raku` 重建，但**可以**由用户告诉快照
# 「怎么把它的身份写成数据、怎么从数据重建」。这就是 Storable 的
# `STORABLE_freeze` / `STORABLE_thaw` 的等价物：
#
#   Rakuish::Snapshot.register('DB::SQLite',
#       freeze => -> $db { %( file => $db.filename ) },
#       thaw   => -> %d { DB::SQLite.new(filename => %d<file>) },
#   );
#
# 约定：freeze 的返回值必须能被 JSON 序列化（Hash / Array / 标量），
# 因为它会原样进快照文件。注册后该类型的实例不再走 `.raku` 分支。
our %FREEZE;
our %THAW;

our sub register(Str $type, :&freeze!, :&thaw! --> Nil) {
    %FREEZE{$type} = &freeze;
    %THAW{$type}   = &thaw;
    Nil
}

our sub unregister(Str $type --> Nil) {
    %FREEZE{$type}:delete;
    %THAW{$type}:delete;
    Nil
}

# 已注册 thaw 的类型名（按字典序），方便 `repl` / 文档展示。
our sub registered(--> List) { %THAW.keys.sort.List }

our sub thawable(Str $type --> Bool) { %THAW{$type}:exists }

# 用注册的 thaw 重建。调用方负责先 from-json。
our sub thaw(Str $type, $data) {
    my &t = %THAW{$type};
    t($data)
}

# 快照格式版本：结构性变更（字段增删/语义变化）才 +1。
# 2 = 增量格式：底稿之外还有一份 `.jsonl` 增量日志（见 delta-path / save-delta）。
# 3 = `data` 从 JSON 字符串改成**内嵌结构** `%( 'v' => 编码结果 )`：
#     恢复时省掉每个值的第二次 `from-json`（ADR-0022 §12）。
#     仍兼容读 v1 / v2（v2 的 `data` 是字符串，restore 时按 Str 分支解析）。
our sub snapshot-version(--> Int) { 3 }

# 1.37.0 / P0：把快照契约显式化（schema 标识 + 类型白名单 + 丢失规则）。
# 这是“可重放会话子集”，不是 Rakudo 运行时堆镜像：声明源码重放，纯值按
# 白名单解码（绝不 EVAL 快照文本），外部资源/闭包/自定义对象走 freeze/thaw
# 或显式报告为 lost（恢复成 Any）。
our sub schema-id(--> Str) { 'rakuish-snapshot/3' }

our sub contract(--> Hash) {
    %(
        schema         => schema-id(),
        version        => snapshot-version(),
        'decls-policy' => '顶层声明源码重放（my/our/sub/class/use）',
        'value-policy' => '白名单解码构造，不 EVAL 快照文本',
        'value-types'  => <Nil Bool Int Num Rat Str DateTime Date IO::Path Version Array List Hash>.List,
        'freeze-thaw'  => 'register(type, freeze => ..., thaw => ...)；临时未注册的进 pending，rc 后可 thaw-pending',
        degraded       => '未注册自定义对象 / 闭包 / 资源句柄 / 超限值 → 恢复为 Any 并记入 lost-reasons',
        'side-effects' => '恢复只重放声明与纯值；不自动重放用户格（避免重复副作用）；rc 由前端重新执行',
    );
}

# 增量日志多久折叠回底稿一次。数字越小文件越干净、每格写盘越频繁；
# 0 / 非法值回落到默认（与其它上限同一条「写错不能变成关掉保护」）。
our constant DEFAULT-COMPACT-EVERY = 64;

our sub compact-every(--> Int) {
    my Str $raw = (%*ENV<RAKUISH_SNAPSHOT_COMPACT_EVERY> // '').Str.trim;
    return DEFAULT-COMPACT-EVERY unless $raw.chars;
    my $n = try { $raw.Int };
    ($n.defined && $n > 0) ?? $n !! DEFAULT-COMPACT-EVERY;
}

# 增量日志路径：`session-xxx.json` → `session-xxx.json.jsonl`。
# 用独立文件而不是改写底稿，是为了让每格只追加一行、不重写整份 JSON。
our sub delta-path(IO::Path $path --> IO::Path) {
    $path.parent.add($path.basename ~ '.jsonl');
}

# ── 数据格式：白名单编码（ADR-0022 §12）─────────────────────────
#
# 值不再以 `.raku` 文本保存、恢复时 `EVAL` —— 那等于让快照文件拥有执行
# 代码的能力。这里改成**自描述的数据**：只认白名单里的类型，恢复时用
# 构造器重建，绝不求值。
#
# 编码规则（JSON 原生 + `@t` / `@v` 标签）：
#   Bool / Int / Str        → JSON 原生标量
#   Num                     → @t=Num，@v 是 `.Str`（Inf / NaN 也能过）
#   Rat                     → @t=Rat，@v 是 "分子/分母"
#   DateTime / Date         → @t=类型名，@v 是 ISO 文本
#   IO::Path / Version      → @t=类型名，@v 是 `.Str`
#   Array                   → JSON 数组（元素递归编码）
#   List                    → @t=List，@v 是数组
#   Hash（全 Str 键、无 @t）→ JSON 对象
#   Hash（含 @t 键）        → @t=Hash，@v 是 [键, 值] 对偶列表
#   未定义值                → @t=Any
# 其它类型 / 循环引用 / 嵌套过深 → 抛异常，由 classify 标成 invalid。
my constant MAX-DEPTH = 100;

my sub encode-value($v, Int $depth, %seen) {
    die "嵌套过深（>{MAX-DEPTH} 层）" if $depth > MAX-DEPTH;
    return %( '@t' => 'Any' ) unless $v.defined;

    # Bool 先判：它是独立类型，且 JSON 有原生布尔。
    return $v.Bool if $v ~~ Bool;
    return $v.Int  if $v ~~ Int;
    if $v ~~ Num { return %( '@t' => 'Num', '@v' => $v.Str ) }
    if $v ~~ Rat {
        return %( '@t' => 'Rat', '@v' => "{$v.numerator}/{$v.denominator}" );
    }
    return $v.Str if $v ~~ Str;

    if $v ~~ DateTime { return %( '@t' => 'DateTime', '@v' => $v.Str ) }
    if $v ~~ Date     { return %( '@t' => 'Date', '@v' => $v.Str ) }
    if $v ~~ IO::Path { return %( '@t' => 'IO::Path', '@v' => $v.Str ) }
    if $v ~~ Version  { return %( '@t' => 'Version', '@v' => $v.Str ) }

    my Str $type = $v.WHAT.^name;
    my Bool $container = ($v ~~ Array) || ($v ~~ List) || ($v ~~ Hash);
    my Str $id = $container ?? (~$v.WHICH) !! '';
    if $container {
        die "循环引用（{$type}）" if %seen{$id};
        %seen{$id} = True;
    }

    my $out;
    if $v ~~ Array {
        $out = [ $v.map({ encode-value($_, $depth + 1, %seen) }).List ];
    }
    elsif $v ~~ List {
        $out = %( '@t' => 'List',
                  '@v' => [ $v.map({ encode-value($_, $depth + 1, %seen) }).List ] );
    }
    elsif $v ~~ Hash {
        my @keys = $v.keys.map({ $_.Str });
        if !@keys.elems || !@keys.first({ $_ eq '@t' }) {
            my %h;
            for $v.kv -> $k, $val {
                %h{$k.Str} = encode-value($val, $depth + 1, %seen);
            }
            $out = %h;
        }
        else {
            # 键里出现 `@t` 会和标签撞名，改用显式对偶列表。
            $out = %( '@t' => 'Hash',
                      '@v' => [ @keys.sort.map({
                    [ $_, encode-value($v{$_}, $depth + 1, %seen) ]
                }).List ] );
        }
    }
    else {
        die "类型 {$type} 不在快照白名单（可用 freeze/thaw 注册）";
    }
    %seen{$id}:delete if $container;
    $out;
}

# 把 encode-value 的产物还原成值。只做构造，不做求值。
# 未知标签 / 坏数据抛异常，由调用方决定是否记入失败列表。
our sub decode($node) {
    if $node ~~ Hash {
        if $node{'@t'}:exists {
            my Str $t = ($node{'@t'} // '').Str;
            my $v = $node{'@v'};
            return Any      if $t eq 'Any';
            return ($v // '0').Str.Num if $t eq 'Num';
            if $t eq 'Rat' {
                my ($n, $d) = ($v // '0/1').Str.split('/');
                my Int $dn = (($d // '1').Str.Int) || 1;
                return Rat.new((($n // '0').Str.Int), $dn);
            }
            return DateTime.new(($v // '').Str) if $t eq 'DateTime';
            return Date.new(($v // '').Str)     if $t eq 'Date';
            return ($v // '').Str.IO            if $t eq 'IO::Path';
            return Version.new(($v // '').Str)  if $t eq 'Version';
            return ($v // []).List.map({ decode($_) }).List if $t eq 'List';
            if $t eq 'Hash' {
                my %h;
                for ($v // []).List -> $pair {
                    my $k = decode($pair[0]);
                    %h{$k.Str} = decode($pair[1]);
                }
                return %h;
            }
            die "快照里有未知类型标签 {$t}";
        }
        my %h;
        for $node.kv -> $k, $val { %h{$k} = decode($val) }
        return %h;
    }
    return $node.map({ decode($_) }).Array if $node ~~ Array;
    $node;
}

# 估算编码结果序列化成 JSON 后的字符数（总预算用）。v3 的 `data` 已是
# 结构而不是字符串，不能再 `.chars`；这里递归累加，避免为了计数又做一次
# `to-json`（那正是 v3 想省掉的开销）。只是估算，不要求与实际 JSON 字节级相等。
my sub data-chars($node --> Int) {
    if $node ~~ Str {
        # 引号 + 可能的转义，粗略按 +2 计。
        return $node.chars + 2;
    }
    if $node ~~ Bool {
        return $node ?? 4 !! 5;
    }
    if $node ~~ Numeric {
        return $node.Str.chars;
    }
    return 4 unless $node.defined;      # null
    if $node ~~ Hash {
        my Int $n = 2;                  # { }
        for $node.kv -> $k, $v {
            $n += $k.Str.chars + 2 + 1 + data-chars($v) + 1;   # "key":v,
        }
        return $n;
    }
    if $node ~~ Positional {
        my Int $n = 2;                  # [ ]
        for $node.list -> $v { $n += data-chars($v) + 1 }
        return $n;
    }
    $node.Str.chars;
}

# 判定一个值能不能进快照。
# 返回 %( kind => 'nil' | 'data' | 'value' | 'frozen' | 'invalid',
#        raku => Str, data => Str|Hash, type => Str, reason => Str )
# `data` 的形态随 kind 不同：frozen 是 freeze 产物的 JSON 字符串；
# data（v3 起）是 `%( 'v' => 编码结果 )` 的内嵌结构。
# `:max` 是单值字符上限，0 = 不限制（由 capture 统一传，classify 本身不读环境）。
# `:with-raku` 保留旧的 `.raku` 文本形态（store 的载荷仍是 `.raku`），
# 快照走默认的数据形态。
our sub classify($v, Int :$max = DEFAULT-MAX-VALUE-CHARS,
                 Bool :$with-raku = False --> Hash) {
    return %( kind => 'nil', raku => 'Any', type => 'Any', reason => '' )
        unless $v.defined;

    my Str $type = $v.WHAT.^name;

    # 闭包先判：Sub / Method / Block 都是 Code。
    if $v ~~ Code {
        return %( kind => 'invalid', raku => '', type => $type,
                 reason => 'closure（代码对象无法反序列化）' );
    }
    # 用户注册的 freeze 优先于资源判定：资源正是最需要它的一类
    # （连接不能靠 `.raku` 重建，但用户知道怎么从数据重连）。ADR-0022 §11。
    if %FREEZE{$type}:exists {
        my %f;
        {
            CATCH { default {
                    %f = %( kind => 'invalid', raku => '', type => $type,
                            reason => "freeze 失败：{.message}" );
                } }
            my Str $json = to-json(%FREEZE{$type}($v), :!pretty);
            if $max > 0 && $json.chars > $max {
                %f = %( kind => 'invalid', raku => '', type => $type,
                        reason => "值过大（{ $json.chars } 字符 > {$max}）" );
            }
            else {
                %f = %( kind => 'frozen', raku => '', type => $type,
                        data => $json, reason => '' );
            }
        }
        return %f;
    }
    if resource-type($type) {
        return %( kind => 'invalid', raku => '', type => $type,
                 reason => 'resource（连接/句柄/进程/锁，重建出来的是新对象）' );
    }

    # store 的载荷仍是 `.raku`（它的文件格式与读回路径没变）。
    if $with-raku {
        my $repr = try { $v.raku };
        unless $repr.defined && $repr ~~ Str {
            return %( kind => 'invalid', raku => '', type => $type,
                     reason => '.raku 不可用' );
        }
        if opaque-repr($repr) {
            return %( kind => 'invalid', raku => '', type => $type,
                     reason => '`.raku` 没有可重建的表示' );
        }
        if $max > 0 && $repr.chars > $max {
            return %( kind => 'invalid', raku => '', type => $type,
                     reason => "值过大（{ $repr.chars } 字符 > {$max}）" );
        }
        return %( kind => 'value', raku => $repr.Str, type => $type, reason => '' );
    }

    my %d;
    {
        CATCH { default {
                %d = %( kind => 'invalid', raku => '', type => $type,
                        reason => "不可还原：{.message}" );
            } }
        # v3：`data` 直接放编码结果，恢复时不必再 `from-json` 一次。
        # 外面包一层 `{'v':…}` 是必须的：顶层是 Str 值时编码结果本身就是
        # 一个裸 Str，无法和 v2 的「JSON 字符串」区分。
        my $enc = encode-value($v, 0, %());
        my Int $chars = data-chars($enc);
        if $max > 0 && $chars > $max {
            %d = %( kind => 'invalid', raku => '', type => $type,
                    reason => "值过大（{$chars} 字符 > {$max}）" );
        }
        else {
            %d = %( kind => 'data', raku => '', type => $type,
                    data => %( 'v' => $enc ), reason => '' );
        }
    }
    %d;
}

# 一条快照记录占用的字符数（总预算按这个算）。frozen 记的是 JSON 文本；
# v3 的 data 是结构，v2 的 data 是字符串，两种都要能算（升级读旧底稿时）。
my sub record-chars(%c --> Int) {
    given (%c<kind> // '').Str {
        when 'value'  { (%c<raku> // '').Str.chars }
        when 'data'   {
            my $d = %c<data>;
            ($d ~~ Str) ?? $d.chars !! data-chars($d);
        }
        when 'frozen' { (%c<data> // '').Str.chars }
        default       { 0 }
    }
}

# 条数上限的选留集合：按名字序保留前 N 个。capture 与 capture-keys 必须
# 用同一套规则，否则「整份折叠」与「单格增量」会对同一个变量给出相反结论。
my sub allowed-vars(%state, Int $max-vars --> SetHash) {
    return SetHash.new if $max-vars <= 0;
    %state.keys.sort.head($max-vars).SetHash;
}

# 捕获一份快照。`@decls` 是 Session 的纯声明缓存（key / src / name / is-type）。
our sub capture(%state, @decls,
                Str :$cwd = '', Str :$session = '', Str :$rakuish = '',
                Int :$max = max-value-chars(),
                Int :$total-max = max-total-chars(),
                Int :$max-vars = max-vars() --> Hash) {
    my %values;
    my @invalid;
    my Int $used = 0;
    my Bool $overflow = False;
    my SetHash $allowed = allowed-vars(%state, $max-vars);
    for %state.keys.sort -> $k {
        my %c;
        if $max-vars > 0 && !$allowed{$k} {
            %c = %( kind => 'invalid', raku => '', type => '',
                     reason => "变量条数达上限（> {$max-vars}），本变量未保存" );
        }
        elsif $overflow {
            %c = %( kind => 'invalid', raku => '', type => '',
                     reason => "快照总量超限（> {$total-max} 字符），本变量未保存" );
        }
        else {
            %c = classify(%state{$k}, :$max);
            if %c<kind> (elem) <value frozen data> && $total-max > 0
               && $used + record-chars(%c) > $total-max {
                $overflow = True;
                %c = %( kind => 'invalid', raku => '', type => %c<type>,
                         reason => "快照总量超限（> {$total-max} 字符），本变量未保存" );
            }
            elsif %c<kind> (elem) <value frozen data> {
                $used += record-chars(%c);
            }
        }
        %values{$k} = %c;
        @invalid.push($k) if %c<kind> eq 'invalid';
    }
    %(
        'snapshot-version' => snapshot-version(),
        schema             => schema-id(),
        'rakuish'          => $rakuish,
        session            => $session,
        cwd                => $cwd,
        'saved-at'         => DateTime.now.Str,
        decls              => @decls.map({
        %( key     => (.<key>  // '').Str,
           src     => (.<src>  // '').Str,
           name    => (.<name> // '').Str,
           'is-type' => ?(.<is-type>) )
    }).List,
        state   => %values,
        invalid => @invalid.List,
    );
}

# 只捕获点名的变量（增量写用）。语义与 capture 的单值 / 总预算一致：
# 一格只可能改动它点名的变量，其余变量的旧记录留在底稿里。
our sub capture-keys(%state, @keys,
                     Int :$max = max-value-chars(),
                     Int :$total-max = max-total-chars(),
                     Int :$max-vars = max-vars() --> Hash) {
    my %values;
    my @invalid;
    my Int $used = 0;
    my Bool $overflow = False;
    my SetHash $allowed = allowed-vars(%state, $max-vars);
    for @keys.unique.sort -> $k {
        next unless %state{$k}:exists;
        my %c;
        if $max-vars > 0 && !$allowed{$k} {
            %c = %( kind => 'invalid', raku => '', type => '',
                     reason => "变量条数达上限（> {$max-vars}），本变量未保存" );
        }
        elsif $overflow {
            %c = %( kind => 'invalid', raku => '', type => '',
                     reason => "快照总量超限（> {$total-max} 字符），本变量未保存" );
        }
        else {
            %c = classify(%state{$k}, :$max);
            if %c<kind> (elem) <value frozen data> && $total-max > 0
               && $used + record-chars(%c) > $total-max {
                $overflow = True;
                %c = %( kind => 'invalid', raku => '', type => %c<type>,
                         reason => "快照总量超限（> {$total-max} 字符），本变量未保存" );
            }
            elsif %c<kind> (elem) <value frozen data> {
                $used += record-chars(%c);
            }
        }
        %values{$k} = %c;
        @invalid.push($k) if %c<kind> eq 'invalid';
    }
    %( state => %values, invalid => @invalid.List );
}

# T3：写入侧回执。只挑「用户能理解、且调大上限就能救回」的失效原因；
# closure / resource 属于类型边界（V-218 已写明），每格提示只会刷屏。
our sub limit-skipped(%snap --> List) {
    my @out;
    my %st = (%snap<state> // %{}).Hash;
    for %st.keys.sort -> $k {
        my %c = (%st{$k} // %{}).Hash;
        next unless (%c<kind> // '').Str eq 'invalid';
        my Str $r = (%c<reason> // '').Str;
        next unless $r.contains('值过大') || $r.contains('嵌套过深')
                 || $r.contains('条数') || $r.contains('快照总量超限');
        @out.push(%( name => $k, reason => $r ));
    }
    @out.List;
}

# ── T2：替换底稿的原子性 ─────────────────────────────────────────
#
# POSIX 的 rename 是原子替换；Windows 的 MoveFile 在目标存在时直接失败。
# 旧实现在失败后「先删旧、再 rename 新」，两步之间进程被杀 = 快照全丢。
#
# 这里做两层：
#   1. Windows 走 MoveFileExW(REPLACE_EXISTING|WRITE_THROUGH)，真正的原子替换；
#      kernel32 是系统库，不需要分发 dll、不新增 CI 矩阵（ADR-0080 不冲突）。
#   2. 原生调用失败（非 Windows / 绑定异常）时退回**轮转**：旧底稿先挪到
#      `.bak`，新文件再 rename 到位；读侧优先 `base`、缺失时读 `.bak`。
#      轮转窗口内至少有一份完整文件，不会再出现「两份都没有」。
sub MoveFileExW(Blob $existing, Blob $new, uint32 $flags --> int32)
    is native('kernel32') { * }

my constant MOVEFILE-REPLACE-EXISTING = 0x00000001;
my constant MOVEFILE-WRITE-THROUGH    = 0x00000008;

# Win32 的 W 函数要 UTF-16LE + NUL 结尾；Raku 的 Str 直传是 UTF-8，不能混用。
my sub w32z(Str $s --> Buf) {
    my @bytes = $s.encode('utf-16le').list;
    @bytes.push(0, 0);
    Buf.new(@bytes);
}

my sub win-replace(IO::Path $from, IO::Path $to --> Bool) {
    my Bool $ok = False;
    {
        CATCH { default { } }
        $ok = MoveFileExW(w32z($from.Str), w32z($to.Str),
                          MOVEFILE-REPLACE-EXISTING +| MOVEFILE-WRITE-THROUGH) != 0;
    }
    $ok;
}

# 轮转替换：base → base.bak，tmp → base；成功后删掉 .bak。
# 任一步失败都把 .bak 还回去，保证不会同时丢掉新旧两份。
my sub rotate-replace(IO::Path $tmp, IO::Path $path --> Bool) {
    my IO::Path $bak = $path.parent.add($path.basename ~ '.bak');
    my Bool $had-base = $path.e;
    if $had-base {
        try { $bak.unlink if $bak.e };
        my Bool $rot = False;
        try { $path.rename($bak); $rot = True };
        return False unless $rot;
    }
    my Bool $ok = False;
    try { $tmp.rename($path); $ok = True };
    unless $ok {
        try { $bak.rename($path) if $had-base && $bak.e };
        return False;
    }
    try { $bak.unlink if $bak.e };
    True;
}

# 原子落盘：先写 `.tmp` 再替换（T2，见上面的两层实现）。
our sub save(%snap, IO::Path $path --> Bool) {
    my $parent = $path.parent;
    try { $parent.mkdir unless $parent.e };

    my Str $text = to-json(%snap, :!pretty);
    my $tmp = $parent.add($path.basename ~ '.tmp');
    my $ok = True;
    {
        CATCH { default { $ok = False } }
        $tmp.spurt($text, :enc<utf-8>);
    }
    return False unless $ok;

    my Bool $moved = False;
    if $*DISTRO.is-win {
        $moved = win-replace($tmp, $path);
    }
    else {
        try { $tmp.rename($path); $moved = True };
    }
    # 原生替换不可用时退回轮转；绝不再「先删旧再 rename」。
    $moved = rotate-replace($tmp, $path) unless $moved;
    # 成功替换后清掉崩溃遗留的 `.bak`；否则 T1 会因它永远跳过这份底稿。
    if $moved {
        my IO::Path $bak = $parent.add($path.basename ~ '.bak');
        try { $bak.unlink if $bak.e };
    }
    # POSIX 上把权限收紧到 600：快照里有变量的**值**（可能有凭据），
    # 不该让同机其他用户读到。Windows 无对应语义，忽略失败。
    unless $*DISTRO.is-win {
        try { $path.chmod(0o600) };
    }
    $moved;
}

# 增量落盘：一行一个 JSON 记录，追加到 `.jsonl`。不重写底稿，所以
# 「每格成功都写一次快照」从「重写整份 state」降成「追加几行」。
# 合并语义是**后写覆盖**：按时间顺序回放，最终值一定是最新一次记录。
our sub save-delta(%entry, IO::Path $path --> Bool) {
    my IO::Path $dp = delta-path($path);
    my $parent = $dp.parent;
    try { $parent.mkdir unless $parent.e };
    my Bool $ok = True;
    {
        CATCH { default { $ok = False } }
        $dp.spurt(to-json(%entry, :!pretty) ~ "\n", :append, :enc<utf-8>);
    }
    $ok;
}

# 折叠：把内存里的完整快照写成新底稿，再删掉增量日志。
# 顺序必须是「先写底稿，后删日志」：中途崩了，日志还在、底稿是新的，
# 回放旧日志只会得到同样的值（日志只向后追加，不会把新值改回旧值）。
our sub compact(%snap, IO::Path $path --> Bool) {
    return False unless save(%snap, $path);
    my IO::Path $dp = delta-path($path);
    try { $dp.unlink if $dp.e };
    True;
}

# 读快照。任何异常都返回空 Hash —— 启动流程不该被一个坏文件挡住。
# v1（只有底稿）原样返回；v2 / v3（含未来兼容的中间版本）回放增量日志。
# T2：底稿缺失时回退 `.bak`（轮转替换的崩溃窗口），增量日志仍按原路径回放。
our sub load(IO::Path $path --> Hash) {
    my IO::Path $read = $path;
    unless $read.e {
        my IO::Path $bak = $path.parent.add($path.basename ~ '.bak');
        $read = $bak if $bak.e;
    }
    return %() unless $read.e;
    my $text = try { $read.slurp(:enc<utf-8>) };
    return %() unless $text.defined && $text ~~ Str && $text.chars;
    my $h = try { from-json($text) };
    return %() unless $h.defined && $h ~~ Hash;
    my Int $ver = ($h{'snapshot-version'} // 0).Int;
    return %() unless $ver == 1 || ($ver >= 2 && $ver <= snapshot-version());
    return $h if $ver == 1;
    replay-deltas($h.Hash, $path);
}

# 回放增量日志。坏行直接跳过：一行写坏不该让整份快照作废。
my sub replay-deltas(%base is copy, IO::Path $path --> Hash) {
    my IO::Path $dp = delta-path($path);
    return %base unless $dp.e;
    my $text = try { $dp.slurp(:enc<utf-8>) };
    return %base unless $text.defined && $text ~~ Str && $text.chars;

    %base<state> //= %{};
    for $text.lines -> $line {
        next unless $line.trim.chars;
        my $e = try { from-json($line) };
        next unless $e.defined && $e ~~ Hash;
        if $e<state>.defined && $e<state> ~~ Hash {
            for $e<state>.kv -> $k, %c {
                %base<state>{$k} = %c.Hash;
            }
        }
        %base<decls> = $e<decls>.List if $e<decls>:exists;
        %base{'saved-at'} = ($e{'saved-at'} // '').Str
            if ($e{'saved-at'} // '').Str.chars;
    }
    # invalid 是派生字段：以合并后的 state 为准，别让旧列表说三道四。
    my @invalid;
    for %base<state>.kv -> $k, %c {
        @invalid.push($k) if (%c<kind> // '').Str eq 'invalid';
    }
    %base<invalid> = @invalid.sort.List;
    %base;
}

# ── T1：历史快照清理 ────────────────────────────────────────────
#
# 快照按 cwd 指纹分文件，换目录就多一份；V-217 只规定了「写」与「折叠」，
# 没规定「淘汰」，于是目录只增不减。启动时清一次（不挂在每格写入上）。
#
# 三条同时生效：按 cwd 指纹保留最近 N 份 / 超过 max-age-days 天没动 / 目录
# 总量超过 max-total-bytes。硬跳过条件优先于任何淘汰：
#   · 当前会话正在用的底稿
#   · 旁边有未折叠 `.jsonl`（删底稿 = 丢声明底座）
#   · 旁边有 `.bak`（上一轮落盘没走完，成对保留）
#   · 非 session-*.json 命名（store.json 等一律不碰）
#   · 打不开的文件（被占用 / 没权限）
our constant DEFAULT-PRUNE-KEEP     = 32;
our constant DEFAULT-PRUNE-MAX-AGE  = 90;
our constant DEFAULT-PRUNE-MAX-SIZE = 64 * 1024 * 1024;

# 清理节流（1.31.1）：目录里可能堆上千份快照，Windows 上逐个 open/stat
# 要 1.5s+。默认每 6 小时最多扫一次；节流标记放在快照目录里，跟着目录走。
our constant SNAPSHOT-PRUNE-INTERVAL = 6 * 3600;
our constant SNAPSHOT-PRUNE-STAMP = '.last-prune';

# 距离上次清理是否已超过间隔（没有标记 = 该清理）。
# 必须走 mtime-instant：Windows 上 IO::Path.modified 只给小数部分（1969 假值）。
our sub prune-due(IO::Path $dir, Instant :$now = now --> Bool) is export {
    my IO::Path $stamp = $dir.add(SNAPSHOT-PRUNE-STAMP);
    return True unless $stamp.e;
    my Instant $m = try { mtime-instant($stamp) };
    return True unless $m.defined && $m.Num > 1_000_000_000;
    (($now - $m).Num) > SNAPSHOT-PRUNE-INTERVAL;
}

# 记一次清理（写失败不影响求值）。
our sub mark-prune(IO::Path $dir --> Nil) is export {
    try { $dir.add(SNAPSHOT-PRUNE-STAMP).spurt(now.Str) };
    Nil
}

our sub prune-snapshots(IO::Path $dir,
        Str :$keep-path = '',
        Int :$keep-per-cwd = DEFAULT-PRUNE-KEEP,
        Int :$max-age-days = DEFAULT-PRUNE-MAX-AGE,
        Int :$max-total-bytes = DEFAULT-PRUNE-MAX-SIZE --> Hash) {
    my %res = removed => 0, 'bytes-freed' => 0, kept => 0, errors => 0;
    # `RAKUISH_NO_SNAPSHOT_PRUNE=1` 只关清理，不关快照读写（与 RAKUISH_NO_SNAPSHOT 区分）。
    return %res if (%*ENV<RAKUISH_NO_SNAPSHOT_PRUNE> // '').Str.chars;
    return %res unless (try { $dir.e && $dir.d }) // False;

    my Str $keep-abs = $keep-path.chars ?? ((try { $keep-path.IO.absolute }) // '') !! '';
    my Num $now = now.Num;
    my @files;
    {
        CATCH { default { %res<errors> = %res<errors> + 1 } }
        for $dir.dir -> $f {
            next unless (try { $f.f }) // False;
            my Str $name = $f.basename;
            next unless $name ~~ /^ 'session-' .+ \.json $/;
            my Str $abs = (try { $f.absolute }) // $f.Str;
            next if $keep-abs.chars && $abs eq $keep-abs;
            next if $dir.add($name ~ '.jsonl').e;
            next if $dir.add($name ~ '.bak').e;
            my Bool $readable = False;
            try { my $fh = $f.open(:r); $fh.close; $readable = True }
            next unless $readable;
            my Num $mt = (try { mtime-instant($f).Num }) // 0e0;
            # 不合理的 mtime 仍视为「未知」：mtime-instant 已用 nqp::stat 兜底
            # Windows 的 1969 假值，但别的平台/文件系统仍可能拿不到时间。
            # 未知只能不参与年龄淘汰 —— 否则「now - mt」恒为巨大值，
            # 一次启动就会把目录清空。
            my Bool $mt-ok = $mt > 1_000_000_000 && $mt < $now + 86400;
            $mt = 0e0 unless $mt-ok;
            my $sz = try { $f.s };
            my Int $size = ($sz.defined ?? $sz.Int !! 0);
            my Str $cwd-id = $name.subst(/^ 'session-'/, '').subst(/ \.json $/, '').Str;
            @files.push(%(
                :$name, :path($f), :$abs, :$mt, :$size, 'mt-ok' => $mt-ok,
                cwd-id => $cwd-id, gone => False,
            ));
        }
    }
    return %res unless @files.elems;

    # 1) 超过 N 天没动 → 候选（mtime 兼作访问时间；Windows 的 LastAccessTime 不可靠）
    for @files -> %f {
        next unless %f<mt-ok>;
        %f<gone> = True if $now - %f<mt> > $max-age-days * 86400;
    }

    # 2) 每个 cwd 指纹最多保留最近 N 份
    if $keep-per-cwd > 0 {
        my %groups;
        for @files -> %f { %groups{%f<cwd-id>}.push(%f) }
        for %groups.values -> @g {
            my @sorted = @g.sort({ $^b<mt> <=> $^a<mt> });
            my Int $i = 0;
            for @sorted -> %f {
                %f<gone> = True if $i >= $keep-per-cwd;
                ++$i;
            }
        }
    }

    # 3) 目录总量上限：从最旧删到限额以下
    my Int $total = 0;
    for @files -> %f { $total += %f<size> unless %f<gone> }
    if $max-total-bytes > 0 && $total > $max-total-bytes {
        my @alive = @files.grep({ !.<gone> }).sort({ $^a<mt> <=> $^b<mt> });
        for @alive -> %f {
            last if $total <= $max-total-bytes;
            %f<gone> = True;
            $total -= %f<size>;
        }
    }

    for @files -> %f {
        unless %f<gone> {
            %res<kept> = %res<kept> + 1;
            next;
        }
        my Bool $ok = False;
        try { %f<path>.unlink; $ok = True }
        if $ok {
            %res<removed> = %res<removed> + 1;
            %res{'bytes-freed'} = %res{'bytes-freed'} + %f<size>;
        }
        else {
            %res<errors> = %res<errors> + 1;
        }
    }
    %res;
}
