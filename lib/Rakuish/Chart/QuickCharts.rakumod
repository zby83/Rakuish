# Rakuish::Chart::QuickCharts —— Terminal::QuickCharts 终端图后端（1.13.0 / V-405）。
#
# 与 terminal（Text::Plot）的分工：
#   · bar / hist 用真正的**横向柱状图**（Terminal::QuickCharts 的 hbar-chart），
#     bar 一格一根、hist 先分箱再画计数；分类 x 直接作为行标签；
#   · line / scatter 不在本后端能力位内 —— QuickCharts 只有 hbar / smoke /
#     area，没有折线与散点，交给 terminal（Text::Plot）继续负责。
#   · Terminal::QuickCharts 是**运行期可选依赖**（不写进 META6 depends）：
#     没装时 available=False，auto 自然跳过，显式指定按 V-403 直接报错。
#
# 纯文本纪律：dumb 输出要可断言、可重定向，ANSI 颜色一律剥掉。

unit module Rakuish::Chart::QuickCharts;

use Rakuish::Chart::Backend;

my constant TEXT-WIDTH = 60;
my constant LABEL-MAX  = 14;

my Str $qc-state = '';   # '' 未探测 / 'yes' / 'no'

# 探测一次并缓存：require 失败是 Failure，必须当场标记已处理。
our sub quickcharts-available(--> Bool) {
    return True  if $qc-state eq 'yes';
    return False if $qc-state eq 'no';
    my Bool $ok = False;
    try {
        require Terminal::QuickCharts;
        $ok = True;
    }
    $qc-state = $ok ?? 'yes' !! 'no';
    $ok;
}

# 数字显示：整数不带小数点，小数最多 3 位有效数字。
sub fmt-num($v --> Str) {
    return $v.Int.Str if $v == $v.Int && $v.abs < 1e12;
    sprintf('%.3g', $v);
}

# 剥掉 ANSI：dumb 是纯文本口径，颜色只在真终端里由调用方自己加。
sub strip-ansi(Str $s --> Str) {
    $s.subst(/\e\[ <-[A..Z a..z]>* <[A..Z a..z]>/, '', :g).trim-trailing;
}

# 行标签：过长截断到 LABEL-MAX，避免挤压柱子。
sub fit-label(Str $s --> Str) {
    return '' unless $s.chars;
    return $s if $s.chars <= LABEL-MAX;
    $s.substr(0, LABEL-MAX - 1) ~ '…';
}

# 直方图分箱：返回 (counts, labels)。全同值时只有一箱，避免零宽区间。
sub bin-values(@vals, Int $bins --> List) {
    my $lo = @vals.min.Numeric;
    my $hi = @vals.max.Numeric;
    my Int $nb = $bins > 0 ?? $bins !! 10;
    $nb = 1 if $lo == $hi;

    my $step = $nb > 0 ?? ($hi - $lo) / $nb !! 0e0;
    my Int @counts = 0 xx $nb;
    for @vals -> $v {
        my Int $i = $step > 0 ?? (($v - $lo) / $step).Int !! 0;
        $i = $nb - 1 if $i >= $nb;
        $i = 0       if $i < 0;
        @counts[$i]++;
    }

    my @labels;
    if $nb == 1 {
        @labels = (fmt-num($lo),);
    }
    else {
        for ^$nb -> Int $i {
            my $a = $lo + $step * $i;
            my $b = $lo + $step * ($i + 1);
            @labels.push(fmt-num($a) ~ '-' ~ fmt-num($b));
        }
    }

    (@counts.List, @labels.List);
}

# 渲染入口：返回纯文本（多行）。缺模块时 die，由后端转成 ok=False。
our sub quickcharts-text(@ys, :@labels = (), Str :$type = 'bar',
                         Str :$title = '', Int :$width = TEXT-WIDTH,
                         Int :$bins = 0 --> Str) {
    die '需要 Terminal::QuickCharts 模块：zef install Terminal::QuickCharts'
        unless quickcharts-available();

    my @vals = @ys.map({ $_.Numeric }).List;
    die '没有可绘制的数值数据' unless @vals.elems;

    my @bars;
    my @labs;
    my Str $t = $type.lc.trim;
    if $t eq 'hist' {
        my $binned = bin-values(@vals, $bins);
        @bars = |$binned[0];
        @labs = |$binned[1];
    }
    else {
        @bars = @vals;
        @labs = @labels.map(*.Str).List;
    }

    my Int $labw = @labs.elems
        ?? @labs.map({ fit-label($_).chars }).max
        !! 0;
    # 每根柱右侧附数值（hist 为计数），单独留一列右对齐。
    my @valstr = @bars.map({ fmt-num($_) }).List;
    my Int $valw = @valstr.elems ?? @valstr.map(*.chars).max !! 0;
    my Int $barw = $width
        - ($labw > 0 ?? $labw + 1 !! 0)
        - ($valw > 0 ?? $valw + 1 !! 0);
    $barw = 10 if $barw < 10;

    my $minv = min(0e0, @bars.min.Numeric);
    my $maxv = @bars.max.Numeric;
    $maxv = $minv + 1e0 if $maxv <= $minv;

    # 用 EVAL 引入模块：require 只加载、不导出；在本模块里写全名会被当成
    # Rakuish::Chart::QuickCharts::Terminal::QuickCharts（实测），与 Chart
    # 里 Text::Plot 的做法保持一致。
    my Str $rows-text = EVAL(q:to/QUICKCHARTS/, :@bars, :$minv, :$maxv, :$barw);
use Terminal::QuickCharts;
hbar-chart(@bars, :min($minv), :max($maxv),
    :style({ 'max-width' => $barw, 'max-height' => 24,
             'bar-spacing' => 0 })).join("\n");
QUICKCHARTS
    my @rows = $rows-text.lines.List;

    my @out;
    @out.push($title) if $title.chars;
    for @rows.kv -> $i, $row {
        my Str $lab = $i < @labs.elems ?? fit-label(@labs[$i]) !! '';
        my Str $bar = strip-ansi($row).fmt("%-{$barw}s");
        my Str $val = $i < @valstr.elems ?? @valstr[$i] !! '';
        my Str $line = $bar ~ ' ' ~ $val.fmt("%{$valw}s");
        @out.push($labw > 0 ?? $lab.fmt("%-{$labw}s") ~ ' ' ~ $line !! $line);
    }

    @out.join("\n");
}

# ── 后端 ──────────────────────────────────────────────────────────────
class Backend::QuickCharts does Backend {
    method name(--> Str) { 'quickcharts' }

    method capabilities(--> Hash) {
        %( type => set(<bar hist>),
           to   => set(<dumb>) );
    }

    # 比 terminal(80) 高：bar / hist 有真正的柱状图就用它；
    # line / scatter 不在能力位里，auto 仍落到 terminal。
    method priority(--> Int) { 85 }

    method available(--> Bool) { quickcharts-available() }

    method render(%spec, $sys, Str :$to!, Str :$out = '' --> Hash) {
        unless self.available {
            return %(ok => False, backend => 'quickcharts',
                     error => '需要 Terminal::QuickCharts 模块：zef install Terminal::QuickCharts');
        }

        my Str $t = (%spec<type> // 'bar').Str.lc.trim;
        my @yvals = (%spec<ys> // ()).List.map({ num-of-any($_) }).grep(*.defined).List;
        return %(ok => False, backend => 'quickcharts', error => '没有可用的数值数据')
            unless @yvals.elems;

        my @labels = (%spec<xs> // ()).List.map(*.Str).List;
        my Str $text;
        my Str $err;
        try {
            $text = quickcharts-text(@yvals,
                :labels(@labels), :type($t),
                :title((%spec<title> // '').Str),
                :width(TEXT-WIDTH),
                :bins((%spec<bins> // 0).Int));
            CATCH {
                default { $err = "终端柱状图渲染失败：{$_.message}" }
            }
        }
        return %(ok => False, backend => 'quickcharts', error => $err)
            if $err.defined;

        %(ok => True, text => $text, backend => 'quickcharts',
          format => 'text/plain', points => @yvals.elems);
    }
}

# 数值化：与 Chart::Terminal 同口径，避免依赖 Chart.rakumod。
sub num-of-any($v --> Any) {
    return Any unless $v.defined;
    return $v.Num if $v ~~ Numeric;
    my Str $s = $v.Str.trim;
    return Any if $s eq '';
    return Any unless $s ~~ /^ <[+-]>? ( \d+ \. \d* | \.\d+ | \d+ ) [ <[eE]> <[+-]>? \d+ ]? $/;
    $s.Num;
}

register-backend(Backend::QuickCharts.new);
