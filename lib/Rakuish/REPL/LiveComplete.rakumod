# Rakuish::REPL::LiveComplete —— 输入即补全 + 异步候选控制器（1.50.0 / P1-4）
#
# 目标（docs 方案 §3）：打字零同步阻塞 + 停顿后弹出多候选 popup。
# 机制：
#   · 一个后台线程每 25ms 轮询一次：
#      1) 内容变化 → 记 dirty 时间戳，等防抖窗口（默认 100ms）过了才计算；
#      2) 计算在**本线程**同步做（provider 是引擎 RPC，阻塞的是后台线程，
#         不是输入线程；与 eval 的并发由 Eval::Client 的 io-lock 串行化）；
#      3) 计算完成且候选非空 → **当轮立即**调 &repaint 重画灰字建议
#         （1.58.0：旧实现等下一个轮询 tick 才调，额外多 50ms；回调内部持
#         渲染锁并做 stale 复核，见 Keymap::live-complete-refresh）。
#   · 输入线程侧（Keymap）的灰字建议 / Tab 走 cached()（零同步计算）；
#     未就绪返回 Nil，调用方按原同步路径兜底。
#
# 线程安全纪律：
#   · 只有本线程写 @!cands / $!computed-*；
#   · 输入线程只读 cached()（返回的 List 是拷贝，grep 后不可变）；
#   · 单进程模式（无引擎）下 provider 可能触发 EVAL/require，后台线程跑不安全
#     （NQPMu 坑）——由 CLI 决定**不启动本控制器**，cached 恒 Nil，走原同步路径。
#
# 注：可调用属性用普通标量槽（has $!x）而不是 `has &.x` —— 后者在本版
# Rakudo 上解析器报 "Attribute $!x not declared"（实测 2026.11）。

unit class Rakuish::REPL::LiveComplete is export;

has $!provider;          # (Str $line, Int $pos --> List) 真实补全（同步、可阻塞）
has $!is-enabled;        # --> Bool                       当前开关（可每轮读配置）
has $!get-line;          # --> Str                        当前输入行（无编辑器时空串）
has $!get-pos;           # --> Int                        当前光标
has $!repaint;           # (Str $line, Int $pos, List $cands) 弹 popup 重绘（持渲染锁）
has Int $!debounce-ms = 100;
has Bool $!stop = False;
has Str  $!seen-line = '';        # 上一轮看到的内容（判断「变了没」）
has Int  $!seen-pos  = -1;
has Instant $!dirty-at = now;     # 内容最后一次变化的时间（防抖起点）
has Str  $!computed-line = '';    # 已计算的内容
has Int  $!computed-pos  = -1;
has Instant $!compute-t0 = now;
has @!cands;
has Bool $!shown = False;         # 这一条内容是否已经弹过（避免重复重绘）

submethod BUILD(:&provider!, :&is-enabled, :&get-line, :&get-pos, :&repaint,
                :$debounce-ms = 100) {
    $!provider    = &provider;
    # 注意：默认回调必须是**无参**闭包（`-> { ... }`）。`-> Bool { ... }`
    # 会声明一个 Bool 位置参数，调用方 `$!is-enabled()` 传 0 参直接炸。
    $!is-enabled  = &is-enabled  // -> { True };
    $!get-line    = &get-line    // -> { '' };
    $!get-pos     = &get-pos     // -> { 0 };
    $!repaint     = &repaint     // -> $l, $p, @c { Nil };
    $!debounce-ms = $debounce-ms;
}

method start(--> Nil) {
    Thread.start({
        loop {
            last if $!stop;
            sleep 0.025;
            try { self!tick };
        }
    });
    Nil
}

method stop(--> Nil) { $!stop = True; Nil }

# 输入线程的零成本读：内容与已算一致且有候选才给，否则 Nil（调用方走兜底）。
method cached(Str $line, Int $pos --> Any) {
    return Nil unless $!is-enabled();
    return Nil unless $!computed-line eq $line && $!computed-pos == $pos;
    return Nil unless @!cands.elems;
    @!cands.List;
}

method !tick(--> Nil) {
    return unless $!is-enabled();
    my Str $line = $!get-line();
    my Int $pos  = $!get-pos();
    # 无编辑器（prompt 之间字段被清空）→ 不算不弹。
    return if $line eq '' && $pos == 0;

    # 内容变了：记 dirty 时间戳，等防抖窗口。弹窗只在内容稳定后才出现。
    if $line ne $!seen-line || $pos != $!seen-pos {
        $!seen-line = $line;
        $!seen-pos  = $pos;
        $!dirty-at  = now;
        return;
    }

    # 内容稳定但还没给这条内容算过：防抖窗口过后才计算。
    if $line ne $!computed-line || $pos != $!computed-pos {
        return if (now - $!dirty-at).Num * 1000 < $!debounce-ms;
        $!compute-t0 = now;
        $!computed-line = $line;
        $!computed-pos  = $pos;
        @!cands = self!compute($line, $pos);
        $!shown = False;
        # 1.58.0：算完就立即重画，不等下一个轮询 tick（旧实现白等一轮 50ms，
        # 灰字建议到手时用户往往已经开始敲下一个字符）。
        if @!cands.elems {
            $!shown = True;
            $!repaint($line, $pos, @!cands);
        }
        return;
    }

    # 内容与已算一致：候选非空且还没弹 → 弹（回调内部再做 stale 复核）。
    # 正常路径在计算当轮已经弹过（$!shown=True），这里只兜底重试。
    if @!cands.elems && !$!shown {
        $!shown = True;
        $!repaint($line, $pos, @!cands);
    }
    Nil
}

method !compute(Str $line, Int $pos --> List) {
    return ().List unless $line.chars || $pos > 0;
    my @c = try { $!provider($line, $pos).List } // ();
    @c.grep({ .defined && .Str.chars }).List;
}
