# Rakuish::Chart —— 自包含 SVG / HTML 图表渲染（1.7.0 / V-400）。
#
# 为什么不用 JavaScript::D3 / Text::Plot / Python：
#   · chart 命令要能在离线、无 Python、无额外依赖的机器上直接弹图；
#   · 需要可单测（纯函数进、字符串出），不需要每次开子进程；
#   · 前端只认浏览器，HTML + 内联 SVG 足够，还天然适应缩放。
# 所以这里只做最薄的一层：把 (x, y) 或数值序列渲染成 SVG 字符串，
# 再包一层居中卡片 HTML。不负责读写文件、不负责打开浏览器（那是 Shell 的事）。

unit module Rakuish::Chart;

my constant C-BAR      = '#4e79a7';
my constant C-LINE     = '#2f6f9f';
my constant C-POINT    = '#e15759';
my constant C-POINT-ED = '#b83b3d';
my constant C-GRID     = '#e5e7eb';
my constant C-AXIS     = '#9ca3af';
my constant C-TICK     = '#4b5563';
my constant C-TEXT     = '#374151';
my constant C-TITLE    = '#1f2937';
my constant C-MUTED    = '#9ca3af';

# XML 转义：标题 / 列名 / 分类标签都可能来自数据文件，必须转义后再拼进 SVG。
my sub esc(Str $s --> Str) {
    $s.subst('&', '&amp;', :g)
      .subst('<', '&lt;', :g)
      .subst('>', '&gt;', :g)
      .subst('"', '&quot;', :g)
      .subst("'", '&apos;', :g);
}

# 刻度标签的紧凑写法：接近整数就按整数，否则保留 4 位有效数字。
my sub fmt-num(Num $v --> Str) {
    if $v.abs < 1e15 {
        my Num $r = $v.round.Num;
        return $r.Int.Str if ($v - $r).abs < 1e-9;
    }
    $v.fmt('%.4g');
}

# 「好看」的刻度步长：1 / 2 / 5 × 10^k，让刻度落在整数感强的位置上。
my sub nice-step(Num $range, Int $target --> Num) {
    return 1e0 if $range <= 0;
    my Num $raw  = ($range / ($target max 1)).Num;
    my Num $mag  = (10 ** floor(log10($raw))).Num;
    my Num $norm = ($raw / $mag).Num;
    my Num $nice = $norm <= 1 ?? 1e0 !! $norm <= 2 ?? 2e0 !! $norm <= 5 ?? 5e0 !! 10e0;
    ($nice * $mag).Num;
}

my sub svg-empty(Str $title, Int $width, Int $height, Str $msg --> Str) {
    my Str $head = $title.chars
        ?? '<text x="' ~ ($width / 2) ~ '" y="34" text-anchor="middle" '
         ~ 'font-size="18" font-weight="600" fill="' ~ C-TITLE ~ '">' ~ esc($title) ~ '</text>'
        !! '';
    '<svg xmlns="http://www.w3.org/2000/svg" width="' ~ $width ~ '" height="' ~ $height
      ~ '" viewBox="0 0 ' ~ $width ~ ' ' ~ $height
      ~ '" font-family="Segoe UI, Arial, Helvetica, sans-serif">'
      ~ '<rect width="100%" height="100%" fill="#ffffff"/>' ~ $head
      ~ '<text x="' ~ ($width / 2) ~ '" y="' ~ ($height / 2)
      ~ '" text-anchor="middle" font-size="15" fill="' ~ C-MUTED ~ '">'
      ~ esc($msg) ~ '</text></svg>';
}

# 把单个单元格转成数值。不是数值就返回 Any（类型对象）—— 调用方用
# `.defined` 判断，不要用异常，因为「某列有空/文本」是正常数据，不是错误。
our sub num-of($v --> Any) is export {
    return Any unless $v.defined;
    return $v.Num if $v ~~ Numeric;
    my Str $s = $v.Str.trim;
    return Any if $s eq '';
    return Any unless $s ~~ /^ <[+-]>? ( \d+ \. \d* | \.\d+ | \d+ ) [ <[eE]> <[+-]>? \d+ ]? $/;
    $s.Num;
}

# 渲染 SVG。
#   @xs / @ys  —— 分类标签与数值（bar / line / scatter）；hist 只用 @ys。
#   :$numeric-x —— line / scatter 时把 @xs 当数值轴（否则按行序）。
#   :$bins      —— hist 的分箱数（0 = 默认 10）。
our sub chart-svg($xs, $ys,
                  Str :$type = 'bar', Str :$title = '', Str :$x-label = '',
                  Str :$y-label = '', Int :$width = 900, Int :$height = 520,
                  Int :$bins = 0, Bool :$numeric-x = False --> Str) is export {

    my Str $t = $type.lc.trim;
    $t = 'bar' unless $t eq 'bar' || $t eq 'line' || $t eq 'scatter' || $t eq 'hist';

    my @yv = $ys.List;
    my @xv = $xs.List;

    # ── 收集数据点 ─────────────────────────────────────────────────
    my @labels;
    my @xs-num;
    my @ys-num;
    my Bool $is-bar = $t eq 'bar' || $t eq 'hist';

    if $t eq 'hist' {
        my @nums = @yv.map({ num-of($_) }).grep(*.defined).map(*.Num).List;
        return svg-empty($title, $width, $height, '没有可用的数值数据')
            unless @nums.elems;

        my Num $lo = min(@nums);
        my Num $hi = max(@nums);
        my Int $nb = $bins > 0 ?? $bins !! 10;
        $nb = 1 if $nb < 1;
        $hi = $lo + 1 if $hi == $lo;
        my Num $bw = ($hi - $lo) / $nb;

        my @counts = 0 xx $nb;
        for @nums -> $v {
            my Int $bi = (($v - $lo) / $bw).floor.Int;
            $bi = $nb - 1 if $bi >= $nb;
            $bi = 0 if $bi < 0;
            @counts[$bi] = @counts[$bi] + 1;
        }
        for 0 ..^ $nb -> $i {
            my Num $a = $lo + $i * $bw;
            my Num $b = $a + $bw;
            @labels.push('[' ~ fmt-num($a) ~ ', ' ~ fmt-num($b) ~ ')');
            @xs-num.push($i.Num);
            @ys-num.push(@counts[$i].Num);
        }
    }
    else {
        for 0 ..^ (@xv.elems min @yv.elems) -> $i {
            my $x  = @xv[$i];
            my $yn = num-of(@yv[$i]);
            next unless $yn.defined;
            @labels.push($x.Str);
            @xs-num.push(num-of($x));
            @ys-num.push($yn.Num);
        }
    }

    my Int $n = @ys-num.elems;
    return svg-empty($title, $width, $height, '没有可用的数值数据') unless $n;

    # ── x 轴：数值轴还是分类 / 行序轴 ─────────────────────────────
    my Bool $numeric-ok = @xs-num.elems > 0 && so @xs-num.all.defined;
    my Bool $use-num-x = ($t eq 'line' || $t eq 'scatter') && $numeric-x && $numeric-ok;

    # 折线按 x 排序更符合直觉（CSV 里行序未必等于 x 序）。
    if $use-num-x && $t eq 'line' {
        my @idx = (0 ..^ $n).sort({ @xs-num[$^a].Num <=> @xs-num[$^b].Num });
        @labels = @idx.map({ @labels[$_] }).List;
        @ys-num = @idx.map({ @ys-num[$_] }).List;
        @xs-num = @idx.map({ @xs-num[$_] }).List;
    }

    my Num $xmin;
    my Num $xmax;
    if $use-num-x {
        $xmin = min(@xs-num.map(*.Num));
        $xmax = max(@xs-num.map(*.Num));
        ($xmin, $xmax) = ($xmin - 0.5e0, $xmax + 0.5e0) if $xmax == $xmin;
    }
    elsif $is-bar {
        $xmin = -0.5e0;
        $xmax = ($n - 0.5e0).Num;
    }
    else {
        $xmin = 0e0;
        $xmax = (($n - 1) max 1).Num;
    }
    @xs-num = (0 ..^ $n).map(*.Num).List unless $use-num-x;

    # ── y 轴范围与刻度 ────────────────────────────────────────────
    my Num $ymin = min(@ys-num);
    my Num $ymax = max(@ys-num);
    if $is-bar {
        $ymin = 0e0 if $ymin > 0;
        $ymax = 0e0 if $ymax < 0;
    }
    ($ymin, $ymax) = ($ymin - 1e0, $ymax + 1e0) if $ymax == $ymin;
    unless $is-bar {
        my Num $pad = ($ymax - $ymin) * 0.08;
        $ymin -= $pad;
        $ymax += $pad;
    }

    my Num $step = nice-step($ymax - $ymin, 5);

    # 计数类柱状图：全是整数且步长小于 1 时强制按 1 走，避免 0.2 这种刻度。
    if $is-bar && $step < 1e0 {
        my Bool $all-int = True;
        for @ys-num -> $v { ($all-int = False; last) unless $v == $v.round }
        $step = 1e0 if $all-int;
    }

    my Num $tlo = (($ymin / $step).floor * $step).Num;
    my Num $thi = (($ymax / $step).ceiling * $step).Num;
    $ymin = $tlo;
    $ymax = $thi;
    $ymax = $ymin + $step if $ymax <= $ymin;

    my Int $nt = (($thi - $tlo) / $step).round.Int;
    $nt = 1 if $nt < 1;
    $nt = 20 if $nt > 20;
    my @ticks = (0 .. $nt).map({ $tlo + $_ * $step });

    # ── 画布与坐标映射 ────────────────────────────────────────────
    my Num $W  = $width.Num;
    my Num $H  = $height.Num;
    my Num $ml = 74e0;
    my Num $mr = 28e0;
    my Num $mt = ($title.chars ?? 52 !! 26).Num;
    my Num $mb = 62e0;
    my Num $pw = ($W - $ml - $mr) max 100;
    my Num $ph = ($H - $mt - $mb) max 100;
    my Num $x0 = $ml;
    my Num $y0 = $mt;

    my sub xp(Num $v --> Num) { $x0 + $pw * ($v - $xmin) / ($xmax - $xmin) }
    my sub yp(Num $v --> Num) { $y0 + $ph * ($ymax - $v) / ($ymax - $ymin) }

    my Str @p;
    @p.push('<svg xmlns="http://www.w3.org/2000/svg" width="' ~ $width
            ~ '" height="' ~ $height ~ '" viewBox="0 0 ' ~ $width ~ ' ' ~ $height
            ~ '" font-family="Segoe UI, Arial, Helvetica, sans-serif">');
    @p.push('<rect width="100%" height="100%" fill="#ffffff"/>');

    if $title.chars {
        @p.push('<text x="' ~ ($W / 2) ~ '" y="30" text-anchor="middle" font-size="18" '
                ~ 'font-weight="600" fill="' ~ C-TITLE ~ '">' ~ esc($title) ~ '</text>');
    }

    # 横向网格 + y 刻度
    for @ticks -> $tv {
        my Num $y = yp($tv);
        @p.push('<line x1="' ~ $x0 ~ '" y1="' ~ $y ~ '" x2="' ~ ($x0 + $pw)
                ~ '" y2="' ~ $y ~ '" stroke="' ~ C-GRID ~ '" stroke-width="1"/>');
        @p.push('<text x="' ~ ($x0 - 10) ~ '" y="' ~ ($y + 4)
                ~ '" text-anchor="end" font-size="12" fill="' ~ C-TICK ~ '">'
                ~ fmt-num($tv) ~ '</text>');
    }

    # 轴线
    @p.push('<line x1="' ~ $x0 ~ '" y1="' ~ ($y0 + $ph) ~ '" x2="' ~ ($x0 + $pw)
            ~ '" y2="' ~ ($y0 + $ph) ~ '" stroke="' ~ C-AXIS ~ '" stroke-width="1.5"/>');
    @p.push('<line x1="' ~ $x0 ~ '" y1="' ~ $y0 ~ '" x2="' ~ $x0
            ~ '" y2="' ~ ($y0 + $ph) ~ '" stroke="' ~ C-AXIS ~ '" stroke-width="1.5"/>');

    # x 轴标签（最多约 10 个，避免拥挤）
    my Int $every = (($n / 10).ceiling) max 1;
    for 0 ..^ $n -> $i {
        next if $i % $every;
        my Str $lab = @labels[$i];
        $lab = $lab.substr(0, 14) ~ '…' if $lab.chars > 15;
        @p.push('<text x="' ~ xp(@xs-num[$i].Num) ~ '" y="' ~ ($y0 + $ph + 22)
                ~ '" text-anchor="middle" font-size="12" fill="' ~ C-TICK ~ '">'
                ~ esc($lab) ~ '</text>');
    }

    if $x-label.chars {
        @p.push('<text x="' ~ ($x0 + $pw / 2) ~ '" y="' ~ ($H - 12)
                ~ '" text-anchor="middle" font-size="13" fill="' ~ C-TEXT ~ '">'
                ~ esc($x-label) ~ '</text>');
    }
    if $y-label.chars {
        my Num $cy = $y0 + $ph / 2;
        @p.push('<text x="18" y="' ~ $cy ~ '" text-anchor="middle" font-size="13" '
                ~ 'fill="' ~ C-TEXT ~ '" transform="rotate(-90 18 ' ~ $cy ~ ')">'
                ~ esc($y-label) ~ '</text>');
    }

    # ── 数据图层 ──────────────────────────────────────────────────
    if $is-bar {
        my Num $bw = $pw / ($n max 1) * 0.72;
        my Num $bz = yp(0e0);
        for 0 ..^ $n -> $i {
            my Num $v  = @ys-num[$i].Num;
            my Num $vy = yp($v);
            my Num $y1 = min($vy, $bz);
            my Num $hh = abs($vy - $bz);
            $hh = 1e0 if $hh < 1e0;
            my Num $cx = xp(@xs-num[$i].Num);
            @p.push('<rect x="' ~ ($cx - $bw / 2) ~ '" y="' ~ $y1
                    ~ '" width="' ~ $bw ~ '" height="' ~ $hh
                    ~ '" rx="2" fill="' ~ C-BAR ~ '"><title>'
                    ~ esc(@labels[$i]) ~ ': ' ~ fmt-num($v)
                    ~ '</title></rect>');
        }
    }
    elsif $t eq 'line' {
        my Str $d = (0 ..^ $n).map({
            my Int $i = $_;
            my Num $cx = xp(@xs-num[$i].Num);
            my Num $cy = yp(@ys-num[$i].Num);
            ($i == 0 ?? 'M' !! 'L') ~ ' ' ~ $cx ~ ' ' ~ $cy
        }).join(' ');
        @p.push('<path d="' ~ $d ~ '" fill="none" stroke="' ~ C-LINE
                ~ '" stroke-width="2.2" stroke-linejoin="round" stroke-linecap="round"/>');
        for 0 ..^ $n -> $i {
            @p.push('<circle cx="' ~ xp(@xs-num[$i].Num) ~ '" cy="'
                    ~ yp(@ys-num[$i].Num) ~ '" r="3.4" fill="' ~ C-LINE ~ '"><title>'
                    ~ esc(@labels[$i]) ~ ': ' ~ fmt-num(@ys-num[$i].Num)
                    ~ '</title></circle>');
        }
    }
    else {   # scatter
        for 0 ..^ $n -> $i {
            @p.push('<circle cx="' ~ xp(@xs-num[$i].Num) ~ '" cy="'
                    ~ yp(@ys-num[$i].Num) ~ '" r="4.2" fill="' ~ C-POINT
                    ~ '" fill-opacity="0.75" stroke="' ~ C-POINT-ED
                    ~ '" stroke-width="0.8"><title>'
                    ~ esc(@labels[$i]) ~ ': ' ~ fmt-num(@ys-num[$i].Num)
                    ~ '</title></circle>');
        }
    }

    @p.push('</svg>');
    @p.join('');
}

# 包一层自包含 HTML（白卡片居中 + 内联 SVG），可直接交给浏览器打开。
our sub chart-html($xs, $ys,
                   Str :$type = 'bar', Str :$title = '', Str :$x-label = '',
                   Str :$y-label = '', Int :$width = 900, Int :$height = 520,
                   Int :$bins = 0, Bool :$numeric-x = False --> Str) is export {
    my Str $svg = chart-svg($xs, $ys, :$type, :$title, :$x-label, :$y-label,
                            :$width, :$height, :$bins, :$numeric-x);
    my Str $page-title = $title.chars ?? $title !! 'Rakuish 图表';

    my Str $css = q:to/CSS/;
  html,body{margin:0;padding:0;background:#f3f4f6;font-family:"Segoe UI",Arial,Helvetica,sans-serif;}
  body{display:flex;align-items:center;justify-content:center;min-height:100vh;}
  .card{background:#fff;border-radius:12px;box-shadow:0 10px 30px rgba(15,23,42,.12);padding:18px;max-width:96vw;}
  svg{display:block;max-width:100%;height:auto;}
CSS

    my Str @h;
    @h.push('<!DOCTYPE html>');
    @h.push('<html lang="zh-CN"><head><meta charset="utf-8">');
    @h.push('<meta name="viewport" content="width=device-width, initial-scale=1">');
    @h.push('<title>' ~ esc($page-title) ~ '</title>');
    @h.push('<style>');
    @h.push($css);
    @h.push('</style></head><body>');
    @h.push('<div class="card">');
    @h.push($svg);
    @h.push('</div></body></html>');
    @h.join("\n") ~ "\n";
}
