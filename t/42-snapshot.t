#!/usr/bin/env raku
use lib 'lib';
use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Kernel;
use Rakuish::Audit;
use Rakuish::REPL::Session;
use Rakuish::Snapshot;
use Rakuish::Eval;
use Rakuish::Eval::Proxy;

# 42-snapshot.t —— 会话快照（0.84.0 / ADR-0022）
#
# 这一版的主张：**声明与白名单纯值可以跨进程边界活下来，语句不行**。
# 断言分组：
#   ① classify 的可序列化边界（纯值 / 资源 / 闭包 / 超大）；
#   ①b 单值与总量上限可配置；
#   ② capture 的结构；
#   ③ save / load 的容错（坏文件、版本不符、v1 兼容）；
#   ④ restore 的语义（声明重放、值恢复、失效列表、用户类实例不自动恢复）；
#   ⑤ 端到端：真崩溃 → 重启 → 从快照恢复 → 副作用**不**重复；
#   ⑥ 关闭开关；⑦ 总预算；⑧ 增量写 / 折叠；
#   ⑨ 自定义 freeze / thaw；⑩ 白名单数据往返 / 循环引用 / 旧记录不执行。

my IO::Path $dir = $*CWD.add('tmp');
$dir.mkdir unless $dir.e;
my IO::Path $snap = $dir.add("snap-test-{$*PID}.json");
$snap.unlink if $snap.e;
%*ENV<RAKUISH_SNAPSHOT> = $snap.Str;
%*ENV<RAKUISH_NO_SNAPSHOT> = '';

sub cleanup() {
    $snap.unlink if $snap.e;
    $snap.parent.add($snap.basename ~ '.tmp').unlink
        if $snap.parent.add($snap.basename ~ '.tmp').e;
    # 增量日志（底稿旁边的 .jsonl）也要清
    $snap.parent.add($snap.basename ~ '.jsonl').unlink
        if $snap.parent.add($snap.basename ~ '.jsonl').e;
}

# ── ① classify：可序列化边界 ────────────────────────────────────
{
    is Rakuish::Snapshot::classify(42)<kind>, 'data', 'Int 是可序列化值（数据形态）';
    is Rakuish::Snapshot::decode(Rakuish::Snapshot::classify(42)<data><v>), 42,
        'Int 编码后能还原';
    is Rakuish::Snapshot::classify('a "b"')<kind>, 'data', 'Str 是可序列化值（数据形态）';
    is Rakuish::Snapshot::classify([1, 2])<kind>, 'data', 'Array 是可序列化值（数据形态）';
    is Rakuish::Snapshot::classify(%( a => 1 ))<kind>, 'data', 'Hash 是可序列化值（数据形态）';
    is Rakuish::Snapshot::classify(Nil)<kind>, 'nil', 'Nil 是 nil';
    is Rakuish::Snapshot::classify(Any)<kind>, 'nil', '未定义值是 nil';

    # 闭包：不能反序列化
    my %fn = Rakuish::Snapshot::classify(sub { 1 });
    is %fn<kind>, 'invalid', '闭包判为 invalid';
    like %fn<reason>, /closure/, '失效原因说明是闭包';

    # 资源：能「构造出来」但语义全新，必须判死
    my $p = Proc::Async.new($*EXECUTABLE.Str, '-e', '1', :r);
    my %proc = Rakuish::Snapshot::classify($p);
    is %proc<kind>, 'invalid', 'Proc::Async 判为 invalid';
    like %proc<reason>, /resource/, '失效原因说明是资源';

    my %sup = Rakuish::Snapshot::classify(Supply.interval(0.01));
    is %sup<kind>, 'invalid', 'Supply 判为 invalid';

    # 超大值：避免每格写一个几十 MB 的 JSON
    my %big = Rakuish::Snapshot::classify(
        'x' x (Rakuish::Snapshot::DEFAULT-MAX-VALUE-CHARS + 10));
    is %big<kind>, 'invalid', '超大值判为 invalid';
    like %big<reason>, /过大/, '失效原因说明是过大';
}

# ── ①b 单值上限可配置（0.87.0）────────────────────────────────
# 上限是「手感 vs 能救回多少」的取舍，硬编码一个数字等于把我的取舍
# 当成所有人的。这里是这条设计的环境变量契约。
{
    my %*ENV = %*ENV.Hash;          # 本块内改环境，出块自动还原
    %*ENV<RAKUISH_SNAPSHOT_MAX> = '';

    is Rakuish::Snapshot::max-value-chars(),
       Rakuish::Snapshot::DEFAULT-MAX-VALUE-CHARS, '未设置时用默认上限';

    %*ENV<RAKUISH_SNAPSHOT_MAX> = '10';
    is Rakuish::Snapshot::max-value-chars(), 10, '数字直接生效';
    # 走真实路径 env → capture → classify：classify 本身是纯函数，
    # 不读环境（谁读环境谁就不该被单测依赖）。
    my %m = Rakuish::Snapshot::capture(
        %( '$ok' => 'x' x 5, '$big' => 'x' x 20 ), []);
    is %m<state>{'$ok'}<kind>,  'data',    '小于上限的值仍可存';
    is %m<state>{'$big'}<kind>, 'invalid', '大于上限的值判失效';
    like %m<state>{'$big'}<reason>, /'10'/, '失效原因带上实际上限（不是写死的 1e6）';
    is %m<invalid>.List, ('$big',), 'invalid 只列出超限的那个';

    # 0 / off 都表示不限制
    %*ENV<RAKUISH_SNAPSHOT_MAX> = '0';
    is Rakuish::Snapshot::max-value-chars(), 0, '0 = 不限制';
    %*ENV<RAKUISH_SNAPSHOT_MAX> = 'off';
    is Rakuish::Snapshot::max-value-chars(), 0, 'off = 不限制';
    my %free = Rakuish::Snapshot::capture(%( '$a' => 'x' x 5000 ), []);
    is %free<state>{'$a'}<kind>, 'data', '不限制时长值可存';

    # 写错不能变成「关掉保护」
    %*ENV<RAKUISH_SNAPSHOT_MAX> = 'abc';
    is Rakuish::Snapshot::max-value-chars(),
       Rakuish::Snapshot::DEFAULT-MAX-VALUE-CHARS, '非法值回落到默认，不是当成 0';
    %*ENV<RAKUISH_SNAPSHOT_MAX> = '-5';
    is Rakuish::Snapshot::max-value-chars(),
       Rakuish::Snapshot::DEFAULT-MAX-VALUE-CHARS, '负数同样回落';

    # capture 用 :max 覆盖（不依赖环境，方便程序内控制）
    %*ENV<RAKUISH_SNAPSHOT_MAX> = '';
    my %snap = Rakuish::Snapshot::capture(
        %( '$a' => 'x' x 50 ), [], :max(10));
    is %snap<state>{'$a'}<kind>, 'invalid', 'capture 的 :max 生效';
    is %snap<invalid>.List, ('$a',), 'invalid 列表列出该变量';
}

# ── ② capture 的结构 ───────────────────────────────────────────
{
    my %state =
        '$x'  => 7,
        '@a'  => [1, 2],
        '$fn' => sub { 1 },
    ;
    my @decls = ( %( key => 'sub:double', src => 'my sub double($n) { $n * 2 }',
                     name => 'double', 'is-type' => False ), );
    my %snap = Rakuish::Snapshot::capture(%state, @decls, :cwd('/tmp/x'), :session('local'));
    is %snap{'snapshot-version'}, 3, '快照带格式版本（3 = data 内嵌结构）';
    is %snap<cwd>, '/tmp/x', '快照记录 cwd';
    is %snap<decls>.elems, 1, '快照记录声明';
    is %snap<state>{'$x'}<kind>, 'data', '标量存数据形态';
    is Rakuish::Snapshot::decode(%snap<state>{'$x'}<data><v>), 7, '标量数据能还原';
    is %snap<state>{'$fn'}<kind>, 'invalid', '闭包在快照里标记失效';
    is %snap<invalid>.List, ('$fn',), 'invalid 列表汇总失效变量';
}

# ── ③ save / load 容错 ─────────────────────────────────────────
{
    my %snap = Rakuish::Snapshot::capture(%( '$x' => 1 ), (), :cwd('/tmp'));
    ok Rakuish::Snapshot::save(%snap, $snap), 'save 成功';
    ok $snap.e, '文件存在';
    my %back = Rakuish::Snapshot::load($snap);
    is Rakuish::Snapshot::decode(%back<state>{'$x'}<data><v>), 1, 'load 读回值';

    # 坏文件不能挡住启动
    my $bad = $dir.add("snap-bad-{$*PID}.json");
    $bad.spurt('{ not json');
    is Rakuish::Snapshot::load($bad).elems, 0, '坏 JSON 返回空 Hash（不抛）';
    $bad.unlink;

    # 版本不符：直接当没有，而不是猜字段
    my $old = $dir.add("snap-old-{$*PID}.json");
    $old.spurt(to-json(%( 'snapshot-version' => 99, state => %() ), :!pretty));
    is Rakuish::Snapshot::load($old).elems, 0, '版本不符返回空 Hash';
    $old.unlink;

    # v1 底稿（升级前留下的文件）仍要能读：升格式不该把用户会话丢掉
    my $v1 = $dir.add("snap-v1-{$*PID}.json");
    $v1.spurt(to-json(%(
        'snapshot-version' => 1,
        state => %( '$x' => %( kind => 'value', raku => '5', type => 'Int' ) ),
    ), :!pretty));
    is Rakuish::Snapshot::load($v1)<state>{'$x'}<raku>, '5', 'v1 快照仍可读';
    $v1.unlink;

    # v2 底稿里 `data` 是 JSON 字符串；v3 改成内嵌结构后仍要能读回，
    # 并在恢复成功时一次性升级成 v3（此后不再逐条 from-json）。
    my $v2 = $dir.add("snap-v2-{$*PID}.json");
    my $v2dl = $dir.add("snap-v2-{$*PID}.json.jsonl");
    $v2.unlink if $v2.e;
    $v2dl.unlink if $v2dl.e;
    $v2.spurt(to-json(%(
        'snapshot-version' => 2,
        decls => (),
        state => %(
            '$n' => %( kind => 'data', type => 'Int', data => to-json(42, :!pretty) ),
        ),
    ), :!pretty));

    my Str $prev-env = (%*ENV<RAKUISH_SNAPSHOT> // '').Str;
    %*ENV<RAKUISH_SNAPSHOT> = $v2.Str;
    my $sv = Rakuish::REPL::Session.new;
    my %rv = $sv.restore-snapshot(Rakuish::Snapshot::load($v2));
    is %rv<vars>, 1, 'v2 的字符串 data 仍能恢复';
    is $sv.eval-line('$n').value, 42, 'v2 读回的值正确';
    is from-json($v2.slurp){'snapshot-version'}, 3, '恢复 v2 后升级为 v3 底稿';
    is from-json($v2.slurp)<state>{'$n'}<data><v>, 42, '升级后 data 变成内嵌结构';
    %*ENV<RAKUISH_SNAPSHOT> = $prev-env;
    $v2.unlink if $v2.e;
    $v2dl.unlink if $v2dl.e;
}

# ── ④ restore 语义 ─────────────────────────────────────────────
{
    my $a = Rakuish::REPL::Session.new;
    $a.eval-line('class Foo { has $.a; method hi { "hi" } }');
    $a.eval-line('my $f = Foo.new(a => 42)');
    $a.eval-line('my $x = 7');
    $a.eval-line('my $fn = -> $n { $n * 2 }');
    ok $snap.e, '会话求值后写出了快照';

    my %loaded = Rakuish::Snapshot::load($snap);
    ok %loaded.elems > 0, '快照可读';

    my $b = Rakuish::REPL::Session.new;
    my %r = $b.restore-snapshot(%loaded);
    is %r<decls>, 1, '恢复了 1 条声明';
    is %r<vars>, 1, '只恢复了纯值变量 $x（用户类实例不在白名单）';
    is %r<failed>.List.sort, ('$f', '$fn'), '用户类实例与闭包都进 failed 列表';

    is $b.eval-line('say $x').out.trim, '7', '标量值恢复正确';

    # 用户类实例不再靠 EVAL `.raku` 静默重建：要跨会话请注册 freeze/thaw（组 ⑨）。
    is $b.eval-line('$f.defined').value, False, '用户类实例占位为 Any';
    is $b.eval-line('$fn.defined').value, False, '闭包是未定义值';

    # 类声明仍被重放：用户能重新构造实例，只是旧实例本身不回来。
    is $b.eval-line('Foo.new(a => 1).a').value, 1, '声明重放后仍可重新构造';
}

# ── ⑤ 端到端：崩溃 → 重启 → 恢复，且副作用不重复 ────────────────
{
    my $mark = $dir.add("snap-mark-{$*PID}.txt");
    $mark.unlink if $mark.e;

    my $c = Rakuish::Eval::Client.new(:lib($*CWD.add('lib')));
    $c.start;
    my $p = Rakuish::Eval::Proxy.new(:client($c));
    my $k = Rakuish::Kernel.new(:session($p), :audit(Rakuish::Audit.new));

    $k.execute(Request.new(:kind<source>, :payload('my $kept = "alive"')));
    $k.execute(Request.new(:kind<source>, :payload('class Box { has $.n }')));
    $k.execute(Request.new(:kind<source>, :payload('my $box = Box.new(n => 9)')));
    # 副作用格：写一次文件。恢复时**不能**重放，否则会出现两份。
    $k.execute(Request.new(:kind<source>,
        :payload("write('{$mark.Str}', 'once')")));
    is $mark.slurp, 'once', '副作用格写了一次';

    my $boom = $k.execute(Request.new(:kind<source>, :payload('exit; 1')));
    nok $boom.ok, '崩溃格失败';
    is $boom.op, 'engine-restart', 'op=engine-restart';

    my Str $text = $p.render($boom);
    like $text, /'已从快照恢复'/, '结果文本说明已从快照恢复';
    unlike $text, /'会话状态已丢失'/, '恢复成功时不再谎报「全部丢失」';
    like $text, /'无法恢复'/, '如实列出无法恢复的变量';

    is $k.execute(Request.new(:kind<source>, :payload('say $kept'))).out.trim,
       'alive', '字符串变量跨崩溃存活';
    is $k.execute(Request.new(:kind<source>, :payload('say $box.defined'))).out.trim,
       'False', '用户类实例不再自动恢复（需要 freeze/thaw）';
    is $mark.slurp, 'once', '副作用没有被重放（文件仍是一份）';

    $c.shutdown;
}

# ── ⑥ 关闭开关 ─────────────────────────────────────────────────
{
    my $off = $dir.add("snap-off-{$*PID}.json");
    $off.unlink if $off.e;
    %*ENV<RAKUISH_SNAPSHOT> = $off.Str;
    %*ENV<RAKUISH_NO_SNAPSHOT> = '1';
    my $s = Rakuish::REPL::Session.new;
    nok $s.snapshot-on, 'RAKUISH_NO_SNAPSHOT=1 关闭快照';
    $s.eval-line('my $y = 1');
    nok $off.e, '关闭后不写文件';
    %*ENV<RAKUISH_NO_SNAPSHOT> = '';
    %*ENV<RAKUISH_SNAPSHOT> = $snap.Str;
}

# ── ⑦ 整份快照总预算（审查 P1）──────────────────────────────────
{
    my %got = Rakuish::Snapshot::capture(
        # 按 key 排序遍历，'a-small' 必须先于 'z-big'：一旦超出总预算，
        # 后续变量（按排序）才会被标失效。
        %( 'a-small' => 'y', 'z-big' => ('x' x 100).Str ), (),
        :total-max(50));
    is %got<state>{'z-big'}<kind>, 'invalid', '总预算超限：大值标记 invalid';
    like %got<state>{'z-big'}<reason>, /'快照总量超限'/, '原因写明总量超限';
    is %got<state>{'a-small'}<kind>, 'data', '未超预算的小值照常保存';
    is Rakuish::Snapshot::decode(%got<state>{'a-small'}<data><v>), 'y',
        '小值序列化内容不变';

    %*ENV<RAKUISH_SNAPSHOT_TOTAL_MAX> = '12345';
    is Rakuish::Snapshot::max-total-chars(), 12345, '环境变量可覆盖总预算';
    %*ENV<RAKUISH_SNAPSHOT_TOTAL_MAX> = 'unlimited';
    is Rakuish::Snapshot::max-total-chars(), 0, 'unlimited 关闭总预算';
    %*ENV<RAKUISH_SNAPSHOT_TOTAL_MAX> = '';
    is Rakuish::Snapshot::max-total-chars(), 4_000_000, '默认总预算 4e6 字符';
}

# ── ⑧ 增量写 / 折叠（ADR-0022 §10）────────────────────
{
    my $inc = $dir.add("snap-inc-{$*PID}.json");
    my $dl  = $dir.add("snap-inc-{$*PID}.json.jsonl");
    $inc.unlink if $inc.e;
    $dl.unlink  if $dl.e;
    %*ENV<RAKUISH_SNAPSHOT> = $inc.Str;
    %*ENV<RAKUISH_SNAPSHOT_COMPACT_EVERY> = '';

    # v1 → v2 升级：恢复后立刻折成 v2 底稿，否则之后追加的增量会在
    # 下次 load 时被版本 1 的早退分支忽略。v1 的 `.raku` 值不再 EVAL，
    # 这里用 nil 记录验证升级路径本身（旧的 value 记录见组 ⑩）。
    {
        my $up = $dir.add("snap-up-{$*PID}.json");
        my $updl = $dir.add("snap-up-{$*PID}.json.jsonl");
        $up.unlink if $up.e;
        $updl.unlink if $updl.e;
        $up.spurt(to-json(%(
            'snapshot-version' => 1,
            state => %( '$u' => %( kind => 'nil', raku => 'Any', type => 'Any' ) ),
            decls => (),
        ), :!pretty));
        %*ENV<RAKUISH_SNAPSHOT> = $up.Str;
        my $su = Rakuish::REPL::Session.new;
        my %ru = $su.restore-snapshot(Rakuish::Snapshot::load($up));
        is from-json($up.slurp){'snapshot-version'}, 3, '恢复 v1 后升级为 v3 底稿';
        is %ru<vars>, 1, 'v1 的 nil 记录恢复为未定义值';
        is $su.eval-line('$u.defined').value, False, 'v1 nil 变量仍是未定义值';
        $up.unlink if $up.e;
        $updl.unlink if $updl.e;
        %*ENV<RAKUISH_SNAPSHOT> = $inc.Str;
    }

    my $s = Rakuish::REPL::Session.new;
    $s.eval-line('my $x = 1');
    ok $inc.e, '首格写完整底稿（此前没有底稿）';
    nok $dl.e, '首格不产生增量日志';

    $s.eval-line('my $y = 2');
    ok $dl.e, '后续格追加增量日志';
    nok from-json($inc.slurp)<state>{'$y'}:exists,
        '底稿没有被每格重写（$y 只在增量里）';
    is Rakuish::Snapshot::decode(
        Rakuish::Snapshot::load($inc)<state>{'$y'}<data><v>), 2,
        'load 会回放增量';

    # 没有变量改动的格不写盘（`1 + 1` 不点名任何变量）
    my Int $lines-before = $dl.slurp.lines.elems;
    $s.eval-line('1 + 1');
    is $dl.slurp.lines.elems, $lines-before, '没有状态变化的格不追加增量';

    # 显式折叠：底稿变成完整的一份，增量日志消失
    $s.save-snapshot(:force);
    nok $dl.e, '折叠后增量日志被删掉';
    is Rakuish::Snapshot::decode(
        from-json($inc.slurp)<state>{'$y'}<data><v>), 2,
        '折叠后的底稿包含全部变量';

    # 阈值触发折叠
    %*ENV<RAKUISH_SNAPSHOT_COMPACT_EVERY> = '2';
    $s.eval-line('my $z = 3');
    ok $dl.e, '未到阈值：仍有增量日志';
    $s.eval-line('my $w = 4');
    nok $dl.e, '达到阈值自动折叠';
    is Rakuish::Snapshot::decode(
        from-json($inc.slurp)<state>{'$w'}<data><v>), 4,
        '自动折叠的底稿是最新的';

    # 崩溃语义：底稿 + 增量合并后能恢复出新变量
    $s.eval-line('my $v = 5');
    my %merged = Rakuish::Snapshot::load($inc);
    is Rakuish::Snapshot::decode(
        %merged<state>{'$v'}<data><v>), 5,
        '增量里的新变量在 load 时可见';

    my $s2 = Rakuish::REPL::Session.new;
    $s2.restore-snapshot(%merged);
    is $s2.eval-line('say $v').out.trim, '5', '恢复后能直接使用增量里的变量';

    $inc.unlink if $inc.e;
    $dl.unlink  if $dl.e;
    %*ENV<RAKUISH_SNAPSHOT_COMPACT_EVERY> = '';
    %*ENV<RAKUISH_SNAPSHOT> = $snap.Str;
}

# ── ⑨ 自定义 freeze / thaw（ADR-0022 §11）──────────────────────
{
    class Frozen-Conn {
        has Str $.file = '';
        method describe { "conn:{$!file}" }
    }
    my &freeze = -> $c { %( file => $c.file ) };
    my &thaw   = -> %d { Frozen-Conn.new(file => (%d<file> // '').Str) };

    Rakuish::Snapshot::register('Frozen-Conn', :&freeze, :&thaw);
    is Rakuish::Snapshot::registered().List.grep({ $_ eq 'Frozen-Conn' }).elems, 1,
        '注册后出现在 registered 列表';

    my %c = Rakuish::Snapshot::classify(Frozen-Conn.new(file => 'a.db'));
    is %c<kind>, 'frozen', '注册类型走 freeze 分支，不再按资源/`.raku` 判';
    is %c<type>, 'Frozen-Conn', '记录类型名（thaw 按它找）';
    is from-json(%c<data>)<file>, 'a.db', 'frozen 数据是 JSON';

    # frozen 的 JSON 字符数也要算进总预算
    my %cap = Rakuish::Snapshot::capture(
        %( '$db' => Frozen-Conn.new(file => 'x' x 100) ), (), :total-max(60));
    is %cap<state>{'$db'}<kind>, 'invalid', 'frozen 数据计入快照总预算';

    my %snap-frozen = %(
        'snapshot-version' => 2,
        decls => (),
        state => %(
            '$db' => %( kind => 'frozen', type => 'Frozen-Conn',
                        data => to-json(%( file => 'a.db' )) ),
        ),
    );

    # 恢复时 thaw 已注册（例如 `use` 的模块自己注册了）→ 立即重建
    my $sf = Rakuish::REPL::Session.new;
    my %rf = $sf.restore-snapshot(%snap-frozen);
    is %rf<vars>, 1, 'frozen 变量恢复成功计数 +1';
    is %rf<failed>.List, (), '没有失败项';
    is $sf.eval-line('say $db.describe').out.trim, 'conn:a.db', 'thaw 重建出的对象可用';

    # 恢复时还没注册（rc 里的注册晚于恢复）→ 先 pending，注册后补解冻
    Rakuish::Snapshot::unregister('Frozen-Conn');
    my $sp = Rakuish::REPL::Session.new;
    my %rp = $sp.restore-snapshot(%snap-frozen);
    is %rp<vars>, 0, '没有 thaw 时不算恢复成功';
    is %rp<failed>.List.sort, ('$db',), '先如实记入失败列表';
    is $sp.eval-line('$db.defined').value, False, 'pending 变量占位为 Any';

    # 用户直接给 pending 变量赋了新值 → 尊重用户，不再解冻覆盖
    my $sa = Rakuish::REPL::Session.new;
    $sa.restore-snapshot(%snap-frozen);
    $sa.eval-line('$db = 42');
    Rakuish::Snapshot::register('Frozen-Conn', :&freeze, :&thaw);
    is $sa.thaw-pending, 0, '变量已被赋值，pending 已放弃';
    is $sa.eval-line('$db').value, 42, '用户赋的值保留';
    Rakuish::Snapshot::unregister('Frozen-Conn');

    Rakuish::Snapshot::register('Frozen-Conn', :&freeze, :&thaw);
    is $sp.thaw-pending, 1, '注册后 thaw-pending 补解冻成功';
    is $sp.restored()<vars>, 1, '摘要里的恢复计数随之更新';
    is $sp.restored()<failed>.List, (), '失败列表里移除了它';
    is $sp.eval-line('say $db.describe').out.trim, 'conn:a.db', '补解冻后的对象可用';

    Rakuish::Snapshot::unregister('Frozen-Conn');
    is Rakuish::Snapshot::registered().List.grep({ $_ eq 'Frozen-Conn' }).elems, 0,
        'unregister 后从列表消失';
}

# ── ⑩ 数据格式：白名单往返 / 循环引用 / 旧记录不执行（ADR-0022 §12）──
{
    my sub rt($v) {
        my %c = Rakuish::Snapshot::classify($v);
        is %c<kind>, 'data', "{$v.WHAT.^name} 走数据形态";
        Rakuish::Snapshot::decode(%c<data><v>);
    }

    isa-ok rt(42), Int, 'Int 往返仍是 Int';
    is rt(42), 42, 'Int 值不变';
    my $str = rt('a "b"');
    isa-ok $str, Str, 'Str 往返仍是 Str';
    is $str, 'a "b"', '带引号的字符串不变';
    my $bool = rt(True);
    isa-ok $bool, Bool, 'Bool 往返仍是 Bool';
    ok $bool, 'Bool 值不变';
    my $num = rt(1.5e0);
    isa-ok $num, Num, 'Num 往返仍是 Num（不被 JSON 解析成 Rat）';
    is $num, 1.5e0, 'Num 值不变';
    my $rat = rt(3/4);
    isa-ok $rat, Rat, 'Rat 往返仍是 Rat';
    is $rat, 3/4, 'Rat 值不变';

    my $dt = rt(DateTime.new('2020-01-01T12:00:00Z'));
    isa-ok $dt, DateTime, 'DateTime 往返';
    is $dt.Str, '2020-01-01T12:00:00Z', 'DateTime 值不变';
    my $date = rt(Date.new('2020-01-02'));
    isa-ok $date, Date, 'Date 往返';
    is $date.Str, '2020-01-02', 'Date 值不变';
    my $path = rt('a/b'.IO);
    isa-ok $path, IO::Path, 'IO::Path 往返';
    is $path.Str, 'a/b', 'IO::Path 值不变';
    my $ver = rt(Version.new('1.2.3'));
    isa-ok $ver, Version, 'Version 往返';
    is $ver.Str, '1.2.3', 'Version 值不变';

    my $arr = rt([1, 'x', [2]]);
    isa-ok $arr, Array, 'Array 往返仍是 Array';
    is $arr.elems, 3, 'Array 长度不变';
    isa-ok $arr[2], Array, '嵌套 Array 仍是 Array';
    is $arr[2][0], 2, '嵌套值不变';

    my $list = rt((1, 2));
    isa-ok $list, List, 'List 往返仍是 List（不会被当成 Array）';
    is $list.elems, 2, 'List 长度不变';

    my $hash = rt(%( a => 1, b => [2] ));
    isa-ok $hash, Hash, 'Hash 往返仍是 Hash';
    is $hash<a>, 1, 'Hash 标量值不变';
    isa-ok $hash<b>, Array, 'Hash 里的 Array 仍是 Array';

    # 键名撞上 `@t` 时改走对偶列表，不丢键
    my $tag = rt(%( '@t' => 'plain', x => 1 ));
    isa-ok $tag, Hash, '含 @t 键的 Hash 仍往返为 Hash';
    is $tag{'@t'}, 'plain', '@t 键原样保留';
    is $tag<x>, 1, '其它键不变';

    # 嵌套未定义值
    my $nested = rt([Any, 1]);
    ok !$nested[0].defined, '嵌套未定义值保持未定义';
    is $nested[1], 1, '未定义值之后的元素正常';

    # 用户类实例 / 未知类型：不在白名单
    class Not-Whitelisted { has $.x }
    my %uw = Rakuish::Snapshot::classify(Not-Whitelisted.new(x => 1));
    is %uw<kind>, 'invalid', '白名单外的类型判 invalid';
    like %uw<reason>, /'白名单'/, '理由提示白名单 / freeze-thaw';

    # 循环引用不能把编码器转死
    my $cyc = [];
    $cyc.push($cyc);
    my %cy = Rakuish::Snapshot::classify($cyc);
    is %cy<kind>, 'invalid', '循环引用判 invalid';
    like %cy<reason>, /'循环引用'/, '理由说明循环引用';

    # 旧版 `.raku` 记录：恢复时不执行，如实失败
    my %legacy = %(
        'snapshot-version' => 2,
        decls => (),
        state => %(
            '$old' => %( kind => 'value', raku => '1 + 1', type => 'Int' ),
        ),
    );
    my $sl = Rakuish::REPL::Session.new;
    my %rl = $sl.restore-snapshot(%legacy);
    is %rl<failed>.List, ('$old',), '旧版 value 记录进入失败列表';
    is $sl.eval-line('$old.defined').value, False, '旧记录不会被 EVAL，占位为 Any';
}

# ── ⑪ Duckula 持久化配方的守卫（不依赖 Duckula）────────────────
# COOKBOOK §9.6 的配方契约：Frame 只 freeze「关系 SQL」，不 freeze 行数据；
# 临时表 / 临时视图的 SQL 不跨进程，必须拒绝；thaw 建出来的是惰性 Frame。
{
    class Lazy-Frame-Stub {
        has Str $.relation-sql = '';
        has $.result = Nil;
    }
    my &freeze = -> $f {
        my Str $sql = $f.relation-sql;
        die "临时对象不跨进程：{$sql}"
            if $sql.contains('__duckula_input_') || $sql.contains('__duckula_view_');
        %( sql => $sql );
    };
    my &thaw = -> %d {
        # 只给 SQL、不传 result：恢复出来的是惰性 Frame。
        Lazy-Frame-Stub.new(:relation-sql((%d<sql> // '').Str));
    };

    Rakuish::Snapshot::register('Lazy-Frame-Stub', :&freeze, :&thaw);

    my %ok = Rakuish::Snapshot::classify(
        Lazy-Frame-Stub.new(:relation-sql('SELECT * FROM trades')));
    is %ok<kind>, 'frozen', '持久表的 SQL 可以 freeze';
    is from-json(%ok<data>)<sql>, 'SELECT * FROM trades', '只存 SQL，不存行数据';

    my %bad = Rakuish::Snapshot::classify(
        Lazy-Frame-Stub.new(:relation-sql('SELECT * FROM __duckula_view_3')));
    is %bad<kind>, 'invalid', '临时视图的 SQL 被拒绝';
    like %bad<reason>, /'临时对象'/, '拒绝理由写明临时对象';

    # 走真实恢复路径：frozen 记录 → thaw 重建 → 惰性（result 未定义）
    my %stub-snap = %(
        'snapshot-version' => Rakuish::Snapshot::snapshot-version(),
        decls => (),
        state => %(
            '$df' => %( kind => 'frozen', type => 'Lazy-Frame-Stub',
                        data => to-json(%( sql => 'SELECT * FROM trades' )) ),
        ),
    );
    my $ss = Rakuish::REPL::Session.new;
    my %rs = $ss.restore-snapshot(%stub-snap);
    is %rs<vars>, 1, 'frozen 的 SQL 配方能通过恢复路径';
    is $ss.eval-line('$df.relation-sql').value, 'SELECT * FROM trades',
        '恢复后关系 SQL 不变';
    is $ss.eval-line('$df.result.defined').value, False,
        '恢复出的是惰性 Frame（没有 result）';

    Rakuish::Snapshot::unregister('Lazy-Frame-Stub');
}

# ── ⑫ T2：替换底稿的原子性（Windows rename 覆盖）─────────────────
# 旧实现在 Windows 上「先删旧、再 rename」，两步之间崩溃 = 两份都没有。
# 现在要么 MoveFileExW 原子替换，要么轮转成 .bak，读侧回退 .bak。
{
    my IO::Path $t2    = $dir.add("snap-t2-{$*PID}.json");
    my IO::Path $t2tmp = $dir.add($t2.basename ~ '.tmp');
    my IO::Path $t2bak = $dir.add($t2.basename ~ '.bak');
    for $t2, $t2tmp, $t2bak -> $f { $f.unlink if $f.e }

    # 目标已存在时再 save：旧实现在这里失败
    my %s1 = Rakuish::Snapshot::capture(%( '$x' => 1 ), (), :cwd('/tmp'));
    ok Rakuish::Snapshot::save(%s1, $t2), 'T2 首次 save 成功';
    my %s2 = Rakuish::Snapshot::capture(%( '$x' => 2 ), (), :cwd('/tmp'));
    ok Rakuish::Snapshot::save(%s2, $t2), 'T2 目标已存在时 save 仍成功（原子替换）';
    is Rakuish::Snapshot::decode(
        Rakuish::Snapshot::load($t2)<state>{'$x'}<data><v>), 2, 'T2 覆盖后读到新值';
    nok $t2tmp.e, 'T2 成功后不残留 .tmp';
    nok $t2bak.e, 'T2 成功后不残留 .bak';

    # .tmp 残留（上一轮崩溃）后再 save：照样成功并清理
    $t2tmp.spurt('{"half":');
    my %s3 = Rakuish::Snapshot::capture(%( '$x' => 3 ), (), :cwd('/tmp'));
    ok Rakuish::Snapshot::save(%s3, $t2), 'T2 .tmp 残留时 save 成功';
    nok $t2tmp.e, 'T2 残留 .tmp 已清理';
    is Rakuish::Snapshot::decode(
        Rakuish::Snapshot::load($t2)<state>{'$x'}<data><v>), 3, 'T2 读回最新值';
    $t2.unlink if $t2.e;

    # .bak 回退：模拟轮转窗口内崩溃（底稿被挪走、新文件还没就位）
    my IO::Path $t2b    = $dir.add("snap-t2bak-{$*PID}.json");
    my IO::Path $t2bbak = $dir.add($t2b.basename ~ '.bak');
    $t2b.unlink if $t2b.e; $t2bbak.unlink if $t2bbak.e;
    my %s4 = Rakuish::Snapshot::capture(%( '$x' => 4 ), (), :cwd('/tmp'));
    ok Rakuish::Snapshot::save(%s4, $t2b), 'T2 .bak 回退夹具写出底稿';
    $t2b.rename($t2bbak);
    ok !$t2b.e && $t2bbak.e, 'T2 模拟：只剩 .bak';
    is Rakuish::Snapshot::decode(
        Rakuish::Snapshot::load($t2b)<state>{'$x'}<data><v>), 4, 'T2 底稿缺失时从 .bak 读到值';
    $t2b.unlink if $t2b.e; $t2bbak.unlink if $t2bbak.e;

    # Windows 条件块：只读目标。断言「要么替换、要么保留旧稿并仍可解析」，绝不写坏。
    if $*DISTRO.is-win {
        my IO::Path $ro = $dir.add("snap-t2ro-{$*PID}.json");
        $ro.unlink if $ro.e;
        my %ro1 = Rakuish::Snapshot::capture(%( '$x' => 'old' ), (), :cwd('/tmp'));
        ok Rakuish::Snapshot::save(%ro1, $ro), 'T2 只读夹具先写出底稿';
        $ro.chmod(0o444);
        my %ro2 = Rakuish::Snapshot::capture(%( '$x' => 'new' ), (), :cwd('/tmp'));
        Rakuish::Snapshot::save(%ro2, $ro);
        my %back = Rakuish::Snapshot::load($ro);
        ok %back.elems > 0, 'T2 只读目标：底稿仍可解析（替换或保留旧稿）';
        is %back{'snapshot-version'}, 3, 'T2 只读目标：快照版本不退化';
        $ro.chmod(0o666);
        $ro.unlink if $ro.e;
    }
}

# ── ⑬ T1：快照目录清理 ─────────────────────────────────────────
# 三条同时生效（年龄 / 每 cwd 保留 N / 总量），硬跳过优先。
{
    my IO::Path $pdir = $dir.add("prune-{$*PID}");
    $pdir.mkdir unless $pdir.e;
    for $pdir.dir -> $f { $f.unlink if $f.f }

    my %snap-v = Rakuish::Snapshot::capture(%( '$keep' => 7 ), (), :cwd('/tmp'));
    my sub put-snap(Str $name) {
        Rakuish::Snapshot::save(%snap-v, $pdir.add($name));
        $pdir.add($name);
    }
    my $aaa = put-snap('session-aaa.json');
    my $bbb = put-snap('session-bbb.json');
    my $ccc = put-snap('session-ccc.json');       # 当前会话
    my $ddd = put-snap('session-ddd.json');       # 带增量
    my $eee = put-snap('session-eee.json');       # 带增量
    $pdir.add('session-ddd.json.jsonl').spurt('{"state":{}}' ~ "\n");
    $pdir.add('session-eee.json.jsonl').spurt('{"state":{}}' ~ "\n");
    my $store = $pdir.add('store.json');
    $store.spurt('x' x 200);

    # 年龄宽松：一份都不删。也覆盖「平台 mtime 仍不可信」的守卫 ——
    # 1.13.3 起 Windows 的 1969 假值已由 nqp::stat 兜底，但守卫继续保留。
    my %r0 = Rakuish::Snapshot::prune-snapshots($pdir, :max-age-days(365));
    is %r0<removed>, 0, 'T1 max-age 宽松 / mtime 不可信时不误删';
    ok $aaa.e, 'T1 aaa 还在';

    # 总量收紧到 1 字节：只删「可删」的 aaa / bbb。
    # 当前会话路径、带增量的底稿、非 session-*.json 必须硬跳过。
    my %r1 = Rakuish::Snapshot::prune-snapshots(
        $pdir, :keep-path($ccc.Str), :keep-per-cwd(0),
        :max-age-days(365), :max-total-bytes(1));
    is %r1<removed>, 2, 'T1 只删 aaa / bbb 两份';
    ok %r1{'bytes-freed'} > 0, 'T1 记录释放的字节数';
    nok $aaa.e, 'T1 aaa 已删';
    nok $bbb.e, 'T1 bbb 已删';
    ok $ccc.e, 'T1 当前会话底稿保留';
    ok $ddd.e, 'T1 带增量的底稿保留（1/2）';
    ok $eee.e, 'T1 带增量的底稿保留（2/2）';
    ok $pdir.add('session-ddd.json.jsonl').e, 'T1 增量文件保留';
    ok $store.e, 'T1 store.json 不碰';
    is Rakuish::Snapshot::decode(
        Rakuish::Snapshot::load($ccc)<state>{'$keep'}<data><v>), 7,
        'T1 清理后保留项仍可 load';

    # 开关只关清理，不影响快照读写
    my %r3 = do {
        my %*ENV = %*ENV.Hash;
        %*ENV<RAKUISH_NO_SNAPSHOT_PRUNE> = '1';
        Rakuish::Snapshot::prune-snapshots($pdir,
            :keep-per-cwd(0), :max-age-days(365), :max-total-bytes(1));
    };
    is %r3<removed>, 0, 'T1 RAKUISH_NO_SNAPSHOT_PRUNE=1 时不删';
    ok $ccc.e, 'T1 开关生效后文件仍在';

    for $pdir.dir -> $f { $f.unlink if $f.f }
    try { $pdir.rmdir }
}

# ── ⑬b T1b：清理节流（1.31.1）──────────────────────────────────
# 目录堆上千份快照时，每次启动都全量 open/stat 要 1.5s+（Windows 实测）。
# 改为每 6 小时最多扫一次；标记文件放在快照目录里。
{
    my $pd = $*TMPDIR.add("rakuish-prune-due-{$*PID}");
    $pd.mkdir unless $pd.e;
    my $stamp = $pd.add(Rakuish::Snapshot::SNAPSHOT-PRUNE-STAMP);
    $stamp.unlink if $stamp.e;
    ok Rakuish::Snapshot::prune-due($pd), 'T1b 没有节流标记时该清理';
    Rakuish::Snapshot::mark-prune($pd);
    nok Rakuish::Snapshot::prune-due($pd), 'T1b 刚清理过 6 小时内不再扫';
    ok Rakuish::Snapshot::prune-due($pd, :now(now + 7 * 3600)),
        'T1b 超过 6 小时后再次清理';
    for $pd.dir -> $f { $f.unlink if $f.f }
    try { $pd.rmdir }
}

# ── ⑭ T4：`snapshot` 只读命令 ──────────────────────────────────
# 必须能回答「启动后变量为什么少了」：开没开、底稿在哪、增量几行好坏、
# 待折叠计数多少。硬约束：不折叠、不写盘、不改 delta-count；坏行宽容。
{
    my IO::Path $t4   = $dir.add("snap-t4-{$*PID}.json");
    my IO::Path $t4dl = $dir.add($t4.basename ~ '.jsonl');
    $t4.unlink if $t4.e; $t4dl.unlink if $t4dl.e;
    my %*ENV = %*ENV.Hash;
    my Str $prev = (%*ENV<RAKUISH_SNAPSHOT> // '').Str;
    %*ENV<RAKUISH_SNAPSHOT> = $t4.Str;
    %*ENV<RAKUISH_NO_SNAPSHOT> = '';

    my $sv = Rakuish::REPL::Session.new;
    my $r0 = $sv.eval-line('snapshot');
    is $r0.op, 'snapshot', 'T4 op=snapshot';
    like $r0.out, /'on=true'/, 'T4 显示 on=true';
    like $r0.out, /'增量: 无'/, 'T4 无增量时明确说明';

    # 第一格建底稿，第二格写一行增量
    $sv.eval-line('my $a = 1');
    $sv.eval-line('my $b = 2');
    ok $t4dl.e, 'T4 夹具产生了增量文件';
    $t4dl.spurt('{not json' ~ "\n", :append);

    my Str $base-before  = $t4.slurp;
    my Num $mtime-before = $t4.modified.Num;
    my Int $cnt-before   = $sv.snapshot-delta-count;
    my $r1 = $sv.eval-line('snapshot');
    like $r1.out, /'1 行有效'/, 'T4 有效行计数正确';
    like $r1.out, /'1 行坏'/, 'T4 坏行计数正确（不抛错）';
    is $t4.slurp, $base-before, 'T4 命令不写底稿';
    is $t4.modified.Num, $mtime-before, 'T4 命令不改底稿 mtime';
    is $sv.snapshot-delta-count, $cnt-before, 'T4 命令不改 delta-count';

    # on=false 也要能跑，否则「快照为什么没生效」还是查不出来
    %*ENV<RAKUISH_NO_SNAPSHOT> = '1';
    my $sv-off = Rakuish::REPL::Session.new;
    my $r2 = $sv-off.eval-line('snapshot');
    like $r2.out, /'on=false'/, 'T4 关闭时显示 on=false';
    ok $r2.out.contains($t4.basename), 'T4 关闭时仍打印路径';

    %*ENV<RAKUISH_NO_SNAPSHOT> = '';
    %*ENV<RAKUISH_SNAPSHOT> = $prev;
    $t4.unlink if $t4.e; $t4dl.unlink if $t4dl.e;
}

# ── ⑮ T3：变量条数上限 + 超限可见 ───────────────────────────────
{
    is Rakuish::Snapshot::max-vars(), Rakuish::Snapshot::DEFAULT-MAX-VARS,
        'T3 未设置时用默认条数上限';

    my %cap = Rakuish::Snapshot::capture(
        %( '$a' => 1, '$b' => 2, '$c' => 3 ), (), :max-vars(2));
    is %cap<state>{'$c'}<kind>, 'invalid', 'T3 超出条数上限的变量判失效';
    like %cap<state>{'$c'}<reason>, /'条数'/, 'T3 理由说明条数上限';
    is %cap<invalid>.List, ('$c',), 'T3 invalid 只列被拒的变量';
    my @sk = Rakuish::Snapshot::limit-skipped(%cap);
    is @sk.elems, 1, 'T3 limit-skipped 取到回执';
    is @sk[0]<name>, '$c', 'T3 回执带变量名';

    # 会话侧：每格一次、同变量同会话只提示一次
    my IO::Path $t3   = $dir.add("snap-t3-{$*PID}.json");
    my IO::Path $t3dl = $dir.add($t3.basename ~ '.jsonl');
    $t3.unlink if $t3.e; $t3dl.unlink if $t3dl.e;
    my %*ENV = %*ENV.Hash;
    my Str $prev = (%*ENV<RAKUISH_SNAPSHOT> // '').Str;
    %*ENV<RAKUISH_SNAPSHOT> = $t3.Str;
    %*ENV<RAKUISH_NO_SNAPSHOT> = '';
    %*ENV<RAKUISH_SNAPSHOT_MAX_VARS> = '1';

    my $sv = Rakuish::REPL::Session.new;
    my $c1 = $sv.eval-line('my $a = 1');
    unlike $c1.out, /'! 快照'/, 'T3 未超限时无提示';
    my $c2 = $sv.eval-line('my $b = 2');
    like $c2.out, /'! 快照'/, 'T3 超限时格结果带提示';
    like $c2.out, /'$b'/, 'T3 提示点名被跳过的变量';
    my $c3 = $sv.eval-line('my $b = 3');
    unlike $c3.out, /'! 快照'/, 'T3 同一变量第二次不再提示（不刷屏）';

    %*ENV<RAKUISH_NO_SNAPSHOT> = '';
    %*ENV<RAKUISH_SNAPSHOT> = $prev;
    $t3.unlink if $t3.e; $t3dl.unlink if $t3dl.e;
}

# ── ⑯ T5：单格输出上限与截断可见 ────────────────────────────────
{
    my %*ENV = %*ENV.Hash;
    %*ENV<RAKUISH_NO_SNAPSHOT> = '1';      # 本组只测捕获，不落盘
    %*ENV<RAKUISH_CELL_OUT_MAX> = '100';
    is Rakuish::REPL::Output::cell-out-max(), 100, 'T5 上限可配置';
    my $sv = Rakuish::REPL::Session.new;

    # 恰好等于上限：不截断、无尾注
    my $e1 = $sv.eval-line('print "x" x 100');
    is $e1.out.chars, 100, 'T5 恰好等于上限不截断';
    unlike $e1.out, /'输出已截断'/, 'T5 恰好等于上限无尾注';

    # 上限 + 1：截断并加尾注
    my $e2 = $sv.eval-line('print "x" x 101');
    like $e2.out, /'输出已截断'/, 'T5 超 1 字符即截断';
    ok $e2.out.chars > 100, 'T5 截断后保留上限内容 + 尾注';
    like $e2.out, /'原 101 字符'/, 'T5 尾注写明原始大小';

    # 10 倍上限：尾注仍只出现一次
    my $e3 = $sv.eval-line('print "x" x 1000');
    like $e3.out, /'原 1000 字符'/, 'T5 10 倍上限时原始大小正确';
    is $e3.out.comb('输出已截断').elems, 1, 'T5 尾注只出现一次';

    # Result.value 不被截断（V-311：Out[n] 存的是值，不是打印文本）
    my $e4 = $sv.eval-line('(print "x" x 1000); "y" x 50');
    is $e4.value, 'y' x 50, 'T5 Result.value 不截断';
    like $e4.out, /'输出已截断'/, 'T5 同格的 out 仍被截断';

    # @.out / Out[n] 条数语义不变
    is $sv.eval-line('Out[4]').value, 'y' x 50, 'T5 Out[n] 仍按成功格记录值';
    ok $sv.eval-line('Out.elems').value >= 5, 'T5 @.out 条数语义不变';
}

cleanup();
done-testing;
