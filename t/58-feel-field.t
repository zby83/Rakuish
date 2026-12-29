use Test;

# 58-feel-field.t —— HlField 渲染管线与交互动作（0.100.0 / ADR-0034；0.101.0 / ADR-0035）
# 追加：逐词接受（V-283）、补全候选建议来源（V-284）。
#
# 不经 TTY：直接构造 input-class 字段 + 桩 provider，覆盖——
#   · 灰字建议渲染（V-277）与宽度不变式（strip 后宽度 == display-width）
#   · accept-suggestion（整句接受 / 无建议退化为右移）
#   · Ctrl-R 循环历史检索（V-281：查询态保持、到头回绕、其它编辑复位）
#   · ShiftTab 候选菜单（V-279；1.4.0：竖排高亮、滚动、计数、原位重画）
#   · 语义标记进渲染（V-280：错误色段）
#   · 掩码输入不给建议 / 不给菜单
#   · Tab 两段式补全与菜单键映射（1.4.0）
#
# ⚠ marks 列表元素必须是标量包 Hash（[$h]）——`[ %(...) ]` 会被 Array
# 字面量展平成 Pair（t/57 头注有记）。

use Rakuish::REPL::Keymap;
use Rakuish::REPL::Chrome;

sub strip-ansi(Str $s --> Str) {
    $s.subst(:g, / \e '[' <[0..9;]>* 'm' /, '')
}

my $W = 40;

# 桩 provider：不依赖 Shell / Session
my &get-completions = -> $line, $pos {
    $line.substr(0, $pos) eq 'op' ?? ('open ', 'open-data ', 'open-db ') !! ()
};
my &get-marks = -> $line {
    $line eq 'lss' ?? [ %(start => 0, end => 3, kind => 'command') ] !! ()
};
my $cli = make-cli(:&get-completions, :&get-marks);
ok $cli.defined, 'make-cli 构造成功';

sub fresh-field(:$mask --> Any) {
    my %o = :display-width($W), :field-start(0);
    %o<mask> = $mask if $mask.defined;
    $cli.input-class.new(|%o)
}

# ── 1. 灰字建议渲染（V-277）────────────────────────────────────────
{
    my $f = fresh-field;
    $f.do-edit('insert-string', 'say "hel');
    my $r = $f.visible-input-field-string;
    nok $r.contains('world'), '无历史时无建议';

    $cli.add-history('say "hello world"');
    $r = $f.visible-input-field-string;
    ok $r.contains('lo world"'), '建议后缀出现在渲染里';
    ok $r.contains(%CLR<gray>), '建议用灰色';
    is strip-ansi($r).chars, $W,
        '宽度不变式：strip 后可见宽度 == display-width';
    like strip-ansi($r), / 'say "hel' .* 'lo world"' /,
        '建议紧跟内容段之后';

    # 整句接受
    $f.do-edit('accept-suggestion');
    is $f.buffer.contents, 'say "hello world"', 'accept-suggestion 插入整句';
}

# ── 2. accept 退化（V-277）─────────────────────────────────────────
{
    my $f = fresh-field;
    $f.do-edit('insert-string', 'abc');
    $f.do-edit('accept-suggestion');           # 无建议
    is $f.buffer.contents, 'abc', '无建议时插入 nothing';
    is $f.insert-cursor.pos, 3, '无建议时退化为右移一格（已在行尾则不动）';
}

# ── 3. Ctrl-R 循环历史检索（V-281）─────────────────────────────────
{
    $cli.add-history('say "one"');
    $cli.add-history('say "two"');
    $cli.add-history('say "three"');
    my $f = fresh-field;
    $f.do-edit('insert-string', 'say');
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "three"', '首按 → 最近的匹配';
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "two"', '连按 → 更旧的匹配';
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "one"', '再按 → 更旧';
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "hello world"', '继续走向更旧';
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "three"', '到头回绕到最近';

    # 其它编辑复位查询态：从新缓冲区重新开始
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', 'say "t');
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "three"', '查询态复位后以新缓冲区为查询串';

    # 空缓冲区 = 匹配一切（最近优先）
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('history-search');
    is $f.buffer.contents, 'say "three"', '空查询按最近历史走';
}

# ── 4. 候选菜单（V-279；1.4.0 竖排高亮）────────────────────────────
{
    my $f = fresh-field;
    $f.do-edit('insert-string', 'op');
    my $menu = $f.do-edit('complete-list');
    ok $menu.contains("\r\n"), '菜单与输入区之间换行';
    ok $menu.contains('open-data'), '菜单含候选 open-data';
    ok $menu.contains('open-db'), '菜单含候选 open-db';
    my $plain = strip-ansi($menu);
    ok $plain.contains('1/3'), '底部有 n/total 计数';
    ok $plain ~~ / '❯ ' .* 'open' /, '首项高亮';
    is $plain.comb('❯').elems, 1, '同一屏只有一个高亮项';

    # 导航：下一项 / 上一项，循环
    my $next = strip-ansi($f.do-edit('menu-next'));
    ok $next.contains('2/3'), 'Tab/↓ 移到第二项并更新计数';
    my $prev = strip-ansi($f.do-edit('menu-prev'));
    ok $prev.contains('1/3'), 'ShiftTab/↑ 回绕到第一项';

    # Enter 插入高亮项并关闭
    $f.do-edit('menu-next');
    $f.do-edit('menu-accept');
    is $f.buffer.contents, 'open-data ', 'Enter 插入高亮项（保留尾随空格）';
    is $f.do-edit('menu-next'), '', '菜单关闭后导航动作无效';

    # Esc/Ctrl-C 关闭且不改输入
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', 'op');
    $f.do-edit('complete-list');
    $f.do-edit('menu-cancel');
    is $f.buffer.contents, 'op', 'Esc 关闭菜单且不改输入';

    # 空候选：无输出（此时菜单已关）
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', 'zz');
    is $f.do-edit('complete-list'), '', '无候选时菜单为空串';
}

# ── 5. 语义标记进渲染（V-280）──────────────────────────────────────
{
    my $f = fresh-field;
    $f.do-edit('insert-string', 'lss');
    my $r = $f.visible-input-field-string;
    ok $r.contains(%CLR<red>), '错误态段上红色';
    is strip-ansi($r).chars, $W, '标记不破坏宽度不变式';
}

# ── 6. 掩码输入（密码）────────────────────────────────────────────
{
    my $f = fresh-field(:mask('*'));
    $f.do-edit('insert-string', 'say "hel');
    my $r = $f.visible-input-field-string;
    nok $r.contains('world'), '掩码输入无建议';
    is $f.do-edit('complete-list'), '', '掩码输入无菜单';
}

# ── 7. 键绑定（V-277/V-279/V-281/V-283 接线）────────────────────────
{
    my Int $n = bind-interaction-keys($cli);
    ok $n >= 5, "交互键绑定成功（$n 个，含 Alt-CursorRight 逐词接受）";
}

# ── 8. 逐词接受建议（V-283 / ADR-0035）──────────────────────────────
{
    my $f = fresh-field;
    $f.do-edit('insert-string', 'say hello wor');
    $cli.add-history('say hello world again');
    $f.visible-input-field-string;               # 刷新建议
    $f.do-edit('accept-suggestion-word');
    is $f.buffer.contents, 'say hello world',
       '第一次 Alt-→ 吞前导空白+第一个词（ld → world）';
    $f.visible-input-field-string;               # 重算剩余建议
    $f.do-edit('accept-suggestion-word');
    is $f.buffer.contents, 'say hello world again',
       '第二次 Alt-→ 吞下一个词（ again）';
    $f.visible-input-field-string;
    $f.do-edit('accept-suggestion-word');
    is $f.buffer.contents, 'say hello world again',
       '无建议时 Alt-→ 不吞键';
}

# ── 9. 补全候选作为建议来源（V-284）──────────────────────────────────
{
    # 用独立 cli（桩 provider 对 op 给候选，且该行不在历史里）
    my &gc = -> $l, $p { $l eq 'op' ?? ('open-data ', 'open-db ') !! () };
    my &gm = -> $l { () };
    my $c2 = make-cli(:get-completions(&gc), :get-marks(&gm));
    my $f = $c2.input-class.new(:display-width($W), :field-start(0));
    $f.do-edit('insert-string', 'op');
    my $r = $f.visible-input-field-string;
    # 1.50.8 / nushell 架构：非 live 模式灰字建议**只查历史，不查补全候选**
    # （输入线程永远不发 RPC）。候选只在 live 模式（后台缓存）或用户按 Tab
    # 开正式菜单时出现。这里确认非 live 模式不再同步调 GET-COMPLETIONS。
    nok $r.contains('en-data'), '非 live 模式灰字建议不再同步调补全候选（输入线程零 RPC）';
    # 宽度不变式仍要守住（即使没有灰字建议）
    is strip-ansi($r).chars, $W, '无灰字建议时仍守住宽度不变式';
}

# ── 10. Tab 两段式补全与菜单键映射（1.4.0）──────────────────────────
{
    my &gc = -> $l, $p {
        my $t = $l.substr(0, $p);
        $t eq 'op'   ?? ('open ', 'open-data ', 'open-db ') !!
        $t eq 'open' ?? ('open ', 'open-data ', 'open-db ') !!
        $t eq 'cd'   ?? ('cd ',) !!
        $t eq '~/p'  ?? ('~/pkg/',) !!
        $t eq '$x.'  ?? ('$x.foo',) !!
        ()
    };
    my $c = make-cli(:get-completions(&gc));
    my $f = $c.input-class.new(:display-width($W), :field-start(0));

    # 多候选：先补最长公共前缀；再按无进展 → 打开菜单
    $f.do-edit('insert-string', 'op');
    $f.do-edit('smart-complete');
    is $f.buffer.contents, 'open', 'Tab 先补最长公共前缀';
    my $m = strip-ansi($f.do-edit('smart-complete'));
    ok $m.contains('1/3'), '无进展时 Tab 打开菜单';

    # 菜单打开时按键重映射
    # 1.51.2 / nushell 架构修正：菜单打开时 Enter = menu-accept（接受高亮项），
    # 菜单关闭时 Enter = 提交求值。1.50.8 错改成「Enter 永远提交」，导致用户
    # 按 Tab 选命令后回车不接受高亮项、直接提交空行。
    is $c.decode-keyname("\r"), 'menu-accept', '菜单打开时 Enter → menu-accept';
    is $c.decode-keyname("\t"), 'menu-next', 'Tab → menu-next';
    is $c.decode-keyname("\e"), 'menu-cancel', 'Esc → menu-cancel';
    is $c.decode-keyname("\x03"), 'menu-cancel', 'Ctrl-C → menu-cancel';
    nok $c.decode-keyname('a').defined, '可打印字符交给插入';
    $f.do-edit('menu-cancel');

    # 单候选：直接插入（命令带尾随空格）
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', 'cd');
    $f.do-edit('smart-complete');
    is $f.buffer.contents, 'cd ', '单候选直接插入命令（带尾随空格）';

    # 目录保留尾随 /
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', '~/p');
    $f.do-edit('smart-complete');
    is $f.buffer.contents, '~/pkg/', '目录候选保留尾随 /';

    # 方法/变量不加空格
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', '$x.');
    $f.do-edit('smart-complete');
    is $f.buffer.contents, '$x.foo', '方法候选不加空格';
}

# ── 11. 菜单显示过滤控制字符（安全）────────────────────────────────
{
    my &gc = -> $l, $p { $l.substr(0, $p) eq 'r' ?? ("\e[31mred ",) !! () };
    my $c = make-cli(:get-completions(&gc));
    my $f = $c.input-class.new(:display-width($W), :field-start(0));
    $f.do-edit('insert-string', 'r');
    my $out = $f.do-edit('complete-list');
    nok $out.contains("\e[31m"), '候选里的 ANSI 控制序列不进入渲染';
    ok strip-ansi($out).contains('red'), '其余字符正常显示';
    $f.do-edit('menu-cancel');
}

done-testing;
