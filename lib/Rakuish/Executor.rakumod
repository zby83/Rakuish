unit module Rakuish::Executor;

use Rakuish::Platform;
use Rakuish::Parser::AST;
use Rakuish::Config;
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

    # ── 作业组与中断（设计文档 §6.5）──────────────────────────────
    # REPL 侧只管调 interrupt()；具体怎么杀进程是 Platform 的事
    # （POSIX 杀 TERM，Windows 走 GenerateConsoleCtrlEvent）。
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

    # REPL 的 Ctrl-C 回调：没有前台作业时只清当前输入行（由 REPL 决定），
    # 有作业时把这一组全杀掉，并把 interrupted 标记置真。
    method interrupt(--> Nil) {
        $!interrupted = True;
        $!plat.interrupt-job($!job) if $!job.defined;
        Nil;
    }

    # 中断的统一出口：128 + SIGINT(2) = 130，且 interrupted = True
    method interrupt-status(--> ExitStatus) {
        ExitStatus.new(:exit-code(130), :interrupted(True), :found(True));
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

    # ── 可选自动 glob（设计文档 §4.3）─────────────────────────────
    # 默认关闭（%config<auto-glob> = False）。开启后**只对裸词**生效：
    #   - 裸词 = 整段字面量（无插值）、且不处于引号上下文；
    #   - 通配符只认 `*` 与 `?`（`[` 属于内建 test 的别名，不参与 glob）；
    #   - 无匹配时保留字面量（等价 bash 的 nullglob 关闭），绝不静默丢参数。
    # 关闭时本方法等价于 resolve-all，行为与 v0.1 完全一致。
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

    # 只列举**当前目录层**的文件（不做递归、不返回目录），
    # 递归写法 `**` 交给 Platform.walk 处理。
    method glob-expand(Str $pattern --> List) {
        my Bool $abs = $pattern.IO.is-absolute;
        my $parent = $pattern.IO.parent;
        my Str $base = $abs ?? ($parent.defined ?? $parent.Str !! '.') !! '.';
        my Str $name = $pattern.IO.basename;
        return () unless $name.contains('*') || $name.contains('?');
        my @hits = $!plat.walk($name, $base);
        my Str $prefix = $base eq '.' ?? '' !! ($base ~ $!plat.path-sep);
        # 绝对路径模式：walk 已返回带 $base 的完整路径，直接沿用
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
                if $conn eq 'and' && !$last.success { last }
                if $conn eq 'or'  &&  $last.success { last }
            }
            $last = self.run-pipeline($pl);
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

        # v0.2 起不再区分"对象管道 / 文本管道"：统一走 run-mixed-pipeline，
        # 内建与外部程序可以任意混排（SPEC §4）。单段仍走 dispatch 快路径。
        self.run-mixed-pipeline(@cmds);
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
        my @args = self.expand-args(@word-args);
        my $exe = $!plat.lookup-executable($argv0, $!plat.split-path(self.env-path), self.env);
        unless $exe.Str.chars {
            self.note("rakuish: command not found: {$argv0}");
            return ExitStatus.new(:exit-code(EXIT-NOTFOUND), :found(False));
        }

        my %io = self.build-io($sc);
        my $ph = $!plat.spawn($exe, @args, $!plat.get-cwd, self.env,
                              %io<in>, %io<out>, %io<err>);
        self.track-process($ph);
        my $st = $!plat.wait($ph);
        return self.interrupt-status if $!interrupted;
        $st;
    }

    method run-builtin(Builtin $b, @word-args, $input, Bool :$is-first = True --> ExitStatus) {
        my %ctx = (
            input     => $input,
            :is-first($is-first),
            plat      => $!plat,
            vars      => %!vars,
            executor  => self,
        );
        # 控制流异常（exit / return）必须穿透到宿主，不能在执行器里被当成普通失败吞掉，
        # 否则 `! exit 3` 只会打印一条错误、退出码还停在 1。
        my $value-r = try { $b.call(%ctx, @word-args) };
        if $! {
            my $e = $!;
            $! = Nil;
            die $e if $e ~~ X::Rakuish::Control::Exit | X::Rakuish::Control::Return;
            self.note("rakuish: {$b.name}: {$e.message}");
            return ExitStatus.new(:exit-code(EXIT-FAIL));
        }
        my @pair = @($value-r);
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

    # ══════════════════════════════════════════════════════════════
    # 统一管道（SPEC §4 全矩阵）
    # ══════════════════════════════════════════════════════════════
    #
    # v0.2 的铁律：管道里**每一段**可以是内建，也可以是外部程序，位置不设限。
    # 两种载体在段间自动换乘：
    #
    #   S-401  字节 → 外部 ：临时文件 + IoSpec.read（Win32 无真管道时等价实现）
    #   S-402  对象 → 内建 ：内存直传，全程不落盘、不 Str 化
    #   S-403  对象 → 外部 ：逐条 Str 序列化成一行一条，落临时文件后进 stdin
    #   S-404  字节 → 内建 ：读成文本交给 $ctx<input>
    #
    # 设计取舍：不判断"该用对象还是文本"，只按上游实际产出走 —— 内建给对象，
    # 外部给字节。这样 `! ls | where …` 与 `! ls | cat` 都是同一条路径的组合。
    # ══════════════════════════════════════════════════════════════
    method run-mixed-pipeline(@cmds --> ExitStatus) {
        my ExitStatus $last = ExitStatus.new(:exit-code(EXIT-OK));
        my @tmp;
        my $up-obj;               # 上游对象（内存）；Nil 表示"上游不是对象"
        my Str $up-file = '';     # 上游字节（临时文件）；'' 表示"上游不是字节"

        my Int $n = @cmds.elems;

        for @cmds.kv -> $i, $cmd {
            my SimpleCommand $sc = $cmd;
            my @words = $sc.words.List;
            next unless @words.elems;

            my Str $argv0 = self.resolve(@words[0]);
            my @word-args = @words.tail(*-1).List;
            my Bool $is-last = $i == $n - 1;

            # ── 内建段：进程内执行（S-402 / S-404）──────────────────
            if %!builtins{$argv0}:exists {
                my $input;
                if $up-obj.defined {
                    $input = $up-obj;                     # S-402：对象直传
                }
                elsif $up-file.chars && $!plat.exists($up-file) {
                    $input = $!plat.read-file($up-file);  # S-404：字节读成文本
                }

                $last = self.run-builtin(%!builtins{$argv0}, @word-args, $input,
                                         :is-first($i == 0));
                last unless $last.success;

                my $value = $!last-value;

                if $is-last {
                    # 末段落地：显式重定向写文件，否则进 stdout/捕获缓冲
                    if self.has-stdout-redirect($sc) { self.write-redirect($sc, $value) }
                    else { self.emit($value) }
                    last;
                }

                # 非末段：值留在内存等下游；上游字节文件用完即弃
                if $up-file.chars { @tmp.push($up-file); $up-file = '' }
                # 保留原始形状：Str 就是 Str（`read` 要吃文本），Positional 就是 Positional。
                # 需要"当列表看"的内建自己决定（见 Builtin::Objects 的 input-items）。
                $up-obj = $value.defined ?? $value !! Nil;
                next;
            }

            # ── 外部程序段（S-401 / S-403）──────────────────────────
            my @args = self.expand-args(@word-args);
            my $exe = $!plat.lookup-executable($argv0, $!plat.split-path(self.env-path), self.env);
            unless $exe.Str.chars {
                self.note("rakuish: command not found: {$argv0}");
                self.cleanup-temp(@tmp);
                return ExitStatus.new(:exit-code(EXIT-NOTFOUND), :found(False));
            }

            my %io = self.build-io($sc);

            # stdin：字节文件直连；对象先序列化（S-403）
            my Str $in-path = $up-file;
            if !$in-path.chars && $up-obj.defined {
                $in-path = self.stream-temp-path($i);
                $!plat.write-file($in-path, self.value-text($up-obj));
                @tmp.push($in-path);
                $up-obj = Nil;
            }
            %io<in> = IoSpec.read(Path.new(str => $in-path)) if $in-path.chars;

            # stdout：非末段且未显式重定向 → 落临时文件给下游
            my Str $sink = '';
            if !$is-last && %io<out>.kind eq 'inherit' {
                $sink = self.stream-temp-path($i);
                @tmp.push($sink);
                %io<out> = IoSpec.write(Path.new(str => $sink));
            }

            my $ph = $!plat.spawn($exe, @args, $!plat.get-cwd, self.env,
                                  %io<in>, %io<out>, %io<err>);
            $last = $!plat.wait($ph);

            if $up-file.chars { @tmp.push($up-file) }   # 上游文件已消费
            $up-file = $sink;                           # 显式重定向时 $sink 为 ''，即下游读到空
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
}
