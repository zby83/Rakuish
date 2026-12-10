# Rakuish::Search::Panel —— `seek` 的备用屏小窗（1.24.0 / ADR-0089）。
#
# 与 Debug TUI 同一个交互姿势：进入备用屏、画一窗结果、在底部读一行命令、
# 退出时还原屏幕。区别是**不依赖 Anolis** —— seek 的界面只需要「标题 + 列表 +
# 提示行 + 提示符」，用普通 ANSI 逐行重画即可，因此默认就能用。
#
# 1.25.1 / ADR-0091：备用屏序列、读行、宽字符度量已收进 `Rakuish::Term::Screen`
# 与 `Rakuish::Term::Width`，与 Debug TUI 共用；本类只留单列表排版。
#
# 输入是行式的（与 Rakuish 的行编辑器一致）：每行一条查询，空行 = 重画，
# 数字 = 打开第 N 条，q / :q = 退出。列表本身由 Rakuish::Search 提供。
unit class Rakuish::Search::Panel;

use Rakuish::Sys::Term;        # term-size（窗口尺寸默认值）
use Rakuish::Term::Width;      # char-width / clip-width（1.25.1 / ADR-0091）
use Rakuish::Term::Screen;     # 备用屏与读行原语

my constant MIN-COLS = 40;
my constant MIN-ROWS = 8;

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
    self!write(screen-enter());
    $!started = True;
    Nil;
}

method teardown(--> Nil) {
    return unless $!started;
    self!write(screen-leave());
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
        my Str $buf = at(1, 1);
        for @lines.kv -> $y, $l {
            $buf ~= ($y ?? "\r\n" !! '') ~ $l ~ erase-line();
        }
        $buf ~= erase-down();
        self!write($buf);
    }
    @lines.join("\n");
}

# 读一行命令：优先注入的读行器（--tty / 测试），否则进程 stdin。
# EOF 返回 'q'，避免死循环。
method read-line(--> Str) {
    read-line(:reader(&!reader), :eof('q'));
}
