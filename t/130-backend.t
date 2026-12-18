use Test;
use lib 'lib';
use lib 't/lib';
use JSON::Fast;
use Rakuish::Eval;
use Rakuish::Backend;

# t/130-backend.t —— 常驻后端引擎池（1.37.0 / ADR-0093）
# 覆盖：broker 启动与租约 / 并发隔离 / 粘性重连 / 显式释放 / 坏 token 回退本地。

my IO::Path $rt = $*TMPDIR.add("rakuish-backend-t-{$*PID}.json");
$rt.unlink if $rt.e;
%*ENV<RAKUISH_BACKEND_RUNTIME> = $rt.Str;
%*ENV<RAKUISH_NO_SNAPSHOT> = '1';
%*ENV<RT> = $rt.Str;

my $proc = Proc::Async.new($*EXECUTABLE.Str, '-Ilib', '-e',
    'use Rakuish::Backend; run-server((%*ENV<RT>, "--pool", "2", "--session-ttl", "30"))',
    :w, :r, :e);
my $srv-out = Channel.new;
my $srv-err = Channel.new;
$proc.stdout.lines.tap(-> $l { try { $srv-out.send($l) } }, done => { try { $srv-out.close } });
$proc.stderr.lines.tap(-> $l { try { $srv-err.send($l) } }, done => { try { $srv-err.close } });
$proc.start;

END {
    try { $proc.kill };
    $rt.unlink if $rt.e;
}

my %rth;
my $deadline = now + 25;
loop {
    sleep 0.15;
    %rth = Rakuish::Backend::read-runtime();
    last if %rth.elems && Rakuish::Backend::ping-runtime(%rth);
    last if now >= $deadline;
}
ok %rth.elems > 0 && (%rth<port> // 0).Int > 0, 'broker 启动并写出 runtime 文件';
ok Rakuish::Backend::ping-runtime(%rth), 'broker 响应 ping';

# ── 结构化池统计（stats op / query-stats / CLI backend stats --json）────────
# 等待至少 1 个预热点 worker ready，避免后续测试被启动竞态干扰
my %st0;
my $st-deadline = now + 15;
loop {
    %st0 = Rakuish::Backend::query-stats(%rth);
    last if %st0<ok> && (%st0<ready> // 0) >= 1;
    last if now >= $st-deadline;
    sleep 0.1;
}
ok %st0<ok>, 'query-stats ok';
is %st0<event>, 'stats', 'query-stats event=stats';
is %st0<pid>, %rth<pid>, 'query-stats pid = runtime pid';
ok %st0<uptime_s> >= 0, 'query-stats uptime_s >= 0';
is %st0<pool>, 2, 'query-stats pool=2';
is %st0<session_ttl>, 30, 'query-stats session_ttl=30';
is %st0<max_sticky>, 16, 'query-stats max_sticky=16';
ok %st0<sessions> ~~ List, 'query-stats sessions 为列表';
ok %st0<leases> ~~ List, 'query-stats leases 为列表';
ok %st0<ready> >= 0 && %st0<idle> >= 0 && %st0<busy> >= 0, 'query-stats 计数器为数值';
ok (%st0<backend_version> // 0) == 1, 'query-stats backend_version=1';
ok (%st0<raku_version> // '').chars > 0, 'query-stats 带 raku_version';
{
    my $p = run $*EXECUTABLE, '-Ilib', 'bin/rakuish', 'backend', 'stats', '--json', :out, :err;
    my Str $cout = $p.out.slurp(:close); $p.err.slurp(:close);
    is $p.exitcode, 0, 'CLI backend stats --json exit 0';
    my $cj = try { from-json($cout) };
    ok $cj ~~ Hash, 'CLI backend stats --json 输出 JSON';
    is $cj<schema>, 'rakuish-backend-stats', 'CLI backend stats schema';
    is $cj<schema_version>, 1, 'CLI backend stats schema_version=1';
    is $cj<tool><name>, 'Rakuish', 'CLI backend stats tool.name';
    ok $cj<ok>, 'CLI backend stats ok=true';
    is $cj<kind>, 'stats', 'CLI backend stats kind=stats';
    is $cj<pid>, %rth<pid>, 'CLI backend stats pid';
    is $cj<pool>, 2, 'CLI backend stats pool=2';
    ok $cj<leases> ~~ List, 'CLI backend stats leases 列表';
}
{
    my $p = run $*EXECUTABLE, '-Ilib', 'bin/rakuish', 'backend', 'stats', :out, :err;
    my Str $cout = $p.out.slurp(:close); $p.err.slurp(:close);
    is $p.exitcode, 0, 'CLI backend stats 文本 exit 0';
    ok $cout.contains('rakuish backend stats: running'), 'CLI backend stats 文本含 running';
}
{
    my $p = run $*EXECUTABLE, '-Ilib', 'bin/rakuish', 'backend', 'stats', '--json', '--bogus', :out, :err;
    my Str $cout = $p.out.slurp(:close); $p.err.slurp(:close);
    is $p.exitcode, 2, 'CLI backend stats 未知参数 exit 2';
    my $cj = try { from-json($cout) };
    ok $cj ~~ Hash && !$cj<ok> && $cj<kind> eq 'error', 'CLI backend stats 未知参数 JSON';
}
{
    my Str $empty-rt = $*TMPDIR.add("rakuish-backend-empty-{$*PID}.json").Str;
    my %env = %*ENV;
    %env<RAKUISH_BACKEND_RUNTIME> = $empty-rt;
    my $p = run $*EXECUTABLE, '-Ilib', 'bin/rakuish', 'backend', 'stats', '--json', :out, :err, :env(%env);
    my Str $cout = $p.out.slurp(:close); $p.err.slurp(:close);
    is $p.exitcode, 1, 'CLI backend stats 无 daemon exit 1';
    my $cj = try { from-json($cout) };
    ok $cj ~~ Hash && !$cj<ok>, 'CLI backend stats 无 daemon ok=false';
    is $cj<error>, 'no_runtime', 'CLI backend stats 无 daemon error=no_runtime';
}

sub mkclient(Str :$session = '', Str :$token = '') {
    Rakuish::Eval::Client.new(:lib('lib'.IO),
        backend => True, backend-host => '127.0.0.1',
        backend-port => (%rth<port>).Int,
        backend-token => ($token.chars ?? $token !! (%rth<token> // '').Str),
        backend-session => $session);
}

# ── 租约 / eval / 粘性重连 ────────────────────────────────────────────────
my $c1 = mkclient();
$c1.start;
ok $c1.alive, 'c1 连接后端并 alive';
ok $c1.ready, 'c1 ready';
like $c1.lease-id, /^ 's-' /, 'ready 帧带 backend-session（租约 id）';
is $c1.eval('1 + 1', :config(%()))<text>, 'Out[1] = 2', '后端引擎求值 1+1';
is $c1.eval('my $x = 41', :config(%()))<text>, 'Out[2] = 41', '后端引擎保存会话状态';
my Str $sid = $c1.lease-id;
{
    my %st1 = Rakuish::Backend::query-stats(%rth);
    ok %st1<ok>, 'query-stats c1 连接期间 ok';
    ok %st1<busy> >= 1, 'query-stats c1 连接期间 busy>=1';
    ok %st1<leases>.first({ (.<session> // '') eq $sid && .<busy> }).defined,
        'query-stats 列出 c1 的 busy lease';
}
$c1.detach;
sleep 0.5;

my $c2 = mkclient(:session($sid));
$c2.start;
is $c2.lease-id, $sid, '带 session id 重连接回同一租约';
is $c2.eval('$x + 1', :config(%()))<text>, 'Out[3] = 42', '粘性重连保留原引擎状态（零重放）';
$c2.shutdown;
sleep 0.5;

# 显式释放后旧 session id 不再可重连
my $c3 = mkclient(:session($sid));
$c3.start;
isnt $c3.lease-id, $sid, 'shutdown 释放后旧 session id 拿到新租约';
my Str $sid3 = $c3.lease-id;
$c3.shutdown;

# ── 并发 4 个独立租约 ─────────────────────────────────────────────────────
my $res = Channel.new;
my @th;
for 1..4 -> $i {
    @th.push(Thread.start({
        my $c = mkclient();
        my $ok = True;
        try {
            $c.start;
            my $a = $c.eval("my \$v = {$i} * 10", :config(%()))<text>;
            my $b = $c.eval('$v + 1', :config(%()))<text>;
            my $k = $c.lease-id;
            $c.shutdown;
            $res.send(%( i => $i, a => $a, b => $b, id => $k, ok => True ));
        }
        CATCH { default { $res.send(%( i => $i, ok => False, err => .message )) } }
    }));
}
$_ .finish for @th;
$res.close;
my @rows = $res.list;
is @rows.grep({ .<ok> }).elems, 4, '4 个并发租约全部成功';
for @rows -> %r {
    my Int $i = %r<i>.Int;
    is %r<a>, "Out[1] = {$i * 10}", "租约 {$i} 独立求值（Out[1]）";
    is %r<b>, "Out[2] = {$i * 10 + 1}", "租约 {$i} 独立状态（Out[2]）";
}
is @rows.map(*<id>).unique.elems, 4, '并发租约 id 互不相同（不共享引擎）';
ok $sid3 ne '' && $sid3 ne $sid, '释放后的新租约 id 也不同于旧租约';

# ── 并发 2 客户端：结构化 stats 同时看到 2 个 busy lease ───────────────────
{
    my $p1 = mkclient();
    my $p2 = mkclient();
    $p1.start;
    $p2.start;
    ok $p1.ready && $p2.ready, '并发 2 客户端 ready';
    my %stc = Rakuish::Backend::query-stats(%rth);
    ok %stc<ok>, '并发期间 query-stats ok';
    ok %stc<busy> >= 2, '并发期间 query-stats busy>=2';
    ok @(%stc<leases>).elems >= 2, '并发期间 query-stats leases>=2';
    ok %stc<leases>.first({ (.<session> // '') eq $p1.lease-id && .<busy> }).defined,
        '并发 stats 含 p1 busy lease';
    ok %stc<leases>.first({ (.<session> // '') eq $p2.lease-id && .<busy> }).defined,
        '并发 stats 含 p2 busy lease';
    is $p1.eval('6 * 7', :config(%()))<text>, 'Out[1] = 42', '并发 p1 eval 42';
    is $p2.eval('20 + 22', :config(%()))<text>, 'Out[1] = 42', '并发 p2 eval 42';
    $p1.shutdown;
    $p2.shutdown;
    sleep 0.3;
}

# ── 坏 token：回退本地引擎（不把 REPL 打挂）────────────────────────────────
my $c-local = mkclient(:token('definitely-wrong-token'));
$c-local.start;
ok $c-local.alive, '坏 token 时回退本地引擎且 alive';
is $c-local.lease-id, '', '回退本地引擎不占后端租约';
like $c-local.eval('2 + 3', :config(%()))<text>, /'5'/, '回退本地引擎可正常求值';
$c-local.shutdown;

# ── 收尾 ─────────────────────────────────────────────────────────────────
try { $proc.kill };
sleep 0.5;
$rt.unlink if $rt.e;
done-testing;
