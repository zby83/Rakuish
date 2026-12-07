# Rakuish::REPL::Output —— 单格输出捕获（1.12.0 / T5）
#
# 从 Session 主文件搬出来：Session 有行数冻结线（t/90 / t/95），
# 捕获缓冲与上限判定是自包含的一小块，放这里不牵动会话状态。
#
# 语义：整格 `$*OUT` 会被捕获进 `Result.out`；超过上限后停止累积并计数，
# `Result.value` 不受影响（V-311：Out[n] 存的是值，不是打印文本）。

unit module Rakuish::REPL::Output;

our class CapturingOut is export {
    has @.buf is rw;
    has Int $.max = 0;          # 单格输出上限（字符）；0 = 不限制
    has Int $.total = 0;        # 写进来的总字符数（含被丢弃的）
    has Int $.dropped = 0;      # 因超限被丢弃的字符数
    has Int $!chars = 0;        # 当前缓冲的字符数（避免每格 join 计数）

    method !add(Str $s --> Nil) {
        $!total += $s.chars;
        if $!max > 0 {
            my Int $room = $!max - $!chars;
            if $room <= 0 {
                $!dropped += $s.chars;
                return;
            }
            if $s.chars > $room {
                @!buf.push($s.substr(0, $room));
                $!chars += $room;
                $!dropped += $s.chars - $room;
                return;
            }
        }
        @!buf.push($s);
        $!chars += $s.chars;
    }

    method print(*@a) { self!add(@a.map(*.Str).join); True }
    method say(*@a)   { self!add(@a.map(*.Str).join ~ "\n"); True }
    method put(*@a)   { self!add(@a.map(*.Str).join("\n") ~ "\n"); True }
    method flush()    { Nil }
    method nl-out()   { "\n" }
    method text()     { @!buf.join }
}

# 0 / off / none / unlimited = 不限制；非法值回落默认。
our constant DEFAULT-CELL-OUT-MAX = 4_000_000;

our sub cell-out-max(--> Int) is export {
    my Str $raw = (%*ENV<RAKUISH_CELL_OUT_MAX> // '').Str.trim.lc;
    return DEFAULT-CELL-OUT-MAX unless $raw.chars;
    return 0 if $raw (elem) <0 off none unlimited no-limit>;
    my $n = try { $raw.Int };
    return DEFAULT-CELL-OUT-MAX unless $n.defined && $n >= 0;
    $n;
}

our sub fmt-chars(Int $n --> Str) is export {
    return "{$n} 字符" if $n < 1_000_000;
    sprintf('%.1f MB', $n / 1_000_000);
}
