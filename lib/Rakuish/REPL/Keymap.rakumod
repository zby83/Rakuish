unit module Rakuish::REPL::Keymap;

# Rakuish::REPL::Keymap —— Vi/Helix 模态编辑与键位预设（0.66 / ADR-0003），
# 以及 Ctrl-C 输入中断（0.71 / ADR-0008）。
#
# 三层：
#   · ViState            纯逻辑的单行模态编辑模型（缓冲/光标/撤销/yank）；
#   · InterruptCLIInput  CLIInput 子类：把 Ctrl-C 的 abort 收敛成「中断输入」
#                        而不是宿主 EOF（0.71 / ADR-0008 §3.1）；
#   · ViCLIInput         继承 InterruptCLIInput，把模态接进真实行编辑器。
#
# 行编辑器 0.0.23 的 keymap 只接受「已存在的 edit action」，dispatch 是硬编码
# when 链、没有自定义回调。因此这里覆盖 decode-keyname / special-actions /
# input-class / prompt 四个方法，不复制 read-input、不 fork 依赖。构造失败由
# make-cli 自动回退到原生 CLIInput + Alt-* 键位预设（回退后 Ctrl-C 是 0.70
# 行为，HANDOFF §10 如实记录）。

use Terminal::LineEditor;
use Rakuish::REPL::Highlight;     # 输入行着色（0.74.0 / ADR-0011 §4）
use Rakuish::REPL::Chrome;        # active-clr 活动色板（建议/菜单/提示条颜色）
use Rakuish::REPL::Complete;      # suggest-suffix 等纯函数（0.100.0 / ADR-0034）
use Rakuish::REPL::UnicodeInput;  # 符号表（1.2.0 / ADR-0079）
need Rakuish::REPL::Continuation; # marks 缓存键含续行源码（1.41.0 / ADR-0096）
use Rakuish::REPL::ArgComplete;    # sig-target-name（1.43.0 / ADR-0098 显式签名提示）
use NativeCall;                    # TTY 输入句柄的 poll(2)/read(2)（1.46.0 / ADR-0101）

# 高亮开关：入口按颜色能力每格刷新。默认开，但非 TTY 时入口会关掉。
my Bool $HL-ON = True;
our sub set-highlight(Bool $on --> Nil) is export { $HL-ON = $on }
use Terminal::LineEditor::RawTerminalInput;

# ── provider 槽位（0.100.0 / ADR-0034 §2.7）────────────────────────────
# 行编辑器字段层不直接认识 Session：make-cli 捕获闭包放进这里，HlField
# 只读槽位。缺省空实现——不接线时建议 / 标记 / 菜单自然静默，单测注入桩。
my &GET-COMPLETIONS = -> $line, $pos { () };  # (行, 光标) → 完整替换行列表
my &GET-MARKS       = -> $line { () };        # 行 → (start,end,kind) 区间
my &GET-HISTORY     = -> { () };              # → 历史条目（旧 → 新）
my Str $PROMPT      = '';                     # 最近一次 prompt 文本（菜单重画用）
my Str $SUGGEST     = '';                     # 当前灰字建议（render 刷新 / accept 消费）
# 建议来源缓存（V-284）：(buf, pos) → 补全候选列表。补全 provider 可能扫盘 /
# 引擎往返，同一行重绘反复调用代价大；内容一变就失效。
my Str $SUG-CACHE-KEY = '';
my List $SUG-CACHE-VAL = ().List;
# 语义标记缓存（1.41.0 / ADR-0096）：键 = (buffer, 续行源码)。以前每次重绘
# （含纯光标移动）都调 GET-MARKS → 引擎 RPC；现在同一份输入只算一次。
my Str $MARKS-CACHE-KEY = '';
my List $MARKS-CACHE-VAL = ().List;
my Bool $MARKS-CACHE-OK = False;
# 1.52.0 / ADR-0106：引擎模式下 marks 由后台线程异步计算缓存，输入线程
# 渲染只读该缓存（零 RPC）；进程内模式 / 单测保持同步 provider 路径。
my &MARKS-ASYNC-CACHE = -> $line, $cont { Nil };
my &MARKS-ASYNC-ENABLED = -> { False };
# 引擎侧符号表的父进程只读副本（1.41.0 / ADR-0096）：格间经 symbols RPC
# 同步，行内高亮本地查表，不在重绘路径打 RPC。值：名字 → 'sub' | 'type'。
my %SYM-KINDS;
my Str $SYM-SIG = '';
my Bool $SEARCH-ACTIVE = False;  # Ctrl-R 检索态（V-281）
my Str $SEARCH-QUERY = '';       # 检索查询串（首按存入，可为空）
my Int  $SEARCH-DEPTH = 0;       # 第几条匹配（1 = 最近）
# 符号输入模式（1.2.0 / ADR-0079）：Ctrl-X 进入，把当前行暂存、换成 `\`，
# 输入名字后 Enter/Tab 插入字符，Esc/Ctrl-C/Ctrl-X 取消。状态是模块级单例，
# 与行编辑器一致；prompt / make-cli 开头重置，避免跨行残留。
my Bool $UNI-MODE      = False;
my Str  $UNI-SAVED-BUF = '';
my Int  $UNI-SAVED-POS = 0;
# 候选菜单状态（V-279；1.4.0 重做为竖排高亮 + 滚动窗口）。
# MENU-DRAWN 记录屏幕上已画的菜单行数，关闭/重画时靠它把光标移回菜单顶部。
my Bool $MENU-OPEN   = False;
my Int  $MENU-DRAWN  = 0;
my List $MENU-ITEMS  = ().List;  # 原始候选（插入用）
my List $MENU-LABELS = ().List;  # 显示文本（去尾随空白、去控制字符）
my Int  $MENU-IDX    = 0;
my Int  $MENU-OFF    = 0;
my constant MENU-WIN = 8;          # 窗口最多 8 个候选项（另有 1 行计数）
# 显式签名提示条状态（1.43.0 / ADR-0098 / V-448）：与菜单互斥、不跨行。
# SIG-HINT-DRAWN = 1 表示输入行上方多画了 1 行提示条，下次重画前先上移 1 行清屏回锚点行。
my Str $SIG-HINT = '';
my Int $SIG-HINT-DRAWN = 0;
# 1.45.0 / ADR-0100（V-453）：记录当前提示对应的「行 + 光标」键与已展示的重载下标，
# 供多重重载函数连续 Ctrl-G 循环切换重载（单签名仍保持开关语义）。
my Str $SIG-HINT-KEY = '';
my Int $SIG-HINT-OVERLOAD = 0;

our sub set-completion-provider(&f --> Nil) is export { &GET-COMPLETIONS = &f }
our sub set-marks-provider(&f --> Nil)       is export {
    $MARKS-CACHE-OK = False;
    $MARKS-CACHE-VAL = ().List;
    &GET-MARKS = &f;
}

# 1.52.0 / ADR-0106：异步 marks 槽位（CLI 只在引擎模式接线）。
# enabled / cache 都用普通标量参数，避免 `:&x = Nil` 在本版 Rakudo 绑定失败。
our sub set-async-marks(:$enabled = Nil, :$cache = Nil) is export {
    &MARKS-ASYNC-CACHE = $cache if $cache.defined;
    if $enabled.defined {
        &MARKS-ASYNC-ENABLED = ($enabled ~~ Callable)
            ?? $enabled !! -> { ?$enabled };
    }
    $MARKS-CACHE-OK = False;
    $MARKS-CACHE-VAL = ().List;
    Nil
}

our sub async-marks-on(--> Bool) is export { &MARKS-ASYNC-ENABLED() }
our sub set-history-provider(&f --> Nil)     is export { &GET-HISTORY = &f }

# ── 1.50.0 / P1-4：输入即补全（live）provider 槽位与渲染锁 ─────────────
# live 模式 = 灰字建议 / Tab 先读异步缓存（零同步计算），未就绪走原同步兜底；
# 弹窗由 LiveComplete 后台线程经 live-menu-show 触发（复用菜单状态机）。
my &LIVE-CACHE = -> $l, $p { Nil };      # (line,pos) → 候选 | Nil（未就绪）
my &LIVE-ENABLED = -> { False };         # 每轮读配置（config set complete.live）
my Lock $RENDER-LOCK .= new;             # 输入线程重绘 ↔ live 后台重绘互斥
my $CURRENT-CLI;                         # 当前编辑器实例（make-cli 记录）

our sub set-live-complete(:$enabled = Nil, :$cache = Nil) is export {
    # 1.50.2：用标量参数（Mu）而不是 `:&x = Nil` —— `&`-sigil 命名参数给
    # Nil 默认值在本版 Rakudo 上绑定失败（"expected Callable but got Nil"）。
    &LIVE-ENABLED = $enabled if $enabled.defined;
    &LIVE-CACHE   = $cache   if $cache.defined;
    Nil
}
our sub live-complete-on(--> Bool) is export { &LIVE-ENABLED() }
our sub live-cache(Str $l, Int $p --> Any) is export { &LIVE-CACHE($l, $p) }

# live popup 后台重绘入口（LiveComplete 后台线程调用）。
#
# 1.50.5：**不再弹多行 popup**。1.50.0–1.50.4 的多行 popup 直接复用
# $MENU-OPEN / $MENU-ITEMS / $MENU-IDX 状态机，导致用户按 Enter 被劫持
# 成 menu-accept（而不是提交求值）—— WSL 真终端实测「ls-table 进去就
# 一直在候选菜单里出不来」。单行灰字建议（inline suggestion）已经在
# HlField.refresh-string 渲染路径里读 &LIVE-CACHE 画出（见 ~540 行），
# 这才是 live 补全的正确形态：候选预取到缓存，灰字显示，Tab 才开
# 正式菜单。
#
# 本函数保留签名（LiveComplete 控制器还在调），但不再写任何状态、
# 不画任何东西。后台线程把候选塞进 $LIVE-CACHE，渲染路径自然消费。
our sub live-menu-show(Str $line, Int $pos, @cands) is export {
    Nil
}

# 1.55.1（修订 ADR-0106）：异步 marks 就绪后的输入行重绘（LiveMarks 后台线程调用）。
#
# 为什么必须有这一条：1.52.0 把 error-marks 改成后台异步后，渲染路径
# 「未就绪先不标」且**不再有同步兜底**（灰字建议还有历史同步兜底，所以没暴露）。
# 用户敲完 `lss` 停手后，防抖 120 ms 算出标红，可输入线程已经停在 read() 上 ——
# 没有下一帧，标红永远画不出来（t/59 真 PTY 实测复现；用户视角是「敲错命令
# 不再变红」）。这里由后台线程主动补画一帧。
#
# 与 1.50.0 的 live-menu-show 同款纪律：渲染锁 + stale 复核 + $cli.output.print。
# stale 复核两道：缓冲已变（用户又在输入）→ 放弃，交给下一轮防抖；光标不在
# 行尾 → 放弃，绝不把用户的光标拽到行尾（此时下一次按键本来也会重绘）。
our sub live-marks-refresh(Str $line) is export {
    my $cli = $CURRENT-CLI;
    return unless $cli.defined;
    $RENDER-LOCK.protect: {
        my $field = try { $cli.input-field };
        return unless $field.defined;
        my Str $buf = try { $field.buffer.contents } // '';
        return unless $buf eq $line;
        my Int $pos = try { $field.insert-cursor.pos } // -1;
        return unless $pos == $buf.chars;
        my Str $ansi = try { $field.live-line-paint-string } // '';
        return unless $ansi.chars;
        try {
            $cli.output.print($ansi);
            $cli.output.flush;
        }
    }
    Nil
}

# 写入引擎同步过来的符号快照（仅 items 内容变化时替换哈希表）。颜色消费方
# 每次重绘只读 %SYM-KINDS，不发 RPC、不做 EVAL。
# 1.42.0 / ADR-0097（V-445）：父侧同时缓存 name → sig 摘要，供后续菜单签名标签
# 与显式签名提示零 RPC 查询；kind 与 sig 一起纳入指纹，未变不重建两个表。
my %SYM-SIGS;
my %SYM-SIGS-LIST;   # 1.45.0 / ADR-0100：name → 全部候选签名列表（缺 sigs 时回退单签名）

our sub symbol-sig(Str $name --> Str) is export {
    %SYM-SIGS{$name} // ''
}

our sub symbol-sigs(Str $name --> List) is export {
    (%SYM-SIGS-LIST{$name} // ()).List
}

our sub set-symbol-table($items --> Nil) is export {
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
    if $sig ne $SYM-SIG {
        %SYM-KINDS = %next;
        %SYM-SIGS = %next-sig;
        %SYM-SIGS-LIST = %next-sigs;
        $SYM-SIG = $sig;
    }
    Nil
}

# 1.43.0 / ADR-0098（V-447）：菜单项右侧签名标签的纯函数判定（只读父侧 %SYM-SIGS）。
# 只有「插入的就是 sub 名字本身」的候选才挂签名：
#   · 排除带尾随空白的命令/目录候选（`ls `、`map ` 走 Shell 命令形态，不挂同名函数签名）；
#   · 排除参数占位/具名参数候选（`foo(:al`、`foo($x`）、路径、字符串、`&`/`$` 前缀与 `:`/`:` 后词。
my sub sig-ident-char(Str $ch --> Bool) {
    return True if $ch eq '_' || $ch eq '-';
    my Int $o = $ch.ord;
    ($o >= 48 && $o <= 57) || ($o >= 65 && $o <= 90) || ($o >= 97 && $o <= 122)
}

my sub sig-alpha-char(Str $ch --> Bool) {
    return True if $ch eq '_';
    my Int $o = $ch.ord;
    ($o >= 65 && $o <= 90) || ($o >= 97 && $o <= 122)
}

our sub candidate-sig(Str $raw --> Str) is export {
    return '' unless $raw.chars;
    return '' if $raw ~~ /\s$/;
    my Str $lab = $raw.subst(:g, /<:Cc>/, '').trim;
    return '' unless $lab.chars;
    return '' if $lab.contains('/') || $lab.contains(q{'}) || $lab.contains(q{"}) || $lab.contains('(');
    my @c = $lab.comb;
    my Int $n = @c.elems;
    my Int $st = $n;
    $st-- while $st > 0 && sig-ident-char(@c[$st - 1]);
    return '' if $st == $n || !sig-alpha-char(@c[$st]);
    if $st > 0 {
        my Str $b4 = @c[$st - 1];
        return '' if $b4 eq ':' || $b4 eq '&' || $b4 eq '.' || $b4 eq '$' || $b4 eq '@' || $b4 eq '%';
    }
    my Str $w = @c[$st ..^ $n].join;
    return '' unless (%SYM-KINDS{$w} // '') eq 'sub';
    my Str $sg = symbol-sig($w);
    return '' unless $sg.chars;
    my Str $sg-clean = $sg.subst(/\s+/, ' ', :g).subst(:g, /<:Cc>/, '').trim;
    # 1.45.0 / ADR-0100（V-452）：多重载在签名前标 `(+N)`（N 为额外重载数，前缀不被 120 字截断丢掉）；
    # 单签名（含缺 sigs 回退）返回与 1.43.0 逐字节一致的纯签名串。
    my Int $cnt = symbol-sigs($w).elems;
    $cnt > 1 ?? ('(+' ~ ($cnt - 1) ~ ') ' ~ $sg-clean) !! $sg-clean
}

# 参数补全候选在菜单右列显示的类型/默认值详情（1.45.0 / ADR-0100，D 项）。
# 只查父侧内存 %SYM-SIGS-LIST，且仅对 kind=sub 的符号查，不进插入串、不发 RPC。
our sub candidate-param-detail(Str $raw --> Str) is export {
    Rakuish::REPL::ArgComplete::param-candidate-detail(
        $raw,
        :sigs-of(-> Str $n { (%SYM-KINDS{$n} // '') eq 'sub' ?? symbol-sigs($n) !! ().List })
    )
}

# 显式签名提示的完整信息（1.45.0 / ADR-0100，B + C 项）：
# 返回 %(text, start, end, index, count)。start/end 为 text 内当前参数（类型+参数名）的
# 半开高亮区间（无当前参数可对应时为 -1）；count > 1 时 text 末尾附 `(i/N)` 供循环切换辨识。
our sub signature-hint-detail(Str $line, Int $pos, Int :$overload = 0, :&sigs-of, :&sig-of --> Hash) is export {
    my Hash $empty = %( text => '', start => -1, end => -1, index => 0, count => 0 );
    my Str $name = Rakuish::REPL::ArgComplete::sig-target-name($line, $pos);
    return $empty unless $name.chars;

    my @raw = ();
    if ?&sigs-of {
        my $got = try { &sigs-of($name) };
        @raw = $got.List if $got.defined;
    }
    elsif ?&sig-of {
        my $sg = (try { &sig-of($name) } // '').Str;
        @raw = ($sg,).List if $sg.chars;
    }
    else {
        @raw = symbol-sigs($name).List;
    }
    my @sigs = @raw.map({ $_.defined ?? $_.Str.subst(/\s+/, ' ', :g).subst(:g, /<:Cc>/, '').trim !! '' })
                   .grep({ .chars }).unique.List;
    unless @sigs.elems {
        my $fb = ?&sig-of ?? (try { &sig-of($name) } // '') !! symbol-sig($name);
        my Str $fbs = ($fb // '').Str.subst(/\s+/, ' ', :g).subst(:g, /<:Cc>/, '').trim;
        @sigs = ($fbs,).List if $fbs.chars;
    }
    return $empty unless @sigs.elems;

    my Int $count = @sigs.elems;
    my Int $idx = ($overload % $count + $count) % $count;
    my Str $clean = @sigs[$idx].Str;
    my Str $text = "$name $clean";
    $text ~= ' (' ~ ($idx + 1) ~ '/' ~ $count ~ ')' if $count > 1;

    my Int $hs = -1;
    my Int $he = -1;
    my Int $at = ($pos max 0) min $line.chars;
    my %ctx = Rakuish::REPL::ArgComplete::call-context($line.substr(0, $at));
    if %ctx<callee>:exists && %ctx<callee>.Str eq $name {
        my @span = Rakuish::REPL::ArgComplete::active-param-span(
            $clean, %ctx<arg-index>.Int, %ctx<seg>.Str
        ).List;
        if @span.elems == 2 {
            my Int $base = $name.chars + 1;
            $hs = @span[0].Int + $base;
            $he = @span[1].Int + $base;
        }
    }
    %( text => $text, start => $hs, end => $he, index => $idx, count => $count )
}

# 1.43.0 / ADR-0098（V-448）：显式签名提示的单行纯文本（1.45.0 起委托 signature-hint-detail）。
# 只读父侧缓存（可注入 &sig-of 测试），零 RPC、零 EVAL、零 IO。
our sub signature-hint(Str $line, Int $pos, :&sig-of --> Str) is export {
    signature-hint-detail($line, $pos, :&sig-of)<text>.Str
}

# ── 会话级模态状态（单例；一个 REPL 进程只有一个行编辑器）─────────────
class ViState is export {
    has Str  $.mode       is rw = 'insert';  # insert / normal / select
    has Str  $.start-mode is rw = 'insert';  # 每行起始模式
    has Str  $.buffer     is rw = '';
    has Int  $.cursor     is rw = 0;
    has Bool $.pending-d  is rw = False;
    has Str  $.yank       is rw = '';
    has @!undo;

    method mode-label(--> Str) {
        given $!mode {
            when 'normal' { 'NORMAL' }
            when 'select' { 'SELECT' }
            default       { 'INSERT' }
        }
    }

    method set-mode(Str $m --> Str) {
        $!mode = ($m eq 'normal' || $m eq 'select') ?? $m !! 'insert';
        $!pending-d = False;
        $!mode
    }

    method start-line(Str :$text = '', Str :$mode = $!start-mode --> Nil) {
        @!undo = ();
        $!buffer = $text;
        $!cursor = $text.chars;
        $!pending-d = False;
        $!mode = $mode;
        Nil
    }

    method !snapshot(--> Nil) {
        @!undo.push([$!buffer, $!cursor]);
        @!undo.shift while @!undo.elems > 100;
        Nil
    }

    method insert(Str $s --> Str) {
        self!snapshot;
        $!buffer = $!buffer.substr(0, $!cursor) ~ $s ~ $!buffer.substr($!cursor);
        $!cursor += $s.chars;
        $!buffer
    }

    method move(Int $d --> Int) {
        my Int $c = $!cursor + $d;
        $!cursor = $c < 0 ?? 0 !! ($c > $!buffer.chars ?? $!buffer.chars !! $c);
        $!cursor
    }

    method move-start(--> Int) { $!cursor = 0 }
    method move-end(--> Int)   { $!cursor = $!buffer.chars }

    method backspace(--> Str) {
        return $!buffer if $!cursor == 0;
        self!snapshot;
        $!buffer = $!buffer.substr(0, $!cursor - 1) ~ $!buffer.substr($!cursor);
        $!cursor--;
        $!buffer
    }

    method delete-char(--> Str) {
        return $!buffer if $!cursor >= $!buffer.chars;
        self!snapshot;
        $!yank = $!buffer.substr($!cursor, 1);
        $!buffer = $!buffer.substr(0, $!cursor) ~ $!buffer.substr($!cursor + 1);
        $!buffer
    }

    method delete-to-end(--> Str) {
        return $!buffer if $!cursor >= $!buffer.chars;
        self!snapshot;
        $!yank = $!buffer.substr($!cursor);
        $!buffer = $!buffer.substr(0, $!cursor);
        $!buffer
    }

    method delete-line(--> Str) {
        self!snapshot;
        $!yank = $!buffer;
        $!buffer = '';
        $!cursor = 0;
        $!buffer
    }

    method word-forward(--> Int) {
        my @c = $!buffer.comb;
        my Int $i = $!cursor;
        $i++ while $i < @c.elems && @c[$i] ~~ /\s/;
        $i++ while $i < @c.elems && @c[$i] !~~ /\s/;
        $!cursor = $i < @c.elems ?? $i !! @c.elems;
    }

    method word-back(--> Int) {
        my @c = $!buffer.comb;
        my Int $i = $!cursor;
        $i-- while $i > 0 && @c[$i - 1] ~~ /\s/;
        $i-- while $i > 0 && @c[$i - 1] !~~ /\s/;
        $!cursor = $i < 0 ?? 0 !! $i;
    }

    method undo(--> Str) {
        return $!buffer unless @!undo.elems;
        my $prev = @!undo.pop;
        $!buffer = $prev[0];
        $!cursor = $prev[1];
        $!buffer
    }

    method paste(--> Str) { self.insert($!yank) }

    # 处理一个 Vi 键，返回动作名；宿主可用它驱动自己的前端。
    method handle(Str $key --> Str) {
        if $!mode eq 'insert' {
            if $key eq 'Escape' || $key eq 'Ctrl-[' {
                self.set-mode('normal');
                return 'normal';
            }
            given $key {
                when 'Backspace'        { self.backspace; 'backspace' }
                when 'Enter' | 'Ctrl-M' | 'Ctrl-J' { 'submit' }
                default {
                    return 'ignore' unless $key.chars == 1;
                    self.insert($key);
                    'insert'
                }
            }
        }
        else {
            if $key eq 'Escape' || $key eq 'Ctrl-[' {
                self.set-mode('normal');
                return 'normal';
            }
            given $key {
                when 'i'    { self.set-mode('insert'); 'insert-mode' }
                when 'a'    { self.move(1); self.set-mode('insert'); 'append' }
                when 'A'    { self.move-end; self.set-mode('insert'); 'append-end' }
                when 'I'    { self.move-start; self.set-mode('insert'); 'insert-start' }
                when 'o' | 'O' { self.delete-line; self.set-mode('insert'); 'open' }
                when 'v'    { self.set-mode('select'); 'select' }
                when 'd'    {
                    if $!pending-d {
                        $!pending-d = False;
                        self.delete-line;
                        'delete-line'
                    }
                    else { $!pending-d = True; 'pending-d' }
                }
                default {
                    $!pending-d = False;
                    given $key {
                        when 'h' { self.move(-1); 'move-left' }
                        when 'l' { self.move(1);  'move-right' }
                        when '0' { self.move-start; 'move-start' }
                        when '$' { self.move-end;   'move-end' }
                        when 'w' { self.word-forward; 'word-forward' }
                        when 'b' { self.word-back;    'word-back' }
                        when 'e' { self.word-forward; 'word-end' }
                        when 'x' { self.delete-char;  'delete-char' }
                        when 'D' { self.delete-to-end; 'delete-to-end' }
                        when 'u' { self.undo;         'undo' }
                        when 'p' { self.paste;        'paste' }
                        when 'j' { 'history-next' }
                        when 'k' { 'history-prev' }
                        when 'Enter' | 'Ctrl-M' | 'Ctrl-J' { 'submit' }
                        default  { 'ignore' }
                    }
                }
            }
        }
    }
}

my ViState $VI = ViState.new;
our sub vi-state(--> ViState) is export { $VI }

# ── Ctrl-C 中断（0.71 / ADR-0008 §3.1）──────────────────────────────
# 依赖的 read-input 把 `Ctrl-C => abort-input` 变成「返回未定义 Str」，宿主
# 会当 EOF 退出。这里不碰 read-input：只在解码层记下这次 abort 是 Ctrl-C，
# 在 prompt 层把它收敛成「定义的空行 + 一次性可查询标志」。
# 真 EOF 与 Ctrl-D 依旧返回未定义 Str，退出语义一字未改。
# 带语法着色的输入字段（0.74.0 / ADR-0011 §4）。
#
# 为什么覆盖 visible-input-field-string 而不是 render：
#   render 还负责 recompute-widths / scroll-to-insert-pos，覆盖它风险更大；
#   visible-input-field-string 恰好是「左标记 + 内容 + padding + 右标记」的
#   那一层，只有中间那段该上色。
#
# 为什么要复制父类的截取逻辑：要着色就必须知道内容段在 buffer 里的边界，
# 而父类不把这个位置暴露出来。这里用的 scroll-cursor / available-width /
# substring-width 都是公开访问器，复制的是**同一个算法**。代价是依赖
# LineEditor 内部（HANDOFF 已记录的已知缺口），升级依赖时要回头看这里。
#
# 不变式：着色串的**纯文本部分**必须与不染色时逐字符相同。父类用
# display-width（对 buffer 内容算出的显示宽度）定位光标与清屏，多一个可见
# 字符就会错位。
#
# 0.100.0 / ADR-0034：内容段产出固定为「词法着色 → 语义标记 → 右侧灰字
# 建议」三段管线。建议只出现在 padding 区（宽度借自 padding，总宽恒等于
# display-width）；光标定位仍由父类按 buffer 几何独立计算。
my class HlField is Terminal::LineEditor::ScrollingSingleLineInput::ANSI {
    method visible-input-field-string() {
        # 关掉高亮、或这是掩码输入（密码）时，原样交给父类。
        return callsame() unless $HL-ON && !$.mask.defined;
        # 符号输入模式下缓冲区只是 `\名字`，不是 Raku 代码：不染色、不给建议。
        return callsame() if $UNI-MODE;

        my Int $sp    = $.scroll-cursor.pos;
        my Str $buf   = $.buffer.contents;
        my Int $avail = self.available-width;

        my Int $last = $.insert-cursor.pos;
        my Int $end  = $.insert-cursor.end;
        ++$last while $last < $end && self.substring-width($sp, $last) < $avail;
        --$last if self.substring-width($sp, $last) > $avail;

        # 语义标记（V-280）：区间对整行计算，平移 / 裁剪到可视切片。
        # provider 任何异常都不得打死渲染（0.100.0：Proxy 缺方法曾把整个
        # 行编辑器打回 .get）——标记是增强，拿不到就不标。
        my Int $slice = $last - $sp;
        my Str $cont-src = Rakuish::REPL::Continuation::continuation-source();
        my Str $mkey = $buf ~ "\x0" ~ $cont-src;
        my List $raw-marks;
        if &MARKS-ASYNC-ENABLED() {
            # 1.52.0 / ADR-0106：异步缓存未就绪时先不标（等下一帧重绘）；
            # 渲染路径绝不发同步 RPC。
            my $got = &MARKS-ASYNC-CACHE($buf, $cont-src);
            $raw-marks = ($got.defined ?? $got.List !! ()).List;
        }
        else {
            if !$MARKS-CACHE-OK || $mkey ne $MARKS-CACHE-KEY {
                $MARKS-CACHE-VAL = (try { GET-MARKS($buf).List } // ()).List;
                $MARKS-CACHE-KEY = $mkey;
                $MARKS-CACHE-OK = True;
            }
            $raw-marks = $MARKS-CACHE-VAL;
        }
        my @marks = $raw-marks.map(-> $m {
            my Int $s = (($m<start> // 0) - $sp) max 0;
            my Int $e = (($m<end>   // $buf.chars) - $sp) min $slice;
            $e > $s ?? %(start => $s, end => $e, kind => $m<kind> // '') !! Empty
        });

        my Str  $shown   = highlight-line(substr($buf, $sp, $slice), :@marks,
                                          :sym-kinds(%SYM-KINDS));
        my Int  $shown-w = self.substring-width($sp, $last);

        # 灰字建议（V-277）：光标在行尾、尾段整段可见时才出现；宽度截进
        # padding 区（凑不够一个字符就不显示）。
        my Str $sug   = '';
        my Int $sug-w = 0;
        if $.insert-cursor.pos == $end && $last == $end {
            # V-284：历史优先；历史无命中才查补全候选（provider 可能扫盘 /
            # 引擎往返），并按 (buf, pos) 缓存到内容变化为止。
            my Str $suffix = suggest-suffix($buf, GET-HISTORY().List, ());
            unless $suffix.chars {
                # 1.50.0 / P1-4：live 模式灰字建议改读异步缓存（零同步计算，
                # 候选由后台线程预取）；未就绪时不打扰 —— popup 马上到。
                # 1.50.8 / nushell 架构：**输入线程永远不发 RPC**。非 live 模式
                # 也不再同步调 GET-COMPLETIONS —— 之前 else 分支每敲一个字符
                # 都同步发 complete RPC（拿 $!io-lock、await 引擎），输入线程
                # 被阻塞（WSL 真终端实测「ls 卡半天」）。现在非 live 模式灰字建议
                # 只查历史；用户要补全按 Tab（那是主动操作，可接受短暂等待）。
                if &LIVE-ENABLED() {
                    my $live = &LIVE-CACHE($buf, $.insert-cursor.pos);
                    $suffix = suggest-suffix($buf, (), $live.defined ?? $live !! ());
                }
                # else: 非 live 模式，$suffix 保持历史查询结果（可能为空），
                # 不再同步发 RPC。
            }
            if $suffix.chars {
                my Int $max-w = $avail - $shown-w;
                for $suffix.comb -> $ch {
                    my Int $cw = self.char-width($ch);
                    last if $sug-w + $cw > $max-w;
                    $sug ~= $ch;
                    $sug-w += $cw;
                }
            }
        }
        $SUGGEST = $sug;

        my Str $string = $sp ?? $.left-scroll-mark !! $.left-no-scroll-mark;
        $string ~= $shown;
        $string ~= active-clr()<gray> ~ $sug ~ active-clr()<reset> if $sug.chars;
        $string ~= ' ' x ($avail - $shown-w - $sug-w);
        $string ~= $last < $end ?? $.right-scroll-mark !! $.right-no-scroll-mark;
        $string;
    }

    # ── 符号输入模式（1.2.0 / ADR-0079）─────────────────────────────
    # Ctrl-X：暂存当前行与光标，把缓冲区换成 `\`，进入名字输入态。
    # 密码行（mask 已定义）拒绝进入 —— 掩码输入里连名字都不该回显。
    method edit-unicode-input(--> Bool) {
        return False if $UNI-MODE || $.mask.defined;
        $UNI-SAVED-BUF = $.buffer.contents;
        $UNI-SAVED-POS = $.insert-cursor.pos;
        $.buffer.replace(0, $UNI-SAVED-BUF.chars, chr(92));
        $UNI-MODE = True;
        True
    }

    # 恢复原行 + 原光标。**顺序不能反**：buffer.replace 会把光标挪到末尾，
    # 所以 save 下来的 pos 必须在 replace 之后用 move-to 放回去。
    method !restore-unicode-buffer(--> Nil) {
        $.buffer.replace(0, $.buffer.contents.chars, $UNI-SAVED-BUF);
        $.insert-cursor.move-to($UNI-SAVED-POS);
        $UNI-MODE = False;
        Nil
    }

    # Enter/Tab：把 `\name` 换成字符；未知名字退回字面量 `\name`（不报错、
    # 不吞输入）。空名字等同取消。
    method edit-unicode-accept(--> Bool) {
        return False unless $UNI-MODE;
        my Str $name = $.buffer.contents.trim;
        $name = $name.substr(1).trim while $name.starts-with(chr(92));
        if !$name.chars {
            self!restore-unicode-buffer;
            return True;
        }
        my Str $char = symbol-char($name);
        self!restore-unicode-buffer;
        self.edit-insert-string($char.chars ?? $char !! (chr(92) ~ $name));
        True
    }

    # Esc / Ctrl-C / 再按 Ctrl-X：丢弃名字输入，原行原样回来。
    method edit-unicode-cancel(--> Bool) {
        return False unless $UNI-MODE;
        self!restore-unicode-buffer;
        True
    }

    # ── 符号名补全（1.5.0 / V-393）──────────────────────────────────
    # 模式内的 Tab 走两段式：精确名 / 唯一前缀命中直接插入，否则打开
    # 「名字 + 字符」竖排菜单；ShiftTab 无条件按当前查询打开菜单（空查询
    # 列出全部名字）。菜单复用候选菜单的渲染与导航，只在接受时改走
    # symbol-char —— 选中永远是符号，不是名字文本。
    method !uni-query(--> Str) {
        my Str $q = $.buffer.contents;
        $q = $q.substr(1) while $q.starts-with(chr(92));
        $q.trim
    }

    method !uni-matches(Str $q --> List) {
        my Str $lc = $q.lc;
        symbol-names().grep({ !$lc.chars || .lc.starts-with($lc) }).List
    }

    # 载入菜单条目；无命中返回 False（调用方决定关不关菜单）。
    method !uni-menu-load(Str $q --> Bool) {
        my List $names = self!uni-matches($q);
        return False unless $names.elems;
        $MENU-ITEMS  = $names;
        $MENU-LABELS = $names.map(-> $n {
            my Str $ch = symbol-char($n);
            $ch.chars ?? "$n  $ch" !! $n;
        }).List;
        True
    }

    method !uni-open-menu(--> Str) {
        return '' unless $UNI-MODE;
        unless self!uni-menu-load(self!uni-query) {
            return $MENU-OPEN ?? self!menu-close-paint(False) !! '';
        }
        $MENU-IDX = 0;
        $MENU-OFF = 0;
        self!menu-paint(:first(!$MENU-OPEN))
    }

    # 菜单开着时继续敲字 / 退格：只收窄查询并就地重画。
    method !uni-menu-refresh(Bool $edited --> Str) {
        return self!menu-close-paint($edited) unless $UNI-MODE;
        unless self!uni-menu-load(self!uni-query) {
            return self!menu-close-paint($edited);
        }
        $MENU-IDX = $MENU-ITEMS.elems - 1 if $MENU-IDX >= $MENU-ITEMS.elems;
        self!menu-paint(:first(False))
    }

    # Tab：精确名 → 直接接受；唯一前缀 → 补全名字后接受；否则开菜单。
    method !uni-tab-complete(--> Str) {
        my Str $pre = $MENU-OPEN ?? self!menu-close-paint(False) !! '';
        my Str $q = self!uni-query;
        # 空名字维持 1.2.0 的「Tab 等同取消」语义。
        unless $q.chars {
            return $pre ~ self.refresh-string(self.edit-unicode-accept);
        }
        my Str $char = symbol-char($q);
        if $char.chars {
            return $pre ~ self.refresh-string(self.edit-unicode-accept);
        }
        my List $names = self!uni-matches($q);
        if $names.elems == 1 {
            $.buffer.replace(0, $.buffer.contents.chars, chr(92) ~ $names[0]);
            return $pre ~ self.refresh-string(self.edit-unicode-accept);
        }
        $pre ~ self!uni-open-menu
    }

    # Enter：把高亮名字对应的字符插回原光标处。
    method !uni-menu-accept(--> Str) {
        return '' unless $MENU-OPEN && $MENU-ITEMS.elems;
        my Int $idx = $MENU-IDX min ($MENU-ITEMS.elems - 1);
        my Str $name = $MENU-ITEMS[$idx];
        my Str $char = symbol-char($name);
        self!restore-unicode-buffer;
        my Bool $edited = $char.chars
            ?? self.edit-insert-string($char)
            !! self.edit-insert-string(chr(92) ~ $name);
        self!menu-close-paint($edited)
    }

    # ── 动作：接受灰字建议（V-277）──────────────────────────────────
    # 有建议且光标在行尾 → 插入；否则退化为右移一格（不改 CursorRight 的
    # 既有键义）。绑定见 bind-interaction-keys。
    method edit-accept-suggestion(--> Bool) {
        my Str $s = $SUGGEST;
        $SUGGEST = '';
        if $s.chars && $.insert-cursor.pos == $.insert-cursor.end {
            return self.edit-insert-string($s);
        }
        self.edit-move-char-forward;
    }

    # ── 动作：逐词接受建议（V-283 / Alt-→）──────────────────────────
    # 只吞建议的第一个「词」（连续非空白），剩余留在 $SUGGEST 供再按接下
    # 一词；整句语义仍归 →/Ctrl-F。无建议时退化为 move-word-forward。
    method edit-accept-suggestion-word(--> Bool) {
        my Str $s = $SUGGEST;
        unless $s.chars && $.insert-cursor.pos == $.insert-cursor.end {
            return self.edit-move-word-forward;
        }
        # 吞掉前导空白 + 其后的第一个词：第二次 Alt-→ 不该停在分隔符上。
        my Int $i = 0;
        $i++ while $i < $s.chars && $s.substr($i, 1) ~~ /\s/;
        $i++ while $i < $s.chars && $s.substr($i, 1) !~~ /\s/;
        $SUGGEST = $s.substr($i) // '';
        self.edit-insert-string($s.substr(0, $i));
    }

    # ── 动作：Ctrl-R 循环历史检索（V-281）────────────────────────────
    # 首次按下把当前缓冲区内容存为查询串（可能为空 = 匹配一切），替换为
    # 「最近一条包含查询串」的历史；连按逐次走向更旧的匹配（到头回绕）。
    # 任何其它编辑动作清空查询态（do-edit 统一入口）。
    method edit-history-search(--> Bool) {
        unless $SEARCH-ACTIVE {
            $SEARCH-ACTIVE = True;
            $SEARCH-QUERY  = $.buffer.contents;
            $SEARCH-DEPTH  = 0;
        }
        my @hits = GET-HISTORY().List
                   .grep({ .Str.contains($SEARCH-QUERY) }).map(*.Str);
        return False unless @hits.elems;
        $SEARCH-DEPTH++;
        $SEARCH-DEPTH = 1 if $SEARCH-DEPTH > @hits.elems;
        self.buffer.replace(0, self.buffer.contents.chars,
                            @hits[@hits.elems - $SEARCH-DEPTH]);
        True
    }

    # ── 候选菜单（V-279；1.4.0 竖排高亮 + 滚动窗口）──────────────────
    # 交互（键位在 decode-keyname / bind-interaction-keys 里）：
    #   ↑/↓、Tab/ShiftTab 移动高亮（循环）；Enter 插入高亮项并关闭；
    #   Esc/Ctrl-C 关闭且不改输入；其它按键先关菜单再按原语义执行。
    # 布局：菜单画在当前输入行位置，输入行重画在菜单下方；重画/关闭时
    # 先上移 MENU-DRAWN 行再清屏，保证不重复堆叠。每行按终端宽度截断，
    # 避免折行破坏行数假设（ADR-0034 §2.3 的滚屏错位仍靠窗口封顶缓解）。
    method edit-complete-list(--> True) { True }   # bind-key 的 ^can 探针

    # 单行宽度截断（宽字符按 2 计）
    method !fit-width(Str $s, Int $w --> Str) {
        my Str $out = '';
        my Int $used = 0;
        for $s.comb -> $ch {
            my Int $cw = (try { self.char-width($ch) }) // 1;
            last if $used + $cw > $w;
            $out ~= $ch;
            $used += $cw;
        }
        $out
    }

    # 截断到宽度 $w 并用空格补齐到 $w（菜单名称列对齐用，宽字符按实际显示宽度计）
    method !pad-width(Str $s, Int $w --> Str) {
        my Str $out = self!fit-width($s, $w);
        my Int $used = 0;
        for $out.comb -> $ch {
            $used += (try { self.char-width($ch) }) // 1;
        }
        $out ~= ' ' x ($w - $used) if $used < $w;
        $out
    }

    # 候选归一化：显示文本去掉尾随空白与控制字符（防止文件名里的 ESC
    # 注入终端），按显示文本去重；同一文本优先保留带尾随空白的原始形态
    # —— 命令插入需要那个空格。
    method !menu-normalize(@cands --> List) {
        my Str @items;
        my Str @labels;
        my Int %seen;
        for @cands -> $c {
            my Str $raw = $c.Str;
            my Str $lab = $raw.subst(/ \s+ $/, '').subst(:g, /<:Cc>/, '');
            next unless $lab.chars;
            if %seen{$lab}:exists {
                my Int $i = %seen{$lab};
                @items[$i] = $raw if $raw.chars > @items[$i].chars;
            }
            else {
                %seen{$lab} = @items.elems;
                @items.push($raw);
                @labels.push($lab);
            }
        }
        (@items.List, @labels.List)
    }

    method !menu-term-width(--> Int) {
        (self.display-width + self.field-start) max 20
    }

    # 高亮项始终留在窗口内
    method !menu-scroll(--> Nil) {
        my Int $total = $MENU-ITEMS.elems;
        my Int $win   = MENU-WIN;
        my Int $max-off = ($total - $win) max 0;
        $MENU-OFF = $MENU-IDX if $MENU-IDX < $MENU-OFF;
        $MENU-OFF = $MENU-IDX - $win + 1 if $MENU-IDX >= $MENU-OFF + $win;
        $MENU-OFF = 0 if $MENU-OFF < 0;
        $MENU-OFF = $max-off if $MENU-OFF > $max-off;
        Nil
    }

    # 菜单布局（1.43.0 / ADR-0098 / V-447）：有函数签名摘要的候选画两列——左列名称、右列灰色签名；
    # 没有签名的行保持原单列显示。@items（插入串）与 @labels（显示串）照旧分离，签名只进显示层，
    # 不进 @items、不参与公共前缀或插入。所有行宽恒 <= $term，不会折行破坏菜单行数账本。
    method !menu-lines(--> List) {
        my Int $total = $MENU-ITEMS.elems;
        self!menu-scroll;
        my Int $last = ($MENU-OFF + MENU-WIN) min $total;
        my Int $term = self!menu-term-width;
        my Int $w    = $term - 2;                          # 扣除前缀 '❯ ' / '  '
        my Int $col-w = (((($w * 2) div 5)) min 28) max 8;  # 名称列宽（上限 28 列）
        my Bool $two-col = $w >= 24;                       # 极窄终端退回单列，不硬挤签名列
        my $pal = active-clr();
        my Str @lines;
        for $MENU-OFF ..^ $last -> $i {
            my Str $sg = $two-col ?? candidate-sig($MENU-ITEMS[$i]) !! '';
            # 1.45.0 / ADR-0100（V-454，D 项）：参数占位候选无外层函数签名时，右列改显示类型/默认值；
            # 只影响灰色详情列，@items（插入串）仍是纯 `$x` / `:name`。
            $sg = candidate-param-detail($MENU-ITEMS[$i]) if $two-col && !$sg.chars;
            if $sg.chars {
                my Str $ltxt = self!pad-width($MENU-LABELS[$i], $col-w);
                my Str $stxt = self!fit-width($sg, $w - $col-w - 2);
                if $i == $MENU-IDX {
                    @lines.push($pal{'b-cyan'} ~ '❯ ' ~ $ltxt ~ $pal<reset>
                                ~ '  ' ~ $pal<gray> ~ $stxt ~ $pal<reset>);
                }
                else {
                    @lines.push('  ' ~ $ltxt ~ '  ' ~ $pal<gray> ~ $stxt ~ $pal<reset>);
                }
            }
            elsif $i == $MENU-IDX {
                @lines.push($pal{'b-cyan'} ~ '❯ ' ~ self!fit-width($MENU-LABELS[$i], $w) ~ $pal<reset>);
            }
            else {
                @lines.push('  ' ~ self!fit-width($MENU-LABELS[$i], $w));
            }
        }
        my Str $foot = "  {$MENU-IDX + 1}/{$total}  ↑↓/Tab 选择 · Enter 插入 · Esc 取消";
        @lines.push($pal<gray> ~ self!fit-width($foot, $term) ~ $pal<reset>);
        @lines.List
    }

    # 画菜单 + 重画输入行；$first 为真时菜单直接占据当前输入行。
    method !menu-paint(Bool :$first! --> Str) {
        my Int $old = $MENU-DRAWN;
        my Str @lines = self!menu-lines;
        my Str $prefix = $first ?? "\r\e[J" !! "\e[{ $old }A\r\e[J";
        $MENU-DRAWN = @lines.elems;
        $MENU-OPEN  = True;
        self.force-pos-to-start;
        $prefix ~ @lines.join("\r\n") ~ "\r\n" ~ $PROMPT
                ~ self.refresh-string(True)
    }

    # 关闭菜单，并把（可能已编辑的）输入行画回菜单原来的位置。
    method !menu-close-paint(Bool $edited --> Str) {
        my Int $n = $MENU-DRAWN;
        $MENU-OPEN  = False;
        $MENU-DRAWN = 0;
        my Str $prefix = $n > 0 ?? "\e[{ $n }A\r\e[J" !! "\r\e[J";
        self.force-pos-to-start;
        $prefix ~ $PROMPT ~ self.refresh-string($edited)
    }

    # ── 1.50.0 / P1-4：live popup 的公共入口 ──────────────────────────
    # 由模块级 live-menu-show（后台线程）调用；私有的 !menu-normalize /
    # !menu-paint 只在类内可访问，这两个公开方法把弹窗需要的两件事暴露出去：
    # 归一候选（去重/去尾空白）与「画菜单 + 重画输入行」的整段 ANSI。
    method live-menu-normalize(@cands --> List) { self!menu-normalize(@cands) }
    method live-menu-paint-string(--> Str)     { self!menu-paint(:first(True)) }

    # 1.55.1（修订 ADR-0106）：**输入行整行重绘**（异步 marks 就绪后由后台线程调用）。
    # 与 !menu-close-paint 同一套坐标恢复：force-pos-to-start 把 $!pos 归到
    # field-start，`\r\e[J` 清行，PROMPT 之后 refresh-string 自带
    # 「移回字段起点 → render → 移回插入点」三段光标动作（上游注释原话
    # "including cursor movements"），所以重绘后光标仍停在插入点，不会被顶到行尾。
    # render() 会调 visible-input-field-string —— 正是 HlField 覆盖的那层，
    # 于是本次重绘会读到 &MARKS-ASYNC-CACHE 里刚算好的标红区间。
    method live-line-paint-string(--> Str) {
        self.force-pos-to-start;
        "\r\e[J" ~ $PROMPT ~ self.refresh-string(True)
    }

    # 候选来源：live 缓存命中（异步预取的最新结果）直接给 —— Tab 基本零延迟、
    # 不阻塞；未就绪才走原同步 provider（兜底，行为与 1.49.0 一致）。
    # ⚠ 用标量接缓存：`my @x = (回调 // Nil)` 会把 Nil 装成含一个 Nil 元素的
    # 数组，`.defined` 恒真 → 提前返回空候选（实测菜单空白）。
    method !cand-source(Str $buf, Int $pos --> List) {
        my $live = &LIVE-CACHE($buf, $pos);
        return $live.map(*.Str).grep(*.chars).List if $live.defined;
        (try { GET-COMPLETIONS($buf, $pos).List } // ())
            .map(*.Str).grep(*.chars).List;
    }

    # ShiftTab / Tab 无进展：载入候选并画菜单。
    method complete-list-string(--> Str) {
        return '' if $.mask.defined;
        my Str $buf = $.buffer.contents;
        my Int $pos = $.insert-cursor.pos;
        my List $cands = self!cand-source($buf, $pos);
        if !$cands.elems {
            return $MENU-OPEN ?? self!menu-close-paint(False) !! '';
        }
        my ($items, $labels) = self!menu-normalize($cands);
        return '' unless $items.elems;
        $MENU-ITEMS  = $items;
        $MENU-LABELS = $labels;
        $MENU-IDX    = 0;
        $MENU-OFF    = 0;
        self!menu-paint(:first(!$MENU-OPEN))
    }

    # 平时 Tab：单候选直接插入；多候选先补最长公共前缀，仍无进展再开菜单。
    method !smart-complete-string(--> Str) {
        return '' if $.mask.defined;
        my Str $buf = $.buffer.contents;
        my Int $pos = $.insert-cursor.pos;
        my Str $typed = $buf.substr(0, $pos);
        my List $cands = self!cand-source($buf, $pos);
        return '' unless $cands.elems;

        my ($items, $labels) = self!menu-normalize($cands);
        return '' unless $items.elems;

        if $items.elems == 1 {
            return '' if $items[0] eq $typed;
            my Bool $edited = $.buffer.replace(0, $pos, $items[0]);
            return self.refresh-string($edited);
        }
        my Str $cp = common-prefix($items);
        if $cp.chars > $typed.chars {
            my Bool $edited = $.buffer.replace(0, $pos, $cp);
            return self.refresh-string($edited);
        }
        $MENU-ITEMS  = $items;
        $MENU-LABELS = $labels;
        $MENU-IDX    = 0;
        $MENU-OFF    = 0;
        self!menu-paint(:first(True))
    }

    # Enter：插入高亮项并关闭菜单。
    method !menu-accept-string(--> Str) {
        return '' unless $MENU-OPEN && $MENU-ITEMS.elems;
        my Int $idx = $MENU-IDX min ($MENU-ITEMS.elems - 1);
        my Bool $edited = $.buffer.replace(0, self.insert-cursor.pos,
                                          $MENU-ITEMS[$idx]);
        self!menu-close-paint($edited)
    }

    # ── 显式签名提示条（1.43.0 / ADR-0098 / V-448）─────────────────────
    # 账本模型与候选菜单完全相同：提示条画在原输入行（锚点行 R），输入行下移到 R+1；
    # 收回时先 `\e[1A\r\e[J` 回到锚点行 R 首并清掉下方，再把 `$PROMPT` 与字段画回 R。
    # 字段虚拟光标 $.pos 由 force-pos-to-start 归位到 field-start，后续 refresh-string 的
    # 水平定位严格成立；菜单态与提示条互斥（开提示条先按菜单行数上移清掉菜单，反之亦然）。
    method !hint-clear-cursor(--> Str) {
        $SIG-HINT-KEY = '';
        $SIG-HINT-OVERLOAD = 0;
        return '' unless $SIG-HINT-DRAWN;
        $SIG-HINT-DRAWN = 0;
        $SIG-HINT = '';
        self.force-pos-to-start;
        "\e[1A\r\e[J"
    }

    # $s / $e 为纯文本 $hint 里的高亮区间：先按显示宽度对纯文本截断，再拼色码，
    # 保证色码不占显示宽度、strip-a 去 ANSI 后文本与区间内容严格对应。
    method !hint-draw-line(Str $hint, Int $s = -1, Int $e = -1 --> Str) {
        self.force-pos-to-start;
        if $hint.chars {
            my Str $h = self!fit-width($hint, self!menu-term-width);
            $SIG-HINT = $hint;
            $SIG-HINT-DRAWN = 1;
            my Str $h-out;
            my $pal = active-clr();
            if $s >= 0 && $e > $s && $s < $h.chars {
                my Int $e2 = $e min $h.chars;
                $h-out = $pal<gray> ~ $h.substr(0, $s)
                         ~ $pal<yellow> ~ $h.substr($s, $e2 - $s)
                         ~ $pal<gray> ~ $h.substr($e2) ~ $pal<reset>;
            }
            else {
                $h-out = $pal<gray> ~ $h ~ $pal<reset>;
            }
            return $h-out ~ "\r\n" ~ $PROMPT ~ self.refresh-string(True);
        }
        $SIG-HINT = '';
        $SIG-HINT-DRAWN = 0;
        $SIG-HINT-KEY = '';
        $SIG-HINT-OVERLOAD = 0;
        $PROMPT ~ self.refresh-string(True)
    }

    method !sig-help-string(--> Str) {
        return '' if $.mask.defined || $UNI-MODE;
        my Bool $was-open = $SIG-HINT-DRAWN ?? True !! False;
        my Str $old-key = $SIG-HINT-KEY;
        my Int $old-idx = $SIG-HINT-OVERLOAD;
        my Str $pre = '';
        if $MENU-OPEN {
            my Int $n = $MENU-DRAWN;
            $MENU-OPEN = False; $MENU-DRAWN = 0;
            $MENU-ITEMS = ().List; $MENU-LABELS = ().List;
            $MENU-IDX = 0; $MENU-OFF = 0;
            $pre = ($n > 0 ?? "\e[{$n}A" !! '') ~ "\r\e[J";
            $was-open = False;
        }
        $pre ~= self!hint-clear-cursor;
        $pre ~= "\r\e[J" unless $pre.chars;

        my Str $line = $.buffer.contents;
        my Int $pos = $.insert-cursor.pos;
        my Str $key = $line ~ "\x0" ~ $pos;
        my %probe = signature-hint-detail($line, $pos, :overload(0));
        return $pre ~ self!hint-draw-line('') unless %probe<text>.chars;

        my Int $idx = 0;
        if $was-open && $old-key eq $key {
            my Int $cnt = %probe<count>.Int;
            # 单签名同位置再按一次收起（开关语义，1.43.0 契约）；多重载循环切下一重载。
            return $pre ~ self!hint-draw-line('') if $cnt <= 1;
            $idx = ($old-idx + 1) % $cnt;
        }
        my %d = $idx == 0 ?? %probe !! signature-hint-detail($line, $pos, :overload($idx));
        my Str $want = %d<text>.Str;
        return $pre ~ self!hint-draw-line('') unless $want.chars;
        my Str $out = $pre ~ self!hint-draw-line($want, %d<start>.Int, %d<end>.Int);
        $SIG-HINT-KEY = $key;
        $SIG-HINT-OVERLOAD = $idx;
        $out
    }

    # 把提示条清理前缀与 do-edit 内部分支的结果拼成一段完整、账本自洽的输出：
    # 内部若已自行整屏重画（含 `\e[J` 的菜单/关菜单串，自带 $PROMPT）直接拼接；
    # 普通 refresh-string 只画字段不画提示符，补上 $PROMPT；空串/换行开头的特殊串统一重画字段。
    method !with-hpre(Str $hpre, $out --> Str) {
        my Str $s = ($out // '').Str;
        return $s unless $hpre.chars;
        return $hpre ~ $s if $s.contains("\e[J");
        return $hpre ~ $PROMPT ~ $s if $s.chars && !$s.starts-with("\r\n") && !$s.starts-with("\n");
        $hpre ~ $PROMPT ~ self.refresh-string(True)
    }

    # ── do-edit 统一入口：签名提示拦截 + 菜单拦截 + 检索态清理 ─────────
    method do-edit($action, $insert?) {
        if $action eq 'sig-help' {
            return self!sig-help-string;
        }
        # 提示条显示期间任何后续编辑/导航/补全动作：先干净收掉提示条再执行原动作。
        # 不做提示条时 $hpre 为空，后续行为与之前逐字节一致（V-281 / V-279 不变）。
        my Str $hpre = $SIG-HINT-DRAWN ?? self!hint-clear-cursor !! '';
        if $action eq 'smart-complete' {
            return self!with-hpre($hpre, self!uni-tab-complete) if $UNI-MODE;   # 符号名两段式（V-393）
            my Str $pre = $MENU-OPEN ?? self!menu-close-paint(False) !! '';
            return self!with-hpre($hpre, $pre ~ self!smart-complete-string());
        }
        if $action eq 'complete-list' {
            return self!with-hpre($hpre, self!uni-open-menu) if $UNI-MODE;
            return self!with-hpre($hpre, self.complete-list-string());
        }
        if $action eq 'menu-next' || $action eq 'menu-prev' {
            return self!with-hpre($hpre, '') unless $MENU-OPEN && $MENU-ITEMS.elems;
            my Int $n = $MENU-ITEMS.elems;
            $MENU-IDX = ($MENU-IDX + ($action eq 'menu-next' ?? 1 !! -1)) % $n;
            $MENU-IDX += $n if $MENU-IDX < 0;
            return self!with-hpre($hpre, self!menu-paint(:first(False)));
        }
        if $action eq 'menu-accept' {
            return self!with-hpre($hpre, self!uni-menu-accept) if $UNI-MODE;
            return self!with-hpre($hpre, self!menu-accept-string());
        }
        if $action eq 'menu-cancel' {
            return self!with-hpre($hpre, '') unless $MENU-OPEN;
            return self!with-hpre($hpre, self!menu-close-paint(False));
        }
        # 符号输入菜单：敲字 / 退格只收窄查询，菜单留在原地刷新（V-393）。
        if $UNI-MODE && $MENU-OPEN
           && ($action eq 'delete-char-back'
               || ($action eq 'insert-string' && $insert.defined)) {
            my Bool $edited = $action eq 'insert-string'
                ?? self.edit-insert-string($insert)
                !! self.edit-delete-char-back();
            return self!with-hpre($hpre, self!uni-menu-refresh($edited));
        }
        # 菜单打开时的其它动作（左移、普通字符…）：先关菜单，再按
        # 原语义执行，保证菜单关闭后按键行为与原来完全一致。
        if $MENU-OPEN {
            $SEARCH-ACTIVE = False unless $action eq 'history-search';
            my Bool $edited = $insert.defined
                ?? ($action eq 'insert-string'
                    ?? self.edit-insert-string($insert)
                    !! self.edit-paste-buffer($insert))
                !! self."edit-$action"();
            return self!with-hpre($hpre, self!menu-close-paint($edited));
        }
        # 符号输入（1.2.0 / ADR-0079）：edit-* 只回 Bool，装不下提示行与重画，
        # 所以与候选菜单一样在 do-edit 层拦截、返回整段输出。
        if $action eq 'unicode-input' {
            if $hpre.chars {
                # 提示条上方已清掉：在锚点行开启符号输入态并干净重画（不带额外说明行，避免孤儿行）
                self.edit-unicode-input;
                self.force-pos-to-start;
                return $hpre ~ $PROMPT ~ self.refresh-string(True);
            }
            return '' unless self.edit-unicode-input;
            self.force-pos-to-start;
            return "\r\n"
                 ~ active-clr()<gray>
                 ~ '符号输入：名字 + Enter（in / notin / smile），Esc 取消'
                 ~ active-clr()<reset> ~ "\r\n"
                 ~ $PROMPT ~ self.refresh-string(True);
        }
        $SEARCH-ACTIVE = False unless $action eq 'history-search';
        self!with-hpre($hpre, callsame());
    }
}

# ── TTY 原始字节输入句柄（1.46.0 / ADR-0101 / P3 首次 Ctrl-D 根因修复）────────
# 上游 RawTerminalIO::start-parser 用 `start { LOOP: until ⚛$!done { ... $.input.read(1) } }`
# 在池线程里读 stdin，而 leave-raw-mode 只把 `$!done` 置 1 并用 TCSADRAIN 恢复 termios，
# 既不唤醒也不等待已阻塞在内核 `read` 里的 parser 线程。更关键的是 Rakudo 的
# `IO::Handle.read(1)` 在字符模式下走 `self.READ(1 max 0x100000)`：一次阻塞
# `read(fd, ..., 1MB)` 全程持有 MVMOSHandle 互斥锁，并把最多 1MB 预读进 `$!decoder`。
# 当 Enter 触发的 `finish` 还在 raw-supply → decoder react → dec-supply 跨线程队列里
# 排队时，parser 线程会抢先把 `$!decoder` 里的字节消费完并进入下一轮 `read(0)`；随后
# 主线程才恢复 ICANON 规范模式。结果旧 parser 线程攥着 `$*IN` 句柄锁睡在规范模式
# `read` 里，下一轮 `read-input` 第一行 `$.input.t`（MVM_io_is_tty 抢同一把锁）永久
# 卡死；Ctrl-D（0x04）则被规范模式行规程当 VEOF 吃掉，根本进不了输入字节流。
# 这里改用 `poll(2)`（50ms 超时轮询停止位）+ 原生 `read(2)` 直读 fd：
#   · 不碰 `$!PIO` / `$!decoder` / `MVMOSHandle` 互斥锁，主线程 `.t` 永不因 parser 阻塞；
#   · 每次最多读 64 字节进本对象自己的小队列，按 1 字节交还上游 start-parser，
#     ANSI 解析（$!parse / $!raw-supplier）仍完全由上游方法负责，不复制状态机；
#   · 非 Windows 平台经 `:input` 注入给 InterruptCLIInput / ViCLIInput；Windows
#     控制台输入不能用 POSIX poll 语义，保持 `$*IN` 原路径不变。
class RakuishPollFd is repr<CStruct> {
    has int32 $.fd is rw;
    has int16 $.events is rw;
    has int16 $.revents is rw;
}
my sub c-poll(RakuishPollFd $fds, size_t $nfds, int32 $timeout --> int32)
    is native is symbol<poll> { * }
my sub c-read-fd(int32 $fd, CArray[uint8] $buf, size_t $count --> ssize_t)
    is native is symbol<read> { * }

class RawInputHandle is IO::Handle {
    has IO::Handle:D $.inner is required;
    has Int $!fd = -1;
    has atomicint $!stop = 0;
    has @!q = [];

    submethod TWEAK() {
        my $fd = try { $!inner.native-descriptor };
        $!fd = $fd.defined ?? $fd.Int !! -1;
    }

    method t()         { $!inner.t }
    method opened()    { $!inner.opened }
    method get()       { $!inner.get }
    method native-descriptor() { $!fd >= 0 ?? $!fd !! $!inner.native-descriptor }

    method begin-reader(--> Nil) {
        # 只复位停止位，绝不清空 @!q：上游每行 leave-raw-mode / enter-raw-mode 一次，
        # 而上一轮 read(64) 已把 Enter 之后紧跟的字节（如粘贴多行的下一行）从内核
        # tty 队列读进 @!q；若在此清空就会把已读出的字节丢掉（还会与跨行持久的
        # 上游 $!parse 状态机错位）。保留余字节让下一轮 parser 继续按序消费。
        $!stop ⚛= 0;
        Nil
    }

    method stop-reader(--> Nil) {
        $!stop ⚛= 1;
        Nil
    }

    method read(Int(Cool:D) $bytes = 1) {
        my Int $want = $bytes.Int;
        return Buf.new unless $want > 0;
        loop {
            if @!q.elems >= $want {
                my @take = @!q.splice(0, $want);
                my $out = Buf.new;
                $out.push($_) for @take;
                return $out;
            }
            return Buf.new if ⚛$!stop;
            my Int $fd = self.native-descriptor;
            my $pfd = RakuishPollFd.new(:fd($fd), :events(1));   # POLLIN = 1
            my $r = c-poll($pfd, 1, 50);
            return Buf.new if ⚛$!stop;
            if $r > 0 {
                if $pfd.revents +& 1 {                         # POLLIN
                    my $cbuf = CArray[uint8].new(0 xx 64);
                    my $got = c-read-fd($fd, $cbuf, 64);
                    if $got > 0 {
                        @!q.push($cbuf[$_]) for ^$got;
                        next;
                    }
                    return Buf.new if $got == 0;               # 真 EOF
                    # $got < 0（EINTR / EAGAIN 等）：回到循环再查停止位与 poll
                }
                elsif $pfd.revents +& 0x0020 {                 # POLLNVAL：fd 失效
                    return Buf.new;
                }
            }
        }
    }
}

my class InterruptCLIInput is Terminal::LineEditor::CLIInput {
    has Bool $!interrupted = False;
    has $!parser-promise = Nil;

    # 1.50.3 / P0：DSR 探测加超时兜底。上游 `replace-input-field` 对
    # detect-cursor-pos / detect-terminal-size 是**无超时 await** —— Windows
    # ConPTY 偶发丢失 `\e[6n` 的回复（实测 4/5 次正常、1/5 次丢），回复一丢
    # 就永久卡在探测阶段：无 prompt、按键全无反应（用户真终端实测）。这里
    # 覆盖两个方法：2s 内没回就当光标在第 1 行第 1 列 / 终端 24×80，编辑照常
    # 进行（后续每次渲染都会重定位光标，兜底值只影响首帧的列宽估算）。
    method detect-cursor-pos() {
        my $p = callsame();
        Promise.anyof($p, Promise.in(2)).then: {
            $p.status ~~ Kept ?? $p.result !! (1, 1)
        }
    }

    method detect-terminal-size() {
        my $p = callsame();
        Promise.anyof($p, Promise.in(2)).then: {
            $p.status ~~ Kept ?? $p.result !! (24, 80)
        }
    }

    method decode-keyname($input) {
        my $key = callsame();
        # 符号输入模式（1.2.0 / ADR-0079）：模式内只认「接受 / 取消 / 编辑」，
        # 其余已定义键（方向键、历史键、Ctrl-R…）一律吞掉 —— 它们会触发
        # replace-input-field，把模式字段换掉；可打印字符（$key 未定义）
        # 照旧走插入，名字就是这么敲进去的。
        if $UNI-MODE && $key.defined {
            my Str $k = $key;
            # 符号名菜单打开时：导航 / 取消（1.5.0 / V-393）。
            # 1.51.0 修正：符号输入菜单内 Enter(Ctrl-M/Ctrl-J) 必须 menu-accept。
            # 「Enter 永远提交求值」只适用于普通 smart-complete 菜单，
            # 不适用于 $UNI-MODE 符号菜单（t/104 #66 钉住的契约）。
            if $MENU-OPEN {
                return 'menu-accept' if $k eq any('Ctrl-M', 'Ctrl-J');
                return 'menu-cancel' if $k eq any('Escape', 'Ctrl-[', 'Ctrl-C');
                return 'unicode-cancel' if $k eq 'Ctrl-X';
                return 'menu-prev' if $k eq 'ShiftTab';
                return 'menu-next' if $k eq 'Ctrl-I';
                return $k if $k eq any('Backspace', 'Ctrl-H', 'Delete',
                    'CursorLeft', 'CursorRight', 'CursorHome', 'CursorEnd',
                    'Left', 'Right', 'Home', 'End');
                return 'ignore';
            }
            return 'unicode-accept' if $k eq any('Ctrl-M', 'Ctrl-J');
            # Tab / ShiftTab 交给 keymap：smart-complete 走两段式，complete-list
            # 直接开菜单（1.5.0 起；此前 Tab 一律立即接受）。
            return $k if $k eq any('Ctrl-I', 'ShiftTab');
            return 'unicode-cancel' if $k eq any('Escape', 'Ctrl-[', 'Ctrl-C', 'Ctrl-X');
            return $k if $k eq any('Backspace', 'Ctrl-H', 'Delete',
                'CursorLeft', 'CursorRight', 'CursorHome', 'CursorEnd',
                'Left', 'Right', 'Home', 'End');
            return 'ignore';
        }
        # 候选菜单打开时重映射方向键 / Esc（1.4.0）。可打印字符
        # 1.51.2 / nushell 架构修正：**菜单打开时 Enter = menu-accept**。
        # 1.50.8 错改成「Enter 永远提交」——导致用户按 Tab 选命令后回车，
        # 命令没被接受填进缓冲区，直接提交空行。nushell/reedline 规则是：
        #   菜单打开 → Enter = 接受高亮项
        #   菜单关闭 → Enter = 提交求值
        # live popup 已在 1.50.5 改为 no-op（不写 $MENU-OPEN），所以
        # $MENU-OPEN 现在只被用户主动按 Tab 的菜单占用，可以安全恢复。
        if $MENU-OPEN && $key.defined {
            my Str $k = $key;
            return 'menu-accept' if $k eq any('Ctrl-M', 'Ctrl-J');
            return 'menu-cancel' if $k eq any('Escape', 'Ctrl-[', 'Ctrl-C');
            return 'menu-prev'   if $k eq any('CursorUp', 'Ctrl-P', 'ShiftTab');
            return 'menu-next'   if $k eq any('CursorDown', 'Ctrl-N',
                                              'Ctrl-I', 'KeypadTab');
            # 这些动作由 read-input 直接处理、不经过 do-edit：菜单开着时
            # 先收敛成「关闭」，避免屏幕上的菜单块变成孤儿。
            my Str $act = $.keymap{$k} // '';
            return 'menu-cancel' if $act eq any(<finish abort-input abort-or-delete
                history-start history-end history-prev history-next
                suspend literal-next paste-start complete>);
            return $k;
        }
        $!interrupted = True if $key.defined && $key eq 'Ctrl-C';
        $key
    }

    # 一次性消费；宿主借它区分「Ctrl-C 中断」与「用户真的敲了空行」。
    method take-interrupt(--> Bool) {
        return False unless $!interrupted;
        $!interrupted = False;
        True
    }

    # 跟踪上游 start-parser 返回的 Promise，配合 leave-raw-mode 保证退出 raw 前
    # parser 线程已经结束（Windows 走原路径时不改写行为，仅记录 Promise）。
    method start-parser() {
        if $.input ~~ RawInputHandle {
            $.input.begin-reader;
        }
        $!parser-promise = callsame();
    }

    method leave-raw-mode(Bool:D :$nl = True) {
        if $.input ~~ RawInputHandle {
            $.input.stop-reader;
            self.set-done;              # RawTerminalIO 公开方法：置上游 $!done = 1
            my $p = $!parser-promise;
            $!parser-promise = Nil;
            if $p.defined && $p ~~ Promise {
                # poll 50ms 内必醒；2s 上限只是兜底，防止任何意外拖死恢复 termios。
                try { await Promise.anyof($p, Promise.in(2)) }
            }
        }
        callsame();
    }

    method prompt(Str:D $prompt = '', Str :$mask --> Str) {
        $!interrupted = False;
        $UNI-MODE = False;   # 新的一行：符号输入态不跨行（1.2.0 / ADR-0079）
        # 新的一行：菜单态与签名提示条不跨行（1.4.0 / 1.43.0）
        $MENU-OPEN = False; $MENU-DRAWN = 0;
        $MENU-ITEMS = ().List; $MENU-LABELS = ().List;
        $MENU-IDX = 0; $MENU-OFF = 0;
        $SIG-HINT = ''; $SIG-HINT-DRAWN = 0;
        # 菜单重画要用 prompt（ADR-0034 §2.3）；密码行不记，菜单也不该出现。
        $PROMPT = $prompt unless $mask.defined;
        my $in = callsame();
        $in.defined ?? $in !! ($!interrupted ?? '' !! Str)
    }

    # 0.74.0：CLIInput 的 input-class 是个属性（默认原生字段类），这里用方法
    # 覆盖掉，让 emacs 模式也走带高亮的字段类。三种 edit-mode 表现一致。
    method input-class() { HlField }

    # 0.100.0：complete-list 走 do-edit 拦截（回 Bool 的 edit-* 装不下菜单），
    # 但 bind-key 的合法性检查要求动作在 special-actions 或 edit-* 里。
    method special-actions() {
        my %s = callsame().keys.map({ $_ => True });
        %s<complete-list> = True;
        %s{$_} = True for <smart-complete menu-prev menu-next menu-accept menu-cancel sig-help>;
        set(%s.keys)
    }
}

# ── 真实行编辑器接线 ─────────────────────────────────────────────────
my class ViField is HlField {
    method edit-vi-normal()       { vi-state().set-mode('normal'); False }
    method edit-vi-insert()       { vi-state().set-mode('insert'); False }
    method edit-vi-select()       { vi-state().set-mode('select'); False }
    method edit-vi-append() {
        self.edit-move-char-forward();
        vi-state().set-mode('insert');
        True
    }
    method edit-vi-append-end() {
        self.edit-move-to-end();
        vi-state().set-mode('insert');
        True
    }
    method edit-vi-insert-start() {
        self.edit-move-to-start();
        vi-state().set-mode('insert');
        True
    }
    method edit-vi-open() {
        self.edit-delete-to-start();
        self.edit-delete-to-end();
        vi-state().set-mode('insert');
        True
    }
    method edit-vi-d() {
        if vi-state().pending-d {
            vi-state().pending-d = False;
            self.edit-delete-to-start();
            self.edit-delete-to-end();
            True
        }
        else { vi-state().pending-d = True; False }
    }
}

my class ViCLIInput is InterruptCLIInput {
    method input-class() { ViField }

    method special-actions() {
        my %s = callsame().keys.map({ $_ => True });
        %s{$_} = True for <vi-normal vi-insert vi-select vi-append
                           vi-append-end vi-insert-start vi-open vi-d>;
        set(%s.keys)
    }

    method decode-keyname($input) {
        # 符号输入模式优先于模态：`\名字` 期间不能被 normal 模式抢走按键。
        return callsame() if $UNI-MODE;
        # 菜单打开时方向键 / Enter / Esc 归菜单；normal 模式的可打印字符
        # 仍按 vi 命令处理（do-edit 会先关菜单再执行），其余交给基类映射。
        if $MENU-OPEN {
            if vi-state().mode ne 'insert' && $input ~~ Str
               && $input.chars == 1 && $input.ord >= 32 && $input.ord < 127 {
                vi-state().pending-d = False if $input ne 'd';
                return 'vi-' ~ $input;
            }
            return callsame();
        }
        return 'Escape' if $input ~~ Str && $input.chars == 1 && $input.ord == 27;
        if vi-state().mode ne 'insert' && $input ~~ Str
           && $input.chars == 1 && $input.ord >= 32 && $input.ord < 127 {
            vi-state().pending-d = False if $input ne 'd';
            return 'vi-' ~ $input;
        }
        callsame()
    }

    method prompt(Str:D $prompt = '', Str :$mask --> Str) {
        vi-state().start-line(:mode(vi-state().start-mode));
        callsame()
    }
}

# 模态键位：可打印字符在 normal 模式下由 decode-keyname 变成 vi-<char>。
our sub vi-actions(--> Hash) is export {
    %(
        'Escape' => 'vi-normal',
        'vi-i'   => 'vi-insert',
        'vi-a'   => 'vi-append',
        'vi-A'   => 'vi-append-end',
        'vi-I'   => 'vi-insert-start',
        'vi-o'   => 'vi-open',
        'vi-O'   => 'vi-open',
        'vi-v'   => 'vi-select',
        'vi-d'   => 'vi-d',
        'vi-h'   => 'move-char-back',
        'vi-l'   => 'move-char-forward',
        'vi-0'   => 'move-to-start',
        'vi-$'   => 'move-to-end',
        'vi-w'   => 'move-word-forward',
        'vi-b'   => 'move-word-back',
        'vi-e'   => 'move-word-forward',
        'vi-x'   => 'delete-char-forward',
        'vi-D'   => 'delete-to-end',
        'vi-u'   => 'undo',
        'vi-p'   => 'yank',
        'vi-j'   => 'history-next',
        'vi-k'   => 'history-prev',
    )
}

# Alt-* 预设：即使回退到原生 CLIInput 也能用（全部是依赖已有的 edit action）。
our sub keymap-preset(Str $style --> Hash) is export {
    my %common = (
        'Alt-h' => 'move-char-back',
        'Alt-l' => 'move-char-forward',
        'Alt-j' => 'history-next',
        'Alt-k' => 'history-prev',
        'Alt-a' => 'move-to-start',
        'Alt-e' => 'move-to-end',
        'Alt-w' => 'move-word-forward',
        'Alt-b' => 'move-word-back',
        'Alt-u' => 'undo',
    );
    given $style.lc {
        when 'vi' {
            %common<Alt-x> = 'delete-char-forward';
            %common<Alt-d> = 'delete-word-forward';
            %common
        }
        when 'helix' {
            %common<Alt-x> = 'delete-to-end';
            %common<Alt-d> = 'delete-to-start';
            %common<Alt-c> = 'move-word-forward';
            %common
        }
        default { %() }   # emacs：不改默认 keymap
    }
}

our sub apply-keymap($cli, Str $style --> Int) is export {
    return 0 unless $cli.defined && $cli.^can('bind-key');
    my Int $n = 0;
    for keymap-preset($style).kv -> $k, $v {
        try { $cli.bind-key($k, $v); $n++ }
    }
    $n
}

our sub bind-vi-keys($cli --> Int) is export {
    return 0 unless $cli.defined;
    my Int $n = 0;
    for vi-actions().kv -> $k, $v {
        try { $cli.bind-key($k, $v); $n++ }
    }
    $n
}

# 0.100.0 / ADR-0034 §2.7：交互手感键（CursorRight/Ctrl-F 接受建议、
# Ctrl-R 循环检索、ShiftTab 候选菜单）。全部 try 包裹——回退到原生
# CLIInput 时动作不存在，bind-key 抛异常被吞，键保持上游默认（优雅降级）。
our sub bind-interaction-keys($cli --> Int) is export {
    return 0 unless $cli.defined && $cli.^can('bind-key');
    my Int $n = 0;
    my %binds = (
        'CursorRight'      => 'accept-suggestion',
        'Ctrl-F'           => 'accept-suggestion',
        'Alt-CursorRight'  => 'accept-suggestion-word',   # V-283 逐词接受
        'Ctrl-R'           => 'history-search',
        'ShiftTab'         => 'complete-list',
        # 1.4.0：Tab 两段式补全 + 菜单导航（菜单打开时 decode-keyname 会把
        # 真实按键改写成下面这些「伪键名」，所以伪键名自身也要绑上动作）。
        'Ctrl-I'           => 'smart-complete',
        'menu-prev'        => 'menu-prev',
        'menu-next'        => 'menu-next',
        'menu-accept'      => 'menu-accept',
        'menu-cancel'      => 'menu-cancel',
        # 1.43.0 / ADR-0098 / V-448：显式签名提示（Ctrl-G 与 Alt-? 双键同义；只读父侧缓存）。
        # 不绑 Alt-/：上游 ANSIParser 把 ESC 后 0x20..0x2F 判为中间字节进入 Escape_Intermediate，
        # '/'（0x2F）导致 ESC+/ 不立即产生 SimpleEscape，会挂起并与后续按键粘连；'?' 立即终止。
        'Ctrl-G'           => 'sig-help',
        'Alt-?'            => 'sig-help',
    );
    for %binds.kv -> $k, $v {
        try { $cli.bind-key($k, $v); $n++ }
    }
    # 1.2.0 / ADR-0079：符号输入。只在自己的字段类上绑——回退到原生
    # CLIInput 时 edit-unicode-* 不存在，ensure-valid-keymap-action 会拒掉。
    my %uni = (
        'Ctrl-X'         => 'unicode-input',
        'unicode-accept' => 'unicode-accept',
        'unicode-cancel' => 'unicode-cancel',
    );
    # 注意：input-class 是**类型对象**，`.defined` 恒假；只能直接查 ^can。
    my $ic = try { $cli.input-class };
    if $ic.^can('edit-unicode-input') {
        for %uni.kv -> $k, $v {
            try { $cli.bind-key($k, $v); $n++ }
        }
    }
    $n
}

# 构造行编辑器：vi/helix 用子类；任何异常都回退到原生 CLIInput。
our sub make-cli(Str :$style = 'emacs', Str :$start-mode = 'insert',
             :&get-completions, :&get-marks --> Any) is export {
    $UNI-MODE = False;                    # 新建编辑器时清掉上一条残留（1.2.0 / ADR-0079）
    $MENU-OPEN = False; $MENU-DRAWN = 0;  # 菜单态同样不跨编辑器（1.4.0）
    $SIG-HINT = ''; $SIG-HINT-DRAWN = 0;  # 签名提示条同样不跨编辑器（1.43.0）
    $SIG-HINT-KEY = ''; $SIG-HINT-OVERLOAD = 0;  # 重载循环游标也不跨编辑器（1.45.0）
    $MENU-ITEMS = ().List; $MENU-LABELS = ().List;
    $MENU-IDX = 0; $MENU-OFF = 0;
    vi-state().start-mode = $start-mode.lc eq 'normal' ?? 'normal' !! 'insert';
    vi-state().set-mode(vi-state().start-mode);

    # provider 槽位（建议 / 标记 / 历史）；缺省保持空实现
    &GET-COMPLETIONS = &get-completions if &get-completions.defined;
    if &get-marks.defined {
        set-marks-provider(&get-marks);
    }

    # 0.158.0 / V-366：三级回落链（vi → 中断子类 → 原生 CLIInput）每一步都可能因为
    # 依赖升级而构造失败。不能写 `$cli = try { X.new }` 再 `if $cli.defined` ——
    # try 的失败值不保证是 Nil（实测拿到过 VMNull，`.defined` 会再抛），那样
    # "回落"就变成"整个 REPL 起不来"。用 CATCH 折成 Nil，回落链才是链。
    sub attempt-new(&code) {
        my $out = Nil;
        { CATCH { default { $out = Nil } }; $out = code() }
        $out;
    }
    # 1.46.0 / ADR-0101：POSIX TTY 输入走 RawInputHandle（poll+原生 read，不占
    # IO::Handle 句柄锁），消除旧 parser 线程卡死 read 并锁死下一轮 $.input.t 的竞态。
    # Windows 保持默认 $*IN。
    my %in-arg = %();
    unless $*DISTRO.is-win {
        my $ih = try { RawInputHandle.new(:inner($*IN)) };
        %in-arg = %( input => $ih ) if $ih.defined;
    }

    my $cli;
    if $style.lc eq 'vi' || $style.lc eq 'helix' {
        $cli = attempt-new { ViCLIInput.new(:&get-completions, |%in-arg) };
        if $cli.defined {
            my Int $bound = bind-vi-keys($cli);
            # 一个都没绑上说明依赖内部结构变了，退回安全路径。
            $cli = Nil if $bound == 0;
        }
    }
    unless $cli.defined {
        # emacs 也走中断子类：三种 edit-mode 的 Ctrl-C 语义必须一致。
        $cli = attempt-new { InterruptCLIInput.new(:&get-completions, |%in-arg) };
    }
    # 依赖升级导致子类构造失败时仍给出可用的行编辑器；此时 Ctrl-C 退回
    # 0.70 行为（abort == EOF），由 HANDOFF §10 如实记录，不假装修好。
    unless $cli.defined {
        $cli = attempt-new { Terminal::LineEditor::CLIInput.new(:&get-completions) };
    }
    apply-keymap($cli, $style) if $cli.defined;
    if $cli.defined {
        &GET-HISTORY = { $cli.history.List } if $cli.can('history');
        bind-interaction-keys($cli);
        # 1.50.0 / P1-4：live popup 后台重绘要拿到编辑器实例（读缓冲 / 写输出）。
        $CURRENT-CLI = $cli;
    }
    $cli
}
