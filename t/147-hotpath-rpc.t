#!/usr/bin/env raku
use lib 'lib';
use Test;
use Rakuish::Eval;
use Rakuish::Eval::Proxy;
use Rakuish::Eval::Protocol;
use Rakuish::REPL::LiveMarks;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Chrome;
use Rakuish::REPL::Continuation;
use Rakuish::REPL::Session;

# 147-hotpath-rpc.t —— 交互热路径 RPC 清理（1.52.0 / ADR-0106）
#
# ① P0：Table 结果后的同步 DuckDB 预热已移除 —— 下一个 symbols RPC 不再被卡；
# ② P1：LiveMarks 防抖异步缓存 + Keymap 异步渲染路径零同步 marks RPC；
# ③ P2：result 帧随附 symbols 增量与 custom-prompt；Proxy 消费后免格间 RPC；
#       Session 符号快照在未脏时走缓存。

my IO::Path $libdir = $*CWD.add('lib');
%*ENV<RAKUISH_NO_SNAPSHOT> = '1';

sub strip-ansi(Str $s --> Str) {
    $s.subst(:g, / \e '[' <[0..9;]>* 'm' /, '')
}

# ── ① P0：Table 后不再同步预热 DuckDB ─────────────────────────────────
{
    my $src = 'lib/Rakuish/Eval/Server.rakumod'.IO.slurp;
    nok $src.contains('prewarm-duck()'), '服务端热路径不再调用 prewarm-duck()';

    my $c = Rakuish::Eval::Client.new(:lib($libdir));
    $c.start;
    my %r = $c.eval('ls-table', :config(%()), :tty(False));
    ok ?%r<ok>, 'ls-table 求值成功（产出 Table）';
    my Instant $t0 = now;
    my %s = $c.symbol-snapshot;
    my $ms = ((now - $t0).Num * 1000);
    ok %s<items> ~~ Positional, 'Table 后 symbols RPC 正常返回';
    ok $ms < 800, "Table 后下一个 RPC 不被预热阻塞（{$ms.round(1)}ms < 800ms）";
    $c.shutdown;
}

# ── ② P1：LiveMarks 控制器（假 provider，纯逻辑）──────────────────────
{
    my Int $calls = 0;
    my $line = '';
    my $cont = '';
    my $provider = -> $l, $c {
        ++$calls;
        $l eq 'bad x' ?? ( %(start => 0, end => 3, kind => 'command'), ) !! ()
    };
    my $lm = Rakuish::REPL::LiveMarks.new(
        :$provider,
        :is-enabled(-> { True }),
        :get-line(-> { $line }),
        :get-cont(-> { $cont }),
        :debounce-ms(60),
    );
    $lm.start;

    is $lm.cached('', ''), Nil, '空行未计算时 cached 为 Nil';
    sleep 0.2;
    ok $calls == 0, '空行不触发 marks provider';
    is $lm.cached('', ''), ().List, '空行落成空结果';

    $line = 'bad x';
    is $lm.cached('bad x', ''), Nil, '内容刚变时 cached 为 Nil（陈旧丢弃）';
    sleep 0.4;
    my @m = $lm.cached('bad x', '');
    ok @m.defined && @m.elems == 1 && @m[0]<kind> eq 'command',
        '防抖后 cached 返回 marks';
    ok $calls == 1, '同一内容只计算一次';
    is $lm.cached('bad x', '('), Nil, '续行源码变化后缓存不匹配';

    # 防抖窗口内连续输入：只对最终内容计算一次。
    my Int $c0 = $calls;
    $line = 'zz';
    sleep 0.15;
    $line = 'bad x';
    sleep 0.4;
    ok $calls >= $c0 + 1, '新内容重新计算';
    $lm.stop;
}

# 开关：禁用时不计算、cached 恒 Nil。
{
    my Int $calls = 0;
    my Bool $on = False;
    my $lm = Rakuish::REPL::LiveMarks.new(
        :provider(-> $l, $c { ++$calls; () }),
        :is-enabled(-> { $on }),
        :get-line(-> { 'abc' }),
        :get-cont(-> { '' }),
        :debounce-ms(60),
    );
    $lm.start;
    sleep 0.3;
    is $lm.cached('abc', ''), Nil, '开关关时 cached 恒 Nil';
    ok $calls == 0, '开关关时 provider 不调用';
    $on = True;
    sleep 0.4;
    ok $calls == 1, '开关开后按防抖计算';
    $lm.stop;
}

# Keymap 异步 marks 路径：渲染只读缓存，不发同步 GET-MARKS。
{
    my Int $sync-calls = 0;
    my &sync-marks = -> $line {
        $sync-calls++;
        $line eq 'bad' ?? ( %(start => 0, end => 3, kind => 'command'), ) !! ()
    };
    my List $cache-val = ().List;
    set-marks-provider(&sync-marks);
    set-async-marks(
        :enabled(-> { True }),
        :cache(-> $line, $cont { $cache-val.List }),
    );
    my $cli = make-cli(
        :get-completions(-> $l, $p { () }),
        :get-marks(&sync-marks),
    );
    my $f = $cli.input-class.new(:display-width(40), :field-start(0));

    $cache-val = ( %(start => 0, end => 3, kind => 'command'), );
    $f.do-edit('insert-string', 'bad');
    my $r = $f.visible-input-field-string;
    ok $r.contains(%CLR<red>), '异步缓存里有 marks 时正常标红';
    is $sync-calls, 0, '异步模式下渲染不调用同步 marks provider';
    is strip-ansi($r).chars, 40, '异步 marks 不破坏宽度不变式';

    $cache-val = ().List;
    $f.do-edit('insert-string', ' x');
    my $r2 = $f.visible-input-field-string;
    nok $r2.contains(%CLR<red>), '异步缓存空表时不标红';
    is $sync-calls, 0, '缓存未命中仍不回落同步 RPC';

    # 关掉异步：回到原同步 provider 路径。
    set-async-marks(:enabled(False), :cache(-> $l, $c { Nil }));
    $f.do-edit('delete-to-end');
    $f.do-edit('delete-to-end');
    $f.visible-input-field-string;
    ok $sync-calls >= 1, '异步关闭后回落同步 provider';
    set-marks-provider(-> $l { () });
    set-async-marks(:enabled(False), :cache(-> $l, $c { Nil }));
}

# ── ③ P2：协议扩展往返 + 引擎 / Proxy 集成 ─────────────────────────────
{
    my constant P = Rakuish::Eval::Protocol;
    my %args =
        seq => 1, ok => True, code => 0, text => 'T', out => '', err => '',
        index => 1, cwd => '/w', config => %(), elapsed => '0.1s',
        exit => False, 'exit-code' => 0,
        symbols => %( gen => 7, items => [ %(name => 'foo', kind => 'sub') ] ),
        'custom-prompt' => True,
    ;
    my %frame = P::EvalReply.new(|%args).to-hash;
    is %frame<symbols><gen>, 7, 'result 帧保留 symbols 扩展字段';
    ok %frame<custom-prompt>, 'result 帧保留 custom-prompt 字段';
    my $back = P::EvalReply.from-hash(%frame);
    is $back.symbols<gen>, 7, 'symbols 经 EvalReply 往返不丢';
    ok $back.custom-prompt, 'custom-prompt 经 EvalReply 往返不丢';

    my $s = Rakuish::REPL::Session.new(:minimal(True));
    my %a = $s.symbol-snapshot;
    my %b = $s.symbol-snapshot;
    is %b<gen>, %a<gen>, 'Session 符号快照重复调用 gen 不变';
    ok %b<items>.List.elems == %a<items>.List.elems, '缓存命中不丢 items';
    $s.eval-line('sub cache-sym-foo(Int $x) { $x }');
    my %c = $s.symbol-snapshot;
    ok %c<gen> > %a<gen>, '新增声明后符号缓存失效并推进 gen';
    ok %c<items>.List.grep({ ($_<name> // '') eq 'cache-sym-foo' }).elems == 1,
        '新声明进入符号快照';
    %*ENV<RAKUISH_NO_SNAPSHOT> = '1';
}

{
    my $c = Rakuish::Eval::Client.new(:lib($libdir));
    $c.start;
    my $px = Rakuish::Eval::Proxy.new(:client($c));

    # 默认无自定义 prompt：Proxy 本地短路返回空串（免 RPC），且 ready 帧字段正确。
    nok $c.custom-prompt, '默认会话 ready 帧 custom-prompt=False';
    is $px.prompt-text, '', '未定义 repl.prompt 时 prompt-text 本地返回空串';

    my %r = $c.eval('1 + 1', :config(%()), :tty(False));
    ok %r<symbols>:exists, 'result 帧随附 symbols 字段';
    ok (%r<symbols><gen> // 0).Int >= 1, 'result 帧 symbols 带 gen';
    nok %r<custom-prompt>, 'result 帧 custom-prompt=False';

    my $res = $px.eval-line('sub pushed-sym-foo(Int $x) { $x }');
    ok $res.ok, 'Proxy eval-line 成功';
    my %snap = $px.symbol-snapshot;
    ok %snap<items>.List.grep({ ($_<name> // '') eq 'pushed-sym-foo' }).elems == 1,
        'Proxy 消费 result 帧随附的符号增量';

    # eval 在飞时后台 error-marks 立即让路（不阻塞输入线程）。
    my $eval-p = start { $c.eval('sleep 1; 3', :config(%())) };
    sleep 0.2;
    my $marks-p = start { $c.error-marks('ls -l') };
    await Promise.anyof($eval-p, Promise.in(15));
    await Promise.anyof($marks-p, Promise.in(15));
    ok $eval-p.status ~~ Kept, '并发中的 eval 正常完成';
    ok $marks-p.status ~~ Kept, 'eval 在飞时 error-marks 立即返回（不排队）';
    if $marks-p.status ~~ Kept {
        ok $marks-p.result.List.elems == 0, 'eval 在飞期间 error-marks 返回空表';
    }
    $c.shutdown;
}

# ── ⑥ 1.55.1：CLI 异步 marks 接线防回归（t/59 标红丢失根因）────────────
{
    # 根因 1：CLI 曾用全限定名调用未在编译期 use 的 Continuation，闭包每次
    # 抛异常被 LiveMarks 的 try 吞掉，而 MARKS-ASYNC-ENABLED 已打开 → 同步兜底
    # 也关掉了。用 CLI 完全相同的闭包表达式实测一遍完整计算链。
    use Rakuish::REPL::Continuation;
    my @painted;
    my $lm = Rakuish::REPL::LiveMarks.new(
        :provider(-> $l, $c {
            $l eq 'lss' ?? ( %(start => 0, end => 3, kind => 'command'), ) !! ()
        }),
        :is-enabled(-> { True }),
        :get-line(-> { 'lss' }),
        :get-cont(-> { Rakuish::REPL::Continuation::continuation-source() }),
        :repaint(-> $l { @painted.push($l) }),
        :debounce-ms(60),
    );
    $lm.start;
    sleep 0.4;
    $lm.stop;
    my @m = $lm.cached('lss', '');
    ok @m.defined && @m.elems == 1, '带真实 continuation-source 闭包能算出 marks';
    ok @painted.grep({ $_ eq 'lss' }).elems >= 1, '算出非空标红后触发补画回调';

    # 空结果不触发补画（避免用户停顿时无谓闪屏）。
    my @p2;
    my $line2 = 'ls';
    my $lm2 = Rakuish::REPL::LiveMarks.new(
        :provider(-> $l, $c { () }),
        :is-enabled(-> { True }),
        :get-line(-> { $line2 }),
        :get-cont(-> { '' }),
        :repaint(-> $l { @p2.push($l) }),
        :debounce-ms(60),
    );
    $lm2.start;
    sleep 0.4;
    $lm2.stop;
    is @p2.elems, 0, '无标红结果不触发补画回调';

    # 结构性守卫：CLI 必须在编译期 use Continuation（防再次误删顶层 use）。
    my Str $cli-src = 'lib/Rakuish/CLI.rakumod'.IO.slurp;
    ok $cli-src.contains('use Rakuish::REPL::Continuation;'),
        'CLI 顶层编译期 use Rakuish::REPL::Continuation';

    # 无编辑器实例时重绘入口安全返回，不抛错。
    lives-ok { Rakuish::REPL::Keymap::live-marks-refresh('lss') },
        '无编辑器时 live-marks-refresh 安全返回';
}

done-testing;
