# Rakuish::Chart::Py —— matplotlib 后端（1.10.0 / V-403）。
#
# 用途说明：
#   · 补 native 与 gnuplot 都不擅长的：png / svg 的精细排版，后续饼图 / 热力图；
#   · 走**独立 python3 进程**，不依赖会话里的 py worker：图表是无状态一次性的，
#     拼 worker 反而要处理「当前 Figure 是谁」这种状态问题（ADR-0074 的
#     py --image 已有同类取舍）；
#   · 规格通过**独立 JSON 文件**传给 Python，不拼进代码字符串（引号/转义/注入）。
#
# 可选依赖：python3 + matplotlib。不写进 META6 depends，可用性靠探测。
#
# 注意：要进 notebook 富显示（MIME 包）请走既有 `py --mime` 通路（ADR-0076），
# 本后端只负责落盘出图。

unit module Rakuish::Chart::Py;

use JSON::Fast;
use Rakuish::Chart::Backend;

my Str $PY-TEMPLATE = q:to/PY/;
import json, sys
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    S = json.load(fh)
out, fmt = sys.argv[2], sys.argv[3]

t   = S.get("type", "bar")
xs  = S.get("xs") or []
ys  = [float(v) for v in (S.get("ys") or [])]
w   = int(S.get("width") or 900)
h   = int(S.get("height") or 520)
ttl = S.get("title") or ""
xlb = S.get("xcol") or ""
ylb = S.get("ycol") or ""
bins = int(S.get("bins") or 0) or 10
labels = [str(v) for v in xs] or [str(i + 1) for i in range(len(ys))]

fig, ax = plt.subplots(figsize=(w / 100.0, h / 100.0), dpi=100)

if t == "pie":
    ax.pie(ys, labels=labels, autopct="%1.1f%%", startangle=90,
           colors=["#4e79a7", "#f28e2b", "#e15759", "#76b7b2",
                   "#59a14f", "#edc948", "#b07aa1", "#9c755f"])
    ax.axis("equal")
elif t == "hist":
    ax.hist(ys, bins=bins, color="#4e79a7", edgecolor="white")
elif t == "line":
    ax.plot(range(len(ys)), ys, marker="o", color="#2f6f9f", linewidth=1.8)
    ax.set_xticks(range(len(ys)))
    ax.set_xticklabels(labels, rotation=30 if len(labels) > 8 else 0,
                       ha="right" if len(labels) > 8 else "center")
elif t == "scatter":
    ax.scatter(range(len(ys)), ys, color="#e15759", s=36)
    ax.set_xticks(range(len(ys)))
    ax.set_xticklabels(labels, rotation=30 if len(labels) > 8 else 0,
                       ha="right" if len(labels) > 8 else "center")
else:
    ax.bar(range(len(ys)), ys, color="#4e79a7")
    ax.set_xticks(range(len(ys)))
    ax.set_xticklabels(labels, rotation=30 if len(labels) > 8 else 0,
                       ha="right" if len(labels) > 8 else "center")

if ttl:
    ax.set_title(ttl, color="#1f2937")
if xlb:
    ax.set_xlabel(xlb)
if ylb:
    ax.set_ylabel(ylb)
ax.grid(axis="y", color="#e5e7eb", linewidth=0.8)
ax.set_axisbelow(True)
fig.tight_layout()
fig.savefig(out, format=fmt, bbox_inches="tight")
PY

class Backend::Py does Backend {
    method name(--> Str) { 'py' }

    method capabilities(--> Hash) {
        # 模板里留了 pie 分支，但**不在这里声明** —— chart-series 目前只
        # 归一化 bar/line/scatter/hist，类型白名单要一起改才放得出来。
        %( type => set(<bar line scatter hist>),
           to   => set(<png svg>) );
    }

    # 排在 gnuplot 之后：同一图型两边都能画时，优先不用 Python 起进程。
    method priority(--> Int) { 40 }

    # 探测只读、不落盘；用 run 而不是 $sys.spawn，避免为一个 import 建审计任务。
    method !python(--> Str) {
        state Str $found;
        return $found if $found.defined;
        $found = '';
        for <python3 python> -> Str $exe {
            my $p = try { run($exe, '-c', 'import matplotlib', :out, :err) };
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
        return %(ok => False, backend => 'py',
                 error => '需要 Python + matplotlib：pip install matplotlib')
            unless $exe.chars;

        fail 'py 后端需要显式输出路径' unless $out.chars;

        my @ys = (%spec<ys> // ()).List.grep(*.defined);
        return %(ok => False, error => '没有可用的数值数据', backend => 'py')
            unless @ys.elems;

        my Str $target = $sys.resolve($out).Str;
        my Str $base = $target.subst(/\.<[a..z]>+$/, '');
        my Str $json = $base ~ '.spec.json';
        my Str $py   = $base ~ '.py';

        my %payload =
            type   => (%spec<type> // 'bar').Str,
            xs     => (%spec<xs> // ()).List.map({ $_.Str }).List,
            ys     => @ys.map({ num-of-any($_) }).grep(*.defined).List,
            width  => (%spec<width>  // 900).Int,
            height => (%spec<height> // 520).Int,
            title  => (%spec<title> // '').Str,
            xcol   => (%spec<xcol>  // '').Str,
            ycol   => (%spec<ycol>  // '').Str,
            bins   => (%spec<bins>  // 0).Int;

        my $w1; my $w2; my $werr;
        try {
            $w1 = $sys.write($json, to-json(%payload), :mkdir);
            $w2 = $sys.write($py,  $PY-TEMPLATE, :mkdir);
            CATCH { default { $werr = $_ } }
        }
        return %(ok => False, error => $werr.message, backend => 'py')
            if $werr.defined;

        my $res; my $serr;
        try {
            my $h = $sys.spawn($exe, $w2.path.Str, $w1.path.Str, $target, $to);
            $res = $sys.wait($h);
            CATCH { default { $serr = $_ } }
        }
        return %(ok => False, error => "Python 启动失败：{$serr.message}", backend => 'py')
            if $serr.defined;

        unless $res.ok {
            my Str $e = $res.err.Str.trim;
            $e = $e.substr(0, 600) if $e.chars > 600;
            return %(ok => False,
                     error => "matplotlib 渲染失败（exit {$res.code}）：{$e}",
                     backend => 'py');
        }

        %(ok => True, path => $target,
          format => ($to eq 'svg' ?? 'image/svg+xml' !! 'image/png'),
          backend => 'py', points => @ys.elems);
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

register-backend(Backend::Py.new);
