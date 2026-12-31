# Rakuish::REPL::LiveMarks —— 输入行语义标记异步缓存（1.52.0 / ADR-0106）
#
# 目标：输入线程不再同步调用 `error-marks` RPC。复用 LiveComplete 同款
# 「后台线程 + 防抖 + 新鲜度校验」模型：
#   · 后台线程每 25 ms 轮询当前输入行与续行源码；
#   · 内容变化后等防抖窗口（默认 100 ms），在后台线程同步调 provider
#     （引擎 RPC，阻塞的是后台线程，不是输入线程）；
#   · 结果只在当前 (line, cont) 仍匹配时才由 cached() 返回，陈旧自动丢弃。
# 1.55.1（修订 ADR-0106）：算出**非空**标红后主动触发一次输入行重绘（可选回调）。
# 没有它，用户敲完停手就没有下一帧 —— 标红永远画不出来（t/59 真 PTY 实测）。
#
# 线程安全纪律与 LiveComplete 相同：
#   · 只有本线程写 @!marks / $!computed-*；
#   · 输入线程只读 cached()（返回 List 拷贝）；
#   · 单进程模式（无引擎）由 CLI 不启动本控制器，Keymap 保持原同步路径。

unit class Rakuish::REPL::LiveMarks is export;

has $!provider;          # (Str $line, Str $cont --> List)
has $!is-enabled;        # --> Bool
has $!get-line;          # --> Str
has $!get-cont;          # --> Str
has Int $!debounce-ms = 100;
has Bool $!stop = False;
has Str  $!seen-line = '';
has Str  $!seen-cont = '';
has Instant $!dirty-at = now;
has Str  $!computed-line = '';
has Str  $!computed-cont = '';
has Bool $!computed-ok = False;
has @!marks;
has $!repaint;          # (Str $line --> Nil) 后台线程补画一帧（可为 Nil）

submethod BUILD(:&provider!, :&is-enabled, :&get-line, :&get-cont,
                :&repaint, :$debounce-ms = 100) {
    $!provider    = &provider;
    $!is-enabled  = &is-enabled // -> { True };
    $!get-line    = &get-line   // -> { '' };
    $!get-cont    = &get-cont   // -> { '' };
    $!repaint     = &repaint;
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

# 输入线程只读：仅当 (line, cont) 与已算结果一致时返回 List（可为空表），
# 否则返回 Nil 表示「本行结果还没到」。
method cached(Str $line, Str $cont --> Any) {
    return Nil unless $!is-enabled();
    return Nil unless $!computed-ok;
    return Nil unless $!computed-line eq $line && $!computed-cont eq $cont;
    @!marks.List;
}

method !tick(--> Nil) {
    return unless $!is-enabled();
    my Str $line = $!get-line();
    my Str $cont = $!get-cont();

    if $line ne $!seen-line || $cont ne $!seen-cont {
        $!seen-line = $line;
        $!seen-cont = $cont;
        $!dirty-at  = now;
        return;
    }

    if !$!computed-ok || $line ne $!computed-line || $cont ne $!computed-cont {
        return if (now - $!dirty-at).Num * 1000 < $!debounce-ms;
        # 空行不需要发 RPC：直接落一个空结果，避免每轮重复判断。
        if !$line.chars {
            $!computed-line = $line;
            $!computed-cont = $cont;
            @!marks = ();
            $!computed-ok = True;
            return;
        }
        my @got = self!compute($line, $cont);
        $!computed-line = $line;
        $!computed-cont = $cont;
        @!marks = @got;
        $!computed-ok = True;
        # 1.55.1（修订 ADR-0106）：只在真有标红时补画 —— 空结果意味着本次渲染
        # 本来也没画东西，重画纯属浪费（还会在用户停顿时多闪一帧）。
        if $!repaint.defined && @got.elems {
            try { $!repaint.($line) };
        }
    }
    Nil
}

method !compute(Str $line, Str $cont --> List) {
    my $raw = try { $!provider($line, $cont) } // ();
    my $seq = ($raw ~~ Hash)
        ?? ($raw,)
        !! (($raw.defined && $raw ~~ Positional) ?? $raw.List !! ());
    $seq.grep({ .defined && $_ ~~ Hash }).List;
}
