use Test;
use Rakuish::Sys;
use Rakuish::REPL::Session;
use Rakuish::Chart;

# t/106 —— 1.7.0 / V-400：chart 命令与 Rakuish::Chart 渲染层。
# 渲染层是纯函数，直接断言 SVG / HTML 结构；命令层用临时会话跑端到端。

my $base = $*TMPDIR.IO.add("rakuish-chart-{$*PID}");
$base.mkdir;
LEAVE {
    try {
        my $cdir = $base.add('.rakuish-charts');
        $cdir.dir>>.unlink if $cdir.d;
        $cdir.rmdir if $cdir.d;
        $base.dir>>.unlink;
        $base.rmdir;
    }
}

# ── §1 渲染层：四种类型 + XML 转义 + num-of ──────────────────────────

my $bar = chart-svg(<a b c>, (1, 3, 2), :title('T & <x>'));
ok $bar.starts-with('<svg'), 'SVG 根元素';
ok $bar.contains('T &amp; &lt;x&gt;'), '标题 / 标签做 XML 转义';
is $bar.comb('<rect x=').elems, 3, '柱状图每行一根柱子';
like $bar, /'</svg>'$/, 'SVG 正确闭合';

my $line = chart-svg((1, 2, 3), (5, 6, 7), :type<line>, :numeric-x);
ok $line.contains('<path'), '折线图有 path';
ok $line.contains('<circle'), '折线图有数据点';

my $sc = chart-svg(<a b>, <2 4>, :type<scatter>);
ok $sc.contains('#e15759'), '散点图使用散点颜色';

my $hist = chart-svg(<x>, (1, 1, 2, 3, 5, 8), :type<hist>, :bins(3));
is $hist.comb('<rect x=').elems, 3, '直方图按 --bins 分箱';
ok $hist.contains('['), '直方图带分箱标签';

my $html = chart-html(<a>, (1,), :title('t'));
ok $html.starts-with('<!DOCTYPE html>'), 'HTML 有 doctype';
ok $html.contains('<svg'), 'HTML 内联 SVG';
ok $html.contains('</html>'), 'HTML 正确闭合';

ok num-of('3.5').defined, 'num-of 解析小数';
ok num-of('-2e3').defined, 'num-of 解析科学计数';
ok num-of(42).defined, 'num-of 接受数值';
nok num-of('abc').defined, 'num-of 拒绝文本';
nok num-of('').defined, 'num-of 拒绝空串';
nok num-of(Any).defined, 'num-of 拒绝未定义';

# ── §2 命令层：临时会话 ─────────────────────────────────────────────

$base.add('sales.csv').spurt(
    "month,amount,region\n"
    ~ "2026-01,120,east\n2026-02,180,east\n"
    ~ "2026-03,90,west\n2026-04,240,west\n2026-05,oops,east\n");
$base.add('props.json').spurt('[{"name":"a","v":1},{"name":"b","v":2}]');
$base.add('obj.json').spurt('{"a":1}');

my $sys = Rakuish::Sys.new(:root($base), :cwd($base));
my $s = Rakuish::REPL::Session.new(:sys($sys));

like $s.eval-line('help chart').out, /'--type'/, 'help chart 有用法文本';

my $r = $s.eval-line('chart --no-open sales.csv');
ok $r.ok, 'chart 基本调用成功';
ok $r.out.contains('已生成图表'), '成功输出带摘要';
ok $r.out.contains('跳过非数值: 1'), '报告跳过的非数值行';
ok $r.value.IO.is-absolute, 'value 是绝对路径';
ok $r.value.IO.e, '默认输出文件存在';
ok $r.value.Str.contains('.rakuish-charts'), '默认落在 .rakuish-charts';
is $r.value.IO.slurp.comb('<rect x=').elems, 4, '默认 bar：4 个有效数据点';

my $rl = $s.eval-line('chart --type line --x month --y amount --no-open --out line.html sales.csv');
ok $rl.ok, 'line 生成成功';
ok $base.add('line.html').slurp.contains('<path'), 'line 输出含 path';

my $rh = $s.eval-line('chart --type hist --y amount --bins 2 --no-open --out hist.html sales.csv');
ok $rh.ok, 'hist 生成成功';
is $base.add('hist.html').slurp.comb('<rect x=').elems, 2, '--bins 2 画 2 个分箱';

my $rs = $s.eval-line('chart --type scatter --x region --y amount --no-open --out sc.html sales.csv');
ok $rs.ok, 'scatter 生成成功';
ok $base.add('sc.html').slurp.contains('<circle'), 'scatter 输出含点';

my $rj = $s.eval-line('chart --no-open --out json.html props.json');
ok $rj.ok, 'JSON 表格生成成功';
is $base.add('json.html').slurp.comb('<rect x=').elems, 2, 'JSON 两行两根柱子';

my $rlim = $s.eval-line('chart --no-open --limit 2 --out lim.html sales.csv');
ok $rlim.ok, '--limit 生成成功';
is $base.add('lim.html').slurp.comb('<rect x=').elems, 2, '--limit 2 只画 2 个点';
like $rlim.out, /'只取了前 2 行'/, '--limit 输出截断提示';

# ── §2.5 1.10.0 / V-403：后端选路（CLI）─────────────────────────────
my $rsvg = $s.eval-line('chart --to svg --no-open --out cli.svg sales.csv');
ok $rsvg.ok, '--to svg 生成成功';
ok $base.add('cli.svg').slurp.starts-with('<svg'), '--to svg 落盘为 SVG';
like $rsvg.out, /'后端: native'/, '成功信息带后端';

my $rdef = $s.eval-line('chart --no-open --out def.html sales.csv');
ok $rdef.out.contains('格式: text/html · 后端: native'), '默认仍是 html + native';

my $rbad = $s.eval-line('chart --to png --backend gnuplot --no-open --out cli-png.png sales.csv');
ok !$rbad.ok || $rbad.out.contains('后端: gnuplot'), '显式 gnuplot 不静默降级';
nok $base.add('cli-png.png').e, '失败时不产出文件冒充 png' unless $rbad.ok;

# 1.11.0 / V-404：terminal / plotext 两个 dumb 后端，缺依赖时按契约报错。
my $r-nope = $s.eval-line('chart --backend nope --no-open sales.csv');
nok $r-nope.ok, '未知后端名被拒绝';
like $r-nope.err, /'不支持的后端'/, '未知后端错误文案可读';

my $has-tp = try { require Text::Plot; True } // False;
my $r-term = $s.eval-line('chart --to dumb --backend terminal --no-open sales.csv');
if $has-tp {
    ok $r-term.ok, '--backend terminal 生成成功';
    like $r-term.out, /'后端: terminal'/, 'terminal 成功信息带后端名';
}
else {
    nok $r-term.ok, '缺 Text::Plot 时 terminal 明确失败';
    like $r-term.err, /'Text::Plot'/, 'terminal 失败提示装 Text::Plot';
}

my $r-plx = $s.eval-line('chart --to dumb --backend plotext --no-open sales.csv');
ok $r-plx.ok || $r-plx.err.contains('plotext'), 'plotext 可用则成功，否则提示缺 plotext';

# 1.13.0 / V-405：quickcharts 只做 bar / hist 的 dumb。
my $has-qc = try { require Terminal::QuickCharts; True } // False;
my $r-qc = $s.eval-line('chart --to dumb --backend quickcharts --no-open sales.csv');
if $has-qc {
    ok $r-qc.ok, '--backend quickcharts 生成成功';
    like $r-qc.out, /'后端: quickcharts'/, 'quickcharts 成功信息带后端名';
}
else {
    nok $r-qc.ok, '缺 Terminal::QuickCharts 时 quickcharts 明确失败';
    like $r-qc.err, /'quickcharts'/, 'quickcharts 失败信息点名后端';
}

# ── §3 错误路径 ─────────────────────────────────────────────────────

my $r1 = $s.eval-line('chart --no-open nope.csv');
nok $r1.ok, '缺文件报错';
like $r1.err, /'不存在'/, '缺文件错误信息可读';

my $r2 = $s.eval-line('chart --no-open --y nosuch sales.csv');
nok $r2.ok, '未知列报错';
like $r2.err, /'未知列'/, '未知列错误信息可读';

my $r3 = $s.eval-line('chart --type pie sales.csv');
nok $r3.ok, '非法类型报错';
like $r3.err, /'不支持的类型'/, '非法类型错误信息可读';

my $r4 = $s.eval-line('chart --no-open obj.json');
nok $r4.ok, '非表格 JSON 报错';
like $r4.err, /'表格'/, '非表格错误信息可读';

done-testing;
