use v6.d;
use Test;
use lib 'lib';

use Rakuish::Term::Width;
use Rakuish::Term::Screen;

# 1.25.1 / ADR-0091：seek 小窗与 Debug TUI 共用的终端基元。
# 这里只测原语本身；两个消费者的行为由 t/119（Panel）与 t/112（Tui）守住。

# ── 1. 显示宽度 ───────────────────────────────────────────────────
is char-width('a'), 1, 'ASCII 占 1 列';
is char-width('中'), 2, 'CJK 占 2 列';
is char-width("\x[0301]"), 0, '组合符占 0 列';
is char-width("\x[200B]"), 0, '零宽空格占 0 列';
is char-width(''), 0, '空串占 0 列';

is clip-width('abcdef', 3), 'abc', '按列宽截断 ASCII';
is clip-width('abcdef', 0), '', '宽度 0 返回空串';
is clip-width('abcdef', -1), '', '负宽度返回空串';
is clip-width('中文', 3), '中', '不把宽字符切成半个';
is clip-width('中文', 4), '中文', '宽度够时保留全部';
is clip-width('a中b', 3), 'a中', '混排按实际列宽累计';

# ── 2. 备用屏序列 ─────────────────────────────────────────────────
ok screen-enter.contains("\e[?1049h"), 'screen-enter 进入备用屏';
ok screen-enter.contains("\e[?25l"), 'screen-enter 隐藏光标';
ok screen-enter.contains("\e[2J"), 'screen-enter 清屏';

ok screen-leave.contains("\e[0m"), 'screen-leave 复位样式';
ok screen-leave.contains("\e[?25h"), 'screen-leave 恢复光标';
ok screen-leave.contains("\e[?1049l"), 'screen-leave 回到主屏';

# ── 3. 光标与擦除 ─────────────────────────────────────────────────
is at(3, 7), "\e[3;7H", 'at 输出 1 起的行列定位';
is at(1, 1), "\e[1;1H", 'at 首格定位';
is erase-line, "\e[K", 'erase-line 擦到行尾';
is erase-down, "\e[J", 'erase-down 擦到屏末';

# ── 4. 行式输入 ───────────────────────────────────────────────────
is read-line(:reader(-> { 'hello' })), 'hello', '注入读行器优先';
is read-line(:reader(-> { Any })), 'q', 'EOF 默认返回 q';
is read-line(:reader(-> { Any }), :eof('EOF')), 'EOF', 'EOF 返回值可定制';
is read-line(:reader(-> { 42 })), '42', '非 Str 结果转成 Str';

done-testing;
