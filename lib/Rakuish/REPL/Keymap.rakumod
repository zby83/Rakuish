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
use Terminal::LineEditor::RawTerminalInput;
use Rakuish::REPL::Highlight;     # 输入行着色（0.74.0 / ADR-0011 §4）
use Rakuish::REPL::Chrome;        # active-clr 活动色板（建议/菜单/提示条颜色）
use Rakuish::REPL::Complete;      # suggest-suffix 等纯函数（0.100.0 / ADR-0034）
use Rakuish::REPL::UnicodeInput;  # 符号表（1.2.0 / ADR-0079）
need Rakuish::REPL::Continuation; # marks 缓存键含续行源码（1.41.0 / ADR-0096）
use Rakuish::REPL::ArgComplete;    # sig-target-name（1.43.0 / ADR-0098 显式签名提示）
use NativeCall;                    # TTY 输入句柄的 poll(2)/read(2)（1.46.0 / ADR-0101）
need Rakuish::REPL::Keymap::Bindings;
use Rakuish::REPL::Keymap::Modes;
use Rakuish::REPL::Keymap::Overlay;
use Rakuish::REPL::Keymap::View;
use Rakuish::REPL::Keymap::Services;

# ── 同进程分层（1.58.0 / ADR-0112）────────────────────────────────────
# · Bindings：键名 → action 数据与绑定适配（纯）；
# · Modes：按键路由/模式优先级（纯）；
# · Overlay：菜单 / 提示 / 符号 / 检索等覆盖层 UI 状态；
# · View：菜单归一化、宽度截断与竖排布局（纯）；
# · Services：补全 / 标记 / 历史 / live / 符号快照与渲染锁；
# Keymap 本身只保留 TTY/ANSIParser 适配（CLIInput）与行编辑器字段适配
# （HlField），所有模块共享同一进程，无跨进程按键 IPC。
my Overlay  $UI       = Overlay.new;
my Services $SERVICES = Services.new;

our sub overlay(--> Overlay) is export { $UI }
our sub services(--> Services) is export { $SERVICES }

# 高亮开关：入口按颜色能力每格刷新。默认开，但非 TTY 时入口会关掉。
our sub set-highlight(Bool $on --> Nil) is export { $UI.highlight-on = $on; Nil }

# provider 槽位（0.100.0 / ADR-0034 §2.7）：行编辑器字段层不直接认识 Session。
our sub set-completion-provider(&f --> Nil) is export { $SERVICES.set-completion-provider(&f) }
our sub set-marks-provider(&f --> Nil) is export { $SERVICES.set-marks-provider(&f) }
our sub set-history-provider(&f --> Nil) is export { $SERVICES.set-history-provider(&f) }
our sub set-async-marks(:$enabled = Nil, :$cache = Nil) is export {
    $SERVICES.set-async-marks(:$enabled, :$cache)
}
our sub async-marks-on(--> Bool) is export { $SERVICES.async-marks-on() }
our sub set-live-complete(:$enabled = Nil, :$cache = Nil) is export {
    $SERVICES.set-live-complete(:$enabled, :$cache)
}
our sub live-complete-on(--> Bool) is export { $SERVICES.live-complete-on() }
our sub live-cache(Str $l, Int $p --> Any) is export { $SERVICES.live-cache($l, $p) }

# 1.58.0：后台 live provider 只读最近 64 条历史 hint（主线程快照），
# 不直接访问行编辑器 history（跨线程访问上游对象在 MoarVM 上会崩溃）。
our sub history-hint(--> List) is export { $SERVICES.history-hint() }

# live popup 后台重绘入口（旧 LiveComplete 兼容名；1.50.5 起不再写状态）。
our sub live-menu-show(Str $line, Int $pos, @cands) is export {
    Nil
}

# 1.58.0：live 灰字建议就绪后的输入行重绘（LiveComplete 后台线程调用）。
# 与 marks 用同一套纪律：渲染锁 + stale 复核 + `$cli.output.print`，并在
# 候选确实能产生可见后缀、且历史没有优先给出灰字时才重画。菜单 / 签名提示条 /
# 符号输入态打开时绝不重画（它们有自己的账本行数，后台覆盖会把 UI 打乱）。
#
# ⚠ 锁内工作必须全程不写 `return`（含子例程里的早退）：MoarVM 2026.12 的
# `Lock.protect` 遇到控制异常式返回会报 "Did not find expected unwind target
# frame" 并崩 VM（WSL 真 PTY 实测：打一个已命中历史的字符后 LiveComplete
# 线程命中「历史已有建议 → 早退」即复现）。这里改成纯嵌套 if、只在末尾
# 正常落出；锁仍包住整段读取 / 复核 / 渲染 / 输出。
my sub live-complete-refresh-locked($cli, Str $line, Int $pos, @cands --> Nil) {
    if $SERVICES.live-complete-on() && !$UI.blocks-background-refresh {
        my $field = try { $cli.input-field };
        if $field.defined {
            my Str $buf = try { $field.buffer.contents } // '';
            if $buf eq $line {
                my Int $cur = try { $field.insert-cursor.pos } // -1;
                if $cur == $pos && $cur == $buf.chars {
                    # 1.58.0：历史已经给出了灰字建议时不要后台再整行重画一遍 ——
                    # 实测 `s` 命中历史 `say ...` 时 LiveComplete 仍在 128ms 后闪一次整行。
                    # 后台只读快照，不碰行编辑器 history。
                    my Bool $hist-hit = ?suggest-suffix($buf, $SERVICES.history-snapshot(), ()).chars;
                    # 没有可见后缀就不打扰终端：候选必须真能补出当前行的余下部分。
                    if !$hist-hit && suggest-suffix($buf, (), @cands).chars {
                        my Str $ansi = try { $field.live-line-paint-string } // '';
                        if $ansi.chars {
                            try {
                                $cli.output.print($ansi);
                                $cli.output.flush;
                            }
                        }
                    }
                }
            }
        }
    }
    Nil
}

our sub live-complete-refresh(Str $line, Int $pos, @cands) is export {
    my $cli = $SERVICES.current-cli();
    return unless $cli.defined;
    my $lock = $SERVICES.render-lock();
    $lock.protect: { live-complete-refresh-locked($cli, $line, $pos, @cands) };
    Nil
}

# 1.55.1（修订 ADR-0106）：异步 marks 就绪后的输入行重绘（LiveMarks 后台线程调用）。
# 1.58.0：补上开关 / 菜单 / 签名提示 / 符号输入态守卫；同样不在锁内写 return。
my sub live-marks-refresh-locked($cli, Str $line --> Nil) {
    if !$UI.blocks-background-refresh {
        my $field = try { $cli.input-field };
        if $field.defined {
            my Str $buf = try { $field.buffer.contents } // '';
            if $buf eq $line {
                my Int $pos = try { $field.insert-cursor.pos } // -1;
                if $pos == $buf.chars {
                    my Str $ansi = try { $field.live-line-paint-string } // '';
                    if $ansi.chars {
                        try {
                            $cli.output.print($ansi);
                            $cli.output.flush;
                        }
                    }
                }
            }
        }
    }
    Nil
}

our sub live-marks-refresh(Str $line) is export {
    my $cli = $SERVICES.current-cli();
    return unless $cli.defined;
    return unless $SERVICES.async-marks-on();
    my $lock = $SERVICES.render-lock();
    $lock.protect: { live-marks-refresh-locked($cli, $line) };
    Nil
}

# 符号快照委托（父侧只读缓存；颜色与签名查询零 RPC、零 EVAL）。
our sub symbol-sig(Str $name --> Str) is export { $SERVICES.symbol-sig($name) }
our sub symbol-sigs(Str $name --> List) is export { $SERVICES.symbol-sigs($name) }
our sub set-symbol-table($items --> Nil) is export { $SERVICES.set-symbol-table($items) }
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
    return '' unless $SERVICES.sym-kind($w) eq 'sub';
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
        :sigs-of(-> Str $n { $SERVICES.sym-kind($n) eq 'sub' ?? symbol-sigs($n) !! ().List })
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
        return callsame() unless $UI.highlight-on && !$.mask.defined;
        # 符号输入模式下缓冲区只是 `\名字`，不是 Raku 代码：不染色、不给建议。
        return callsame() if $UI.uni-mode;

        my Int $sp    = $.scroll-cursor.pos;
        my Str $buf   = $.buffer.contents;
        my Int $avail = self.available-width;

        my Int $last = $.insert-cursor.pos;
        my Int $end  = $.insert-cursor.end;
        ++$last while $last < $end && self.substring-width($sp, $last) < $avail;
        --$last if self.substring-width($sp, $last) > $avail;

        # 语义标记（V-280）：区间对整行计算，平移 / 裁剪到可视切片。
        # provider 任何异常都不得打死渲染（0.100.0：Proxy 缺方法曾把整个
        # 行编辑器打回 .get）——标记是增强，拿不到就不标；同步/异步缓存
        # 由 Services 隔离（输入线程在异步模式只读缓存，零同步 RPC）。
        my Int $slice = $last - $sp;
        my Str $cont-src = Rakuish::REPL::Continuation::continuation-source();
        my List $raw-marks = $SERVICES.marks-for($buf, $cont-src);
        my @marks = $raw-marks.map(-> $m {
            my Int $s = (($m<start> // 0) - $sp) max 0;
            my Int $e = (($m<end>   // $buf.chars) - $sp) min $slice;
            $e > $s ?? %(start => $s, end => $e, kind => $m<kind> // '') !! Empty
        });

        my Str  $shown   = highlight-line(substr($buf, $sp, $slice), :@marks,
                                          :sym-kinds($SERVICES.sym-kinds()));
        my Int  $shown-w = self.substring-width($sp, $last);

        # 灰字建议（V-277）：光标在行尾、尾段整段可见时才出现；宽度截进
        # padding 区（凑不够一个字符就不显示）。
        my Str $sug   = '';
        my Int $sug-w = 0;
        if $.insert-cursor.pos == $end && $last == $end {
            # V-284：历史优先；历史无命中才查补全候选（provider 可能扫盘 /
            # 引擎往返），并按 (buf, pos) 缓存到内容变化为止。
            my Str $suffix = suggest-suffix($buf, $SERVICES.render-history(), ());
            unless $suffix.chars {
                # 1.50.0 / P1-4：live 模式灰字建议改读异步缓存（零同步计算，
                # 候选由后台线程预取）；未就绪时不打扰 —— popup 马上到。
                # 1.50.8 / nushell 架构：**输入线程永远不发 RPC**。非 live 模式
                # 也不再同步调 GET-COMPLETIONS —— 之前 else 分支每敲一个字符
                # 都同步发 complete RPC（拿 $!io-lock、await 引擎），输入线程
                # 被阻塞（WSL 真终端实测「ls 卡半天」）。现在非 live 模式灰字建议
                # 只查历史；用户要补全按 Tab（那是主动操作，可接受短暂等待）。
                if $SERVICES.live-complete-on() {
                    my $live = $SERVICES.live-cache($buf, $.insert-cursor.pos);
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
        $UI.suggest = $sug;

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
        return False if $UI.uni-mode || $.mask.defined;
        $UI.uni-saved-buf = $.buffer.contents;
        $UI.uni-saved-pos = $.insert-cursor.pos;
        $.buffer.replace(0, $UI.uni-saved-buf.chars, chr(92));
        $UI.uni-mode = True;
        True
    }

    # 恢复原行 + 原光标。**顺序不能反**：buffer.replace 会把光标挪到末尾，
    # 所以 save 下来的 pos 必须在 replace 之后用 move-to 放回去。
    method !restore-unicode-buffer(--> Nil) {
        $.buffer.replace(0, $.buffer.contents.chars, $UI.uni-saved-buf);
        $.insert-cursor.move-to($UI.uni-saved-pos);
        $UI.uni-mode = False;
        Nil
    }

    # Enter/Tab：把 `\name` 换成字符；未知名字退回字面量 `\name`（不报错、
    # 不吞输入）。空名字等同取消。
    method edit-unicode-accept(--> Bool) {
        return False unless $UI.uni-mode;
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
        return False unless $UI.uni-mode;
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
        $UI.menu-items  = $names;
        $UI.menu-labels = $names.map(-> $n {
            my Str $ch = symbol-char($n);
            $ch.chars ?? "$n  $ch" !! $n;
        }).List;
        True
    }

    method !uni-open-menu(--> Str) {
        return '' unless $UI.uni-mode;
        unless self!uni-menu-load(self!uni-query) {
            return $UI.menu-open ?? self!menu-close-paint(False) !! '';
        }
        $UI.menu-idx = 0;
        $UI.menu-off = 0;
        self!menu-paint(:first(!$UI.menu-open))
    }

    # 菜单开着时继续敲字 / 退格：只收窄查询并就地重画。
    method !uni-menu-refresh(Bool $edited --> Str) {
        return self!menu-close-paint($edited) unless $UI.uni-mode;
        unless self!uni-menu-load(self!uni-query) {
            return self!menu-close-paint($edited);
        }
        $UI.menu-idx = $UI.menu-items.elems - 1 if $UI.menu-idx >= $UI.menu-items.elems;
        self!menu-paint(:first(False))
    }

    # Tab：精确名 → 直接接受；唯一前缀 → 补全名字后接受；否则开菜单。
    method !uni-tab-complete(--> Str) {
        my Str $pre = $UI.menu-open ?? self!menu-close-paint(False) !! '';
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
        return '' unless $UI.menu-open && $UI.menu-items.elems;
        my Int $idx = $UI.menu-idx min ($UI.menu-items.elems - 1);
        my Str $name = $UI.menu-items[$idx];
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
        my Str $s = $UI.suggest;
        $UI.suggest = '';
        if $s.chars && $.insert-cursor.pos == $.insert-cursor.end {
            return self.edit-insert-string($s);
        }
        self.edit-move-char-forward;
    }

    # ── 动作：逐词接受建议（V-283 / Alt-→）──────────────────────────
    # 只吞建议的第一个「词」（连续非空白），剩余留在 $UI.suggest 供再按接下
    # 一词；整句语义仍归 →/Ctrl-F。无建议时退化为 move-word-forward。
    method edit-accept-suggestion-word(--> Bool) {
        my Str $s = $UI.suggest;
        unless $s.chars && $.insert-cursor.pos == $.insert-cursor.end {
            return self.edit-move-word-forward;
        }
        # 吞掉前导空白 + 其后的第一个词：第二次 Alt-→ 不该停在分隔符上。
        my Int $i = 0;
        $i++ while $i < $s.chars && $s.substr($i, 1) ~~ /\s/;
        $i++ while $i < $s.chars && $s.substr($i, 1) !~~ /\s/;
        $UI.suggest = $s.substr($i) // '';
        self.edit-insert-string($s.substr(0, $i));
    }

    # ── 动作：Ctrl-R 循环历史检索（V-281）────────────────────────────
    # 首次按下把当前缓冲区内容存为查询串（可能为空 = 匹配一切），替换为
    # 「最近一条包含查询串」的历史；连按逐次走向更旧的匹配（到头回绕）。
    # 任何其它编辑动作清空查询态（do-edit 统一入口）。
    method edit-history-search(--> Bool) {
        unless $UI.search-active {
            $UI.search-active = True;
            $UI.search-query  = $.buffer.contents;
            $UI.search-depth  = 0;
        }
        my @hits = $SERVICES.history()
                   .grep({ .Str.contains($UI.search-query) }).map(*.Str);
        return False unless @hits.elems;
        $UI.search-depth++;
        $UI.search-depth = 1 if $UI.search-depth > @hits.elems;
        self.buffer.replace(0, self.buffer.contents.chars,
                            @hits[@hits.elems - $UI.search-depth]);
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

    # 纯渲染辅助委托给 View；字段只提供自己的 char-width。
    method !char-width-cb(--> Callable) {
        -> Str $ch { (try { self.char-width($ch) }) // 1 }
    }

    method !fit-width(Str $s, Int $w --> Str) {
        Rakuish::REPL::Keymap::View::fit-width($s, $w, self!char-width-cb)
    }

    method !pad-width(Str $s, Int $w --> Str) {
        Rakuish::REPL::Keymap::View::pad-width($s, $w, self!char-width-cb)
    }

    # 候选归一化委托给 View（纯函数）。
    method !menu-normalize(@cands --> List) {
        Rakuish::REPL::Keymap::View::normalize-candidates(@cands)
    }

    method !menu-term-width(--> Int) {
        (self.display-width + self.field-start) max 20
    }

    # 高亮项始终留在窗口内（状态迁移在 Overlay 内）。
    method !menu-scroll(--> Nil) {
        $UI.menu-scroll($UI.menu-win);
        Nil
    }

    # 菜单布局委托给纯函数 View::menu-lines；HlField 只提供终端宽度、
    # 字符宽度与候选签名/参数详情回调（色板也是显式传入）。
    method !menu-lines(--> List) {
        $UI.menu-scroll($UI.menu-win);
        my $pal = active-clr();
        Rakuish::REPL::Keymap::View::menu-lines(
            self!char-width-cb,
            &candidate-sig,
            &candidate-param-detail,
            items => $UI.menu-items,
            labels => $UI.menu-labels,
            idx => $UI.menu-idx,
            off => $UI.menu-off,
            term => self!menu-term-width,
            pal => $pal,
            win => $UI.menu-win,
        )
    }

    # 画菜单 + 重画输入行；$first 为真时菜单直接占据当前输入行。
    method !menu-paint(Bool :$first! --> Str) {
        my Int $old = $UI.menu-drawn;
        my Str @lines = self!menu-lines;
        my Str $prefix = $first ?? "\r\e[J" !! "\e[{ $old }A\r\e[J";
        $UI.menu-drawn = @lines.elems;
        $UI.menu-open  = True;
        self.force-pos-to-start;
        $prefix ~ @lines.join("\r\n") ~ "\r\n" ~ $UI.prompt
                ~ self.refresh-string(True)
    }

    # 关闭菜单，并把（可能已编辑的）输入行画回菜单原来的位置。
    method !menu-close-paint(Bool $edited --> Str) {
        my Int $n = $UI.close-menu;
        my Str $prefix = $n > 0 ?? "\e[{ $n }A\r\e[J" !! "\r\e[J";
        self.force-pos-to-start;
        $prefix ~ $UI.prompt ~ self.refresh-string($edited)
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
        "\r\e[J" ~ $UI.prompt ~ self.refresh-string(True)
    }

    # 候选来源：live 缓存命中（异步预取的最新结果）优先，未就绪回退同步
    # provider；缓存与 provider 槽位都在 Services 内隔离。
    method !cand-source(Str $buf, Int $pos --> List) {
        $SERVICES.candidates($buf, $pos)
    }

    # ShiftTab / Tab 无进展：载入候选并画菜单。
    method complete-list-string(--> Str) {
        return '' if $.mask.defined;
        my Str $buf = $.buffer.contents;
        my Int $pos = $.insert-cursor.pos;
        my List $cands = self!cand-source($buf, $pos);
        if !$cands.elems {
            return $UI.menu-open ?? self!menu-close-paint(False) !! '';
        }
        my ($items, $labels) = self!menu-normalize($cands);
        return '' unless $items.elems;
        $UI.menu-items  = $items;
        $UI.menu-labels = $labels;
        $UI.menu-idx    = 0;
        $UI.menu-off    = 0;
        self!menu-paint(:first(!$UI.menu-open))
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
        $UI.menu-items  = $items;
        $UI.menu-labels = $labels;
        $UI.menu-idx    = 0;
        $UI.menu-off    = 0;
        self!menu-paint(:first(True))
    }

    # Enter：插入高亮项并关闭菜单。
    method !menu-accept-string(--> Str) {
        return '' unless $UI.menu-open && $UI.menu-items.elems;
        my Int $idx = $UI.menu-idx min ($UI.menu-items.elems - 1);
        my Bool $edited = $.buffer.replace(0, self.insert-cursor.pos,
                                          $UI.menu-items[$idx]);
        self!menu-close-paint($edited)
    }

    # ── 显式签名提示条（1.43.0 / ADR-0098 / V-448）─────────────────────
    # 账本模型与候选菜单完全相同：提示条画在原输入行（锚点行 R），输入行下移到 R+1；
    # 收回时先 `\e[1A\r\e[J` 回到锚点行 R 首并清掉下方，再把 `$UI.prompt` 与字段画回 R。
    # 字段虚拟光标 $.pos 由 force-pos-to-start 归位到 field-start，后续 refresh-string 的
    # 水平定位严格成立；菜单态与提示条互斥（开提示条先按菜单行数上移清掉菜单，反之亦然）。
    method !hint-clear-cursor(--> Str) {
        $UI.sig-hint-key = '';
        $UI.sig-hint-overload = 0;
        return '' unless $UI.sig-hint-drawn;
        $UI.sig-hint-drawn = 0;
        $UI.sig-hint = '';
        self.force-pos-to-start;
        "\e[1A\r\e[J"
    }

    # $s / $e 为纯文本 $hint 里的高亮区间：先按显示宽度对纯文本截断，再拼色码，
    # 保证色码不占显示宽度、strip-a 去 ANSI 后文本与区间内容严格对应。
    method !hint-draw-line(Str $hint, Int $s = -1, Int $e = -1 --> Str) {
        self.force-pos-to-start;
        if $hint.chars {
            my Str $h = self!fit-width($hint, self!menu-term-width);
            $UI.sig-hint = $hint;
            $UI.sig-hint-drawn = 1;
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
            return $h-out ~ "\r\n" ~ $UI.prompt ~ self.refresh-string(True);
        }
        $UI.sig-hint = '';
        $UI.sig-hint-drawn = 0;
        $UI.sig-hint-key = '';
        $UI.sig-hint-overload = 0;
        $UI.prompt ~ self.refresh-string(True)
    }

    method !sig-help-string(--> Str) {
        return '' if $.mask.defined || $UI.uni-mode;
        my Bool $was-open = $UI.sig-hint-drawn ?? True !! False;
        my Str $old-key = $UI.sig-hint-key;
        my Int $old-idx = $UI.sig-hint-overload;
        my Str $pre = '';
        if $UI.menu-open {
            my Int $n = $UI.menu-drawn;
            $UI.menu-open = False; $UI.menu-drawn = 0;
            $UI.menu-items = ().List; $UI.menu-labels = ().List;
            $UI.menu-idx = 0; $UI.menu-off = 0;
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
        $UI.sig-hint-key = $key;
        $UI.sig-hint-overload = $idx;
        $out
    }

    # 把提示条清理前缀与 do-edit 内部分支的结果拼成一段完整、账本自洽的输出：
    # 内部若已自行整屏重画（含 `\e[J` 的菜单/关菜单串，自带 $UI.prompt）直接拼接；
    # 普通 refresh-string 只画字段不画提示符，补上 $UI.prompt；空串/换行开头的特殊串统一重画字段。
    method !with-hpre(Str $hpre, $out --> Str) {
        my Str $s = ($out // '').Str;
        return $s unless $hpre.chars;
        return $hpre ~ $s if $s.contains("\e[J");
        return $hpre ~ $UI.prompt ~ $s if $s.chars && !$s.starts-with("\r\n") && !$s.starts-with("\n");
        $hpre ~ $UI.prompt ~ self.refresh-string(True)
    }

    # ── do-edit 统一入口：签名提示拦截 + 菜单拦截 + 检索态清理 ─────────
    method do-edit($action, $insert?) {
        if $action eq 'sig-help' {
            return self!sig-help-string;
        }
        # 提示条显示期间任何后续编辑/导航/补全动作：先干净收掉提示条再执行原动作。
        # 不做提示条时 $hpre 为空，后续行为与之前逐字节一致（V-281 / V-279 不变）。
        my Str $hpre = $UI.sig-hint-drawn ?? self!hint-clear-cursor !! '';
        if $action eq 'smart-complete' {
            return self!with-hpre($hpre, self!uni-tab-complete) if $UI.uni-mode;   # 符号名两段式（V-393）
            my Str $pre = $UI.menu-open ?? self!menu-close-paint(False) !! '';
            return self!with-hpre($hpre, $pre ~ self!smart-complete-string());
        }
        if $action eq 'complete-list' {
            return self!with-hpre($hpre, self!uni-open-menu) if $UI.uni-mode;
            return self!with-hpre($hpre, self.complete-list-string());
        }
        if $action eq 'menu-next' || $action eq 'menu-prev' {
            return self!with-hpre($hpre, '') unless $UI.menu-open && $UI.menu-items.elems;
            my Int $n = $UI.menu-items.elems;
            $UI.menu-idx = ($UI.menu-idx + ($action eq 'menu-next' ?? 1 !! -1)) % $n;
            $UI.menu-idx += $n if $UI.menu-idx < 0;
            return self!with-hpre($hpre, self!menu-paint(:first(False)));
        }
        if $action eq 'menu-accept' {
            return self!with-hpre($hpre, self!uni-menu-accept) if $UI.uni-mode;
            return self!with-hpre($hpre, self!menu-accept-string());
        }
        if $action eq 'menu-cancel' {
            return self!with-hpre($hpre, '') unless $UI.menu-open;
            return self!with-hpre($hpre, self!menu-close-paint(False));
        }
        # 符号输入菜单：敲字 / 退格只收窄查询，菜单留在原地刷新（V-393）。
        if $UI.uni-mode && $UI.menu-open
           && ($action eq 'delete-char-back'
               || ($action eq 'insert-string' && $insert.defined)) {
            my Bool $edited = $action eq 'insert-string'
                ?? self.edit-insert-string($insert)
                !! self.edit-delete-char-back();
            return self!with-hpre($hpre, self!uni-menu-refresh($edited));
        }
        # 菜单打开时的其它动作（左移、普通字符…）：先关菜单，再按
        # 原语义执行，保证菜单关闭后按键行为与原来完全一致。
        if $UI.menu-open {
            $UI.search-active = False unless $action eq 'history-search';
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
                return $hpre ~ $UI.prompt ~ self.refresh-string(True);
            }
            return '' unless self.edit-unicode-input;
            self.force-pos-to-start;
            return "\r\n"
                 ~ active-clr()<gray>
                 ~ '符号输入：名字 + Enter（in / notin / smile），Esc 取消'
                 ~ active-clr()<reset> ~ "\r\n"
                 ~ $UI.prompt ~ self.refresh-string(True);
        }
        $UI.search-active = False unless $action eq 'history-search';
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
    has Bool $!esc-timeout-installed = False;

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

    # 1.58.0（WSL 真 PTY 实测）：上游 Terminal::ANSIParser 0.0.4 收到
    # 单独 0x1B 只进入 Escape 状态、不产出任何事件，要等下一个字节才
    # finish-escape —— 结果是「菜单打开按 Esc 不关；紧接着敲的字符被当成
    # Alt-<char> 吃掉」（实测 `op` 的 o / `say` 的 s 直接消失）。
    #
    # 这里在字节进 parser 的那一层包一圈：看到 ESC 后起一个 35ms 定时器；
    # 期间若来了后续字节就照旧按 Alt/CSI 解析（Alt-b 等组合键不受影响）；
    # 若超时仍没有后续字节，则向 parser 喂 C1 0x80 —— ANSIParser 在所有
    # 状态下对 0x80..0x8F 执行 emit-to-ground，正好把挂起的 ESC 状态打回
    # Ground；注入的 `\x80` 在 decode-keyname 里映射成 Escape。
    method !install-esc-timeout(--> Nil) {
        return if $!esc-timeout-installed;
        $!esc-timeout-installed = True;
        # `$!parse` 声明在上游 role 里，子类用普通语法访问不到；MOP 可取。
        # 上游升级若改名/删掉，这里安静退出，退回旧行为而不是炸 REPL。
        my $attr = try { self.^attributes.first({ .name eq '$!parse' }) };
        return unless $attr.defined;
        my $orig = try { $attr.get_value(self) };
        return unless $orig.defined && $orig ~~ Callable;
        my Int $seq = 0;
        my Lock $lk .= new;
        my $wrapped = -> $ord {
            $lk.protect: {
                if $ord == 27 {
                    $seq++;
                    my Int $token = $seq;
                    $orig($ord);
                    start {
                        sleep 0.035;
                        $lk.protect: {
                            if $seq == $token {
                                $seq++;
                                try { $orig(0x80) };
                            }
                        }
                    }
                }
                else {
                    $seq++;
                    $orig($ord);
                }
            }
        };
        try { $attr.set_value(self, $wrapped) };
        Nil
    }

    method decode-keyname($input) {
        # 合成 Escape 走 0x80（见 !install-esc-timeout）；必须在 callsame 前
        # 拦下，否则基类会把它当普通控制字符/Nil。
        my Bool $synth-esc = synthetic-escape($input);
        my $key = $synth-esc ?? 'Escape' !! callsame();
        # 模式路由在 Modes 纯函数里：符号输入 / 候选菜单 / 原样透传。
        my $out = route-key(
            $key,
            :uni-mode($UI.uni-mode),
            :menu-open($UI.menu-open),
            :keymap($.keymap),
        );
        # 一次性中断标志只在普通行 Ctrl-C 时置位；符号/菜单分支返回的是
        # unicode-cancel / menu-cancel，不产生中断语义（t/104 契约）。
        $!interrupted = True if $out.defined && $out eq 'Ctrl-C';
        $out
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
        self!install-esc-timeout;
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
        # 新的一行：符号输入态、菜单态、签名提示条不跨行（1.2.0 / 1.4.0 / 1.43.0）。
        $UI.reset-line;
        # 主线程刷新历史快照 / 背景 live hint（load-history / add-history 后）。
        $SERVICES.history();
        # 菜单重画要用 prompt（ADR-0034 §2.3）；密码行不记，菜单也不该出现。
        $UI.prompt = $prompt unless $mask.defined;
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
        # 模式优先级（符号输入 > 菜单 > vi）在 Modes 纯函数里；这里只做
        # 「未接管则交基类」与 vi pending-d 副作用的适配。
        my $r = route-vi-input(
            $input,
            :uni-mode($UI.uni-mode),
            :menu-open($UI.menu-open),
            :vi-mode(vi-state().mode),
        );
        return callsame() if $r === vi-delegate();
        if $r.defined && $r ~~ Str && $r.starts-with('vi-') && $r ne 'vi-d' {
            vi-state().pending-d = False;
        }
        $r
    }

    method prompt(Str:D $prompt = '', Str :$mask --> Str) {
        vi-state().start-line(:mode(vi-state().start-mode));
        callsame()
    }
}

# 键位表与绑定实现拆到 Bindings 模块；这里保留原有公开导出契约。
our sub vi-actions(--> Hash) is export {
    Rakuish::REPL::Keymap::Bindings::vi-actions()
}

# Alt-* 预设：即使回退到原生 CLIInput 也能用（全部是依赖已有的 edit action）。
our sub keymap-preset(Str $style --> Hash) is export {
    Rakuish::REPL::Keymap::Bindings::keymap-preset($style)
}

our sub apply-keymap($cli, Str $style --> Int) is export {
    Rakuish::REPL::Keymap::Bindings::apply-keymap($cli, $style)
}

our sub bind-vi-keys($cli --> Int) is export {
    Rakuish::REPL::Keymap::Bindings::bind-vi-keys($cli)
}

# 0.100.0 / ADR-0034 §2.7：交互手感键与符号输入键的绑定。
our sub bind-interaction-keys($cli --> Int) is export {
    Rakuish::REPL::Keymap::Bindings::bind-interaction-keys($cli)
}

# 构造行编辑器：vi/helix 用子类；任何异常都回退到原生 CLIInput。
our sub make-cli(Str :$style = 'emacs', Str :$start-mode = 'insert',
             :&get-completions, :&get-marks --> Any) is export {
    # 新建编辑器时清掉上一条残留（1.2.0 / 1.4.0 / 1.43.0 / 1.45.0）。
    $UI.reset-editor;
    vi-state().start-mode = $start-mode.lc eq 'normal' ?? 'normal' !! 'insert';
    vi-state().set-mode(vi-state().start-mode);

    # provider 槽位（建议 / 标记 / 历史）；缺省保持空实现
    $SERVICES.set-completion-provider(&get-completions) if &get-completions.defined;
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
        $SERVICES.set-history-provider(-> { $cli.history.List }) if $cli.can('history');
        bind-interaction-keys($cli);
        # 1.50.0 / P1-4：live popup 后台重绘要拿到编辑器实例（读缓冲 / 写输出）。
        $SERVICES.set-current-cli($cli);
    }
    $cli
}
