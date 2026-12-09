# Rakuish::Debug::Protocol —— MoarVM 调试协议的薄适配层（1.16.0 / ADR-0081）
#
# 职责只有三件：
#   · 启动 debuggee（Proc::Async）并连上 MoarVM 调试服务器（TCP ::1）；
#   · 把 MoarVM::Remote 的 Promise API 包成**带超时**的同步调用；
#   · 把原始事件归一化成 Rakuish::Debug::Session 能消费的 Hash。
#
# MoarVM::Remote 是**可选运行时依赖**：这里 runtime `require`，缺失时抛
# X::Error(:kind<unsupported>)，不写进 META6 depends，也不影响其它命令。
#
# 协议事实（M0 实测，Rakudo Star v2026.11 / MoarVM 2026.11 / Windows）：
#   · --debug-port 只监听 IPv6 回环 ::1，用 127.0.0.1 探测会误判；
#   · 服务端先发 "MOARVM-REMOTE-DEBUG\0" + 两个 uint16 BE 版本号，本机 1.5；
#   · 之后是 MessagePack Hash，请求/响应按 id 配对，事件没有请求 id；
#   · 个别请求可能长时间无响应 → 每个 await 都必须有超时（设计 R7）。

unit class Rakuish::Debug::Protocol;

# 事件类型号（MoarVM 协议 1.5）。只用到这三个，其余事件忽略。
my constant MT-BREAKPOINT-NOTIFICATION = 17;
my constant MT-STEP-COMPLETED          = 23;
my constant MT-UNHANDLED-EXCEPTION     = 38;

# 一个异常族足够：调用方按 kind 决定文案。
class X::Error is Exception {
    has Str $.message;
    has Str $.kind = 'error';
}
class X::Timeout is X::Error {
    has Real $.seconds = 3;
}

has Str  $.script  is required;
has      @.args;
has Str  $.cwd;
has Real $.timeout         = 3;    # 单请求超时
has Real $.connect-timeout = 5;    # 连接调试服务器超时
has Real $.suspend-timeout = 10;   # 等待首次暂停（预留；入口不依赖事件）
has      &.on-output is rw;        # debuggee 的 stdout/stderr 回调

has Int  $.port is rw;
has Int  $.pid  is rw;
has Int  $.main-thread is rw;

has $!remote-class;
has Bool $!remote-loaded = False;
has $!remote;
has $!proc;
has $!proc-promise;
has $!exit-code;
has Bool $!started = False;

has Lock $!lock .= new;
has @!queue;                       # 已归一化、尚未被取走的事件
has $!waiter;                      # Promise::Vow，waiting 时非空
has %!bp;                          # breakpoint id => %(file, line, tap)
has @!taps;                        # $remote.events 的 tap

# ── 启动 / 停止 ───────────────────────────────────────────────────────

method start(--> Nil) {
    unless self!load-remote {
        die X::Error.new(
            :kind<unsupported>,
            :message("内置调试器需要 MoarVM::Remote：先运行 `zef install MoarVM::Remote`\n"
                   ~ "  （它是可选运行时依赖，不影响 rakuish 的其它功能）"));
    }
    $!port = self!pick-port;
    self!spawn;
    my $conn = $!remote-class.connect($!port);
    # 若我们超时先放弃，连接 Promise 之后仍可能 Broken；挂一个空 then 吞掉告警。
    $conn.then({ Nil });
    $!remote = self!await($conn, '连接调试服务器', $!connect-timeout);
    @!taps.push($!remote.events.tap(-> $ev { self!handle-event($ev) }));

    my @threads = self!await($!remote.threads-list, '读取线程列表', $!timeout);
    my @user = @threads.grep({ !(($_<app_lifetime> // False)) });
    my $first = @user.elems ?? @user[0] !! (@threads.elems ?? @threads[0] !! Nil);
    $!main-thread = (($first.defined ?? ($first<thread> // 1) !! 1)).Int;
    $!started = True;
    Nil;
}

method stop(--> Nil) {
    @!taps».close;
    @!taps = ();
    for %!bp.values -> %b {
        %b<tap>.close if %b<tap>.defined;
    }
    %!bp = ();

    if $!proc.defined {
        my Bool $alive = !$!proc-promise.defined || $!proc-promise.status != Kept;
        if $alive {
            try { $!proc.kill };
            if $!proc-promise.defined {
                await Promise.anyof($!proc-promise, Promise.in(2));
                if $!proc-promise.status != Kept {
                    try { $!proc.kill };
                }
            }
        }
    }
    $!started = False;
    Nil;
}

method exit-code(--> Int) { $!exit-code // 0 }

# ── 公开的调试操作（全部带超时）──────────────────────────────────────

method threads(--> List) {
    self!await($!remote.threads-list, '读取线程列表', $!timeout);
}

method frames(Int $thread --> List) {
    my $r = self!await($!remote.dump($thread), '读取调用栈', $!timeout);
    ($r // ()).list;
}

method context-handle(Int $thread, Int $frame = 0 --> Int) {
    my $r = self!await($!remote.context-handle($thread, $frame), '读取帧上下文', $!timeout);
    die X::Error.new(:message('读取帧上下文失败：调试服务器未确认')) unless $r.defined;
    $r.Int;
}

method lexicals(Int $thread, Int $frame = 0 --> Hash) {
    my Int $h = self.context-handle($thread, $frame);
    my $r = self!await($!remote.lexicals($h), '读取词法变量', $!timeout);
    ($r // %()).Hash;
}

method decontainerize(Int $thread, Int $handle --> Int) {
    my $r = self!await($!remote.decontainerize($thread, $handle), '展开容器', $!timeout);
    ($r // 0).Int;
}

method object-metadata(Int $handle --> Hash) {
    my $r = self!await($!remote.object-metadata($handle), '读取对象元数据', $!timeout);
    ($r // %()).Hash;
}

method resume(Int $thread --> Nil) {
    self!await($!remote.resume($thread), '继续运行', $!timeout);
    Nil;
}

method resume-all(--> Nil) {
    self!await($!remote.resume(Whatever), '继续运行', $!timeout);
    Nil;
}

method step(Int $thread, Str $kind --> Int) {
    my $p = do given $kind {
        when 'into' { $!remote.step($thread, :into) }
        when 'over' { $!remote.step($thread, :over) }
        default     { $!remote.step($thread, :out)  }
    };
    my $r = self!await($p, '单步', $!timeout);
    die X::Error.new(:message('单步失败：调试服务器未确认')) unless $r.defined;
    $r.Int;
}

method set-breakpoint(Str $file, Int $line --> Int) {
    my $got = self!await($!remote.breakpoint($file, $line),
                         "设置断点 {$file}:{$line}", $!timeout);
    die X::Error.new(:message("设置断点失败：{$file}:{$line}"))
        unless $got.defined;
    my %r = $got.Hash;
    my Int $id = (%r<id> // 0).Int;
    my $sup = %r<notifications>;
    my $tap = $sup.defined
        ?? $sup.tap(-> $ev { self!handle-bp-event($ev) })
        !! Nil;
    %!bp{$id} = %(:$file, :$line, :$tap);
    $id;
}

method clear-breakpoints(Str $file, Int $line --> Nil) {
    for %!bp.keys -> $id {
        my %b = %!bp{$id};
        next unless (%b<file> // '') eq $file && (%b<line> // -1) == $line;
        %b<tap>.close if %b<tap>.defined;
        %!bp{$id}:delete;
    }
    self!await($!remote.clear-breakpoints($file, $line), '删除断点', $!timeout);
    Nil;
}

# 取下一个归一化事件；超时返回 Nil。
method next-event(Real :$seconds = 30 --> Hash) {
    my $deadline = now + $seconds;
    loop {
        my $ready;
        $!lock.protect({ $ready = @!queue.shift if @!queue });
        return $ready if $ready.defined;

        my $left = $deadline - now;
        return Nil if $left <= 0;

        my $p = Promise.new;
        my $vow;
        $!lock.protect({
            if @!queue {
                $ready = @!queue.shift;
            }
            else {
                $vow = $p.vow;
                $!waiter = $vow;
            }
        });
        return $ready if $ready.defined;

        await Promise.anyof($p, Promise.in($left));
        $!lock.protect({
            $!waiter = Nil if $!waiter.defined && $!waiter =:= $vow;
        });
    }
}

# ── 内部：加载 / 端口 / 进程 ─────────────────────────────────────────

method !load-remote(--> Bool) {
    return True if $!remote-loaded;
    # `require` 只做词法加载，符号未必进当前包的 stash；直接用返回值取包，
    # 不要再 `::('MoarVM::Remote')`（在 role/包内会抛 No such symbol）。
    #
    # 注意：`require` 返回的是**类型对象**（MoarVM::Remote），类型对象的
    # `.defined` 是 False，所以不能用它判断模块是否装上 —— 1.24.0 之前
    # 这里就是 `.defined`，导致模块明明装了仍然报「需要 MoarVM::Remote」。
    my $mod = try require MoarVM::Remote;
    return False if $mod === Nil;
    $!remote-class = $mod;
    $!remote-loaded = True;
    True;
}

method !pick-port(--> Int) {
    for 1..80 {
        my Int $cand = (47000..47999).pick;
        my $free = try {
            my $sock = IO::Socket::INET.new(
                :listen, :localaddr('::1'), :localport($cand));
            $sock.close if $sock.defined;
            True;
        };
        return $cand if $free;
    }
    die X::Error.new(:message('找不到可用的调试端口（47000–47999）'));
}

method !spawn(--> Nil) {
    my Str $exe = $*EXECUTABLE.Str;
    my Str $dir = $!cwd // $*CWD.Str;
    $!proc = Proc::Async.new(
        $exe, "--debug-port={$!port}", '--debug-suspend',
        $!script, |@!args, :cwd($dir));
    $!proc.stdout.tap(-> $chunk { self!output($chunk) });
    $!proc.stderr.tap(-> $chunk { self!output($chunk) });
    $!proc-promise = $!proc.start;
    $!proc-promise.then({
        my Int $code = .status == Kept ?? .result.Int !! -1;
        self!on-exit($code);
    });
    # `Proc::Async.pid` 在新版 Rakudo 里返回 Promise（进程起来后才兑现），
    # 旧版直接返回 Int；两种都兼容。
    my $pid = $!proc.pid;
    $!pid = $pid ~~ Promise ?? ((try await $pid) // 0) !! $pid.Int;
    Nil;
}

method !output(Str $chunk --> Nil) {
    my $cb = &!on-output;
    $cb($chunk) if $cb.defined;
    Nil;
}

method !on-exit(Int $code --> Nil) {
    $!exit-code = $code;
    self!emit-event(%(kind => 'exited', code => $code));
    Nil;
}

# ── 内部：事件归一化 ─────────────────────────────────────────────────

method !handle-event($ev --> Nil) {
    my Int $type = (try { $ev<type>.Int }) // -1;
    given $type {
        when MT-STEP-COMPLETED {
            self!stop-event('step', $ev);
        }
        when MT-UNHANDLED-EXCEPTION {
            my @frames = ($ev<frames> // ()).list;
            self!emit-event(%(
                kind    => 'exception',
                thread  => (($ev<thread> // $!main-thread) // 1).Int,
                message => (($ev<message> // '') // '').Str,
                file    => self!event-file($ev, @frames),
                line    => self!event-line($ev, @frames),
                frames  => @frames,
            ));
        }
        default { }
    }
    Nil;
}

method !handle-bp-event($ev --> Nil) {
    self!stop-event('breakpoint', $ev);
    Nil;
}

method !stop-event(Str $reason, $ev --> Nil) {
    my @frames = ($ev<frames> // ()).list;
    my Int $thread = (($ev<thread> // $!main-thread) // 1).Int;
    $!main-thread = $thread;
    self!emit-event(%(
        kind     => 'stopped',
        reason   => $reason,
        thread   => $thread,
        file     => self!event-file($ev, @frames),
        line     => self!event-line($ev, @frames),
        bp-id    => (try { $ev<id>.Int }) // -1,
        frames   => @frames,
    ));
    Nil;
}

method !event-file($ev, @frames --> Str) {
    my $f = $ev<file>;
    return $f.Str if $f.defined;
    return @frames[0]<file>.Str if @frames.elems && @frames[0]<file>.defined;
    '';
}

method !event-line($ev, @frames --> Int) {
    my $l = $ev<line>;
    return $l.Int if $l.defined;
    return @frames[0]<line>.Int if @frames.elems && @frames[0]<line>.defined;
    0;
}

method !emit-event(%ev --> Nil) {
    $!lock.protect({
        @!queue.push(%ev);
        if $!waiter.defined {
            try { $!waiter.keep };
            $!waiter = Nil;
        }
    });
    Nil;
}

# ── 内部：Promise + 超时 ─────────────────────────────────────────────

method !await(Promise $p, Str $what, Real $seconds) {
    await Promise.anyof($p.then({ 1 }), Promise.in($seconds));
    if $p.status == Kept {
        return $p.result;
    }
    if $p.status == Broken {
        my $cause = $p.cause;
        my Str $detail = $cause.defined
            ?? (try { $cause.message } // $cause.Str)
            !! '未知错误';
        die X::Error.new(:message("{$what}失败: {$detail}"));
    }
    die X::Timeout.new(
        :message("{$what}超时（{$seconds}s 无响应）"), :seconds($seconds));
}
