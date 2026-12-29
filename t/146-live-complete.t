use lib 'lib';
use Test;
use Rakuish::Eval;
use Rakuish::REPL::LiveComplete;
use Rakuish::REPL::Keymap;

# 146-live-complete.t —— 输入即补全 + 异步候选（1.50.0 / P1-4）
#
# ① LiveComplete 控制器：防抖 / 缓存新鲜度 / 陈旧丢弃 / 开关（纯逻辑，假 provider）；
# ② 引擎集成：后台线程的 complete RPC 与 eval 并发 —— io-lock 保证协议帧不交错。
#
# 全部用**真实子进程**测引擎并发（这一层的风险在进程边界上，不能 mock）。

my IO::Path $libdir = $*CWD.add('lib');
%*ENV<RAKUISH_NO_SNAPSHOT> = '1';

# ── ① 控制器（假 provider，确定性内容，宽松时序）──────────────────────
{
    my Int $calls = 0;
    my $provider = -> $l, $p {
        ++$calls;
        $l eq 'my ' ?? <myvar myfun>.List !! ().List
    };
    my $line = '';
    my $pos = 0;
    my @painted;
    my $lc = Rakuish::REPL::LiveComplete.new(
        :$provider,
        :is-enabled(-> { True }),
        :get-line(-> { $line }),
        :get-pos(-> { $pos }),
        :repaint(-> $l, $p, @c { @painted.push([$l, $p, @c.List]) }),
        :debounce-ms(60),
    );
    $lc.start;

    # 未输入：cached 恒 Nil，不计算。
    is $lc.cached('', 0), Nil, '空行 cached 为 Nil';
    ok $calls == 0, '空行不触发 provider';

    # 输入 "my " 停顿后：计算一次，cached 给候选，且弹过一次 popup。
    $line = 'my ';
    $pos  = 3;
    sleep 0.5;
    my @c = $lc.cached('my ', 3);
    ok @c.defined && @c.elems == 2,
        "停顿后 cached 返回候选（{@c.map(*.Str).join(',')}）";
    ok $calls == 1, '同一内容只计算一次（防抖 + 缓存）';
    is @painted.elems, 1, '弹过 1 次 popup';
    ok @painted[0][0] eq 'my ' && @painted[0][1] == 3, 'popup 带正确的行与光标';

    # 内容变了：新内容的缓存未就绪（等防抖重新计算），无候选不弹。
    # 注：cached 按「调用方传入的当前内容」匹配 —— 真实调用方（Keymap 的
    # 灰字建议 / Tab）总是传当前缓冲，所以变 zz 后 cached('zz') 立即 Nil。
    $line = 'zz';
    $pos  = 2;
    is $lc.cached('zz', 2), Nil, '内容变化后新内容缓存未就绪（stale 丢弃）';
    sleep 0.5;
    is $lc.cached('zz', 2), Nil, '无候选的内容 cached 仍 Nil';
    is @painted.elems, 1, '无候选不弹 popup';
    ok $calls == 2, '新内容重新计算一次';

    # 防抖窗口内连续输入：只对最终内容计算一次（旧内容不弹）。
    my Int $c2 = $calls;
    $line = 'my ';
    $pos  = 3;
    sleep 0.05;
    $line = 'my x';
    $pos  = 4;
    sleep 0.5;
    ok $calls >= $c2 + 1 && $calls <= $c2 + 2,
        "防抖内连续输入只算最终内容（实际 +{$calls - $c2} 次）";
    is $lc.cached('my x', 4), Nil, '无候选的最终内容 cached Nil';

    $lc.stop;
}

# ── 开关：关掉后 cached 恒 Nil、不计算、不弹 ─────────────────────────
{
    my Int $calls = 0;
    my Bool $on = False;
    my $lc = Rakuish::REPL::LiveComplete.new(
        :provider(-> $l, $p { ++$calls; <a b> }),
        :is-enabled(-> { $on }),
        :get-line(-> { 'ab' }),
        :get-pos(-> { 2 }),
        :repaint(-> $l, $p, @c { Nil }),
        :debounce-ms(60),
    );
    $lc.start;
    sleep 0.4;
    is $lc.cached('ab', 2), Nil, '开关关时 cached 恒 Nil';
    ok $calls == 0, '开关关时 provider 不被调用';
    $on = True;
    sleep 0.5;
    ok $calls == 1, '开关开后按防抖计算一次';
    my @c2 = $lc.cached('ab', 2);
    ok @c2.defined && @c2.elems == 2, '开关开后 cached 给候选';
    $lc.stop;
}

# ── ② 引擎集成：后台 complete RPC 与 eval 并发不交错（io-lock）──────
{
    my $client = Rakuish::Eval::Client.new(:lib($libdir));
    $client.start;
    ok $client.alive, '引擎启动';

    # 一个线程跑会阻塞 1s 的 eval，另一个线程同时发 complete。
    # 1.50.8 / nushell 架构：eval 在飞时后台 complete **直接丢弃返回空**，
    # 不抢 io-lock、不阻塞输入线程。eval 完成后下一次防抖自然补候选。
    my $eval-p = start { $client.eval('sleep 1; 42', :config(%())) };
    sleep 0.2;
    my $comp-p = start { $client.complete('sa', 2) };
    await Promise.anyof($eval-p, Promise.in(15));
    await Promise.anyof($comp-p, Promise.in(15));
    ok $eval-p.status ~~ Kept, '并发中的 eval 正常完成（未被后台 complete 干扰）';
    ok $comp-p.status ~~ Kept, '后台 complete 立即返回（eval 在飞时不排队）';
    if $eval-p.status ~~ Kept {
        my %er = $eval-p.result;
        ok ?%er<ok>, 'eval 结果 ok';
        is %er<text>, 'Out[1] = 42', 'eval 结果正确（协议未错位）';
    }
    if $comp-p.status ~~ Kept {
        my @items = $comp-p.result;
        # 新语义：eval 在飞期间 complete 直接返回空候选（不阻塞输入线程）
        ok @items.elems == 0, 'eval 在飞期间 complete 直接返回空候选（nushell 架构）';
    }
    $client.shutdown;
}

# ── ③ provider 接线契约（1.50.2 回归）：enabled 0 参、cache 2 参 ─────
# 1.50.1 事故：CLI 把 enabled 写成 `-> Bool {...}`（声明了 1 个位置参数），
# Keymap 渲染路径 0 参调用 → 每次渲染抛 "Too few positionals passed;
# expected 1 argument but got 0" → prompt 异常 → 行编辑器反复重建。
# 这里钉住 set-live-complete 的接线签名与错误写法的行为。
{
    Rakuish::REPL::Keymap::set-live-complete(
        :enabled(-> { True }),
        :cache(-> $l, $p { <x y> }),
    );
    ok Rakuish::REPL::Keymap::live-complete-on(),
        'enabled 无参回调可被 0 参调用';
    my @c3 = Rakuish::REPL::Keymap::live-cache('ab', 2);
    ok @c3.elems == 2, 'cache 双参回调可被 2 参调用';
    # 错误写法回归：`-> Bool {...}` 被 0 参调用必须抛（防把签名写回去）。
    Rakuish::REPL::Keymap::set-live-complete(:enabled(-> Bool { True }));
    my $r3 = try { Rakuish::REPL::Keymap::live-complete-on() };
    ok $!.defined && $!.message ~~ /'Too few positionals'/,
        '错误写法（-> Bool）0 参调用会抛 Too few positionals（防回归）';
    Rakuish::REPL::Keymap::set-live-complete(:enabled(-> { False }));
}

done-testing;
