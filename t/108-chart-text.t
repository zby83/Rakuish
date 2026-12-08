use Test;
use Rakuish::Sys;
use Rakuish::Chart;
use Rakuish::Data::Table;
use Rakuish::DSL;

# t/108 —— 1.9.0 / V-402 + 1.13.0 / V-405：chart 的终端文本图。
# bar / hist 优先走 Terminal::QuickCharts（真柱状图）；line / scatter 仍用
# Text::Plot。两者都是可选依赖：没装时只跳过渲染断言，plumbing 照测。

my $has-tp = False;
try { require Text::Plot; $has-tp = True; CATCH { default { } } }
note "Text::Plot available: $has-tp";

my $has-qc = False;
try { require Terminal::QuickCharts; $has-qc = True; CATCH { default { } } }
note "Terminal::QuickCharts available: $has-qc";

# 缺 Text::Plot 时 chart-text-run 仍返回 type/points 等元数据，但 ok=False；
# 这里按环境分别断言，避免「没装可选依赖」被误判成功能坏了。
sub check-run(%r, Str $label) {
    if $has-tp {
        ok %r<ok>, "{$label}：ok";
    }
    else {
        nok %r<ok>, "{$label}：缺 Text::Plot 时明确失败";
        ok (%r<error> // '').contains('Text::Plot'),
            "{$label}：提示安装 Text::Plot";
    }
}

# ── §1 纯数值数组：x 退化为行号，默认 bar 走柱状图 ───────────────────
{
    my %r = chart-text-run([10, 20, 30, 40]);
    is %r<points>, 4, '数值数组：4 个点';
    is %r<numeric-x>, False, '纯数值数组没有数值 x 列';
    is %r<type>, 'bar', '默认类型 bar';
    if $has-qc {
        ok %r<ok>, '数值数组：ok（QuickCharts）';
        is %r<renderer>, 'quickcharts', '数值数组：走 QuickCharts 柱状图';
        like %r<text>, /'█'/, '文本里有柱块';
        like %r<text>, /'40' $/, '柱右侧带数值';
    }
    elsif $has-tp {
        ok %r<ok>, '数值数组：ok（Text::Plot 回落）';
        is %r<renderer>, 'text-plot', '数值数组：回落 Text::Plot';
        like %r<text>, /\*/, '文本里有绘图点';
    }
    else {
        nok %r<ok>, '数值数组：两个文本后端都缺时明确失败';
        skip 'Terminal::QuickCharts / Text::Plot 都未安装', 2;
    }
}

# ── §2 hist：分箱后画计数柱 ──────────────────────────────────────────
{
    my %r = chart-text-run([1, 1, 2, 3, 3, 3, 4], :type<hist>);
    is %r<type>, 'hist', 'hist：类型回显';
    is %r<points>, 7, 'hist：7 个数据点';
    if $has-qc {
        ok %r<ok>, 'hist：ok（QuickCharts）';
        is %r<renderer>, 'quickcharts', 'hist：走 QuickCharts';
        like %r<text>, /'█'/, 'hist：有计数柱';
    }
    elsif $has-tp {
        ok %r<ok>, 'hist：ok（Text::Plot 回落）';
        is %r<renderer>, 'text-plot', 'hist：回落 Text::Plot';
        like %r<text>, /\*/, 'hist：有柱子';
    }
    else {
        nok %r<ok>, 'hist：两个文本后端都缺时明确失败';
        skip 'Terminal::QuickCharts / Text::Plot 都未安装', 2;
    }
}

# ── §3 行数组：显式数值 x / y ────────────────────────────────────────
{
    my $d = [{x => 1, y => 2}, {x => 2, y => 5}, {x => 3, y => 9}];
    my %r = chart-text-run($d, :type<line>, :x<x>, :y<y>);
    check-run(%r, '行数组');
    is %r<xcol>, 'x', '行数组：x 列回显';
    is %r<ycol>, 'y', '行数组：y 列回显';
    is %r<numeric-x>, True, '行数组：数值 x';
    is %r<points>, 3, '行数组：3 个点';
}

# ── §4 分类 x：文本图退化成行号但不报错 ──────────────────────────────
{
    my $d = [{name => 'a', v => 1}, {name => 'b', v => 2}];
    my %r = chart-text-run($d, :x<name>, :y<v>);
    if $has-qc || $has-tp {
        ok %r<ok>, '分类 x：ok';
    }
    else {
        nok %r<ok>, '分类 x：两个文本后端都缺时明确失败';
    }
    is %r<numeric-x>, False, '分类 x：非数值轴';
    is %r<xcol>, 'name', '分类 x：列名回显';
}

# ── §5 Table 与 limit ───────────────────────────────────────────────
{
    my $t = Rakuish::Data::Table.from-rows([
        {name => 'a', n => 1}, {name => 'b', n => 2}, {name => 'c', n => 3},
    ]);
    my %r = chart-text-run($t, :x<name>, :y<n>, :limit(2));
    if $has-qc || $has-tp {
        ok %r<ok>, 'Table：ok';
    }
    else {
        nok %r<ok>, 'Table：两个文本后端都缺时明确失败';
    }
    is %r<points>, 2, 'Table：limit 截到 2 行';
    is %r<limit>, 2, 'Table：limit 回显';
}

# ── §6 错误路径（不需要 Text::Plot）──────────────────────────────────
{
    my %bad = chart-text-run([1, 2], :type<pie>);
    nok %bad<ok>, '非法类型：失败';
    like %bad<error>, /'不支持的类型'/, '非法类型：错误文案';

    my %scalar = chart-text-run(42);
    nok %scalar<ok>, '标量输入：失败';
}

# ── §7 DSL：chart($data, :text) 返回 ASCII 字符串 ────────────────────
{
    if $has-qc {
        my $out = chart([1, 2, 3], :text);
        ok $out ~~ Str, 'DSL：返回 Str';
        like $out, /'█'/, 'DSL：文本里有柱块';
    }
    elsif $has-tp {
        my $out = chart([1, 2, 3], :text);
        ok $out ~~ Str, 'DSL：返回 Str';
        like $out, /\*/, 'DSL：文本里有绘图点';
    }
    else {
        skip 'Terminal::QuickCharts / Text::Plot 都未安装', 2;
    }

    dies-ok { chart([1, 2], :text, :type<pie>) }, 'DSL：非法类型抛错';
}

done-testing;
