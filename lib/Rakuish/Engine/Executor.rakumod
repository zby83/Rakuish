unit module Rakuish::Engine::Executor;

# ══════════════════════════════════════════════════════════════════
# Rakuish::Engine::Executor —— 唯一的进程执行点（设计文档 §6）
# ══════════════════════════════════════════════════════════════════
#
# 三条铁律（都来自 v0.1 的实际故障）：
#  1. 任何 spawn 只允许出现在 Engine 层；Parser / Builtin / REPL 一律不许调 run()。
#  2. 内建返回 (value, ExitStatus) 二元组，让 && / || 短路与管道能传播失败。
#  3. 打印不在这一层做：Executor 只产出 value，由 REPL 决定是否显示。
#
# 职责切分（§14）：
#   本文件         主流程 + 单命令分派 + 会话状态（cwd/vars/job/中断）
#   Engine::Redirect  重定向 → IoSpec 翻译、值落地
#   Engine::Pipeline  统一管道（内建与外部任意混排）
# 后两者是 sub + `$ex` 参数注入，不反向 use 本模块，避免循环依赖。

use Rakuish::Platform;
use Rakuish::Parser::AST;
use Rakuish::Config;
use Rakuish::Control;
use Rakuish::Engine;
use Rakuish::Engine::Redirect;
use Rakuish::Engine::Pipeline;

class Executor is export {
    has $.plat = platform();
    has %.builtins;
    has %.vars;                       # 会话变量 name => value
    has %.alias;
    has Any $!last-value;
    has Int $!last-code = 0;          # 上一条命令退出码 ⇒ $?（SPEC S-206）
    has &.note-handler;

    # ── 输出落地（§6.5）────────────────────────────────────────────
    has Bool $!capture = False;
    has @!out-buf;
    has @!err-buf;

    method capture-mode(Bool $on) { $!capture = $on; @!out-buf = (); @!err-buf = (); self }
    method out-buffer(--> Str) { @!out-buf.map(*.Str).join }
    method err-buffer(--> Str) { @!err-buf.map(*.Str).join }

    method emit($value) {
        return unless $value.defined;
        # 显示走 display-text（Path 只给名字），不做 value-text ——
        # 后者是**序列化**规则，全路径是给下游命令看的，不是给人看的。
        my Str $text = display-text($value);
        $text ~= "\n" unless $text.ends-with("\n");
        if $!capture { @!out-buf.push: $text }
        else { print $text }
        Nil;
    }

    # 统一出口：默认写 stderr；REPL 可注入自定义 handler
    method note(Str $msg) {
        if $!capture { @!err-buf.push: $msg ~ "\n"; return Nil }
        if &!note-handler.defined { &!note-handler($msg) }
        else { $*ERR.say($msg) }
        Nil;
    }

    # ── 作业组与中断（§6.5）──────────────────────────────────────
    # REPL 侧只管调 interrupt()；具体怎么杀进程是 Platform 的事。
    has $!job;
    has Bool $!interrupted = False;

    method interrupted(--> Bool) { $!interrupted }

    method begin-job(--> Nil) {
        $!interrupted = False;
        $!job = $!plat.create-job;
        Nil;
    }

    method track-process($ph --> Nil) {
        $!plat.add-to-job($!job, $ph) if $!job.defined;
        Nil;
    }

    method end-job(--> Nil) {
        $!plat.release-job($!job) if $!job.defined;
        $!job = Nil;
        Nil;
    }

    method interrupt(--> Nil) {
        $!interrupted = True;
        $!plat.interrupt-job($!job) if $!job.defined;
        Nil;
    }

    # 中断的统一出口：128 + SIGINT(2) = 130，且 interrupted = True
    method interrupt-status(--> ExitStatus) {
        ExitStatus.new(:exit-code(130), :interrupted(True), :found(True));
    }

    method register(Command $b) {
        %!builtins{$b.name} = $b;
        self;
    }

    method builtin(Str $name) { %!builtins{$name} }
    method builtin-names(--> List) { %!builtins.keys.sort.List }
    method has-builtin(Str $name --> Bool) { %!builtins{$name}:exists }
    method env(--> Hash) { $!plat.env }
    method env-path(--> Str) { $!plat.env-path(self.env) }

    method vars() { %!vars }
    method last-value($v?) {
        $!last-value = $v if $v.defined;
        $!last-value;
    }

    # ── Word → Str ────────────────────────────────────────────────
    # 特殊参数（SPEC S-206..S-208）走 %specials，不塞进 %!vars ——
    # 否则用户 `export ?=1` 能把 `$?` 顶掉。
    method specials(--> Hash) {
        %( status => $!last-code.Str, pid => $*PID.Str, name => 'rakuish' );
    }

    method resolve(Word $w --> Str) {
        resolve-word($w, %!vars, self.env, self.specials);
    }

    method resolve-all(@words --> List) {
        @words.map({ self.resolve($_) }).List;
    }

    # ── 可选自动 glob（SPEC 第 3 章）───────────────────────────────
    method glob-enabled(--> Bool) {
        my $env = %*ENV<RAKUISH_AUTO_GLOB>;
        if $env.defined && $env.Str.chars {
            my Str $v = $env.Str.lc;
            return so $v (elem) ('1', 'true', 'yes', 'on');
        }
        so %config<auto-glob>;
    }

    method expand-args(@words --> List) {
        my @out;
        my Bool $glob = self.glob-enabled();
        for @words -> $w {
            my Str $value = self.resolve($w);
            if $glob && !$w.quoted && $w.is-bare
               && ($value.contains('*') || $value.contains('?')) {
                my @hits = self.glob-expand($value);
                if @hits.elems { @out.append(@hits); next }
            }
            @out.push($value);
        }
        @out.List;
    }

    # 只列举**当前目录层**的文件（不递归、不返回目录）；`**` 交给 Platform.walk
    method glob-expand(Str $pattern --> List) {
        my Bool $abs = $pattern.IO.is-absolute;
        my $parent = $pattern.IO.parent;
        my Str $base = $abs ?? ($parent.defined ?? $parent.Str !! '.') !! '.';
        my Str $name = $pattern.IO.basename;
        return () unless $name.contains('*') || $name.contains('?');
        my @hits = $!plat.walk($name, $base);
        my Str $prefix = $base eq '.' ?? '' !! ($base ~ $!plat.path-sep);
        my @paths = @hits.map({
            $abs ?? .Str !! ($prefix ~ .Str.IO.basename)
        });
        @paths.sort.List;
    }

    # ── 主流程 ────────────────────────────────────────────────────
    method run(CommandLine $cl --> ExitStatus) {
        my ExitStatus $last = ExitStatus.new(:exit-code(EXIT-OK));
        my @pls = $cl.pipelines.List;

        self.begin-job;
        for @pls.kv -> $i, $pl {
            if $i > 0 {
                my Str $conn = $cl.connectors.elems >= $i ?? $cl.connectors[$i - 1].Str !! 'semi';
                # 中断后整条命令行都停：`a && b`、`a || b` 都不许再往下走
                last if $last.interrupted;
                # 短路只跳过**当前这条 pipeline**，后续连接符继续按左结合求值
                # （S-604：`a && b || c` = `(a && b) || c`，a 失败时 b 跳过、c 仍要跑）
                next if $conn eq 'and' && !$last.success;      # C-101
                next if $conn eq 'or'  &&  $last.success;      # C-102
            }
            $last = self.run-pipeline($pl);
            # 每执行完一条 pipeline 就更新 $?；短路跳过的分支不执行，
            # 因此不改 $?（SPEC S-206 的"保持左侧结果"）
            $!last-code = $last.exit-code;
            last if $!interrupted;
        }
        self.end-job;
        return self.interrupt-status if $!interrupted;
        $last;
    }

    method run-pipeline(Pipeline $pl --> ExitStatus) {
        my @cmds = $pl.commands.List;
        return ExitStatus.new(:exit-code(EXIT-OK)) unless @cmds.elems;
        return self.dispatch(@cmds[0]) if @cmds.elems == 1;

        # 统一管道：内建与外部程序任意混排（SPEC 第 4 章全矩阵）
        run-mixed-pipeline(self, @cmds);
    }

    # ── 单命令分派 ────────────────────────────────────────────────
    method dispatch(SimpleCommand $sc --> ExitStatus) {
        my @words = $sc.words.List;
        return ExitStatus.new(:exit-code(EXIT-OK)) unless @words.elems;

        my Str $argv0 = self.resolve(@words[0]);
        my @word-args = @words.tail(*-1).List;

        # 1) 内建优先（重定向由本层统一落地，内建自身不碰文件句柄）
        if %!builtins{$argv0}:exists {
            my %r = $sc.redirects;
            my $input;
            if %r<in>:exists {
                my Str $src = self.resolve(%r<in>.target);
                my $rd = try { $src.IO.slurp };
                unless $rd.defined {
                    self.note("rakuish: 无法读取标准输入重定向: {$src}");    # E-204
                    return ExitStatus.new(:exit-code(EXIT-FAIL));
                }
                $input = $rd;
            }
            my $st = self.run-builtin(%!builtins{$argv0}, @word-args, $input);
            my $value = $!last-value;
            if has-stdout-redirect($sc) { write-redirect(self, $sc, $value) }
            else { self.emit($value) }
            return $st;
        }

        # 2) 外部程序：查找 + 重定向 + spawn 全走 Platform
        my @args = self.expand-args(@word-args);
        my $exe = $!plat.lookup-executable($argv0, $!plat.split-path(self.env-path), self.env);
        unless $exe.Str.chars {
            self.note("rakuish: command not found: {$argv0}");             # C-105
            return ExitStatus.new(:exit-code(EXIT-NOTFOUND), :found(False));
        }

        my %io = build-io(self, $sc);
        # 捕获态（run-shell-line :capture(True)）下，未显式重定向的 fd 必须落临时文件，
        # 否则 IoSpec.inherit 会把子进程输出直接甩到终端、而 out-buffer 是空的。
        # 用文件而不用 pipe：Windows 上 Proc 流读取时机容易和 wait 打架。
        my Str $cap-out = '';
        my Str $cap-err = '';
        if $!capture {
            my Str $dir = $!plat.temp-dir.Str;
            my Str $stem = "{$dir}/rakuish-cap-{$*PID}-{(now * 1000).Int}";
            if %io<out>.kind eq 'inherit' {
                $cap-out = $stem ~ '-out.tmp';
                %io<out> = IoSpec.write(Path.new(str => $cap-out));
            }
            if %io<err>.kind eq 'inherit' {
                $cap-err = $stem ~ '-err.tmp';
                %io<err> = IoSpec.write(Path.new(str => $cap-err));
            }
        }
        my $ph = $!plat.spawn($exe, @args, $!plat.get-cwd, self.env,
                              %io<in>, %io<out>, %io<err>);
        self.track-process($ph);
        my $st = $!plat.wait($ph);
        self.collect-capture($cap-out, $cap-err) if $cap-out.chars || $cap-err.chars;
        return self.interrupt-status if $!interrupted;
        $st;
    }

    method capturing(--> Bool) { $!capture }

    # 把捕获用临时文件的内容收进缓冲并清理（§6.5）
    method collect-capture(Str $out-path, Str $err-path) {
        for ({ path => $out-path, buf => @!out-buf }, { path => $err-path, buf => @!err-buf }) -> %it {
            next unless %it<path>.chars;
            my $text = try { %it<path>.IO.slurp };
            %it<buf>.push: $text if $text.defined && $text.chars;
            try { %it<path>.IO.unlink };
        }
        Nil;
    }

    method run-builtin(Command $b, @word-args, $input, Bool :$is-first = True --> ExitStatus) {
        my %ctx = (
            input     => $input,
            :$is-first,
            plat      => $!plat,
            vars      => %!vars,
            executor  => self,
        );
        # 控制流异常（exit / return）必须穿透到宿主，不能被当成普通失败吞掉，
        # 否则 `! exit 3` 只打印一条错误、退出码还停在 1。
        my $value-r = try { $b.call(%ctx, @word-args) };
        if $! {
            my $e = $!;
            $! = Nil;
            die $e if $e ~~ X::Rakuish::Control::Exit | X::Rakuish::Control::Return;
            self.note("rakuish: {$b.name}: {$e.message}");
            # 语法/未定义变量是"用户写错了"，不是"命令失败"：退出码 2（SPEC E-201/E-205）
            return ExitStatus.new(:exit-code(EXIT-SYNTAX))
                if $e ~~ X::Rakuish::Syntax | X::Rakuish::Unsupported | X::Rakuish::VarUndefined;
            return ExitStatus.new(:exit-code(EXIT-FAIL));
        }
        my @pair = @($value-r);
        my $value = @pair.elems > 0 ?? @pair[0] !! Nil;
        my $status = @pair.elems > 1 ?? @pair[1] !! ExitStatus.new(:exit-code(EXIT-OK));
        $!last-value = $value;
        $status;
    }
}
