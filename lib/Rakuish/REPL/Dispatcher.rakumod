unit module Rakuish::REPL::Dispatcher;

# ══════════════════════════════════════════════════════════════════
# Rakuish::REPL::Dispatcher —— 行的归属判定（设计文档 §8.2 / SPEC S-1201）
# ══════════════════════════════════════════════════════════════════
#
# v0.1 的教训：REPL 先用一堆正则"猜"这一行是不是 shell（`autoshell`），
# 猜错就 fallback 到 sh，用户永远不知道自己在哪一层。
#
# v0.2 只有两个分支，纯语法判定，不做任何启发式：
#   '!' 开头（`!` 后面可以紧跟空格） → command 模式，交给 Executor
#   其它（含空行）                    → raku 模式，交给 EVAL
#
# 唯一例外：行首 `!` 后面紧跟 `=` 或 `~`（`!=` `!==` `!~~`）按 Raku 处理，
# 否则 Raku 侧的否定比较会被误判成命令。其余一律命令模式。

# 行的归属：'empty' | 'command' | 'raku'
our sub dispatch-kind(Str $line --> Str) is export {
    my Str $s = $line;
    return 'empty' if $s.trim.chars == 0;
    return 'raku' unless $s.starts-with('!');
    # `!=` / `!==` / `!~~` 在行首是 Raku 运算符，不是命令前缀
    my Str $next = $s.chars > 1 ?? $s.substr(1, 1) !! '';
    return 'raku' if $next eq '=' || $next eq '~';
    'command';
}

# 命令体：去掉 `!` 前缀与紧随的空白（只去一层，`! ! ls` 不是递归写法）
our sub command-body(Str $line --> Str) is export {
    my Str $s = $line;
    return '' unless $s.starts-with('!');
    my Str $rest = $s.substr(1);
    $rest.trim-leading;
}

# ══════════════════════════════════════════════════════════════════
# 第二部分：v1 行词法分类 + 续行判定（0.27.2 从 Rakuish::Loop 迁入）
# ══════════════════════════════════════════════════════════════════
#
# 这些函数回答的是同一个问题：「这一行该怎么理解」。v0.2 的新栈前台
# 只有 `!` / 非 `!` 两分支（dispatch-kind），但 REPL 还要兼容 v1 的
# `%` magic / 反引号包裹 / `ls` 内建 / 多行续行等既有语义，所以放在
# 同一个模块里，读的人一眼能看到全部判定口径。
#
# 依赖方向：Dispatcher → {Builtins, Incomplete}，**不依赖 Loop**。

use Rakuish::Builtins;     # builtin-name / expand-alias（判"是不是内建/别名"）
use Rakuish::Incomplete;   # is-incomplete（括号没配平 → 先不算续行）

our Bool $IN-EDIT-SESSION is export = False;          # True = needs-more 强制续行

our $MAGIC-PREFIX is export = q{%};

our $SHELL-PREFIX is export = q{!};

our $BACKTICK is export = q{`};   # 反引号包裹：把 shell 命令的输出捕获为值（bash 式 `cmd`）

# 返回 'magic' / 'shell' / 'raku'。**只看第一个非空白字符**——
# 判别必须廉价且无歧义，自动判别本身就是歧义源（`print` 是 Raku 内建
# 还是 `lpr`？）。所以照抄 IPython：显式前缀，不猜。
our sub kind-of(Str $line --> Str) is export {
    my $t = $line.trim;
    if $t.starts-with($MAGIC-PREFIX) {
        # ⚠ `%STORE{...}` / `%RC<...>` 等哈希访问 —— 必须当 Raku 求值。
        #   判断：第一个 token **内部**含 `{` 或 `<`（`words[0]` 会把 `STORE{x}` 当整体，
        #   所以不能看 token 之后的字符，要看 token 本身）。
        my $rest = $t.substr(1);
        my $tok  = ($rest.words[0] // q{});
        return 'raku' if $tok.contains('{') || $tok.contains('<');
        # 其余 `%xxx` 一律当 magic（已知或未知 —— magic-handler default 分支给 Did you mean）
        return 'magic';
    }
    return 'shell' if $t.starts-with($SHELL-PREFIX);
    return 'shellq' if $t.starts-with($BACKTICK) && $t.chars > 1
                   && $t.ends-with($BACKTICK);
    'raku'
}

# 去掉前缀得到命令体。magic 后面可能还带参数（`%load f.txt`），
# 所以只去前缀、不动其余部分。
# `ls` / `ll` 内建（不带 flag 时列目录、上色）。带 flag 的交给真 ls。
# `ls` / `ll` 内建：这一格是不是 ls？**参数是什么？**
#
# ⚠⚠ 参数必须**返回出来**，不能指望 `$0` 往外传：
#   match 对象变量（`$0`）是**词法作用域**的 —— 在本 sub 里做匹配，
#   调用方的 `$0` **纹丝不动**（实测：调用前后都是 Nil）。
#   0.16.0（P5-1 重构）把正则从 `drive` 里抽进本 sub 之后，
#   `drive` 里的 `my $rest = ($0 // q{}).Str.trim;` 就永远拿到空串
#   ⇒ **`ls <某个文件>` 的参数被静默吃掉**，一律退化成「列当前目录」
#   （连 `ls -la` 的 flag 检查也跟着形同虚设）。0.16.5 修。
#
# 返回：不是 ls 这一格 ⇒ Nil；是 ls ⇒ 参数文本（`ls` 无参数时是空串）。
our sub ls-arg(Str $src --> Str) is export {     # Nil = 不是 ls 这一格
    # ⚠⚠ **不要用 `$0`**（match 对象变量）拿捕获组，两个坑：
    #   ① 它是**块作用域**的 —— 匹配在别的 sub 里做，调用方**拿不到**
    #      （0.16.0 起 `ls` 的参数被静默吃掉，就是这个原因）；
    #   ② 它还会被**语句修饰符**（`unless`）的块**还原** ⇒ 偶尔是 Nil
    #      （实测抛 "Use of Nil in string context"）。
    #   ⇒ 用 `match` 的**返回值**拿：`.list`（= 全部捕获组的值）。
    #   ⚠ 索引口径（实测）：`.list` / `.caps` 是**捕获组**（**不含整段匹配**），
    #     `$m[0]` = 第一个捕获组；`$m[1]` 在只有一个捕获组时是 **Nil**。
    my $m = $src.match(/^ \s* [ 'ls' | 'll' ] [ \s+ (.*?) ]? \s* $/);
    return Nil unless $m;
    my @caps = $m.list;
    return q{} if @caps.elems == 0;          # `ls`（无参数）⇒ 空串
    @caps[0].Str;
}

our sub ls-cell(Str $src --> Bool) is export {
    so ls-arg($src).defined;
}

# P5-1：这一格是不是**真的**交给 Raku 求值？
#
# 脚本模式要一次性编译整份文件，所以规划阶段必须先回答这个问题：
# 判成 Raku 的行会被原样放进编译单元；判成"宿主"的行只能换成一次
# Rakuish::Loop::__script-cell__ 调用（它们要改 cwd / %ENV / 会话状态）。
#
# ⚠ 判据必须与 drive 的分流顺序**一致**（别名 → 内建 → ls → magic/shell）：
#   判宽了，`cd /tmp` 会被当成 Raku 代码编译（语法错误）；
#   判窄了，一段合法 Raku 会被塞给 shell 引擎。
our sub is-raku-cell(Str $src --> Bool) is export {
    return False unless kind-of($src) eq 'raku';
    my Str $bare = strip-prefix($src);
    return False if expand-alias($bare) ne $bare;   # 别名展开（\`hi\` → \`echo hi\`）
    return False if builtin-name($bare) ne '';      # cd/pwd/export/alias/type/exit/source…
    return False if ls-cell($src);                  # ls/ll 内建
    True
}

our sub strip-prefix(Str $line --> Str) is export {
    my $t = $line.trim;
    for $MAGIC-PREFIX, $SHELL-PREFIX {
        return $t.substr(1) if $t.starts-with($_);
    }
    $t
}

# 反引号包裹的整行：`cmd` -> cmd。只去首尾反引号（命令体内部的反引号保留，
# 交给 sh 处理 —— 与 bash 一致）。
our sub strip-backticks(Str $line --> Str) is export {
    my $t = $line.trim;
    return $t.substr(1, $t.chars - 2)
        if $t.starts-with($BACKTICK) && $t.ends-with($BACKTICK) && $t.chars > 1;
    $t
}

# 本格是否"可能在等 else"：全配平、以 `}` 收尾、且首个词是可能有 else
# 分支的构造。已经合并过 else（有以 else/elsif 开头的行）就不再探了。
our sub else-capable-block(Str $src --> Bool) is export {
    my $t = $src.trim;
    return False if $t.chars < 2;
    return False unless $t.substr($t.chars - 1, 1) eq '}';
    return False if is-incomplete($src);        # 没配平 —— 交给 needs-more
    # 已经有**裸 `else`** 分支了：else 之后不可能再接 else，不用再探。
    # `elsif` 不算终点 —— `if/elsif/else` 三段式里 elsif 后面还可能有 else。
    return False if $t ~~ / ^^ \s* 'else' /;
    my $first = $t.words[0] // q{};
    $first eq 'if' || $first eq 'unless' || $first eq 'with' || $first eq 'without';
}

# 下一行是不是"接着上一块"的续行关键字（缩进随意，后面可跟 `{`）。
our sub is-else-continuation(Str $line --> Bool) is export {
    my $t = $line.trim;
    return False if $t eq q{};
    my $w = $t.words[0] // q{};
    $w eq 'else' || $w eq 'elsif' || $w eq 'catch'
        || $w eq 'andthen' || $w eq 'orwith' || $w eq 'notandthen' || $w eq 'notwith';
}

# magic 与 shell 都是单行动作，不参与续行判定。
our sub needs-more(Str $line --> Bool) is export {
    # ── %edit 内置编辑器会话覆盖（路线 1）────────────────────────────
    # 编辑会话内 needs-more 永远返回 True —— 直到末行是 %commit 或 %cancel。
    # 注意：$line 是 join-lines(@parts) 的**多行拼接串**，
    # 所以要从最后一个 \n 之后提取末行的第一个词。
    if $IN-EDIT-SESSION {
        # join-lines 末尾带 \n，先 chomp 掉所有末尾 \n 再取末行
        my Str $trimmed = $line.chomp;
        my $last-line;
        if $trimmed.rindex("\n").defined {
            $last-line = $trimmed.substr($trimmed.rindex("\n") + 1);
        }
        else {
            $last-line = $trimmed;   # 只有一行
        }
        $last-line = $last-line.trim;
        my $last-word = $last-line.words[0] // q{};
        return False if $last-word eq '%commit' || $last-word eq 'commit'
                     || $last-word eq '%cancel' || $last-word eq 'cancel';
        return True;
    }
    return False if kind-of($line) ne 'raku';
    # ⚠ 0.16.7（§10.1 #10）：**内建命令不参与续行判定**。
    #   `cd -` 的行尾 `-` 会被 `is-incomplete` 当成**悬空操作符**
    #   ⇒ REPL 等续行 ⇒ Ctrl-D 后打印「已取消这一块（Ctrl-D）」，
    #   `cd` 根本没执行（实测 0.16.6 及以前）。
    #   内建（cd/pwd/export/read/…）都是**单行动作**，不存在需要续行的情况。
    #   ⚠ 去掉 `%` 前缀再判（`strip-prefix`）才能拿到 `%cd -`：
    #   `kind-of` 的 magic 白名单**没有** `cd`（只有 help/time/load/run/quit/repl/exit/hist/shell/engine），
    #   所以 `%cd -` 的 kind 是 'raku'，它靠**内建通道**执行（`cd-into`，本来就认 `cd -`）。
    my Str $bare = strip-prefix($line);
    return False if builtin-name($bare) ne '';
    is-incomplete($line)
}

# **每段之间必须补换行**：`sub f {` 与 `say 1;` 若粘成`sub f {say 1;}`
# 语义不同（`my 变量x = 1` 与 `1` 粘一起会变成 `my 变量x = 11`）。
our sub join-lines(*@parts --> Str) is export {
    return q{} unless @parts;
    @parts.join("\n") ~ "\n"
}

# 局部扫描辅助：跳过一个引号串（处理 \ 转义），返回 (含首尾引号的串, 新下标)
our sub scan-string(@c, Int $i, Str $q)  is export {
    my Int $n = @c.elems;
    my Str $out = $q;
    my Int $j = $i + 1;
    while $j < $n {
        my Str $ch = @c[$j];
        if $ch eq "\\" && $j + 1 < $n {
            $out ~= "\\" ~ @c[$j + 1];
            $j += 2;
            next;
        }
        if $ch eq $q {
            $out ~= $q;
            return ($out, $j + 1);
        }
        $out ~= $ch;
        $j++;
    }
    ($out, $n)
}

# 局部扫描辅助：按配平括号吃掉一个 q[...] / q(...) / q{...}
our sub scan-bracket(@c, Int $i, Str $close)  is export {
    my Int $n = @c.elems;
    my Str $open = @c[$i];
    my Int $j = $i + 1;
    my Int $depth = 1;
    while $j < $n && $depth > 0 {
        if @c[$j] eq $open { $depth++ }
        elsif @c[$j] eq $close { $depth-- }
        $j++;
    }
    (@c[$i..$j - 1].join(''), $j)
}
