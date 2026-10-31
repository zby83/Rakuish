unit module Rakuish::Shell::Expand;

use Rakuish::Shell::Lexer;
use Rakuish::Shell::Session;

# Rakuish::Shell::Expand —— 外壳层展开（shell-design §4.3）
#
# 移植自 v/shell_expand.v（V 版 194 行），并在 2026-11 这一轮**重写**了
# 内部模型（见下面的「为什么是片段模型」）。
#
# ── 为什么是片段模型 ──────────────────────────────────────────────
# 一次展开的结果**不是一个字符串**，而是**一串片段** —— 每个片段带着
# 「它来自哪种上下文」。bash 的两条规则都依赖这个信息：
#
#   · **分词**（word splitting）：只有**裸位置**的展开结果里的空白才切词。
#       X='a b'; echo $X   → 两个参数（bash）
#       echo "$X"          → 一个参数
#   · **glob**：只有**裸位置**的 `*` / `?` / `[` 才是模式。
#       X='*'; echo $X     → 展开成文件名（bash）
#       echo "$X"          → 字面量 `*`
#
# 旧模型只产出一个字符串，于是「引号内的元字符」与「变量展开出来的元字符」
# 这两种情况**分不开** —— 只能靠「原始词里有没有裸位置的 `*`」这种粗判据，
# 结果是 `echo $VAR`（VAR='*.txt'）不 glob，而 bash 会 glob。
#
# ── 与 V 版的两处实质差异 ──────────────────────────────────────────
# ① **引号感知必须一步到位**（V 版已修对，本版保持）。
#    正确顺序是「按上下文展开 + 同时剥引号」；若拆成「先剥壳、再展开」，
#    单引号上下文就丢了 —— `echo 'a $B'` 会被错误展开成 `a <B的值>`
#    （bash 语义：单引号内一切原样，包括反斜杠）。
#    本版用**一个状态机**同时做两件事，天然不可能出现顺序错。
#
# ② **裸模式的反斜杠转义任意字符**（V 版只认一个白名单）。
#    bash 语义：`\` 后面**任何**字符都被转义（`a\bc` = `abc`）。
#    V 版的 `is_escapable` 白名单会让 `a\bc` 变成 `a` + `\bc`（两个词）。
#
# 变量取值走 `%*ENV`（而不是 V 版的 `os.getenv`）—— 因为 REPL 的
# 环境变量镜像就在 `%*ENV` 里（shell 变量 → Raku 变量的字符串桥），
# 走 `%*ENV` 才能看到 REPL 里刚 export 的变量。

our $BSL    = chr(92);
our $SQUOTE = chr(39);
our $DQUOTE = chr(34);
our $TICK   = chr(96);
our $DOLLAR = chr(36);

# ── 展开片段 ──────────────────────────────────────────────────────
#
# 字段：
#   text     —— 当前文本。命令替换片段在被求值**之前**存的是原始的
#               `$(...)` / `` `...` `` 文本（求值后换成命令输出）。
#   inert    —— 「被保护」：来自引号内或被反斜杠转义
#               ⇒ 不参与分词、glob 元字符不生效。
#   split    —— 「裸位置的展开结果」（变量 / 命令替换）
#               ⇒ 其中的空白是**分词点**（bash 语义）。
#   is-cmdsub—— 这是一个命令替换片段。
#   inner    —— 命令替换的**内层文本**（`$(` 与 `)` 之间）。
class Frag is export {
    has Str  $.text      = q{};
    has Bool $.inert     = False;
    has Bool $.split     = False;
    has Bool $.is-cmdsub = False;
    has Str  $.inner     = q{};
}

# ── 环境变量取值（未定义 → 空串，与 bash 一致）────────────────────
#
# 查表顺序：**会话变量优先**，再退到 `%*ENV`。
#
# 为什么会话变量优先（而不是反过来）：会话变量是 REPL 里**显式设置**的
# （`!export FOO=bar`），它是「用户的意思」；而 `%*ENV` 里可能还留着
# 同名的旧值（例如从父进程继承来的）。bash 的语义也是「后设的覆盖先设的」。
#
# 委托给 `Session::get-var` —— 那边是**唯一**的实现
# （两边各写一份的话，改一处忘另一处就会出现「展开层看到了、
# 内建层看不到」这种极难查的不一致）。
our sub env-get(Str $name, Hash $over = Hash.new --> Str) is export {
    lookup($name, $over)
}

# ── 从 $i（`$` 处）展开一个变量 ───────────────────────────────────
# 返回展开值；`@adv[0]` 写回消耗的字符数。
#
# 用数组当「输出参数」而不是标量：Raku 的 sub 形参默认**不可变**，
# 标量形参改了调用方看不见（`my $x = 0; f($x)` 里 f 改 $x 无效），
# 而数组是**可变容器**且按引用传递 —— 这是 Raku 里传输出参数的标准做法。
our sub expand-var-at(Str $s, Int $i, @adv, Hash $over = Hash.new --> Str) is export {
    @adv[0] = 1;
    return '$' if $i + 1 >= $s.chars;

    my $nx = $s.substr($i + 1, 1);

    # ${VAR}
    if $nx eq '{' {
        my $rest = $s.substr($i + 2);
        # `index` 找不到时返回 **Nil 而不是 -1** —— 直接比 >= 0 会报
        # "Use of Nil in numeric context"。必须 `// -1` 兜住。
        my $close = index($rest, '}') // -1;
        if $close >= 0 {
            my $name = $rest.substr(0, $close);
            @adv[0] = 2 + $close + 1;
            return env-get($name, $over);
        }
        return '${';            # 没闭合 → 当字面量
    }

    # `$?` —— 上一条命令的退出码（会话状态，见 Session）
    #
    # bash 语义：`$?` 在**双引号内也展开**（`echo "$?"` → 0），
    # 且**不分词**（它是数字，本来也没有空白）。
    if $nx eq '?' {
        @adv[0] = 2;
        return last-status().Str;
    }

    # `$$` —— shell 的 PID（Rakuish 进程自己的 PID，会话内恒定）
    if $nx eq '$' {
        @adv[0] = 2;
        return shell-pid().Str;
    }

    # $VAR
    if is-name-char($nx) {
        my $j = $i + 1;
        my $name = q{};
        while $j < $s.chars {
            my $c = $s.substr($j, 1);
            last unless is-name-char($c);
            $name ~= $c;
            $j++;
        }
        @adv[0] = $j - $i;
        return env-get($name, $over);
    }

    '$'                        # 落单的 $ → 字面量
}

# ── 老式反引号的转义还原 ──────────────────────────────────────────
#
# bash 的 `` `cmd` `` 里，反斜杠只对 `$` / `` ` `` / `\` 有转义意义
# （bash 会把老式反引号**改写**成 `$(...)` 形式再执行）。
# 我们照做：把这三种转义还原掉，内层文本就等价于 `$(...)` 的写法。
our sub legacy-backtick(Str $s --> Str) is export {
    my @out;
    my @ch = $s.comb;
    my $n = @ch.elems;
    my $i = 0;
    while $i < $n {
        my $c = @ch[$i];
        if $c eq $BSL and $i + 1 < $n {
            my $nx = @ch[$i + 1];
            if $nx eq '$' or $nx eq $TICK or $nx eq $BSL {
                @out.push: $nx;
                $i += 2;
                next;
            }
            @out.push: $c;
            $i++;
            next;
        }
        @out.push: $c;
        $i++;
    }
    @out.join
}

# ── 合并相邻的同属性字面片段 ──────────────────────────────────────
#
# 逐字符建片段会产生大量碎片（一个 20 字的词 = 20 个对象）。
# 合并后只剩几段，性能差别很明显。
# ⚠ **不能**合并「命令替换」或「展开结果」片段：
#   展开结果片段的空白是分词点，合并进去就丢了。
our sub merge-frags(@frags) is export {
    my @out;
    for @frags -> $f {
        if @out.elems > 0 {
            my $prev = @out[*-1];
            if not $prev.is-cmdsub and not $f.is-cmdsub
            and not $prev.split and not $f.split
            and $prev.inert == $f.inert {
                @out[*-1] = Frag.new(:text($prev.text ~ $f.text), :inert($f.inert));
                next;
            }
        }
        @out.push: $f;
    }
    @out
}

# ── 家目录展开：`~user` ────────────────────────────────────────────
#
# bash 语义：`~name` 展开成**该用户**的家目录（查 `/etc/passwd` 的第 6 段）。
# 用户不存在时 bash 会报错并**原样保留**；我们不报错（只原样保留）——
# 报错是登录 shell 的行为，这里只是命令展开。
#
# 结果**缓存**起来：`/etc/passwd` 不会在进程生命周期里变，
# 而展开每个词都查一遍太浪费。
our %HOME-OF = Hash.new;

our sub home-of(Str $user --> Str) is export {
    return q{} if $user.chars == 0;
    return %HOME-OF{$user} if %HOME-OF.EXISTS-KEY($user);
    my $home = q{};
    my $text = try { slurp('/etc/passwd') };
    if not $! and $text.defined {
        for $text.lines -> $line {
            next unless $line.chars;
            # passwd 格式： name:passwd:uid:gid:gecos:home:shell
            my @f = $line.split(':');
            next if @f.elems < 6;
            next unless @f[0] eq $user;
            $home = @f[5];
            last;
        }
    }
    %HOME-OF{$user} = $home;
    $home
}

# ── 展开一个词 → 片段序列 ─────────────────────────────────────────
#
# bash 规则：
#   单引号内：一切原样（**连反斜杠都不转义**）
#   双引号内：$VAR 展开；`\` 只对 " \ $ ` 四个字符有转义意义
#   裸位置  ：$VAR 展开；`\` 转义任意字符（反斜杠本身被去掉）
#
# 命令替换（`$(...)` 与 `` `...` ``）在这里**只做标记**，不求值 ——
# 求值要**跑命令**，那是执行层的事（Expand 不该有进程副作用）。
# 求值由 `subst-frags` 完成。
our sub expand-frags(Str $s, Hash $over = Hash.new,
                    Bool :$heredoc = False) is export {
    my @frags;
    my @ch = $s.comb;          # 逐字符必须 `.comb`（`.chars` 是字符数！见 Lexer 文件头）
    my $n = @ch.elems;
    my $i = 0;
    # `:$heredoc` = 这段文本是 **heredoc 正文**。
    #   bash 语义：正文里的引号是**字面量**（不开启引号上下文），
    #   但变量 / 命令替换照常展开 —— 相当于「整体当双引号，但引号不生效」。
    my $mode = $heredoc ?? 'double' !! 'bare';

    while $i < $n {
        my $c = @ch[$i];

        # ── 单引号段 ──────────────────────────────────────────────
        if $mode eq 'single' {
            if $c eq $SQUOTE { $mode = 'bare' }
            else { @frags.push: Frag.new(:text($c), :inert(True)) }
            $i++;
            next;
        }

        # ── 双引号段 ──────────────────────────────────────────────
        if $mode eq 'double' {
            if $c eq $DQUOTE {
                # heredoc 正文里，引号是**字面量**（bash：正文不是引号上下文）
                if $heredoc {
                    @frags.push: Frag.new(:text($c), :inert(True));
                    $i++;
                    next;
                }
                $mode = 'bare';
                $i++;
                next;
            }
            if $c eq $BSL and $i + 1 < $n {
                my $nx = @ch[$i + 1];
                # heredoc 正文里 `\` + 换行 = **续行**（换行被吃掉）
                if $heredoc and $nx eq "\n" {
                    $i += 2;
                    next;
                }
                # bash：双引号内反斜杠只对 " \ $ ` 有转义意义，
                # 其余情况反斜杠**保留**（`\n` 在双引号里就是 `\n` 两个字符）
                if $nx eq $DQUOTE or $nx eq $BSL or $nx eq '$' or $nx eq $TICK {
                    @frags.push: Frag.new(:text($nx), :inert(True));
                }
                else {
                    @frags.push: Frag.new(:text($BSL ~ $nx), :inert(True));
                }
                $i += 2;
                next;
            }
            if $c eq $DOLLAR {
                # 命令替换（双引号内）：整块取出，不切词、不 glob
                if $i + 1 < $n and @ch[$i + 1] eq '(' {
                    my $end = find-cmdsub-end($s, $i + 1);
                    if $end >= 0 {
                        my $whole = $s.substr($i, $end - $i + 1);
                        my $inner = $s.substr($i + 2, $end - $i - 2);
                        @frags.push: Frag.new(:text($whole), :inert(True),
                                              :is-cmdsub(True), :inner($inner));
                        $i = $end + 1;
                        next;
                    }
                }
                # 普通变量：双引号内**不分词、glob 不生效**
                my @adv = 0;
                my $txt = expand-var-at($s, $i, @adv, $over);
                @frags.push: Frag.new(:text($txt), :inert(True));
                $i += @adv[0];
                next;
            }
            if $c eq $TICK {
                my $end = find-backtick-end($s, $i);
                if $end >= 0 {
                    my $whole = $s.substr($i, $end - $i + 1);
                    my $inner = legacy-backtick($s.substr($i + 1, $end - $i - 1));
                    @frags.push: Frag.new(:text($whole), :inert(True),
                                          :is-cmdsub(True), :inner($inner));
                    $i = $end + 1;
                    next;
                }
                @frags.push: Frag.new(:text($c), :inert(True));
                $i++;
                next;
            }
            @frags.push: Frag.new(:text($c), :inert(True));
            $i++;
            next;
        }

        # ── 裸位置 ────────────────────────────────────────────────
        # 词首的 ~ / ~/ / ~user → 家目录展开（bash 语义）。
        # 必须在**裸位置**才做：引号里的 `~` 是字面量。
        if $i == 0 and $c eq '~' {
            my $home = env-get('HOME', $over);
            if $i + 1 >= $n {
                @frags.push: Frag.new(:text($home));
                $i++;
                next;
            }
            if @ch[$i + 1] eq '/' {
                @frags.push: Frag.new(:text($home ~ '/'));
                $i += 2;
                next;
            }
            # `~user` → 查 /etc/passwd
            if is-name-char(@ch[$i + 1]) {
                my $j = $i + 1;
                my $user = q{};
                while $j < $n and is-name-char(@ch[$j]) {
                    $user ~= @ch[$j];
                    $j++;
                }
                my $uh = home-of($user);
                if $uh.chars {
                    my $text = $uh;
                    if $j < $n and @ch[$j] eq '/' {
                        $text ~= '/';
                        $j++;
                    }
                    @frags.push: Frag.new(:text($text));
                    $i = $j;
                    next;
                }
                # 用户不存在 → **原样保留**（bash 会报错；我们不报错）
            }
        }
        if $c eq $SQUOTE { $mode = 'single'; $i++; next }
        if $c eq $DQUOTE { $mode = 'double'; $i++; next }
        if $c eq $BSL and $i + 1 < $n {
            # bash：裸位置反斜杠转义**任意**字符，反斜杠本身去掉。
            # 被转义的字符是「被保护」的 ⇒ glob 不生效（`\*` 不是通配）。
            @frags.push: Frag.new(:text(@ch[$i + 1]), :inert(True));
            $i += 2;
            next;
        }
        if $c eq $BSL {
            # 落单的反斜杠（行尾）→ 字面量，且被保护
            @frags.push: Frag.new(:text($BSL), :inert(True));
            $i++;
            next;
        }
        if $c eq $DOLLAR {
            # 命令替换（裸位置）：整块取出；**分词**与 **glob** 都生效
            if $i + 1 < $n and @ch[$i + 1] eq '(' {
                my $end = find-cmdsub-end($s, $i + 1);
                if $end >= 0 {
                    my $whole = $s.substr($i, $end - $i + 1);
                    my $inner = $s.substr($i + 2, $end - $i - 2);
                    @frags.push: Frag.new(:text($whole), :split(True),
                                          :is-cmdsub(True), :inner($inner));
                    $i = $end + 1;
                    next;
                }
            }
            # 普通变量：裸位置的展开结果 ⇒ 其中的空白是分词点
            my @adv = 0;
            my $txt = expand-var-at($s, $i, @adv, $over);
            @frags.push: Frag.new(:text($txt), :split(True));
            $i += @adv[0];
            next;
        }
        if $c eq $TICK {
            my $end = find-backtick-end($s, $i);
            if $end >= 0 {
                my $whole = $s.substr($i, $end - $i + 1);
                my $inner = legacy-backtick($s.substr($i + 1, $end - $i - 1));
                @frags.push: Frag.new(:text($whole), :split(True),
                                      :is-cmdsub(True), :inner($inner));
                $i = $end + 1;
                next;
            }
        }
        @frags.push: Frag.new(:text($c));
        $i++;
    }

    merge-frags(@frags)
}

# ── 命令替换求值 ──────────────────────────────────────────────────
#
# 把片段里的命令替换片段换成**命令的输出**。
#
# `&subst` 的签名是 `(Str $inner, Str $whole) --> Str`：
#   inner —— `$(` 与 `)` 之间的文本（反引号的话是**还原转义后**的）
#   whole —— 原始的 `$(...)` / `` `...` `` 文本
#
# 为什么要传 whole：默认实现（不求值、原样透传）靠它把原文还原回去，
# 于是「没装求值器」时 `$(echo a)` 仍然是字面量，而不是变成 `echo a`。
our sub default-subst(Str $inner, Str $whole --> Str) is export {
    $whole
}

our sub subst-frags(@frags, &subst = &default-subst) is export {
    my @out;
    for @frags -> $f {
        if $f.is-cmdsub {
            my $v = &subst($f.inner, $f.text);
            $v = q{} unless $v.defined;
            @out.push: Frag.new(:text($v.Str), :inert($f.inert), :split($f.split));
        }
        else {
            @out.push: $f;
        }
    }
    @out
}

# ── 按 IFS 空白切开 ───────────────────────────────────────────────
#
# bash 默认 IFS = 「空格 + 制表 + 换行」。
# ⚠ **不用正则**（HANDOFF §4.1：两后端的正则语义不一致且会静默分叉）。
our sub split-ws(Str $s) is export {
    my @parts;
    my $cur = q{};
    my $has = False;
    for $s.comb -> $c {
        if $c eq ' ' or $c eq chr(9) or $c eq "\n" {
            if $has { @parts.push: $cur; $cur = q{}; $has = False }
        }
        else {
            $cur ~= $c;
            $has = True;
        }
    }
    if $has { @parts.push: $cur }
    @parts
}

# ── 分词：片段序列 → 词序列 ───────────────────────────────────────
#
# bash 规则：
#   · 只有「裸位置的展开结果」里的空白才切词。
#   · 切出来的空白**消失**（不是替换成空格）。
#   · 一个词如果**整个**由「没有产生任何字符的展开」组成，
#     这个词就被**删除**（bash：`set -- $(echo); echo $#` → 0）。
#
# 例：`x$(echo a b)y` → bash 给两个词：`xa` 与 `by`
#   （展开结果切成 a / b 两段，`x` 贴住 a，`y` 贴住 b）。
our sub split-frags(@frags) is export {
    my @words;
    my @cur;
    for @frags -> $f {
        if $f.split {
            my @pieces = split-ws($f.text);
            my $k = 0;
            for @pieces -> $p {
                if $k > 0 {
                    # ⚠⚠ **必须先拷贝再 push** ——
                    #   Raku 里 `@cur = ()` 是「**清空原数组**」而不是「换一个新数组」
                    #   （实测两个后端一致），而 `push` 存进去的是**数组本身**。
                    #   不拷贝的话后面 `@cur = ()` 会把**已经存好的那个词**也清空，
                    #   症状是所有词都变成最后一个词的内容。
                    my @snap = @cur;
                    @words.push: @snap;
                    @cur = ();
                }
                @cur.push: Frag.new(:text($p), :inert($f.inert));
                $k++;
            }
            # ⚠ 展开结果为空（`$(echo)` / 未定义的变量）→ 不贡献任何字符。
            #   若整个词只剩这些，它会被删除（见函数末尾）。
        }
        else {
            @cur.push: $f;
        }
    }
    # 收尾：一个片段都没有的词 = 「整个词都是空的展开」⇒ 删除
    if @cur.elems > 0 {
        my @snap = @cur;
        @words.push: @snap;
    }
    @words
}

# ── 片段 → 文本 / glob 模式 ───────────────────────────────────────

# 片段序列的字面文本（拼接）
our sub frag-text(@frags --> Str) is export {
    my $out = q{};
    for @frags -> $f { $out ~= $f.text }
    $out
}

# 片段序列的 glob 模式。
#
# 「被保护」的片段（引号内 / 转义过）里的元字符要在模式里**转义掉** ——
# 否则 `echo "*.txt"` 会去 glob，而 bash 不会（引号保护）。
# 转义后的模式由 `glob-match` 解释（`\*` = 字面量 `*`）。
our sub frag-pattern(@frags --> Str) is export {
    my $out = q{};
    for @frags -> $f {
        if $f.inert {
            for $f.text.comb -> $c {
                if $c eq '*' or $c eq '?' or $c eq '[' or $c eq $BSL {
                    $out ~= $BSL ~ $c;
                }
                else { $out ~= $c }
            }
        }
        else {
            $out ~= $f.text;
        }
    }
    $out
}

# 片段序列里有没有**未加引号保护**的 glob 元字符？
# 只有这种词才需要走 glob 展开。
our sub frag-has-meta(@frags --> Bool) is export {
    for @frags -> $f {
        next if $f.inert;
        my $t = $f.text;
        return True if $t.contains('*') or $t.contains('?') or $t.contains('[');
    }
    False
}

# ── glob 匹配（不用正则）───────────────────────────────────────────
#
# 支持三种元字符 + 一种转义：
#   `*`      任意长度的任意串
#   `?`      任意一个字符
#   `[...]`  字符类（`a-z` 区间；`!` / `^` 开头表示取反）
#   `\x`     字面量 x（表达「被引号保护 / 被转义」的元字符）
#
# **刻意不用正则**：HANDOFF §4.1 记着两个 Raku 实现在正则上语义不一致且
# **静默给出不同结果**。glob 只是几个元字符，手写匹配器两个实现上必然
# 逐字符一致。
our sub glob-match(Str $name, Str $pat --> Bool) is export {
    glob-match-at($name, 0, $pat, 0)
}

sub glob-match-at(Str $name, Int $ni0, Str $pat, Int $pi0 --> Bool) {
    my $nl = $name.chars;
    my $pl = $pat.chars;
    # ⚠ 形参在 Raku 里是**不可变**的 —— `$pi++` 会报
    #   "Cannot resolve caller postfix:<++>(Int:D)"（实测两后端都报）。
    #   所以先拷到局部变量再改。
    my $ni = $ni0;
    my $pi = $pi0;

    while $pi < $pl {
        my $c = $pat.substr($pi, 1);

        # 转义：下一个字符按字面量比
        if $c eq $BSL {
            return False if $pi + 1 >= $pl;
            my $lit = $pat.substr($pi + 1, 1);
            return False if $ni >= $nl or $name.substr($ni, 1) ne $lit;
            $ni++;
            $pi += 2;
            next;
        }

        # `*`：依次尝试「吃 0 个 / 1 个 / …」字符
        if $c eq '*' {
            my $k = $ni;
            while True {
                return True if glob-match-at($name, $k, $pat, $pi + 1);
                last if $k >= $nl;
                $k++;
            }
            return False;
        }

        # `?`：正好一个字符
        if $c eq '?' {
            return False if $ni >= $nl;
            $ni++;
            $pi++;
            next;
        }

        # `[...]`：字符类
        if $c eq '[' {
            my $cls = parse-class($pat, $pi);
            if $cls.defined {
                return False if $ni >= $nl;
                my $hit = class-hit($cls.items, $name.substr($ni, 1));
                $hit = !$hit if $cls.negate;
                return False unless $hit;
                $ni++;
                $pi = $cls.next;
                next;
            }
            # 不是合法字符类 → `[` 按字面量处理（bash 语义）
        }

        # 普通字符
        return False if $ni >= $nl or $name.substr($ni, 1) ne $c;
        $ni++;
        $pi++;
    }

    $ni == $nl
}

# 一个字符类的解析结果。
class GlobClass is export {
    has Array $.items = [];    # 每项：单字符，或 "a-z"（区间）
    has Int   $.next  = 0;     # 字符类结束后的模式下标
    has Bool  $.negate = False;
}

# 解析 `[...]`。返回 Nil 表示**不是**合法字符类（`[` 按字面量）。
our sub parse-class(Str $pat, Int $pi) is export {
    my $pl = $pat.chars;
    my $i = $pi + 1;
    my $negate = False;
    if $i < $pl {
        my $c0 = $pat.substr($i, 1);
        if $c0 eq '!' or $c0 eq '^' { $negate = True; $i++ }
    }
    my @items;
    my $first = True;
    my $closed = False;
    while $i < $pl {
        my $c = $pat.substr($i, 1);
        # `]` 结束字符类 —— 但**第一个**字符不能是 `]`（bash 语义）
        if $c eq ']' and not $first { $i++; $closed = True; last }
        $first = False;
        if $c eq $BSL and $i + 1 < $pl {
            @items.push: $pat.substr($i + 1, 1);
            $i += 2;
            next;
        }
        # 区间 `a-z`
        if $i + 2 < $pl and $pat.substr($i + 1, 1) eq '-' and $pat.substr($i + 2, 1) ne ']' {
            @items.push: $c ~ '-' ~ $pat.substr($i + 2, 1);
            $i += 3;
            next;
        }
        @items.push: $c;
        $i++;
    }
    return Nil unless $closed;
    return Nil if @items.elems == 0;      # 空类不是合法字符类
    my @items-snap = @items;
    GlobClass.new(:items(@items-snap), :next($i), :negate($negate))
}

# 字符是否落在字符类里
sub class-hit(List $items, Str $c --> Bool) {
    my $hit = False;
    for @($items) -> $it {
        if $it.chars == 1 {
            $hit = True if $c eq $it;
        }
        else {
            my $a = $it.substr(0, 1);
            my $b = $it.substr(2, 1);
            $hit = True if $c ge $a and $c le $b;
        }
    }
    $hit
}

# 这个 glob 模式我们**能**处理吗？
#
# 不能的情况：**目录部分**也含未加引号保护的通配（`*/foo`）。
# 我们只 glob 路径的**最后一段**（bash 的 globstar / 递归语义不实现），
# 目录部分带通配的话就得整体交 sh —— 半懂半猜比不支持更糟。
#
# 字符类 `[abc]` 现在**支持**了（见 glob-match-at），
# 但目录部分里的字符类仍然不支持（目录部分根本不 glob）。
our sub glob-supportable(Str $pattern --> Bool) is export {
    # ⚠ `rindex` 找不到时返回 **Nil**（不是 -1）—— 必须 `// -1` 兜住，
    #   否则 `Nil >= 0` 会报 "Use of uninitialized value"（实测两后端都报）。
    my $idx = $pattern.rindex('/') // -1;
    return True if $idx < 0;
    my $dir = $pattern.substr(0, $idx);
    return False if dir-has-meta($dir);
    True
}

# 目录部分有没有未加引号保护的通配元字符？
sub dir-has-meta(Str $s --> Bool) {
    my @ch = $s.comb;
    my $n = @ch.elems;
    my $i = 0;
    while $i < $n {
        my $c = @ch[$i];
        if $c eq $BSL { $i += 2; next }
        if $c eq '*' or $c eq '?' or $c eq '[' { return True }
        $i++;
    }
    False
}

# 模式里的转义还原（只用于「隐藏文件规则」的首字符判断）
sub unescape-pattern(Str $s --> Str) {
    my @out;
    my @ch = $s.comb;
    my $n = @ch.elems;
    my $i = 0;
    while $i < $n {
        my $c = @ch[$i];
        if $c eq $BSL and $i + 1 < $n {
            @out.push: @ch[$i + 1];
            $i += 2;
            next;
        }
        @out.push: $c;
        $i++;
    }
    @out.join
}

# ── glob 展开 ──────────────────────────────────────────────────────
# bash 语义：
#   · 无匹配 → **原样保留**（不是报错、也不是空）
#   · 不匹配以 `.` 开头的隐藏文件（除非模式本身以 `.` 开头）
#   · 结果**按字典序**（bash 排序；`dir()` 给的是 readdir 顺序，不排序）
# 注意：**不要写 `--> List`**。容器返回标注跨实现不兼容
# （MoarVM 拒绝 `--> List`，因为实际给的是 Seq；rakupp 拒绝 `--> Seq`）——
# 这是 Slow.rakumod 文件头记过的坑。这里干脆不标返回类型。
#
# `$fallback` = 没匹配上时返回什么。默认是模式本身；
# 片段模型下调用方会传**字面文本**（模式里可能有转义，如 `\*.txt`）。
our sub glob-expand(Str $pattern, Str $fallback = $pattern) is export {
    my $dir;
    my $pat;
    my $prefix;

    # ⚠ 同上：`rindex` 找不到返回 Nil，必须 `// -1`（见 glob-supportable）
    my $idx = $pattern.rindex('/') // -1;
    if $idx >= 0 {
        $dir = $pattern.substr(0, $idx);
        $pat = $pattern.substr($idx + 1);
        $prefix = $dir ~ '/';
        $dir = '.' if $dir eq q{};
    }
    else {
        $dir = '.';
        $pat = $pattern;
        $prefix = q{};
    }

    my @hits;
    my $entries = try { dir($dir) };
    if $entries {
        for @($entries) -> $e {
            # basename **用字符串切**，不用 IO::Path 的方法 ——
            # 实测两个后端的 IO::Path 都**没有** `.name` 方法
            # （MoarVM 与 rakupp 都没有），用了直接报
            # "No such method 'name' for invocant of type 'IO::Path'"。
            my $full = $e.Str;
            my $slash = $full.rindex('/') // -1;   # 找不到返回 Nil → 兜 -1
            my $name = $slash >= 0 ?? $full.substr($slash + 1) !! $full;
            # 隐藏文件规则：模式不以 `.` 开头时，`*` 不匹配点开头的名字
            next if $name.starts-with('.') and not unescape-pattern($pat).starts-with('.');
            next unless glob-match($name, $pat);
            @hits.push: $prefix ~ $name;
        }
    }
    return ($fallback,) if @hits.elems == 0;
    @hits.sort
}

# ── 展开一个词（字符串视图）────────────────────────────────────────
#
# 兼容入口：只做「展开 + 剥引号」，**不**分词、不 glob。
# 命令替换在这里**不求值**（保持原样透传）—— 求值要跑命令，
# 由执行层用 `subst-frags` 显式触发。
our sub expand-arg(Str $s, Hash $over = Hash.new --> Str) is export {
    frag-text(expand-frags($s, $over))
}

# ── 展开一个词 + **求值**命令替换（不分词、不 glob）────────────────
#
# 用于「要一个字符串」的场合：赋值右侧、重定向目标、内建参数。
# 与 `expand-arg` 的区别只在于**命令替换被求值**了。
our sub expand-arg-sub(Str $s, Hash $over = Hash.new, &subst = &default-subst,
                       Bool :$heredoc = False) is export {
    my @frags = expand-frags($s, $over, :heredoc($heredoc));
    @frags = subst-frags(@frags, &subst);
    frag-text(@frags)
}

# ── 展开一整条命令的参数（完整流程）───────────────────────────────
#
# 顺序（bash）：**展开 → 分词 → glob**。
# 旧实现是「按原始词里有没有裸位置的 `*` 决定要不要 glob」——
# 那样 `echo $VAR`（VAR='*.txt'）不会 glob，而 bash 会。
#
# `&subst` 是命令替换的求值器（`(Str $inner, Str $whole) --> Str`）。
# 默认是 `default-subst`（原样透传，不跑命令）。
our sub expand-words(List $args, Hash $over = Hash.new, &subst = &default-subst) is export {
    my @out;
    for @($args) -> $raw {
        my @frags = expand-frags($raw, $over);
        @frags = subst-frags(@frags, &subst);
        for @(split-frags(@frags)) -> $w {
            my $text = frag-text($w);
            if frag-has-meta($w) {
                for @(glob-expand(frag-pattern($w), $text)) -> $g { @out.push: $g }
            }
            else {
                @out.push: $text;
            }
        }
    }
    @out
}

# ── 展开一整条命令的参数（兼容入口）────────────────────────────────
our sub expand-args(List $args, Hash $over = Hash.new) is export {
    expand-words($args, $over, &default-subst)
}

# ══════════════════════════════════════════════════════════════════════
# 特殊参数的位置扫描（给「整行交 sh」那条路用）
# ══════════════════════════════════════════════════════════════════════
#
# 为什么要扫「**没被引号保护**」的特殊参数：
#   整行交 sh 之前要判断「这一行里有没有**真正的** `$?`」——
#   `echo '$?'` 里的 `$?` 是**字面量**（单引号内一切原样），
#   sh 不会展开它 ⇒ 不该为它改写整行。
#
# `$which` = '?'（找 `$?`）或 '$'（找 `$$`）。
#
# 扫描规则（与本文件的引号状态机一致）：
#   · 单引号内：一切原样 ⇒ **不**算
#   · 双引号内：`$?` / `$$` **会**展开 ⇒ 算
#   · 裸位置  ：算
#   · 反斜杠转义过的（`\$?`）⇒ 不算
our sub find-special-in-word(Str $w, Str $which) is export {
    my @out;
    my @ch = $w.comb;
    my $n = @ch.elems;
    my $i = 0;
    my $mode = 'bare';
    while $i < $n {
        my $c = @ch[$i];

        if $mode eq 'single' {
            $mode = 'bare' if $c eq $SQUOTE;
            $i++;
            next;
        }
        if $mode eq 'double' {
            if $c eq $BSL and $i + 1 < $n { $i += 2; next }
            if $c eq $DQUOTE { $mode = 'bare'; $i++; next }
            if $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq $which {
                @out.push: $i;
                $i += 2;
                next;
            }
            $i++;
            next;
        }

        # 裸位置
        if $c eq $BSL and $i + 1 < $n { $i += 2; next }
        if $c eq $SQUOTE { $mode = 'single'; $i++; next }
        if $c eq $DQUOTE { $mode = 'double'; $i++; next }
        if $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq $which {
            @out.push: $i;
            $i += 2;
            next;
        }
        $i++;
    }
    @out
}

# 这个词里有没有**真正的** `$?`？（单引号里的不算）
our sub has-dollar-question(Str $w --> Bool) is export {
    find-special-in-word($w, '?').elems > 0
}

# 把词里未被引号保护的 `$$` 换成 **PID 字面量**。
#
# 为什么要在交 sh 之前换掉：sh 的 `$$` 是 **sh 子进程**自己的 PID，
# 而 Rakuish 的 `$$` 语义是「Rakuish 进程的 PID」（会话内恒定）。
# 不换的话，同一个 `$$` 在「原生路径」与「交 sh 路径」上会是**两个不同的值**。
#
# 单引号里的 `$$` 是字面量 ⇒ 不换 ✓
our sub rewrite-pid-in-word(Str $w --> Str) is export {
    my @pos = find-special-in-word($w, '$');
    return $w if @pos.elems == 0;
    my $pid = shell-pid().Str;
    my @out;
    my $prev = 0;
    for @pos -> $p {
        @out.push: $w.substr($prev, $p - $prev);
        @out.push: $pid;
        $prev = $p + 2;
    }
    @out.push: $w.substr($prev);
    @out.join
}
