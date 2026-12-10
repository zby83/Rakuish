# Rakuish::Term::Width —— 终端显示宽度（1.25.1 / ADR-0091）。
#
# 原先是 `Search::Panel` 与 `Debug::Frontend::Tui` 各写一份的同一组纯函数，
# 这里收成唯一实现：宽字符 / 零宽字符区间 + 按列宽截断。
#
# 纯函数：不探测终端、不依赖 NativeCall，`t/52` 裸加载无副作用。
unit module Rakuish::Term::Width;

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

# 单个字素簇占几列：0 = 组合符 / 零宽，2 = 东亚宽字符，1 = 其余。
our sub char-width(Str $g --> Int) is export {
    return 0 unless $g.chars;
    my Int $o = $g.ord;
    return 0 if ZERO-RANGES.first({ $o ~~ $_ }).defined;
    return 2 if WIDE-RANGES.first({ $o ~~ $_ }).defined;
    1;
}

# 按**显示宽度**截断（CJK 占 2 列），保证结果不越过 `$width` 列。
our sub clip-width(Str $s, Int $width --> Str) is export {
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
