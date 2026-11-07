unit module Rakuish::Executor;

use Rakuish::Platform;
use Rakuish::Parser::AST;
use Rakuish::Control;

# ══════════════════════════════════════════════════════════════════
# Rakuish::Executor —— 唯一的进程执行点（设计文档 §6）
# ══════════════════════════════════════════════════════════════════
#
# 三条铁律（都来自 v0.1 的实际故障）：
#  1. 任何 spawn 只允许出现在这里；Parser / Builtin / REPL 一律不许调 run()。
#  2. 内建返回 (value, ExitStatus) 二元组，让 && / || 短路与对象管道能传播失败。
#  3. 打印不在这一层做：Executor 只产出 value，由 REPL 决定是否显示。

role Builtin is export {
    # 内建命令名（不含 `!` 前缀）
    method name(--> Str) { ... }
    # $ctx: { input, is-first, plat, vars, executor }
    # @args: List[Word]（未 Str 化；内建可自行 resolve）
    # 返回：(out-value, ExitStatus)
    method call(Hash $ctx, @args --> List) { ... }
}

class Executor is export {
    has $.plat = platform();
    has %.builtins;
    has %.vars;                       # 会话变量 name => value
    has %.alias;
    has Any $.last-value;
    has &.note-handler;

    # ── 输出落地（§6.5）────────────────────────────────────────────
    # 新栈默认直接写真实 stdout/stderr；<capture> 模式下改存内存缓冲，
    # 供 REPL/旧栈适配层（run-shell-line-new）取回。旧代码用 run-shell-line
    # 拿 SlowResult(:stdout, :stderr)，两者靠这里对接。
    has Bool $!capture = False;
    has @!out-buf;
    has @!err-buf;

    method capture-mode(Bool $on) { $!capture = $on; @!out-buf = (); @!err-buf = (); self }
    method out-buffer(--> Str) { @!out-buf.map(*.Str).join }
    method err-buffer(--> Str) { @!err-buf.map(*.Str).join }

    # 内建返回值落 stdout（未重定向时）
    method emit($value) {
        return unless $value.defined;
        my Str $text = self.value-text($value);
        if $!capture { @!out-buf.push: $text }
        else { print $text }
        Nil;
    }

    # 统一出口：默认写 stderr；REPL 可注入自定义 handler（例如带行号的内联提示）
    method note(Str $msg) {
        if $!capture { @!err-buf.push: $msg ~ "\n"; return Nil }
        if &!note-handler.defined { &!note-handler($msg) }
        else { $*ERR.say($msg) }
        Nil;
    }

    method register(Builtin $b) {
        %!builtins{$b.name} = $b;
        self;
    }

    method builtin-names(--> List) { %!builtins.keys.sort.List }
    method has-builtin(Str $name --> Bool) { %!builtins{$name}:exists }
    method env(--> Hash) { $!plat.env }
    method env-path(--> Str) { $!plat.env-path(self.env) }

    # ── Word → Str ────────────────────────────────────────────────
    method resolve(Word $w --> Str) {
        resolve-word($w, %!vars, self.env);
    }

    method resolve-all(@words --> List) {
        @words.map({ self.resolve($_) }).List;
    }

    # ── 主流程 ────────────────────────────────────────────────────
    method run(CommandLine $cl --> ExitStatus) {
        my ExitStatus $last = ExitStatus.new(:exit-code(EXIT-OK));
        my @pls = $cl.pipelines.List;

        for @pls.kv -> $i, $pl {
            if $i > 0 {
                my Str $conn = $cl.connectors.elems >= $i ?? $cl.connectors[$i - 1].Str !! 'semi';
                if $conn eq 'and' && !$last.success { last }
                if $conn eq 'or'  &&  $last.success { last }
            }
            $last = self.run-pipeline($pl);
        }
        $last;
    }

    method run-pipeline(Pipeline $pl --> ExitStatus) {
        my @cmds = $pl.commands.List;
        return ExitStatus.new(:exit-code(EXIT-OK)) unless @cmds.elems;
        return self.dispatch(@cmds[0]) if @cmds.elems == 1;

        given self.decide-mode(@cmds) {
            when 'objects' { self.run-object-pipeline(@cmds) }
            default        { self.run-stream-pipeline(@cmds) }
        }
    }

    # 全内建 → 对象流；只要掺入一个外部程序 → 文本流
    method decide-mode(@cmds --> Str) {
        for @cmds -> $cmd {
            my @words = $cmd.words.List;
            next unless @words.elems;
            my Str $name = self.resolve(@words[0]);
            return 'stream' unless %!builtins{$name}:exists;
        }
        'objects';
    }

    # ── 单命令分派 ────────────────────────────────────────────────
    method dispatch(SimpleCommand $sc --> ExitStatus) {
        my @words = $sc.words.List;
        return ExitStatus.new(:exit-code(EXIT-OK)) unless @words.elems;

        my Str $argv0 = self.resolve(@words[0]);
        my @word-args = @words.tail(*-1).List;

        # 1) 内建优先（重定向由 Executor 统一落地，内建自身不碰文件句柄）
        if %!builtins{$argv0}:exists {
            my %r = $sc.redirects;
            my $input;
            if %r<in>:exists {
                my Str $src = self.resolve(%r<in>.target);
                my $rd = catch(sub { $src.IO.slurp });
                unless $rd.ok {
                    self.note("rakuish: 无法读取标准输入重定向: {$src}");
                    return ExitStatus.new(:exit-code(EXIT-FAIL));
                }
                $input = $rd.value;
            }
            my $st = self.run-builtin(%!builtins{$argv0}, @word-args, $input);
            my $value = $!last-value;
            if self.has-stdout-redirect($sc) { self.write-redirect($sc, $value) }
            else { self.emit($value) }
            return $st;
        }

        # 2) 外部程序：查找 + 重定向 + spawn 全走 Platform
        my @args = self.resolve-all(@word-args);
        my $exe = $!plat.lookup-executable($argv0, $!plat.split-path(self.env-path), self.env);
        unless $exe.Str.chars {
            self.note("rakuish: command not found: {$argv0}");
            return ExitStatus.new(:exit-code(EXIT-NOTFOUND), :found(False));
        }

        my %io = self.build-io($sc);
        my $ph = $!plat.spawn($exe, @args, $!plat.get-cwd, self.env,
                              %io<in>, %io<out>, %io<err>);
        $!plat.wait($ph);
    }

    method run-builtin(Builtin $b, @word-args, $input --> ExitStatus) {
        my %ctx = (
            input     => $input,
            :is-first(True),
            plat      => $!plat,
            vars      => %!vars,
            executor  => self,
        );
        my $r = catch(sub { $b.call(%ctx, @word-args) });
        unless $r.ok {
            self.note("rakuish: {$b.name}: {$r.message}");
            return ExitStatus.new(:exit-code(EXIT-FAIL));
        }
        my @pair = @($r.value);
        my $value = @pair.elems > 0 ?? @pair[0] !! Nil;
        my $status = @pair.elems > 1 ?? @pair[1] !! ExitStatus.new(:exit-code(EXIT-OK));
        $!last-value = $value;
        $status;
    }

    # 内建输出落到重定向目标：List → 逐行文本；单值 → 一行
    method write-redirect(SimpleCommand $sc, $value) {
        my %r = $sc.redirects;
        my $spec = %r<both>:exists ?? %r<both>
                !! (%r<both-append>:exists ?? %r<both-append>
                !! (%r<out>:exists ?? %r<out>
                !! (%r<append>:exists ?? %r<append> !! Nil)));
        return unless $spec.defined;
        my Str $target = self.resolve($spec.target);
        my Bool $append = $spec.type eq 'append';
        $append = True if %r<both-append>:exists;
        my $w = catch(sub {
            $target.IO.spurt(self.value-text($value), :append($append));
        });
        self.note("rakuish: 重定向写入失败 {$target}: {$w.message}") unless $w.ok;
        Nil;
    }

    method value-text($value --> Str) {
        return '' unless $value.defined;
        return $value.map({ .Str }).join("\n") ~ "\n" if $value ~~ Positional;
        $value.Str ~ "\n";
    }

    # ── 重定向翻译（§6.3）──────────────────────────────────────────
    method has-stdout-redirect(SimpleCommand $sc --> Bool) {
        my %r = $sc.redirects;
        so ((%r<out>:exists) || (%r<append>:exists) || (%r<both>:exists) || (%r<both-append>:exists));
    }

    method build-io(SimpleCommand $sc --> Hash) {
        my %r = $sc.redirects;
        my %io;

        # stdin
        if %r<in>:exists {
            my $target = self.resolve(%r<in>.target);
            %io<in> = IoSpec.read(Path.new(str => $target));
        } else {
            %io<in> = IoSpec.inherit;
        }

        # &> 优先：同一句柄 dup 到两个 fd
        my Bool $has-both = (%r<both>:exists) || (%r<both-append>:exists);
        if $has-both {
            my $spec = %r<both>:exists ?? %r<both> !! %r<both-append>;
            my Str $target = self.resolve($spec.target);
            my IoSpec $o = $spec.type eq 'append' ?? IoSpec.append(Path.new(str => $target))
                                                  !! IoSpec.write(Path.new(str => $target));
            %io<out> = $o;
            %io<err> = IoSpec.dup-out();
        } else {
            # ⚠ RedirectSpec 的 key 由 Lexer 决定：out / append / err / err-append / both / both-append
            my $out-spec = %r<out>:exists ?? %r<out> !! (%r<append>:exists ?? %r<append> !! Nil);
            if $out-spec.defined {
                %io<out> = $out-spec.type eq 'append' ?? IoSpec.append(Path.new(str => self.resolve($out-spec.target)))
                                                        !! IoSpec.write(Path.new(str => self.resolve($out-spec.target)));
            } else {
                %io<out> = IoSpec.inherit;
            }
            my $err-spec = %r<err>:exists ?? %r<err> !! (%r<err-append>:exists ?? %r<err-append> !! Nil);
            if $err-spec.defined {
                %io<err> = $err-spec.type eq 'err-append' ?? IoSpec.append(Path.new(str => self.resolve($err-spec.target)))
                                                           !! IoSpec.write(Path.new(str => self.resolve($err-spec.target)));
            } else {
                %io<err> = IoSpec.inherit;
            }
        }
        %io;
    }

    # ── stream 管道降级：临时文件中转（§6.4 平台降级）──────────────
    #
    # 与真管道语义对齐的要点：
    #   1. 非末段未显式重定向时，stdout 落到临时文件；显式重定向优先（下游读到空文件，同 bash）
    #   2. 每段读完上游文件即删，避免堆积
    #   3. 返回码取末段（POSIX pipe 语义）
    method run-stream-pipeline-via-tempfile(@cmds --> ExitStatus) {
        my ExitStatus $last = ExitStatus.new(:exit-code(EXIT-OK));
        my @tmp;
        my Str $pending = '';
        my Int $n = @cmds.elems;

        for @cmds.kv -> $i, $cmd {
            my SimpleCommand $sc = $cmd;
            my @words = $sc.words.List;
            next unless @words.elems;
            my Str $argv0 = self.resolve(@words[0]);
            my @args = self.resolve-all(@words.tail(*-1).List);
            my Bool $is-last = $i == $n - 1;
            my %io = self.build-io($sc);

            my Str $upstream = $pending;
            %io<in> = $upstream.chars ?? IoSpec.read(Path.new(str => $upstream)) !! IoSpec.inherit;

            # 非末段：显式重定向优先，否则 stdio 落临时文件
            my Str $sink = '';
            if !$is-last {
                $sink = self.stream-temp-path($i);
                @tmp.push($sink);
                %io<out> = IoSpec.write(Path.new(str => $sink))
                    if %io<out>.kind eq 'inherit';
            }

            if %!builtins{$argv0}:exists {
                if !$is-last {
                    self.note("rakuish: 内建命令暂不支持作为管道中间段（{$i + 1} 段）");
                    self.cleanup-temp(@tmp);
                    return ExitStatus.new(:exit-code(EXIT-SYNTAX));
                }
                my Str $input = $upstream.chars && $!plat.exists($upstream)
                    ?? $!plat.read-file($upstream) !! '';
                $last = self.run-builtin(%!builtins{$argv0}, @words.tail(*-1).List, $input);
                self.cleanup-temp(@tmp);
                last;
            }

            my $exe = $!plat.lookup-executable($argv0, $!plat.split-path(self.env-path), self.env);
            unless $exe.Str.chars {
                self.note("rakuish: command not found: {$argv0}");
                self.cleanup-temp(@tmp);
                return ExitStatus.new(:exit-code(EXIT-FAIL));
            }

            my $ph = $!plat.spawn($exe, @args, $!plat.get-cwd, self.env,
                                  %io<in>, %io<out>, %io<err>);
            $last = $!plat.wait($ph);
            $pending = $sink;
        }

        self.cleanup-temp(@tmp);
        $last;
    }

    method stream-temp-path(Int $idx --> Str) {
        my Str $dir = $!plat.temp-dir.Str;
        $dir ~ '/' ~ "rakuish-pipe-{$*PID}-{$idx}-{(now * 1000).Int}.tmp";
    }

    method cleanup-temp(@paths) {
        for @paths -> $p { try { $!plat.remove-file($p) } }
    }

    # ── stream 管道（外部程序链）──────────────────────────────────
    method run-stream-pipeline(@cmds --> ExitStatus) {
        # 平台若不支持把上游句柄直连下游（Win32 + Rakudo 的 run(:in(handle)) 会 STATUS -16），
        # 自动降级为临时文件中转，语义等价、顺序一致。
        return self.run-stream-pipeline-via-tempfile(@cmds) unless $!plat.supports-native-pipe;

        my $job = $!plat.create-job();
        my @handles;
        my $prev-ph;
        my ExitStatus $last = ExitStatus.new(:exit-code(EXIT-OK));

        my Int $builtin-at = -1;
        for @cmds.kv -> $i, $cmd {
            my @words = $cmd.words.List;
            next unless @words.elems;
            $builtin-at = $i if %!builtins{self.resolve(@words[0])}:exists;
        }
        if $builtin-at >= 0 && $builtin-at < @cmds.end {
            self.note("rakuish: 内建命令暂不支持作为管道中间段（{$builtin-at + 1} 段）");
            return ExitStatus.new(:exit-code(EXIT-SYNTAX));
        }

        for @cmds.kv -> $i, $cmd {
            my SimpleCommand $sc = $cmd;
            my @words = $sc.words.List;
            my Str $argv0 = self.resolve(@words[0]);
            my @args = self.resolve-all(@words.tail(*-1).List);
            my Bool $is-first = $i == 0;
            my Bool $is-last  = $i == @cmds.end;
            my %io = self.build-io($sc);

            # 最后一段是内建：先把上游输出抽成文本，再喂给内建
            if %!builtins{$argv0}:exists {
                my Str $input = '';
                if $prev-ph.defined {
                    my $o = catch(sub { $prev-ph.raw.out.slurp(:close) });
                    $input = $o.ok && $o.value.defined ?? norm-newlines($o.value.Str) !! '';
                    $!plat.wait($prev-ph);
                }
                $last = self.run-builtin(%!builtins{$argv0}, @words.tail(*-1).List, $input);
                last;
            }

            my $exe = $!plat.lookup-executable($argv0, $!plat.split-path(self.env-path), self.env);
            unless $exe.Str.chars {
                self.note("rakuish: command not found: {$argv0}");
                last;
            }

            my IoSpec $in-spec = $is-first ?? %io<in> !! IoSpec.from-pipe($prev-ph.raw.out);
            my IoSpec $out-spec = $is-last ?? %io<out> !! IoSpec.pipe();

            my $ph = $!plat.spawn($exe, @args, $!plat.get-cwd, self.env,
                                  $in-spec, $out-spec, %io<err>);
            $!plat.add-to-job($job, $ph);
            @handles.push($ph);
            $prev-ph = $ph;

            # 父进程必须立刻放开不属于自己的管道写端，否则下游永远等不到 EOF
            if !$is-first && @handles.elems >= 2 {
                my $upstream = @handles[*-2];
                try { $upstream.raw.out.close if $upstream.raw.defined };
            }
        }

        for @handles -> $ph {
            $last = $!plat.wait($ph);
        }
        $!plat.release-job($job);
        $last;
    }

    # ── objects 管道（全内建，值在内存里流水）─────────────────────
    method run-object-pipeline(@cmds --> ExitStatus) {
        my $value = Nil;
        my ExitStatus $status = ExitStatus.new(:exit-code(EXIT-OK));

        for @cmds.kv -> $i, $cmd {
            my SimpleCommand $sc = $cmd;
            my @words = $sc.words.List;
            my Str $name = self.resolve(@words[0]);
            my Builtin $b = %!builtins{$name};

            my %ctx = (
                input     => $value,
                :is-first($i == 0),
                plat      => $!plat,
                vars      => %!vars,
                executor  => self,
            );
            my $r = catch(sub { $b.call(%ctx, @words.tail(*-1).List) });
            unless $r.ok {
                self.note("rakuish: {$name}: {$r.message}");
                return ExitStatus.new(:exit-code(EXIT-FAIL));
            }
            my @pair = @($r.value);
            $value  = @pair.elems > 0 ?? @pair[0] !! Nil;
            $status = @pair.elems > 1 ?? @pair[1] !! ExitStatus.new(:exit-code(EXIT-OK));
            last unless $status.success;
        }
        $!last-value = $value;

        # ⚠ 对象管道的末值必须落地：不 emit 就等于管道「算完了但看不见」。
        #   末段显式重定向时写文件（同 dispatch 的语义），否则落 stdout/捕获缓冲。
        my SimpleCommand $last-cmd = @cmds[*-1];
        if self.has-stdout-redirect($last-cmd) { self.write-redirect($last-cmd, $value) }
        elsif $status.success { self.emit($value) }

        $status;
    }
}
