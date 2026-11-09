unit module Rakuish::Engine::Pipeline;

# ══════════════════════════════════════════════════════════════════
# 统一管道（设计文档 §6.4 / SPEC 第 4 章全矩阵）
# ══════════════════════════════════════════════════════════════════
#
# 铁律：管道里**每一段**可以是内建，也可以是外部程序，位置不设限。
# 两种载体在段间自动换乘：
#
#   P-101  字节 → 外部 ：临时文件 + IoSpec.read（所有平台统一走这条）
#   原生管道在 Raku 层不可用：同步 run(:in($handle)) 不是 dup2，而是把上游输出
#   整段读进内存，实测能撑爆 MoarVM。真管道须 posix_spawn + pipe(2)（见 Shell::Posix）。
#   所以这里的中转是永久方案，wait-external 的上限/超时不是装饰。
#   P-102  对象 → 内建 ：内存直传，全程不落盘、不 Str 化
#   P-103  对象 → 外部 ：逐条 Str 序列化成一行一条，落临时文件后进 stdin
#   P-104  字节 → 内建 ：读成文本交给 $ctx<input>
#
# 设计取舍：不判断"该用对象还是文本"，只按上游**实际产出**走 —— 内建给对象，
# 外部给字节。这样 `! ls | where …` 与 `! ls | cat` 都是同一条路径的组合，
# 也就不存在"猜模式"的逻辑。
#
# 本模块通过 `$ex`（Engine::Executor 实例）反向调用 resolve / run-builtin /
# emit / note 等公开方法，不 use Engine::Executor —— 避免循环依赖。

use Rakuish::Platform;
use Rakuish::Parser::AST;
use Rakuish::Control;
use Rakuish::Engine::Redirect;

our sub run-mixed-pipeline($ex, @cmds --> ExitStatus) is export {
    my ExitStatus $last = ExitStatus.new(:exit-code(EXIT-OK));
    my @tmp;
    my $up-obj;               # 上游对象（内存）；Nil 表示"上游不是对象"
    my Str $up-file = '';     # 上游字节（临时文件）；'' 表示"上游不是字节"

    my Int $n = @cmds.elems;

    for @cmds.kv -> $i, $cmd {
        my SimpleCommand $sc = $cmd;
        my @words = $sc.words.List;
        next unless @words.elems;

        my Str $argv0 = $ex.resolve(@words[0]);
        my @word-args = @words.tail(*-1).List;
        my Bool $is-last = $i == $n - 1;

        # ── 内建段：进程内执行（P-102 / P-104）────────────────────
        if $ex.has-builtin($argv0) {
            my $input;
            if $up-obj.defined {
                $input = $up-obj;                     # P-102：对象直传
            }
            elsif $up-file.chars && $ex.plat.exists($up-file) {
                $input = $ex.plat.read-file($up-file);  # P-104：字节读成文本
            }

            $last = $ex.run-builtin($ex.builtin($argv0), @word-args, $input,
                                    :is-first($i == 0));
            last unless $last.success;

            my $value = $ex.last-value;

            if $is-last {
                # 末段落地：显式重定向写文件，否则进 stdout/捕获缓冲（P-107）
                if has-stdout-redirect($sc) { write-redirect($ex, $sc, $value) }
                else { $ex.emit($value) }
                last;
            }

            # 非末段：值留在内存等下游；上游字节文件用完即弃
            if $up-file.chars { @tmp.push($up-file); $up-file = '' }
            # 保留原始形状：Str 就是 Str（`read` 要吃文本），Positional 就是 Positional。
            $up-obj = $value.defined ?? $value !! Nil;
            next;
        }

        # ── 外部程序段（P-101 / P-103）────────────────────────────
        my @args = $ex.expand-args(@word-args);
        my $exe = $ex.plat.lookup-executable($argv0, $ex.plat.split-path($ex.env-path), $ex.env);
        unless $exe.Str.chars {
            $ex.note("rakuish: command not found: {$argv0}");
            cleanup-temp($ex, @tmp);
            return ExitStatus.new(:exit-code(EXIT-NOTFOUND), :found(False));
        }

        my %io = build-io($ex, $sc);

        # stdin：字节文件直连；对象先序列化（P-103）
        my Str $in-path = $up-file;
        if !$in-path.chars && $up-obj.defined {
            $in-path = temp-path($ex, $i);
            $ex.plat.write-file($in-path, value-text($up-obj));
            @tmp.push($in-path);
            $up-obj = Nil;
        }
        %io<in> = IoSpec.read(Path.new(str => $in-path)) if $in-path.chars;

        # stdout：非末段且未显式重定向 → 落临时文件给下游
        my Str $sink = '';
        if !$is-last && %io<out>.kind eq 'inherit' {
            $sink = temp-path($ex, $i);
            @tmp.push($sink);
            %io<out> = IoSpec.write(Path.new(str => $sink));
        }

        # 捕获态 + 末段：没显式重定向的 fd 落临时文件，wait 后收进 capture 缓冲。
        # 否则 IoSpec.inherit 会让输出直冲终端，run-shell-line(:capture) 拿不到。
        my Str $cap-out = '';
        my Str $cap-err = '';
        if $is-last && $ex.capturing {
            my Str $stem = "{$ex.plat.temp-dir.Str}/rakuish-cap-{$*PID}-{(now * 1000).Int}";
            if %io<out>.kind eq 'inherit' {
                $cap-out = $stem ~ '-out.tmp';
                %io<out> = IoSpec.write(Path.new(str => $cap-out));
            }
            if %io<err>.kind eq 'inherit' {
                $cap-err = $stem ~ '-err.tmp';
                %io<err> = IoSpec.write(Path.new(str => $cap-err));
            }
        }

        my $ph = $ex.plat.spawn($exe, @args, $ex.plat.get-cwd, $ex.env,
                                %io<in>, %io<out>, %io<err>);
        $ex.track-process($ph);
        # 本段上游输出落在 $sink（非末段）时，wait 期间要有上限护栏，
        # 否则「上游永不退出」的组合会挂死并把临时文件写成无限大。
        $last = wait-external($ex, $ph, $sink);
        $ex.collect-capture($cap-out, $cap-err) if $cap-out.chars || $cap-err.chars;
        return $ex.interrupt-status if $ex.interrupted;

        if $up-file.chars { @tmp.push($up-file) }   # 上游文件已消费
        $up-file = $sink;                           # 显式重定向时 $sink 为 ''，下游读到空
    }

    cleanup-temp($ex, @tmp);
    $last;
}

# ══════════════════════════════════════════════════════════════════
# 临时文件中转路径的护栏（S-401 的降级态，主要给 Win32 用）
#
# 降级态的本质缺陷：上游必须**先退出**下游才被启动，所以
# `command | head -1` 这类「上游永不结束」的组合会挂死并把临时文件写成无限大。
# 这里给上游两个硬上限，超限即终止该段并判失败，绝不静默增长：
#   RAKUISH_PIPE_TMPLIMIT   单段临时文件上限（字节，默认 64 MiB）
#   RAKUISH_PIPE_TMPTIMEOUT 单段等待上限（秒，默认 60）
# ══════════════════════════════════════════════════════════════════
our sub wait-external($ex, $ph, Str $sink --> ExitStatus) is export {
    return $ex.plat.wait($ph) unless $sink.chars;

    my $env-limit = %*ENV<RAKUISH_PIPE_TMPLIMIT>;
    my $env-time  = %*ENV<RAKUISH_PIPE_TMPTIMEOUT>;
    my Int $limit   = ($env-limit.defined && $env-limit.Str.trim.chars) ?? $env-limit.Int !! 64 * 1024 * 1024;
    my Int $timeout = ($env-time.defined  && $env-time.Str.trim.chars)  ?? $env-time.Int  !! 60;

    # ⚠ 只允许**主线程**调 plat.wait：RV/Proc 的 wait 不是线程安全的，
    # 两个线程同时 wait 同一个 close 之间的临界区会偶发拿到空的退出码（实测 3 次 1 次）。
    # 所以监控线程只做两件事：量临时文件大小、超限时 terminate —— 从不 wait。
    my Instant $t0 = now;
    my Bool $aborted = False;
    my Bool $stop-watch = False;
    # ⚠ 线程方向是反的：不能让工作线程 sleep、主线程 waitpid。
    # MoarVM 的事件循环跑在主线程，主线程一旦阻塞在 waitpid 上：
    #   · start 的任务根本派发不出去（线程不会被创建）；
    #   · 侥幸起来的线程再 sleep 也会卡死（定时器要靠主线程的 loop 推进）。
    # 实测这两种写法都让护栏「静默失效」，ping 跑满 30 次无人管。
    # 所以：**工作线程负责 wait，主线程负责 sleep + 量文件 + 超限 terminate**，
    # 并且全程只有工作线程一个人调 plat.wait（wait 非线程安全）。
    my Instant $t0 = now;
    my $sink-io = $sink.IO;
    my $plat = $ex.plat;
    my $pid = $plat.pid-of($ph);
    my Bool $aborted = False;
    my $waiter = start { $plat.wait($ph) };

    my ExitStatus $st;
    my Bool $done = False;
    loop {
        sleep 0.05;
        if $waiter.status ~~ Kept {
            $st = $waiter.result;
            $done = True;
            last;
        }
        my Int $sz = 0;
        try { $sz = $sink-io.s if $sink-io.e }
        if $limit > 0 && $sz > $limit {
            $aborted = True;
            try { $plat.terminate-pid($pid) }
            last;
        }
        if $timeout > 0 && (now - $t0) > $timeout {
            $aborted = True;
            try { $plat.terminate-pid($pid) }
            last;
        }
    }

    unless $done { $st = (try { await $waiter }) // ExitStatus.new(:exit-code(1), :found(True)) }

    return $st unless $aborted;
    $ex.note("rakuish: pipeline aborted: 上游输出超限或超时（RAKUISH_PIPE_TMPLIMIT / RAKUISH_PIPE_TMPTIMEOUT）");
    ExitStatus.new(:exit-code(1), :found(True));
}

our sub temp-path($ex, Int $idx --> Str) is export {
    my Str $dir = $ex.plat.temp-dir.Str;
    $dir ~ '/' ~ "rakuish-pipe-{$*PID}-{$idx}-{(now * 1000).Int}.tmp";
}

our sub cleanup-temp($ex, @paths) is export {
    for @paths -> $p { try { $ex.plat.remove-file($p) } }
}
