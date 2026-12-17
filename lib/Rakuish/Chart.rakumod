# Rakuish::Chart —— 自包含 SVG / HTML 图表渲染 + 终端文本图（1.13.0 / V-400…V-405）。
#
# HTML 路径为什么不用 JavaScript::D3 / Python：
#   · chart 命令要能在离线、无 Python、无额外依赖的机器上直接弹图；
#   · 需要可单测（纯函数进、字符串出），不需要每次开子进程；
#   · 前端只认浏览器，HTML + 内联 SVG 足够，还天然适应缩放。
# 所以这里只做最薄的一层：把 (x, y) 或数值序列渲染成 SVG 字符串，
# 再包一层居中卡片 HTML。1.8.0 起额外提供 chart-run：把 Table / 行数组 /
# 列式 Hash 等内存值归一化、落盘、按平台打开浏览器——Shell 命令与 DSL 的
# `chart($t)` 共用这一条路径，列选择与错误文案不会各写一套。
# 1.9.0 起再加 chart-text-run：同一条归一化路径，改用 Text::Plot 在终端
# 直接出 ASCII 图（不落盘、不开浏览器）。Text::Plot 是可选依赖，只在真正
# 调用 text 模式时通过 EVAL 加载，缺失时返回安装提示，不影响 HTML 路径。

unit module Rakuish::Chart;

# 1.10.0 / V-403：后端选路层。
#   · Backend 只放角色 + 注册表 + 选路，不 use 任何实现；
#   · 各实现模块末尾各自 register-backend，这里 use 一下就完成注册；
#   · 都是**可选依赖**：gnuplot 探测可执行文件、py 探测 matplotlib、
#     terminal 探测 Text::Plot、plotext 探测 python+plotext；
#     没装时后端 available=False，auto 选路自然跳过，native 永远在。
# 用 need 而不是 use：本模块要自己再导出 backend-summary，不能和导入的
# 同名符号冲突；其余符号一律全限定。
need Rakuish::Chart::Backend;
use Rakuish::Chart::Gnuplot;
use Rakuish::Chart::Py;
# 1.11.0 / V-404：dumb 格式的两个补充后端（纯 Raku / plotext）。
use Rakuish::Chart::Terminal;
use Rakuish::Chart::Plotext;
use Rakuish::Chart::QuickCharts;   # 1.13.0：bar / hist 的终端柱状图（V-405）

use Rakuish::Data::Table;
# 1.33.2 / Phase 2 Batch 2：need Rakuish::Data 先于 Duck —— `Rakuish::Data` 模块
# 未加载时，类 Rakuish::Data::Table 的包名会把长名 Rakuish::Data::Duck 解析成
# Rakuish::Data::Table::Rakuish::Data::Duck（t/106 实测，之前靠 Session 编译期
# need Data 掩盖）。Chart 已懒加载，加载 Data 无妨。
need Rakuish::Data;
use Rakuish::Data::Duck;   # 1.14.0：Frame 下推助手（纯 Raku，不引入 Duckula 编译依赖）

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

# ── 1.8.0 / V-401：内存值 → 图表 ─────────────────────────────────────
#
# 支持五种形态：
#   · Rakuish::Data::Table                  列 + 行 Hash
#   · [ {...}, {...} ]                      行数组（JSON 对象的数组）
#   · { a => [1,2], b => [3,4] }            列式 Hash（JSON 的对象-of-数组）
#   · { a => 1, b => 2 }                    分类 / 数值（单层 Hash）
#   · [1, 2, 3]                             纯数值序列（x = 行号）
#
# 表格型数据里 x / y 都可省略：y 取第一个全数值列（退化为「含数值」列），
# x 取第一个非数值列，否则行号；scatter 省略 x 时优先找第二个数值列。
# 归一化失败返回 %(ok => False, error => ...)，不抛异常——Shell 要把它
# 变成 Result，DSL 要把它变成 X::Rakuish::Data，错误出口由调用方决定。

my sub series-fail(Str $msg --> Hash) { %(ok => False, error => $msg) }

# 从列名 + 行 Hash 里选轴、取数。@cols 顺序稳定，用于「可用列」提示。
my sub series-from-rows(@cols, @rows, Str $type, Str $xin, Str $yin,
                        Int $cap --> Hash) {
    my %kind;
    for @cols -> Str $c {
        my Int $seen = 0;
        my Int $nums = 0;
        for @rows -> %row {
            my $v = %row{$c};
            next unless $v.defined;
            $seen++;
            $nums++ if num-of($v).defined;
        }
        %kind{$c} = ($seen > 0 && $nums == $seen) ?? 'num'
                  !! ($nums > 0 ?? 'hasnum' !! 'str');
    }

    my Str $y = $yin;
    unless $y.chars {
        my @strict = @cols.grep({ %kind{$_} eq 'num' }).List;
        my @loose  = @cols.grep({ %kind{$_} eq 'hasnum' }).List;
        $y = @strict.elems ?? @strict[0] !! (@loose.elems ?? @loose[0] !! '');
        unless $y.chars {
            return series-fail("没有数值列可画；请用 :y 指定（可用列: {@cols.join(', ')}）");
        }
    }
    unless $y (elem) @cols {
        return series-fail("未知列: {$y}（可用: {@cols.join(', ')}）");
    }

    my Str $x = $xin;
    unless $x.chars {
        # scatter 的两个轴都该是数值；优先找 y 之外的数值列，找不到再退回
        # 第一个非数值列（渲染层会把分类轴当行序，不会崩）。
        if $type eq 'scatter' {
            my @num = @cols.grep({ $_ ne $y && (%kind{$_} eq 'num') }).List;
            $x = @num.elems ?? @num[0] !! '';
        }
        unless $x.chars {
            my @str = @cols.grep({ $_ ne $y && (%kind{$_} eq 'str') }).List;
            $x = @str.elems ?? @str[0] !! '';
        }
    }
    if $x.chars && !($x (elem) @cols) {
        return series-fail("未知列: {$x}（可用: {@cols.join(', ')}）");
    }

    my Bool $numx = so ($x.chars && (%kind{$x} eq 'num'));
    my @xs;
    my @ys;
    my Int $skipped = 0;
    my Int $seen-rows = 0;
    for @rows -> %row {
        last if $cap > 0 && $seen-rows >= $cap;
        $seen-rows++;
        my $yn = num-of(%row{$y});
        unless $yn.defined { $skipped++; next }
        @ys.push($yn.Num);
        @xs.push($x.chars ?? (%row{$x} // '').Str !! $seen-rows.Str);
    }
    unless @ys.elems {
        return series-fail("列 {$y} 没有可用数值（共跳过 {$skipped} 行）");
    }

    %(ok => True, xs => @xs.List, ys => @ys.List,
      xcol => $x, ycol => $y, 'numeric-x' => $numx, skipped => $skipped);
}

# 行数组：列取所有 Hash 键的并集（首次出现顺序），缺的键按未定义跳过。
my sub series-from-array(@items, Str $type, Str $x, Str $y, Int $cap --> Hash) {
    return series-fail('空数据：数组里没有任何元素') unless @items.elems;

    my @hashes = @items.grep({ $_ ~~ Associative }).List;
    if @hashes.elems == @items.elems {
        my @cols;
        for @hashes -> %row {
            for %row.keys -> $k {
                my Str $ks = $k.Str;
                @cols.push($ks) unless $ks (elem) @cols;
            }
        }
        return series-fail('行数组里没有任何列') unless @cols.elems;
        @cols = @cols.sort.List;
        return series-from-rows(@cols, @hashes, $type, $x, $y, $cap);
    }

    # 纯数值序列：x = 行号，y = 值；混进非数值的行跳过并计数。
    my Bool $all-scalar = @items.grep({ $_ ~~ Associative || $_ ~~ Positional }).elems == 0;
    unless $all-scalar {
        return series-fail('数组元素既不是全 Hash，也不是纯标量；无法判断列');
    }
    my @xs;
    my @ys;
    my Int $skipped = 0;
    my Int $i = 0;
    for @items -> $v {
        last if $cap > 0 && $i >= $cap;
        $i++;
        my $yn = num-of($v);
        unless $yn.defined { $skipped++; next }
        @ys.push($yn.Num);
        @xs.push($i.Str);
    }
    unless @ys.elems {
        return series-fail("数组里没有可用数值（共跳过 {$skipped} 个元素）");
    }
    %(ok => True, xs => @xs.List, ys => @ys.List,
      xcol => 'index', ycol => 'value', 'numeric-x' => False, skipped => $skipped);
}

# Hash：列式（值是等长数组）→ 转成行；单层数值 → 键当分类标签。
my sub series-from-hash(%h, Str $type, Str $x, Str $y, Int $cap --> Hash) {
    return series-fail('空数据：Hash 里没有任何键') unless %h.elems;

    # 统一成 Str 键（JSON::Fast 本来就是 Str；手写 { 1 => 2 } 也照样能画）。
    my %h2;
    for %h.kv -> $k, $v { %h2{$k.Str} = $v }
    my @keys = %h2.keys.sort.List;
    my Bool $columnar = @keys.grep({ !(%h2{$_} ~~ Positional) }).elems == 0;
    if $columnar {
        my Int $len = %h2{@keys[0]}.elems;
        for @keys -> Str $k {
            unless %h2{$k}.elems == $len {
                return series-fail(
                    "列式 Hash 的每列长度必须一致（{$k} 有 {%h2{$k}.elems} 项，应为 {$len}）");
            }
        }
        return series-fail('列式 Hash 的列都是空的') if $len == 0;

        my @rows;
        for 0 ..^ $len -> $i {
            my %row;
            for @keys -> Str $k { %row{$k} = %h2{$k}[$i] }
            @rows.push(%row);
        }
        return series-from-rows(@keys, @rows, $type, $x, $y, $cap);
    }

    # 单层 Hash：所有值都得能转数值，否则无法当成 y。
    my @xs;
    my @ys;
    my Int $skipped = 0;
    for @keys -> Str $k {
        last if $cap > 0 && @ys.elems >= $cap;
        my $yn = num-of(%h2{$k});
        unless $yn.defined { $skipped++; next }
        @ys.push($yn.Num);
        @xs.push($k);
    }
    unless @ys.elems {
        return series-fail(
            'Hash 的值不是数值；分类画图请用行数组或列式 Hash（可用键: ' ~ @keys.join(', ') ~ '）');
    }
    %(ok => True, xs => @xs.List, ys => @ys.List,
      xcol => '', ycol => 'value', 'numeric-x' => False, skipped => $skipped);
}

# 1.14.0：Duckula::Frame 的下推路径。只取 x / y 需要的两列 + LIMIT，
# 数值探测仍在 Raku 侧做（DuckDB 的 VARCHAR 里也可能有数字，不能只看 dtype）。
# 没有严格数值列时退回前 5,000 行按值探测，规则与 Table 完全一致。
my constant FRAME-SERIES-CAP = 50_000;

my sub kind-numeric(Str $k --> Bool) { $k eq 'int' || $k eq 'num' }

my sub series-from-frame(
    $df,
    Str $type,
    Str $xin,
    Str $yin,
    Int $cap,
    --> Hash
) {
    my %kinds = Rakuish::Data::Duck::frame-kinds($df);
    my @cols = $df.names.List.map(*.Str).List;
    return series-fail('空表：没有列') unless @cols.elems;

    my Int $limit = $cap > 0 ?? $cap !! FRAME-SERIES-CAP;

    if $yin.chars && !($yin (elem) @cols) {
        return series-fail("未知列: {$yin}（可用: {@cols.join(', ')}）");
    }
    if $xin.chars && !($xin (elem) @cols) {
        return series-fail("未知列: {$xin}（可用: {@cols.join(', ')}）");
    }

    my @strict = @cols.grep({ kind-numeric(%kinds{$_} // 'str') }).List;

    # 没有严格数值列可下推：取前 5,000 行，交给与 Table 完全相同的探测逻辑。
    if !$yin.chars && !@strict.elems {
        my Int $probe = $cap > 0 ?? $cap !! 5_000;
        my $slice = Rakuish::Data::Duck::frame-head($df, :limit($probe));
        return series-from-rows($slice.columns.List, $slice.rows.List,
                                $type, $xin, $yin, 0);
    }

    my Str $y = $yin.chars ?? $yin !! @strict[0];

    my Str $x = $xin;
    if !$x.chars {
        my @cand;
        if $type eq 'scatter' {
            @cand = @cols.grep({ $_ ne $y && kind-numeric(%kinds{$_} // 'str') }).List;
        }
        unless @cand.elems {
            @cand = @cols.grep({ $_ ne $y && !kind-numeric(%kinds{$_} // 'str') }).List;
        }
        $x = @cand.elems ?? @cand[0] !! '';
    }

    my @sel = $y;
    @sel.push($x) if $x.chars && $x ne $y;
    my $t = Rakuish::Data::Duck::frame-head($df, :limit($limit), :cols(@sel));
    series-from-rows($t.columns.List, $t.rows.List, $type, $x, $y, 0);
}

# 把任意受支持的内存值归一化成 xs / ys / 轴名 / 跳过数。
my sub chart-series($data, Str $type, Str $x, Str $y, Int $limit --> Hash) {
    my Str $t = $type.lc.trim;
    unless $t (elem) <bar line scatter hist> {
        return series-fail("不支持的类型: {$t}（可选 bar / line / scatter / hist）");
    }
    my Int $cap = $limit > 0 ?? $limit !! 0;

    if Rakuish::Data::Duck::frame-value($data) {
        return series-from-frame($data, $t, $x, $y, $cap);
    }
    if $data ~~ Rakuish::Data::Table {
        return series-fail('空表：没有列') unless $data.columns.elems;
        return series-from-rows($data.columns.List, $data.rows.List, $t, $x, $y, $cap);
    }
    if $data ~~ Associative {
        return series-from-hash($data.Hash, $t, $x, $y, $cap);
    }
    if $data ~~ Positional {
        return series-from-array($data.List, $t, $x, $y, $cap);
    }
    series-fail('chart 只支持 Table、Duckula Frame、Hash、数组；收到的是 ' ~ $data.^name);
}

# 默认输出：会话 cwd 下的 .rakuish-charts/，文件名带时间戳 + pid + token。
# 1.10.0 / V-403：多了 $ext —— 后端输出可能是 png/svg，默认名不能再写死 .html。
my sub chart-default-path(Str :$ext = 'html' --> Str) {
    my $now = DateTime.now;
    my Str $stamp = sprintf('%04d%02d%02d-%02d%02d%02d',
                            $now.year, $now.month, $now.day,
                            $now.hour, $now.minute, $now.second);
    my Str $token = (rand * 1e6).Int.base(16);
    my Str $clean = $ext.chars ?? $ext.lc !! 'html';
    ".rakuish-charts/chart-{$stamp}-{$*PID}-{$token}.{$clean}";
}

# 按平台打开本地文件。成功返回 ''，失败返回错误消息；文件已经写好，
# 所以调用方不该因为浏览器起不来而判定整条命令失败。
our sub open-chart($sys, Str $path --> Str) is export {
    my Str $os = $*DISTRO.name.lc;
    my @cmd = $*DISTRO.is-win
        ?? ('cmd', '/c', 'start', '', $path)
        !! ($os ~~ /macos|darwin/ ?? ('open', $path) !! ('xdg-open', $path));
    try {
        my $h = $sys.spawn(@cmd[0], |@cmd[1 .. *]);
        start { try $sys.wait($h) }
        return '';
    }
    $!.message;
}

# ── 1.10.0 / V-403：native 后端 —— 就是 1.9.0 那套手写 SVG/HTML ─────────
# 包成后端只是为了对齐契约，行为与旧路径逐字一致：零依赖、永远是默认。
# 它是唯一不需要探测的后端，所以 priority 给到最高，auto 时自然兜底。
class Backend::Native does Rakuish::Chart::Backend::Backend {
    method name(--> Str) { 'native' }

    method capabilities(--> Hash) {
        %( type => set(<bar line scatter hist>),
           to   => set(<html svg>) );
    }

    method priority(--> Int) { 100 }

    method render(%spec, $sys, Str :$to!, Str :$out = '' --> Hash) {
        my Str $body = $to eq 'svg'
            ?? chart-svg(%spec<xs>, %spec<ys>,
                         :type(%spec<type>),
                         :title(%spec<title> // ''),
                         :x-label(%spec<x-label> // ''),
                         :y-label(%spec<y-label> // ''),
                         :width((%spec<width> // 900).Int),
                         :height((%spec<height> // 520).Int),
                         :bins((%spec<bins> // 0).Int),
                         :numeric-x(so %spec<numeric-x>))
            !! chart-html(%spec<xs>, %spec<ys>,
                          :type(%spec<type>),
                          :title(%spec<title> // ''),
                          :x-label(%spec<x-label> // ''),
                          :y-label(%spec<y-label> // ''),
                          :width((%spec<width> // 900).Int),
                          :height((%spec<height> // 520).Int),
                          :bins((%spec<bins> // 0).Int),
                          :numeric-x(so %spec<numeric-x>));

        my $wr;
        my $werr;
        try {
            $wr = $sys.write($out, $body, :mkdir);
            CATCH { default { $werr = $_ } }
        }
        return %(ok => False, error => $werr.message, backend => 'native')
            if $werr.defined;

        %(ok => True, path => $wr.path.Str.subst(:g, '\\', '/'),
          format => ($to eq 'svg' ?? 'image/svg+xml' !! 'text/html'),
          backend => 'native', points => (%spec<ys> // ()).elems);
    }
}

Rakuish::Chart::Backend::register-backend(Backend::Native.new);

# Chart 是门面：把最常用的后端清单再导出一次，`use Rakuish::Chart` 就能查。
our sub backend-summary(--> Str) is export {
    Rakuish::Chart::Backend::backend-summary();
}

# 一条完整路径：归一化 → 选后端 → 渲染 → 落盘 →（可选）打开浏览器。
# 返回 Hash 而不是 Result：Shell 与 DSL 对成功/失败的外层表达不同。
#
# 1.10.0 / V-403 起多了两个入参，老调用方不传就等价于旧行为：
#   :$to      auto | html | svg | png | dumb | term(=text)
#   :$backend auto | native | gnuplot | py
# 纪律：显式指定后端但不可用/不支持 → 直接报错，**不静默降级**。
our sub chart-run($sys, $data,
                  Str :$type = 'bar', Str :$x = '', Str :$y = '',
                  Str :$title = '', Str :$out = '', Bool :$open = True,
                  Int :$bins = 0, Int :$limit = 0,
                  Str :$to = 'auto', Str :$backend = 'auto' --> Hash) is export {

    # 文本图先短路：1.9.0 的 --text 就是文本图，不落盘、不开浏览器。
    my Str $want-to = $to.lc.trim;
    if $want-to eq 'term' || $want-to eq 'text' {
        return chart-text-run($data, :$type, :$x, :$y, :$title, :$limit);
    }

    my %series = chart-series($data, $type, $x, $y, $limit);
    return %series unless %series<ok>;

    my Str $xcol = %series<xcol>;
    my Str $ycol = %series<ycol>;
    my Str $title-use = $title.chars ?? $title !! ($ycol.chars ?? $ycol !! '图表');

    my Str $fmt = ($want-to eq 'auto' || $want-to eq '') ?? 'html' !! $want-to;

    my %spec =
        type      => $type.lc.trim,
        xs        => %series<xs>.List,
        ys        => %series<ys>.List,
        title     => $title-use,
        'x-label' => $xcol,
        'y-label' => $ycol,
        xcol      => $xcol,
        ycol      => $ycol,
        bins      => $bins,
        'numeric-x' => %series<numeric-x>,
        width     => 900,
        height    => 520;

    my $bk;
    my $berr;
    try {
        $bk = Rakuish::Chart::Backend::pick-backend(%spec, :to($fmt), :want($backend));
        CATCH { default { $berr = $_ } }
    }
    return %(ok => False, error => $berr.message) if $berr.defined;

    my Str $mime = $fmt eq 'png'  ?? 'image/png'
                 !! $fmt eq 'svg'  ?? 'image/svg+xml'
                 !! $fmt eq 'dumb' ?? 'text/plain'
                 !! 'text/html';
    my Str $rel = $out.chars ?? $out
        !! chart-default-path(ext => Rakuish::Chart::Backend::ext-of($mime));

    my %R;
    my $rerr;
    try {
        %R = $bk.render(%spec, $sys, :to($fmt), :out($rel));
        CATCH { default { $rerr = $_ } }
    }
    return %(ok => False, error => $rerr.message,
             backend => $bk.name) if $rerr.defined;
    return %R unless %R<ok>;

    my Int $cap = $limit > 0 ?? $limit !! 0;

    # 终端文本后端（gnuplot dumb）：不落盘，把文本原样交回调用方。
    if (%R<text> // '').chars {
        return %(ok => True, text => %R<text>.Str, type => $type,
                 path => '', opened => False, 'open-error' => '',
                 points => %R<points> // %series<ys>.elems,
                 skipped => %series<skipped>,
                 xcol => $xcol, ycol => $ycol,
                 'numeric-x' => %series<numeric-x>, limit => $cap,
                 format => %R<format> // $mime,
                 backend => %R<backend> // $bk.name);
    }

    my Str $abs = %R<path>.Str;
    my Str $open-err = '';
    my Bool $opened = False;
    # dumb 是终端文本，别拿浏览器去开它。
    if $open && $fmt ne 'dumb' {
        $open-err = open-chart($sys, $abs);
        $opened = $open-err.chars == 0;
    }

    # 旧字段一个不动，只在尾部追加 format / backend，保持向下兼容。
    %(ok => True, path => $abs.subst(:g, '\\', '/'), type => $type,
      points => %R<points> // %series<ys>.elems, skipped => %series<skipped>,
      xcol => $xcol, ycol => $ycol, 'numeric-x' => %series<numeric-x>,
      opened => $opened, 'open-error' => $open-err, limit => $cap,
      format => %R<format> // $mime, backend => %R<backend> // $bk.name);
}

# ── 1.9.0 / V-402：终端文本图（Text::Plot，可选依赖）───────────────────
# 与 chart-run 共用 chart-series 的列选择 / 归一化 / 错误文案，只是把
# 渲染从 HTML 换成 Text::Plot 的 ASCII。不写文件、不开浏览器，直接返回
# 字符串给 Shell / DSL 渲染。Text::Plot 缺失时会话照常工作，只本条报错。

my constant TEXT-WIDTH  = 60;
my constant TEXT-HEIGHT = 16;

# 只在 text 模式真正执行时才加载 Text::Plot：用 EVAL 包一层 `use`，
# 避免把它变成模块级硬依赖（zef 安装、HTML 路径都不该受它影响）。
our sub chart-text-run($data,
                       Str :$type = 'bar', Str :$x = '', Str :$y = '',
                       Str :$title = '', Int :$limit = 0 --> Hash) is export {

    my %series = chart-series($data, $type, $x, $y, $limit);
    return %series unless %series<ok>;

    my Str $xcol = %series<xcol>;
    my Str $ycol = %series<ycol>;
    my Str $tt = $title.chars ?? $title !! ($ycol.chars ?? $ycol !! '图表');
    my Str $t  = $type.lc.trim;
    my Int $ww = TEXT-WIDTH;
    my Int $hh = TEXT-HEIGHT;

    my @yvals = %series<ys>.List;

    my Str $text;
    my Str $err;
    my Str $renderer = '';

    # 1.13.0 / V-405：bar / hist 优先用 Terminal::QuickCharts 画真柱状图
    # （bar 一格一根、hist 先分箱再画计数）。没装或渲染失败时退回 Text::Plot；
    # 显式 --backend 仍走 Backend 那条路，不受这里影响。
    if ($t eq 'bar' || $t eq 'hist')
        && Rakuish::Chart::QuickCharts::quickcharts-available() {
        try {
            $text = Rakuish::Chart::QuickCharts::quickcharts-text(@yvals,
                :labels(%series<xs>.List), :type($t), :title($tt), :width($ww));
            $renderer = 'quickcharts';
            CATCH { default { $text = ''; $renderer = '' } }
        }
    }

    unless $renderer.chars {
        try {
            if $t eq 'hist' {
                # Text::Plot 的直方图自动分箱，不接 --bins。
                $text = EVAL(q:to/TEXT-HIST/, :@yvals, :$tt, :$ww, :$hh);
use Text::Plot;
my %o = :title($tt), :width($ww), :height($hh);
text-histogram(@yvals, |%o);
TEXT-HIST
            }
            else {
                # 分类轴在文本图里退化成行号（Text::Plot 只认数值 x）。
                my @xvals = %series<numeric-x>
                    ?? %series<xs>.map({ num-of($_) // 0 }).List
                    !! (1 .. @yvals.elems).List;
                $text = EVAL(q:to/TEXT-LIST/, :@xvals, :@yvals, :$tt, :$ww, :$hh, :$xcol, :$ycol);
use Text::Plot;
my %o = :title($tt), :width($ww), :height($hh);
%o<xLabel> = $xcol if $xcol.chars;
%o<yLabel> = $ycol if $ycol.chars;
text-list-plot(@xvals, @yvals, |%o);
TEXT-LIST
            }
            $renderer = 'text-plot';
            CATCH {
                default {
                    my Str $m = $_.message;
                    $err = ($m.contains('Text::Plot') || $m.contains('Could not find'))
                        ?? '需要 Text::Plot 模块：zef install Text::Plot'
                        !! "文本图渲染失败：{$m}";
                }
            }
        }
    }
    # 元数据在成功 / 失败两条路都返回：缺 Text::Plot 时调用方仍能拿到
    # type / points / 列名，便于「只跳过渲染、不丢 plumbing」的测试与诊断。
    my Int $cap = $limit > 0 ?? $limit !! 0;
    my %meta =
        type => $t, points => @yvals.elems, skipped => %series<skipped>,
        xcol => $xcol, ycol => $ycol, 'numeric-x' => %series<numeric-x>,
        limit => $cap, renderer => $renderer;

    return %(ok => False, error => $err, |%meta) if $err.defined;

    %(ok => True, text => $text, |%meta);
}
