# Rakuish::Term::Screen —— 备用屏与行式输入的终端原语（1.25.1 / ADR-0091）。
#
# `seek` 小窗与 Debug TUI 原先各写一份备用屏进出序列与读行逻辑，这里收成唯一
# 实现。只返回 ANSI 字符串或读一行：不持有输出句柄、不探测终端 —— 输出到哪里、
# 是否真的画，仍由调用方决定（离屏测试传 `:paint(False)` 即可）。
unit module Rakuish::Term::Screen;

# 进入备用屏 + 隐藏光标 + 清屏。
our sub screen-enter(--> Str) is export { "\e[?1049h\e[?25l\e[2J" }

# 复位样式 + 恢复光标 + 回到主屏。
our sub screen-leave(--> Str) is export { "\e[0m\e[?25h\e[?1049l" }

# 光标定位（1 起）。
our sub at(Int $row, Int $col --> Str) is export { "\e[{$row};{$col}H" }

# 擦到行尾 / 擦到屏幕末尾。
our sub erase-line(--> Str) is export { "\e[K" }
our sub erase-down(--> Str) is export { "\e[J" }

# 读一行：优先注入的读行器（--tty / 测试），否则进程 stdin。
# EOF 返回 `:$eof`（默认 `q`），避免调用方死循环。
our sub read-line(:$reader, Str :$eof = 'q' --> Str) is export {
    my $line = ($reader.defined && $reader ~~ Callable) ?? $reader() !! $*IN.get;
    $line.defined ?? $line.Str !! $eof;
}
