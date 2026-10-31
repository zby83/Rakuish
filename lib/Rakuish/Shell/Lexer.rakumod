unit module Rakuish::Shell::Lexer;

# Rakuish::Shell::Lexer —— 外壳层词法（shell-design §4.1）
#
# 移植自 v/shell_lexer.v（V 版的 167 行）。**不是逐行翻译**，有两处刻意改动，
# 理由写在下面各自的注释里。
#
# ── 为什么自己写词法而不用正则 ──────────────────────────────────────
# shell 词法的难点在**引号边界**与**转义**：同一行里要同时表达
#   · 单引号内一切原样（连反斜杠都不转义）
#   · 双引号内 `\"` 不结束引号、`\$` 不展开
#   · 裸模式下反斜杠转义空格（`a\ b` 是一个词）
# 三套规则。正则能写，但写出来是一坨难以验证的分支；更要命的是本项目
# **必须同时跑两个 Raku 实现**（MoarVM / rakupp），而两者的正则语义**并不一致**
# （见 HANDOFF §4.1：多行正则字面量、`<[...]>` 字符类、插值变量紧跟 `<`
# 三处差异都会**静默给出不同结果**）。
# → 所以用**逐字符状态机**：状态只有 3 个（bare / single / double），
#   没有正则 ⇒ 两个实现上行为**逐字节一致**。
#
# ── 两条实现上的硬规矩（踩过才知道）────────────────────────────────
# ① 逐字符必须用 `.comb`，**不能用 `.chars`** —— 本版 `.chars` 返回的是
#    「字符数」这个 Str，不是字符列表（实测 `.chars.elems = 1`）。
#    用错的后果极隐蔽：循环只跑一次，于是「分词只返回 1 个元素、值等于行长」。
#    凡是逐字符处都直接写 `.comb`。
# ② 源码里**不写引号字面量**，一律 `chr(39)` / `chr(34)` —— 否则引号会被
#    自己所在的定界符咬到（`q{...}` 里再出现 `{` 还会改变定界符配对）。

our $BSL    = chr(92);        # 反斜杠
our $SQUOTE = chr(39);        # 单引号
our $DQUOTE = chr(34);        # 双引号
our $TICK   = chr(96);        # 反引号
our $DOLLAR = chr(36);        # $
our $TAB    = chr(9);         # 制表符

# ── 命令替换的边界扫描 ────────────────────────────────────────────
#
# `$(cmd)` 与 `` `cmd` `` 必须**整块**处理：里面的空格不能切词
# （bash 语义：命令替换是**一个词**，空格只在替换**之后**才参与分词）。
# 所以词法阶段就要把整块吞掉，不能逐字符走。
#
# 括号配对要**认引号**：`$(echo ")")` 里的 `)` 在双引号内，
# 不该被当成配对的右括号。嵌套的 `$(` 递归处理。
#
# 返回值：匹配的右括号下标；**找不到返回 -1**（不是 Nil ——
# `index` 找不到时返回 Nil，直接比 >= 0 会报 "Use of Nil in numeric context"，
# 见 Expand 的同类注释）。
our sub find-cmdsub-end(Str $s, Int $open --> Int) is export {
    my @ch = $s.comb;
    my $n = @ch.elems;
    my $depth = 1;
    my $i = $open + 1;
    my $mode = 'bare';

    while $i < $n {
        my $c = @ch[$i];

        # ── 单引号段：一切原样 ──
        if $mode eq 'single' {
            $mode = 'bare' if $c eq $SQUOTE;
            $i++;
            next;
        }

        # ── 双引号段 ──
        if $mode eq 'double' {
            if $c eq $BSL and $i + 1 < $n { $i += 2; next }
            if $c eq $DQUOTE { $mode = 'bare'; $i++; next }
            if $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq '(' {
                my $e = find-cmdsub-end($s, $i + 1);
                return -1 if $e < 0;
                $i = $e + 1;
                next;
            }
            if $c eq $TICK {
                my $e = find-backtick-end($s, $i);
                return -1 if $e < 0;
                $i = $e + 1;
                next;
            }
            $i++;
            next;
        }

        # ── 裸段 ──
        if $c eq $BSL and $i + 1 < $n { $i += 2; next }
        if $c eq $SQUOTE { $mode = 'single'; $i++; next }
        if $c eq $DQUOTE { $mode = 'double'; $i++; next }
        if $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq '(' {
            # 嵌套的 `$(`：递归找它的配对右括号，整块跳过
            my $e = find-cmdsub-end($s, $i + 1);
            return -1 if $e < 0;
            $i = $e + 1;
            next;
        }
        if $c eq $TICK {
            my $e = find-backtick-end($s, $i);
            return -1 if $e < 0;
            $i = $e + 1;
            next;
        }
        if $c eq '(' { $depth++; $i++; next }
        if $c eq ')' {
            $depth--;
            return $i if $depth == 0;
            $i++;
            next;
        }
        $i++;
    }
    -1
}

# 反引号命令替换的边界（`` `cmd` ``）。
# bash 的老式反引号里 `\` 可以转义 `$` / `` ` `` / `\` ——
# 词法阶段只管找**配对的反引号**（被反斜杠转义的不算）。
our sub find-backtick-end(Str $s, Int $open --> Int) is export {
    my @ch = $s.comb;
    my $n = @ch.elems;
    my $i = $open + 1;
    while $i < $n {
        my $c = @ch[$i];
        if $c eq $BSL and $i + 1 < $n { $i += 2; next }
        if $c eq $TICK { return $i }
        $i++;
    }
    -1
}

# 词法记号。kind 只有两种：'word'（一个词）与 'op'（操作符）。
#
# **word 的 text 里保留引号字符**（`"'a b'"` 存成 `'a b'`）——
# 展开阶段要靠引号区分单/双/裸三种上下文，剥早了就会把 `'a $B'` 错误展开
# （bash 语义：单引号内一切原样）。
class Token is export {
    has Str  $.kind;           # 'word' | 'op'
    has Str  $.text;
    has Bool $.quoted = False; # 这个词里出现过引号
}

# 词法结果。`unsupported` 非空 = 这行里有**本层不原生支持**的语法，
# 调用方应当把**原样文本**交给真 sh（而不是自己解析）——
# 半懂半猜地执行会让语义与 bash 不一致，比不支持更糟。
class Lexed is export {
    has List $.tokens;
    has Str  $.unsupported = q{};
}

# 反斜杠后面跟什么算「一个整体」。bash 语义：反斜杠转义**任意**字符
# （换行除外）。所以这里不设白名单 —— 白名单会让 `a\bc` 变成 `a` + `\bc`。
#
# 词法阶段**不剥反斜杠**：成对保留，交给 Expand 按上下文规则处理。
# 理由见下面双引号分支的注释。

# 是不是变量名可以用的字符
our sub is-name-char(Str $c --> Bool) is export {
    return True if $c ge 'a' and $c le 'z';
    return True if $c ge 'A' and $c le 'Z';
    return True if $c ge '0' and $c le '9';
    $c eq '_'
}

# `$` 后面跟的不是变量名、也不是 `{` ⇒ 是 bash 的特殊参数
# （`$?` `$#` `$$` `$!` `$0`…`$9`）。这些我们**不实现**（没有会话状态），
# 标记成 unsupported 交给 sh。
our sub special-dollar(Str $src, Int $i --> Bool) is export {
    return False if $i + 1 >= $src.chars;
    my $nx = $src.substr($i + 1, 1);
    return True if $nx eq '{';
    return False if is-name-char($nx);
    True
}

# ── 主词法 ──────────────────────────────────────────────────────────
# 逐字符状态机。三个模式：
#   bare   —— 空格/制表符分词；`\` 转义下一个字符；引号开启对应模式
#   single —— 单引号内一切原样（连 `\` 都不转义，bash 语义）
#   double —— 双引号内保留 `\` + 下一字符成对；`"` 结束本段
#
# `:cmdsub` = 是否支持命令替换（`$(...)` 与 `` `...` ``）。
#   · False（默认）：命令替换标记成 unsupported → 整行交 sh。
#     **保持默认行为不变**，是为了不破坏既有调用方与测试。
#   · True：命令替换被当作**一个整体**吞进当前的词里
#     （里面的空格不切词 —— bash 语义：命令替换是一个词，
#      空格只在替换**之后**才参与分词）。
our sub lex(Str $src, Bool :$cmdsub = False --> Lexed) is export {
    my @toks;
    my $cur = q{};
    my $has-cur = False;
    my $quoted = False;
    my $mode = 'bare';
    my $bad = q{};

    # `.comb` 给字符列表（不是 `.chars` —— 见文件头规矩 ①）
    my @ch = $src.comb;
    my $n = @ch.elems;
    my $i = 0;

    while $i < $n {
        my $c = @ch[$i];

        # ── 单引号段 ──────────────────────────────────────────────
        if $mode eq 'single' {
            $cur ~= $c;
            $mode = 'bare' if $c eq $SQUOTE;
            $i++;
            next;
        }

        # ── 双引号段 ──────────────────────────────────────────────
        if $mode eq 'double' {
            # 反斜杠 + 任意字符**成对保留**，不剥反斜杠。
            #
            # 【与 V 版的差异 · 修掉一个真 bug】V 版在这里写的是
            # `cur += 被转义字符`（反斜杠被丢掉），于是源文本里的 `\"`
            # 在词法阶段就变成了裸 `"` —— **提前结束引号段**，
            # 后面整段内容会被当成新词切分。
            # 保留成对字符是安全的：Expand 阶段按 bash 规则再处理一次
            # （双引号内只有 `" \ $ \`` 四个字符的反斜杠有转义意义）。
            if $c eq $BSL and $i + 1 < $n {
                $cur ~= $c ~ @ch[$i + 1];
                $i += 2;
                next;
            }
            if $c eq $DQUOTE {
                $mode = 'bare';
                $cur ~= $c;
                $i++;
                next;
            }
            # 双引号内的命令替换：`$(...)` / `` `...` ``
            # 开启 `:cmdsub` 时整块吞掉（不切词）；否则标记成不支持。
            if $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq '(' {
                my $end = $cmdsub ?? find-cmdsub-end($src, $i + 1) !! -1;
                if $end >= 0 {
                    $cur ~= $src.substr($i, $end - $i + 1);
                    $i = $end + 1;
                    next;
                }
                $bad = 'command substitution $(...) inside double quotes';
            }
            if $c eq $TICK {
                my $end = $cmdsub ?? find-backtick-end($src, $i) !! -1;
                if $end >= 0 {
                    $cur ~= $src.substr($i, $end - $i + 1);
                    $i = $end + 1;
                    next;
                }
                $bad = 'command substitution inside double quotes';
            }
            if $c eq $DOLLAR and special-dollar($src, $i) {
                $bad = 'special parameter ($? / $$ / $1 ...) inside double quotes';
            }
            $cur ~= $c;
            $i++;
            next;
        }

        # ── 裸模式 ────────────────────────────────────────────────
        # 反斜杠转义：反斜杠 + 任意字符算**同一个词的一部分**
        # （`a\ b` 是一个词，不是两个词）。成对保留，Expand 再剥。
        if $c eq $BSL and $i + 1 < $n {
            $cur ~= $c ~ @ch[$i + 1];
            $has-cur = True;
            $quoted = True;        # 转义过的字符不参与 glob
            $i += 2;
            next;
        }

        # 空白分词
        if $c eq ' ' or $c eq $TAB {
            if $has-cur {
                @toks.push: Token.new(:kind('word'), :text($cur), :quoted($quoted));
                $cur = q{};
                $has-cur = False;
                $quoted = False;
            }
            $i++;
            next;
        }

        # 单引号：开启单引号段
        if $c eq $SQUOTE {
            $mode = 'single';
            $has-cur = True;
            $quoted = True;
            $cur ~= $c;
            $i++;
            next;
        }

        # 双引号：开启双引号段
        if $c eq $DQUOTE {
            $mode = 'double';
            $has-cur = True;
            $quoted = True;
            $cur ~= $c;
            $i++;
            next;
        }

        # ── 操作符 ────────────────────────────────────────────────
        if $c eq '|' or $c eq ';' or $c eq '&' {
            if $has-cur {
                @toks.push: Token.new(:kind('word'), :text($cur), :quoted($quoted));
                $cur = q{};
                $has-cur = False;
                $quoted = False;
            }
            # `&&` / `||` 必须合并成**单个** op：拆成两个会让 parser 看成
            # 两条流水线（`a && b` 变成 `a` 与 `b` 两条），语义全错。
            # 合并后由 parser 标记 unsupported → 整段交 sh。
            if $c eq '|' and $i + 1 < $n and @ch[$i + 1] eq '|' {
                @toks.push: Token.new(:kind('op'), :text('||'));
                $i += 2;
                next;
            }
            if $c eq '&' and $i + 1 < $n and @ch[$i + 1] eq '&' {
                @toks.push: Token.new(:kind('op'), :text('&&'));
                $i += 2;
                next;
            }
            # `&>` / `&>>` = stdout+stderr 一并重定向（bash 语义）。
            # 不合并的话 parser 看到裸 `&` 会把当前命令提前切掉，
            # 重定向落到错误的 command 上。
            if $c eq '&' and $i + 1 < $n and @ch[$i + 1] eq '>' {
                if $i + 2 < $n and @ch[$i + 2] eq '>' {
                    @toks.push: Token.new(:kind('op'), :text('&>>'));
                    $i += 3;
                }
                else {
                    @toks.push: Token.new(:kind('op'), :text('&>'));
                    $i += 2;
                }
                next;
            }
            # 裸 `&` = 后台作业 —— 不实现（要作业控制），交 sh
            if $c eq '&' {
                $bad = 'background job (&)';
            }
            @toks.push: Token.new(:kind('op'), :text($c));
            $i++;
            next;
        }

        # `!` 只在**词首**切出 op（`echo hi!` 里的 ! 属于词内容）
        if $c eq '!' and !$has-cur {
            @toks.push: Token.new(:kind('op'), :text('!'));
            $i++;
            next;
        }

        # `<` / `>` 家族
        if $c eq '<' or $c eq '>' {
            if $has-cur {
                @toks.push: Token.new(:kind('word'), :text($cur), :quoted($quoted));
                $cur = q{};
                $has-cur = False;
                $quoted = False;
            }
            if $c eq '>' and $i + 1 < $n and @ch[$i + 1] eq '>' {
                if $i + 2 < $n and @ch[$i + 2] eq '>' {
                    # `>>>` 不是我们要的语法 → 交 sh
                    @toks.push: Token.new(:kind('op'), :text('>>>'));
                    $bad = '>>> redirect';
                    $i += 3;
                }
                else {
                    @toks.push: Token.new(:kind('op'), :text('>>'));
                    $i += 2;
                }
                next;
            }
            if $c eq '<' and $i + 1 < $n and @ch[$i + 1] eq '<' {
                if $i + 2 < $n and @ch[$i + 2] eq '<' {
                    # `<<<` herestring（字符串当 stdin）—— 不实现 → 交 sh
                    @toks.push: Token.new(:kind('op'), :text('<<<'));
                    $bad = 'herestring (<<<)';
                    $i += 3;
                    next;
                }
                # `<<` / `<<-`：heredoc。分隔符是**下一个词**（由 Parser 取）。
                # `<<-` 的 `-` 必须**紧跟** `<<`（bash 规则：`<< -EOF` 的分隔符
                # 是 `-EOF`，不是 `EOF`）。
                my $strip = False;
                my $adv = 2;
                if $i + 2 < $n and @ch[$i + 2] eq '-' {
                    $strip = True;
                    $adv = 3;
                }
                @toks.push: Token.new(:kind('op'), :text($strip ?? '<<-' !! '<<'));
                $i += $adv;
                next;
            }
            # `>&` / `<&` = fd 复制（2>&1 / >&2）
            if $i + 1 < $n and @ch[$i + 1] eq '&' {
                @toks.push: Token.new(:kind('op'), :text($c ~ '&'));
                $i += 2;
                next;
            }
            @toks.push: Token.new(:kind('op'), :text($c));
            $i++;
            next;
        }

        # ── 命令替换：$(...) 与 `...`（整块算**一个词**的一部分）──
        #
        # 必须整块吞掉：`$(echo a b)` 里有一个空格，
        # 按普通字符处理会被切成两个词 —— 而 bash 里命令替换是**一个词**，
        # 空格只在替换**之后**才参与分词（Expand 的 split-frags 负责）。
        if $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq '(' {
            my $end = $cmdsub ?? find-cmdsub-end($src, $i + 1) !! -1;
            if $end >= 0 {
                $cur ~= $src.substr($i, $end - $i + 1);
                $has-cur = True;
                $i = $end + 1;
                next;
            }
            $bad = 'command substitution $(...)';
        }
        if $c eq $TICK {
            my $end = $cmdsub ?? find-backtick-end($src, $i) !! -1;
            if $end >= 0 {
                $cur ~= $src.substr($i, $end - $i + 1);
                $has-cur = True;
                $i = $end + 1;
                next;
            }
            $bad = 'command substitution (`)';
        }

        # ── 不原生支持的裸字符 ────────────────────────────────────
        # 子 shell / 复合命令 / 花括号展开 / 命令替换 —— 一律交 sh。
        # 判据是**裸位置**（引号内不算）：`awk '{print $1}'` 里的 `{` 是字面量。
        if $c eq '(' or $c eq ')' {
            $bad = 'subshell ( )';
        }
        if $c eq '{' or $c eq '}' {
            $bad = 'brace / compound command';
        }
        if $c eq $DOLLAR and special-dollar($src, $i) {
            $bad = 'special parameter ($? / $$ / $1 ...)';
        }

        $cur ~= $c;
        $has-cur = True;
        $i++;
    }

    # 收尾：没闭合的引号照样出词（展开阶段会看到没配对的引号）
    if $has-cur {
        @toks.push: Token.new(:kind('word'), :text($cur), :quoted($quoted));
    }

    # ⚠ 先拷贝再传：命名实参里的数组是**后期绑定**的（保存变量而不是值）。
    my @t-snap = @toks;
    Lexed.new(:tokens(@t-snap), :unsupported($bad))
}

# ── 这个词里有没有**未被引号保护**的 glob 字符 ──────────────────────
# bash 规则：只有裸位置的 `*` / `?` 才触发 glob。
#   `*.txt`  → glob
#   `"*.txt"`→ 不 glob（引号保护）
#   `\*.txt` → 不 glob（转义保护）
#   `a\*b*`  → glob（只有第一个 * 被保护，第二个仍生效）
# 所以判据不能是「词里含不含引号」（V 版的 is_quoted 就是这么粗的），
# 必须**逐字符按上下文**看。
#
# `:cmdsub` = 命令替换区域要不要跳过。跳过是对的：`$(echo *.txt)` 里的
# `*` 属于**内层**命令，不是外层词的 glob 模式。
#
# ⚠ **展开流水线已经不用这个函数了** —— 片段模型（Expand::Frag）能直接
#   看出每个字符来自哪种上下文，glob 活性是**逐片段**判断的，比这里
#   「整词里有没有裸位置的 `*`」精确（能区分 `a"*"b`）。
#   本函数保留给外部调用者与测试。
our sub has-unquoted-glob(Str $s, Bool :$cmdsub = False --> Bool) is export {
    my @ch = $s.comb;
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
            $mode = 'bare' if $c eq $DQUOTE;
            $i++;
            next;
        }
        if $c eq $BSL and $i + 1 < $n { $i += 2; next }
        if $c eq $SQUOTE { $mode = 'single'; $i++; next }
        if $c eq $DQUOTE { $mode = 'double'; $i++; next }
        if $cmdsub and $c eq $DOLLAR and $i + 1 < $n and @ch[$i + 1] eq '(' {
            my $e = find-cmdsub-end($s, $i + 1);
            if $e >= 0 { $i = $e + 1; next }
        }
        if $c eq '*' or $c eq '?' { return True }
        $i++;
    }
    False
}
