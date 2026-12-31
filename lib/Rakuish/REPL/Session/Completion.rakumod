# Rakuish::REPL::Session::Completion —— 补全层（0.151.0 / ADR-0065 / V-355）
#
# 搬走的 5 个方法：
#   completions（公开 API：CLI 的 get-completions 回调、LineEditor、t/10 / t/23 / t/25）
#   !session-name-completions / !method-completions / !completion-value / resolve-type
#
# 状态归属（ADR-0060 §3.2 / ADR-0064 §3：公开与否看「外部是否该看见」）：
#   @.out / @.history / @.decls / %.state / $.shell / $.engine 本来就是公开面；
#   类型缓存仍是 Session 的私有属性 —— role 经 self!type-cache 拿活容器读写。
#   缓存不能跟着搬：!eval-raku 出现新 use 时要整块作废，那句留在 Session。
#
# EVAL：resolve-type 要重放会话声明再解析类型名，走 Session 的
#   !eval-in-session（ADR-0062 §3：role 里 EVAL 会把用户声明落到 role 包名下）。
#
# 留在 Session：error-marks / !known-name / !path-names —— 错误态标红用，
#   与补全管线不共用状态（名字解析只是碰巧都读 @.decls）。
unit role Rakuish::REPL::Session::Completion;

# 1.58.0 / ADR-0112：单次补全返回的候选上限（放在 RPC 边界前，不是 Shell 内部）。
# 1.57.x 实测 `! ` 会返回整张 PATH 表（本机 1678 条）、`open-data('tmp/` 会返回
# 目录里全部 1740 个文件 —— 引擎要 JSON 编码、父进程跨管道解析、菜单再归一化，
# 每次停顿的 live 补全都在为几千条候选买单，而菜单只显示 8 行。公共前缀必须
# 在**完整候选集**上算完后再截断（否则截断可能把前缀算得过长）。
my constant COMPLETE-LIMIT = 200;

# 1.43.0 / ADR-0098：ArgComplete 是纯词法小模块（不 use Doc/Shell/SQL 等补全子图，零 IO），
# 放在本 role 顶层 use 保证方法内全限定名编译期即绑定；role 本身由 Session 懒组合，
# 首次补全才加载，因此不进 `-e` 与非补全会话的启动路径。
use Rakuish::REPL::ArgComplete;

# 1.33.1 / Phase 2：补全辅助模块（Complete / Methods / SqlComplete）按需加载 ——
# 删顶层 use，在用到它们的方法内 require + 全限定调用。`-e` / 普通 REPL
# 不再为这棵补全子图买单。

# 1.3.1：常用动态变量 / 环境哈希。此前 `$*` 一个候选都没有 —— 这些名字不在
# %.state 里（不是用户 my 的），却几乎每个会话都要用。只补上面这批，
# 不做完整 SETTING 扫描（那要枚举编译器内部，代价与噪音都不值）。
my constant DYNAMIC-VARS =
    <$*IN $*OUT $*ERR $*CWD $*PROGRAM $*EXECUTABLE $*KERNEL $*VM
     $*DISTRO $*RAKU $*PID $*TZ $*HOME $*TMPDIR $*USER $*SPEC $*PERL
     $*REPO $*COLLATION $*RAKUISH-SYS @*ARGS %*ENV>;

# `&` 后面同样值得补常用内建 sub（它们不在 @.decls 里）。
# 1.41.0 / ADR-0096：CORE 名单收口到 Session!core-sub-names（单一真值，供名字
# 补全与引擎预热内省签名共用），并并入成功 `use` 收集到的导出 sub。

method completions(Str $line, Int $pos, :@history-hint --> List) {
    require Rakuish::REPL::Complete;
    require Rakuish::REPL::SqlComplete;
    # In[n] / Out[n] 引用补全（V-285 / V-322）：两者长度不同 —— `In` 是输入
    # 历史（含失败格与会话命令），`Out` 只记成功结果，所以分开传。
    my @refs = Rakuish::REPL::Complete::in-out-completions($line, $pos, @.out.elems,
                                  :in-count(@.history.elems));
    return @refs.List if @refs.elems;

    # 0.107.0 / V-298：`$obj.` / `Type::Name.` 的方法名补全。命中就接管，
    # 不再往 Shell 走（Shell 对含 `$` 的前缀本来就返回空）。
    my @meth = self!method-completions($line, $pos);
    return @meth.List if @meth.elems;

    # 1.39.0 / ADR-0094 / V-431：DSL 调用里的参数名与枚举值（`ls(` → `:all` …、
    # `:type<` → `bar`）。命中就接管；不在 DSL 调用里、或在字符串/嵌套结构
    # 内返回空，下面的 SQL / 路径 / 会话名字照常工作。与 `doc dsl` 同源
    # （Rakuish::Doc 的 DSL 目录），首次用到才加载该模块（进程内缓存一次）。
    require Rakuish::REPL::DslComplete;
    my @dsl = Rakuish::REPL::DslComplete::dsl-completions($line, $pos);
    return @dsl.List if @dsl.elems;

    # 1.43.0 / ADR-0098 / V-446（1.44.0 / ADR-0099 扩展多重载候选列表）：普通函数参数补全
    # （会话 sub / use 导入 sub / CORE 预热表）。排在 DslComplete 之后，不抢 DSL 的枚举值与
    # 目录签名；只读引擎内存签名表（!sub-sig-for / !sub-sigs-for），零 EVAL、零内省。
    # 命中即返回完整替换前缀，与 DslComplete 同一口径。
    my @arg = Rakuish::REPL::ArgComplete::arg-completions(
        $line, $pos, -> Str $n { self!sub-sig-for($n) },
        :sigs-of(-> Str $n { self!sub-sigs-for($n) }));
    return @arg.List if @arg.elems;

    # SQL 字符串上下文优先（纯函数、engine 缺失/异常时返回空）。
    my @sql = Rakuish::REPL::SqlComplete::sql-completions($line, $pos, :engine($.engine));
    return @sql.head(COMPLETE-LIMIT).List if @sql.elems;

    # 1.39.0 / ADR-0094：`describe('表名` → 会话 Engine 的表名（与 SQL 补全的
    # 表名取值同源）。必须排在字符串路径补全之前 —— 否则同名文件会抢走候选。
    my @tbl = Rakuish::REPL::DslComplete::dsl-table-completions($line, $pos,
                                                               :engine($.engine));
    return @tbl.head(COMPLETE-LIMIT).List if @tbl.elems;

    # 0.156.0 / V-364：字符串字面量里的路径（`open-data('tmp/`）。
    # Shell 对含引号的前缀返回空，这里把引号之后的部分当路径补，并把引号
    # 原样拼回去。只认单引号 —— 双引号里 `$var/` 会插值，候选全是幻觉。
    # 1.0.2：`!` 行不走这里 —— Shell 已能补引号内路径并补上收尾引号，
    # 这里抢先接管会丢掉收尾引号（`! cat 'a.t` 补成 `! cat 'a.txt`）。
    my @str-path = $line.starts-with('!')
        ?? ()
        !! self!string-path-prefix($line, $pos);
    if @str-path.elems {
        my @c = $.shell.path-completions(@str-path[1], :before(@str-path[0]));
        if @c.elems {
            # 1.58.0 / ADR-0112：大目录先按完整候选算公共前缀，再截断返回；
            # 否则 1740 个文件整包过 RPC，菜单和父侧归一化都要为它买单。
            if @c.elems > 1 {
                my Str $cp = Rakuish::REPL::Complete::common-prefix(@c);
                my Str $typed = $line.substr(0, $pos min $line.chars);
                @c = ($cp, |@c) if $cp.chars > $typed.chars
                                && !@c.first({ .Str eq $cp });
            }
            return @c.head(COMPLETE-LIMIT).List;
        }
    }

    # 0.127.0 / §4.7：会话名字补全（变量 / sub / class / 模块名）+ Shell 补全合并。
    # 会话名字在前（用户声明的优先），Shell 命令/路径在后，统一去重。
    my @names = self!session-name-completions($line, $pos);
    my @shell = $.shell.completions($line, $pos).List;
    # 0.154.0 / V-358：这里必须两个都带 `|`。写成 `(@names, |@shell)` 时
    # @names 不会被展平——候选表首位会是一个 Array（如 ["class","constant"]），
    # 编辑器把它插进输入行就成了 `class constant`。实测：`my @x=<a b>; (@x, |@y)`
    # 得到 `(["a","b"], ...)`。
    my @c = (|@names, |@shell).grep({ .defined && .Str.chars }).unique(:as(*.Str));

    # 1.49.0 / P1：合并候选按来源优先级稳定排序（越小越靠前）。
    # 旧实现依赖「@names 先拼 @shell」的位置巧合，Shell 侧命令/路径混在一起；
    # 显式排序锁定「会话声明 > 名字类 > 命令 > 路径」，菜单第一屏永远是用户
    # 最可能想要的那批。只影响顺序，不影响可补全集合。
    #
    # 1.58.0（WSL/Windows 真 REPL 实测）：再叠一层「用户历史用过的词优先」。
    # `! <Tab>` 原本按字母序返回整张 PATH，截断 200 后第一屏全是 `7z` /
    # 交叉编译器，`git`/`raku` 反而进不来；历史里用过的命令提到最前，既符合
    # 手感，又保证截断前不会把它们切掉。
    if @c.elems > 1 {
        my @hist = @history-hint.elems ?? @history-hint.List !! @.history.List;
        if @hist.elems {
            my %hr = self!history-ranks(@hist);
            my @ranked = @c.kv.map(-> $idx, $cand {
                my Str $c = $cand.Str;
                my Str $trim = $c.trim.lc;
                my Str $key = self!cand-history-key($c);
                my $ev = %hr<exact>{$trim};
                my Bool $exact = $ev.defined;
                my $rv = $key.chars ?? %hr<rec>{$key} !! Nil;
                my $fv = $key.chars ?? %hr<freq>{$key} !! Nil;
                my Int $rec = $rv.defined ?? $rv.Int !! 0;
                my Int $freq = $fv.defined ?? $fv.Int !! 0;
                my Bool $hit = $exact || $rec > 0;
                my Int $grp = $hit ?? 0 !! 1;
                my Int $ex  = $exact ?? 0 !! 1;
                my Int $r   = $hit ?? -$rec !! 0;
                my Int $f   = $hit ?? -$freq !! 0;
                [ $grp, $ex, $r, $f, self!cand-rank($c), $idx, $c ];
            }).List;
            @c = @ranked.sort({
                $^a[0] <=> $^b[0]
                || $^a[1] <=> $^b[1]
                || $^a[2] <=> $^b[2]
                || $^a[3] <=> $^b[3]
                || $^a[4] <=> $^b[4]
                || $^a[5] <=> $^b[5]
            }).map(*[6]).List;
        }
        else {
            my @ranked = @c.map({ [ self!cand-rank($_), $_ ] }).List;
            @c = @ranked.sort({ $^a[0] <=> $^b[0] }).map(*[1]).List;
        }
    }

    # 公共前缀优先（V-278）：多候选共享更长前缀时，Tab 序列首位放前缀
    # 补全（首位无尾随空格），其后才是逐个候选——等价 fish 的「先补最长
    # 公共前缀」。上游 do-complete 按序循环，不动它的循环逻辑。
    if @c.elems > 1 {
        my Str $cp = Rakuish::REPL::Complete::common-prefix(@c);
        my Str $typed = $line.substr(0, $pos min $line.chars);
        @c = ($cp, |@c) if $cp.chars > $typed.chars
                        && !@c.first({ .Str eq $cp });
    }
    # 1.58.0 / ADR-0112：公共前缀已算完 → 保序截断到 RPC/菜单可承受的规模。
    # 公共前缀项排在首位，截断不会丢它。
    @c = @c.head(COMPLETE-LIMIT).List;
    @c;
}

# 候选来源优先级：0 = 会话用户声明 / 变量（裸标识符），1 = 其它名字类
# （内置 sub / DSL / 类型），2 = Shell 命令（候选带尾随空格），3 = 路径
# （含 / 或 \）。排序只在合并层做一次，O(n) 代价可忽略。
method !cand-rank(Str $c --> Int) {
    return 3 if $c.contains('/') || $c.contains('\\');
    return 2 if $c.ends-with(' ');
    return 0 if $c ~~ /^ <[A..Za..z_$@%&]> <[\w\-'*]>* [ '::' <[\w\-'*]>* ]* $/;
    return 1;
}

# 历史行 / 候选 → 命令词。`! git status` 取 `git`，`open-data('x` 取
# `open-data`；取不到（路径、纯符号）返回空串不参与历史加权。
method !cand-history-key(Str $s --> Str) {
    my Str $t = $s.trim;
    $t = $t.subst(/^ '!'+ \s*/, '');
    my Str $first = ($t.split(/\s+/, 2))[0] // '';
    $first = $first.subst(/^ <[ ' " ]> /, '');
    return ~$0.lc if $first ~~ /^ (<[\w\-]>+) /;
    ''
}

# 历史末段（旧→新）→ 精确整行 / 命令词最近下标 / 频次。下标越大越新。
method !history-ranks(@lines --> Hash) {
    my %rec; my %freq; my %exact;
    my Int $i = 0;
    for @lines -> $ln {
        my Str $raw = $ln.Str.trim;
        $i++;
        next unless $raw.chars;
        %exact{$raw.lc} = $i;
        my Str $k = self!cand-history-key($raw);
        if $k.chars {
            %rec{$k} = $i;
            %freq{$k} = (%freq{$k} // 0) + 1;
        }
    }
    %( :%rec, :%freq, :%exact );
}

# 0.156.0 / V-364：光标前的「未闭合单引号」前缀。
# 返回 (引号之前含引号的原文, 引号之后的片段)；不在字符串里、或用双引号
# （会插值 $var/...，补出来全是错的）、或片段里有空白（多半是句子不是路径）
# 都返回空列表。
method !string-path-prefix(Str $line, Int $pos --> List) {
    my Str $pre = $line.substr(0, $pos min $line.chars);
    my Int $open = -1;
    my Bool $in = False;
    my Int $i = 0;
    my @ch = $pre.comb;
    while $i < @ch.elems {
        my Str $c = @ch[$i];
        if $c eq '"' { return () }                 # 双引号字符串：不猜
        if $c eq q{'} {
            if $in { $in = False; $open = -1 }
            else   { $in = True;  $open = $i }
        }
        $i++;
    }
    return () unless $in && $open >= 0;
    my Str $frag = $pre.substr($open + 1);
    return () if $frag ~~ /\s/;
    ($pre.substr(0, $open + 1), $frag).List;
}

# ── 会话名字补全（0.127.0 / §4.7）──────────────────────────────────────
# 来源：%.state（变量，含 sigil）、@.decls（sub/class/role/grammar/constant/enum/subset/use）。
# 只补全「用户自己声明过的」名字 —— 比 Jedi/raku-lang server 窄，但零外部依赖。
method !session-name-completions(Str $line, Int $pos --> List) {
    require Rakuish::REPL::Complete;
    my Str $prefix = $line.substr(0, $pos min $line.chars);
    return () unless $prefix.chars;

    # `! cmd` / `!!cmd` 是外部命令模式：候选由 Shell 提供（PATH 可执行文件、
    # 路径、选项）。此前这里把 `! r` 里的 r 当 Raku 标识符，补出 `! return`、
    # `! repeat` 之类内置名混进可执行文件菜单（真实 PTY 实测）。
    return () if $prefix.trim-leading.starts-with('!');

    # ── 上下文 1：`use XXX` → 模块名补全 ──
    if $prefix ~~ /^ use \s+ (\S*) $/ {
        my Str $frag = ~$0;
        my @mods;
        for @.decls -> $d {
            next unless ($d<key> // '') ~~ /^ use:/;
            my Str $src = ~($d<src> // '');
            if $src ~~ /^ use \s+ (\w+ [ '::' \w+ ]*) \s* ';'? \s* $/ {
                push @mods, ~$0;
            }
        }
        # 加上已加载的 Raku 内置模块（CORE 里能 resolve 的）
        my @core-mods = <JSON::Fast DB::DuckDB Duckula CSV::Fast HTTP::Tiny
                         Text::Table Digest::SHA Math::Complex
                         NativeCall Terminal::ANSIColor>;
        push @mods, |@core-mods;
        # 1.3.1：前缀零命中时退回子序列（`use JSN` → JSON::Fast），
        # 大小写不敏感（`use json` 同样命中）。
        my @filtered = Rakuish::REPL::Complete::fuzzy-words($frag, @mods.unique.List, :limit(50));
        return (@filtered.map({ "use $_" })).List if @filtered.elems;
        return ();
    }

    # 行首是 Rakuish 命令时（`ls pkg/al`、`rm -r`），参数位交给 Shell 的
    # 路径 / 选项补全，不把会话名字混进去。
    my Str $first = ($prefix.trim-leading.split(/\s+/, 2))[0] // '';
    return () if $prefix ~~ /\s/ && $.shell.command-names.first($first).defined;

    # 光标前的「当前词」：从光标回扫标识符字符（含 `::` 与 `-`），紧贴的
    # sigil 一并算进来。补全只针对这个词，因此 `say $al` / `my $b = $al`
    # 这种行中间的位置也能补 —— 返回值是「词前文本 + 候选」的整段前缀，
    # 与 Shell / 方法名 / SQL 补全的口径一致（LineEditor 替换 0..光标）。
    my @c = $prefix.comb;
    my Int $i = @c.elems;
    $i-- while $i > 0 && @c[$i - 1] ~~ /<[A..Z a..z 0..9 _ \- ' : *]>/;
    my Str $tok = @c[$i ..^ @c.elems].join;
    if $i > 0 && @c[$i - 1] ~~ /<[$@%&]>/ {
        $i--;
        $tok = @c[$i] ~ $tok;
    }
    my Str $head = @c[0 ..^ $i].join;
    return () unless $tok.chars;

    # ── 上下文 2：sigil + 名字 → 变量 / &sub / $* 动态变量补全 ──
    if $tok ~~ /^ (<[$@%&]>) (<[\w\-*]>*) $/ {
        my Str $sigil = ~$0;
        my @out;
        # %.state 里的变量已经带 sigil
        push @out, |%.state.keys.grep({ .starts-with($sigil) });
        # 1.3.1：`$*` / `@*` / `%*` 动态变量不在 state 里，单独补
        push @out, |DYNAMIC-VARS.grep({ .starts-with($sigil) });
        # sub 名加 & 前缀（Raku sub 可以 &name() 调用）；内建 sub 也补上
        if $sigil eq '&' {
            push @out, |self!core-sub-names.map({ "&$_" });
            push @out, |self!use-sub-names.map({ "&$_" });
            for @.decls.grep({ ($_<key> // '') ~~ /^ sub:/ }) -> $d {
                # 1.41.0 / ADR-0096：key 形如 `sub:my-foo`，\w 不含 '-' 会漏连字符 sub；
                # 按第一个 ':' 之后取全名，同时兼容 `::` 限定名。
                my Str $k = ($d<key> // '').Str;
                my Int $ci = $k.index(':');
                next if $ci < 0;
                my Str $n = $k.substr($ci + 1);
                next unless $n.chars;
                push @out, "&$n";
            }
        }
        # 1.3.1：大小写不敏感；前缀零命中时退回子序列
        my @picked = Rakuish::REPL::Complete::fuzzy-words($tok, @out.unique.List, :limit(50));
        return @picked.map({ $head ~ $_ }).List if @picked.elems;
        return ();
    }

    # ── 上下文 3：普通标识符 → sub/class/role/grammar/constant/enum/subset + 变量名（去 sigil）──
    if $tok ~~ /^ <[A..Z a..z _]> <[\w\-]>* [ '::' <[\w\-]>* ]* $/ {
        my Str $frag = $tok;
        # 用户自己的名字（声明 / 变量 / use 过的模块）与内置名单分开收集：
        # 前缀命中保持大小写敏感，避免 `cd` 被内置 `Cwd` 抢走 Shell 的候选。
        my @user;
        my @builtin;
        # 声明过的类型 / 例程 / 常量
        for @.decls -> $d {
            my Str $k = ~($d<key> // '');
            next if $k ~~ /^ use:/;
            my Int $ci = $k.index(':');
            next if $ci < 0;
            my Str $n = $k.substr($ci + 1);
            next unless $n.chars;
            push @user, $n;
        }
        # 变量名（去 sigil 后匹配，如 $alice → alice）
        for %.state.keys -> $k {
            my Str $n = $k ~~ /^ (<[$@%&]>) (\S+) $/ ?? ~$1 !! next;
            push @user, $n;
        }
        # 已 use 的模块名（JSON::Fast, DB::DuckDB ...）—— 支持 bare 标识符
        for @.decls -> $d {
            next unless ($d<key> // '') ~~ /^ use:/;
            my Str $src = ~($d<src> // '');
            if $src ~~ /^ use \s+ (\w+ [ '::' \w+ ]*) / {
                push @user, ~$0;
            }
        }
        # Raku 内置模块（和 use 上下文一致的那批）
        my @core-mods = <JSON::Fast DB::DuckDB Duckula CSV::Fast HTTP::Tiny
                         Text::Table Digest::SHA Math::Complex
                         NativeCall Terminal::ANSIColor>;
        push @builtin, |@core-mods;
        # Raku 内置例程（top 常用的几十条，不然全列出来 100+ 条噪音）
        my @builtins = <say print note warn put dd die exit return
                        prompt slurp spurt open close run
                        if elsif else for while until repeat loop
                        given when where my our constant state has method sub
                        class role grammar subset enum multi
                        use require import
                        True False Nil Any Mu Bool
                        Int Str Num Rat Complex
                        Array Hash List Seq Range Bag Set
                        IO Path Cwd Env>;
        push @builtin, |@builtins;
        # 1.41.0 / ADR-0096：已核验的 CORE sub 名单 + 本进程安全点收集的 `use`
        # 导出 sub 名（只读内存哈希，零 EVAL、零 IO）。仍走下面的 Shell 同名过滤。
        push @builtin, |self!core-sub-names;
        push @builtin, |self!use-sub-names;
        # 1.39.0 / ADR-0094：DSL 导出的 sub 名（`bind-ses<Tab>` → `bind-session`）。
        # 与 Shell 命令同名的（`ls` / `read` / `write` …）照样走下面的命令过滤：
        # 命令位补的是带空格的 `ls `，写函数调用时用户会敲 `(`，那时由
        # DslComplete 的参数补全接管。
        require Rakuish::REPL::DslComplete;
        push @builtin, |Rakuish::REPL::DslComplete::dsl-sub-names();
        # 1.3.1：与 Rakuish 命令同名的内置名（`run` / `open`）交给 Shell ——
        # 它补的是带尾随空格的命令形态（`run `），会话名这里抢先会得到不带
        # 空格的 `run`，`ru<Tab>` 的首位就不再是命令。
        my $cmd-set = $.shell.command-names.Set;
        @builtin = @builtin.grep({ !$cmd-set{$_} });

        # 1.58.0 / ADR-0112：不排序 —— @builtin 的构造顺序本身就是优先级
        # （say/print/… 常用例程在前，CORE 名单里也按常用度排）。旧 `.sort`
        # 把 `s` 补成 samecase/samemark/say、把 `p` 补成 pairs/pick/pop/print，
        # 让最常用的名字沉到菜单第一屏之外。
        my @prefix = (|@user, |@builtin).grep({ .starts-with($frag) }).unique;
        return @prefix.map({ $head ~ $_ }).List if @prefix.elems;

        # 1.46.0 / ADR-0101（P3 模糊补全调优）：前缀零命中时，模糊回退扩到
        # 「用户自己的名字 + 过滤后的内置名单」。内置名单在上面已经按
        # `$cmd-set`（Shell command-names）剔除同名项，因此 `cd` / `run` /
        # `open` / `ls` 等命令位依然只由 Shell 给出，不会被内建例程抢走。
        # 但「近似名」仍可能截胡 Shell 命令（如 `cd` 子序列命中 `chdir`、
        # `ru` 模糊命中 `round`/`reduce`）：故在行首命令位（`$head` 仅空白）且
        # Shell 命令名本身有 fuzzy-words 命中时，本分支让位给 Shell 候选；
        # `sbtr` / `json` 这类 Shell 命令零命中的片段仍照常回退内置/用户名。
        if !$head.trim.chars {
            my @cmd-hits = Rakuish::REPL::Complete::fuzzy-words(
                $frag, $.shell.command-names.List);
            return () if @cmd-hits.elems;
        }
        my @picked = Rakuish::REPL::Complete::fuzzy-words(
            $frag, (|@user, |@builtin).unique.List, :limit(60));
        return @picked.map({ $head ~ $_ }).List if @picked.elems;
        return ();
    }

    ();
}

# ── 方法名补全（0.107.0 / V-298）─────────────────────────────────────
# `$db.` / `DB::DuckDB.` 之后 Tab 出方法名。解析规则在 Methods（纯函数），
# 取值和类型解析在这里：只有会话知道 %.state、@.out 和已 use 的模块。
method !method-completions(Str $line, Int $pos --> List) {
    require Rakuish::REPL::Complete;
    require Rakuish::REPL::Methods;
    my %ctx = Rakuish::REPL::Methods::method-context($line, $pos);
    return () unless %ctx<target>:exists;

    my Str $target = %ctx<target>.Str;
    my $obj = self!completion-value($target);
    my @names = Rakuish::REPL::Methods::method-names($obj);
    return () unless @names.elems;

    # 类型对象本身 `.defined` 为假，但方法表是有效的；只有 Any / Mu 这种
    # 「没有值」的占位才不该给补全（否则 `$未赋值.` 会刷一屏 Mu 的方法）。
    unless $obj.defined {
        my Str $tn = (try { $obj.^name.Str }) // '';
        return () if $tn eq 'Any' || $tn eq 'Mu';
    }

    @names = Rakuish::REPL::Methods::filter-names(@names, %ctx<frag>.Str);
    return () unless @names.elems;

    my Str $base = (%ctx<head>.Str) ~ $target ~ '.';
    my @out = @names.head(120).map({ $base ~ $_ });

    # 与 Shell 的口径一致：多候选时把公共前缀放首位（V-278）；
    # 前缀恰好等于某个候选时不重复塞一份。
    if @out.elems > 1 {
        my Str $cp = Rakuish::REPL::Complete::common-prefix(@out);
        my Str $typed = $line.substr(0, $pos min $line.chars);
        @out = ($cp, |@out) if $cp.chars > $typed.chars
                            && !@out.first({ .Str eq $cp });
    }
    @out.List;
}

# 目标值：跨格变量 / 结果引用走会话状态，类型名走 resolve-type。
method !completion-value(Str $target --> Any) {
    return %.state{$target} if %.state{$target}:exists;
    return (@.out.elems ?? @.out[*-1] !! Any) if $target eq '_';
    # 与显示口径一致：显示 `Out[n]` 对应 @.out[n-1]（EVAL 里给用户看到的
    # `Out` 是 `(Any, |@.out)`，前面的 Any 只是占位）。
    # `In[n]` 是输入历史、没有值，不参与方法补全。
    if $target ~~ /^ 'Out' '[' (\d+) ']' $/ {
        my Int $n = +$0;
        return ($n >= 1 && $n <= @.out.elems) ?? @.out[$n - 1] !! Any;
    }
    self.resolve-type($target);
}

# 名字 → 类型对象。必须在 EVAL 里解析：`::("DB::DuckDB")` 是**相对包名**
# 查找，方法自身的编译单元看不到 EVAL 里 use 进来的符号（实测返回 Nil）。
# 所以把已有的 use 行连同名字一起 EVAL 一次；结果按名字缓存（约 4ms/次），
# 新增 use 时整块清缓存。
method resolve-type(Str $name --> Any) {
    my %cache := self!type-cache;   # Session 里那个私有缓存的活容器
    return %cache{$name} if %cache{$name}:exists;
    my $v = Any;
    if $name ~~ /^ <[A..Z]> <[\w-]>* [ '::' <[\w-]>+ ]* $/ {
        # 0.108.0：prelude 从「只重放 use」扩到「重放全部声明」——
        # 本会话里 `class Box {}` 之后，`Box.<Tab>` 和 `Box?` 都要能用。
        # 失败的声明在 try 里静默，和以前一样退化成 Any（不给候选）。
        my @pre = @.decls.map({ (.<src> // '').Str }).grep({ .chars });
        my Str $prelude = @pre.map(-> $s {
            $s ~~ /^ use \s / && !$s.trim-trailing.ends-with(';') ?? $s ~ ';' !! $s
        }).join("\n");
        # 不能用 `//` 兜底：类型对象本身 `.defined` 为假，会被直接吞成 Any。
        my $r = Any;
        try { $r = self!eval-in-session("no worries; do \{ $prelude \n do \{ $name } \n }") }
        $v = $r unless $r.WHAT.^name eq 'Nil';
    }
    %cache{$name} = $v;
    $v;
}
