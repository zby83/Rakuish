# Rakuish::REPL::Keymap::Services —— 行编辑器的 provider / 缓存 / 渲染锁桥接
# （1.58.0 / ADR-0112）
#
# 把「补全 / 标记 / 历史 / live / 异步缓存 / 符号快照」这些与行编辑器状态无关的
# 服务槽位收进一个对象：
#   · 不依赖 Terminal::LineEditor、不持有输入字段、不拼 ANSI；
#   · 后台线程（LiveComplete / LiveMarks）与输入线程共享当前编辑器实例和渲染锁；
#   · Keymap 的 set-* / live-* 公开 API 只做转发，保持 1.57 / 1.58 测试契约不变。

unit class Rakuish::REPL::Keymap::Services is export;

has $!completions;
has $!marks;
has $!history;
# 历史快照 / 最近 64 条 hint（1.58.0）：只在主线程 `history()` 时更新，
# 后台 live 线程只读不可变 List —— Terminal::LineEditor 的 history 不能
# 跨线程并发访问（WSL Rakudo 2026.12 实测会 MoarVM panic）。
has List $!history-snapshot = ().List;
has List $!history-hint     = ().List;
has Int  $!hint-n    = -1;
has Str  $!hint-last = '';
# 主线程 id：只有主线程可以调用真实 history provider（行编辑器对象）。
has Int  $!owner-thread-id = 0;
has $!live-cache;
has $!live-enabled;
has $!async-marks-cache;
has $!async-marks-enabled;

# 语义标记缓存（1.41.0 / ADR-0096）：键 = (buffer, 续行源码)。
has Str  $!marks-cache-key = '';
has List $!marks-cache-val = ().List;
has Bool $!marks-cache-ok = False;

# 引擎侧符号表的父进程只读副本（1.41.0 / ADR-0096；1.42.0 / ADR-0097）。
has %!sym-kinds;
has %!sym-sigs;
has %!sym-sigs-list;
has Str $!sym-sig = '';

has Lock $!render-lock .= new;
has $!current-cli;

submethod BUILD() {
    $!completions        = -> $line, $pos { () };
    $!marks              = -> $line { () };
    $!history            = -> { () };
    $!live-cache         = -> $line, $pos { Nil };
    $!live-enabled       = -> { False };
    $!async-marks-cache  = -> $line, $cont { Nil };
    $!async-marks-enabled = -> { False };
    Nil
}

# ── provider 槽位 ────────────────────────────────────────────────────
method set-completion-provider(&f --> Nil) {
    $!completions = &f;
    Nil
}

method completions(Str $line, Int $pos --> List) {
    (try { $!completions($line, $pos).List } // ()).List
}

method set-marks-provider(&f --> Nil) {
    $!marks-cache-ok = False;
    $!marks-cache-val = ().List;
    $!marks = &f;
    Nil
}

# 1.52.0 / ADR-0106：异步 marks 槽位（CLI 只在引擎模式接线）。
# enabled / cache 都用普通标量参数，避免 `:&x = Nil` 在本版 Rakudo 绑定失败。
method set-async-marks(:$enabled = Nil, :$cache = Nil --> Nil) {
    $!async-marks-cache = $cache if $cache.defined;
    if $enabled.defined {
        $!async-marks-enabled = ($enabled ~~ Callable)
            ?? $enabled !! -> { ?$enabled };
    }
    $!marks-cache-ok = False;
    $!marks-cache-val = ().List;
    Nil
}

method async-marks-on(--> Bool) { $!async-marks-enabled() }

method set-history-provider(&f --> Nil) {
    $!history = &f;
    Nil
}

# 主线程调用：读真实 provider 并刷新快照 / hint 缓存。
# hint 只在「条数或末条变化」时重建，避免每次击键都扫整张历史。
method history(--> List) {
    $!owner-thread-id = $*THREAD.id;
    my List $lines = (try { $!history().List } // ()).List;
    $!history-snapshot = $lines;
    my Int $n = $lines.elems;
    my Str $last = $n ?? $lines[*-1].Str !! '';
    if $n != $!hint-n || $last ne $!hint-last {
        $!history-hint = self!build-history-hint($lines);
        $!hint-n = $n;
        $!hint-last = $last;
    }
    $lines
}

# 后台线程只读：不碰 Terminal::LineEditor / 闭包 provider。
method history-snapshot(--> List) { $!history-snapshot.List }
method history-hint(--> List)     { $!history-hint.List }

# 渲染路径读历史：主线程（首次也按主线程）可刷新真实 provider；后台
# LiveComplete / LiveMarks 的整行重绘只读主线程留下的快照。这样
# HlField.visible-input-field-string 不再从后台线程摸 history 对象。
method render-history(--> List) {
    ($!owner-thread-id == 0 || $*THREAD.id == $!owner-thread-id)
        ?? self.history()
        !! self.history-snapshot()
}

# 旧→新、去重、最多 64 条；每条截 256 字符（与 1.58.0 CLI 原实现一致）。
method !build-history-hint(List $lines --> List) {
    my Str @rev;
    my %seen;
    my Int $i = $lines.elems;
    while $i > 0 && @rev.elems < 64 {
        $i--;
        my Str $s = $lines[$i].Str;
        $s = $s.substr(0, 256) if $s.chars > 256;
        my Str $t = $s.trim;
        next unless $t.chars;
        next if %seen{$t}++;
        @rev.push($t);
    }
    @rev.reverse.List
}

# 1.50.0 / P1-4：输入即补全（live）provider 槽位。
# 1.50.2：用标量参数（Mu）而不是 `:&x = Nil` —— `&`-sigil 命名参数给
# Nil 默认值在本版 Rakudo 上绑定失败。
method set-live-complete(:$enabled = Nil, :$cache = Nil --> Nil) {
    $!live-enabled = $enabled if $enabled.defined;
    $!live-cache   = $cache   if $cache.defined;
    Nil
}

method live-complete-on(--> Bool) { $!live-enabled() }

method live-cache(Str $l, Int $p --> Any) { $!live-cache($l, $p) }

# 候选来源：live 缓存命中（异步预取的最新结果）直接给 —— Tab 基本零延迟、
# 不阻塞；未就绪才走原同步 provider（兜底，行为与 1.49.0 一致）。
# ⚠ 用标量接缓存：`my @x = (回调 // Nil)` 会把 Nil 装成含一个 Nil 元素的
# 数组，`.defined` 恒真 → 提前返回空候选（实测菜单空白）。
method candidates(Str $buf, Int $pos --> List) {
    my $live = $!live-cache($buf, $pos);
    return $live.map(*.Str).grep(*.chars).List if $live.defined;
    self.completions($buf, $pos).map(*.Str).grep(*.chars).List
}

# 渲染路径的 marks 读取：异步模式只读缓存（零同步 RPC），否则按
# (buffer, 续行源码) 缓存同步 provider 结果。任何 provider 异常都不得打死渲染。
method marks-for(Str $buf, Str $cont-src --> List) {
    my Str $mkey = $buf ~ "\x0" ~ $cont-src;
    if $!async-marks-enabled() {
        my $got = $!async-marks-cache($buf, $cont-src);
        return ($got.defined ?? $got.List !! ()).List;
    }
    if !$!marks-cache-ok || $mkey ne $!marks-cache-key {
        $!marks-cache-val = (try { $!marks($buf).List } // ()).List;
        $!marks-cache-key = $mkey;
        $!marks-cache-ok = True;
    }
    $!marks-cache-val
}

# ── 符号快照（只读父侧哈希，零 RPC / 零 EVAL）────────────────────────
method set-symbol-table($items --> Nil) {
    my %next;
    my %next-sig;
    my %next-sigs;
    for $items.List -> $it {
        next unless $it ~~ Map;
        my Str $n = ($it<name> // '').Str;
        my Str $k = ($it<kind> // '').Str;
        next unless $n.chars && ($k eq 'sub' || $k eq 'type');
        %next{$n} = $k;
        %next-sig{$n} = ($it<sig> // '').Str;
        my @sl;
        my $raw-sl = $it<sigs>;
        @sl = $raw-sl.List.grep({ $_.defined && $_.Str.chars }).map(*.Str).List if $raw-sl.defined;
        my Str $one = %next-sig{$n};
        @sl = ($one,).List if !@sl.elems && $one.chars;
        %next-sigs{$n} = @sl.List;
    }
    my Str $sig = %next.keys.sort.map({
        $_ ~ ':' ~ %next{$_} ~ ':' ~ %next-sig{$_} ~ ':' ~ %next-sigs{$_}.join("\x1e")
    }).join("\n");
    if $sig ne $!sym-sig {
        %!sym-kinds = %next;
        %!sym-sigs = %next-sig;
        %!sym-sigs-list = %next-sigs;
        $!sym-sig = $sig;
    }
    Nil
}

method sym-kinds(--> Hash) { %!sym-kinds }

method sym-kind(Str $name --> Str) { %!sym-kinds{$name} // '' }

method symbol-sig(Str $name --> Str) {
    %!sym-sigs{$name} // ''
}

method symbol-sigs(Str $name --> List) {
    (%!sym-sigs-list{$name} // ()).List
}

# ── 当前编辑器与后台重绘互斥 ─────────────────────────────────────────
method set-current-cli($cli --> Nil) {
    $!current-cli = $cli;
    Nil
}

method current-cli(--> Any) { $!current-cli }

method render-lock(--> Lock) { $!render-lock }
