# Rakuish::Search::Panel —— `seek` 的备用屏小窗（1.24.0 / ADR-0089）。
#
# 与 Debug TUI 同一个交互姿势：进入备用屏、画一窗结果、在底部读一行命令、
# 退出时还原屏幕。区别是**不依赖 Anolis** —— seek 的界面只需要「标题 + 列表 +
# 提示行 + 提示符」，用普通 ANSI 逐行重画即可，因此默认就能用。
#
# 输入是行式的（与 Rakuish 的行编辑器一致）：每行一条查询，空行 = 重画，
# 数字 = 打开第 N 条，q / :q = 退出。列表本身由 Rakuish::Search 提供。
unit class Rakuish::Search::Panel;

use Rakuish::Sys::Term;   # term-size（窗口尺寸默认值）

my constant MIN-COLS = 40;
my constant MIN-ROWS = 8;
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

# 按**显示宽度**截断（CJK 占 2 列），保证行不越过窗口右缘。
sub clip-width(Str $s, Int $width --> Str) {
    return '' if $width <= 0;
    my Str $out = '';
    my Int $used = 0;
    for $s.comb -> $g {
        my Int $cw = char-width($g);
        last if $used + $cw > $width;
        $out ~= $g;
        $used += $cw;
    }
    $out;
}

has &.reader;
has $.out is rw;
has Int $.rows = 0;
has Int $.cols = 0;
has Bool $.paint = True;

has Str $.query is rw = '';
has Str $.mode is rw = 'text';     # text | name | ext | path | glob | fuzzy | files
has Str $.engine is rw = 'builtin';
has Str $.root-label is rw = '';
has Str $.notice is rw = '';
has @.results is rw;

has Bool $!started = False;

submethod TWEAK(--> Nil) {
    return if $!rows > 0 && $!cols > 0;
    my %s = term-size;
    $!rows = $!rows > 0 ?? $!rows !! (%s<rows> > 0 ?? %s<rows>.Int !! 24);
    $!cols = $!cols > 0 ?? $!cols !! (%s<cols> > 0 ?? %s<cols>.Int !! 80);
    Nil;
}

method usable(--> Bool) {
    $!rows >= MIN-ROWS && $!cols >= MIN-COLS;
}

# 输出统一走这里：可以是一个 IO 句柄（进程内终端），也可以是闭包
# （引擎模式下由调用方转成 chunk 帧写给持有终端的父进程）。
method !write(Str $text --> Nil) {
    return unless $!out.defined;
    if $!out ~~ Callable {
        try { $!out($text) };
    }
    else {
        $!out.print($text);
        $!out.flush;
    }
    Nil;
}

method start(--> Nil) {
    return unless $!paint && $!out.defined;
    self!write("\e[?1049h\e[2J\e[H\e[?25l");
    $!started = True;
    Nil;
}

method teardown(--> Nil) {
    return unless $!started;
    self!write("\e[0m\e[?25h\e[?1049l");
    $!started = False;
    Nil;
}

method !row-text(%r, Int $n, Int $width --> Str) {
    my Str $loc = (%r<line> // 0).Int > 0
        ?? "{%r<path>}:{%r<line>}" !! (%r<path> // '').Str;
    my Str $text = (%r<text> // '').Str;
    my Str $row = sprintf('%3d  ', $n + 1) ~ ($text.chars ?? "{$loc}  {$text}" !! $loc);
    clip-width($row, $width);
}

my constant MODE-LABEL = %(
    text  => '内容',
    name  => '文件名',
    ext   => '扩展名',
    path  => '路径',
    glob  => '路径 glob',
    fuzzy => '模糊路径',
    files => '文件',
);

method !compose(--> List) {
    my Int $C = $!cols max MIN-COLS;
    my Int $R = $!rows max MIN-ROWS;
    my Str $mode = MODE-LABEL{$!mode} // '搜索';
    my Int $n = @!results.elems;

    my @lines;
    @lines.push: ' ' ~ clip-width(
        "seek · {$mode} · {$n} 匹配 · 引擎 {$!engine}" ~
        ($!root-label.chars ?? " · {$!root-label}" !! ''), $C - 1);
    @lines.push: ' ' ~ '─' x ($C - 2);

    my Int $slots = ($R - 4) max 1;
    my @shown = @!results.head($slots);
    for @shown.kv -> $i, %r {
        @lines.push: ' ' ~ self!row-text(%r, $i, $C - 2);
    }
    @lines.push: ' （无匹配）' unless @shown.elems;
    @lines.push: ' ' ~ '─' x ($C - 2);
    @lines.push: ' ' ~ clip-width(
        $!notice.chars ?? $!notice
            !! 't:内容 · f:文件名 · e:扩展名 · p:路径 · 数字=定位 · q 退出', $C - 2);
    @lines.push: '(seek) ' ~ $!query;
    @lines;
}

# 返回屏幕文本（离屏测试用）；paint 时同时重画备用屏。
method render(--> Str) {
    my @lines = self!compose;
    if $!paint && $!out.defined && $!started {
        my Str $buf = "\e[H";
        for @lines.kv -> $y, $l {
            $buf ~= ($y ?? "\r\n" !! '') ~ $l ~ "\e[K";
        }
        $buf ~= "\e[J";
        self!write($buf);
    }
    @lines.join("\n");
}

# 读一行命令：优先注入的读行器（--tty / 测试），否则进程 stdin。
# EOF 返回 'q'，避免死循环。
method read-line(--> Str) {
    my $r = &!reader;
    my $line = $r.defined ?? $r() !! $*IN.get;
    $line.defined ?? $line.Str !! 'q';
}
