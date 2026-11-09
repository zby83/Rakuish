unit module Rakuish::REPL::ShellDispatch;

# ==================================================================
# shell 行派发 / 转义工具（设计文档 §14）
# ==================================================================
#
# 0.27.2 从 Rakuish::Loop 迁出。这里回答三个问题：
#   1) 这一行是不是 shell 行（rather than Raku 表达式）？
#   2) 是的话该用哪个后端（bash / cmd / native / 直接 exec）？
#   3) 转义与中文输出细节（quote、expand-path、ls 着色）。
#
# 依赖方向：ShellDispatch -> {Platform, Eval, Shell::Engine, Shell::Platform,
# Config, REPL::Transcript, REPL::LineEditor, Slow}；**不反向依赖 REPL::Loop**。

use Rakuish::Platform;
use Rakuish::Eval;               # LexState：interpolate-raku-in-shell 的上下文参数
use Rakuish::Shell::Engine;      # run-engine：旧栈 daemon 客户端 / @SHELL-BACKENDS
use Rakuish::Shell::Platform;    # env-path / split-path / lookup-executable / is-exec
use Rakuish::Config;             # new-engine()：v0.2 新栈是否生效
use Rakuish::REPL::Transcript;   # $C-* 配色常量
use Rakuish::REPL::LineEditor;   # $LAST-SH-RC：上一次 shell 派发的退出码
use Rakuish::Slow;               # number-lines / summary-line（!cmd 带 --numbers 时标注）
use Terminal::ANSIColor;

our sub shell-run(Str $body, Hash $bodies = Hash.new,
              Bool :$capture = False, Str :$backend = q{} --> Any) is export {
    if Rakuish::Config::new-engine() && $backend eq q{} {
        require ::('Rakuish::Shell::NewStack');
        return &::('Rakuish::Shell::NewStack::run-line')($body, :$capture);
    }
    run-engine($body, $bodies, :$capture, :$backend);
}

our sub change-dir-native(Str $p --> int32) is export {
    platform().set-cwd($p) ?? 0 !! -1;
}

our sub executable-in-path(Str $name --> Str) is export {
    return q{} unless $name.chars;
    my $P = platform();
    my $found = $P.lookup-executable($name, $P.split-path($P.env-path($P.env)), $P.env);
    ($found.defined && $found.Str.chars) ?? $found.Str !! q{};
}

our @RAKU-WORDS is export = <my our state has does class role enum grammar token rule regex
                    sub method multi submethod constant
                    if else elsif unless with without orelse given when default
                    for loop while until repeat do
                    return last next redo try CATCH
                    use need
                    say put print get prompt
                    die warn note fail>;

our sub shell-candidate(Str $src --> Str) is export {
    my $line = $src.trim;
    return q{} unless $line.chars;
    my $w = $line.words[0] // q{};
    return q{} unless $w.chars;

    # sigil 开头 —— 肯定是 Raku（变量 / 容器 / &code）
    my $c0 = $w.substr(0, 1);
    return q{} if $c0 eq q{$} or $c0 eq q{@} or $c0 eq q{%} or $c0 eq q{&};

    # 关键字 / 内建子
    return q{} if $w (elem) @RAKU-WORDS;

    # 词形：只允许命令名里会出现的字符。出现 ( ) { } [ ] ; , = ' " 等一律拒绝。
    for $w.comb -> Str $c {
        next if $c ~~ /\w/;
        return q{} unless $c eq q{-} or $c eq q{-} or $c eq q{_}
                         or $c eq q{.} or $c eq q{/} or $c eq q{+};
    }

    executable-in-path($w)
}

our sub has-shell-assignment(Str $src --> Bool) is export {
    my $line = $src.trim;
    return False unless $line.chars;
    my $w = $line.words[0] // q{};
    return False unless $w.chars;

    # 首词必须含 '='
    return False unless $w.contains(q{=});

    # '=' 之后的部分不能有 shell 元字符（有则是组合语法，让 has-shell-ops 拦）
    my $eq-pos = $w.index(q{=});
    return False if $eq-pos == 0;       # =var 不可能是 shell 赋值
    my $before = $w.substr(0, $eq-pos);

    # '=' 之前必须是合法 shell 变量名
    return False unless $before ~~ /^ <[A..Z a..z _]> \w* $/;

    # sigil 开头的首词 shell-candidate 已经拒了，这里再挡一层双保险
    my $c0 = $before.substr(0, 1);
    return False if $c0 eq q{$} or $c0 eq q{@} or $c0 eq q{%} or $c0 eq q{&};

    True
}

our sub should-auto-shell(Str $src --> Str) is export {
    my $cand = shell-candidate($src);
    return $cand if $cand.chars;

    if has-shell-assignment($src) {
        my $line = $src.trim;
        my $w = $line.words[0];
        return "shell assignment: $w";
    }

    q{}
}

our sub shell-escape(Str $s --> Str) is export {
    return q{''} if $s eq q{};
    my $escaped = $s.subst(q{'}, q{'\''}, :g);
    q{'} ~ $escaped ~ q{'}
}

our sub interpolate-raku-in-shell(Str $cmd, LexState :$state --> Str) is export {
    return $cmd unless $cmd.contains('{{');

    my $lex = $state.defined
        ?? Rakuish::Eval::LexState.new(accum => $state.accum, prev-out => $state.prev-out)
        !! Rakuish::Eval::LexState.new;

    my $result = $cmd;
    # 非贪婪匹配 {{...}}：内部分隔符必须是最靠里的 }}
    while $result ~~ / \{\{ (.*?) \}\} / {
        my $expr = $0.Str;
        my $val = q{};
        my $r = Rakuish::Eval::eval-cell($expr, :state($lex));
        if $r.ok and $r.value.defined {
            $val = shell-escape($r.value.Str);
        }
        $result = $result.subst(q{'{{' ~ $expr ~ '}}'}, $val);
    }
    $result
}

our sub split-backend-prefix(Str $cmd --> List) is export {
    my $t = $cmd.trim;
    if $t.starts-with('@') {
        my $sp = $t.index(' ') // -1;
        if $sp > 1 {
            my $name = $t.substr(1, $sp - 1);
            if $name (elem) @SHELL-BACKENDS {
                return ($name, $t.substr($sp + 1).trim);
            }
        }
    }
    (q{}, $t)
}

our sub shell-note(Str $exe, Bool :$color = False --> Str) is export {
    my $tag = q{[shell] };
    $tag = $C-YELLOW ~ $tag ~ $C-RESET if $color;
    $tag ~ $exe
}

our sub shell-dispatch(Str $cmd, Hash $bodies = Hash.new,
                                             LexState :$state --> Nil) is export {
# ── C1: {{...}} Raku 插值 ── 在 bash 解释之前先过一遍插值。传克隆的 LexState
#       （能访问 my/our，但求值结果不写回外层 accum —— 避免污染跨 cell 状态）。
$cmd = interpolate-raku-in-shell($cmd, :$state) if $cmd.contains('{{');
    # 选项写**前置**：先写选项、再写命令。理由与 IPython 的 magic 一致——
    # 前缀在一行开头一眼看得见；写成末尾时分不清是选项还是
    # 要传给被调用的程序的同名参数。
    #
    # **必须用 if/else 而不是「if 里 return」** —— 两条实测差异：
    #   · MoarVM：在 if 块里 return 之后，同一 sub 里后续块的变量
    #     声明会报未声明（编译器 bug，错误却指向后续那行）
    #   · rakupp：返回类型标 Nil 时不接受 return Nil
    #     （No return arguments allowed ...）
    # → 结构化写法两边都过。
    my $want-numbers = False;
    my $real = $cmd.trim;
    # 长度按常量算，不手数 —— 我手数成 13（实际 11），把命令切成了
    # ntf ...，症状是 sh 报 "ntf: not found"，完全看不出是切多了。
    my $opt = '--numbers ';
    if $real.starts-with($opt) {
        $want-numbers = True;
        $real = $real.substr($opt.chars);
    }

    # ⚠ **逐行指定后端**：`!@bash …` / `!@native …`
    #   （`@` 起头不可能是真实命令名 ⇒ 不会与命令冲突 ✓）
    my ($backend, $body) = split-backend-prefix($real);

    # ⚠ `ls-colorize` 必须在**去掉 `--numbers` / `@bash` / `@native` 之后**做 ——
    #   否则 `! --numbers ls`、`!@bash ls` 的命令首词不是 `ls`，不会补
    #   `--color=always`（实测这两条都曾静默不上色）。
    my $shown = $body;                 # 摘要行显示原命令（不含 --color）
    $body = ls-colorize($body);

    if $want-numbers {
        # 加工路径：捕获回来，加行号。
        # 直通路径**不要读 .out** —— 那会把已经流到终端的输出变成空串。
        my $cap = shell-run($body, $bodies, :capture(True), :backend($backend));
        $LAST-SH-RC = $cap.code.Int;
        my $text = $cap.out;
        out-line(number-lines($text, :numbers(True))) if $text.trim ne q{};
        out-line(summary-line(q{!} ~ $shown, $cap.code)) if $cap.code != 0;
    }
    else {
        my $direct = shell-run($body, $bodies, :capture(False), :backend($backend));
        $LAST-SH-RC = $direct.code.Int;
        out-line(summary-line(q{!} ~ $shown, $direct.code)) if $direct.code != 0;
    }
    Nil
}

our sub strip-quotes(Str $s --> Str) is export {
    my $t = $s;
    if $t.chars >= 2 {
        if ($t.starts-with(q["]) && $t.ends-with(q["]))
        || ($t.starts-with(q[']) && $t.ends-with(q['])) {
            $t = $t.substr(1, $t.chars - 2);
        }
    }
    $t
}

our sub expand-path(Str $s --> Str) is export {
    my $o = $s;
    return %*ENV<HOME> // $*HOME.Str if $o eq '~';
    if $o.starts-with('~/') {
        return (%*ENV<HOME> // $*HOME.Str) ~ $o.substr(1);
    }
    # $VAR 展开（%*ENV），只做一次、不递归
    $o = $o.subst(:g, /\$ (<[_A..Za..z]><[_A..Za..z0..9]>*) /,
                   -> $/ { %*ENV{$0} // q{} });
    $o
}

our sub shell-quote(Str $p --> Str) is export {
    if $p.chars == 0 { return q{''} }
    if $p ~~ /^ <[A..Za..z0..9_./,-]> + $/ { return $p }  # 安全字符直接返回
    # 单引号包裹 + 内部 ' → '\''
    my $esc = $p.subst(q['], q['\'']);
    return qq['$esc'];
}

our sub change-dir(Str $target, Bool :$color = False --> Str) is export {
    my $raw = strip-quotes($target.trim);
    # ⚠ 0.16.7（§10.1 #10）：`cd -` —— 回上一个目录（bash 行为）。
    #   以前只有 `Builtins.cd-into`（裸 `cd` / `!cd` / 脚本那条路）认 `-`，
    #   `%cd` 不认 ⇒ **同一个 shell 语义两套结果**。
    #   报错措辞与 `cd-into` 逐字一致（0.16.4 的 C1 定的口径）。
    my $here = $*CWD.absolute.Str;
    if $raw eq '-' {
        my $old = (%*ENV<OLDPWD> // q{});
        if $old eq q{} {
            return ($color ?? $C-RED !! q{})
                ~ "cd: OLDPWD 没设置"
                ~ ($color ?? $C-RESET !! q{});
        }
        $raw = $old;
    }
    $raw = '~' if $raw eq q{};                 # 无参数 → 回家目录
    my $expanded = expand-path($raw);
    # ⚠ **归一化**（0.16.3 修）：上面拼出来的是**字面路径**，会带 `..` 与重复斜杠
    #   （`cd ..` ⇒ `/home/zby/..`；`cd ../..` ⇒ `/home/zby/../..//..`）——
    #   拿它当 cwd，提示符、`pwd`、`PWD` 就一直挂着脏路径（用户实测截图）。
    #   `.resolve` 消掉 `.` / `..` / 重复斜杠，并把符号链接解析成实际位置
    #   （与内核 chdir 的落点一致）。解析不了就原样返回（目标不存在由 `.d` 兜底）。
    my $raw-abs = $expanded.IO.is-absolute ?? $expanded.IO !! $*CWD.add($expanded);
    my $abs = (try $raw-abs.resolve) // $raw-abs;
    # ⚠ 0.16.4：**三段式**报错，与 `Builtins.cd-into`（REPL 裸 `cd` / 脚本那条路）
    #   **逐字一致** —— 以前这里是「不是目录或不存在」一句带过，于是同一个错误
    #   有两套说法（`cd /nope` 报「没有这个目录」，`%cd /nope` 报「不是目录或不存在」），
    #   用户会以为碰到的不是同一个错。措辞以 `cd-into` 那份为准（它分得最细）。
    unless $abs.e {
        return ($color ?? $C-RED !! q{})
            ~ "cd: 没有这个目录：{$expanded}"
            ~ ($color ?? $C-RESET !! q{});
    }
    unless $abs.d {
        return ($color ?? $C-RED !! q{})
            ~ "cd: 不是目录：{$expanded}"
            ~ ($color ?? $C-RESET !! q{});
    }
    # 真正的 chdir 系统调用：MoarVM 上 $*CWD= 会顺带 chdir，rakupp 上不会，
    # 故两后端统一用 native chdir 切换进程目录，再同步 $*CWD 变量供提示符显示
    # ⚠ 同步的是**归一化后**的 `$abs`（0.16.3 起）—— 以前同步的是拼出来的字面路径，
    #   于是提示符会一直显示 `/home/zby/..` 这种脏路径。
    my $rc = change-dir-native($abs.Str);
    if $rc != 0 {
        return ($color ?? $C-RED !! q{})
            ~ "cd: 进不去：{$expanded}"
            ~ ($color ?? $C-RESET !! q{});
    }
    $*CWD = $abs;   # 同步变量（rakupp 上 $*CWD= 不改进程目录，仅更新变量）
    invalidate-git-cache();  # cd 后 git 分支/宽度可能变，清缓存

    # ⚠ 0.16.7（§10.1 #10）：**同步 PWD / OLDPWD**（与 `cd-into` 一致）。
    #   以前 `change-dir` 从不碰这两个 ⇒ 引擎（**每条命令重新 spawn**，
    #   靠 `--env-in` / `--env-out` 传状态）看到的 `$PWD` 一直是**旧的**，
    #   `cd -` 更是压根不认。
    #   ⚠ 用**动态 key** 赋值（字面 key 在 rakupp 上会静默失效 —— 与 cd-into 同理）。
    my $k-old = 'OLDPWD';
    my $k-pwd = 'PWD';
    %*ENV{$k-old} = $here;
    %*ENV{$k-pwd} = $abs;

    return ($color ?? $C-GREEN !! q{})
        ~ "cd → " ~ $*CWD.Str
        ~ ($color ?? $C-RESET !! q{});
}

# ⚠ 0.27.5：这里的 `human-size` / `list-dir-colored` 已删除。
#   它们曾是 REPL 层**另一套** ls（自己 dir、自己过滤隐藏项、自己着色），
#   和引擎内建 ls 各说各话 —— 同一台机器上 `ls` 有两种真相，正是分裂的源头。
#   现在 `ls` / `ll` 一律转发引擎内建（ll = ls -l），显示统一走 display-text。

our sub ls-colorize(Str $cmd --> Str) is export {
    my $real = $cmd.trim;
    return $real if $real eq q{} || $real.contains('--color');
    # v0.2 新栈的 ls 是内建（输出对象、由 Printer 负责显示），不认 `--color=always`
    # —— 硬塞进去会让它当成待列路径，报 "no such path: --color=always"。
    return $real if Rakuish::Config::new-engine();
    return $real unless $real eq 'ls' || $real.starts-with('ls ');
    my $sp = $real.index(' ');
    $sp.defined ?? $real.substr(0, $sp) ~ ' --color=always ' ~ $real.substr($sp + 1)
                !! $real ~ ' --color=always';
}
