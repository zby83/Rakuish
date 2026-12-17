use Test;
use lib 'lib';
use JSON::Fast;
use Rakuish::Result;
use Rakuish::REPL::Session;
use Rakuish::Snapshot;

# t/131-snapshot-contract.t —— 快照契约显式化 + 检查点（1.37.0 / ADR-0093）
# 覆盖：schema-id / contract / 底稿 schema / lost-reasons / thaw-pending 清理 /
#       snapshot 命令展示契约 / checkpoint 回执与 --script 导出。

my IO::Path $dir = $*TMPDIR.add("rakuish-snapcontract-{$*PID}");
$dir.mkdir unless $dir.e;
my IO::Path $snap = $dir.add('session.json');
my IO::Path $script = $dir.add('session-export.raku');
my Str $old-snap = (%*ENV<RAKUISH_SNAPSHOT> // '').Str;
my Str $old-no = (%*ENV<RAKUISH_NO_SNAPSHOT> // '').Str;

END {
    for $snap, $dir.add('session.json.jsonl'), $dir.add('session.json.bak'), $script -> $f {
        $f.unlink if $f.e;
    }
    try { $dir.rmdir if $dir.d && !$dir.dir.elems };
    %*ENV<RAKUISH_SNAPSHOT> = $old-snap if $old-snap.chars;
    %*ENV<RAKUISH_NO_SNAPSHOT> = $old-no;
}

# ── 1. 契约 ───────────────────────────────────────────────────────────────
is Rakuish::Snapshot::schema-id, 'rakuish-snapshot/3', 'schema-id 固定';
my %c = Rakuish::Snapshot::contract();
is %c<schema>, 'rakuish-snapshot/3', 'contract 带 schema';
is %c<version>, 3, 'contract 带版本 3';
is-deeply (%c<value-types> // []).List,
    <Nil Bool Int Num Rat Str DateTime Date IO::Path Version Array List Hash>.List,
    'contract 列出纯值白名单';
like (%c<degraded> // ''), /'Any'/, 'contract 说明降级为 Any';
like (%c{'side-effects'} // ''), /'不自动重放'/, 'contract 说明不重放副作用格';

my %cap = Rakuish::Snapshot::capture(%( '$a' => 1 ), ());
is %cap<schema>, 'rakuish-snapshot/3', 'capture 底稿带 schema';
is %cap{'snapshot-version'}, 3, 'capture 底稿仍带 snapshot-version 3';

# ── 2. 恢复回执：lost-reasons + thaw-pending 清理 ─────────────────────────
{
    Rakuish::Snapshot::unregister('SnapThingX');
    my %snap = %(
        'snapshot-version' => 3,
        schema => 'rakuish-snapshot/3',
        decls  => [],
        state  => %(
            '$ok' => %( kind => 'data', raku => '', type => 'Int',
                        data => %( v => 7 ), reason => '' ),
            '$fn' => %( kind => 'invalid', raku => '', type => 'Block',
                        reason => 'closure（代码对象无法反序列化）' ),
            '$p'  => %( kind => 'invalid', raku => '', type => 'Proc::Async',
                        reason => 'resource（连接/句柄/进程/锁，重建出来的是新对象）' ),
            '$f'  => %( kind => 'frozen', raku => '', type => 'SnapThingX',
                        data => '{"n":5}', reason => '' ),
        ),
    );
    my $sess = Rakuish::REPL::Session.new(:snapshot-prune(False));
    my %r = $sess.restore-snapshot(%snap);
    is %r<vars>, 1, '仅纯值变量恢复';
    is %r<failed>.List.sort, ('$f', '$fn', '$p'), '失败名单包含闭包/资源/待 thaw';
    ok %r<lost-reasons> ~~ Hash, '回执带 lost-reasons';
    like (%r<lost-reasons><$fn> // ''), /'closure'/, '闭包原因可读';
    like (%r<lost-reasons><$p>  // ''), /'resource'/, '资源原因可读';
    like (%r<lost-reasons><$f>  // ''), /'SnapThingX'/, '待 thaw 原因含类型名';
    is (%r<lost-reasons><$ok> // 'x'), 'x', '恢复成功的变量不进 lost-reasons';

    # 注册 thaw 后补救：failed 与 lost-reasons 都要清掉它
    Rakuish::Snapshot::register('SnapThingX',
        freeze => -> $v { %( n => $v ) },
        thaw   => -> %d { %d<n> },
    );
    is $sess.thaw-pending, 1, '注册 thaw 后 thaw-pending 救回 1 个';
    my %r2 = $sess.restored();
    is %r2<failed>.List.sort, ('$fn', '$p'), '救回后 failed 移除 $f';
    nok (%r2<lost-reasons>{'$f'}:exists), '救回后 lost-reasons 移除 $f';
    ok (%r2<lost-reasons>{'$fn'}:exists), '未救回的仍在 lost-reasons';
    Rakuish::Snapshot::unregister('SnapThingX');
}

# ── 3. snapshot 命令展示契约 ──────────────────────────────────────────────
{
    %*ENV<RAKUISH_SNAPSHOT> = $snap.Str;
    %*ENV<RAKUISH_NO_SNAPSHOT> = '';
    my $s = Rakuish::REPL::Session.new(:snapshot-prune(False));
    $s.eval-line('my $a = 1');
    my $out = $s.eval-line('snapshot');
    ok $out.ok, 'snapshot 命令成功';
    like $out.out, /'rakuish-snapshot/3'/, 'snapshot 输出 schema';
    like $out.out, /'可恢复类型'/, 'snapshot 输出白名单摘要';
    like $out.out, /'不恢复'/, 'snapshot 输出不恢复项';
}

# ── 4. checkpoint：立即折叠 + 回执 + 可选脚本导出 ─────────────────────────
{
    %*ENV<RAKUISH_SNAPSHOT> = $snap.Str;
    %*ENV<RAKUISH_NO_SNAPSHOT> = '';
    $snap.unlink if $snap.e;
    $script.unlink if $script.e;
    my $s = Rakuish::REPL::Session.new(:snapshot-prune(False));
    $s.eval-line('my $a = 1');
    $s.eval-line('$a + 1');
    $s.eval-line('sub twice($n) { $n * 2 }');

    my $h = $s.eval-line('checkpoint --help');
    ok $h.ok && $h.out.contains('--script'), 'checkpoint --help 用法';

    my $r = $s.eval-line('checkpoint --script ' ~ $script.Str);
    ok $r.ok, 'checkpoint --script 成功';
    is $r.op, 'checkpoint', 'op=checkpoint';
    like $r.out, /'rakuish-snapshot/3'/, '回执带 schema';
    like $r.out, /'快照'/, '回执含快照路径';
    like $r.out, /'脚本'/, '回执含脚本路径';
    ok $snap.e, 'checkpoint 立即写出快照底稿';
    my %loaded = from-json($snap.slurp);
    is %loaded<schema>, 'rakuish-snapshot/3', '快照底稿带 schema 字段';
    is (%loaded<decls> // []).elems, 1, '快照声明已折叠（含 sub 声明格）';
    my %state = (%loaded<state> // %{}).Hash;
    is %state{'$a'}<kind>, 'data', '纯值变量写入快照';

    ok $script.e, 'checkpoint --script 导出脚本';
    my Str $txt = $script.slurp;
    like $txt, /'my $a = 1'/, '脚本含变量声明输入';
    like $txt, /'$a + 1'/, '脚本含表达式输入';
    like $txt, /'sub twice'/, '脚本含声明输入';
    like $txt, /'no worries'/, '脚本带 sink 噪音压制的 prelude';

    my $j = $s.eval-line('checkpoint --json');
    ok $j.ok, 'checkpoint --json 成功';
    my %receipt = from-json($j.out);
    is %receipt<schema>, 'rakuish-snapshot/3', 'JSON 回执带 schema';
    ok (%receipt<decls> // 0) > 0, 'JSON 回执含 decls 计数';
    ok (%receipt<vars> // 0) >= 1, 'JSON 回执含 vars 计数';
    ok %receipt<snapshot>.Str.contains('session.json'), 'JSON 回执含 snapshot 路径';
}

# ── 5. 快照关闭时 checkpoint 明确拒绝 ─────────────────────────────────────
{
    my $s = Rakuish::REPL::Session.new(:minimal(True), :snapshot-prune(False));
    my $r = $s.eval-line('checkpoint');
    nok $r.ok, '快照关闭时 checkpoint 失败';
    like $r.err, /'快照已关闭'/, '错误说明快照关闭';
}

done-testing;
