unit module Rakuish::Backend;

# Rakuish 常驻后端引擎池（1.37.0 / backend resident mode）
#
# 概念模型：broker（run-server）维护 N 个已预热的 headless Eval::Server 进程；
# 客户端（REPL / Notebook / 未来 AI 入口）通过 loopback TCP 申请一个
# **独占租约**，broker 把该 worker 的协议管道按行代理给客户端。
#
# 关键语义：
#   · 租约一次性：新租约拿到的是全新 worker；会话结束/崩溃后销毁补货，
#     绝不把用过的引擎 reset 给下一个会话；
#   · 会话粘性（sticky lease）：客户端带 session id 断开后，worker 在 TTL 内
#     保留（busy=false）；带同一 session id 重连直接接回原引擎，零重放；
#     超时/显式释放/worker 死亡则销毁并补货；
#   · 有界：预热点池 --pool；空闲粘性会话上限 --max-sticky；--session-ttl 秒；
#   · 传输：客户端 ⇄ broker 是 loopback TCP（JSON 行 + control 行），
#     broker ⇄ worker 用原来的 stdin/stdout 行协议；broker 只转发不解析 eval 帧。
#
# 显式 opt-in：`rakuish --backend` / `RAKUISH_BACKEND=1`，或
# `rakuish backend serve` 手动起 broker。

use JSON::Fast;
use Rakuish::Roots;

our constant BACKEND-VERSION = 1;

# ---- 运行时发现文件 -------------------------------------------------------

our sub runtime-file(--> IO::Path) {
    my $env = %*ENV<RAKUISH_BACKEND_RUNTIME>;
    return IO::Path.new($env.Str) if $env.defined && $env.Str.chars;
    my $home = try { $*HOME };
    ($home.defined ?? $home !! $*CWD).add('.rakuish').add('backend.json');
}

our sub read-runtime(--> Hash) {
    my IO::Path $f = runtime-file();
    return %() unless $f.e;
    my $h = try { from-json($f.slurp(:enc('utf-8'))) };
    ($h ~~ Hash) ?? $h.Hash !! %();
}

# ---- 客户端开关 -----------------------------------------------------------

our sub enabled(--> Bool) {
    my Str $v = (%*ENV<RAKUISH_BACKEND> // '').Str.trim.lc;
    for <1 on true yes pool resident> -> $ok {
        return True if $v eq $ok;
    }
    False;
}

# ---- 内部：worker 封装 ----------------------------------------------------

my class PoolWorker {
    has $.proc;
    has $.lines;
    has Bool $.eof is rw = False;

    method send-line(Str $line --> Nil) {
        my $p = $!proc.write(($line ~ "\n").encode('utf-8'));
        await $p;
        Nil;
    }

    method poll-line(--> Str) {
        my $l = $!lines.poll;
        ($l.defined && $l ~~ Str) ?? $l.Str !! '';
    }

    method next-line(Real $timeout = 15 --> Str) {
        my $deadline = now + $timeout;
        loop {
            my $l = $!lines.poll;
            return $l.Str if $l.defined;
            return '' if $!eof;
            return '' if now >= $deadline;
            sleep 0.01;
        }
    }

    method kill(--> Nil) {
        try { $!proc.close-stdin };
        try { $!proc.kill };
        Nil;
    }
}

my class Lease {
    has $.worker;
    has Str $.session;
    has Str $.cwd = '';
    has Str $.ready-line is rw = '';
    has Bool $.busy is rw = True;
    has Instant $.idle-since is rw = now;
}

sub engine-inc-args(--> List) {
    my $root = Rakuish::Roots::project-root($?FILE, 3);
    my Bool $from-store = (%*ENV<RAKULIB> // '').contains('inst#')
        && ($root.add('build.json').e || $root.add('.files.json').e);
    return () if $from-store;
    return ('-I' ~ $root.add('lib').absolute.Str,);
}

sub spawn-worker(@inc-args --> Any) {
    my @cmd = ($*EXECUTABLE.Str, |@inc-args.List,
               '-e', 'use Rakuish::Eval::Server; serve-engine(:pool)');
    my $proc = Proc::Async.new(|@cmd, :w, :r, :e);
    my $lines = Channel.new;
    my $w;
    $proc.stdout.lines.tap(
        -> $l { try { $lines.send($l) } },
        done => { $w.eof = True if $w.defined; try { $lines.close } },
    );
    $proc.stderr.lines.tap(-> $l { try { note "rakuish-backend worker: {$l}" } });
    try $proc.start;
    $w = PoolWorker.new(:$proc, :$lines);
    # eof 标志由 tap 的 done 回调更新；这里用带轮询的等待避免启动失败时挂死。
    # 超时给 180s：worker 是全新 `raku -e` 进程，冷预编译整条 Eval::Server/Session
    # 链可达数十秒（`zef install .` 首次跑后端契约测试时必现），20s 会把"慢"误判
    # 成"挂"——池空 → 租约失败 → 客户端静默回退本地引擎，契约断言全挂。
    my Str $marker = '';
    my $deadline = now + 180;
    loop {
        my $l = $lines.poll;
        if $l.defined { $marker = $l.Str; last }
        last if $w.eof;
        last if now >= $deadline;
        sleep 0.01;
    }
    if (%*ENV<RAKUISH_BACKEND_DEBUG> // '').chars {
        try { $*ERR.say("backend-dbg: spawn marker=" ~ $marker.substr(0, 120)); $*ERR.flush };
    }
    unless $marker.chars {
        $w.kill;
        return Nil;
    }
    my $msg = try { from-json($marker) };
    unless $msg ~~ Hash && ($msg<event> // '') eq 'pool-ready' {
        $w.kill;
        return Nil;
    }
    $w;
}

sub make-token(--> Str) {
    my @chars = |('a'..'z'), |('A'..'Z'), |(0..9);
    (^40).map({ @chars[(rand * @chars.elems).floor] }).join;
}

sub make-session-id(--> Str) {
    my @chars = |('a'..'z'), |('0'..'9');
    my $t = (^12).map({ @chars[(rand * @chars.elems).floor] }).join;
    's-' ~ $t;
}

# ---- broker ---------------------------------------------------------------

my class Broker {
    has IO::Socket::INET $.listener;
    has Str $.token;
    has Int $.pool-size = 2;
    has Int $.session-ttl = 300;
    has Int $.max-sticky = 16;
    has @.inc-args;
    has IO::Path $.base-cwd;
    has Str $.started-at = DateTime.now.Str;
    has Instant $.started-instant = now;

    has Lock $!lock = Lock.new;
    has @!ready;
    has %!streams;         # stream id => down socket (broker → 客户端)
    has %!leases;          # session id => Lease
    has Int $!spawning = 0;
    has Int $!failed = 0;
    has Bool $!stopping = False;

    method start-pool(--> Nil) {
        my Int $n = $!pool-size > 0 ?? $!pool-size !! 1;
        $!pool-size = $n;
        for 1..$n { self!schedule-spawn() }
        Thread.start({
            while !$!stopping {
                sleep 1;
                self!reap();
            }
        });
        Nil;
    }

    method !schedule-spawn(--> Nil) {
        my Bool $do = False;
        $!lock.protect({
            if !$!stopping && (@!ready.elems + $!spawning < $!pool-size) {
                $!spawning++;
                $do = True;
            }
        });
        return unless $do;
        my @inc = @!inc-args.List;
        Thread.start({
            my $w;
            try { $w = spawn-worker(@inc); CATCH { default { $w = Nil } } }
            $!lock.protect({
                $!spawning--;
                if $w.defined && !$!stopping {
                    @!ready.push($w);
                }
                elsif $w.defined {
                    try { $w.kill };
                }
                else {
                    $!failed++;
                }
            });
        });
        Nil;
    }

    # 回收过期/已死的粘性租约，并压住空闲粘性会话总数上限。
    method !reap(--> Nil) {
        my @to-kill;
        my Int $idle-limit = $!max-sticky > 0 ?? $!max-sticky !! 0;
        my Int $idle-n = 0;
        $!lock.protect({
            my Instant $now = now;
            for %!leases.keys -> $sid {
                my $l = %!leases{$sid};
                if $l.busy {
                    if $l.worker.eof {
                        @to-kill.push($l.worker);
                        %!leases{$sid}:delete;
                    }
                    next;
                }
                if $l.worker.eof
                   || ($!session-ttl > 0 && ($now - $l.idle-since).Num >= $!session-ttl) {
                    @to-kill.push($l.worker);
                    %!leases{$sid}:delete;
                    next;
                }
                $idle-n++;
            }
            if $idle-limit > 0 && $idle-n > $idle-limit {
                my @idle = %!leases.values.grep({ !.busy })
                    .sort({ $^a.idle-since <=> $^b.idle-since });
                for @idle -> $l {
                    last if $idle-n <= $idle-limit;
                    %!leases{$l.session}:delete;
                    @to-kill.push($l.worker);
                    $idle-n--;
                }
            }
        });
        for @to-kill -> $w { try { $w.kill } }
        # 池子有缺口就补货。
        my Int $want = 0;
        $!lock.protect({ $want = $!pool-size - (@!ready.elems + $!spawning) });
        self!schedule-spawn() while $want-- > 0;
        Nil;
    }

    method !delete-lease(Str $sid --> Nil) {
        $!lock.protect({ %!leases{$sid}:delete if $sid.chars });
        Nil;
    }

    # 取一个租约：session id 命中空闲粘性租约 → 重连；否则从热池拿/现起。
    # 返回 (worker, lease, fresh)；失败返回空。
    method !acquire(Str $sid-in, Str $cwd-in --> List) {
        my Str $cwd = $cwd-in.chars ?? $cwd-in.IO.absolute.Str !! $*CWD.Str;
        my Str $sid = $sid-in;
        my $worker;
        my Bool $fresh = False;
        my $lease;
        my @to-kill;
        $!lock.protect({
            if $sid.chars && (%!leases{$sid}:exists) {
                my $l = %!leases{$sid};
                # 1.38.1 / R3：TTL 也在 acquire 判一次。reap 每 1s 才跑一轮，之前
                # 过期空闲租约会被重连接回（最长 1s 的 TTL 越界窗口）；这里按同
                # 一条时间基准判定，过期即销毁并当作未命中，重连拿新引擎。
                my Bool $expired = False;
                if !$l.busy && $!session-ttl > 0 {
                    $expired = (now - $l.idle-since).Num >= $!session-ttl;
                }
                if $l.busy {
                    $lease = Nil;
                }
                elsif $expired || $l.worker.eof {
                    @to-kill.push($l.worker);
                    %!leases{$sid}:delete;
                    $lease = Nil;
                }
                else {
                    $l.busy = True;
                    $worker = $l.worker;
                    $lease = $l;
                }
            }
            elsif !$sid.chars || !(%!leases{$sid}:exists) {
                if @!ready.elems {
                    $worker = @!ready.pop;
                    $fresh = True;
                }
            }
        });
        for @to-kill -> $w { try { $w.kill } }
        if !$worker.defined && $sid.chars && !$fresh {
            # 检查是「忙」还是「不存在」：忙时拒绝，避免两个客户端共用同一引擎。
            my Bool $busy = False;
            $!lock.protect({
                $busy = True if (%!leases{$sid}:exists) && %!leases{$sid}.busy;
            });
            return (Nil, Nil, False, $busy) if $busy;
        }
        if !$worker.defined && !$lease.defined {
            # 热池空：为这个客户端现起一个（不阻塞既有租约），再补热池。
            my @inc = @!inc-args.List;
            my $w;
            try { $w = spawn-worker(@inc); CATCH { default { $w = Nil } } }
            return (Nil, Nil, False, False) unless $w.defined;
            $worker = $w;
            $fresh = True;
        }
        if $fresh {
            # 新租约永远分配新 session id：请求的 session id 只用于命中原有
            # 粘性租约；已释放/过期的 id 重连应拿到新引擎（不复用旧状态）。
            $sid = make-session-id();
            $worker = $worker;
            my $new = Lease.new(:worker($worker), :session($sid), :cwd($cwd), :busy(True));
            $lease = $new;
            $!lock.protect({ %!leases{$sid} = $new });
            self!schedule-spawn();
        }
        ($worker, $lease, $fresh, False);
    }

    method handle-client(IO::Socket::INET $conn --> Nil) {
        my $w;
        my $lease;
        my $down;
        my Bool $released = False;
        my sub dbg(Str $m) {
            if (%*ENV<RAKUISH_BACKEND_DEBUG> // '').chars {
                try { $*ERR.say("backend-dbg: $m"); $*ERR.flush };
            }
            Nil;
        }
        my sub wire(IO::Socket::INET $c, Str $line --> Nil) {
            $c.print($line ~ "\n");
        }
        try {
            dbg('accepted');
            my $first = $conn.get;
            dbg('first=' ~ ($first // 'Nil').raku);
            unless $first.defined { try { $conn.close }; return }
            my $req = try { from-json($first) };
            unless $req ~~ Hash {
                try { wire($conn, to-json(%(event => 'error', error => 'bad-request'), :!pretty)) };
                try { $conn.close };
                return;
            }
            my Str $op = ($req<op> // '').Str;
            my Str $token = ($req<token> // '').Str;
            if $op eq 'ping' {
                if $token eq $!token {
                    try { wire($conn, to-json(%(event => 'pong', version => BACKEND-VERSION), :!pretty)) };
                }
                else {
                    try { wire($conn, to-json(%(event => 'error', error => 'unauthorized'), :!pretty)) };
                }
                try { $conn.close };
                return;
            }
            unless $token eq $!token {
                try { wire($conn, to-json(%(event => 'error', error => 'unauthorized'), :!pretty)) };
                try { $conn.close };
                return;
            }
            if $op eq 'stats' {
                my %st = self.stats;
                %st<event> = 'stats';
                %st<pid> = $*PID;
                %st<backend_version> = BACKEND-VERSION;
                %st<raku_version> = $*RAKU.compiler.version.Str;
                %st<runtime_file> = runtime-file().Str;
                try { wire($conn, to-json(%st, :!pretty)) };
                try { $conn.close };
                return;
            }
            if $op eq 'stream' {
                my Str $id = ($req<id> // '').Str;
                unless $id.chars {
                    try { wire($conn, to-json(%(event => 'error', error => 'bad-stream'), :!pretty)) };
                    try { $conn.close };
                    return;
                }
                # 下行连接所有权转交给随后的 lease 请求；这里不能关它。
                $!lock.protect({ %!streams{$id} = $conn });
                dbg('stream registered ' ~ $id);
                return;
            }
            if $op eq 'release' {
                my Str $sid = ($req<session> // '').Str;
                my $old;
                my $old-w;
                $!lock.protect({
                    if $sid.chars && (%!leases{$sid}:exists) {
                        $old = %!leases{$sid};
                        $old-w = $old.worker;
                        %!leases{$sid}:delete;
                    }
                });
                try { $old-w.kill } if $old-w.defined;
                try { wire($conn, to-json(%(event => 'released', session => $sid), :!pretty)) };
                try { $conn.close };
                self!schedule-spawn();
                return;
            }
            unless $op eq 'lease' {
                try { wire($conn, to-json(%(event => 'error', error => 'unknown-op'), :!pretty)) };
                try { $conn.close };
                return;
            }

            my Str $sid-in = ($req<session> // '').Str;
            my Str $cwd = ($req<cwd> // '').Str;
            my Str $stream-id = ($req<stream> // '').Str;
            dbg('lease sid=' ~ $sid-in ~ ' stream=' ~ $stream-id);
            # 下行 socket：客户端先登记，可能因 accept 线程调度稍晚到达，轮询等几秒。
            if $stream-id.chars {
                my $deadline = now + 4;
                loop {
                    $!lock.protect({
                        $down = %!streams{$stream-id}:delete
                            if (%!streams{$stream-id}:exists);
                    });
                    last if $down.defined;
                    last if now >= $deadline;
                    sleep 0.01;
                }
            }
            unless $down.defined {
                try { wire($conn, to-json(%(event => 'error', error => 'stream-required'), :!pretty)) };
                try { $conn.close };
                return;
            }
            my ($got-w, $got-lease, $fresh, $busy) = self!acquire($sid-in, $cwd);
            dbg('acquired fresh=' ~ $fresh.raku ~ ' busy=' ~ $busy.raku
                ~ ' w=' ~ ($got-w.defined ?? 'yes' !! 'no'));
            if $busy {
                try { wire($down, to-json(%(event => 'error', error => 'session-busy',
                    session => $sid-in), :!pretty)) };
                try { $down.close };
                try { $conn.close };
                return;
            }
            unless $got-w.defined && $got-lease.defined {
                try { wire($down, to-json(%(event => 'error', error => 'no backend worker'), :!pretty)) };
                try { $down.close };
                try { $conn.close };
                return;
            }
            $w = $got-w;
            $lease = $got-lease;
            my Str $sid = $lease.session;

            if $fresh {
                my Bool $ready-ok = False;
                my Str $ready-line = '';
                try {
                    dbg('sending lease-start');
                    $w.send-line(to-json(%(cmd => 'lease-start',
                        cwd => $lease.cwd), :!pretty));
                    my Str $ready = $w.next-line(20);
                    dbg('ready=' ~ $ready);
                    if $ready.chars {
                        my $rh = try { from-json($ready) };
                        if $rh ~~ Hash && ($rh<event> // '') eq 'ready' {
                            %$rh<backend> = True;
                            %$rh<backend-session> = $sid;
                            $ready-line = to-json($rh, :!pretty);
                            $ready-ok = True;
                        }
                    }
                };
                unless $ready-ok {
                    $w.kill;
                    self!delete-lease($sid);
                    try { wire($down, to-json(%(event => 'error', error => 'worker-not-ready'), :!pretty)) };
                    try { $down.close };
                    try { $conn.close };
                    self!schedule-spawn();
                    return;
                }
                $lease.ready-line = $ready-line;
                {
                    CATCH { default { dbg('ready print err: ' ~ .message) } }
                    wire($down, $ready-line);
                    dbg('ready sent ' ~ $ready-line.chars ~ ' chars');
                }
            }
            else {
                # 粘性重连：直接重发创建时的 ready 帧（带 backend-session）。
                try { wire($down, $lease.ready-line) } // Nil;
            }

            my Bool $client-gone = False;
            my Bool $control-release = False;
            my $c2w = Thread.start({
                loop {
                    my $line;
                    my Bool $got = False;
                    try {
                        $line = $conn.get;
                        $got = True;
                        CATCH { default { $got = False } }
                    }
                    last unless $got && $line.defined;
                    dbg('c2w: ' ~ $line.substr(0, 100));
                    my $cm = try { from-json($line) };
                    if $cm ~~ Hash && ($cm<backend-control> // '') eq 'release' {
                        $control-release = True;
                        last;
                    }
                    my Bool $sent = False;
                    try { $w.send-line($line); $sent = True } // Nil;
                    last unless $sent;
                }
                $client-gone = True;
            });

            # worker → 客户端
            my Bool $worker-dead = False;
            loop {
                if $client-gone || $control-release { last }
                my Str $line = $w.poll-line;
                if $line.chars {
                    dbg('w2c: ' ~ $line.substr(0, 100));
                    my Bool $okw = False;
                    try { wire($down, $line); $okw = True } // Nil;
                    unless $okw { $client-gone = True; last }
                    next;
                }
                if $w.eof { $worker-dead = True; last }
                sleep 0.01;
            }
            if $control-release { $released = True }
            try { $conn.close };
            try { $down.close } if $down.defined;

            my Bool $sticky = $!session-ttl > 0 && $!max-sticky != 0;
            if $worker-dead || $control-release || !$sticky {
                $w.kill;
                self!delete-lease($sid);
                self!schedule-spawn();
            }
            else {
                my Bool $keep = True;
                $!lock.protect({
                    if (%!leases{$sid}:exists) && %!leases{$sid} === $lease {
                        if $w.eof {
                            $keep = False;
                        }
                        else {
                            $lease.busy = False;
                            $lease.idle-since = now;
                        }
                    }
                    else {
                        $keep = False;
                    }
                });
                unless $keep {
                    $w.kill;
                    self!delete-lease($sid);
                    self!schedule-spawn();
                }
            }
            Nil;
        }
        CATCH {
            default {
                dbg('error: ' ~ .message);
                try { $conn.close };
                try { $down.close } if $down.defined;
                try { $w.kill } if $w.defined;
                try { self!delete-lease($lease.session) } if $lease.defined;
                self!schedule-spawn();
            }
        }
        Nil;
    }

    method stats(--> Hash) {
        my Int $ready = 0;
        my Int $idle = 0;
        my Int $busy = 0;
        my @leases;
        my Instant $now = now;
        my @sessions;
        $!lock.protect({
            $ready = @!ready.elems;
            for %!leases.values -> $l {
                $l.busy ?? ++$busy !! ++$idle;
                @leases.push(%(
                    session => $l.session,
                    busy    => ?$l.busy,
                    cwd     => $l.cwd,
                    idle_s  => $l.busy ?? 0.0
                               !! (($now - $l.idle-since).Num).round(0.001),
                ));
            }
            @sessions = %!leases.keys.sort.List;
        });
        @leases = @leases.sort({ (.<session> // '').Str }).List;
        %(
            ready => $ready, idle => $idle, busy => $busy,
            spawning => $!spawning, failed => $!failed,
            pool => $!pool-size, ttl => $!session-ttl,
            session_ttl => $!session-ttl, max_sticky => $!max-sticky,
            sessions => @sessions.List,
            leases => @leases.List,
            started_at => $!started-at,
            uptime_s => (($now - $!started-instant).Num).round(0.001),
        );
    }

    method stop(--> Nil) {
        $!stopping = True;
        my @kill;
        my @streams;
        $!lock.protect({
            for @!ready -> $w { @kill.push($w) }
            @!ready = ();
            for %!leases.values -> $l { @kill.push($l.worker) }
            %!leases = %();
            for %!streams.values -> $c { @streams.push($c) }
            %!streams = %();
        });
        for @kill -> $w { try { $w.kill } }
        for @streams -> $c { try { $c.close } }
        try { $!listener.close };
        Nil;
    }
}

# ---- 服务端入口 -----------------------------------------------------------

our sub run-server(@args --> Int) is export {
    my Int $port = 0;
    my Int $pool = 2;
    my Int $ttl = 300;
    my Int $max-sticky = 16;
    my Str $token = '';
    my Str $rt-override = '';
    my @a = @args.List;
    while @a.elems {
        my Str $x = @a.shift.Str;
        if $x eq '--port' && @a.elems { $port = @a.shift.Int; next }
        if $x ~~ /^ '--port=' (.+) $/ { $port = $0.Int; next }
        if $x eq '--pool' && @a.elems { $pool = @a.shift.Int; next }
        if $x ~~ /^ '--pool=' (.+) $/ { $pool = $0.Int; next }
        if $x eq '--session-ttl' && @a.elems { $ttl = @a.shift.Int; next }
        if $x ~~ /^ '--session-ttl=' (.+) $/ { $ttl = $0.Int; next }
        if $x eq '--max-sticky' && @a.elems { $max-sticky = @a.shift.Int; next }
        if $x ~~ /^ '--max-sticky=' (.+) $/ { $max-sticky = $0.Int; next }
        if $x eq '--token' && @a.elems { $token = @a.shift.Str; next }
        if $x ~~ /^ '--token=' (.+) $/ { $token = $0.Str; next }
        if $x eq '--runtime' && @a.elems { $rt-override = @a.shift.Str; next }
        if $x ~~ /^ '--runtime=' (.+) $/ { $rt-override = $0.Str; next }
        if $x (elem) ('--help', '-h') {
            say 'rakuish backend serve [--port=<n>] [--pool=<n>] [--session-ttl=<sec>] [--max-sticky=<n>] [--token=<str>] [--runtime=<path>]';
            return 0;
        }
    }
    $pool = 2 if $pool < 1;
    $ttl = 0 if $ttl < 0;
    $max-sticky = 0 if $max-sticky < 0;
    $token = make-token() unless $token.chars;
    my IO::Path $rt = $rt-override.chars ?? IO::Path.new($rt-override) !! runtime-file();
    my $dir = $rt.parent;
    try { $dir.mkdir(:parents) unless $dir.d };
    my $listener = IO::Socket::INET.new(
        :listen, :localaddr<127.0.0.1>, :localport($port));
    my Int $actual-port = $listener.localport;
    my $broker = Broker.new(
        :listener($listener), :$token, :pool-size($pool),
        :session-ttl($ttl), :max-sticky($max-sticky),
        :inc-args(engine-inc-args()), :base-cwd($*CWD.IO),
    );
    $rt.spurt(to-json(%(
        port => $actual-port, token => $token, pid => $*PID,
        pool => $pool, session_ttl => $ttl, max_sticky => $max-sticky,
        version => BACKEND-VERSION, backend_version => BACKEND-VERSION,
        raku_version => $*RAKU.compiler.version.Str,
        started_at => DateTime.now.Str,
        runtime => $rt.Str,
    ), :pretty), :enc('utf-8'));
    $broker.start-pool();
    unless (%*ENV<RAKUISH_BACKEND_QUIET> // '').chars {
        say "rakuish-backend listening 127.0.0.1:{$actual-port} pool={$pool} pid={$*PID}";
        $*OUT.flush;
    }
    my $sig = try { signal(SIGINT) };
    if $sig.defined {
        $sig.tap: -> $ {
            try $broker.stop;
            try { $rt.unlink if $rt.e };
            exit 0;
        };
    }
    loop {
        my $conn;
        my Bool $ok = False;
        try { $conn = $listener.accept; $ok = True; CATCH { default { $ok = False } } }
        last unless $ok && $conn.defined;
        Thread.start({ try { $broker.handle-client($conn) } });
    }
    try $broker.stop;
    try { $rt.unlink if $rt.e };
    0;
}

# ---- 客户端侧：发现 / 按需启动 daemon -------------------------------------

our sub read-line-timeout($sock, Real $secs --> Str) {
    my $ch = Channel.new;
    Thread.start({
        try { my $l = $sock.get; $ch.send($l.defined ?? $l.Str !! Str) };
        $ch.close;
    });
    my $deadline = now + $secs;
    loop {
        my $l = $ch.poll;
        return $l.defined ?? $l.Str !! '' if $l.defined;
        return '' if now >= $deadline;
        sleep 0.01;
    }
}

our sub ping-runtime(%rt --> Bool) {
    return False unless (%rt<port> // 0).Int > 0;
    my $sock;
    my Bool $ok = False;
    try {
        $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port((%rt<port>).Int));
        $sock.print(to-json(%(op => 'ping', token => (%rt<token> // '').Str),
            :!pretty) ~ "\n");
        my Str $line = read-line-timeout($sock, 2);
        if (%*ENV<RAKUISH_BACKEND_DEBUG> // '').chars {
            try { $*ERR.say('ping line=' ~ $line); $*ERR.flush };
        }
        my $h = $line.chars ?? from-json($line) !! Nil;
        $ok = $h ~~ Hash && ($h<event> // '') eq 'pong';
        CATCH { default {
            if (%*ENV<RAKUISH_BACKEND_DEBUG> // '').chars {
                try { $*ERR.say('ping err: ' ~ .message); $*ERR.flush };
            }
        } }
    }
    try { $sock.close } if $sock.defined;
    $ok;
}

#| 查询 broker 实时结构化 stats（control 行 op=stats；需 token）。失败返回 %(ok=>False, error=>...)。
our sub query-stats(%rt --> Hash) {
    return %( ok => False, error => 'no_runtime' )
        unless (%rt<port> // 0).Int > 0;
    my $sock;
    my %res = %( ok => False, error => 'connect_failed' );
    try {
        $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port((%rt<port>).Int));
        $sock.print(to-json(%(op => 'stats', token => (%rt<token> // '').Str), :!pretty) ~ "\n");
        my Str $line = read-line-timeout($sock, 3);
        my $h = $line.chars ?? (try { from-json($line) }) !! Nil;
        if $h ~~ Hash {
            if ($h<event> // '') eq 'stats' {
                %res = %$h;
                %res<ok> = True;
            }
            else {
                %res<error> = ($h<error> // 'protocol_error').Str;
            }
        }
        else {
            %res<error> = $line.chars ?? 'protocol_error' !! 'timeout';
        }
        CATCH { default { %res<error> = .message.Str; } }
    }
    try { $sock.close } if $sock.defined;
    %res;
}

sub backend-tool-version(--> Str) {
    my IO::Path $meta = Rakuish::Roots::project-root($?FILE, 3).add('META6.json');
    if $meta.e {
        my $m = try { from-json($meta.slurp(:enc('utf-8'))) };
        return $m<version>.Str if $m ~~ Hash && $m<version>.defined;
    }
    'unknown';
}

#| `rakuish backend stats [--json] [--runtime=FILE]`：输出 broker 实时池统计。
our sub run-stats(@args --> Int) is export {
    my Bool $as-json = ?@args.grep({ $_.Str eq '--json' });
    my Str $rt-override = '';
    my @bad;
    for @args -> $a {
        my Str $s = $a.Str;
        next if $s eq '--json';
        if $s eq '--help' || $s eq '-h' {
            say 'rakuish backend stats [--json] [--runtime=FILE]';
            return 0;
        }
        if $s ~~ /^ '--runtime=' (.+) $/ {
            $rt-override = ~$0;
            next;
        }
        @bad.push($s);
    }
    if @bad.elems {
        if $as-json {
            say to-json(%(
                schema => 'rakuish-backend-stats', schema_version => 1,
                kind => 'error', ok => False,
                tool => %( name => 'Rakuish', version => backend-tool-version() ),
                error => "未知参数：{@bad[0]}",
            ), :sorted-keys);
        }
        else {
            $*ERR.say("rakuish backend stats 未知参数：{@bad[0]}");
        }
        return 2;
    }
    my IO::Path $rtf = $rt-override.chars ?? $rt-override.IO.absolute.IO !! runtime-file();
    my %rt = %();
    if $rtf.e {
        my $h = try { from-json($rtf.slurp(:enc('utf-8'))) };
        %rt = $h.Hash if $h ~~ Hash;
    }
    my %st = %rt.elems ?? query-stats(%rt) !! %( ok => False, error => 'no_runtime' );
    my Bool $ok = ?(%st<ok> // False);
    my Str $err = $ok ?? '' !! ((%st<error> // 'backend not running').Str);
    my %out = %(
        schema => 'rakuish-backend-stats',
        schema_version => 1,
        kind => 'stats',
        ok => $ok,
        tool => %( name => 'Rakuish', version => backend-tool-version() ),
        error => $err,
        port => (%rt<port> // %st<port> // 0).Int,
    );
    if $ok {
        for <pid started_at uptime_s backend_version raku_version pool ttl session_ttl
             max_sticky ready idle busy spawning failed sessions leases> -> $k {
            %out{$k} = %st{$k} if (%st{$k}:exists);
        }
        %out<runtime_file> = $rtf.Str;
    }
    if $as-json {
        say to-json(%out, :sorted-keys);
    }
    elsif $ok {
        say "rakuish backend stats: running（pid {%out<pid> // '?'}，pool {%out<pool> // 0}，"
          ~ "ready {%out<ready> // 0}，idle {%out<idle> // 0}，busy {%out<busy> // 0}，"
          ~ "sessions {%out<sessions>.elems}）";
        say "  uptime {%out<uptime_s> // 0}s / spawning {%out<spawning> // 0} / failed {%out<failed> // 0}";
        for @(%out<leases> // ()) -> %l {
            say "  lease {%l<session>} busy={%l<busy> ?? 'yes' !! 'no'} idle_s={%l<idle_s> // 0} cwd={%l<cwd> // ''}";
        }
    }
    else {
        say "rakuish backend stats: backend 未运行（{$err}）";
    }
    $ok ?? 0 !! 1;
}

#| `rakuish backend <sub>` 分发：stats 查询；其它（serve/...）交给 run-server。
our sub dispatch(@args --> Int) is export {
    if @args.elems && @args[0].Str eq 'stats' {
        return run-stats(@args.skip(1).List);
    }
    run-server(@args);
}

our sub ensure-daemon(--> Hash) {
    my %rt = read-runtime();
    return %rt if %rt.elems && ping-runtime(%rt);

    my Int $pool = try { (%*ENV<RAKUISH_BACKEND_POOL> // '2').Int } // 2;
    $pool = 2 if $pool < 1;
    my Int $ttl = try { (%*ENV<RAKUISH_BACKEND_TTL> // '300').Int } // 300;
    $ttl = 0 if $ttl < 0;
    my Int $max-sticky = try { (%*ENV<RAKUISH_BACKEND_MAX_STICKY> // '16').Int } // 16;
    $max-sticky = 0 if $max-sticky < 0;
    my @inc = engine-inc-args();
    my IO::Path $rt = runtime-file();
    my $dir = $rt.parent;
    try { $dir.mkdir(:parents) unless $dir.d };
    # 独立进程：Windows 上 Proc::Async 的子进程会随父进程/job 结束被回收，
    # 所以用 `cmd /c start /b` 脱离；POSIX 用 `nohup ... &`。
    my @lits = |@inc.map(*.Str), '--pool', $pool.Str,
        '--session-ttl', $ttl.Str, '--max-sticky', $max-sticky.Str,
        '--runtime', $rt.Str;
    my IO::Path $launcher = $dir.add('backend-launch.raku');
    my Str $code = "use Rakuish::Backend;\nrun-server(("
        ~ @lits.map(*.raku).join(', ') ~ ",));\n";
    my Bool $started = False;
    try {
        $launcher.spurt($code, :enc<utf-8>);
        my $p;
        my Str $logp = $dir.add('backend.log').Str;
        my Str $errp = $dir.add('backend.err.log').Str;
        if $*DISTRO.is-win {
            # Windows：经 PowerShell 的 Start-Process（UseShellExecute）启动。
            # 不重定向（重定向会走 CreateProcess 继承调用方管道句柄）；用
            # ShellExecute 脱离 + 隐藏窗口 + quiet 环境变量不写 stdout。
            # Proc::Async 的子进程会被父进程 job 回收，不能用来起常驻 daemon。
            my Str $argstr = (@inc.List, $launcher.Str)
                .map({ '"' ~ $_.Str.subst('"', '\"') ~ '"' }).join(' ');
            my Str $ps = "Start-Process -FilePath '"
                ~ $*EXECUTABLE.Str.subst("'", "''")
                ~ "' -ArgumentList '" ~ $argstr.subst("'", "''")
                ~ "' -WindowStyle Hidden";
            my Str $old-quiet = (%*ENV<RAKUISH_BACKEND_QUIET> // '').Str;
            %*ENV<RAKUISH_BACKEND_QUIET> = '1';
            $p = run('powershell.exe', '-NoProfile', '-NonInteractive',
                     '-Command', $ps);
            $p.sink if $p.defined;
            if $old-quiet.chars { %*ENV<RAKUISH_BACKEND_QUIET> = $old-quiet }
            else { %*ENV<RAKUISH_BACKEND_QUIET>:delete }
        }
        else {
            my Str $q = join ' ', ($*EXECUTABLE.Str, |@inc.List, $launcher.Str)
                .map({ "'" ~ $_.subst("'", "'\\''") ~ "'" });
            $p = run('sh', '-c', "nohup {$q} >'{$logp}' 2>'{$errp}' < /dev/null &");
        }
        $started = $p.defined;
    }
    return %() unless $started;
    my $deadline = now + 20;
    loop {
        sleep 0.15;
        my %rt2 = read-runtime();
        return %rt2 if %rt2.elems && ping-runtime(%rt2);
        last if now >= $deadline;
    }
    %();
}

# 给 Eval::Client.new 的具名参数：启用后端模式且 daemon 可用时返回参数，否则空 Hash。
our sub client-args(--> Hash) {
    return %() unless enabled();
    my %rt = ensure-daemon();
    unless %rt.elems && (%rt<port> // 0).Int > 0 {
        note 'rakuish: 后端模式已开启，但常驻后端不可用，回退本地引擎';
        return %();
    }
    my Str $sess = (%*ENV<RAKUISH_BACKEND_SESSION> // '').Str;
    %(
        backend        => True,
        backend-host   => '127.0.0.1',
        backend-port   => (%rt<port>).Int,
        backend-token  => (%rt<token> // '').Str,
        backend-session => $sess,
    );
}
