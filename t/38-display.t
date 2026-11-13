use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Display;
use Rakuish::Data::Table;
use Rakuish::Sandbox;
use Rakuish::Agent;
use Rakuish::Kernel;
use Rakuish::REPL::Session;

# 0.78.0 / ADR-0016：DisplayBundle（V-184）、Agent display（V-186）、
# Kernel op 通道（V-186）。重点在**降级要如实**：拿不到 markdown 就给 text，
# 但 `format` 字段必须说明实际给的是哪一种，不能骗客户端。

my $dir = $*TMPDIR.IO.add("rakuish-display-{$*PID}");
$dir.mkdir;
$dir.add('a.txt').spurt("hello\n");
$dir.add('b.txt').spurt("world\n");
LEAVE {
    try { $dir.add('a.txt').unlink };
    try { $dir.add('b.txt').unlink };
    try { $dir.rmdir };
}

sub R(Bool :$ok = True, Int :$code = 0, :$value, Str :$out = '', Str :$err = '',
      Str :$op = 'eval' --> Rakuish::Result::Result) {
    Rakuish::Result::Result.new(:$ok, :$code, :$value, :$out, :$err, :$op);
}

my $table = Rakuish::Data::Table.from-rows(
    [{ name => 'a', n => 1 }, { name => 'b', n => 2 }]);

# ── 一、各类内容的 kind 与格式可用性 ─────────────────────────────────
my %cases = (
    table   => (R(:value($table)),                              'table'),
    records => (R(:value([{ a => 1 }, { a => 2 }])),            'records'),
    paths   => (R(:value(<x.txt y.txt>.map({ $_.IO }).List)),   'paths'),
    rows    => (R(:value(<x y>.List)),                          'rows'),
    record  => (R(:value({ K => 'v' })),                        'record'),
    scalar  => (R(:value(42)),                                  'scalar'),
    text    => (R(:out("line1\nline2\n")),                      'text'),
    error   => (R(:!ok, :code(1), :err('boom')),                'error'),
    empty   => (R(),                                            'empty'),
);

for %cases.keys.sort -> $k {
    my ($res, $want) = %cases{$k}.list;
    my $b = bundle-from($res);
    is $b.meta<kind>, $want, "$k 的 kind = $want";
    ok $b.text.defined, "$k 有 text";
    nok $b.text.contains("\e["), "$k 的 text 不含 ANSI";
    is $b.available[0], 'text', "$k 至少可用 text";
}

# 表格类：markdown + json 都可用；两列标题必须在 markdown 里出现。
my $tb = bundle-from(R(:value($table)));
ok $tb.has('markdown'), 'table 提供 markdown';
ok $tb.has('json'), 'table 提供 json';
ok $tb.markdown.contains('| n | name |'), 'markdown 有表头（列序按 Table 的规范序）';
is $tb.json.elems, 2, 'json 是行数组（不是 Result 外壳）';
nok $tb.json[0]<ok>:exists, 'json 不含 ok/code 这类外壳字段';

# 标量：只有 text + json，没有 markdown。
my $sc = bundle-from(R(:value(42)));
nok $sc.has('markdown'), '标量不提供 markdown';
ok $sc.has('json'), '标量提供 json';

# 错误：只有 text，且 text 就是错误信息。
my $er = bundle-from(R(:!ok, :code(3), :err('  boom  ')));
is $er.text, 'boom', '错误 text 去空白';
nok $er.has('markdown'), '错误不提供 markdown';
is $er.meta<code>, 3, '错误保留 code';

# ── 二、协商与降级 ───────────────────────────────────────────────────
is $tb.pick(['markdown', 'text']), 'markdown', '按客户端偏好顺序挑';
is $tb.pick(['html', 'markdown']), 'markdown', '跳过不支持的格式';
is $sc.pick(['markdown', 'text']), 'text', '标量降级到 text';
is $sc.render('markdown'), $sc.text, 'render 未知/缺失格式回退 text（不抛）';
is $tb.render('json').substr(0, 1), '[', 'render json 是 JSON 文本';
ok $tb.render('html').chars > 0, 'render 完全不认识的格式也给 text';

my %wire = $tb.to-hash(:format<markdown>);
is %wire<format>, 'markdown', 'wire 里 format 说明实际格式';
is %wire<content>, $tb.markdown, 'wire 的 content 就是选中那份';
ok %wire<formats>.elems == 3, 'wire 列出所有可用格式';

my %wire2 = $sc.to-hash(:format<markdown>);
is %wire2<format>, 'text', '降级时 format 如实写 text';
is %wire2<content>, '42', '降级后仍是能显示的内容';

# ── 三、截断：max-rows 要能被看见 ────────────────────────────────────
# 注意 `{ n => $_ }` 在 map 块里是 Pair，不是 Hash —— 必须写 %( ... )，
# 否则 from-rows 只认出一行（这个坑在写测试时踩过一次）。
my $big = Rakuish::Data::Table.from-rows((1..50).map({ %(n => $_) }).List);
my $tb2 = bundle-from(R(:value($big)), :max-rows(3));
is $tb2.meta<rows>, 50, 'meta 报总行数';
ok $tb2.meta<truncated>, '超过 max-rows 时标 truncated';
nok bundle-from(R(:value($big)), :max-rows(100)).meta<truncated>:exists,
    '未超限时不标 truncated';

# ── 四、Kernel：present / bundle / op 通道 ───────────────────────────
my $kb = Rakuish::Kernel.new(:session(Rakuish::REPL::Session.new));
my $kres = $kb.execute(Request.new(
    :kind<source>, :payload('40 + 2'), :origin<human>));
my $kbd = $kb.bundle($kres);
is $kbd.meta<kind>, 'scalar', 'Kernel.bundle 走同一个构造器';
my %ph = $kb.present($kres, :format<markdown>);
is %ph<format>, 'text', '标量要 markdown 时降级并标注';
is %ph<content>, '42', 'present 内容正确';

my $cap = $kb.execute(Request.new(
    :kind<op>, :payload(%(op => 'capabilities'))));
ok $cap.ok, 'op 通道：capabilities 可用';
ok $cap.value<formats>.elems == 3, 'capabilities 报送格式';
ok $cap.value<kinds>.elems == 9, 'capabilities 报送 kind';
ok $cap.value<ops>.first({ $_ eq 'capabilities' }).defined,
    'capabilities 在 ops 清单里';

my $unk = $kb.execute(Request.new(
    :kind<op>, :payload(%(op => 'rm'))) );
is $unk.code, 501, '其余 op 仍明确 501（不伪装空成功）';
nok $unk.ok, '501 是失败';

my $np = $kb.execute(Request.new(:kind<op>, :payload('ls')));
is $np.code, 2, 'op 的 payload 必须是 Hash';
my $nm = $kb.execute(Request.new(:kind<op>, :payload(%())));
is $nm.code, 2, 'op 缺少 payload<op> → 2';

# allow-ops 收紧：只放行 capabilities 时，别的 op 一律 403 而不是 501。
my $kb2 = Rakuish::Kernel.new(
    :session(Rakuish::REPL::Session.new),
    :policy(Policy.new(:allow-ops(<capabilities>))));
my $blocked = $kb2.execute(Request.new(
    :kind<op>, :payload(%(op => 'exec'))));
is $blocked.code, 403, '不在 allow-ops 里的 op → 403';
ok $kb2.execute(Request.new(
    :kind<op>, :payload(%(op => 'capabilities')))).ok,
    'allow-ops 里有的仍可执行';

# ── 五、Agent：每条回复带 display ────────────────────────────────────
my $sb = Rakuish::Sandbox.new(:root($dir), :token('display-token'), :max-rows(2));
my $ag = Rakuish::Agent.new(:sandbox($sb));
sub acall(*%req) {
    from-json($ag.handle-line(to-json({ token => 'display-token', |%req }, :!pretty)));
}

my %ls = acall(id => 1, op => 'list_dir', path => $dir.Str);
ok %ls<display>:exists, '回复带 display';
is %ls<display><meta><kind>, 'rows', 'list_dir 的 kind 是 rows';
is %ls<display><format>, 'text', '默认给 text';
ok %ls<display><formats>.first({ $_ eq 'markdown' }).defined,
    'rows 类内容声称支持 markdown';

my %lsmd = acall(id => 2, op => 'list_dir', path => $dir.Str, format => 'markdown');
is %lsmd<display><format>, 'markdown', '请求 markdown 时给 markdown';
ok %lsmd<display><content>.contains('- '), 'markdown 内容是列表项';

my %err = acall(id => 3, op => 'stat', path => $dir.add('nope').Str);
nok %err<ok>, '不存在的路径失败';
is %err<display><meta><kind>, 'error', '失败回复的 kind 是 error';
is %err<display><format>, 'text', '失败只给 text';

my %cap2 = acall(id => 4, op => 'capabilities');
ok %cap2<ok>, 'Agent 的 capabilities 可用';
ok %cap2<value><ops>.first({ $_ eq 'capabilities' }).defined,
    'Agent capabilities 列出自身 op';
ok %cap2<value><limits><max-rows>.defined, 'capabilities 报限额';

# 认证失败也要带 display（前端不该为了显示错误再去特判协议）。
my %na = from-json($ag.handle-line(to-json(%(id => 5, op => 'capabilities'))));
is %na<code>, 401, '无 token 被拒';
ok %na<display>:exists, '拒绝的回复也有 display';
is %na<display><meta><kind>, 'error', '拒绝的 display 是 error';

# ── 六、不变式：display 不改既有键 ──────────────────────────────────
ok %ls<ok>, '既有 ok 键仍在';
ok %ls<value>.defined, '既有 value 键仍在';
is %ls<display><meta><op>, 'list_dir', 'display 记录 op 便于核对';

done-testing;
