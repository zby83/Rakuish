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
