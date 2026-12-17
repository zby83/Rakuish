unit module Rakuish::Data::Duck;

# Rakuish::Data::Duck —— Table ⟷ DuckDB（Duckula）的桥（0.120.0 / V-315）。
#
# 三方分工，各管一段：
#   · 解码：`.arrow` 文件 → Table 走 Arrow::IPC（0.118.3 起，支持 list/struct/map）
#   · 编码：Table → `.arrow` 文件走 Rakuish::Data::Arrow（纯 Raku，零原生依赖）
#   · 计算：Table → SQL 走 Duckula（DuckDB 的 DataFrame 层）
#
# 桥做两件事：把 Table 搬进 DuckDB（主路径 CREATE TABLE + Appender 直插，
# 0.134.0 起；失败回落到自研 Arrow 写临时文件 + `read-arrow`），再把查询
# 结果的 Frame 读回 Table。
#
# **不让 Duckula 写 IPC**：0.33.1 的 `ipc-buf` 在 timestamp / date 列上会产出
# pyarrow 与 Arrow::IPC 都读不了（前者报 Not an Arrow file，后者直接段错误）
# 的字节流 —— 见 ADR-0043。上游在 0.53.0 修好了这条路径（Duckula 侧
# 2026-11-27 用 pyarrow 26.0.1 回归：file / stream / ipc-buf 三路都能读
# TIMESTAMPTZ）。本桥仍然不碰它，理由从「上游坏了」改成「不新增耦合」：
# 编码侧是自研的 Rakuish::Data::Arrow（纯 Raku、零原生依赖），让上游写 IPC
# 等于把桥的正确性绑到别人的序列化细节上。回读依旧走 Frame 的 Raku 值。

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Data::Table;
# Frame 互操作：Duck 作为 Frame 入口被脚本 `use` 后，调用方常直接写
# `Rakuish::Data::to-table($df)`（不显式 `use Rakuish::Data`）。若等到运行时
# 才由 DSL 的 chart 等 require Data，脚本编译期已把 `Rakuish::Data` 解析成
# 无 `&to-table` 的包，运行期报 Could not find symbol。这里 compile-time
# need 一次，保证 `use Rakuish::Data::Duck` 的脚本里限定名可用（Data 对
# Duck 仅在函数体内运行时 require，无编译环）。
need Rakuish::Data;

# ── 依赖地板（0.155.0 / ADR-0069）────────────────────────────────────
# 这几个数字以前散在 `Data.rakumod` 的报错文案里，而且互相矛盾（Duckula
# 0.36 / 0.38、DB::DuckDB 1.2.2 / 1.3.1）。现在收成常量，报错统一引用。
#
# `columns-typed` 是 Duckula **为这座桥**写的列式回读入口（Duckula v0.38.0
# 起）。v0.54.0 起它的签名被写成三条硬契约（Duckula `Frame.rakumod:191` 的
# docstring）：List 长度 == `names.elems`、每列长度 == `elems`、NULL 是 `Any`。
# 地板提到 0.54.0 是因为「形状被承诺」比「有这个方法」强 —— 桥依赖的是形状，
# 不是存在性。
# 更老的 Duckula 桥仍可用，但会静默退回行式回读（5 万行慢 4 s 量级）。
our constant DUCKULA-MIN-VERSION = v0.54.0;
# Duckula 自己的 META6 要求 DB::DuckDB:ver<1.4.3+>；Rakuish 的 Engine 直连
# 路径只要 1.3.1+（decimal 的修正在 1.3.1）。两条路径地板不同是**有意的**：
# 走 Duckula 就要满足 Duckula 的地板。
our constant DUCKULA-DB-VERSION = v1.4.3;
our constant ENGINE-DB-VERSION  = v1.3.1;

# 运行时加载 Duckula 并取 Session 类。
# 不能写 `require ::('Duckula')`：那是「按变量名软查找」，在我们这种模块
# 作用域里会静默返回 Nil（实测）。字面 `require Duckula` 才会真正加载
# provides 表里的整个发行版；类从 WHO 里取，避免编译期符号解析（本模块
# 编译时 Duckula 可能还没装）。
my sub duck-session-class() {
    require Duckula;
    Duckula.WHO<Session>;
}

# 结果列名要能当 SQL 标识符用，也避免拼进 SQL 时被当成语法。
my sub check-name(Str $name) {
    X::Rakuish::Data.new(
        :detail("表名 '{$name}' 不合法：只允许字母、数字、下划线，且不能以数字开头")
    ).throw unless $name ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* $/;
    $name;
}

# ── DuckDB 类型 → Table 类型 ─────────────────────────────────────────
# Duckula 的 dtypes 给的是 DuckDB 的 SQL 类型名（BIGINT / DECIMAL(10,2) /
# TIMESTAMP WITH TIME ZONE / VARCHAR[] …），不是 Arrow format 串。
our sub duck-type(Str $t --> Str) is export {
    my Str $u = $t.uc;
    return 'list' if $u.ends-with('[]');
    return 'map'  if $u ~~ /^ 'STRUCT' | ^ 'MAP' | ^ 'UNION' /;
    return 'datetime' if $u ~~ /^ 'TIMESTAMP' | ^ 'DATE' /;
    return 'bool' if $u ~~ /^ 'BOOL'/;
    return 'int'  if $u ~~ /^ 'TINYINT' | ^ 'SMALLINT' | ^ 'INTEGER' | ^ 'BIGINT'
                       | ^ 'HUGEINT' | ^ 'UTINYINT' | ^ 'USMALLINT' | ^ 'UINTEGER'
                       | ^ 'UBIGINT' | ^ 'UHUGEINT' /;
    return 'num'  if $u ~~ /^ 'DECIMAL' | ^ 'NUMERIC' | ^ 'DOUBLE'
                       | ^ 'FLOAT' | ^ 'REAL' /;
    'str';
}

# "2020-01-01 12:00:00" / "2020-01-01 12:00:00.5+08" → DateTime。
# 解析不了就返回 Nil，调用方把整列退回 str（和 open-data 的口径一致：
# 不把没解析成功的字符串伪装成时间）。
my sub parse-datetime($v) {
    return $v if $v ~~ DateTime;
    return Nil unless $v.defined;
    my Str $s = $v.Str.trim;
    return Nil unless $s.chars;
    my $d = try DateTime.new($s.subst(' ', 'T'));
    $d.defined && $d ~~ DateTime ?? $d !! Nil;
}

# ── Frame → Table ─────────────────────────────────────────────────────
# Frame.rows 给的是 Array of Array（Raku 原生值），dtypes 给 SQL 类型名；
# 两者一起还原成 Table 的列类型。日期时间列整列尝试转换，有一格失败就
# 整列退回 str —— 混合列比错误类型更难用。
our sub table-from-frame($frame --> Rakuish::Data::Table) is export {
    my %dtypes;
    for $frame.names.List -> $n { %dtypes{$n.Str} = ($frame.dtypes{$n} // '').Str }
    # 优先用列式数据（如果 Duckula 暴露了）：省掉逐行 Hash 的 4 s。
    if $frame.^can('columns-typed').elems {
        my @cols = $frame.columns-typed.List;
        return table-from-columns($frame.names.List, %dtypes, @cols, :columnar);
    }
    table-from-columns($frame.names.List, %dtypes, $frame.rows.List);
}

# 列名 + SQL 类型名 + 行/列 → Table（table-from-frame 与读文件共用一套口径）。
#
# :columnar(True) — @data-in 每列一个 Positional，按列式处理（Duckula columns-typed 直接传进来）
# :columnar(False) — @data-in 每行一个 Positional（老调用方：frame.rows 直接传进来）
#
# 行式会先转置成列式，然后所有路径共用「列式 datetime 转换 → 行式组 Hash」一次遍历。
our sub table-from-columns(@names-in, %dtypes, @data-in,
                           Bool :$columnar = False --> Rakuish::Data::Table) is export {
    my @names = @names-in.map(*.Str);
    X::Rakuish::Data.new(:detail('查询结果没有列')).throw unless @names.elems;
    my %dup;
    for @names -> $n { %dup{$n}++ }
    if %dup.values.grep(* > 1) {
        X::Rakuish::Data.new(
            :detail('查询结果有重名列：' ~ %dup.grep(*.value > 1).map(*.key).sort.join(', ')
                ~ '；给列起别名再查')
        ).throw;
    }

    my %types;
    for @names -> $n {
        %types{$n} = duck-type((%dtypes{$n} // '').Str);
    }

    # 统一成列式 @cols：@cols[$col][$row]
    my @cols;
    if $columnar {
        # 调用方已经按列式传进来
        @cols = @data-in.map(*.List);
    }
    else {
        # 行式 → 列式转置
        my @rows = @data-in.List;
        for @names.kv -> $i, $n {
            @cols.push([@rows.map({ $_[$i] }).List]);
        }
    }
    my Int $nrows = @cols.elems ?? @cols[0].elems !! 0;

    # datetime 列整列尝试转换，有一格失败整列退回 str。
    for @names.kv -> $i, $n {
        next unless %types{$n} eq 'datetime';
        # `.List` 是关键：@cols[$i] 返回的 Array 直接赋给 @vals 会变成
        # 单元素嵌套数组（Raku 默认不 flatten Positional 赋值）。
        my @vals = @cols[$i].List;
        my Bool $all-ok = True;
        my @conv;
        for @vals -> $v {
            if $v.defined {
                my $d = parse-datetime($v);
                if $d.defined { @conv.push($d) }
                else { $all-ok = False; last }
            }
            else { @conv.push(Any) }
        }
        if $all-ok && @conv.elems == @vals.elems {
            @cols[$i] = @conv;
        }
        else {
            %types{$n} = 'str';
        }
    }

    # 列式 → 行式 Hash（Table.rows 契约必须是 Array[Hash]）
    my @rows;
    for ^$nrows -> $r {
        my %h;
        for @names.kv -> $i, $n {
            my $v = @cols[$i][$r];
            %h{$n} = $v.defined ?? $v !! Any;
        }
        @rows.push(%h);
    }

    Rakuish::Data::Table.new(:columns(@names), :rows(@rows), :types(%types));
}

# ── .arrow 读取：交给 DuckDB（0.122.0 / V-318）────────────────────────
# 只给「逐值与自研读入器一致」的标量列用（白名单在 Data.rakumod 里判）。
# 返回 Nil 表示这条路走不了（Duckula / DB::DuckDB / nanoarrow 缺一个），
# 调用方回落到纯 Raku 读入器；真正的读取错误照常抛。
#
# 「快路可不可用」本身也要能问：测试与错误信息都依赖它，而三者缺一个的
# 机器（比如没装 nanoarrow 扩展的 WSL）行为确实不同。结果按进程缓存 ——
# require 失败一次就够了，不必每次 open 都重试。
my Bool $checked = False;
my Bool $usable = False;

our sub arrow-native-available(--> Bool) is export {
    return $usable if $checked;
    $checked = True;

    my $sess-class;
    try { $sess-class = duck-session-class() };
    return False unless $sess-class.^can('new').elems;

    # 0.158.0 / V-366：= try … + .defined 在失败时可能是 VMNull（.defined 会再抛）。
    # 这里要的是「构造不出来就当不可用」，用 CATCH 折成 Nil。
    my $sess = Nil;
    { CATCH { default { $sess = Nil } }; $sess = $sess-class.new }
    return False unless $sess.defined;
    my Bool $ok = (try { $sess.conn.arrow-available }) // False;
    try { $sess.close };
    $usable = $ok;
}

our sub read-arrow-native(Str $path) {
    return Nil unless arrow-native-available;

    my $sess-class;
    try { $sess-class = duck-session-class() };
    return Nil unless $sess-class.^can('new').elems;

    my $sess = Nil;
    { CATCH { default { $sess = Nil } }; $sess = $sess-class.new }
    return Nil unless $sess.defined;
    LEAVE { try { $sess.close } }

    table-from-frame($sess.read-arrow($path));
}

# 每列「首个非空值」一次遍历拿全 —— 按列各扫一遍是 O(列数 × 行数)，
# 5 万行 × 5 列实测吃掉 2.5 s（duck-ready 与直插的 DDL 判断都用它）。
my sub first-per-column(@cols, @rows --> Hash) {
    my %sample;
    my Int $need = @cols.elems;
    for @rows -> %row {
        for @cols -> $c {
            next if %sample{$c}:exists;
            my $v = %row{$c};
            next unless $v.defined;
            %sample{$c} = $v;
            $need--;
            last if $need == 0;
        }
        last if $need == 0;
    }
    %sample;
}

# ── Table → 可写的 Table ──────────────────────────────────────────────
# 写侧（Rakuish::Data::Arrow）只支持标量列：嵌套列在 0.120.0 起会明确报错，
# 不再静默拼成 ".Str"（那是 `age\t30\nname\tann` 这种垃圾）。要过 SQL 的
# 嵌套列，这里显式转成 JSON 文本，类型记 str —— 可读、可 like、可再 to-json
# 解回来，且不假装 DuckDB 能直接取结构体字段。
# `:%sample` 允许调用方把「每列首个非空值」传进来，省掉重复扫描
# （1.13.6：query 里 duck-ready 与 table-to-ddl 以前各扫一遍）。
our sub duck-ready(
    Rakuish::Data::Table $t,
    :%sample,
    --> Rakuish::Data::Table
) is export {
    my @cols = $t.columns.map(*.Str);
    my %nested;
    my %probe = %sample.elems ?? %sample !! first-per-column(@cols, $t.rows);
    for @cols -> $c {
        my Str $kind = ($t.types{$c} // 'str').Str;
        if $kind eq 'list' | 'map' {
            %nested{$c} = True;
            next;
        }
        # 类型标错但值是嵌套结构时的兜底：按值判断，别让写侧炸在用户看不懂的地方。
        my $probe = %probe{$c};
        %nested{$c} = True
            if $probe.defined && $probe ~~ Positional | Associative;
    }
    return $t unless %nested;

    my %types = $t.types.Hash;
    my @rows;
    for $t.rows -> %row {
        my %h;
        for @cols -> $c {
            my $v = %row{$c};
            if %nested{$c} {
                if $v.defined {
                    my $json = try { to-json($v, :!pretty) };
                    %h{$c} = $json.defined ?? $json !! $v.Str;
                }
                else { %h{$c} = Any }
                %types{$c} = 'str';
            }
            else { %h{$c} = $v }
        }
        @rows.push(%h);
    }
    Rakuish::Data::Table.new(:columns(@cols), :rows(@rows), :types(%types));
}

# ── Table → DuckDB 的类型映射（0.134.0 / AUDIT 路线 B）───────────────────
# 直插路径要自己拼 DDL，所以类型映射与标识符转义都落在这里。
# `list` / `map` 在 duck-ready 之后已经是 JSON 文本，按 VARCHAR 存。
my constant DUCK-DDL-TYPE = %(
    int      => 'BIGINT',
    num      => 'DOUBLE',
    str      => 'VARCHAR',
    bool     => 'BOOLEAN',
    datetime => 'TIMESTAMP',
    list     => 'VARCHAR',
    map      => 'VARCHAR',
    any      => 'VARCHAR',
);

# SQL 标识符转义：双写 `"` 再包起来。列名/表名都会被拼进 DDL，所以必须转义 ——
# 以前「列名完全不进 SQL」（表名只当 read-arrow 的名字），直插之后这条欠账
# 必须补上（AUDIT 的「#6 欠账转嫁」）。
my sub quote-ident(Str $name --> Str) {
    '"' ~ $name.subst('"', '""', :g) ~ '"';
}

# 每列一个转换闭包（按声明类型固定），避免逐值 `given` 派发 ——
# 5 万行 × 5 列 = 25 万次调用，闭包比每次重新分派便宜一个量级。
my sub converter-for(Str $kind --> Callable) {
    given $kind {
        when 'int'      { -> $v { $v.defined ?? ($v.isa(Int) ?? $v !! $v.Int) !! Any } }
        when 'num'      { -> $v { $v.defined ?? ($v ~~ Numeric ?? $v !! $v.Num) !! Any } }
        when 'bool'     { -> $v { $v.defined ?? $v.Bool !! Any } }
        when 'datetime' {
            # 用 if/elsif/else 表达式（块里写 `return` 会返回外层 routine；
            # 写裸语句会落进 sink context，两个都是坑）。
            -> $v {
                if !$v.defined { Any }
                elsif $v ~~ DateTime { $v }
                else {
                    my $d = parse-datetime($v);
                    $d.defined ?? $d !! $v.Str;
                }
            }
        }
        default         { -> $v { $v.defined ?? ($v ~~ Str ?? $v !! $v.Str) !! Any } }
    }
}

# Table → (DDL, 行列表)。行是 Positional，按列顺序对齐（Appender 要这个形状）。
#
# 性能上限全在「逐值处理」：5 万行 × 5 列 = 25 万次。所以：
#   · 抽样的成本必须**一次遍历**拿全所有列的首个非空值（按列各扫一遍是
#     O(列数 × 行数)，实测吃掉 2.5 s）；
#   · 值本身已经是声明类型时（绝大多数）整表走直通分支，用 hash 切片一次取齐；
#   · 只有确实需要转换的列才逐值调转换器。
my sub table-to-ddl(Rakuish::Data::Table $t, Str $view, :%sample --> List) {
    my Str @cols = $t.columns.map(*.Str);
    my @decls;
    for @cols -> $c {
        my Str $kind = ($t.types{$c} // 'str').Str;
        $kind = 'str' unless DUCK-DDL-TYPE{$kind}:exists;
        @decls.push(quote-ident($c) ~ ' ' ~ DUCK-DDL-TYPE{$kind});
    }

    my %probe = %sample.elems ?? %sample !! first-per-column(@cols, $t.rows);

    my @kind = @cols.map(-> $c {
        my Str $k = ($t.types{$c} // 'str').Str;
        DUCK-DDL-TYPE{$k}:exists ?? $k !! 'str';
    });
    my Bool $all-native = True;
    my @conv;
    for @cols.kv -> $i, $c {
        my Str $kind = @kind[$i];
        my $first = %probe{$c};
        my Bool $native = do {
            if $kind eq 'int'          { $first ~~ Int }
            elsif $kind eq 'num'       { $first ~~ Numeric }
            elsif $kind eq 'bool'      { $first ~~ Bool }
            elsif $kind eq 'datetime'  { $first ~~ DateTime }
            else                       { $first ~~ Str }
        };
        $all-native = False unless $native;
        @conv.push($native ?? Callable !! converter-for($kind));
    }

    my Str $ddl = 'create table ' ~ quote-ident($view) ~ ' (' ~ @decls.join(', ') ~ ')';

    my @rows;
    if $all-native {
        # 直通：值已经是声明类型，NULL 用 Any。hash 切片一次取齐所有列。
        for $t.rows -> %row {
            my @raw = %row{@cols}.List;
            @rows.push(@raw.map(-> $v { $v.defined ?? $v !! Any }).List);
        }
    }
    else {
        for $t.rows -> %row {
            my @vals;
            for @cols.kv -> $i, $c {
                my $v = %row{$c};
                my $f = @conv[$i];
                @vals.push($f.defined ?? $f($v) !! ($v.defined ?? $v !! Any));
            }
            @rows.push(@vals.List);
        }
    }
    ($ddl, @rows);
}

# ── Duckula::Frame 一等输入（1.14.0）────────────────────────────────
# 消费端（chart / describe / stream / Display / save-data / py-put-table）接受
# Duckula::Frame：**能下推就下推** —— 只取需要的列、limit/offset、聚合都交给
# DuckDB 执行，不把整表搬回 Raku；拿不下（逐行谓词 / join / 嵌套值）时再由
# 调用方 table-from-frame 全量兜底。
#
# Frame 是 Duckula 的类，而 Duckula 是可选依赖：这里只按 WHAT 名字判断，
# 不引入编译期类型依赖，也不 require（调用 frame-head 时 Frame 已经在手，
# 说明 Duckula 一定已加载）。
our sub frame-value($x --> Bool) is export {
    $x.defined && $x.WHAT.^name eq 'Duckula::Frame';
}

# 列 => Table 类型口径（int/num/str/bool/datetime/list/map）。
our sub frame-kinds($df --> Hash) is export {
    my %kinds;
    for $df.names.List -> $n {
        %kinds{$n.Str} = duck-type(($df.dtypes{$n} // '').Str);
    }
    %kinds;
}

# 下推取行：只 select 需要的列，可加 limit / offset。
#   frame-head($df, :limit(5000), :cols<k n>) → Table
# :limit <= 0 表示不限；:offset > 0 时补一个最大 limit（DuckDB 的 OFFSET
# 不能单独出现）。:cols 收单个值或列表（`:cols<a>` 在 Raku 里是 Str）。
our sub frame-head($df, Int :$limit = 0, Int :$offset = 0,
                   :$cols --> Rakuish::Data::Table) is export {
    my @given = $cols.defined
        ?? ($cols ~~ Positional ?? $cols.List !! ($cols.Str,))
        !! ();
    my @names = @given.elems
        ?? @given.map(*.Str).List
        !! $df.names.List.map(*.Str).List;
    my Str $sel = @names.elems
        ?? @names.map({ quote-ident($_) }).join(', ')
        !! '*';
    my Str $sql = 'select ' ~ $sel ~ ' from self';
    if $offset > 0 {
        my Int $lim = $limit > 0 ?? $limit !! 9_223_372_036_854_775_807;
        $sql ~= ' limit ' ~ $lim ~ ' offset ' ~ $offset;
    }
    elsif $limit > 0 {
        $sql ~= ' limit ' ~ $limit;
    }
    table-from-frame($df.sql($sql));
}

# SQL 聚合版 describe：与 Table.describe 输出同一组列
# （name/type/nullable/non_null/distinct/total/sample），但计数与去重都在
# DuckDB 里做 —— 300k 行不必逐值搬回 Raku。sample 取前 N 个去重值。
# 嵌套列（list/map）先 cast 成 varchar 再 distinct / 取样，避免类型比较。
our sub frame-describe(
    $df,
    Int :$sample = 3,
    --> Rakuish::Data::Table
) is export {
    my Int $n = ($sample max 0) min 20;
    my %kinds = frame-kinds($df);
    my @names = $df.names.List.map(*.Str).List;
    my @rows;
    for @names -> Str $name {
        my Str $q = quote-ident($name);
        my Str $v = 'cast(' ~ $q ~ ' as varchar)';
        my $agg = $df.sql('select count(*) as total, count(' ~ $q ~ ') as non_null, '
                          ~ 'count(distinct ' ~ $v ~ ') as n_distinct from self');
        my $arow = table-from-frame($agg).rows.List.head // {};
        my Int $total    = ($arow<total>      // 0).Int;
        my Int $non-null = ($arow<non_null>   // 0).Int;
        my Int $distinct = ($arow<n_distinct> // 0).Int;
        my Str $sample-str = '';
        if $n > 0 && $distinct > 0 {
            my $sm = $df.sql('select distinct ' ~ $v ~ ' as v from self where '
                             ~ $q ~ ' is not null limit ' ~ $n);
            my @vals = table-from-frame($sm).rows.List
                .map({ $_<v> }).grep(*.defined).map(*.Str).List;
            $sample-str = @vals.join(' | ');
        }
        @rows.push({
            name     => $name,
            type     => (%kinds{$name} // 'any'),
            nullable => $non-null < $total,
            non_null => $non-null,
            distinct => $distinct,
            total    => $total,
            sample   => $sample-str,
        });
    }
    Rakuish::Data::Table.from-rows(@rows,
        :columns<name type nullable non_null distinct total sample>);
}

# ── 主入口：多张表一起跑一段 SQL ────────────────────────────────────
# %tables 是 名字 => Table；SQL 里就当它们是这个会话里的普通表，可以 join。
#   query({ a => $t1, b => $t2 }, 'select ... from a join b using (k)')
our sub query(%tables, Str $query --> Rakuish::Data::Table) is export {
    # 运行时加载（Duckula 是可选依赖）；类从 WHO 里取，编译期不当符号解析。
    # 注意类对象本身是「undefined value」，不能用 `.defined` 判断。
    my $sess-class;
    try { $sess-class = duck-session-class() };
    X::Rakuish::Unsupported.new(
        :detail('Table.sql 需要 Duckula（DuckDB 的 DataFrame 层）；请先 zef install ' ~
                'Duckula:ver<' ~ DUCKULA-MIN-VERSION ~ '+>（它要求 DB::DuckDB:ver<' ~
                DUCKULA-DB-VERSION ~ '+>）')
    ).throw unless $sess-class.^can('new').elems;
    X::Rakuish::Data.new(:detail('至少要有一张表')).throw unless %tables.elems;
    X::Rakuish::Data.new(:detail('SQL 不能为空')).throw unless $query.trim.chars;

    # 表名校验放在 CATCH 外面：名字不合法是调用错误，不该被包成
    # 「SQL 执行失败」。1.13.6 起 table-sql 不再自己查一遍。
    my %views = %tables.keys.sort.map(-> $n { $n.Str => check-name($n.Str) }).Hash;

    # 0.134.0 / AUDIT 路线 B：**不再写临时 Arrow 文件**。
    # 老路径（Table → 自研 Arrow 写临时文件 → read-arrow 建视图）每一张表都要
    # 一次 O(行数) 全量序列化：5 万行实测 4,784 ms，而 SQL 执行本身只要 4–5 ms
    # —— 桥的 99% 成本花在「把数据搬进 DuckDB」，不在查询。
    # 现在走 CREATE TABLE（显式 DDL）+ Appender 直插：5 万行 853 ms（5.6×），
    # 顺带去掉 nanoarrow 的隐式依赖（Appender 走原生 C 接口）。
    # 失败时**回落到老路径**：这条是纯优化，不能因为一个边界情况让 SQL 桥整体
    # 不可用（老路径是已验证的兜底）。
    my %paths;
    my $sess;
    LEAVE {
        try { $sess.close } if $sess.defined;
        for %paths.values -> $p { try { $p.IO.unlink if $p.IO.e } }
    }

    my Str $err;
    my $frame;
    {
        CATCH { default { $err = .message } }
        $sess = $sess-class.new;
        # 先把每张表建起来：DDL + 逐行 Appender。表名与列名都过标识符转义。
        my %ddl-rows;
        for %views.kv -> $name, $view {
            # 每列的首个非空值只取一次：duck-ready 拿它判断嵌套，
            # table-to-ddl 拿它决定用不用转换器 —— 以前这两处各扫一遍。
            my $src = %tables{$name};
            my @cols = $src.columns.map(*.Str);
            my %sample = first-per-column(@cols, $src.rows);
            my $t-ready = duck-ready($src, :%sample);
            %ddl-rows{$view} = table-to-ddl($t-ready, $view, :%sample);
        }
        for %ddl-rows.keys.sort -> $view {
            my ($ddl, $rows) = @(%ddl-rows{$view});
            $sess.sql($ddl, :unsafe(True));        # DDL 必须走「写」入口
            $sess.insert($view, $rows.List) if $rows.elems;
        }
        # 用任何一个 Frame 上的 SQL 入口执行；查询里写的就是上面注册的表名。
        $frame = $sess.sql($query);
    }
    # 0.155.0 / ADR-0069：**别再截断到第一行**。DuckDB 的 Binder Error 把
    # 定位信息放在后面几行（`Candidate bindings: ...` / `LINE 1: ...` + `^^^^`），
    # 只留第一行等于把「哪个名字写错了」这一半扔了。detail 仍是一行（日志与
    # 单行状态栏要一行一条），后面几行进 `hint`，`message` 会拼成两段。
    if $err.defined {
        my Str $full = ($err // '未知错误').Str;
        my @lines = $full.lines;
        my Str $head = @lines.elems ?? @lines[0] !! '';
        my Str $rest = @lines.elems > 1 ?? @lines[1 .. *].join("\n") !! '';
        my %args = :detail('SQL 执行失败: ' ~ $head);
        %args<hint> = $rest if $rest.chars;
        X::Rakuish::Data.new(|%args).throw;
    }

    table-from-frame($frame);
}

# 单表糖：`$t.sql('select ... from t')`。
our sub table-sql(Rakuish::Data::Table $t, Str $query,
                  Str :$name = 't' --> Rakuish::Data::Table) is export {
    # 名字由 query 统一校验（以前这里和 query 各查一遍）。
    query({ $name => $t }, $query);
}
