use lib 'lib';
use Test;
use Rakuish::REPL::Session;
use Rakuish::REPL::Highlight;
use Rakuish::REPL::Chrome;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Continuation;

# t/136 —— 符号快照补全/着色与 marks 缓存（1.41.0 / ADR-0096 / V-437…V-441）
#
# 仓库约定：平铺断言、不用 subtest、done-testing。
# 夹具注意：含 Hash 的数组用 `@a.push(%(...))` 逐个装，避免 `[ %(…) ]` 被字面量展平成 Pair；
# `CATCH` 写在代码块内部、赋默认值再判类型，不写 `my $p = try {…}; if !$p.defined`。

sub strip-a(Str $s --> Str) { $s.subst(/ \e \[ <[0..9;]>* m /, '', :g) }

sub item-by-name($items, Str $name) {
    for $items.List -> $it {
        return $it if $it ~~ Map && ($it<name> // '').Str eq $name;
    }
    Nil
}

# ── 1. 连字符声明名补全（V-437）────────────────────────────────────────
{
    my $s = Rakuish::REPL::Session.new(:minimal(True));
    ok $s.eval-line(q[sub my-foo(Int $x) { $x }]).ok, '声明 sub my-foo 成功';
    ok $s.completions('my-fo', 5).List.grep(* eq 'my-foo'), '裸词 my-fo<Tab> 补出连字符 sub';
    ok $s.completions('&my-fo', 6).List.grep(* eq '&my-foo'), '&my-fo<Tab> 补出 &my-foo';
    ok $s.completions('say my-fo', 9).List.grep(* eq 'say my-foo'),
        '行中间前缀保留词前文本（完整替换 0..光标契约）';
    ok $s.eval-line(q[class My-Widget { }]).ok, '声明连字符 class 成功';
    ok $s.completions('My-Wid', 6).List.grep(* eq 'My-Widget'), '连字符类型名同样可补';
    ok $s.completions('ls', 2).List.grep(* eq 'ls '), '同名 Shell 命令仍首推带空格命令形态（ls ）';

    # 回归（V-437 顺带修）：签名默认值含 '{' 时，声明 src 不能截在花括号默认值里，
    # 否则下一格 prelude 重放残句导致整段编译失败。
    ok $s.eval-line(q[sub brace-def(Int $x, Str :$pat = '{a, b}') { $x }]).ok,
        '默认值含花括号的 sub 声明成功';
    my $rc = $s.eval-line('brace-def(7)');
    ok $rc.ok, '含花括号默认值的 sub 在后续格可正常调用（prelude 未被截断）';
}

# ── 2. 符号快照：CORE / 用户声明 / use 导出 / 指纹代际（V-439）────────────────
{
    my $s = Rakuish::REPL::Session.new(:minimal(True));
    is $s.symbol-generation, 0, '新会话初始符号代际为 0';
    # 按键路径只读内存：补全与标红能给出 CORE 候选，但不得触发内省 / EVAL。
    ok $s.completions('ma', 2).List.grep(* eq 'map'), '未预热即有 CORE sub map 候选（静态名单）';
    ok $s.completions('&jo', 3).List.grep(* eq '&join'), '未预热即有 &join 候选';
    ok $s.completions('spr', 3).List.grep(* eq 'sprintf'), 'sprintf 已进 CORE 候选池';
    $s.error-marks('ls /nonexistent-dir-xyz');
    is $s.symbol-generation, 0, 'completions / error-marks 按键路径不触发符号内省（gen 仍为 0）';

    # use 格完成后立刻补全与 listop 标红识别（在调 symbol-snapshot 之前断言！）。
    ok $s.eval-line('use JSON::Fast;').ok, 'use JSON::Fast 成功';
    ok $s.completions('from-js', 7).List.grep(* eq 'from-json'),
        'use 成功后未预热即补出导出 sub from-json';
    ok $s.completions('&from-js', 8).List.grep(* eq '&from-json'),
        'use 成功后 & 上下文补出 &from-json';
    is $s.error-marks('from-json arg').map({ .<kind> // '' }).grep(* eq 'command').elems, 0,
        '导入 sub 的 shell 形 listop 不被误标 command（known-name 生效）';

    my %snap1 = $s.symbol-snapshot;
    ok (%snap1<gen> // 0) >= 1, '快照 gen ≥ 1';
    my $items1 = %snap1<items>;
    is $items1.grep({ $_ !~~ Hash }).elems, 0, '快照每个 item 都是 Hash';
    my $core-map = item-by-name($items1, 'map');
    ok $core-map.defined && $core-map<kind> eq 'sub' && $core-map<source> eq 'core',
        '快照含 CORE map（kind=sub, source=core）';
    ok ($core-map<sig> // '').chars > 0, 'CORE map 内省到非空签名摘要';
    my $exp-fj = item-by-name($items1, 'from-json');
    ok $exp-fj.defined && $exp-fj<source> eq 'use' && ($exp-fj<sig> // '').chars > 0,
        '快照含 use 导出 from-json 及签名摘要';

    # 声明快照：sub 签名取自 <src> 零 EVAL，引号里的逗号/大括号不截断参数表。
    ok $s.eval-line(q[sub my-foo(Int $x, Str :$pat = '{a, b}') { $x }]).ok, '声明带默认字符串花括号签名的 sub';
    my %snap2 = $s.symbol-snapshot;
    ok (%snap2<gen> // 0).Int > (%snap1<gen> // 0).Int, '声明变化后快照 gen 递增';
    my $u = item-by-name(%snap2<items>, 'my-foo');
    ok $u.defined && $u<kind> eq 'sub' && $u<source> eq 'user', '用户 my-foo 进快照（kind=sub, source=user）';
    ok $u<sig>.contains('Int $x') && $u<sig>.contains(':$pat') && $u<sig>.contains('{a, b}'),
        '用户 sub 签名完整含位置/具名参数与默认花括号文本（未被截断）';
    my %snap3 = $s.symbol-snapshot;
    is (%snap3<gen> // 0).Int, (%snap2<gen> // 0).Int, '无变化重复取快照 gen 不变';

    ok $s.eval-line(q[class SnapBox { has Int $.v }]).ok, '声明 SnapBox 成功';
    my %snap4 = $s.symbol-snapshot;
    my $tb = item-by-name(%snap4<items>, 'SnapBox');
    ok $tb.defined && $tb<kind> eq 'type', '用户 class SnapBox 以 kind=type 进快照';

    # 失败的 use 不污染快照，也不让后续快照调用报错。
    ok !$s.eval-line('use No::Such::Module::RakuishXYZ123;').ok, '不存在的模块 use 失败（基线）';
    my %snap5 = $s.symbol-snapshot;
    nok item-by-name(%snap5<items>, 'No::Such::Module::RakuishXYZ123').defined,
        '失败模块名不以 sub 形式混入快照';
    lives-ok { $s.completions('no-such', 7) }, '失败后按键补全仍稳定不抛';
}

# ── 3. highlight-line 符号着色与不变式（V-441）─────────────────────────
{
    my %sk = 'my-foo' => 'sub', 'map' => 'sub', 'MyBox' => 'type';
    my $s = 'my-foo(MyBox, map) # my-foo';
    my $h = highlight-line($s, :sym-kinds(%sk));
    is strip-a($h), $s, '开符号表着色后 strip-ansi 恒等于原文';
    ok $h.contains(%CLR{'b-cyan'}), '已知 sub 用 b-cyan';
    ok $h.contains(%CLR{'b-green'}), '已知类型用 b-green';
    is highlight-line($s, :!color, :sym-kinds(%sk)), $s, ':!color 仍逐字节原样返回';
    is highlight-line($s, :sym-kinds(%())), highlight-line($s), '空 sym-kinds 与默认行为一致（向后兼容）';

    # 注释与字符串里的函数名不能染成函数色（词法段优先级）。
    my $c = highlight-line('my-foo "my-foo" # my-foo', :sym-kinds(%sk));
    is $c.split(%CLR{'b-cyan'}).elems - 1, 1, '函数色只出现一次（字符串与注释里的同名文本不染）';

    # 错误 @cover 优先级最高：函数名被判 command 错时用红，不叠函数色。
    my $e = highlight-line('my-foo', :sym-kinds(%sk),
                           :marks([%(start => 0, end => 6, kind => 'command')]));
    is strip-a($e), 'my-foo', '叠加错误 marks 宽度不变式';
    ok $e.contains(%CLR<red>) && !$e.contains(%CLR{'b-cyan'}), '错误红覆盖函数色';

    # 跨多样本宽度不变式（含 CJK / 未闭合引号 / 正则 / 变量）。
    my @samples = '', '1 + 1', q{say "hello"}, q{'single'}, q{# 注释 my-foo},
                 q{"未闭合 my-foo}, q{中文 my-foo 混排}, q{&my-foo(1, 2)}, q{/my-foo/};
    for @samples -> $t {
        is strip-a(highlight-line($t, :sym-kinds(%sk))), $t, "样本纯文本等价：{$t}";
    }
}

# ── 4. Keymap marks 缓存：纯光标移动零重算（V-438）──────────────────────
{
    my Int $mark-calls = 0;
    my &get-completions = -> $line, $pos { ().List };
    my &get-marks = -> $line {
        $mark-calls++;
        my @m;
        if $line.contains('bad') { @m.push(%(start => 0, end => 3, kind => 'command')) }
        @m.List;
    };
    my $cli = make-cli(:&get-completions, :&get-marks);
    my $f = $cli.input-class.new(:display-width(40), :field-start(0));
    $f.do-edit('insert-string', 'bad x');
    my $r1 = $f.visible-input-field-string;
    my Int $c0 = $mark-calls;
    ok $c0 >= 1, '首次渲染取了 marks';
    ok $r1.contains(%CLR<red>), '缓存取到的 marks 确实参与标红';

    for 0, 4, 2, 5, 1 {
        $f.insert-cursor.move-to($_);
        $f.visible-input-field-string;
    }
    is $mark-calls, $c0, '光标 5 次移动重绘，marks provider 调用次数零增长';

    $f.do-edit('insert-string', 'z');
    $f.visible-input-field-string;
    ok $mark-calls > $c0, '文本变化后重新计算 marks';

    # 续行源码变化也必须让缓存失效（跨行括号平衡依赖它）。
    my $before-cont = $mark-calls;
    Rakuish::REPL::Continuation::set-continuation('(');
    $f.visible-input-field-string;
    ok $mark-calls > $before-cont, '续行源码变化触发 marks 缓存失效';
    Rakuish::REPL::Continuation::set-continuation('');
    $f.visible-input-field-string;

    # 替换 provider 同样清缓存。
    my Int $calls2 = 0;
    my &get-marks2 = -> $line { $calls2++; ().List };
    set-marks-provider(&get-marks2);
    $f.visible-input-field-string;
    is $calls2, 1, 'set-marks-provider 换闭包后立即重算（不读旧闭包缓存）';
}

# ── 5. Keymap 父侧符号副本：渲染与清除（V-440 / V-441）──────────────────
{
    my &get-completions = -> $line, $pos { ().List };
    my &get-marks = -> $line { ().List };
    my $cli = make-cli(:&get-completions, :&get-marks);
    my @items;
    @items.push(%(name => 'my-func', kind => 'sub', sig => '($x)'));
    @items.push(%(name => 'MyType', kind => 'type', sig => ''));
    @items.push(%(name => 'ignore-me', kind => 'other'));
    set-symbol-table(@items.List);

    my $f = $cli.input-class.new(:display-width(40), :field-start(0));
    $f.do-edit('insert-string', 'my-func MyType ignore-me');
    my $r = $f.visible-input-field-string;
    ok $r.contains(%CLR{'b-cyan'} ~ 'my-func' ~ %CLR<reset>)
        && $r.contains(%CLR{'b-green'} ~ 'MyType' ~ %CLR<reset>),
        'HlField 精确给 my-func / MyType 词段上对应色';
    nok $r.contains(%CLR{'b-cyan'} ~ 'ignore-me'),
        'kind 非 sub/type 的条目不被染色';
    my Str $plain = strip-a($r);
    is $plain.chars, 40, '带符号色后可见宽度仍等于 display-width';
    ok $plain.contains('my-func MyType ignore-me'), '忽略未知 kind 后文本仍逐字符保留';

    # 清空符号表后旧色不残留（无全局陈旧缓存）。
    set-symbol-table(().List);
    my $r2 = $f.visible-input-field-string;
    nok $r2.contains(%CLR{'b-cyan'}), '符号表清空后函数色同步消失';
    nok $r2.contains(%CLR{'b-green'}), '符号表清空后类型色同步消失';
}

done-testing;
