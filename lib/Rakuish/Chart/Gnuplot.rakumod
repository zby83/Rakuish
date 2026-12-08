# Rakuish::Chart::Gnuplot —— 外部 gnuplot 后端（1.10.0 / V-403）。
#
# 用途说明：
#   · 只补 native 画不出的东西：真正的 png / 独立 svg / 带坐标轴的 dumb 终端图；
#   · gnuplot 是**可选依赖**：不写进 META6 的 depends，靠 available() 探测；
#     没装就报「需要 gnuplot：apt install gnuplot」，会话照常；
#   · 数据与脚本都经 $sys.write 落盘，再用 $sys.spawn 跑脚本，
#     不在命令行塞 `-e` 长串（引号地狱）。
#
# 数据约定（与 chart-run 一致，别在后端里重新推断列）：
#   %spec<type>  bar | line | scatter | hist
#   %spec<xs>    分类标签（hist 可空）
#   %spec<ys>    数值
#   %spec<xcol> / %spec<ycol> / %spec<title> / %spec<width> / %spec<height>
#   %spec<bins>  hist 分箱数（gnuplot 走 smooth freq，自己分箱）

unit module Rakuish::Chart::Gnuplot;

use Rakuish::Chart::Backend;

class Backend::Gnuplot does Backend {
    method name(--> Str) { 'gnuplot' }

    method capabilities(--> Hash) {
        %( type => set(<bar line scatter hist>),
           to   => set(<dumb svg png>) );
    }

    method priority(--> Int) { 50 }

    # 探测只读、不落盘；用 run 而不是 $sys.spawn，避免为一个版本号建审计任务。
    # Windows 安装包默认不写进当前进程的 PATH（装了但没重启终端很常见），
    # 所以除了 PATH 上的 gnuplot，再兜底找两个标准安装位置。
    method !exe(--> Str) {
        state Str $found;
        return $found if $found.defined;
        $found = '';
        my @cand =
            'gnuplot',
            'C:/Program Files/gnuplot/bin/gnuplot.exe',
            'C:/Program Files (x86)/gnuplot/bin/gnuplot.exe';
        for @cand -> Str $c {
            next unless $c eq 'gnuplot' || $c.IO.e;
            my $p = try { run($c, '--version', :out, :err) };
            next unless $p;
            try { $p.out.slurp(:close) }
            try { $p.err.slurp(:close) }
            if $p.exitcode == 0 { $found = $c; last }
        }
        $found;
    }

    method available(--> Bool) { self!exe.chars > 0 }

    # 用 $sys.resolve 拿绝对路径，并统一成正斜杠：gnuplot 在 Windows 上对
    # 反斜杠转义很敏感（`\t` 会被当制表符）。
    my sub gp-path($sys, $p --> Str) {
        $sys.resolve($p).Str.subst('\\', '/', :g);
    }

    my sub gp-quote(Str $s --> Str) {
        $s.subst("'", "''", :g);
    }

    method render(%spec, $sys, Str :$to!, Str :$out = '' --> Hash) {
        my Str $exe = self!exe;
        return %(ok => False, backend => 'gnuplot',
                 error => '需要 gnuplot：winget install gnuplot（或把 gnuplot.exe 加入 PATH）')
            unless $exe.chars;

        my Str $type = (%spec<type> // 'bar').lc;
        my Bool $dumb = $to eq 'dumb';
        my Str $mime = $to eq 'png' ?? 'image/png'
                     !! $to eq 'svg' ?? 'image/svg+xml'
                     !! 'text/plain';

        fail 'gnuplot 后端需要显式输出路径' unless $out.chars;

        my @ys = (%spec<ys> // ()).List.grep(*.defined).List;
        my @xs = (%spec<xs> // ()).List;
        return %(ok => False, error => '没有可用的数值数据', backend => 'gnuplot')
            unless @ys.elems;

        my Str $target = $dumb ?? '' !! gp-path($sys, $out);
        # dumb 的最终图走 stdout，不写 $out；但 .dat / .gp 仍放在目标目录，
        # 这样不会越过 Sys root 沙箱去写 TMPDIR。
        my Str $base = gp-path($sys, $out).subst(/\.<[a..z]>+$/, '');
        my Str $dat = $base ~ '.dat';
        my Str $gp  = $base ~ '.gp';

        # 1) 数据文件：分类轴写「标签\t值」，hist 写单列原始值。
        my Str $body;
        if $type eq 'hist' {
            $body = @ys.map({ $_.Str }).join("\n") ~ "\n";
        }
        else {
            $body = (^@ys.elems).map({
                my Str $lab = (@xs[$_] // ($_ + 1)).Str.subst(/[\t\n]/, ' ', :g);
                "{$lab}\t{@ys[$_]}"
            }).join("\n") ~ "\n";
        }

        # 2) 脚本：终端、输出、样式、plot 语句。
        my Int $w = (%spec<width>  // 900).Int;
        my Int $h = (%spec<height> // 520).Int;
        my Str $term = $to eq 'png' ?? "pngcairo size {$w},{$h}"
                     !! $to eq 'svg' ?? "svg size {$w},{$h} dynamic"
                     !! "dumb size 80,24";

        my @s;
        @s.push("set terminal {$term}");
        @s.push("set output '{$target}'") unless $dumb;
        @s.push("set encoding utf8");
        @s.push("set grid ytics lc rgb '#e5e7eb' lw 1");
        @s.push("set border lc rgb '#9ca3af'");
        @s.push("set tics tc rgb '#4b5563'");
        @s.push("set key off");
        my Str $title = (%spec<title> // '').Str;
        @s.push("set title '{gp-quote($title)}' tc rgb '#1f2937'") if $title.chars;
        my Str $xlab = (%spec<xcol> // '').Str;
        my Str $ylab = (%spec<ycol> // '').Str;
        @s.push("set xlabel '{gp-quote($xlab)}'") if $xlab.chars;
        @s.push("set ylabel '{gp-quote($ylab)}'") if $ylab.chars;

        given $type {
            when 'hist' {
                @s.push("set boxwidth 0.9");
                @s.push("set style fill solid 0.85 border rgb '#4e79a7'");
                @s.push("plot '{$dat}' using 1:(1) smooth freq with boxes lc rgb '#4e79a7'");
            }
            when 'line' {
                @s.push("set style data linespoints");
                @s.push("plot '{$dat}' using 2:xtic(1) with linespoints lc rgb '#2f6f9f' pt 7 ps 0.8");
            }
            when 'scatter' {
                @s.push("plot '{$dat}' using 2:xtic(1) with points lc rgb '#e15759' pt 7 ps 0.9");
            }
            default {
                @s.push("set boxwidth 0.8");
                @s.push("set style fill solid 0.85 border rgb '#4e79a7'");
                @s.push("plot '{$dat}' using 2:xtic(1) with boxes lc rgb '#4e79a7'");
            }
        }
        @s.push("set output") unless $dumb;

        my Str $script = @s.join("\n") ~ "\n";

        # 3) 落盘 → 起进程 → 收结果。
        my $wr-d;
        my $wr-g;
        my $werr;
        try {
            $wr-d = $sys.write($dat, $body, :mkdir);
            $wr-g = $sys.write($gp,  $script, :mkdir);
            CATCH { default { $werr = $_ } }
        }
        return %(ok => False, error => $werr.message, backend => 'gnuplot')
            if $werr.defined;

        my $res;
        my $serr;
        try {
            my $h = $sys.spawn($exe, $wr-g.path.Str);
            $res = $sys.wait($h);
            CATCH { default { $serr = $_ } }
        }
        return %(ok => False, error => "gnuplot 启动失败：{$serr.message}", backend => 'gnuplot')
            if $serr.defined;

        unless $res.ok {
            my Str $e = $res.err.Str.trim;
            $e = $e.substr(0, 400) if $e.chars > 400;
            return %(ok => False,
                     error => "gnuplot 渲染失败（exit {$res.code}）：{$e}",
                     backend => 'gnuplot');
        }

        return %(ok => True,
                 text => $res.out.Str,
                 path => '',
                 format => $mime,
                 backend => 'gnuplot',
                 points => @ys.elems)
            if $dumb;

        %(ok => True,
          path => $sys.resolve($out).Str.subst(:g, '\\', '/'),
          format => $mime,
          backend => 'gnuplot',
          points => @ys.elems);
    }
}

register-backend(Backend::Gnuplot.new);
