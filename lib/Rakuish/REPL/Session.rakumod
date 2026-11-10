unit class Rakuish::REPL::Session;

# Rakuish::REPL::Session —— API v3 的会话与求值器（ADR-0001 §2.3 / 设计 §5）。
#
# 输入只有两类，没有第三套语言：
#   · `!` 开头（第二个字符不是 = / ~）→ argv 便利入口，等价于 sys.exec(...)
#   · 其余全部（含 `%` 开头）        → Raku 表达式，直接 EVAL
#
# 明确**不做**的事（这是 Phase 3 的产品决策，别再加回来）：
#   · 没有 %magic 分流：`%STORE{...}` / `%RC<...>` 就是 Raku 哈希访问；
#   · 没有 auto-shell：Raku 求值失败就是失败，不偷偷转交外部程序；
#   · 没有反引号 shellq / 管道 / 重定向 / 变量展开 / glob 展开；
#   · 求值器自带，不复用 v2 的 eval-cell（它内置 expand-backticks）。
#
# 原 %magic 的 REPL 状态由本对象承载，用户写 `repl.history` / `repl.config`
# / `repl.trace = True`；纯交互动作（历史回调、外部编辑、中断）走快捷键，
# 见 key-bindings() / handle-key()。本对象**不提供文件 / 进程的旁路**。

use Rakuish::Sys;
use Rakuish::Result;
use Rakuish::Command;
use Rakuish::DSL;
use Rakuish::Incomplete;          # 纯 Raku 多行续行，设计 §5.1 允许复用

my class CapturingOut {
    has @.buf is rw;
    method print(*@a) { @!buf.push(@a.map(*.Str).join); True }
    method say(*@a)   { @!buf.push(@a.map(*.Str).join ~ "\n"); True }
    method put(*@a)   { @!buf.push(@a.map(*.Str).join("\n") ~ "\n"); True }
    method flush()    { Nil }
    method nl-out()   { "\n" }
    method text()     { @!buf.join }
}

has Rakuish::Sys $.sys;
has CommandRegistry $.commands;

# ── 原 %magic 的 REPL 运行时状态（会话级，可读写）────────────────────
has @.history is rw;
has %.config  is rw;
has Bool $.trace is rw = False;
has Bool $.watch is rw = False;
has Bool $.perf  is rw = True;
has Bool $.bt    is rw = False;
has @.perf-hist is rw;
has Int  $.index is rw = 0;
has Bool $.exit-requested is rw = False;
has Int  $.exit-code      is rw = 0;
has Bool $.interrupt-requested is rw = False;

# ── 求值器内部状态 ───────────────────────────────────────────────────
has Str $.accum is rw = '';      # 已成功求值的源码累积（跨格 my）
has Int $.shown is rw = 0;       # 已展示过的 stdout 长度，用于算 delta
has @!pending;                  # 多行续行缓冲

submethod TWEAK() {
    $!sys      = Rakuish::Sys.new unless $!sys.defined;
    $!commands = default-registry()  unless $!commands.defined;
    bind-session($!sys);
}

# ── `!` 的 argv 分词：只处理空格与引号，元字符一律原样当参数 ──────────
# 不做 $VAR / * / ? / | / > / && / ; / heredoc / 命令替换。
method !split-argv(Str $s --> List) {
    my @out;
    my Str $cur   = '';
    my Str $quote = '';
    my Bool $has  = False;
    for $s.comb -> $ch {
        if $quote eq '' {
            if $ch eq "'" || $ch eq '"' {
                $quote = $ch;
                $has = True;
            }
            elsif so($ch ~~ /\s/) {
                if $has { @out.push($cur); $cur = ''; $has = False }
            }
            else { $cur ~= $ch; $has = True }
        }
        else {
            if $ch eq $quote { $quote = '' }
            else             { $cur ~= $ch }
        }
    }
    @out.push($cur) if $has;
    @out.List
}

# ── Raku 求值：累积重 EVAL + stdout delta 去重 ────────────────────────
# 每格把历史源码整份重 EVAL，才有跨格 my/our/sub 持久；重跑历史时会重复
# say 旧内容，因此用 $!shown 只回显本格新增的部分（与 v2 的 CapturingOut
# 同一思路，但不带任何 shell 源码变换）。
method !eval-raku(Str $src --> Result) {
    my Str $full = $!accum.chars ?? $!accum ~ ";\n" ~ $src !! $src;
    my $cap  = CapturingOut.new;
    my $t0   = now;
    my $value;
    my Str $err = '';
    my Bool $ok = True;

    {
        CATCH { default { $ok = False; $err = .message } }
        # 无 sigil 词法绑定：EVAL 里可直接写 sys.read(...) / repl.history /
        # registry.names（实测 MoarVM 上 EVAL 能看到调用处的词法绑定）。
        my \sys      = $!sys;
        my \repl     = self;
        my \registry = $!commands;
        temp $*OUT = $cap;
        $value = EVAL "no worries; do \{ $full \n }";
    }

    my Str $all   = $cap.text;
    my Str $delta = $all.chars > $!shown ?? $all.substr($!shown) !! '';
    $!shown = $all.chars;

    if $ok {
        $!accum = $full;
        $!index = $!index + 1;
        @!history.push($src);
        @!perf-hist.push([$!index, ((now - $t0) * 1000).Int, $src.substr(0, 40)])
            if $!perf;
    }
    Result.new(:ok($ok), :code($ok ?? 0 !! 1), :value($value),
               :out($delta), :err($err), :op<eval>, :elapsed(now - $t0))
}

# ── 主入口 ────────────────────────────────────────────────────────────
method eval-line(Str $line --> Result) {
    return Result.new(:ok, :op<skip>) if $line.trim.chars == 0;

    my Str $t = $line.trim-leading;

    # 1) `!` argv 便利入口。`!=` / `!~~` 是 Raku 运算符，仍按 Raku 求值。
    if $t.starts-with('!') {
        my Str $next = $t.chars > 1 ?? $t.substr(1, 1) !! '';
        if $next ne '=' && $next ne '~' {
            my @argv = self!split-argv($t.substr(1).trim);
            return Result.new(:!ok, :code(127), :op<exec>,
                              :err('! 后面没有命令')) unless @argv.elems;
            my $exe = @argv.shift;
            $!index = $!index + 1;
            @!history.push($line);
            return $!sys.exec($exe, |@argv);
        }
    }

    # 2) 其余一律 Raku（% 开头不再分流）。先处理多行续行。
    my @parts = @!pending.List;
    @parts.push($line);
    my Str $src = @parts.join("\n");

    # Raku 的 `exit` 会真的终止 REPL 进程（v2 用 prelude 覆盖）。这里显式
    # 映射成会话退出请求；这不是新命令表，不改变「只有两类输入」的分流。
    my Str $trim = $src.trim;
    my Bool $is-exit = $trim eq 'exit'
        || so($trim ~~ /^ 'exit' \s+ <[0..9]>+ $/);
    if $is-exit {
        $!exit-requested = True;
        $!exit-code = $trim eq 'exit' ?? 0 !! $trim.split(/\s+/)[*-1].Int;
        @!pending = ();
        return Result.new(:ok, :op<exit>, :value<exit>);
    }

    if is-incomplete($src) {
        @!pending = @parts;
        return Result.new(:ok, :op<more>, :value(@parts.elems));
    }
    @!pending = ();
    self!eval-raku($src)
}

# ── 渲染：值用 .raku，先 decont 避免 Scalar 多打 $ 前缀 ────────────────
method !fmt($v --> Str) {
    my $x = $v<>;
    (try { $x.raku } // $x.Str) // ''
}

# `ls` / `glob` / `recent` 返回的是 List[IO::Path]，不能按默认 .raku 展示成
# `$(IO::Path.new(...), ...)`。这里给一个 shell `ls` 风格的展示：
#   · 只显示 basename，按名字排序；
#   · 非 TTY / 管道下每行一个（与 ls 管道行为一致）；
#   · TTY 下按 COLUMNS 排成多列（与 ls 默认视觉一致）。
method !render-path-list(@paths --> Str) {
    my @names = @paths.map({ .basename }).sort({ .lc });
    return '' unless @names.elems;

    my Bool $tty = False;
    try { $tty = $*OUT.t };
    return @names.join("\n") unless $tty && @names.elems > 1;

    my Int $width = (%*ENV<COLUMNS> // 0).Int;
    $width = 80 if $width <= 0;
    my Int $max = @names.map(*.chars).max;
    my Int $cols = (($width + 2) div ($max + 2)) max 1;
    return @names.join("\n") if $cols <= 1;

    my Int $rows = (@names.elems + $cols - 1) div $cols;
    my @lines;
    for ^$rows -> $r {
        my @cells;
        for ^$cols -> $c {
            my $i = $r * $cols + $c;
            last if $i >= @names.elems;
            @cells.push(@names[$i] ~ (' ' x ($max - @names[$i].chars)));
        }
        @lines.push(@cells.join('  ').subst(/\s+$/, ''));
    }
    @lines.join("\n");
}

# help() / registry.names：命令列表给人看，不要显示成 $("...")。
method !render-command-help(@specs --> Str) {
    my Int $w = @specs.map(*.name.chars).max // 0;
    @specs.sort({ .name }).map({
        .name ~ (' ' x ($w - .name.chars + 2)) ~ .summary
    }).join("\n");
}

# env()：按 shell `env` 的习惯输出 KEY=VALUE，而不是 Raku Hash 的 raku 结构。
method !render-env-hash(%h --> Str) {
    %h.keys.sort({ .Str }).map({
        "{$_}={%h{$_}}"
    }).join("\n");
}

method !render-stat(Stat $s --> Str) {
    my @lines;
    @lines.push("path: {$s.path}");
    @lines.push("type: {$s.type}");
    @lines.push("size: {$s.size}");
    @lines.push("mode: 0{$s.mode.fmt('%o')}") if $s.mode > 0;
    # Windows 的 modified 可能是 1969 年假值；不可信就不显示，别给用户看 -0.15。
    my $y2k = Instant.from-posix(946684800);
    @lines.push("modified: {$s.modified.DateTime.Str}")
        if $s.modified.defined && $s.modified >= $y2k;
    @lines.push("readable: {$s.readable}  writable: {$s.writable}  executable: {$s.executable}");
    @lines.join("\n");
}

method !render-write(WriteResult $w --> Str) {
    my Str $text = "wrote {$w.bytes} bytes to {$w.path}";
    $text ~= ' (backup: ' ~ $w.backup ~ ')' if $w.backup.chars;
    $text ~= ' [non-atomic]' unless $w.atomic;
    $text;
}

method render(Result $r --> Str) {
    my @lines;
    @lines.push($r.out.chomp) if $r.out.chars;
    # 只有 Raku 求值格才显示 Out[n]：exec 的 value 是审计 Hash（out 已打印），
    # more / skip / exit / key 都不该冒出一个假的表达式结果。
    # 内置命令返回 Result 时直接展示它的 text 渲染（而不是 Result 的 raku 结构）。
    if $r.ok && $r.value.defined && $r.op eq 'eval' {
        my $v = $r.value;
        if $v ~~ Result {
            @lines.push($v.display);
        }
        elsif $v ~~ Positional && $v.elems && $v.all ~~ IO::Path {
            # ls / glob / recent 的 shell 风格列表
            @lines.push(self!render-path-list($v));
        }
        elsif $v ~~ Positional && $v.elems && $v.all ~~ CommandSpec {
            # help() 的命令列表
            @lines.push(self!render-command-help($v));
        }
        elsif $v ~~ Positional && $v.elems && $v.all ~~ Str {
            # registry.names 这类字符串列表，一行一个
            @lines.push($v.join("\n"));
        }
        elsif $v ~~ Str {
            # read / pwd：shell 习惯是直接显示内容/路径，不显示 Raku 引号
            @lines.push($v);
        }
        elsif $v ~~ Hash {
            # env()：shell `env` 风格
            @lines.push(self!render-env-hash($v));
        }
        elsif $v ~~ Stat {
            @lines.push(self!render-stat($v));
        }
        elsif $v ~~ WriteResult {
            @lines.push(self!render-write($v));
        }
        elsif $v ~~ IO::Path {
            # cd / pwd 等单路径结果
            @lines.push($v.Str);
        }
        else {
            @lines.push("Out[{$!index}] = " ~ self!fmt($v));
        }
    }
    @lines.push('错误: ' ~ $r.err.trim) if $r.err.chars;
    @lines.join("\n")
}

# ── 快捷键：纯交互动作不占文本命令 ────────────────────────────────────
method key-bindings(--> Hash) {
    {
        'Up'          => '历史上一格',
        'Down'        => '历史下一格',
        'Ctrl-R'      => '搜索历史（带 :query）',
        'Ctrl-C'      => '中断当前 cell / 清空续行缓冲',
        'Ctrl-D'      => '退出会话',
        'Ctrl-X Ctrl-E' => '用外部编辑器编辑当前输入',
        'Tab'         => '补全（Raku 名字 / 路径 / 命令 spec）',
    }
}

method handle-key(Str $key, Str :$query = '', Int :$at --> Result) {
    given $key {
        when 'Ctrl-C' {
            $!interrupt-requested = True;
            @!pending = ();
            Result.new(:ok, :op<key>, :value<interrupted>)
        }
        when 'Ctrl-D' {
            $!exit-requested = True;
            $!exit-code = 0;
            Result.new(:ok, :op<key>, :value<exit>)
        }
        when 'Ctrl-R' {
            my @hits = @!history.grep({ .contains($query) });
            Result.new(:ok, :op<key>, :value(@hits.List))
        }
        when 'Up' | 'Down' {
            my $i = $at.defined ?? $at !! @!history.elems - 1;
            $i = $i - 1 if $key eq 'Up';
            $i = $i + 1 if $key eq 'Down';
            $i = 0 if $i < 0;
            $i = @!history.elems - 1 if $i >= @!history.elems;
            Result.new(:ok, :op<key>,
                       :value(@!history.elems ?? @!history[$i] !! ''))
        }
        when 'Ctrl-X Ctrl-E' {
            Result.new(:ok, :op<key>, :value<edit-request>)
        }
        default {
            Result.new(:!ok, :code(1), :op<key>,
                       :err("未绑定按键: $key"))
        }
    }
}
