# Rakuish::Debug::Frontend::Tui —— Anolis 分屏前端（1.18.0 / ADR-0083）
#
# 只换渲染，不改调试语义：
#   · 左栏源码窗口（当前行反显），右栏断点 / 调用栈 / 词法变量；
#   · 底部一行程序输出、一行状态提示，最后一行是 `(dbg)` 命令提示符；
#   · 输入仍是「一行一条命令」：read-command 复用注入的 reader，不接管按键。
#
# Anolis 1.1.0 提供的是 Screen / Cell 模型（终端网格），没有 widget 层。
# 因此布局由本文件自己排版，网格与单元格用 Anolis 的 Screen / Cell；
# 绘制到真实终端用 ANSI 光标定位（尺寸与 TTY 事实来自 Rakuish::Sys::Term）。
#
# Anolis 是**可选运行时依赖**：缺失、非控制台或终端过小时由 Session::Debug
# 回落到 Frontend::Plain。构造本类不会 `use Anolis`，只在 available 时 require。

use Rakuish::Debug::Frontend;
use Rakuish::Sys::Term;

unit class Rakuish::Debug::Frontend::Tui does Rakuish::Debug::Frontend;

my constant MIN-ROWS = 14;
my constant MIN-COLS = 60;

# 显示宽度：0 = 组合符 / 零宽，2 = 东亚宽字符，1 = 其余。
my constant WIDE-RANGES = (
    0x1100..0x115F, 0x2E80..0x303E, 0x3041..0x33FF,
    0x3400..0x4DBF, 0x4E00..0x9FFF, 0xA000..0xA4CF,
    0xAC00..0xD7A3, 0xF900..0xFAFF, 0xFE30..0xFE6F,
    0xFF00..0xFF60, 0xFFE0..0xFFE6, 0x1F300..0x1F64F,
    0x1F900..0x1F9FF, 0x20000..0x3FFFD,
);
my constant ZERO-RANGES = (
    0x0300..0x036F, 0x0483..0x0489, 0x0591..0x05BD,
    0x200B..0x200F, 0x2028..0x202E, 0x2060..0x2064,
    0xFE00..0xFE0F, 0xFE20..0xFE2F,
);

sub char-width(Str $g --> Int) {
    return 0 unless $g.chars;
    my Int $o = $g.ord;
    return 0 if ZERO-RANGES.first({ $o ~~ $_ }).defined;
    return 2 if WIDE-RANGES.first({ $o ~~ $_ }).defined;
    1;
}

has &.reader;
has $.out is rw;
has Int $.rows = 0;
has Int $.cols = 0;
has Bool $.paint = True;

has $!cell-type;
has $!screen-type;
has $!screen;
has Bool $!probed = False;
has Bool $!available = False;
has @!grid;
has %!view;
has @!output;
has Str $!out-buf = '';
has @!messages;
has Bool $!painted = False;

submethod TWEAK {
    self!probe;
    self!detect-size;
}

method !probe(--> Nil) {
    return if $!probed;
    $!probed = True;
    # require 在块级作用域里只做「词法加载」，所以从返回值取包，而不是 ::()。
    my $mod = try { require Anolis };
    return if $mod =:= Nil;
    my %who := $mod.WHO;
    return unless (%who<Cell>:exists) && (%who<Screen>:exists);
    $!cell-type   = %who<Cell>;
    $!screen-type = %who<Screen>;
    $!available = True;
    Nil;
}

method available(--> Bool) {
    self!probe;
    $!available;
}

method usable(--> Bool) {
    return False unless self.available;
    # 真正绘制时才要求控制台；测试用 :paint(False) 离屏取屏幕文本。
    return False if $!paint && !stdout-is-console;
    $!rows >= MIN-ROWS && $!cols >= MIN-COLS;
}

# 降级时给 Plain 的一句说明；空串表示不需要提示（例如本来就不是终端）。
method fallback-note(--> Str) {
    return '未安装 Anolis，已降级为文本调试；可用 `zef install Anolis` 启用分屏界面。'
        unless self.available;
    return '' if $!paint && !stdout-is-console;
    return "终端太小（至少 {MIN-COLS}×{MIN-ROWS} 字符），已降级为文本调试。"
        unless self.usable;
    '';
}

method !detect-size(--> Nil) {
    return if $!rows > 0 && $!cols > 0;
    my %s = term-size;
    $!rows = $!rows > 0 ?? $!rows !! (%s<rows> > 0 ?? %s<rows>.Int !! 24);
    $!cols = $!cols > 0 ?? $!cols !! (%s<cols> > 0 ?? %s<cols>.Int !! 80);
    Nil;
}

method !blank(--> Mu) {
    $!cell-type.new(:char(' '), :sgr(''));
}

method !put(Str $text, Int $x, Int $y, Int $w, Str :$sgr = '', Bool :$rev = False) {
    return if $w <= 0 || $y < 0 || $y >= $!rows || $x < 0 || $x >= $!cols;
    my Str $style = $rev ?? ($sgr.chars ?? "{$sgr};7" !! '7') !! $sgr;
    my Str $t = $text.subst("\t", '    ', :g);
    my @row := @!grid[$y];
    my Int $used = 0;
    my Int $col  = $x;
    for $t.comb -> $g {
        my Int $cw = char-width($g);
        next if $cw == 0;
        last if $used + $cw > $w || $col + $cw > $!cols;
        @row[$col] = $!cell-type.new(:char($g), :sgr($style));
        @row[$col + 1] = $!cell-type.new(:char(''), :sgr($style))
            if $cw == 2 && $col + 1 < $!cols;
        $col  += $cw;
        $used += $cw;
    }
    while $used < $w && $col < $!cols {
        @row[$col] = $!cell-type.new(:char(' '), :sgr($style));
        $col  += 1;
        $used += 1;
    }
}

method !hsep(Int $y, Str :$sgr = '90') {
    self!put('─' x $!cols, 0, $y, $!cols, :$sgr);
}

method !section(Str $title, @lines, Int $x, Int $y, Int $w, Int $h, Str :$empty = '（无）') {
    return if $h <= 0 || $w <= 0;
    self!put($title, $x, $y, $w, sgr => '1');
    my Int $row  = $y + 1;
    my Int $last = $y + $h - 1;
    if @lines.elems {
        for @lines -> $line {
            last if $row > $last;
            self!put($line.Str, $x, $row, $w);
            $row += 1;
        }
    }
    elsif $row <= $last {
        self!put($empty, $x, $row, $w, sgr => '90');
    }
}

method !reason-label(Str $reason, $bp --> Str) {
    given $reason {
        when 'entry'      { '等待命令' }
        when 'breakpoint' {
            my Int $n = ($bp // -1).Int;
            $n >= 0 ?? "命中断点 #{$n}" !! '命中断点'
        }
        when 'exception'  { '程序异常' }
        when 'step'       { '单步完成' }
        default           { '' }
    }
}

method !rebuild(--> Nil) {
    return unless $!available;
    self!detect-size;
    return unless $!rows >= MIN-ROWS && $!cols >= MIN-COLS;

    @!grid = ();
    for ^$!rows {
        my @row;
        @row.push(self!blank) for ^$!cols;
        @!grid.push(@row);
    }
    $!screen = $!screen-type.new unless $!screen.defined;
    $!screen.grid = @!grid;

    my Int $R = $!rows;
    my Int $C = $!cols;

    my Int $left-w = ($C * 3 div 5) max 36;
    $left-w = $C - 20 if $left-w > $C - 20;
    my Int $right-x = $left-w + 1;
    my Int $right-w = $C - $right-x;

    my Str $fp = (%!view<file> // '').Str;
    my Int $ln = (%!view<line> // 0).Int;
    my Int $th = (%!view<thread> // 0).Int;
    my Str $tag = self!reason-label((%!view<reason> // '').Str, %!view<bp-id> // -1);
    my Str $where = $ln > 0 ?? "{$fp}:{$ln}" !! (%!view<script> // $fp).Str;
    my Str $head = ' debug · ' ~ $where
        ~ ($th > 0 ?? " · 线程 {$th}" !! '')
        ~ ($tag.chars ?? " · {$tag}" !! '');
    self!put($head, 0, 0, $C, sgr => '1');
    self!hsep(1);

    my Int $top    = 2;
    my Int $body-h = $R - 6;
    my Int $bottom = $top + $body-h - 1;

    my @src = (%!view<source> // ()).list;
    if @src.elems {
        my Int $row = $top;
        for @src -> %l {
            last if $row > $bottom;
            my Bool $cur = ?(%l<current> // False);
            my Str $mark = $cur ?? '>' !! ' ';
            my Str $line = $mark ~ sprintf('%4d', (%l<n> // 0).Int) ~ '  ' ~ (%l<text> // '').Str;
            self!put($line, 0, $row, $left-w, :rev($cur));
            $row += 1;
        }
    }
    else {
        self!put('（没有可显示的源码）', 0, $top, $left-w, sgr => '90');
    }

    for $top .. $bottom -> $y {
        self!put('│', $left-w, $y, 1, sgr => '90');
    }

    my Int $bp-h = max(2, $body-h div 3);
    my Int $st-h = max(2, $body-h div 3);
    my Int $lc-h = $body-h - $bp-h - $st-h;

    my Int $ry = $top;
    self!section('断点', (%!view<breakpoints> // ()).list, $right-x, $ry, $right-w, $bp-h);
    $ry += $bp-h;
    self!section('调用栈', (%!view<frames> // ()).list, $right-x, $ry, $right-w, $st-h);
    $ry += $st-h;
    if $lc-h > 0 {
        my @locals = (%!view<locals> // ()).list;
        my Str $hint = (%!view<locals-loaded> // False) ?? '（无）' !! '（按 l 查看）';
        self!section('变量', @locals, $right-x, $ry, $right-w, $lc-h, :empty($hint));
    }

    self!hsep($R - 4);
    my Str $out-line = $!out-buf.chars ?? $!out-buf !! (@!output.elems ?? @!output.tail !! '');
    self!put($out-line.chars ?? "输出: {$out-line}" !! '', 0, $R - 3, $C, sgr => '90');
    my Str $msg = @!messages.elems ?? @!messages.tail
        !! 's/n/f/c 单步 · b 断点 · p/l 变量 · bt 栈 · h 帮助 · q 退出';
    self!put($msg, 0, $R - 2, $C, sgr => (@!messages.elems ?? '' !! '90'));
    self!put('(dbg) ', 0, $R - 1, 6);
    Nil;
}

method !paint(--> Nil) {
    return unless $!paint && $!available && $!out.defined;
    return unless @!grid.elems;
    my Str $buf = '';
    if !$!painted {
        $buf ~= "\e[?1049h\e[?25l\e[2J";
        $!painted = True;
    }
    $buf ~= "\e[1;1H";
    for @!grid.kv -> $y, @row {
        $buf ~= "\e[{ $y + 1 };1H";
        my Str $cur = '∅';
        for @row -> $c {
            my Str $ch = $c.char;
            next unless $ch.chars;
            my Str $sg = ($c.sgr // '').Str;
            if $sg ne $cur {
                $buf ~= $sg.chars ?? "\e[0;{$sg}m" !! "\e[0m";
                $cur = $sg;
            }
            $buf ~= $ch;
        }
    }
    $buf ~= "\e[0m\e[{$!rows};7H";
    $!out.print($buf);
    $!out.flush;
    Nil;
}

method !repaint(--> Nil) {
    return unless @!grid.elems;
    self!rebuild;
    self!paint;
}

method render-stop(%view) {
    %!view = %view;
    self!rebuild;
    self!paint;
}

method render-output(Str $chunk) {
    return unless $chunk.chars;
    $!out-buf ~= $chunk;
    my @parts = $!out-buf.split("\n", :skip-empty);
    if @parts.elems > 1 {
        $!out-buf = @parts.pop;
        @!output.push($_) for @parts;
        @!output = @!output.tail(50).Array if @!output.elems > 50;
    }
    self!repaint;
}

method note(Str $text) {
    @!messages.push($_) for $text.lines;
    @!messages = @!messages.tail(50).Array if @!messages.elems > 50;
    self!repaint;
}

method read-command(--> Str) {
    if $!paint && $!painted && $!out.defined {
        $!out.print("\e[{$!rows};7H");
        $!out.flush;
    }
    my $r = &!reader;
    my $line = $r.defined ?? $r() !! $*IN.get;
    return 'q' unless $line.defined;
    $line.Str;
}

method teardown(--> Nil) {
    return unless $!painted && $!out.defined;
    $!out.print("\e[0m\e[?25h\e[?1049l");
    $!out.flush;
    $!painted = False;
    Nil;
}

# 测试与诊断用：当前网格的纯文本（不含 ANSI），行内保留空格。
method screen-text(--> Str) {
    return '' unless @!grid.elems;
    @!grid.map({ @$_.map({ .char }).join }).join("\n");
}
