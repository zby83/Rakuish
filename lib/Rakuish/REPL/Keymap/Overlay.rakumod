# Rakuish::REPL::Keymap::Overlay —— 行编辑器的覆盖层 UI 状态（1.58.0 / ADR-0112）
#
# 只保存「当前这一行叠在输入行上的界面状态」：
#   · 候选菜单（是否打开 / 已画行数 / 候选、标签 / 高亮下标 / 窗口偏移）；
#   · 显式签名提示条（文本 / 行数 / 键 / 重载游标）；
#   · 符号输入模式（暂时替换输入行的暂存内容）；
#   · Ctrl-R 历史检索游标；
#   · prompt / 当前灰字建议 / 高亮开关。
#
# 不依赖 Terminal::LineEditor、不读 TTY、不拼 ANSI、不发 RPC。HlField / CLIInput
# 是唯一持有者，渲染与后台刷新通过这个对象读写状态，避免散落的模块级变量。

unit class Rakuish::REPL::Keymap::Overlay is export;

my constant MENU-WIN = 8;   # 窗口最多 8 个候选项（另有 1 行计数）

has Bool $.highlight-on is rw = True;
has Str  $.prompt       is rw = '';
has Str  $.suggest      is rw = '';

# Ctrl-R 检索态（V-281）
has Bool $.search-active is rw = False;
has Str  $.search-query  is rw = '';
has Int  $.search-depth  is rw = 0;

# 符号输入模式（1.2.0 / ADR-0079）
has Bool $.uni-mode      is rw = False;
has Str  $.uni-saved-buf is rw = '';
has Int  $.uni-saved-pos is rw = 0;

# 候选菜单（V-279；1.4.0 竖排高亮 + 滚动窗口）
has Bool $.menu-open   is rw = False;
has Int  $.menu-drawn  is rw = 0;
has List $.menu-items  is rw = ().List;  # 原始候选（插入用）
has List $.menu-labels is rw = ().List;  # 显示文本（去尾随空白、去控制字符）
has Int  $.menu-idx    is rw = 0;
has Int  $.menu-off    is rw = 0;

# 显式签名提示条（1.43.0 / ADR-0098；1.45.0 / ADR-0100 重载游标）
has Str $.sig-hint          is rw = '';
has Int $.sig-hint-drawn    is rw = 0;
has Str $.sig-hint-key      is rw = '';
has Int $.sig-hint-overload is rw = 0;

method menu-win(--> Int) { MENU-WIN }

# 新建编辑器时清掉上一条残留（make-cli 语义，1.2.0 / 1.4.0 / 1.43.0 / 1.45.0）。
method reset-editor(--> Nil) {
    $!uni-mode = False;
    $!menu-open = False;
    $!menu-drawn = 0;
    $!menu-items = ().List;
    $!menu-labels = ().List;
    $!menu-idx = 0;
    $!menu-off = 0;
    $!sig-hint = '';
    $!sig-hint-drawn = 0;
    $!sig-hint-key = '';
    $!sig-hint-overload = 0;
    Nil
}

# 新的一行（prompt 入口）：符号输入态、菜单态、签名提示条不跨行。
# 与历史行为一致：不在这里清 SIG-HINT-KEY/OVERLOAD 与检索态（由 make-cli /
# do-edit 各自复位）。
method reset-line(--> Nil) {
    $!uni-mode = False;
    $!menu-open = False;
    $!menu-drawn = 0;
    $!menu-items = ().List;
    $!menu-labels = ().List;
    $!menu-idx = 0;
    $!menu-off = 0;
    $!sig-hint = '';
    $!sig-hint-drawn = 0;
    Nil
}

# 后台重绘守卫：菜单 / 提示条 / 符号输入态打开时不得覆盖屏幕。
method blocks-background-refresh(--> Bool) {
    ?($!menu-open || $!sig-hint-drawn || $!uni-mode)
}

# 载入一组候选并回到第一项。
method set-menu(@items, @labels --> Nil) {
    $!menu-items = @items.List;
    $!menu-labels = @labels.List;
    $!menu-idx = 0;
    $!menu-off = 0;
    Nil
}

# 关闭菜单并返回关闭前已画的行数（用于 ANSI 光标上移）。
method close-menu(--> Int) {
    my Int $n = $!menu-drawn;
    $!menu-open = False;
    $!menu-drawn = 0;
    $n
}

# 菜单高亮循环移动；$delta 可以是正负。
method move-menu(Int $delta --> Bool) {
    return False unless $!menu-open && $!menu-items.elems;
    my Int $n = $!menu-items.elems;
    my Int $i = ($!menu-idx + $delta) % $n;
    $i += $n if $i < 0;
    $!menu-idx = $i;
    True
}

# 保持高亮项在窗口内；返回新的窗口起始偏移。
method menu-scroll(Int $win = MENU-WIN --> Int) {
    my Int $total = $!menu-items.elems;
    my Int $max-off = ($total - $win) max 0;
    my Int $off = $!menu-off;
    $off = $!menu-idx if $!menu-idx < $off;
    $off = $!menu-idx - $win + 1 if $!menu-idx >= $off + $win;
    $off = 0 if $off < 0;
    $off = $max-off if $off > $max-off;
    $!menu-off = $off;
    $off
}

method menu-last-index(Int $win = MENU-WIN --> Int) {
    ($!menu-off + $win) min $!menu-items.elems
}
