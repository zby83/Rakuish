unit module Rakuish::REPL::LineEditor;

# ==================================================================
# 行编辑 / 提示符（设计文档 §8.2 / §14）
# ==================================================================
#
# 0.27.2 起本模块**持有实现**（原先只是往 Rakuish::Loop 转发的门面）。
#
# 这里集中三类东西：
#   1. 终端事实 —— 宽度、是否 tty、颜色能力（resolve-color）
#   2. 提示符   —— 左侧（路径 + 上一格状态 + 续行）+ 最右列（时间 / git 分支）
#   3. 上一格执行状态变量 —— $LAST-EXIT / $LAST-OK / $LAST-ELAPSED-MS
#
# 为什么状态变量在"行编辑"模块里：它们的**唯一读者**是 prompt-for()。
# 执行侧只写不读（写完就没它事了），放这里让"写 -> 读"的链路一口可见，
# 比放在执行模块里更不容易断。
#
# 依赖方向：LineEditor -> {Platform, REPL::Transcript(颜色)}, **不依赖 Loop**。

use Rakuish::Platform;                     # platform()
use Terminal::Capabilities::Autodetect;    # resolve-color 的终端能力探测
use Rakuish::REPL::Transcript;             # $C-* 颜色常量

# git-branch() 要起真进程（`git rev-parse`），用内建 &CORE::run —— 这里也要留一份：
# `use Rakuish::Result` 会把 `run` 遮蔽成 DSL 版本（返回 Result 而不是 Proc）。
my &CORE-RUN = &CORE::run;

# 跨工具约定：设了 NO_COLOR（任何值）→ 强制无 ANSI；FORCE_COLOR（非 0）→ 强制开；
# 否则用 Terminal::Capabilities::Autodetect 检测真实能力（支持 kitty/
# VTE/WT/Alacritty/iTerm/Konsole/Ghostty/WezTerm/tmux/screen/zellij 等 15+ 模拟器）。
# 管道/重定向自动关。
our sub resolve-color(--> Bool) is export {
    my $nc = (%*ENV<NO_COLOR> // q{}).Str;
    return False if $nc.chars;                          # NO_COLOR 强制关
    my $fc = (%*ENV<FORCE_COLOR> // q{}).Str;
    return True  if $fc.chars && $fc ne '0';           # FORCE_COLOR 强制开
    return False unless (try $*OUT.t);      # 管道/重定向 → 关
    # Terminal::Capabilities::Autodetect（纯 env 检测，不 spawn 子进程）
    try {
        my ($caps, $terminal, $ver) = terminal-env-detect();
        return True  if $caps.color24bit || $caps.color8bit || $caps.color3bit;
        return False;
    }
    # fallback（Terminal::Capabilities 不可用时）
    my $term = (%*ENV<TERM> // q{}).Str;
    return True  if $term ~~ / ('color'|'256'|'24bit'|'truecolor') /;
    return False if $term ~~ / ('dumb'|'vt100') /;
    return ?(%*ENV<RAKUISH_COLOR> // '1');
}

our Int $LAST-EXIT is export = 0;                  # 上一格 shell/builtin 的退出码（Raku eval 成功 → 0，失败 → 1）

our Bool $LAST-OK is export = True;                # 上一格执行是否成功（eval ok / exit-code 0）

our $LAST-ELAPSED-MS is export = 0;                # 上一格执行耗时（ms）

our Int $DURATION-THRESHOLD-MS is export = 2000;   # 命令时长阈值：超过才显示（默认 2s）

our Int $LAST-SH-RC is export = 0;                 # shell-dispatch 返回的退出码（供 LAST-* 更新用）

our %GIT-BRANCH-CACHE is export;                # 路径 → 分支名缓存

our Int $RIGHT-PROMPT-WIDTH is export = 0;      # 终端宽度缓存（0 = 未初始化）

our sub get-terminal-width(--> Int) is export {
    my $env-col = (%*ENV<COLUMNS> // '').Int;
    return $env-col if $env-col > 0;
    platform().default-term-width;
}

our sub invalidate-terminal-width() is export {
    $RIGHT-PROMPT-WIDTH = 0;
}

our sub git-branch(--> Str) is export {
    my $cwd = $*CWD.Str;
    return %GIT-BRANCH-CACHE{$cwd} if %GIT-BRANCH-CACHE{$cwd}:exists;
    # &CORE-RUN 数组形式：['sh', '-c', 完整命令字符串]
    my $esc = $cwd.subst("'", "'\''");
    my $cmd = "cd '$esc' && git rev-parse --abbrev-ref HEAD";
    my $proc = &CORE-RUN(['sh', '-c', $cmd], :out);
    my $out = q{};
    if $proc.exitcode == 0 {
        my $raw = try { $proc.out.slurp(:close).chomp };
        $out = $raw.Str // q{};
    }
    if $out.chars {
        my $b = $out;
        $b = '(detached)' if $b eq 'HEAD';
        %GIT-BRANCH-CACHE{$cwd} = $b;
        return $b;
    }
    %GIT-BRANCH-CACHE{$cwd} = q{};
    return q{};
}

our sub right-prompt(--> Str) is export {
    # 取终端宽度（带缓存）
    my Int $term-w = $RIGHT-PROMPT-WIDTH;
    if $term-w == 0 {
        $term-w = get-terminal-width();
        $RIGHT-PROMPT-WIDTH = $term-w;
    }
    # 拼右侧文本：HH:MM  git:main
    my $dt = now.DateTime;
    my $time = sprintf('%02d:%02d', $dt.hour, $dt.minute);
    my $branch = git-branch();
    my $right-text = $time;
    $right-text ~= '  git:' ~ $branch if $branch;
    # ANSI CUP 序列：保存光标 → 移到最右列 → 画灰色 → 恢复光标
    my Int $col = $term-w - $right-text.chars + 1;  # 1-indexed
    $col = 1 if $col < 1;
    return "\e[s\e[{$col}G\e[90m$right-text\e[0m\e[u";
}

our sub invalidate-git-cache() is export {
    %GIT-BRANCH-CACHE = Hash.new;
    invalidate-terminal-width();
}

sub shorten-path(Str $p --> Str) {
    return $p if $p eq q{};
    my Str $home = ($*HOME // $*CWD).Str;
    my $s = $p;
    if $s.starts-with($home ~ '/') || $s eq $home {
        $s = '~' ~ $s.substr($home.chars);
    }
    my @segs = $s.split('/').grep({ $_ ne q{} });
    if @segs.elems ≤ 3 { return $s }
    my @tail = @segs.tail(3);
    if $s.starts-with('~/') { return '~/.../' ~ @tail.join('/') }
    return '/.../' ~ @tail.join('/');
}

# 状态片段在左侧路径之前拼接，这样 LineEditor 会把它当作 prompt 一部分。
our sub prompt-for(Bool $continuing, Str $cwd, Bool :$color = False --> Str) is export {
    # ── 续行提示符 ──（左侧缩进 + ....1>，右侧不显示状态）
    if $continuing {
        return ($color ?? $C-DIM ~ '      ....1> ' ~ $C-RESET !! '      ....1> ');
    }

    # ── 状态片段拼接（成功零噪音、失败即时反馈）──
    my $status = q{};
    # 失败 exit code —— 即使 NO_COLOR 也显示（只用 ASCII，零 ANSI）
    if !$LAST-OK || $LAST-EXIT != 0 {
        my $code = $LAST-EXIT // 1;
        if $color {
            $status = $C-BRED ~ '[' ~ $code ~ '] ✗ ' ~ $C-RESET;
        } else {
            $status = '[exit=' ~ $code ~ '] ';   # ASCII 降级：管道/NO_COLOR 也能看见
        }
    }
    # 命令时长阈值（>2s 才显示）
    if $LAST-ELAPSED-MS.defined && $LAST-ELAPSED-MS > $DURATION-THRESHOLD-MS {
        my $sec = $LAST-ELAPSED-MS / 1000.0;
        if $color {
            $status ~= $C-DIM ~ sprintf('%.1fs ', $sec) ~ $C-RESET;
        } else {
            $status ~= sprintf('%.1fs ', $sec);
        }
    }

    # ── 右提示符（终端最右列）── 续行/无 TTY 时跳过
    my $right = q{};
    unless $continuing {
        $right = right-prompt() if try $*OUT.t;
    }

    # ── 主 prompt ──
    my $short = $cwd eq q{} ?? q{} !! shorten-path($cwd);
    my $main = $color
        ?? ($C-BCYAN ~ 'rakuish' ~ $C-RESET ~ ':'
            ~ ($short eq q{} ?? q{} !! $C-DIM ~ $short ~ $C-RESET)
            ~ '> ')
        !! ('rakuish:' ~ ($short eq q{} ?? q{} !! $short) ~ '> ');

    return $status ~ $right ~ $main;
}

# 报出实际拿到的编辑器名—— 用户第一眼就该知道行编辑有没有生效
# （拿不到 LineEditor 会静默回落到 Readline/Fallback，体验差别很大）。
our sub welcome-text(Str $editor, Bool :$color = False --> Str) is export {
    # 精简欢迎语：两行标题 + 一行提示（保留编辑器名 + quit）
    my $t1 = $color
        ?? $C-BCYAN ~ '  Rakuish' ~ $C-RESET
        !! '  Rakuish';
    my $t2 = $color
        ?? $C-DIM ~ '  ─────────────────────────────────────' ~ $C-RESET
        !! '  ─────────────────────────────────────';
    my $line1 = $color
        ?? $C-DIM ~ '双语言 REPL · Raku + shell 同屏' ~ $C-RESET
        !! '双语言 REPL · Raku + shell 同屏';
    my $line2 = '编辑器: ' ~ $editor ~ ' · %quit 退出 · %-magic 看命令 · !/` 跑 shell';
    return "$t1
$t2
$line1
" ~ ($color ?? $C-DIM ~ $line2 ~ $C-RESET !! $line2) ~ "
";
}

# 设置终端窗口/标签页标题（OSC 0 转义）。非 tty 时不输出，避免污染管道与测试捕获。
our sub set-terminal-title(Str $title --> Nil) is export {
    my Bool $tty = False;
    try { $tty = $*OUT.t; }
    return unless $tty;
    $*OUT.print(chr(27) ~ ']0;' ~ $title ~ chr(7));
    Nil
}
