#!/usr/bin/env raku
use lib 'lib';
use Test;
use JSON::Fast;
use Rakuish::Kernel;
use Rakuish::Kernel::Notebook;
use Rakuish::Eval;
use Rakuish::Eval::Proxy;
use Rakuish::Audit;

# ══════════════════════════════════════════════════════════════════
# 65-notebook-frontend.t —— notebook 协议适配层（0.109.0 / V-300）
# ══════════════════════════════════════════════════════════════════
# 这一层是「Jupyter（或任何前端）↔ Kernel」之间的纯映射：请求 Hash 进，
# 响应 Hash 出。传输（ZMQ）不在这里，所以不带任何 socket 依赖就能测。
#
# 断言分三组：
#   ① kernel_info / execute：语义走 Kernel，`display` 与 `out` 分工明确；
#   ② complete / is_complete / inspect：Jupyter 的三个查询消息；
#   ③ 真实的 `bin/rakuish-notebook` 子进程：ready 帧 + 行协议 + shutdown。

%*ENV<RAKUISH_NO_SNAPSHOT> = '1';

my $engine = Rakuish::Eval::Client.new(:lib($*CWD.add('lib')));
$engine.start;
my $sess = Rakuish::Eval::Proxy.new(:client($engine));
$sess.set-display(True);
my $kernel = Kernel.new(
    :session($sess),
    :audit(Rakuish::Audit.new(:default-origin<notebook>, :enabled(False))),
);
my $front = Rakuish::Kernel::Notebook::Frontend.new(:kernel($kernel));
LEAVE { try { $engine.shutdown } }

# ── 1. kernel_info ─────────────────────────────────────────────────
my %ki = $front.handle(%(op => 'kernel_info'));
is %ki<op>, 'kernel_info', 'op 原样回显';
ok %ki<ok>, 'kernel_info 成功';
is %ki<protocol_version>, '5.3', 'Jupyter 协议版本 5.3';
is %ki<implementation>, 'rakuish', '实现名 rakuish';
is %ki<language_info><name>, 'raku', '语言名 raku';
ok (%ki<implementation_version> // '').chars, '有实现版本';
ok (%ki<banner> // '').contains('Rakuish'), 'banner 带名字';

# ── 2. execute：值 / stdout / 错误 ──────────────────────────────────
my %e1 = $front.handle(%(op => 'execute', code => '1+1'));
ok %e1<ok>, '1+1 成功';
is %e1<code>, 0, '成功格 code=0';
is %e1<execution_count>, 1, 'execution_count 用会话格号';
is %e1<out>, '', '纯表达式没有 stdout';
is %e1<display><content>, '2', 'display 给出值文本';
nok %e1<display><content>.contains('Out['), 'display 不带 Out[n] 标签';
ok %e1<display><formats>.list.grep(* eq 'text').elems, 'display 至少有 text';

my %e2 = $front.handle(%(op => 'execute', code => 'say 7'));
ok %e2<ok>, 'say 成功';
is %e2<out>, "7\n", 'say 的内容进 out（不是 display）';

my %e3 = $front.handle(%(op => 'execute', code => 'my $x = 42'));
ok %e3<ok>, '声明格成功';
my %e4 = $front.handle(%(op => 'execute', code => '$x * 2'));
is %e4<display><content>, '84', '跨格变量在 notebook 路径上也可见';
is %e4<execution_count>, 4, '格号连续（1+1 / say / my / 表达式 = 4）';

my %ee = $front.handle(%(op => 'execute', code => 'die "boom"'));
nok %ee<ok>, '错误格 ok=false';
is %ee<code>, 1, '错误格 code=1';
like %ee<err>, /boom/, 'err 带异常消息';
is %ee<display><meta><kind>, 'error', 'display 标明这是错误';

my %es = $front.handle(%(op => 'execute', code => '! echo hi'));
ok %es<ok>, '`!` 外部命令在 notebook 里也能跑';
like %es<out>, /hi/, '命令输出进 out';

# 空码：合法且不占格号
my Int $before = $sess.index;
my %blank = $front.handle(%(op => 'execute', code => "  \n"));
ok %blank<ok>, '空码不报错';
is %blank<execution_count>, $before, '空码不推进格号';

# silent 原样回显（给前端决定要不要展示）
my %esil = $front.handle(%(op => 'execute', code => '1', silent => True));
ok %esil<silent>, 'silent 标记回显';

# 0.110.0 / V-301：MIME 分档 —— Jupyter 的 execute_result 一次拿全，
# 前端按自己会渲染的类型挑，而不是让内核猜一个。
my %m1 = %e1<display><mime>.Hash;
ok %m1.elems > 0, 'display 带 mime 分档';
is %m1{'text/plain'}, '2', 'text/plain 是值文本';
ok %m1{'text/html'}.contains('<pre'), '标量的 text/html 是 pre 块';
nok %m1{'text/plain'}.contains('Out['), 'text/plain 不带 Out[n]';

my %et = $front.handle(%(op => 'execute',
    code => 'use Rakuish::Data::Table; Rakuish::Data::Table.from-rows([%(name=><a>,n=>1),%(name=><b>,n=>2)])'));
ok %et<ok>, '表格格执行成功';
ok %et<display><formats>.list.grep(* eq 'html').elems, 'formats 含 html';
my %mt = %et<display><mime>.Hash;
ok %mt{'text/html'}.contains('<table'), '表格给真 table 标签';
ok %mt{'text/html'}.contains('</td>'), '单元格也渲染出来';
ok %mt{'application/json'}.starts-with('['), '同时给 application/json';
ok %mt{'text/markdown'}.contains('|'), '同时给 text/markdown';

# ── 3. complete：整行替换口径 ──────────────────────────────────────
my %cp = $front.handle(%(op => 'complete', code => '$x.ab', cursor_pos => 5));
ok %cp<ok>, 'complete 成功';
is %cp<cursor_start>, 0, 'cursor_start 固定 0（候选是整行）';
is %cp<cursor_end>, 5, 'cursor_end 是光标位置';
ok %cp<matches>.list.grep(* eq '$x.abs').elems, '方法补全候选';

# ── 4. is_complete ─────────────────────────────────────────────────
is $front.handle(%(op => 'is_complete', code => 'for 1..3 {') )<status>,
   'incomplete', '未闭合的块判 incomplete';
is $front.handle(%(op => 'is_complete', code => '1+1') )<status>,
   'complete', '完整表达式判 complete';

# ── 5. inspect（Shift+Tab）─────────────────────────────────────────
my %i1 = $front.handle(%(op => 'inspect', code => 'Int', cursor_pos => 3));
ok %i1<found>, '内置类型能找到';
like %i1<text>, /Int/, '文本里带类型名';

my %i2 = $front.handle(%(op => 'inspect', code => '$x', cursor_pos => 2));
ok %i2<found>, '本会话变量能找到';
like %i2<text>, /42/, '文本里带值摘要';

my %i3 = $front.handle(%(op => 'inspect', code => '$nope', cursor_pos => 5));
nok %i3<found>, '不存在的变量 found=false';

# ── 6. 未知 op 不炸 ────────────────────────────────────────────────
my %bad = $front.handle(%(op => 'wat'));
nok %bad<ok>, '未知 op 返回失败';
ok %bad<error>.contains('未知 op'), '错误里说清楚是未知 op';

# ── 7. 真实子进程：ready 帧 + 行协议 ───────────────────────────────
my $proc = Proc::Async.new($*EXECUTABLE.Str, '-Ilib', 'bin/rakuish-notebook', :w, :r);
my @frames;
my $lines-done = Promise.new;
$proc.stdout.lines.tap(-> $l { @frames.push($l) }, done => { $lines-done.keep });
my $p = $proc.start;
$proc.say(to-json(%(op => 'execute', code => '40 + 2'), :!pretty));
$proc.say(to-json(%(op => 'shutdown'), :!pretty));
$proc.close-stdin;
await $p;
await $lines-done;

ok @frames.elems >= 3, "子进程输出 ready + 响应 + shutdown（{@frames.elems} 帧）";
my %ready = (try { from-json(@frames[0]) }) // %();
is %ready<event>, 'ready', '第一帧是 ready';
is %ready<language>, 'raku', 'ready 带 language';
ok %ready<version>:exists, 'ready 带版本';

my %rep = (try { from-json(@frames[1]) }) // %();
ok %rep<ok>, '子进程执行 40 + 2 成功';
is %rep<display><content>, '42', 'display 值正确';
is %rep<execution_count>, 1, '子进程会话格号从 1 开始';

my %bye = (try { from-json(@frames[2]) }) // %();
is %bye<op>, 'shutdown', '最后一帧是 shutdown';

# ── 8. 适配层收尾 ──────────────────────────────────────────────────
ok $front.handle(%(op => 'shutdown'))<ok>, 'Frontend 的 shutdown 幂等';

done-testing;
