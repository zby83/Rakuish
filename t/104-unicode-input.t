use Test;

# 104-unicode-input.t —— Ctrl-X 符号输入模式（1.2.0 / ADR-0079 / V-383）
#
# 不经 TTY：直接构造 input-class 字段，覆盖——
#   · 符号表：精确名、小写回退、前导反斜杠、未知名、名字清单
#   · 进入模式：当前行暂存、缓冲区变 `\`、光标停在行尾
#   · 接受：插入字符到原光标处并恢复原行；未知名字退回字面量 `\name`
#   · 取消：Esc / Ctrl-C / 再按 Ctrl-X（edit-unicode-cancel）原样恢复
#   · 空名字接受等同取消；掩码输入拒绝进入
#   · decode-keyname 在模式内的键名改写（Enter/Tab/Esc/Ctrl-C/Ctrl-X/可打印字符）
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
    is $cli.decode-keyname("\t"), 'unicode-accept', 'Tab → unicode-accept';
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

done-testing;
