unit module Rakuish::Platform;

use Rakuish::Control;

# ══════════════════════════════════════════════════════════════════
# Rakuish::Platform —— 唯一的系统抽象层（设计文档 §3）
# ══════════════════════════════════════════════════════════════════
#
# 铁律：**上层（引擎/内建/REPL）零平台分支**。
#   所有 `$*DISTRO.is-win ? …` / `if WINDOWS` 都必须收进 POSIX/Win32 后端。
#
# 同时保留 v0.1 的「实现差异隔离」helper（catch/out-raw/norm-newlines …）——
# 它们解决的是 MoarVM 与 rakupp 的**语义**差异，与平台差异无关，
# 属于同一层的另一半职责，因此不拆模块，避免 import 面扩大。

# ── 值类型 ────────────────────────────────────────────────────────

our class Path is export {
    has Str $.str = '';

    method Str(--> Str) { $!str }
    method gist(--> Str) { $!str }
    method io(--> IO::Path) { $!str.IO }
    method parent(--> Path) { Path.new(str => $!str.IO.parent.Str) }
    method basename(--> Str) { $!str.IO.basename }
    method suffix(--> Str) { $!str.IO.extension }
    method is-absolute(--> Bool) { $!str.IO.is-absolute }
    method absolute(--> Path) { Path.new(str => $!str.IO.absolute.Str) }
    method exists(--> Bool) { $!str.IO.e }
    method child(Str $name --> Path) { Path.new(str => ($!str ~ '/' ~ $name).IO.cleanup.Str) }
    method size(--> Int) { (try { $!str.IO.s }) // 0 }
    method is-dir(--> Bool) { $!str.IO.d ?? True !! False }
    method is-file(--> Bool) { $!str.IO.f ?? True !! False }
    method mtime(--> Int) { (try { $!str.IO.modified.Int }) // 0 }
}

our class ExitStatus is export {
    has Int  $.exit-code = 0;
    has Bool $.interrupted = False;
    has Bool $.found = True;

    method success(--> Bool) { !$!interrupted && $!found && $!exit-code == 0 }
    method gist(--> Str) {
        $!interrupted ?? 'interrupted' !! $!exit-code.Str
    }
}

our class IoSpec is export {
    has Str  $.kind = 'inherit';   # inherit | pipe | read | write | append | from-pipe
    has Path $.path;
    has Any  $.handle;             # kind=from-pipe 时由 Executor 填入上游 Pipe

    method inherit(--> IoSpec) { IoSpec.new(:kind<inherit>) }
    method pipe(--> IoSpec)    { IoSpec.new(:kind<pipe>) }
    method read(Path $p --> IoSpec)  { IoSpec.new(:kind<read>,  :path($p)) }
    method write(Path $p --> IoSpec) { IoSpec.new(:kind<write>, :path($p)) }
    method append(Path $p --> IoSpec){ IoSpec.new(:kind<append>,:path($p)) }
    method from-pipe(Any $h --> IoSpec) { IoSpec.new(:kind<from-pipe>, :handle($h)) }
    method dup-out(--> IoSpec)   { IoSpec.new(:kind<dup-out>) }
}

our class ProcessHandle is export {
    has Any  $.raw;              # 后端私有：Proc / 原生句柄
    has Str  $.exe = '';
    has List $.handles = ();     # 需要关闭的文件句柄
    has Bool $.spawned = True;
    # S-1102：本进程是否被 interrupt-job 终止。wait 据此填 ExitStatus.interrupted，
    # 上层只看这一个布尔量，不需要知道底层是 SIGINT 还是 TerminateProcess。
    has Bool $.interrupted is rw = False;
}

our class Stat is export {
    has Int  $.size = 0;
    has Int  $.mode = 0;
    has Bool $.is-dir = False;
    has Bool $.is-file = False;
    has Str  $.type = 'file';
    # ── 设计文档 §3.2 / §7.3：可能为 Nil 的字段 ──────────────────
    # Windows 后端没有 uid/gid 概念，一律留空（.defined 为 False）。
    # 内建命令必须判空后按 False 处理，**禁止**在业务代码里写平台分支。
    has Int  $.mtime;             # 修改时间（epoch 秒），取不到即未定义
    has Int  $.atime;             # 访问时间
    has Int  $.uid;               # Windows ⇒ 未定义
    has Int  $.gid;               # Windows ⇒ 未定义
    has Bool $.is-symlink = False;
}

our class JobGroupHandle is export {
    has Any  $.raw;
    has List $.members = ();
}

# ── Role：系统抽象契约（§3.2）────────────────────────────────────
our role Platform is export {
    # 进程
    method spawn(Path $exe, @args, Path $cwd, %env,
                 IoSpec $in, IoSpec $out, IoSpec $err --> ProcessHandle) { ... }
    method wait(ProcessHandle $h --> ExitStatus) { ... }
    # 退出码归一化：后端原始码 ⇒ 0..255（SPEC §11 进程组，S-1102）
    method norm-code(Int $c --> Int) { ... }
    # 取原生 pid（拿不到即未定义）；terminate-pid 在此之上做平台实现
    method pid-of(ProcessHandle $h --> Int) { ... }
    method terminate-pid(Int $pid --> Bool) { ... }
    # 是否支持把上游 OS 句柄直接交给下游（真匿名管道直连）。
    # Win32 + Rakudo 的 run(:in(IO::Handle)) 会以 STATUS -16 退出，故 Win32 后端返回 False，
    # Executor 自动降级为「临时文件中转」，语义等价。
    method supports-native-pipe(--> Bool) { ... }
    method create-job(--> JobGroupHandle) { ... }
    method add-to-job(JobGroupHandle $job, ProcessHandle $h) { ... }
    method interrupt-job(JobGroupHandle $job) { ... }
    method release-job(JobGroupHandle $job) { ... }

    # 路径
    method path-sep(--> Str) { ... }
    method list-sep(--> Str) { ... }
    method split-path(Str $value --> List) { ... }
    method join-path(@parts --> Path) { ... }
    method basename(Str $p --> Str) { ... }
    method dirname(Str $p --> Str) { ... }
    method is-absolute(Str $p --> Bool) { ... }
    method absolute(Str $p, Str $base --> Path) { ... }
    method normalize(Str $p --> Path) { ... }
    method home-dir(--> Path) { ... }
    method temp-dir(--> Path) { ... }
    method expand-tilde(Str $p --> Path) { ... }
    method lookup-executable(Str $name, @dirs, %env --> Path) { ... }
    method exec-extensions(--> List) { ... }
    method walk(Str $pattern, Str $base --> List) { ... }

    # 文件
    method read-file(Str $p --> Str) { ... }
    method write-file(Str $p, Str $content) { ... }
    method append-file(Str $p, Str $content) { ... }
    method exists(Str $p --> Bool) { ... }
    method is-dir(Str $p --> Bool) { ... }
    method stat(Str $p --> Stat) { ... }
    # 目录列举（§7.4：内建不得直接 $dir.IO.dir，必须走这里）
    method list-dir(Str $p --> List) { ... }
    # 可执行判定（POSIX: 权限位；Win32: 扩展名 ∈ PATHEXT）
    method is-executable(Str $p --> Bool) { ... }
    method mkdir(Str $p) { ... }
    method remove-file(Str $p) { ... }
    method remove-dir(Str $p) { ... }
    method rename(Str $from, Str $to) { ... }
    method copy(Str $from, Str $to) { ... }
    method chmod(Str $p, Int $mode) { ... }

    # 环境
    method env(--> Hash) { ... }
    # 键名大小写：POSIX 严格，Win32 不区分（`Path` / `PATH` / `path` 同一个）
    method env-get(%env, Str $key --> Str) { ... }
    # PATH 的取值出口：上层一律走这里，不允许自己遍历 %*ENV 找 'PATH'
    method env-path(%env --> Str) { ... }
    method get-env(Str $key --> Str) { ... }
    method set-env(Str $key, Str $value) { ... }
    method unset-env(Str $key) { ... }
    method get-cwd(--> Path) { ... }
    method set-cwd(Str $p --> Bool) { ... }
    method isatty-out(--> Bool) { ... }
    method term-width(--> Int) { ... }
    # (宽, 高)；取不到时按 (80, 24) 兜底，供 §8 的 Printer / Completer 用
    method term-size(--> List) { ... }
    # 读一行 stdin（内建 read 用；保证「内建不直接碰 $*IN」）
    method read-line(--> Str) { ... }
    method enable-vt(--> Bool) { ... }
    method hostname(--> Str) { ... }
    method user(--> Str) { ... }
    method os-name(--> Str) { ... }
    method is-windows(--> Bool) { ... }
    method is-case-insensitive(--> Bool) { ... }

    # ── 平台默认值出口（SPEC S-1104）─────────────────────────────
    # 上层（REPL / 编辑器解析 / 引擎探测）只准问这里要默认值，
    # 不许自己写 `is-win ?? 'notepad' !! 'vim'` 这类分支。
    method default-editor(--> Str) { ... }
    method default-term-width(--> Int) { ... }
    method daemon-supported(--> Bool) { ... }
    method rakupp-candidates(--> List) { ... }
}

# ── 后端工厂（延迟 require，避免编译期循环 use）──────────────────
our sub platform(--> Platform) is export {
    state $backend;
    return $backend if $backend.defined;
    my Str $mod   = $*DISTRO.is-win ?? 'Rakuish::Platform::Win32'
                                     !! 'Rakuish::Platform::POSIX';
    my Str $klass = $mod ~ ($*DISTRO.is-win ?? '::Win32' !! '::POSIX');
    require ::($mod);
    $backend = ::($klass).new;
}

# ══════════════════════════════════════════════════════════════════
# 以下为 v0.1 遗留的「实现差异隔离」helper（MoarVM / rakupp 语义差异）
# 全部保留原语义，不做改写，避免影响既有 53 个测试。
# ══════════════════════════════════════════════════════════════════

our class Outcome is export {
    has Bool $.ok;
    has Any  $.value = Nil;
    has Any  $.error = Nil;

    method message {
        my $e = $.error;
        return '（无异常对象）' unless defined $e;
        my $g = try { $e.gist };
        return '（取 gist 失败）' if $!;
        my @lines = $g.lines;
        @lines.elems ?? @lines[0] !! '（空消息）';
    }
}

our class ProcResult is export {
    has Str  $.out      = '';
    has Str  $.err      = '';
    has Int  $.exitcode = 0;
    has Bool $.found    = True;
}

our sub catch(&code --> Outcome) is export {
    my $v = try { &code() };
    if $! {
        return Outcome.new(:ok(False), :value(Nil), :error($!));
    }
    Outcome.new(:ok(True), :value($v), :error(Nil));
}

our sub run-capture(*@argv --> ProcResult) is export {
    if !@argv {
        return ProcResult.new(:found(False), :exitcode(-1));
    }
    my $p = try { run(@argv.map({ $_.Str }), :out, :err) };
    if $! {
        return ProcResult.new(:found(False), :exitcode(-1));
    }
    my Int $rc = $p.exitcode // 0;
    ProcResult.new(
        :out(slurp-of($p.out)),
        :err(slurp-of($p.err)),
        :exitcode($rc),
        :found($rc >= 0),
    );
}

sub slurp-of($pipe --> Str) {
    return '' unless $pipe;
    my $s = try { $pipe.slurp(:bin) };
    return '' if $!;
    return '' unless defined $s;
    norm-newlines($s.decode('utf-8'))
}

our sub norm-newlines(Str $s --> Str) is export { $s.subst("\r\n", "\n", :g) }

our sub out-raw(Str $s --> Nil) is export { $*OUT.print($s); Nil }
our sub out-line(Str $s --> Nil) is export { $*OUT.say($s); Nil }
our sub err-line(Str $s --> Nil) is export { $*ERR.say($s); Nil }

our sub in-line(--> Str) is export {
    my $l = try { $*IN.get };
    return Nil if $!;
    $l;
}

our sub stdin-is-tty(--> Bool) is export {
    my $t = try { $*IN.t };
    return False if $!;
    $t ?? True !! False;
}

our sub stdout-is-tty(--> Bool) is export {
    my $t = try { $*OUT.t };
    return False if $!;
    $t ?? True !! False;
}

our sub write-text-file(Str $path, Str $content --> Nil) is export {
    spurt($path, $content);
    Nil;
}

our sub read-text-file(Str $path --> Str) is export { slurp($path) }

our $SPURT-PROBE-PATH is export = 'rakuish-platform-probe.tmp';

our sub spurt-probe-path(--> Str) is export { $SPURT-PROBE-PATH }

our sub probe-works(&code --> Bool) is export {
    my $v = try { &code() };
    return False if $!;
    $v ?? True !! False;
}

our sub capabilities(--> Hash) is export {
    my %c;
    %c<out-raw>  = probe-works(sub { $*OUT.print(''); True });
    %c<out-line> = probe-works(sub { $*OUT.say(''); True });
    %c<err-line> = probe-works(sub {
        my $p = $SPURT-PROBE-PATH ~ '.err';
        my $h = open($p, :w);
        { temp $*ERR = $h; $*ERR.say('probe'); $*ERR.flush(); }
        $h.close;
        my $ok = $p.IO.e && $p.IO.slurp.contains('probe');
        unlink $p if $p.IO.e;
        $ok ?? True !! False;
    });
    %c<run-out>  = probe-works(sub { run($*EXECUTABLE.Str, '-e', '', :out, :err); True });
    %c<spurt>    = probe-works(sub { spurt($SPURT-PROBE-PATH, ''); True });
    %c<stdin-tty>  = stdin-is-tty();
    %c<stdout-tty> = stdout-is-tty();
    %c<impl>       = implementation-name();
    %c;
}

our $UNKNOWN-IMPL is export = 'unknown-implementation';

our sub implementation-name(--> Str) is export {
    # 首选 $*VM（MoarVM 提供），没有该变量即 C++ 实现（rakupp）
    my $vm = try { $*VM.name };
    if !$! && $vm.defined {
        return 'MoarVM' if $vm eq 'moar';
        return $vm.Str;
    }
    # 兜底：行为指纹 —— rakupp 的 .encode 返回 utf8（无 Blob），MoarVM 返回 Blob
    my $enc = try { "x".encode.^name };
    return $UNKNOWN-IMPL if $!;
    return 'MoarVM' if $enc eq 'Blob';
    return 'rakupp (C++)' if $enc eq 'utf8';
    'unknown-implementation (encode => ' ~ $enc ~ ')';
}
