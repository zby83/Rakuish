# Rakuish::Chart::Terminal —— 纯 Raku 终端图后端（1.11.0 / V-404）。
#
# 这是对 1.9.0 文本图通路（V-402）的后端化：
#   · 渲染器仍是 Text::Plot，但改成通过 `--to dumb --backend terminal`
#     参与统一选路，而不是绕过 pick-backend 直接短路；
#   · 不落盘、不起外部进程，是 dumb 格式下最省依赖的选择（priority 高于
#     gnuplot / plotext）；
#   · Text::Plot 仍是运行期可选依赖：没装时 available=False，auto 会自然
#     退到 gnuplot-dumb / plotext；显式指定则按 V-403 的约定直接报错。

unit module Rakuish::Chart::Terminal;

use Rakuish::Chart::Backend;

my constant TEXT-WIDTH  = 60;
my constant TEXT-HEIGHT = 16;

class Backend::Terminal does Backend {
    method name(--> Str) { 'terminal' }

    method capabilities(--> Hash) {
        %( type => set(<bar line scatter hist>),
           to   => set(<dumb>) );
    }

    # 比 gnuplot(50) / plotext(45) 高：同一格式下优先纯 Raku、零子进程。
    method priority(--> Int) { 80 }

    method available(--> Bool) {
        state Bool $done = False;
        state Bool $ok   = False;
        unless $done {
            $done = True;
            $ok = (try { require Text::Plot; True }) // False;
        }
        $ok;
    }

    method render(%spec, $sys, Str :$to!, Str :$out = '' --> Hash) {
        unless self.available {
            return %(ok => False, backend => 'terminal',
                     error => '需要 Text::Plot 模块：zef install Text::Plot');
        }

        my Str $t = (%spec<type> // 'bar').Str.lc.trim;
        my @yvals = (%spec<ys> // ()).List.map({ num-of-any($_) }).grep(*.defined).List;
        return %(ok => False, backend => 'terminal', error => '没有可用的数值数据')
            unless @yvals.elems;

        my Str $tt   = (%spec<title> // '').Str;
        my Str $xcol = (%spec<xcol>  // '').Str;
        my Str $ycol = (%spec<ycol>  // '').Str;
        my Bool $numx = ?(%spec<numeric-x> // False);
        my @xs = (%spec<xs> // ()).List;
        # EVAL 只注入「已有词法变量」；常量的值必须先落到词法里再按 :$x 传。
        my Int $ww = TEXT-WIDTH;
        my Int $hh = TEXT-HEIGHT;

        my Str $text;
        my Str $err;
        try {
            if $t eq 'hist' {
                # Text::Plot 的直方图自动分箱，不接 bins。
                $text = EVAL(q:to/TEXT-HIST/, :@yvals, :$tt, :$ww, :$hh);
use Text::Plot;
my %o = :title($tt), :width($ww), :height($hh);
text-histogram(@yvals, |%o);
TEXT-HIST
            }
            else {
                # 分类轴在文本图里退化成行号（Text::Plot 只认数值 x）。
                my @xvals = $numx
                    ?? @xs.map({ num-of-any($_) // 0 }).List
                    !! (1 .. @yvals.elems).List;
                $text = EVAL(q:to/TEXT-LIST/, :@xvals, :@yvals, :$tt, :$xcol, :$ycol, :$ww, :$hh);
use Text::Plot;
my %o = :title($tt), :width($ww), :height($hh);
%o<xLabel> = $xcol if $xcol.chars;
%o<yLabel> = $ycol if $ycol.chars;
text-list-plot(@xvals, @yvals, |%o);
TEXT-LIST
            }
            CATCH {
                default {
                    my Str $m = $_.message;
                    $err = ($m.contains('Text::Plot') || $m.contains('Could not find'))
                        ?? '需要 Text::Plot 模块：zef install Text::Plot'
                        !! "终端图渲染失败：{$m}";
                }
            }
        }

        return %(ok => False, backend => 'terminal', error => $err)
            if $err.defined;

        %(ok => True, text => $text, backend => 'terminal',
          format => 'text/plain', points => @yvals.elems);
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

register-backend(Backend::Terminal.new);
