unit module Rakuish::Engine::Pipeline;

# ══════════════════════════════════════════════════════════════════
# 统一管道（设计文档 §6.4 / SPEC 第 4 章全矩阵）
# ══════════════════════════════════════════════════════════════════
#
# 铁律：管道里**每一段**可以是内建，也可以是外部程序，位置不设限。
# 两种载体在段间自动换乘：
#
#   P-101  字节 → 外部 ：临时文件 + IoSpec.read（Win32 无真管道时等价实现）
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
        $last = $ex.plat.wait($ph);
        $ex.collect-capture($cap-out, $cap-err) if $cap-out.chars || $cap-err.chars;
        return $ex.interrupt-status if $ex.interrupted;

        if $up-file.chars { @tmp.push($up-file) }   # 上游文件已消费
        $up-file = $sink;                           # 显式重定向时 $sink 为 ''，下游读到空
    }

    cleanup-temp($ex, @tmp);
    $last;
}

our sub temp-path($ex, Int $idx --> Str) is export {
    my Str $dir = $ex.plat.temp-dir.Str;
    $dir ~ '/' ~ "rakuish-pipe-{$*PID}-{$idx}-{(now * 1000).Int}.tmp";
}

our sub cleanup-temp($ex, @paths) is export {
    for @paths -> $p { try { $ex.plat.remove-file($p) } }
}
