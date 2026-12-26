use Test;
use Rakuish::REPL::ArgComplete;
use Rakuish::REPL::Session;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Chrome;
use Terminal::ANSIParser;

# t/138 —— 普通函数参数补全、菜单签名标签与显式签名提示（1.43.0 / ADR-0098 / V-446…V-448）
#
# 仓库约定：平铺断言、不用 subtest、done-testing。
# 注意：含 Hash 的列表用 @items.push(%(...)) 逐个装；含 $ 的代码片段用单引号/q[...] 防插值。

sub strip-a(Str $s --> Str) {
    $s.subst(/ \e \[ [ \d | ';' | '?' ]* \w /, '', :g).subst(/\r/, '', :g)
}

sub disp-w($f, Str $s --> Int) {
    my Int $w = 0;
    for $s.comb -> $ch { $w += ($f.char-width($ch) // 1) }
    $w
}

# ── 1. ArgComplete 纯函数：签名参数解析（V-446）──────────────────────
{
    my %p = parse-sig-params('(Int $x, Bool :$all = False, :%opts, :&cb --> Int)');
    is-deeply %p<pos>.List, ('$x',), '签名解析：位置参数只收 $x';
    my @nc = %p<named>.map(*<cand>).List;
    ok @nc.grep(* eq ':all') && @nc.grep(* eq ':opts') && @nc.grep(* eq ':&cb'),
        '签名解析：具名参数 :$all/:%opts/:&cb 归一';
    is @nc.elems, 3, '签名解析：:all/:opts/:&cb 共 3 个具名候选';

    my %d = parse-sig-params(q{(Str $p = 'a,b;c', Int :$max-depth = 5 --> Str)});
    is-deeply %d<pos>.List, ('$p',), '默认值含逗号与分号不切错位置参数';
    ok %d<named>.map(*<cand>).grep(* eq ':max-depth'), '连字符具名参数 :max-depth 被识别';

    my %s = parse-sig-params('(*@rest, **%kw, +vals, |c, *:%opts, $real --> Mu)');
    is-deeply %s<pos>.List, ('$real',), '吞参（*@rest/**%kw/+vals）不补，只留 $real';
    is %s<named>.List.elems, 0, '吞名参数 *:%opts 与 capture 不产具名候选';

    my %w = parse-sig-params('(\what, \from)');
    is-deeply %w<pos>.List, ('$what', '$from'), 'gist 的 \\what 参数标记归一为可输入占位 $what';
}

# ── 2. ArgComplete 纯函数：调用上下文与参数补全（V-446）────────────────
{
    my %c1 = call-context('foo(1, ');
    is %c1<callee>, 'foo', 'call-context 识别被调函数 foo';
    is %c1<arg-index>, 1, '逗号后位置序号 arg-index 为 1';

    my %c2 = call-context('foo(:opt(1), ');
    is %c2<callee>, 'foo', '具名值括号 :opt( 不被当成被调函数';
    is %c2<arg-index>, 0, '具名参数段不占位置序号';
    ok %c2<used><opt>, '已写具名参数记入 used';

    is call-context("foo('x(y', ")<callee>, 'foo', '字符串里的左括号不扰乱调用栈';
    is call-context('if (').elems, 0, 'if ( 控制流括号不算调用上下文';
    is call-context('my ($a').elems, 0, 'my ($a 无紧贴标识符的括号不算调用';
    is call-context('outer(unknown(')<callee>, 'unknown',
        '内层未知调用不被外层参数补全穿透（callee 保持 unknown）';

    my $sig = '(Int $x, Int $y, Bool :$opt, Str :$mode --> Bool)';
    my &sf = -> $n { $n eq 'foo' ?? $sig !! '' };
    my @e = arg-completions('foo(', 'foo('.chars, &sf).List;
    is @e[0], 'foo($x', 'foo( 首候选是第一个位置参数占位 $x';
    ok @e.grep(* eq 'foo(:opt') && @e.grep(* eq 'foo(:mode'), 'foo( 同时给出未写具名参数';

    is-deeply arg-completions('foo(:mo', 'foo(:mo'.chars, &sf).List, ('foo(:mode',),
        ':mo 前缀过滤到 :mode';
    ok arg-completions('foo(:!', 'foo(:!'.chars, &sf).List.grep(* eq 'foo(:!opt'),
        ':! 否定形态给出 :!opt 候选';

    my @used = arg-completions('foo(:opt(1), ', 'foo(:opt(1), '.chars, &sf).List;
    is @used[0], 'foo(:opt(1), $x', '已写具名后下一个位置参数仍是 $x（具名不占位置序号）';
    is @used.grep(* eq 'foo(:opt(1), :opt').elems, 0, '已写过的 :opt 不再出现';

    is arg-completions("foo('a,b', ", "foo('a,b', ".chars, &sf)[0], "foo('a,b', \$y",
        '参数值字符串里的逗号不切段（第二位置给 $y）';
    is arg-completions("foo('abc", "foo('abc".chars, &sf).elems, 0, '字符串内部不接管（留给路径/SQL）';
    is arg-completions('foo($va', 'foo($va'.chars, &sf).elems, 0, '变量片段 $va 不接管（留给变量补全）';
    is arg-completions('foo([1, ', 'foo([1, '.chars, &sf).elems, 0, '嵌套数组字面量内部不接管';
    is arg-completions('foo(1)', 'foo(1)'.chars, &sf).elems, 0, '已闭合括号外不接管';
    is arg-completions('! foo(', '! foo('.chars, &sf).elems, 0, '! shell 行不接管';
    is arg-completions('bar(', 'bar('.chars, &sf).elems, 0, '无签名来源函数不瞎补';

    is sig-target-name('foo(1, ', 'foo(1, '.chars), 'foo', 'sig-target-name 定位调用被调名';
    is sig-target-name('x + greet', 'x + greet'.chars), 'greet', 'sig-target-name 行尾裸函数名定位';
    is sig-target-name('greet(1, )', 9), 'greet', 'sig-target-name 光标在闭括号前仍定位外层调用';
    is sig-target-name('foo(bar(1), ', 'foo(bar(1), '.chars), 'foo', '光标在内层闭括号外时定位外层调用 foo';
}

# ── 3. 引擎 Session 集成：内存签名池、零 EVAL、遮蔽优先级与来源（V-446）──
{
    my $cold = Rakuish::REPL::Session.new(:minimal(True));
    is $cold.symbol-generation, 0, '新会话初始符号代际为 0';
    is $cold.completions('substr(', 'substr('.chars).List.grep(*.starts-with('substr($')).elems, 0,
        '未预热 CORE 参数位不瞎给占位（不触发内省）';
    $cold.completions('map(', 'map('.chars);
    is $cold.symbol-generation, 0, '参数补全按键路径不触发符号收集内省（gen 不变）';

    my $s = Rakuish::REPL::Session.new(:minimal(True));
    ok $s.eval-line('my $nbase = 3').ok, '声明测试变量 $nbase 成功';
    ok $s.eval-line(q[sub p2-calc(Int $base, Int $step = 1, Bool :$double = False --> Int) { $base }]).ok,
        '声明测试 sub p2-calc 成功';

    ok $s.completions('p2-calc(', 'p2-calc('.chars).List.grep(* eq 'p2-calc($base'),
        '会话 sub p2-calc( 补出位置占位 $base';
    ok $s.completions('p2-calc(', 'p2-calc('.chars).List.grep(* eq 'p2-calc(:double'),
        '会话 sub p2-calc( 补出具名 :double';
    ok $s.completions('p2-calc(10, ', 'p2-calc(10, '.chars).List.grep(* eq 'p2-calc(10, $step'),
        '第二参数位给第二个位置参数 $step';
    my @nd = $s.completions('p2-calc(:double, ', 'p2-calc(:double, '.chars).List;
    ok @nd.grep(* eq 'p2-calc(:double, $base') && !@nd.grep(* eq 'p2-calc(:double, :double'),
        '具名参数写过后位置参数仍从 $base 起算且不重复 :double';
    is-deeply $s.completions('p2-calc(:do', 'p2-calc(:do'.chars).List, ('p2-calc(:double',),
        '会话参数前缀 :do 只给 :double';

    is-deeply $s.completions('p2-calc($n', 'p2-calc($n'.chars).List, ('p2-calc($nbase',),
        '参数位输入 $ 仍优先走变量补全，不混参数占位';

    $s.warm-symbol-cache;
    ok $s.completions('substr(', 'substr('.chars).List.grep(* eq 'substr($s'),
        '安全点预热后 CORE substr( 补出位置占位 $s';
    ok $s.completions('map(', 'map('.chars).List.grep(* eq 'map(&code'),
        'CORE map 取具体 candidate 签名补出 &code';

    my Int $g0 = $s.symbol-generation;
    $s.completions('substr(', 'substr('.chars);
    $s.completions('p2-calc(:', 'p2-calc(:'.chars);
    is $s.symbol-generation, $g0, '多次参数补全保持 symbol-generation 不变（只读内存）';

    ok $s.eval-line('use JSON::Fast;').ok, 'use JSON::Fast 成功';
    ok $s.completions('from-json(', 'from-json('.chars).List.grep(* eq 'from-json(:immutable'),
        'use 导入的 from-json 立即补出模块签名里的 :immutable';

    ok $s.eval-line(q[sub map(Int $my-special) { $my-special }]).ok, '会话自定义 sub map 声明成功';
    my @m = $s.completions('map(', 'map('.chars).List;
    ok @m.grep(* eq 'map($my-special') && !@m.grep(* eq 'map(&code'),
        '会话 sub map 按词法遮蔽优先级覆盖 CORE map 参数表';

    ok $s.completions('ls(', 'ls('.chars).List.grep(* eq 'ls(:all'),
        'DSL 函数仍优先由 DslComplete 参数目录接管（不被普通函数补全抢走）';
}

# ── 4. 父侧菜单签名列（V-447）──────────────────────────────────────
{
    my @items;
    @items.push(%( name => 'p2greet', kind => 'sub', sig => '(Int $x, Bool :$all --> Str)', source => 'user' ));
    @items.push(%( name => 'other-fn', kind => 'sub', sig => '($a, :$opt)', source => 'user' ));
    @items.push(%( name => 'map', kind => 'sub', sig => '(&code, +values)', source => 'core' ));
    @items.push(%( name => 'MyType', kind => 'type', sig => '', source => 'user' ));
    set-symbol-table(@items);

    is candidate-sig('p2greet'), '(Int $x, Bool :$all --> Str)', '菜单签名：纯函数名候选返回签名';
    is candidate-sig('say p2greet'), '(Int $x, Bool :$all --> Str)', '菜单签名：带词前前缀候选按末尾函数名匹配';
    is candidate-sig('map '), '', '带尾随空白的 Shell 命令候选不挂同名函数签名';
    is candidate-sig('p2greet(:al'), '', '参数补全候选不重复挂外层函数签名';
    is candidate-sig('$p2greet'), '', '变量候选不挂函数签名';
    is candidate-sig('x.p2greet'), '', '方法候选不挂裸函数签名';

    my &gc = -> $l, $p { ('p2greet', 'other-fn', 'ls ') };
    my $cli = make-cli(:get-completions(&gc), :get-marks(-> $l { () }));
    my $f = $cli.input-class.new(:display-width(98), :field-start(0));
    $f.do-edit('insert-string', 'p');
    my $m = strip-a($f.do-edit('complete-list'));
    ok $m.contains('p2greet') && $m.contains('(Int $x, Bool :$all --> Str)'),
        '菜单同时显示函数名与灰色签名文本';
    ok $m.contains('($a, :$opt)'), '非高亮行同样显示自己的签名';
    ok !$m.contains('map  (&code'), '命令形态候选未混挂函数签名';

    my Int $max-line-w = 0;
    for $m.lines -> $ln {
        my Int $w = disp-w($f, $ln);
        $max-line-w = $w if $w > $max-line-w;
    }
    ok $max-line-w <= 98, "菜单每行显示宽度 <= 终端宽度（实测最大 $max-line-w）";

    $f.do-edit('menu-next');
    $f.do-edit('menu-accept');
    is $f.buffer.contents, 'other-fn', '菜单接受插入的是纯候选名，签名列不污染输入缓冲';

    # 无签名符号清空后，同一批候选退回单列
    set-symbol-table([]);
    $f.do-edit('delete-to-start');
    $f.do-edit('delete-to-end');
    $f.do-edit('insert-string', 'p');
    my $m2 = strip-a($f.do-edit('complete-list'));
    ok !$m2.contains('(Int $x'), '符号表清空后菜单不再画签名列';
    $f.do-edit('menu-cancel');
}

# ── 5. 显式签名提示键（Ctrl-G / Alt-?）与提示条账本（V-448）────────────
{
    # 前面已清空符号表，这里重新装入提示测试专用表
    my @items;
    @items.push(%( name => 'p2greet', kind => 'sub', sig => '(Str $name, Bool :$loud = False --> Str)', source => 'user' ));
    @items.push(%( name => 'other-fn', kind => 'sub', sig => '($a, :$opt)', source => 'user' ));
    set-symbol-table(@items);

    my Int $gc-calls = 0;
    my &gc = -> $l, $p { $gc-calls++; ('other-fn', 'other-fn2') };
    my $cli = make-cli(:get-completions(&gc), :get-marks(-> $l { () }));
    $cli.history.push('p2greet(1)');
    bind-interaction-keys($cli);

    is $cli.keymap{'Ctrl-G'}, 'sig-help', 'Ctrl-G 绑定到 sig-help';
    is $cli.keymap{'Alt-?'}, 'sig-help', 'Alt-? 同样绑定到 sig-help';
    ok $cli.special-actions{'sig-help'}, 'sig-help 在 special-actions 白名单中';
    is $cli.decode-keyname("\x07"), 'Ctrl-G', '真实 BEL 字节解码为 Ctrl-G';
    # 用真实上游字节解析器验证 ESC+? 按下即产出 SimpleEscape（无需后续字节收尾），
    # 再按上游 start-decoder 的包装方式（'Alt-?' => 事件）过 decode-keyname。
    my @ev;
    my &p = make-ansi-parser(:emit-item(-> $x { @ev.push($x) }));
    &p(.ord) for ("\e" ~ '?').comb;
    is @ev.elems, 1, 'ESC+? 字节立即产出且仅产出 1 个解析事件（不像 ESC+/ 挂起中间字节态）';
    ok @ev[0] ~~ Terminal::ANSIParser::SimpleEscape, 'ESC+? 产出 SimpleEscape';
    is $cli.decode-keyname('Alt-?' => @ev[0]), 'Alt-?', 'SimpleEscape 包装后解码键名为 Alt-?';

    my Str $sh = signature-hint('p2greet("a", ', 'p2greet("a", '.chars);
    ok $sh.starts-with('p2greet (Str $name') && !$sh.contains("\n") && !$sh.contains("\r"),
        'signature-hint 返回单行函数签名摘要';
    is signature-hint('nosuchfn123(', 'nosuchfn123('.chars), '', '未知函数位置 signature-hint 返回空串';

    sub fresh-field() {
        $cli.input-class.new(:display-width(88), :field-start(0))
    }

    {
        my $f = fresh-field();
        $f.do-edit('insert-string', 'p2greet("a", ');
        my Int $pos0 = $f.pos;
        $gc-calls = 0;
        my $h = $f.do-edit('sig-help');
        ok $h.contains("\r\n") && strip-a($h).contains('p2greet (Str $name'),
            'sig-help 在输入行上方画出单行签名提示条';
        ok strip-a($h).contains('p2greet("a",'), '画出提示条后下方输入行内容完整重画';
        is $f.pos, $pos0, '画出提示条后字段水平虚拟光标 $.pos 不变';
        is $gc-calls, 0, 'sig-help 不调用补全 provider（零 RPC/零补全扫描）';

        my $c = $f.do-edit('insert-string', '5');
        ok $c.starts-with("\e[1A\r\e[J") && !$c.contains("\r\n"),
            '提示条后敲字先上移清回锚点行、单行重画（无多余行）';
        is $f.buffer.contents, 'p2greet("a", 5', '提示条后敲字正确插入缓冲区';
        ok !strip-a($c).contains('(Str $name'), '收掉提示条后输出中不再残留签名文本';
    }

    {
        my $f = fresh-field();
        $f.do-edit('insert-string', 'p2greet(');
        $f.do-edit('sig-help');
        my $off = $f.do-edit('sig-help');
        ok $off.starts-with("\e[1A\r\e[J") && !$off.contains("\r\n"),
            '同一位置再按一次 sig-help 开关收起提示条';
    }

    {
        my $f = fresh-field();
        $f.do-edit('insert-string', 'unknownxyz(');
        my $u = $f.do-edit('sig-help');
        ok !$u.contains("\r\n") && $f.buffer.contents eq 'unknownxyz(',
            '无缓存签名处按 sig-help 只重画输入行、不画空提示条';
    }

    {
        # 菜单与提示互斥：提示开着按 Tab 开菜单，再关菜单行数干净
        my $f = fresh-field();
        $f.do-edit('insert-string', 'p2greet(');
        $f.do-edit('sig-help');
        my $m = $f.do-edit('complete-list');
        ok strip-a($m).contains('1/2') && !strip-a($m).contains('(Str $name, Bool'),
            '提示条开着触发 complete-list 时互斥切到菜单且不残留签名提示条';
        my $mc = $f.do-edit('menu-cancel');
        ok $mc.contains("\r\e[J") && $f.buffer.contents eq 'p2greet(',
            '菜单取消后回到干净输入行且缓冲区内容未丢';
    }

    {
        # 提示条开着时其他按键（如方向键左移）先收提示条再执行原语义
        my $f = fresh-field();
        $f.do-edit('insert-string', 'p2greet(');
        $f.do-edit('sig-help');
        my $mv = $f.do-edit('move-char-back');
        ok $mv.starts-with("\e[1A\r\e[J") && $f.insert-cursor.pos == 'p2greet('.chars - 1,
            '提示条后按左移键先清提示条再移动光标';
    }

    {
        # 模拟上游 read-input 的 replace-input-field：新建字段对象再插入历史内容
        my $f1 = fresh-field();
        $f1.do-edit('insert-string', 'p2greet(');
        $f1.do-edit('sig-help');
        my $f2 = fresh-field();
        my $r = $f2.do-edit('insert-string', '1+1');
        ok $r.starts-with("\e[1A\r\e[J") && $f2.buffer.contents eq '1+1',
            '跨字段对象（replace-input-field）也能凭模块级状态清掉提示条';
    }

    {
        # 掩码输入拒绝签名提示
        my $fm = $cli.input-class.new(:display-width(80), :field-start(0), :mask('*'));
        $fm.do-edit('insert-string', 'p2greet(');
        is $fm.do-edit('sig-help'), '', '掩码输入（密码）不画签名提示';
    }

    {
        # 符号输入模式下 sig-help 不劫持按键；make-cli 重建不串提示状态
        my $fu = fresh-field();
        $fu.do-edit('unicode-input');
        is $fu.do-edit('sig-help'), '', '符号输入模式（\\）下 sig-help 静默返回空串';
        $fu.do-edit('unicode-cancel');
        is $fu.buffer.contents, '', '符号输入取消后原空行恢复';
        my $cli2 = make-cli;
        my $f3 = $cli2.input-class.new(:display-width(80), :field-start(0));
        $f3.do-edit('insert-string', '1+1');
        is $f3.do-edit('insert-string', '2').contains("\r\n"), False,
            '新建编辑器后无残留签名提示行';
    }

    set-symbol-table([]);
}

done-testing;
