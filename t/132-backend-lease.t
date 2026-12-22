use Test;
use lib 'lib';
use JSON::Fast;
use Rakuish::Eval;
use Rakuish::Backend;

# t/132-backend-lease.t —— 后端租约 TTL / max_sticky 淘汰 / 释放与重连边界（1.38.1 / R3）
#
# t/130 覆盖 happy path（连接 / 重连 / 释放 / 并发 / 坏 token 回退）；
# 本文件钉住粘性租约的生命周期边界：
#   A. session-ttl：TTL 内重连保留状态；TTL 过期后重连拿新租约（含 reap 未跑到的窗口）；
#   B. max-sticky：空闲粘性上限淘汰最老租约（按 idle-since），幸存者可粘性重连；
#      忙租约被同一 session id 抢占时第二个客户端回退本地引擎，原持有者不受影响；
#      未知 session id 释放幂等（event=released，不报错）；
#   C. session-ttl=0：断开即销毁（粘性关闭），重连拿新租约、状态不保留；
#   D. max-sticky=0：同上（粘性关闭），并如实出现在 stats。

my @extra = <A B C D>.map(-> $k {
    given $k {
        when 'A' { '--pool", "1", "--session-ttl", "2", "--max-sticky", "2' }
        when 'B' { '--pool", "1", "--session-ttl", "60", "--max-sticky", "2' }
        when 'C' { '--pool", "1", "--session-ttl", "0", "--max-sticky", "16' }
        default  { '--pool", "1", "--session-ttl", "60", "--max-sticky", "0' }
    }
});

my %rt;
my %proc;
my @rts;
my $tag = "rakuish-lease-{$*PID}";

sub broker-code(Str $rt, Str $args --> Str) {
    'use Rakuish::Backend; run-server(("--runtime", ' ~ $rt.raku ~ ', "' ~ $args ~ '"))';
}

for <A B C D>.kv -> $i, $k {
    my IO::Path $rt = $*TMPDIR.add("{$tag}-{$k}.json");
    $rt.unlink if $rt.e;
    my $p = Proc::Async.new($*EXECUTABLE.Str, '-Ilib', '-e',
        broker-code($rt.Str, @extra[$i]), :r, :e);
    my $out = Channel.new;
    my $err = Channel.new;
    $p.stdout.lines.tap(-> $l { try { $out.send($l) } }, done => { try { $out.close } });
    $p.stderr.lines.tap(-> $l { try { $err.send($l) } }, done => { try { $err.close } });
    $p.start;
    %proc{$k} = $p;
    @rts.push($rt);
}

END {
    try { .kill } for %proc.values;
    .unlink if .e for @rts;
}

sub rt-of(IO::Path $f --> Hash) {
    return %() unless $f.e;
    my $h = try { from-json($f.slurp(:enc('utf-8'))) };
    ($h ~~ Hash) ?? $h.Hash !! %();
}

sub wait-broker(IO::Path $f, Real $secs = 30 --> Hash) {
    my $deadline = now + $secs;
    loop {
        my %h = rt-of($f);
        if %h.elems && (%h<port> // 0).Int > 0 && Rakuish::Backend::ping-runtime(%h) {
            return %h;
        }
        return %() if now >= $deadline;
        sleep 0.15;
    }
}

# 等热池有 >= 1 个 worker，避免首格被 spawn 竞态拖慢。
sub wait-ready(Hash $rt, Int $min = 1, Real $secs = 25 --> Bool) {
    my $deadline = now + $secs;
    loop {
        my %st = Rakuish::Backend::query-stats($rt);
        return True if %st<ok> && (%st<ready> // 0).Int >= $min;
        return False if now >= $deadline;
        sleep 0.1;
    }
}

for <A B C D>.kv -> $i, $k {
    %rt{$k} = wait-broker(@rts[$i]);
    ok %rt{$k}.elems > 0, "broker {$k} 启动并写出 runtime";
    wait-ready(%rt{$k});
}

sub mkclient(Hash $rt, Str :$session = '') {
    Rakuish::Eval::Client.new(:lib('lib'.IO),
        backend => True, backend-host => '127.0.0.1',
        backend-port => ($rt<port>).Int,
        backend-token => ($rt<token> // '').Str,
        backend-session => $session);
}

sub lease-of(Hash $rt, Str $sid --> Hash) {
    my %st = Rakuish::Backend::query-stats($rt);
    my $l = %st<leases>.first({ (.<session> // '') eq $sid });
    ($l ~~ Hash) ?? $l.Hash !! %();
}

# ── A. session-ttl 边界 ──────────────────────────────────────────────────
{
    my %rtA = %rt<A>;
    is (%rtA<session_ttl> // -1).Int, 2, 'A runtime session_ttl=2';
    is (%rtA<max_sticky> // -1).Int, 2, 'A runtime max_sticky=2';

    my $a1 = mkclient(%rtA);
    $a1.start;
    is $a1.eval('my $y = 7', :config(%()))<text>, 'Out[1] = 7', 'A c1 求值并保存状态';
    my Str $sA = $a1.lease-id;
    like $sA, /^ 's-' /, 'A c1 拿到租约 id';
    $a1.detach;
    sleep 0.3;
    ok (lease-of(%rtA, $sA)<session> // '') eq $sA, 'A detach 后租约仍在';
    ok !lease-of(%rtA, $sA)<busy>, 'A detach 后租约标记为空闲（idle）';
    ok (lease-of(%rtA, $sA)<idle_s> // 0) >= 0, 'A idle_s 有数值';

    # TTL 内重连：同一租约、状态保留、零重放
    my $a2 = mkclient(%rtA, :session($sA));
    $a2.start;
    is $a2.lease-id, $sA, 'A TTL 内重连接回同一租约';
    is $a2.eval('$y + 1', :config(%()))<text>, 'Out[2] = 8', 'A TTL 内重连保留状态';
    $a2.detach;
    sleep 2.4;

    # TTL 过期：无论 reap 是否已跑，acquire 也按 TTL 判过期 → 新租约、旧状态丢失
    my $a3 = mkclient(%rtA, :session($sA));
    $a3.start;
    my Str $sA3 = $a3.lease-id;
    like $sA3, /^ 's-' /, 'A TTL 过期后重连拿到后端新租约';
    isnt $sA3, $sA, 'A TTL 过期后租约 id 与旧 id 不同';
    ok $a3.eval('$y + 1', :config(%()))<err>.chars > 0, 'A TTL 过期后旧变量已丢失';
    $a3.shutdown;
    sleep 0.3;
    is (lease-of(%rtA, $sA3)<session> // ''), '', 'A shutdown 后租约被删除';
    ok !lease-of(%rtA, $sA)<session>.defined, 'A 旧过期租约不在 stats 中';

    # 释放后立即（短延迟）重连旧 id：不得复活，拿新租约
    my $a4 = mkclient(%rtA, :session($sA3));
    $a4.start;
    like $a4.lease-id, /^ 's-' /, 'A 释放后旧 id 重连仍走后端（新租约）';
    isnt $a4.lease-id, $sA3, 'A 显式释放后旧 session id 不可重连';
    $a4.shutdown;
}

# ── B. max-sticky 淘汰 + 忙租约抢占边界 + 未知 id 释放 ────────────────────
{
    my %rtB = %rt<B>;
    is (%rtB<session_ttl> // -1).Int, 60, 'B runtime session_ttl=60';
    is (%rtB<max_sticky> // -1).Int, 2, 'B runtime max_sticky=2';

    my @sids;
    for 1..3 -> $i {
        my $c = mkclient(%rtB);
        $c.start;
        $c.eval("my \$k = {$i}", :config(%()));
        @sids.push($c.lease-id);
        $c.detach;
        sleep 0.25;   # 拉开 idle-since，确定淘汰顺序
    }
    is @sids.unique.elems, 3, 'B 三个串行客户端各拿独立租约';
    sleep 1.6;        # 等至少一轮 reap（1s 周期）

    my %stB = Rakuish::Backend::query-stats(%rtB);
    ok %stB<ok>, 'B query-stats ok';
    my @idle = %stB<leases>.grep({ !.<busy> }).map(*<session>);
    is @idle.elems, 2, 'B max-sticky=2：淘汰后只剩 2 个空闲租约';
    ok @idle.first(* eq @sids[1]).defined && @idle.first(* eq @sids[2]).defined,
        'B 保留最新的两个租约';
    ok !@idle.first(* eq @sids[0]).defined, 'B 最老的空闲租约被淘汰';

    # 幸存的最新租约可粘性重连并保留状态
    my $b1 = mkclient(%rtB, :session(@sids[2]));
    $b1.start;
    is $b1.lease-id, @sids[2], 'B 幸存租约可粘性重连';
    is $b1.eval('$k + 1', :config(%()))<text>, 'Out[2] = 4', 'B 幸存租约状态保留';

    # 同一 session id 忙时被第二个客户端抢占：后者回退本地引擎，不影响前者
    my $b2 = mkclient(%rtB, :session(@sids[2]));
    $b2.start;
    ok $b2.alive, 'B 忙租约冲突时第二个客户端仍可用（回退本地）';
    is $b2.lease-id, '', 'B 忙租约冲突时第二个客户端不走后端租约';
    is $b2.eval('my $loc = 5', :config(%()))<text>, 'Out[1] = 5', 'B 回退客户端在本地引擎求值';
    $b2.shutdown;
    ok $b1.alive, 'B 原租约持有者仍存活';
    is $b1.eval('$k + 1', :config(%()))<text>, 'Out[3] = 4', 'B 原租约状态未被抢占破坏';

    # 被淘汰/未知的旧 id 重连：拿到新租约，不复活旧引擎
    my $b3 = mkclient(%rtB, :session(@sids[0]));
    $b3.start;
    like $b3.lease-id, /^ 's-' /, 'B 被淘汰 id 重连走后端';
    isnt $b3.lease-id, @sids[0], 'B 被淘汰 id 重连拿新租约';
    ok $b3.eval('$k + 1', :config(%()))<err>.chars > 0, 'B 被淘汰 id 旧状态不可恢复';
    $b3.shutdown;
    $b1.detach;

    # 未知 session id 的 release 幂等：返回 released，不报错
    my $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port((%rtB<port>).Int));
    $sock.print(to-json(%(op => 'release', token => (%rtB<token> // '').Str,
        session => 's-unknown-xyz'), :!pretty) ~ "\n");
    my Str $line = Rakuish::Backend::read-line-timeout($sock, 3);
    my $rj = $line.chars ?? (try { from-json($line) }) !! Nil;
    ok $rj ~~ Hash, 'B 未知 id release 返回 JSON';
    is ($rj<event> // ''), 'released', 'B 未知 id release 返回 event=released';
    is ($rj<session> // ''), 's-unknown-xyz', 'B released 回显会话 id';
    try { $sock.close };

    # 无下行连接的 lease 请求：明确报 stream-required（不挂死）
    my $sock2 = IO::Socket::INET.new(:host<127.0.0.1>, :port((%rtB<port>).Int));
    $sock2.print(to-json(%(op => 'lease', token => (%rtB<token> // '').Str,
        cwd => $*CWD.Str), :!pretty) ~ "\n");
    my Str $line2 = Rakuish::Backend::read-line-timeout($sock2, 5);
    my $rj2 = $line2.chars ?? (try { from-json($line2) }) !! Nil;
    is ($rj2<event> // ''), 'error', 'B 无 stream 的 lease 返回 error';
    is ($rj2<error> // ''), 'stream-required', 'B 无 stream 的 lease error=stream-required';
    try { $sock2.close };
}

# ── C. session-ttl=0：粘性关闭，断开即销毁 ───────────────────────────────
{
    my %rtC = %rt<C>;
    is (%rtC<session_ttl> // -1).Int, 0, 'C runtime session_ttl=0';
    my $c1 = mkclient(%rtC);
    $c1.start;
    $c1.eval('my $z = 9', :config(%()));
    my Str $sC = $c1.lease-id;
    $c1.detach;
    sleep 0.6;
    is (lease-of(%rtC, $sC)<session> // ''), '', 'C ttl=0：detach 后租约立即销毁（不依赖 reap）';
    my $c2 = mkclient(%rtC, :session($sC));
    $c2.start;
    like $c2.lease-id, /^ 's-' /, 'C ttl=0：带旧 id 重连仍走后端';
    isnt $c2.lease-id, $sC, 'C ttl=0：旧 id 不复活，拿新租约';
    ok $c2.eval('$z', :config(%()))<err>.chars > 0, 'C ttl=0：状态不保留';
    $c2.shutdown;
}

# ── D. max-sticky=0：粘性关闭 ────────────────────────────────────────────
{
    my %rtD = %rt<D>;
    is (%rtD<max_sticky> // -1).Int, 0, 'D runtime max_sticky=0';
    my %stD = Rakuish::Backend::query-stats(%rtD);
    is (%stD<max_sticky> // -1).Int, 0, 'D query-stats 报告 max_sticky=0';
    my $d1 = mkclient(%rtD);
    $d1.start;
    $d1.eval('my $w = 11', :config(%()));
    my Str $sD = $d1.lease-id;
    $d1.detach;
    sleep 0.6;
    is (lease-of(%rtD, $sD)<session> // ''), '', 'D max-sticky=0：detach 后租约立即销毁';
    my $d2 = mkclient(%rtD, :session($sD));
    $d2.start;
    isnt $d2.lease-id, $sD, 'D max-sticky=0：旧 id 重连拿新租约';
    ok $d2.eval('$w', :config(%()))<err>.chars > 0, 'D max-sticky=0：状态不保留';
    $d2.shutdown;
}

done-testing;
