use v6.d;
use Test;
use lib 'lib';

use Rakuish::REPL::Session;
use Rakuish::Debug::Session;
use Rakuish::Debug::Frontend::Plain;
use Rakuish::Debug::Frontend::Tui;
use Rakuish::Debug::Protocol;

# 1.16.0 / ADR-0081：单步调试（`debug <脚本>`）的离线测试。
#
# 不启动真 debuggee：用一个 FakeProto 回放脚本化事件，验证
#   · Debug::Session 的命令面（b/bl/l/p/bt/threads/s/c、异常、退出）；
#   · Plain 前端的纯文本渲染；
#   · REPL 适配层 !cmd-debug 的环境判定与错误文案。
# live 冒烟用 RAKUISH_DEBUG_LIVE=1 门控，缺 MoarVM::Remote 时 skip。

# ── 输出收集器：只实现 Plain 用到的三个方法 ──────────────────────────
class Sink {
    has Str $.buf is rw = '';
    method print($s) { $!buf ~= $s.Str }
    method say($s)   { $!buf ~= $s.Str ~ "\n" }
    method flush()   { }
}

# ── 假协议：只回放队列里的事件，记录被调用的动作 ──────────────────────
class FakeProto {
    has Int $.main-thread = 1;
    has Int $.pid = 4242;
    has Int $.port = 47000;
    has @.events;
    has @.steps;
    has @.bps;
    has %.lex;
    has @.frame-list;

    method next-event(Real :$seconds = 30) {
        @!events.elems ?? @!events.shift !! Nil
    }
    method step(Int $t, Str $k) { @!steps.push($k); 1 }
    method resume-all() { }
    method set-breakpoint(
        Str $f,
        Int $l,
    ) { @!bps.push(%(:$f, :$l)); @!bps.elems }
    method clear-breakpoints(
        Str $f,
        Int $l,
    ) { @!bps = @!bps.grep({ !($_<f> eq $f && $_<l> == $l) }) }
    method lexicals(Int $t, Int $frame = 0) { %!lex }
    method frames(Int $t) { @!frame-list }
    method threads() {
        (%(
            thread       => 1,
            name         => 'main',
            suspended    => True,
            app_lifetime => False,
        ),)
    }
    method decontainerize(Int $t, Int $h) { $h }
    method object-metadata(Int $h) { %() }
}

# ── 场景 1：命令面 + 单步 + 继续到退出 ───────────────────────────────
{
    my $sink = Sink.new;
    my @cmds = ('bl', 'b 3', 'l', 'p x', 'p x + 1', 'bt', 'threads', 's', 'c');
    my Int $i = 0;
    my &reader = -> { $i < @cmds.elems ?? @cmds[$i++] !! Nil };

    my $plain = Rakuish::Debug::Frontend::Plain.new(
        :reader(&reader), :out($sink), :echo-prompt(False));

    my $proto = FakeProto.new;
    $proto.lex = %('$x' => %(:value(42), :type<Int>));
    $proto.frame-list = (%(:name<main>, :file<x.raku>, :line<1>),);
    # s 之后的停住事件；c 之后的退出事件。
    $proto.events.push(%(kind => 'stopped', reason => 'step', thread => 1,
                        file => 'x.raku', line => 3, frames => ()));
    $proto.events.push(%(kind => 'exited', code => 0));

    my $s = Rakuish::Debug::Session.new(
        :protocol($proto), :frontend($plain), :script('x.raku'));
    my %r = $s.run;

    ok %r<ok>, 'run 正常返回 ok';
    is %r<code>, 0, 'debuggee 退出码随事件带回';

    my Str $out = $sink.buf;
    like $out, /'已挂起 x.raku'/, '入口打印挂起提示';
    like $out, /'没有断点'/, 'bl 空列表给出提示';
    like $out, /'断点 1'/, 'b 3 记录编号 1';
    like $out, /'$x = 42'/, 'l 展开词法变量值';
    like $out, /'x = 42'/, 'p x 读取当前帧变量';
    like $out, /'只支持变量名'/, 'p x + 1 拒绝表达式';
    like $out, /'调用栈'/, 'bt 打印调用栈';
    like $out, /'线程'/, 'threads 打印线程列表';
    is $proto.steps.join(','), 'into', 's 走 into 单步';
    like $out, /'停在'/, '停止事件重新渲染位置';
    like $out, /'已退出'/, '退出事件带退出码提示';
    is $proto.bps.elems, 1, '协议层收到一次断点设置';
}

# ── 场景 2：未处理异常后仍可执行命令，EOF 结束 ───────────────────────
{
    my $sink = Sink.new;
    my @cmds = ('s');
    my Int $i = 0;
    my &reader = -> { $i < @cmds.elems ?? @cmds[$i++] !! Nil };

    my $plain = Rakuish::Debug::Frontend::Plain.new(
        :reader(&reader), :out($sink), :echo-prompt(False));

    my $proto = FakeProto.new;
    $proto.events.push(%(kind => 'exception', thread => 1, message => 'Boom',
                        file => 'x.raku', line => 5, frames => ()));

    my $s = Rakuish::Debug::Session.new(
        :protocol($proto), :frontend($plain), :script('x.raku'));
    my %r = $s.run;

    ok %r<ok>, '异常场景 run 仍正常收束';
    my Str $out = $sink.buf;
    like $out, /'程序异常：Boom'/, '异常事件渲染异常消息';
    like $out, /'未处理异常停下'/, '异常后给出后续命令提示';
}

# ── 场景 3：!cmd-debug 的环境判定与错误文案 ──────────────────────────
{
    my $s = Rakuish::REPL::Session.new;

    my $missing = $s.eval-line('debug no-such-file-xyz.raku');
    nok $missing.ok, '不存在的脚本返回失败';
    is $missing.op // '', 'debug', '失败仍标记 op=debug';
    like ($missing.err // ''), /'脚本不存在'/, '错误文案指出脚本不存在';

    # 1.23.5：引擎模式不再拒绝（输出走 chunk 帧、输入走 input-handler）。
    # 这里用不存在的脚本，让它在脚本解析阶段停下，不真的起 debuggee。
    my $guarded = Rakuish::REPL::Session.new;
    $guarded.chunk-handler = -> Str $ch, Str $text { };
    $guarded.input-handler = -> $msg { '' };
    my $in-engine = $guarded.eval-line('debug no-such-file-xyz.raku');
    nok $in-engine.ok, '引擎模式不存在的脚本仍返回失败';
    like ($in-engine.err // ''), /'脚本不存在'/, '引擎模式走到脚本解析，而不是终端拒绝';
    nok ($in-engine.err // '').contains('终端'), '不再出现「没有可交互终端」';
}

# ── 场景 4：Tui 视图模型（Anolis 可选）────────────────────────────────
{
    my $has = (try { require Anolis; True }) // False;
    if !$has {
        skip 'Anolis 未安装', 13;
    }
    else {
        my $sink = Sink.new;
        my @cmds = ('l');
        my Int $i = 0;
        my &reader = -> { $i < @cmds.elems ?? @cmds[$i++] !! Nil };
        my $tui = Rakuish::Debug::Frontend::Tui.new(
            :reader(&reader), :out($sink), :rows(16), :cols(80), :paint(False));

        ok $tui.available, 'Tui 探测到 Anolis';
        ok $tui.usable, '注入尺寸后 Tui 可用';

        $tui.render-stop(%(
            reason => 'breakpoint', file => 'x.raku', line => 3, thread => 1,
            bp-id => 1, script => 'x.raku',
            source => (
            %(:n(1), :text('my $x = 1;'), :current(False)),
            %(:n(2), :text('say $x;'), :current(False)),
            %(:n(3), :text('done;'), :current(True)),
        ),
            breakpoints    => ('1. x.raku:3',),
            frames         => ('#0 main x.raku:3',),
            locals         => ('$x = 1'),
            'locals-loaded' => True,
        ));

        my Str $text = $tui.screen-text;
        like $text, /'x.raku:3'/, 'Tui 头部显示当前位置';
        like $text, /'my $x = 1;'/, 'Tui 左栏渲染源码';
        like $text, / '>' \s+ '3' \s+ 'done;' /, 'Tui 标记当前行';
        like $text, /'断点'/, 'Tui 右栏有断点区';
        like $text, /'1. x.raku:3'/, 'Tui 渲染断点列表';
        like $text, /'调用栈'/, 'Tui 右栏有调用栈区';
        like $text, /'变量'/, 'Tui 右栏有变量区';
        like $text, /'(dbg) ' /, 'Tui 底部有命令提示符';

        $tui.render-output("hello\n");
        like $tui.screen-text, /'hello'/, 'Tui 底部显示程序输出';

        $tui.note('提示文字');
        like $tui.screen-text, /'提示文字'/, 'Tui 显示状态提示';

        is $tui.read-command, 'l', 'Tui read-command 走注入 reader';
    }
}

# ── 场景 5：live 冒烟（默认跳过）──────────────────────────────────────
{
    my Bool $live = (%*ENV<RAKUISH_DEBUG_LIVE> // '') eq '1';
    if !$live {
        skip 'live 冒烟未开启（设 RAKUISH_DEBUG_LIVE=1 才跑）', 1;
    }
    else {
        my $has = (try { require MoarVM::Remote; True }) // False;
        if !$has {
            skip 'MoarVM::Remote 未安装', 1;
        }
        else {
            my $tmp = $*TMPDIR.add("rakuish-debug-smoke-{$*PID}.raku");
            $tmp.spurt("say 'hi';\n");
            my $ok = (try {
                    my $pr = Rakuish::Debug::Protocol.new(:script($tmp.absolute.Str));
                    $pr.start;
                    my Bool $good = $pr.port >= 47000 && $pr.port <= 47999 && $pr.pid > 0;
                    $pr.stop;
                    $good;
                }) // False;
            $tmp.unlink if $tmp.e;
            ok $ok, 'live：Protocol 能启动 debuggee 并取得端口 / pid';
        }
    }
}

done-testing;
