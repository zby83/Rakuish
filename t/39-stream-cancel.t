use Test;

# 39-stream-cancel.t —— Agent 协议 v2 的流式与取消（0.79.0 / ADR-0017）
#
# 五条主线：
#   1. 兼容：不带 stream 的请求，输出与 0.78 逐字节相同（不许多出 event 帧）；
#   2. 分帧：stream 请求 = start → chunk* → end；end 就是 v1 那一行；
#   3. 诚实：op 不支持 / 没有 emit 通道时**不发半套帧**，streamed 不出现；
#   4. 取消：exec 能真停（回到 137），不可中断的 op 明确 409 而不是假装成功；
#   5. 传输层：run-jsonl 保持顺序、TCP 上帧不撕开。

use JSON::Fast;
use Rakuish::Sandbox;
use Rakuish::Agent;
use Rakuish::Agent::Server;

my $dir = $*CWD.add('tmp').add('stream-cancel-test');
$dir.mkdir unless $dir.e;
$dir.add('a.txt').spurt('hello 中文');

my Str $RAKU = $*EXECUTABLE.Str;

# 0.79.2：测试要跑 exec，显式进入「不安全 profile」；Sandbox 本身默认
# allow-code-exec=False。调用方可 :!allow-code-exec 覆盖来测拒绝路径。
sub sbx(*%o) { Rakuish::Sandbox.new(:root($dir), :token('TOKEN'),
                                   :allow-code-exec, |%o) }
sub j(%req) { to-json({ token => 'TOKEN', |%req }, :!pretty) }

# ── 1. 非流式：一个字节都不变 ────────────────────────────────────────
{
    my $s = sbx(:allow-exec, :allowlist($RAKU));
    my $a = Rakuish::Agent.new(:sandbox($s));
    my $raw = $a.handle-line(j({ id => 1, op => 'exec',
                                 argv => [$RAKU, '-e', 'print "hi"'] }));
    my %r = from-json($raw);
    ok %r<ok>, '普通 exec 成功';
    is %r<out>, 'hi', '普通 exec 输出不变';
    nok %r<event>:exists, '非流式响应没有 event 键';
    nok %r<streamed>:exists, '非流式响应没有 streamed 键';
    nok %r<chunks>:exists, '非流式响应没有 chunks 键';
    ok %r<display><content>.defined, '既有 display 字段仍在';
}

# ── 2. 流式分帧：start → chunk* → end ────────────────────────────────
my @frames;
my %end;
{
    my $s = sbx(:allow-exec, :allowlist($RAKU));
    my $a = Rakuish::Agent.new(:sandbox($s));
    my $end-raw = $a.handle-line(
        j({ id => 2, op => 'exec', stream => True,
            argv => [$RAKU, '-e',
                     'print "A"; sleep 0.05; print "B"; $*ERR.print("E"); sleep 0.05'] }),
        :emit(-> %f { @frames.push(%f) }));
    %end = from-json($end-raw);
}
ok @frames.elems >= 3, '流式至少 start + chunk + end 三段';
is @frames[0]<event>, 'start', '第一帧是 start';
is @frames[0]<op>, 'exec', 'start 帧带 op';
is @frames[0]<id>, 2, 'start 帧带 id';

my @chunks = @frames.grep({ .<event> eq 'chunk' });
ok @chunks.elems >= 2, '至少两个 chunk';
ok @chunks.grep({ .<id> == 2 }).elems == @chunks.elems, 'chunk 帧 id 一致';
is @chunks.map(*<seq>).List.List, (0 .. @chunks.end).List, 'seq 从 0 递增无重号';
ok @chunks.grep({ .<fd> eq 'stdout' || .<fd> eq 'stderr' }).elems == @chunks.elems, 'fd 只有 stdout/stderr';
is @chunks.grep({ .<fd> eq 'stdout' }).map(*<data>).join, 'AB', 'stdout 拼接还原';
is @chunks.grep({ .<fd> eq 'stderr' }).map(*<data>).join, 'E', 'stderr 分路可辨';

nok %end<event>:exists, 'end 帧没有 event 键（它就是一个正常响应）';
ok %end<ok>, 'end 帧 ok';
is %end<out>, 'AB', 'end 帧仍带完整 out（老客户端只看这一行也能用）';
ok %end<streamed>, 'end 帧标记 streamed';
is %end<chunks>, @chunks.elems, 'end 帧的 chunks 数与实发一致';
ok %end<display><content>.defined, 'end 帧仍带 display';

# ── 3. 不支持的 op：不发半套帧 ───────────────────────────────────────
{
    my $s = sbx();
    my $a = Rakuish::Agent.new(:sandbox($s));
    my @f;
    my %r = from-json($a.handle-line(
        j({ id => 3, op => 'read_file', path => 'a.txt', stream => True }),
        :emit(-> %f { @f.push(%f) })));
    is @f.elems, 0, 'read_file 不带 stream 能力，不发任何帧';
    nok %r<streamed>:exists, 'streamed 不出现（没流就说没流）';
    is %r<value>, 'hello 中文', '结果照旧正确';
}

# 没有 emit 通道（直接同步调用 handle-line）时同样退回单帧
{
    my $s = sbx(:allow-exec, :allowlist($RAKU));
    my $a = Rakuish::Agent.new(:sandbox($s));
    my %r = from-json($a.handle-line(
        j({ id => 4, op => 'exec', stream => True,
            argv => [$RAKU, '-e', 'print "x"'] })));
    ok %r<ok>, '无 emit 通道时仍能执行';
    nok %r<streamed>:exists, '无 emit 通道时不谎报 streamed';
}

# ── 4. 流式超限：停止发块，但如实标 truncated ────────────────────────
{
    my $s = sbx(:allow-exec, :allowlist($RAKU), :max-output(8));
    my $a = Rakuish::Agent.new(:sandbox($s));
    my @f;
    my %r = from-json($a.handle-line(
        j({ id => 5, op => 'exec', stream => True,
            argv => [$RAKU, '-e', 'print "0123456789ABCDEFGHIJ"'] }),
        :emit(-> %f { @f.push(%f) })));
    my Str $sent = @f.grep({ .<event> eq 'chunk' }).map(*<data>).join;
    ok $sent.encode('utf-8').elems <= 8, '实际发出的块不超过 max-output';
    ok %r<truncated>, 'end 帧标记 truncated';
    ok %r<streamed>, '仍然算流式（发过 start）';
}

# ── 5. cancel：三条边界 ──────────────────────────────────────────────
{
    my $s = sbx();
    my $a = Rakuish::Agent.new(:sandbox($s));
    my %c = from-json($a.handle-line(j({ id => 6, op => 'cancel', target => 999 })));
    is %c<code>, 409, '取消不存在的请求回 409';
    nok %c<cancelled>, 'cancelled=false';
    is %c<target>, 999, '回带 target 便于对账';
    ok $s.entries.grep({ .<stage> eq 'cancel' }).elems >= 1, '取消进审计 stage=cancel';
}

# 不可中断的 op：在跑的时候 cancel 必须是 409，而不是假装成功
{
    class SlowTable { method limit($n) { 42 } }
    class SlowEngine { method query($sql, *@p) { sleep 0.6; SlowTable.new } }
    my $s = sbx(:allow-sql);
    my $a = Rakuish::Agent.new(:sandbox($s), :engine(SlowEngine.new));
    my $job = start {
        $a.handle-line(j({ id => 10, op => 'sql_query', sql => 'select 1', params => [] }))
    };
    sleep 0.15;
    my %c = from-json($a.handle-line(j({ id => 11, op => 'cancel', target => 10 })));
    is %c<code>, 409, 'sql_query 不可中断 → 409';
    nok %c<cancelled>, 'cancelled=false';
    like %c<err>, /'不可中断'/, '说明为什么不能取消';
    ok from-json($job.result)<ok>, '原请求不受影响，照常返回';
}

# exec：真停
{
    my $s = sbx(:allow-exec, :allowlist($RAKU),
                :request-timeout-ms(20_000), :timeout-ms(20_000));
    my $a = Rakuish::Agent.new(:sandbox($s));
    my @f;
    my Instant $t0 = now;
    my $job = start {
        $a.handle-line(
            j({ id => 20, op => 'exec', stream => True,
                argv => [$RAKU, '-e', 'print "started"; sleep 5'] }),
            :emit(-> %f { @f.push(%f) }));
    };
    # 等到真出块再取消：spawn 之前取消走的是 deferred 路径，那是另一条契约。
    my Int $waited = 0;
    while @f.grep({ .<event> eq 'chunk' }).elems == 0 && $waited < 100 {
        sleep 0.05;
        $waited++;
    }
    ok @f.grep({ .<event> eq 'chunk' }).elems >= 1, '取消前已经收到输出块';

    my %c = from-json($a.handle-line(j({ id => 21, op => 'cancel', target => 20 })));
    ok %c<cancelled>, 'exec 取消成功';
    is %c<code>, 0, '取消请求本身成功';

    my %e = from-json($job.result);
    nok %e<ok>, '被取消的请求不算成功';
    ok %e<cancelled>, 'end 帧标记 cancelled';
    is %e<code>, 137, 'code=137（128+SIGKILL）与 Sys.cancel 一致';
    ok (now - $t0) < 4, "没等满 sleep 5（实测 {(now - $t0).Int}s）";
    is %e<out>, 'started', '已收到的输出仍在 out 里';

    # 取消后同一个 Agent 仍能干活
    my %after = from-json($a.handle-line(
        j({ id => 22, op => 'exec', argv => [$RAKU, '-e', 'print "ok"'] })));
    ok %after<ok>, '取消后 Agent 仍可用';
    is %after<out>, 'ok', '后续请求结果正确';
}

# ── 6. capabilities 声明能力（客户端先问再发）─────────────────────────
{
    my $s = sbx(:allow-exec, :allowlist($RAKU));
    my $a = Rakuish::Agent.new(:sandbox($s));
    my %cap = from-json($a.handle-line(j({ id => 30, op => 'capabilities' })));
    is %cap<value><protocol>, 2, '协议版本 2';
    ok %cap<value><stream_ops>.first({ $_ eq 'exec' }).defined, 'stream_ops 含 exec';
    ok %cap<value><ops>.first({ $_ eq 'cancel' }).defined, 'ops 含 cancel';
    ok %cap<value><cancel>, 'cancel 开关为真';
}

# ── 7. run-jsonl：顺序不变 ───────────────────────────────────────────
{
    my $s = sbx();
    my $srv = Rakuish::Agent::Server.new(:sandbox($s), :session-id('pipe'));
    my $in-file  = $dir.add('in.jsonl');
    my $out-file = $dir.add('out.jsonl');
    $in-file.spurt(
        [1, 2, 3].map(-> $i { j(%(id => $i, op => 'read_file', path => 'a.txt')) }).join("\n") ~ "\n");
    my $fi = $in-file.open;
    my $fo = $out-file.open(:w);
    my $n = $srv.run-jsonl($fi, $fo);
    $fi.close;
    $fo.close;
    is $n, 3, '处理 3 条';
    my @out = $out-file.slurp.lines;
    is @out.elems, 3, '输出 3 行（没有多余帧）';
    is @out.map({ from-json($_).<id> }).List.List, (1, 2, 3).List, '顺序与请求一致';
}

# ── 8. TCP：帧不撕开、end 是最后一行 ─────────────────────────────────
{
    my $s = sbx(:allow-exec, :allowlist($RAKU));
    my $srv = Rakuish::Agent::Server.new(:sandbox($s), :session-id('tcp-stream'));
    my $ready = Promise.new;
    my $task = start {
        $srv.serve-once(:port(0), :idle-timeout-ms(4000),
                        :on-ready(-> $p { $ready.keep($p) }));
    };
    await Promise.anyof($ready, Promise.in(5));
    if $ready.status !~~ Kept {
        skip 'TCP 未在 5s 内就绪（平台限制）', 6;
    }
    else {
        my $port = $ready.result;
        my $c = IO::Socket::INET.new(:host<127.0.0.1>, :port($port));
        ok $c.defined, '连接成功';
        my &read-line = -> {
            my $p = start { $c.get };
            await Promise.anyof($p, Promise.in(8));
            $p.status ~~ Kept ?? $p.result !! Nil;
        };
        $c.say(j({ id => 40, op => 'exec', stream => True,
                   argv => [$RAKU, '-e', 'print "L1"; sleep 0.05; print "L2"'] }));
        my @got;
        # 读到 end（没有 event 键的那一行）为止
        loop {
            my $l = read-line();
            last unless $l.defined;
            my %h = from-json($l);
            @got.push(%h);
            last unless %h<event>:exists;
        }
        ok @got.elems >= 3, 'TCP 上收到多帧';
        is @got[0]<event>, 'start', '第一帧是 start';
        nok @got[*-1]<event>:exists, '最后一帧是 end（无 event）';
        is @got[*-1]<out>, 'L1L2', 'end 帧内容完整（没有被截断）';

        # 普通请求在 TCP 上仍然只有一行
        $c.say(j({ id => 41, op => 'read_file', path => 'a.txt' }));
        my $one = read-line();
        ok $one.defined, '普通请求有响应';
        my %o = from-json($one // '{}');
        is %o<id>, 41, '普通请求只回一行';
        nok %o<event>:exists, '普通请求不带 event';

        $c.close;
        await Promise.anyof($task, Promise.in(6));
        ok $task.status ~~ Kept, 'serve-once 收尾';
    }
}

# ── 清理 ─────────────────────────────────────────────────────────────
for $dir.dir -> $f { try $f.unlink }
try { $dir.rmdir };

done-testing;
