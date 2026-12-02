use Test;
use Rakuish::Py;
use Rakuish::REPL::Session;
use Rakuish::Display;
use Rakuish::Result;

# 101-charts.t —— 图表生态（0.161.0 / V-370 / ADR-0076）
#
# 要证的不是「能出 PNG」，而是**能接上生态**：
#   · matplotlib：图形对象 → PNG（savefig 是它自己的出口，不在 Jupyter 协议里）
#   · plotly / altair / bokeh 这类：走 Jupyter 的显示协议（_repr_mimebundle_ /
#     _repr_html_ …），于是**不用为每个库写适配器**
#   · 两条路都落到同一件事：一个 mime → 文本的字典，交给 Display::Bundle 的
#     extra-mime（ADR-0048 的线上 mime 协议），notebook 里直接可见
#
# 没有 Python 3 时整份 skip；没有 matplotlib / plotly 时按段 skip，绝不红。

unless py-available() {
    skip '找不到 Python 3（RAKUISH_PY 可指定解释器），跳过图表测试', 24;
    done-testing;
    exit 0;
}

my $s = Rakuish::REPL::Session.new(:!tty);
sub run(Str $line) { $s.eval-line($line) }

# ── 结构不变量：先钉住三条约定 ─────────────────────────────────────
{
    my Str $worker = worker-script().slurp;
    my Str $py = $*CWD.add('lib/Rakuish/Py.rakumod').slurp;
    my Str $sess = $*CWD.add('lib/Rakuish/REPL/Session.rakumod').slurp;

    ok $worker.contains('MPLBACKEND'), 'worker 把 matplotlib 后端压到 Agg（不开窗口）';
    ok $worker.contains('_repr_mimebundle_'), '按 Jupyter 协议问 mime（不写每库适配器）';
    ok $worker.contains('mime-out'), 'mime 包有独立 op';
    ok $py.contains('class MimeBundle'), 'Raku 侧有 MimeBundle';
    ok $py.contains('method to-mime'), 'MimeBundle 走 to-mime（接 Display 的 extra-mime）';
    ok $sess.contains('!py-mime'), '命令层有 --mime 实现';
    my $help = run('py --help');
    like $help.out, /'py --mime'/, 'py --help 里写了 --mime';
    like $help.out, /'plt.gcf()'/, 'py --help 里给了 matplotlib 的取图写法';
}

# ── matplotlib：图形对象 → PNG → mime ──────────────────────────────
my Bool $have-mpl = run('py import matplotlib; matplotlib.use("Agg")').ok
                 && run('py import matplotlib.pyplot as plt').ok;

if !$have-mpl {
    skip '没有 matplotlib，跳过绘图段', 10;
}
else {
    my $mk = run('py fig, ax = plt.subplots(figsize=(2,1)); ax.plot([1,2,3],[1,4,9]); ax.set_title("t")');
    ok $mk.ok, '建图语句成功（eval 失败自动改 exec）';

    my $direct = run('py plt.gcf()');
    ok $direct.ok, 'py plt.gcf() 直接可用（不可 JSON 化 → 自动落到图像）';
    if $direct.ok {
        is $direct.value.mime, 'image/png', '拿回的是 PNG';
        ok $direct.value.bytes > 1000, "PNG 不是空壳（{$direct.value.bytes} 字节）";
    }
    else {
        skip 'py plt.gcf() 没成功，跳过图像值断言', 2;
    }

    my $flag = run('py --image plt.gcf()');
    ok $flag.ok, 'py --image plt.gcf() 成功';
    is $flag.value.mime, 'image/png', '--image 也是 PNG';

    # 同一张图走 mime 包：PNG 只是其中一档
    my $bundle = run('py --mime fig');
    ok $bundle.ok, 'py --mime fig 成功';
    ok $bundle.value.to-mime<image/png>.defined, 'MimeBundle 里有 image/png';

    # 画完但表达式不是图：报错里要给出下一步（诊断而不是魔法）
    my $plot-call = run('py ax.plot([0,1],[0,1])');
    nok $plot-call.ok, 'ax.plot(...) 的返回值（Line2D 列表）确实拿不回来';
    like $plot-call.err, /'不可 JSON 化'/, '失败理由仍是那条硬契约';
}

# ── plotly：Jupyter 协议的收益（不用写适配器）────────────────────────
my Bool $have-plotly = run('py import plotly').ok;
if !$have-plotly {
    skip '没有 plotly，跳过 mime 协议段', 6;
}
else {
    my $mk = run('py from plotly import graph_objects as go; pf = go.Figure(go.Scatter(x=[1,2], y=[3,4]))');
    ok $mk.ok, '建 plotly 图成功';

    my $b = run('py --mime pf');
    ok $b.ok, 'py --mime pf 成功（plotly 不在 savefig 语义里，靠 _repr_html_）';
    ok $b.value.to-mime<text/html>.defined, 'MimeBundle 里有 text/html';
    like $b.value.to-mime<text/html>, /'<div'/, '是 HTML 片段而不是空串';

    my $auto = run('py pf');
    ok $auto.ok, '默认形态也能落到 mime 包（回退链最后一档）';
    ok $auto.value.to-mime<text/html>.defined, '默认形态拿到的也是 mime 包';

    # 交给展示层：extra-mime 里有 text/html，终端那条仍是摘要
    my %wire = bundle-from(Result.new(:ok, :op<py>, :value($auto.value))).to-hash(:mime);
    # 注意：%h<'a/b'> 是**切片**（返回 List），键带斜杠时用 %h<a/b> 直接查。
    ok %wire<mime><text/html>.defined, '走完 bundle → wire，mime 字典里有 text/html';
}

run('py --close');
done-testing;
