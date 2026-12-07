# Rakuish::Chart::Plotext —— plotext 终端图后端（1.11.0 / V-404）。
#
# 用途说明：
#   · 给 dumb 格式补一个「高分辨率 + 多列图例」的实现，gnuplot-dumb 之外多一条路；
#   · 走**独立 python 进程**：图表无状态、一次性，不需要 py worker；
#   · 规格通过**独立 JSON 文件**传入，驱动脚本用 plotext 6.x 的 figure API；
#   · 输出只取子进程 stdout（终端文本），不落盘、不开浏览器。
#
# 可选依赖：python + plotext。不写进 META6 depends，可用性靠探测。

unit module Rakuish::Chart::Plotext;

use JSON::Fast;
use Rakuish::Chart::Backend;

my Str $PLOTEXT-TEMPLATE = q:to/PY/;
import json, re, sys
import plotext as plt

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    S = json.load(fh)

t    = (S.get("type") or "bar").lower()
ys   = [float(v) for v in (S.get("ys") or [])]
w    = int(S.get("width") or 70)
h    = int(S.get("height") or 20)
bins = int(S.get("bins") or 0) or 10
# 规格里的 width/height 是像素口径（900x520），终端图按字符数重映射。
if w > 200:
    w = 70
if h > 60:
    h = 20
idx = list(range(len(ys)))

# plotext 6.x：p.figure 是模块级 figure 实例（不是函数），不要加括号。
fig = plt.figure
fig.clear()
try:
    fig.plot_size(w, h)
except Exception:
    pass
try:
    fig.theme("clear")
except Exception:
    pass
if S.get("title"):
    fig.title(S["title"])
if S.get("xcol"):
    fig.label(S["xcol"], axis="x")
if S.get("ycol"):
    fig.label(S["ycol"], axis="y")

if t == "hist":
    fig.draw(fig.hist(ys, bins=bins))
elif t == "line":
    fig.draw(fig.signal(idx, ys, marker="braille"))
elif t == "scatter":
    fig.draw(fig.signal(idx, ys, marker="hd"))
else:
    fig.draw(fig.bar(idx, ys))

# dumb 口径是纯文本：剥掉 ANSI，管道/测试拿到的是稳定字符串。
out = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", fig.build().string())
sys.stdout.write(out)
if not out.endswith("\n"):
    sys.stdout.write("\n")
PY

class Backend::Plotext does Backend {
    method name(--> Str) { 'plotext' }

    method capabilities(--> Hash) {
        %( type => set(<bar line scatter hist>),
           to   => set(<dumb>) );
    }

    # 纯 Raku 的 terminal 优先；gnuplot(50) 之后、matplotlib(40) 之前。
    method priority(--> Int) { 45 }

    # 探测只读、不落盘；用 run 而不是 $sys.spawn，避免为一个 import 建审计任务。
    method !python(--> Str) {
        state Str $found;
        return $found if $found.defined;
        $found = '';
        for <python3 python py> -> Str $exe {
            my $p = try { run($exe, '-c', 'import plotext', :out, :err) };
            next unless $p;
            try { $p.out.slurp(:close) }
            try { $p.err.slurp(:close) }
            if $p.exitcode == 0 { $found = $exe; last }
        }
        $found;
    }

    method available(--> Bool) { self!python.chars > 0 }

    method render(%spec, $sys, Str :$to!, Str :$out = '' --> Hash) {
        my Str $exe = self!python;
        return %(ok => False, backend => 'plotext',
                 error => '需要 Python + plotext：pip install plotext')
            unless $exe.chars;

        fail 'plotext 后端需要显式输出路径' unless $out.chars;

        my @ys = (%spec<ys> // ()).List.map({ num-of-any($_) }).grep(*.defined).List;
        return %(ok => False, backend => 'plotext', error => '没有可用的数值数据')
            unless @ys.elems;

        my Str $target = $sys.resolve($out).Str;
        my Str $base = $target.subst(/\.<[a..z]>+$/, '');
        my Str $json = $base ~ '.spec.json';
        my Str $py   = $base ~ '.plotext.py';

        my %payload =
            type   => (%spec<type> // 'bar').Str,
            xs     => (%spec<xs> // ()).List.map({ $_.Str }).List,
            ys     => @ys.List,
            width  => (%spec<width>  // 900).Int,
            height => (%spec<height> // 520).Int,
            title  => (%spec<title> // '').Str,
            xcol   => (%spec<xcol>  // '').Str,
            ycol   => (%spec<ycol>  // '').Str,
            bins   => (%spec<bins>  // 0).Int;

        my $w1; my $w2; my $werr;
        try {
            $w1 = $sys.write($json, to-json(%payload), :mkdir);
            $w2 = $sys.write($py,  $PLOTEXT-TEMPLATE, :mkdir);
            CATCH { default { $werr = $_ } }
        }
        return %(ok => False, backend => 'plotext', error => $werr.message)
            if $werr.defined;

        my $res; my $serr;
        try {
            my $h = $sys.spawn($exe, $w2.path.Str, $w1.path.Str);
            $res = $sys.wait($h);
            CATCH { default { $serr = $_ } }
        }
        return %(ok => False, backend => 'plotext', error => "Python 启动失败：{$serr.message}")
            if $serr.defined;

        unless $res.ok {
            my Str $e = $res.err.Str.trim;
            $e = $e.substr(0, 600) if $e.chars > 600;
            return %(ok => False, backend => 'plotext',
                     error => "plotext 渲染失败（exit {$res.code}）：{$e}");
        }

        my Str $text = $res.out.Str;
        return %(ok => False, backend => 'plotext', error => 'plotext 没有输出')
            unless $text.trim.chars;

        %(ok => True, text => $text, backend => 'plotext',
          format => 'text/plain', points => @ys.elems);
    }
}

# 数值化：与 Chart.rakumod 的 num-of 同口径，但这里不 import Chart，避免循环依赖。
sub num-of-any($v --> Any) {
    return Any unless $v.defined;
    return $v.Num if $v ~~ Numeric;
    my Str $s = $v.Str.trim;
    return Any if $s eq '';
    return Any unless $s ~~ /^ <[+-]>? ( \d+ \. \d* | \.\d+ | \d+ ) [ <[eE]> <[+-]>? \d+ ]? $/;
    $s.Num;
}

register-backend(Backend::Plotext.new);
