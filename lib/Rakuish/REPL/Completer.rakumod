unit module Rakuish::REPL::Completer;

# ══════════════════════════════════════════════════════════════════
# TAB 补全（设计文档 §8.1 / §14）
# ══════════════════════════════════════════════════════════════════
#
# 0.27.2 起本模块**持有实现**（原先只是往 Rakuish::Loop 转发的门面）。
# 补全要回答的只有一件事：「光标左边这个碎片，可能是什么」——
#   `$x`  → 用户变量（扫描当前会话源码里的声明）
#   `foo` → 内建 / 别名 / PATH 里的可执行 / 用户例程
#   `./a` → 文件系统里的路径
#   `run '…'` 首参 → 只给命令名，不给文件
# 判据从"猜"改成"看上下文"，所以这里有一堆窗口扫描（scan-scope /
# decl-at / ident-at）：只认**当前会话里真实出现过**的声明。
#
# 依赖方向：Completer → {Builtins, Eval, Shell::Platform, REPL::Dispatcher}，
# **不依赖 Loop**（Loop 反过来 use 本模块）。这么切是为了让补全能被单测
# 直接驱动，不需要起一个 REPL。

use Rakuish::Builtins;          # builtin-names / %ALIASES
use Rakuish::Eval;              # store-keys（%STORE 的键）
use Rakuish::Shell::Platform;   # env-path / path-sep / is-exec
use Rakuish::REPL::Dispatcher;  # $MAGIC-PREFIX / $SHELL-PREFIX / $BACKTICK

# ── Raku 侧补全：关键字 + 作用域变量 ────────────────────────────────
# complete-at 是被 Prompt 以**固定签名** (line, pos) 回调的，拿不到 drive 里
# 那个 LexState 实例。所以用模块级 $SCOPE-SOURCE 做通道：drive 每次求值后把
# LexState.accum 同步过来；补全时按需解析并缓存（源码没变就不重扫）。
#
# 为什么**不做前缀缩写**给 magic 的教训同样适用于这里：kind-of 靠全名门控
# 来保护 `%STORE` / `%h<k>` 这类用户哈希不被误判，所以补全只在明确语境
# （行首无前缀 = Raku）里加关键字，不会去猜 `%` 后面是什么。

our Str $SCOPE-SOURCE is export = q{};
our Str $SCOPE-PARSED = "\x00";     # 哨兵：与 $SCOPE-SOURCE 不等 → 首次必解析
our $SCOPE-VARS is export = ();      # List，带 sigil 的变量名
our $SCOPE-SUBS  is export = ();     # List，用户定义的例程名

# 常用关键字 / 类型 / 内建子（裸名补全用）。刻意保持精选：全量关键字表
# 会让补全列表变成噪声，而 REPL 里高频的就是这些。
our @RAKU-KEYWORDS = <
    if else elsif unless with without orelse
    given when default
    for loop while until repeat do
    my our state has does class role enum grammar token rule regex proto
    sub method multi submethod constant
    return last next redo try CATCH
    use need
    say put print get prompt
    die warn note fail
    is also but temp leave
    Int Num Str Bool Complex Rat List Array Hash Seq Map Pair Range Junction
    Callable Any Nil True False Whatever Star
>;

sub is-sigil(Str $c --> Bool) { $c eq q{$} || $c eq q{@} || $c eq q{%} }

# 从 $src 的 $k 处读一个标识符 → (名字, 结束下标)；不是标识符返回 ()。
# 用一次正则定位而不是逐字符 while：累积缓冲可能很长，逐字符测试在两个
# 实现上都明显慢。
#
# 刻意只用 \w，**不**把 '-' / '\'' 放进字符类，两个原因（都实测踩过）：
#   1. 字符类里的**裸撇号会被 Raku 当成引号构造的起点**，于是正则扫到后面
#      某个 ' 才闭合 → 报 "couldn't find final \""，而错误位置指向几百行
#      之后一个无辜的注释，极难定位（踩过一次，报在 `# ... ('$name')` 上）。
#   2. 写成 `\w\x27\-` 或 `\w\-` 能过编译，但两后端都**匹配全失败**
#      （MoarVM 报 "Unrecognized regex metacharacter -"，rakupp 静默不匹配）。
# 只用 \w 也更贴合 Raku 语义：`$foo-bar` 本来就是 `$foo - bar`（减法），
# 不是一个叫 foo-bar 的变量。
sub ident-at(Str $src, Int $k --> List) {
    return () if $k < 0 or $k >= $src.chars;
    my $m = $src.substr($k).match(/^ [\w]+ /);
    return () unless $m;
    my $name = $m.Str;
    ($name, $k + $name.chars)
}

# 声明名提取：从声明关键字**之后**的位置找出它声明的名字。
# 覆盖 my $x / my Int $x / my $!p / my $.attr / my ($a, @b)。
sub decl-at(Str $src, Int $from --> List) {
    my $n = $src.chars;
    my $k = $from;
    $k++ while $k < $n and $src.substr($k, 1) ~~ /\s/;
    return () if $k >= $n;

    # 解构：括号内逐个抓 sigil+名字
    if $src.substr($k, 1) eq q{(} {
        my @names;
        my $depth = 0;
        while $k < $n {
            my $d = $src.substr($k, 1);
            $depth++ if $d eq q{(};
            if $d eq q{)} {
                $depth--;
                last if $depth == 0;
            }
            if $depth >= 1 and is-sigil($d) {
                my $m = $k + 1;
                $m++ while $m < $n
                       and ($src.substr($m, 1) eq q{!} or $src.substr($m, 1) eq q{:});
                my @id = ident-at($src, $m);
                if @id.elems >= 2 {
                    @names.push: $d ~ @id[0];
                    $k = @id[1];
                    next;
                }
            }
            $k++;
        }
        return @names.List;
    }

    # 带类型：my Int $x —— 跳过类型标识符后若跟 sigil 才算声明
    my @t = ident-at($src, $k);
    if @t.elems >= 2 {
        my $after = @t[1];
        $after++ while $after < $n and $src.substr($after, 1) ~~ /\s/;
        $k = $after if $after < $n and is-sigil($src.substr($after, 1));
    }

    return () if $k >= $n or not is-sigil($src.substr($k, 1));
    my $m = $k + 1;
    $m++ while $m < $n
           and ($src.substr($m, 1) eq q{!} or $src.substr($m, 1) eq q{:});
    my @id = ident-at($src, $m);
    return () unless @id.elems >= 2;
    ($src.substr($k, 1) ~ @id[0]).List
}

# 词法感知扫描已求值源码，抽出「声明过的名字」。
# 跳过 '...' / "..." / # 注释：累积缓冲里注释很常见，不跳过会把注释里
# 的 my/$ 当成声明，产生幽灵补全。
our sub scan-scope(Str $src --> Hash) is export {
    my %vars; my %subs;
    my $n = $src.chars;
    my $i = 0;
    my $st = 0;                     # 0 normal | 1 '...' | 2 "..." | 3 # 注释
    my $SQ = chr(39); my $DQ = chr(34);
    my $DECL = <my our state has>;
    my $METH = <sub method>;

    while $i < $n {
        my $c = $src.substr($i, 1);
        if $st == 3 { $st = 0 if $c eq "\n"; $i++; next }
        if $st != 0 {
            $i++;
            if $st == 1 and $c eq $SQ {
                # 单引号串里 '' 是转义
                if $i < $n and $src.substr($i, 1) eq $SQ { $i++ }
                else { $st = 0 }
            }
            elsif $st == 2 and $c eq $DQ { $st = 0 }
            next;
        }
        if $c eq $SQ { $st = 1; $i++; next }
        if $c eq $DQ { $st = 2; $i++; next }
        if $c eq q{#}  { $st = 3; $i++; next }

        if $c ~~ /\w/ {
            my @id = ident-at($src, $i);
            if @id.elems >= 2 {
                my $w = @id[0];
                if $w (elem) $DECL {
                    %vars{$_} = 1 for decl-at($src, @id[1]);
                }
                elsif $w (elem) $METH {
                    my $j = @id[1];
                    $j++ while $j < $n and $src.substr($j, 1) ~~ /\s/;
                    my @nm = ident-at($src, $j);
                    %subs{@nm[0]} = 1 if @nm.elems >= 2;
                }
                $i = @id[1];
                next;
            }
        }
        $i++;
    }
    { vars => %vars.keys.sort.List, subs => %subs.keys.sort.List }
}

our sub scope-refresh() is export {
    return if $SCOPE-SOURCE eq $SCOPE-PARSED;
    my $h = scan-scope($SCOPE-SOURCE);
    $SCOPE-VARS = $h<vars>;
    $SCOPE-SUBS  = $h<subs>;
    $SCOPE-PARSED = $SCOPE-SOURCE;
}

# 作用域变量补全：sigil='$' prefix='na' → ('$name')
our sub raku-var-names(Str $sigil, Str $prefix --> List) is export {
    scope-refresh();
    my @hit = $SCOPE-VARS.grep(*.starts-with($sigil));
    @hit = @hit.grep(*.substr(1).starts-with($prefix)) if $prefix.chars;
    # %STORE 是跨格状态的主入口，值得能补出来
    if $sigil eq q{%} and q{STORE}.starts-with($prefix)
       and not @hit.grep(* eq q{%STORE}).elems {
        @hit.push: q{%STORE};
    }
    @hit.sort.List
}

# 用户定义的例程名（裸名）
our sub user-names(Str $prefix --> List) is export {
    scope-refresh();
    my @hit = $SCOPE-SUBS.grep(*.starts-with($prefix)) if $prefix.chars;
    @hit = $SCOPE-SUBS unless $prefix.chars;
    @hit.sort.List
}

our sub raku-keywords(Str $prefix --> List) is export {
    my @hit = @RAKU-KEYWORDS;
    @hit = @hit.grep(*.starts-with($prefix)) if $prefix.chars;
    @hit.sort.List
}

# 路径补全的引号处理。含空格或元字符的路径直接插进命令行会破：实测目录
# 里有 `a file with space.txt` 时，补全 `/tmp/rk comp dir/a fi` **返回空候选**
# （用户已经敲了带空格的前缀，匹配不上任何文件名），而 bash/zsh/fish 都会补成
# 引号包起来的形式。
#
# 用单引号：Raku 里只有 '' 需要转义，sh 里也是最安全的通用选择（双引号会让
# $ ` \ 继续被解释）。不需要引号的路径原样返回 —— 把普通路径也裹上引号会让
# 输出变丑，且 `change-dir` 之外的调用方未必剥引号。
our sub path-needs-quote(Str $p --> Bool) is export {
    # **不包含 `~`**：它几乎只出现在开头的屋目展开前缀，而包上引号会**阻止展开**
    # （即 `sh -c "'~/x'"` 不会展开），等于把好路径弄坏。它出现在其位时构成的异常
    # 可以用 `\` 转义，不应该由补全来代替。
    for $p.comb -> Str $c {
        return True if index(q{ '"\`$&|;<>(){}[]*?!$#}, $c).defined;
    }
    False
}

our sub quote-path(Str $p --> Str) is export {
    return $p unless path-needs-quote($p);
    q{'} ~ $p.subst(q{'}, q{''}, :g) ~ q{'}
}

# ── 补全的「词」边界 ───────────────────────────────────────
# 原来只用「最后一个空格」切词。这对**含空格的路径**是错的：实测
# `cat /tmp/rk dbg dir/pl` 被切成 `dir/pl` —— 变成相对路径、找错目录，
# 补全**一个候选都没有**（而 `/tmp/rk` 那一级是能补出来的）。
#
# 修法不是「换成另一种切法」（那会让 `say hello world` 把整行当成一个词），
# 而是**两个都试**：先按原来的空格切；只有在它**一个候选都没有**、且这一段
# 里含 `/`（说明确实在补路径）时，才再试把空格也算进词里的扩展版本。
# 用「有没有候选」来选，所以原本能补全的输入一个都不会退化。
our sub word-tries(Str $rest --> List) is export {
    # 返回每个元素为 Hash（prefix / word），**不是二元组**：实测这两个后端上
    # `my @a = ($x, $y).List` 会把完整 List **摊平**成两个字符串，取第一个就拿错了。
    # 另外**不能把 `{ ... }` 放在 `??` 后面**（Raku 会当成 Block/thunk 而不是 Hash）。
    my $sp = $rest.rindex(q{ });
    my @tries;
    my $word-start = $sp.defined ?? $sp + 1 !! 0;
    @tries.push: { prefix => $rest.substr(0, $word-start), word => $rest.substr($word-start) };

    # 后面再给出若干个「把空格也吃进词里」的扩展版本，交给调用方按「有没有候选」挑。
    # 只在整行出现路径分隔线时才尝试，否则纯多做无用事。
    return @tries unless $rest.contains(q{/});
    my $hard = q{;|&(){}[]`'=",$<>'};
    my $i = $word-start;
    my $n = 0;
    while $i > 0 and $n < 6 {
        # 跳过与当前词之间的空格
        my $seg-end = $i - 1;
        $seg-end-- while $seg-end > 0 and $rest.substr($seg-end, 1) eq q{ };
        last if $seg-end <= 0;
        # 从上一段的末尾左移到**它的起点**：每次恰好吞掉整个词。
        # （一开始逐字符左扫会停位错一格，吃掉了词尾那个字符。）
        my $k = $seg-end;
        $k-- while $k > 0
                 and $rest.substr($k, 1) ne q{ }
                 and not index($hard, $rest.substr($k, 1)).defined;
        last if $k <= 0;
        my $w = $rest.substr($k + 1);
        last if $w eq @tries[0]<word>;
        @tries.push: { prefix => $rest.substr(0, $k + 1), word => $w };
        $i = $k + 1;
        $n++;
    }
    @tries
}

# 按词收候选。返回 Hash: words=候选列表, is-path=哪些是文件路径。
# 「哪些是路径」必须精确标记：只有它们插入前才加引号，变量候选（$name/@rows）
# 加了引号就变成 '$name' 而归属错误。
our sub gather-candidates(Str $pc, Str $rest, Str $word, Bool $sp-def --> Hash) is export {
    my @words;
    my %is-path;

    if $pc eq $MAGIC-PREFIX {
        if $sp-def {
            my $cmd = $rest.words[0] // q{};
            my @f = ($cmd eq 'run' || $cmd eq 'load') ?? file-entries($word) !! ();
            @words = @f;
            %is-path{$_} = 1 for @f;
        }
        else {
            @words = <help time load quit run repl cd exit>;
        }
    }
    elsif $pc eq $SHELL-PREFIX {
        if $sp-def {
            @words = file-entries($word);
            %is-path{$_} = 1 for @words;
        }
        else {
            @words = command-candidates();
        }
    }
    else {
        # Raku 侧：作用域变量（$a/@rows/%h）+ 用户例程名 + 关键字。
        # 变量只在**带 sigil** 时补，裸词只补例程名/关键字 —— 这样
        # `%STORE{...}` 这类以 % 开头的 Raku 代码不会被关键字污染。
        my $c0 = $word.chars ?? $word.substr(0, 1) !! q{};
        my $rk = run-arg-kind($rest);
        if $rk eq 'cmd' {
            # `run 'xxx'` / `run-pipe 'xxx'` 的**首个参数**是命令名：
            # 候选 = PATH 命令 + 内建 + 别名，外加文件（脚本本身也能当命令跑）。
            # Raku 里裸词不是命令名（`run ls` 会被当成例程调用），所以这批
            # 候选**一律要加引号** —— 借 is-path 这个「插入前要引号」的通道。
            my @cmds = command-candidates();
            %is-path{$_} = 1 for @cmds;
            @words = @cmds;
            my @rf = file-entries($word);
            @words.append: @rf;
            %is-path{$_} = 1 for @rf;
            return { words => @words, is-path => %is-path };
        }
        if is-sigil($c0) {
            @words = raku-var-names($c0, $word.substr(1));
        }
        else {
            @words = user-names($word);
            @words.append: raku-keywords($word) if $word.chars;
        }
        @words.append: store-keys();
        my @f = file-entries($word);
        @words.append: @f;
        %is-path{$_} = 1 for @f;
    }

    { words => @words, is-path => %is-path }
}

our sub complete-at(Str $line, Int $where --> List) is export {
    # 锁制越界的光标位置：越界时 `substr` 会直接抛异常，整个补全崱崩了。
    my $pos = $where.defined ?? $where !! $line.chars;
    $pos = $line.chars if $pos > $line.chars;
    $pos = 0 if $pos < 0;
    my $head = $line.substr(0, $pos);
    my $post = $line.substr($pos);

    my $pc = q{};
    if $head.starts-with($MAGIC-PREFIX) { $pc = $MAGIC-PREFIX }
    elsif $head.starts-with($SHELL-PREFIX) { $pc = $SHELL-PREFIX }
    elsif $head.starts-with($BACKTICK) { $pc = $SHELL-PREFIX }   # 反引号走 shell 补全

    my $rest = $pc ?? $head.substr(1) !! $head;

    my $sp = $rest.rindex(q{ });

    my @out;
    for word-tries($rest) -> $t {
        my $pfx = $t<prefix>;
        my $w   = $t<word>;

        # 上文里可能已经敲了半个引号（`cat 'my fi`）。剥掉再匹配、输出时补回去
        # —— 以引号开头的词永远匹配不上任何文件名。
        my $pre-quote = q{};
        my $mw = $w;
        if $mw.starts-with(q{'}) or $mw.starts-with(q{"}) {
            $pre-quote = $mw.substr(0, 1);
            $mw = $mw.substr(1);
        }

        my $g = gather-candidates($pc, $rest, $mw, $sp.defined);

        # 候选遍历改成**按下标**：实测 `for $g<words> -> $c` 只迭代一次且拿到的是
        # 整个 Array（而 `.elems` 又是对的）。下标访问在两个后端上语义确定，不受这类容器奇异影响。
        # 参考不能搬迁到数组变量：`my @cand = <Array>` 在这两个后端上会把整个
        # Array 当成**一个元素**塞进去（已排锞三次）。用标量持有视图、下标访问。
        # 上文里是否已经有个未闭合的引号（`cat 'my fi`）。有的话当前面那个引号
        # 就是它自己，我们只补上**闭合**的那一个，不能再包一层引号出来
        # （否则会得到 `cat ''/path/with space.txt'` 的双引号。
        my $before = $pc ~ $pfx ~ $pre-quote;
        my $q = q{};
        if $before.chars {
            my $last = $before.substr($before.chars - 1, 1);
            $q = $last if $last eq q{'} or $last eq q{"};
        }

        my $cands = $g<words>;
        for ^$cands.elems -> $ci {
            my $c = $cands[$ci];
            next unless $c.starts-with($mw);
            # 只给**路径**加引号，且 `%magic` 分支不加：那里后面跟的是
            # `%load` / `%run` 自己要读的文件名，引号会被当成文件名的一部分。
            my $shown = $c;
            if $g<is-path>{$c} and $pc ne $MAGIC-PREFIX {
                $shown = $q.chars ?? ($c ~ $q) !! quote-path($c);
            }
            @out.push($before ~ $shown ~ $post);
        }

        # 第一种切法有候选就用它 —— 扩展切法只是**兜底**，所以原本能补全的
        # 输入不会因为这次改动退化。
        last if @out.elems;
    }
    @out.List
}

sub file-entries(Str $word --> List) {
    my ($dir-str, $base);
    my IO() $dir;
    if $word.starts-with('~') {
        # 家目录展开：~ 或 ~/... 都按绝对路径解析
        my $home = (%*ENV<HOME> // $*HOME).Str;
        my $rest = $word.substr(1);
        my $slash = $rest.rindex(q{/});
        if $slash.defined {
            $dir-str = '~' ~ $rest.substr(0, $slash + 1);
            $base = $rest.substr($slash + 1);
            $dir = ($home ~ $rest.substr(0, $slash + 1)).IO;
        }
        else {
            $dir-str = '~';
            $base = $rest;
            $dir = $home.IO;
        }
    }
    else {
        my $slash = $word.rindex(q{/});
        if $slash.defined {
            $dir-str = $word.substr(0, $slash + 1);
            $base = $word.substr($slash + 1);
        }
        else {
            $dir-str = q{};
            $base = $word;
        }
        # 绝对路径（/ 开头）直接当目录，不要被 $*CWD.add 吞掉
        $dir = $dir-str.starts-with('/') ?? $dir-str.IO
             !! ($dir-str eq q{} ?? $*CWD !! $*CWD.add($dir-str));
    }
    return () unless $dir.e && $dir.d;
    my @names = $dir.dir.map(*.basename).grep(*.starts-with($base));
    @names.map({ $dir-str ~ $_ }).List
}

# PATH 扫描结果缓存。补全每敲一个字符就会调一次，PATH 里常有几千个
# 可执行文件，每个都 stat 一遍会让补全明显发卡。
# 键用 **PATH 串**：`export PATH=…` 之后键变了，缓存自动失效，不用额外失效逻辑。
my %CMD-CACHE;

# 测试用：清掉缓存（`temp $*ENV<PATH>` 换目录后仍要重扫的场景）。
our sub reset-command-cache(--> Nil) is export {
    %CMD-CACHE = ();
    Nil
}

sub shell-command-names(--> List) {
    my $path = env-path();
    return %CMD-CACHE{$path}.List if %CMD-CACHE.EXISTS-KEY($path);
    my @dirs = $path.split(path-sep()).grep(*.chars);
    my %seen;
    for @dirs -> $d {
        my $p = $d.IO;
        next unless $p.e && $p.d;
        # WSL 默认会把 Windows 的 PATH 追加进来（/mnt/c/...），而 drvfs 上
        # **每个**文件都报 +x，光看可执行位会把几千个 .dll/.json 全算成命令。
        # 所以 /mnt/ 下的目录改用扩展名判定；原生 Linux 目录照旧看 +x。
        my $drvfs = $d.starts-with('/mnt/');
        for $p.dir -> $f {
            if $drvfs {
                next unless $f.f;
                my $ext = $f.extension // q{};
                next unless $ext eq q{} || $ext.lc (elem) <exe bat cmd com>;
                %seen{$f.basename} = 1;
                next;
            }
            my $ok = is-exec($f);
            next unless $ok ~~ Bool && $ok;
            %seen{$f.basename} = 1;
        }
    }
    my @names = %seen.keys.sort.List;
    %CMD-CACHE{$path} = @names;
    @names
}

# 命令名候选：PATH + 内建 + 别名（去重保序）。`!` 行首与 `run '…'` 首参共用。
our sub command-candidates(--> List) is export {
    my @c = shell-command-names();
    @c.append: builtin-names();
    @c.append: %ALIASES.keys.sort.List;
    @c.unique.List
}

# 当前词落在 `run` 的什么位置？
#   'cmd' = run / run-pipe 的**首个参数**（补命令名）
#   'arg' = 首参之后（只补路径）
#   ''    = 不在 run 参数里，走常规 Raku 补全
# 只看光标**之前**那段文本（$rest），不看光标之后。
our sub run-arg-kind(Str $rest --> Str) is export {
    return q{} if $rest.trim eq q{};
    my @t = $rest.words;
    return q{} unless @t.elems;

    # `run(` / `run-pipe(`：括号还没收尾，整个括号里都是参数。
    # 判「填到第几个」只看有没有逗号 —— 有逗号就已经填过至少一个了。
    # （引号里的逗号会误判成 'arg'，代价是那一格少补命令名，可接受。）
    if $rest ~~ /^ \s* ['run'|'run-pipe'] '(' $<a> = (.*) $/ {
        return $<a>.Str.contains(q{,}) ?? 'arg' !! 'cmd';
    }

    my $prev = @t.elems >= 2 ?? @t[*-2] !! q{};
    return q{} unless $prev eq 'run' or $prev eq 'run-pipe';

    # 当前词带引号且引号内已有空格 ⇒ `run 'ls -l'` 已经进到第二个 shell 词，
    # 那里补命令名没意义，交给路径补全。
    my $cur = @t[*-1];
    my $q0 = $cur.substr(0, 1);
    return 'arg' if ($q0 eq q{'} or $q0 eq q{"}) and $cur.substr(1).contains(q{ });

    'cmd'
}
