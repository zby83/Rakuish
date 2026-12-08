# Rakuish::Debug::Frontend::Plain —— stdin/stdout 前端（1.16.0 / ADR-0081）
#
# 无 TTY / Anolis 缺失时的降级形态，也是测试直接驱动的形态：
#   · read-command 用注入的 reader 闭包（与 paste 一致），EOF 等价于 q；
#   · 输出全部是纯文本，前缀 [debug]；
#   · 测试里把 echo-prompt 关掉，就不会把 "(dbg) " 混进断言。

use Rakuish::Debug::Frontend;

unit class Rakuish::Debug::Frontend::Plain does Rakuish::Debug::Frontend;

has &.reader;
has $.out is rw;
has Bool $.echo-prompt = True;

method read-command(--> Str) {
    if $!echo-prompt {
        $!out.print('(dbg) ');
        $!out.flush;
    }
    my $r = &!reader;
    my $line = $r.defined ?? $r() !! $*IN.get;
    return 'q' unless $line.defined;   # EOF 等价于退出调试
    $line.Str;
}

method render-output(Str $chunk) {
    $!out.print($chunk);
    $!out.flush;
}

method note(Str $text) {
    $!out.say($text);
    $!out.flush;
}

method render-stop(%view) {
    my Str $reason = (%view<reason> // '').Str;
    my Str $file   = %view<file>.defined ?? %view<file>.Str !! '';
    my Int $line   = (%view<line> // 0).Int;
    my Int $thread = (%view<thread> // 0).Int;

    if $reason eq 'entry' && (%view<message> // '').chars {
        $!out.say('[debug] ' ~ %view<message>);
    }

    if $reason ne 'entry' {
        if $reason eq 'exception' {
            $!out.say('[debug] 程序异常：' ~ (%view<exception> // '') ~ "（线程 {$thread}）");
            $!out.say("[debug] 位置：{$file}:{$line}") if $line > 0 || $file.chars;
        }
        elsif $reason eq 'breakpoint' {
            my Int $bp = (%view<bp-id> // -1).Int;
            my Str $tag = $bp >= 0 ?? "命中断点 #{$bp}" !! '命中断点';
            $!out.say("[debug] {$tag}：{$file}:{$line}（线程 {$thread}）");
        }
        elsif $reason eq 'list' {
            # 只重画源码窗口，不再报一次位置。
        }
        else {
            $!out.say("[debug] 停在 {$file}:{$line}（线程 {$thread}）");
        }

        my @src = (%view<source> // ()).list;
        for @src -> %l {
            my Str $mark = %l<current> ?? '>' !! ' ';
            $!out.say('  ' ~ $mark ~ ' ' ~ sprintf('%4d', %l<n>) ~ '  ' ~ %l<text>);
        }
        if !@src.elems && $file.chars && $reason ne 'exception' {
            $!out.say("[debug] 源码不可读：{$file}");
        }
    }

    $!out.flush;
}
