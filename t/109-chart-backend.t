use Test;
use Rakuish::Sys;
use Rakuish::Chart;
use Rakuish::Chart::Backend;

# t/109 —— 1.10.0 / V-403 + 1.11.0 / V-404 + 1.13.0 / V-405：图表后端选路层。
# 只断言「选路契约」，不要求 gnuplot / matplotlib / plotext / Text::Plot 真装：
#   · native 永远在，html / svg 一定选得出来；
#   · 显式指定不存在 / 不可用的后端要**报错**，不许静默回退；
#   · dumb 的 auto 顺序是 terminal > gnuplot > plotext，实测命中谁就断言谁；
#   · chart-run 新增 format / backend 字段，旧字段一个不少。

my $base = $*TMPDIR.IO.add("rakuish-chart-be-{$*PID}");
$base.mkdir;
LEAVE {
    try {
        $base.dir>>.unlink if $base.d;
        $base.rmdir        if $base.d;
    }
}

# 与 t/106 一致：把 Sys 的根/工作目录都钉在临时目录里，路径才可解析。
my $sys = Rakuish::Sys.new(:root($base), :cwd($base));

# ── §1 注册表 ────────────────────────────────────────────────────────
my @names = backend-names.List;
ok @names.first('native').defined, 'native 后端已注册';
ok @names.first('terminal').defined, 'terminal（纯 Raku）后端已注册';
ok @names.first('plotext').defined, 'plotext 后端已注册';
ok @names.first('quickcharts').defined, 'quickcharts（Terminal::QuickCharts）后端已注册';

my Str $sum = backend-summary();
ok $sum.contains('native'), 'backend-summary 列出 native';
ok $sum.contains('['), 'backend-summary 带能力位';

my $nat = backend-of('native');
ok $nat.defined, 'backend-of 能查到 native';
ok $nat.capabilities<type>.keys.elems > 0, 'native 有能力位';

# ── §2 auto 选路 ─────────────────────────────────────────────────────
my %spec = %( type => 'bar', xs => <a b c>, ys => (1, 3, 2) );

my $bk = pick-backend(%spec, :to<svg>, :want<auto>);
is $bk.name, 'native', 'auto + svg 命中 native';

my $bk-html = pick-backend(%spec, :to<html>, :want<auto>);
is $bk-html.name, 'native', 'auto + html 命中 native';

# ── §3 显式选择：未知 / 不支持 / 不可用都要失败 ──────────────────────
throws-like { pick-backend(%spec, :to<html>, :want<nope>) },
            Exception, '未知后端直接失败';

throws-like { pick-backend(%spec, :to<dumb>, :want<native>) },
            Exception, 'native 不支持 dumb，显式指定要失败而不是换后端';

throws-like { pick-backend(%spec, :to<svg>, :want<terminal>) },
            Exception, 'terminal 只做 dumb，显式要 svg 失败';
throws-like { pick-backend(%spec, :to<html>, :want<plotext>) },
            Exception, 'plotext 只做 dumb，显式要 html 失败';
throws-like { pick-backend(%spec, :to<svg>, :want<quickcharts>) },
            Exception, 'quickcharts 只做 dumb，显式要 svg 失败';

my $gp   = backend-of('gnuplot');
my $term = backend-of('terminal');
my $plx  = backend-of('plotext');
if $gp.defined && !$gp.available {
    throws-like { pick-backend(%spec, :to<png>, :want<gnuplot>) },
                Exception, 'gnuplot 不可用时报错（不静默回退）';
}
else {
    pass 'gnuplot 可用或未注册，跳过不可用断言';
}

# ── §4 chart-run 端到端：native + svg 落盘 ───────────────────────────
my Str $out = 'be.svg';
my %r = chart-run($sys, %(a => 1, b => 3, c => 2),
                  :out($out), :open(False), :to<svg>);
ok %r<ok>, 'chart-run svg 成功';
is %r<backend>, 'native', '返回 backend 字段';
is %r<format>, 'image/svg+xml', '返回 format 字段';
ok $base.add('be.svg').e, 'svg 文件落盘';
ok $base.add('be.svg').slurp.starts-with('<svg'), 'svg 内容正确';
is %r<points>, 3, 'points 字段保持';

# ── §5 旧行为回归：不传 to/backend 仍是 html ─────────────────────────
my Str $out2 = 'be.html';
my %r2 = chart-run($sys, %(a => 1, b => 2),
                   :out($out2), :open(False));
ok %r2<ok>, '默认路径仍成功';
is %r2<format>, 'text/html', '默认格式仍是 html';
is %r2<backend>, 'native', '默认后端仍是 native';
ok %r2<path>.ends-with('.html'), '默认扩展名仍是 .html';
is %r2<points>, 2, '旧 points 字段不变';
ok %r2<skipped> == 0, '旧 skipped 字段不变';
ok %r2<opened> == False, '旧 opened 字段不变';
ok %r2<open-error> eq '', '旧 open-error 字段不变';
ok %r2<limit> == 0, '旧 limit 字段不变';

# ── §6 文本图短路：:to<text> 不落盘 ──────────────────────────────────
my %r3 = chart-run($sys, %(a => 1, b => 2), :to<text>);
ok %r3<ok> || %r3<error>.chars > 0, 'text 路由有明确结果（缺 Text::Plot 时给错误）';
nok (%r3<path> // '').chars, 'text 模式不产出文件路径';

# ── §7 dumb auto：按优先级挑一个可用后端，谁都不在就明确失败 ─────────
my $qc = backend-of('quickcharts');
my Str $want = ($qc.defined && $qc.available) ?? 'quickcharts'
             !! $term.available ?? 'terminal'
             !! ($gp.defined && $gp.available) ?? 'gnuplot'
             !! $plx.available ?? 'plotext'
             !! '';
my %d = chart-run($sys, %(a => 1, b => 2), :to<dumb>, :open(False));
if $want.chars {
    ok %d<ok>, "dumb 由 {$want} 渲染成功";
    is %d<backend>, $want, "dumb auto 命中 {$want}";
    ok (%d<text> // '').chars > 0, 'dumb 返回终端文本';
    nok (%d<path> // '').chars, 'dumb 不落盘';
    is %d<format>, 'text/plain', 'dumb 格式为 text/plain';
}
else {
    nok %d<ok>, '没有任何 dumb 后端时明确失败';
    ok %d<error>.chars > 0, 'dumb 失败带错误信息';
}

# ── §8 terminal 显式后端：可用就真渲染，不可用就按契约报错 ───────────
if $term.available {
    my %t = chart-run($sys, %(a => 1, b => 3), :to<dumb>, :backend<terminal>, :open(False));
    ok %t<ok>, 'terminal 后端渲染成功';
    is %t<backend>, 'terminal', 'terminal 返回自己的名字';
    is %t<format>, 'text/plain', 'terminal 输出 text/plain';
    ok (%t<text> // '').chars > 0, 'terminal 有文本';
    nok (%t<path> // '').chars, 'terminal 不落盘';
}
else {
    throws-like { pick-backend(%spec, :to<dumb>, :want<terminal>) },
                Exception, 'terminal 不可用时显式指定报错';
    skip 'Text::Plot 未安装', 4;
}

# ── §9 plotext 显式后端：同上 ────────────────────────────────────────
if $plx.available {
    my %p = chart-run($sys, %(a => 1, b => 3), :to<dumb>, :backend<plotext>, :open(False));
    ok %p<ok>, 'plotext 后端渲染成功';
    is %p<backend>, 'plotext', 'plotext 返回自己的名字';
    ok (%p<text> // '').chars > 0, 'plotext 有文本';
    nok (%p<path> // '').chars, 'plotext 不落盘';
}
else {
    throws-like { pick-backend(%spec, :to<dumb>, :want<plotext>) },
                Exception, 'plotext 不可用时显式指定报错';
    skip 'python/plotext 未安装', 3;
}

# ── §10 quickcharts 显式后端：可用就真渲染，不可用就按契约报错 ───────
if $qc.defined && $qc.available {
    my %q = chart-run($sys, %(a => 1, b => 3), :to<dumb>, :backend<quickcharts>, :open(False));
    ok %q<ok>, 'quickcharts 后端渲染成功';
    is %q<backend>, 'quickcharts', 'quickcharts 返回自己的名字';
    like (%q<text> // ''), /'█'/, 'quickcharts 输出柱块';
    nok (%q<path> // '').chars, 'quickcharts 不落盘';
}
else {
    throws-like { pick-backend(%spec, :to<dumb>, :want<quickcharts>) },
                Exception, 'quickcharts 不可用时显式指定报错';
    skip 'Terminal::QuickCharts 未安装', 4;
}

done-testing;
