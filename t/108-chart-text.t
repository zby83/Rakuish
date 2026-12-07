use Test;
use Rakuish::Sys;
use Rakuish::Chart;
use Rakuish::Data::Table;
use Rakuish::DSL;

# t/108 —— 1.9.0 / V-402：chart 的终端文本图（Text::Plot，可选依赖）。
# Text::Plot 不是硬依赖：没装的机器上只跳过渲染断言，plumbing 与错误路径照测。

my $has-tp = False;
try { require Text::Plot; $has-tp = True; CATCH { default { } } }
note "Text::Plot available: $has-tp";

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

# ── §1 纯数值数组：x 退化为行号，默认 bar 走点图 ─────────────────────
{
    my %r = chart-text-run([10, 20, 30, 40]);
    check-run(%r, '数值数组');
    is %r<points>, 4, '数值数组：4 个点';
    is %r<numeric-x>, False, '纯数值数组没有数值 x 列';
    is %r<type>, 'bar', '默认类型 bar';
    if $has-tp {
        ok %r<text>.chars > 0, '文本非空';
        like %r<text>, /\*/, '文本里有绘图点';
    }
    else {
        skip 'Text::Plot 未安装', 2;
    }
}

# ── §2 hist：Text::Plot 自动分箱 ──────────────────────────────────────
{
    my %r = chart-text-run([1, 1, 2, 3, 3, 3, 4], :type<hist>);
    check-run(%r, 'hist');
    is %r<type>, 'hist', 'hist：类型回显';
    is %r<points>, 7, 'hist：7 个数据点';
    if $has-tp {
        like %r<text>, /\*/, 'hist：有柱子';
    }
    else {
        skip 'Text::Plot 未安装', 1;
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
    check-run(%r, '分类 x');
    is %r<numeric-x>, False, '分类 x：非数值轴';
    is %r<xcol>, 'name', '分类 x：列名回显';
}

# ── §5 Table 与 limit ───────────────────────────────────────────────
{
    my $t = Rakuish::Data::Table.from-rows([
        {name => 'a', n => 1}, {name => 'b', n => 2}, {name => 'c', n => 3},
    ]);
    my %r = chart-text-run($t, :x<name>, :y<n>, :limit(2));
    check-run(%r, 'Table');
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
    if $has-tp {
        my $out = chart([1, 2, 3], :text);
        ok $out ~~ Str, 'DSL：返回 Str';
        like $out, /\*/, 'DSL：文本里有绘图点';
    }
    else {
        skip 'Text::Plot 未安装', 2;
    }

    dies-ok { chart([1, 2], :text, :type<pie>) }, 'DSL：非法类型抛错';
}

done-testing;
