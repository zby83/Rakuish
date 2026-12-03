use Test;

# 104-unicode-input.t —— Ctrl-X 符号输入模式（1.2.0 / ADR-0079 / V-383）
#
# 不经 TTY：直接构造 input-class 字段，覆盖——
#   · 符号表：精确名、小写回退、前导反斜杠、未知名、名字清单
#   · 进入模式：当前行暂存、缓冲区变 `\`、光标停在行尾
#   · 接受：插入字符到原光标处并恢复原行；未知名字退回字面量 `\name`
#   · 取消：Esc / Ctrl-C / 再按 Ctrl-X（edit-unicode-cancel）原样恢复
#   · 空名字接受等同取消；掩码输入拒绝进入
#   · decode-keyname 在模式内的键名改写（Enter/Tab/ShiftTab/Esc/Ctrl-C/Ctrl-X/可打印字符）
#   · 符号名补全菜单（1.5.0 / V-393）：Tab 两段式、ShiftTab 全表、菜单内收窄
#   · make-cli 重置模式，符号输入态不跨行

use Rakuish::REPL::Keymap;
use Rakuish::REPL::UnicodeInput;

sub strip-ansi(Str $s --> Str) {
    $s.subst(:g, / \e '[' <[0..9;]>* 'm' /, '')
}

# ── 1. 符号表 ─────────────────────────────────────────────────────
is symbol-char('in'),       '∈',  'in → ∈';
is symbol-char('notin'),    '∉',  'notin → ∉';
is symbol-char('subseteq'), '⊆',  'subseteq → ⊆';
is symbol-char('smile'),    '😄', 'smile → 😄';
is symbol-char('\in'),      '∈',  '允许前导反斜杠';
is symbol-char('  in  '),   '∈',  '允许首尾空白';
is symbol-char('Gamma'),    'Γ',  '精确名优先（大写 Γ）';
is symbol-char('gamma'),    'γ',  '小写名（γ）';
is symbol-char('GAMMA'),    'γ',  '精确失败后小写回退';
is symbol-char('nope'),     '',   '未知名字返回空串';
ok symbol-names.elems > 100, '符号表有一百条以上';
ok set(<in notin union smile alpha Gamma>) ⊆ symbol-names.Set,
    '名字清单包含各类代表项';

# `help unicode` 的分类视图必须覆盖总表且不重不漏（新增符号忘归类时报警）。
my @grouped = SYMBOL-GROUPS.map({ |.value }).List;
is @grouped.elems, %SYMBOLS.elems, '分类条目总数等于符号表';
is @grouped.unique.elems, @grouped.elems, '分类里没有重复名字';
ok @grouped.Set == symbol-names.Set, '分类并集等于名字清单';

# ── 2. 进入 / 接受：插回原光标 ────────────────────────────────────
my $cli = make-cli;
ok $cli.defined, 'make-cli 构造成功';

sub fresh(:$mask --> Any) {
    my %o = :display-width(40), :field-start(0);
    %o<mask> = $mask if $mask.defined;
    $cli.input-class.new(|%o)
}

{
    my $f = fresh;
    $f.do-edit('insert-string', 'say ');
    is $f.insert-cursor.pos, 4, '前置文本光标在行尾';

    ok $f.edit-unicode-input, 'Ctrl-X 进入符号输入模式';
    is $f.buffer.contents, '\\', '缓冲区换成单个反斜杠';
    is $f.insert-cursor.pos, 1, '光标停在反斜杠之后';
    ok strip-ansi($f.visible-input-field-string).contains('\\'),
        '模式内渲染就是 `\`（不走代码着色）';

    $f.do-edit('insert-string', 'notin');
    $f.do-edit('unicode-accept');
    is $f.buffer.contents, 'say ∉', '接受后插入字符';
    is $f.insert-cursor.pos, 5, '光标落在插入字符之后';
}

# 行中间进入：恢复时光标必须回到原位，而不是行尾
{
    my $f = fresh;
    $f.do-edit('insert-string', 'abc');
    $f.do-edit('move-char-back');
    is $f.insert-cursor.pos, 2, '光标移到行中';

    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'alpha');
    $f.do-edit('unicode-accept');
    is $f.buffer.contents, 'abαc', '字符插在原光标处';
    is $f.insert-cursor.pos, 3, '光标在插入字符之后';
}

# ── 3. 未知名字 / 空名字 ──────────────────────────────────────────
{
    my $f = fresh;
    $f.do-edit('insert-string', 'x');
    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'nope');
    $f.do-edit('unicode-accept');
    is $f.buffer.contents, 'x\\nope', '未知名字退回字面量 \name';
    is $f.insert-cursor.pos, 6, '字面量整体插回';
}

{
    my $f = fresh;
    $f.do-edit('insert-string', 'ab');
    $f.do-edit('unicode-input');
    $f.do-edit('unicode-accept');
    is $f.buffer.contents, 'ab', '空名字接受等同取消';
    is $f.insert-cursor.pos, 2, '光标回到原位';
}

# ── 4. 取消 ───────────────────────────────────────────────────────
{
    my $f = fresh;
    $f.do-edit('insert-string', 'abc');
    $f.do-edit('move-char-back');
    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'zzz');
    $f.do-edit('unicode-cancel');
    is $f.buffer.contents, 'abc', '取消后原行一字不差';
    is $f.insert-cursor.pos, 2, '取消后光标回到原位';
}

# ── 5. 掩码输入拒绝进入 ──────────────────────────────────────────
{
    my $f = fresh(:mask('*'));
    nok $f.edit-unicode-input, '密码行不能进入符号输入模式';
    is $f.buffer.contents, '', '密码行缓冲区不被改写';
}

# ── 6. decode-keyname：模式内只放行接受/取消/编辑键 ──────────────
{
    my $f = fresh;
    $f.do-edit('insert-string', 'ab');
    $f.do-edit('unicode-input');

    is $cli.decode-keyname("\r"), 'unicode-accept', 'Enter → unicode-accept';
    is $cli.decode-keyname("\t"), 'Ctrl-I', 'Tab 交给 keymap → smart-complete';
    is $cli.decode-keyname(Pair.new('ShiftTab', True)), 'ShiftTab',
        'ShiftTab 交给 keymap → complete-list';
    is $cli.decode-keyname("\x1b"), 'unicode-cancel', 'Esc → unicode-cancel';
    is $cli.decode-keyname(chr(3)), 'unicode-cancel', 'Ctrl-C → unicode-cancel';
    is $cli.decode-keyname(chr(24)), 'unicode-cancel', '再按 Ctrl-X → unicode-cancel';
    is $cli.decode-keyname(chr(127)), 'Backspace', 'Backspace 保留给编辑名字';
    is $cli.decode-keyname(chr(8)), 'Ctrl-H', 'Ctrl-H（另一种退格编码）同样保留';
    is $cli.decode-keyname(Pair.new('CursorLeft', True)), 'CursorLeft',
        '左右方向键保留给编辑名字';
    is $cli.decode-keyname(Pair.new('CursorUp', True)), 'ignore',
        '上下方向键（历史）被吞掉，不换字段';
    nok $cli.decode-keyname('a').defined, '可打印字符照旧走插入';

    $f.do-edit('unicode-cancel');
    is $cli.decode-keyname(chr(3)), 'Ctrl-C', '退出模式后 Ctrl-C 恢复中断语义';
}

# ── 7. 模式不跨行：make-cli / 新一次 prompt 都会清态 ─────────────
{
    my $f = fresh;
    $f.do-edit('insert-string', 'z');
    $f.do-edit('unicode-input');
    make-cli();
    is $cli.decode-keyname(chr(3)), 'Ctrl-C',
        'make-cli 重置符号输入态（不跨行残留）';
}

# ── 8. 符号名补全菜单（1.5.0 / V-393）──────────────────────────────
{
    my $f = fresh;
    $f.do-edit('insert-string', 'say ');
    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'a');

    # 多个前缀命中：Tab 打开「名字 + 字符」菜单
    my Str $m = strip-ansi($f.do-edit('smart-complete'));
    ok $m.contains('alpha'), 'Tab 打开符号名菜单';
    ok $m.contains('α'), '菜单带字符预览';
    ok $m.contains('1/'), '菜单底部有 n/total 计数';
    ok $m ~~ / '❯ ' .* 'alpha' /, '首项高亮';

    # ↑/↓ 导航 + Enter：插入高亮符号（and → ∧）
    $f.do-edit('menu-next');
    $f.do-edit('menu-accept');
    is $f.buffer.contents, 'say ∧', 'Enter 插入高亮符号';
    is $f.insert-cursor.pos, 5, '光标落在符号之后';

    # 唯一前缀：Tab 直接插入，不弹菜单
    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'alp');
    my Str $direct = $f.do-edit('smart-complete');
    nok strip-ansi($direct).contains('❯'), '唯一前缀不弹菜单';
    is $f.buffer.contents, 'say ∧α', '唯一前缀直接补成完整符号';

    # ShiftTab：空查询列出全部名字
    $f.do-edit('unicode-input');
    my Str $all = strip-ansi($f.do-edit('complete-list'));
    ok $all.contains('Gamma'), 'ShiftTab 空查询列出符号表（首屏）';
    ok $all.contains("1/{symbol-names().elems}"),
        '全表计数等于名字总数';

    # 菜单内继续敲字：菜单不关，按新查询就地收窄
    my Str $n1 = strip-ansi($f.do-edit('insert-string', 'a'));
    ok $n1.contains('alpha'), '敲字后菜单按前缀收窄';
    is $f.buffer.contents, '\\a', '敲的字进入查询缓冲区';
    my Str $n2 = strip-ansi($f.do-edit('insert-string', 'l'));
    ok $n2.contains('1/1'), '继续敲字收窄到唯一候选';
    $f.do-edit('insert-string', 'p');
    $f.do-edit('menu-accept');
    is $f.buffer.contents, 'say ∧αα', '收窄后 Enter 插入 alpha';

    # Esc 只关菜单，仍在符号输入模式；再 Esc 才退出
    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'g');
    $f.do-edit('complete-list');
    $f.do-edit('menu-cancel');
    is $f.buffer.contents, '\\g', 'Esc 关闭菜单但留在符号输入模式';
    $f.do-edit('unicode-cancel');
    is $f.buffer.contents, 'say ∧αα', '再次 Esc 取消模式、原行不变';
}

# ── 9. decode-keyname：符号菜单内的导航/选中/关闭 ─────────────────
{
    my $f = fresh;
    $f.do-edit('unicode-input');
    $f.do-edit('insert-string', 'a');
    $f.do-edit('complete-list');

    is $cli.decode-keyname("\t"), 'menu-next', 'Tab → menu-next';
    is $cli.decode-keyname(Pair.new('ShiftTab', True)), 'menu-prev',
        'ShiftTab → menu-prev';
    is $cli.decode-keyname("\r"), 'menu-accept', 'Enter → menu-accept';
    is $cli.decode-keyname("\x1b"), 'menu-cancel', 'Esc → menu-cancel';
    is $cli.decode-keyname(chr(24)), 'unicode-cancel',
        '菜单内 Ctrl-X 直接退出模式';
    nok $cli.decode-keyname('a').defined, '可打印字符照旧走插入';

    $f.do-edit('menu-cancel');
    $f.do-edit('unicode-cancel');
    is $cli.decode-keyname("\t"), 'Ctrl-I', '退出模式后 Tab 恢复普通补全';
}

done-testing;
