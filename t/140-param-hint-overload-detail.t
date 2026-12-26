use Test;
use Rakuish::REPL::ArgComplete;
use Rakuish::REPL::Session;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Chrome;
use Rakuish::Eval;

# t/140 —— P2 B/C/D：提示条当前参数高亮、snapshot sigs/菜单 (+N)/Ctrl-G 循环重载、
#          参数候选类型/默认值详情（1.45.0 / ADR-0100 / V-451…V-454）
#
# 仓库约定：平铺断言、不用 subtest、done-testing。

sub strip-a(Str $s --> Str) {
    $s.subst(/ \e \[ [ \d | ';' | '?' ]* \w /, '', :g).subst(/\r/, '', :g)
}

sub disp-w($f, Str $s --> Int) {
    my Int $w = 0;
    for $s.comb -> $ch { $w += ($f.char-width($ch) // 1) }
    $w
}

# 取提示条里黄色高亮段的纯文本（%CLR<yellow> = \e[33m，后接 %CLR<gray> = \e[90m）
sub hl-text(Str $s --> Str) {
    my $m = $s.match(/ \e \[ 33m (.*?) \e \[ 90m /);
    $m.defined ?? $m[0].Str !! ''
}

sub span-text(Str $text, Int $s, Int $e --> Str) {
    ($s >= 0 && $e > $s) ?? $text.substr($s, $e - $s) !! ''
}

# ── 1. ArgComplete 纯函数：参数元数据与区间（B/D 基础）────────────────────
{
    my $s1 = '(Int $x, Bool :$all = False, Str :$sep = "," --> Int)';
    my @info = param-segments-info($s1).List;
    is @info.elems, 3, 'param-segments-info 解析出 1 个位置 + 2 个具名参数';
    is @info[0]<bare>, 'x', '参数 0 bare 为 x';
    is @info[0]<type>, 'Int', '参数 0 类型 Int';
    is @info[0]<default>, '', '参数 0 无默认值';
    is @info[0]<detail>, 'Int', '参数 0 detail 仅类型';
    is @info[0]<named>, False, '参数 0 非具名';
    is @info[1]<detail>, 'Bool = False', '具名参数带默认值 detail 为「类型 = 默认值」';
    is @info[1]<cand>, ':all', '具名参数 cand 为 :all';
    is @info[2]<default>, '","', '默认值字符串里的逗号被保留不切段';
    is @info[2]<detail>, 'Str = ","', '字符串默认值进入 detail';
    is $s1.substr(@info[0]<start>, @info[0]<end> - @info[0]<start>), 'Int $x',
        'start..end 覆盖「类型+参数名」且不含默认值（位置）';
    is $s1.substr(@info[1]<start>, @info[1]<end> - @info[1]<start>), 'Bool :$all',
        'start..end 覆盖「类型+参数名」且不含默认值（具名）';

    my $multi-ws = "(Int\n  \$a,\n Str :\$b --> Str)";
    my $mw-clean = $multi-ws.subst(/\s+/, ' ', :g).subst(:g, /<:Cc>/, '').trim;
    my @mw = param-segments-info($multi-ws).List;
    is @mw.elems, 2, '多空白/换行签名解析出 2 个参数';
    is $mw-clean.substr(@mw[0]<start>, @mw[0]<end> - @mw[0]<start>), 'Int $a',
        '归一化后偏移仍对准参数文本（0）';
    is $mw-clean.substr(@mw[1]<start>, @mw[1]<end> - @mw[1]<start>), 'Str :$b',
        '归一化后偏移仍对准参数文本（1）';

    my @skip = param-segments-info('(*@rest, $real, *:%opts, :$ok, |c --> Mu)').List;
    is @skip.elems, 2, '吞参与 capture 段不进参数元数据（位置序号与补全一致）';
    is @skip[0]<cand>, '$real', '跳过后第一个位置参数是 $real';
    is @skip[1]<cand>, ':ok', '无类型具名参数 cand 归一为 :ok';
    is @skip[1]<detail>, '', '无类型无默认值 detail 为空串';

    my @only-def = param-segments-info('($a = 42)').List;
    is @only-def[0]<detail>, '= 42', '只有默认值没有类型时 detail 为「= 默认值」';

    my @long = param-segments-info('(Str $s = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ" --> Str)').List;
    ok @long[0]<default>.chars <= 32 && @long[0]<default>.ends-with('...'),
        '超长默认值截断到 <=32 字符';
    ok @long[0]<detail>.chars <= 40, 'detail 总长 <=40 字符';

    my $sg = '(Int $x, Str $y = "a", Bool :$loud = False, Bool :$long-opt = False --> Str)';
    my $clean = $sg.subst(/\s+/, ' ', :g).trim;
    sub span-sub(Str $sig, Int $idx, Str $seg --> Str) {
        my $c = $sig.subst(/\s+/, ' ', :g).trim;
        my @sp = active-param-span($sig, $idx, $seg).List;
        @sp.elems == 2 ?? $c.substr(@sp[0], @sp[1] - @sp[0]) !! ''
    }
    is span-sub($sg, 0, ''), 'Int $x', 'active-param-span 第 0 位置给 Int $x';
    is span-sub($sg, 1, ''), 'Str $y', 'active-param-span 第 1 位置给 Str $y（不含 = "a"）';
    is active-param-span($sg, 2, '').elems, 0, '超出位置参数个数不高亮';
    is active-param-span($sg, -1, '').elems, 0, '负位置序号不高亮';
    is span-sub($sg, 0, ':loud'), 'Bool :$loud', ':name 具名段按名字匹配（与位置序号无关）';
    is span-sub($sg, 0, ':!loud'), 'Bool :$loud', ':!name 剥掉 ! 后匹配同名具名参数';
    is span-sub($sg, 0, ':long'), 'Bool :$long-opt', ':na 前缀匹配第一个同名前缀具名参数';
    is span-sub($sg, 0, ':long-opt'), 'Bool :$long-opt', '精确匹配优先于前缀匹配';
    is active-param-span($sg, 0, ':').elems, 0, '只敲了 : 空名时不高亮位置参数';
    is active-param-span($sg, 0, ':nope').elems, 0, '未知具名参数不高亮位置参数';

    my @mix = ('(Int $x, Bool :$all = False --> Int)', '(Str $s, Num :$ratio --> Str)').List;
    my &sigs-of = -> Str $n { $n eq 'mix' ?? @mix.List !! ().List };
    is param-candidate-detail('mix($x', :sigs-of(&sigs-of)), 'Int', '参数候选 $x 给详情 Int';
    is param-candidate-detail('mix(1, $s', :sigs-of(&sigs-of)), 'Str', '跨签名按 cand 找到 $s 详情 Str';
    is param-candidate-detail('mix(:all', :sigs-of(&sigs-of)), 'Bool = False', '参数候选 :all 给类型+默认值';
    is param-candidate-detail('mix(:!all', :sigs-of(&sigs-of)), 'Bool = False', ':!all 候选同样匹配 $all 详情';
    is param-candidate-detail('mix(1, :ratio', :sigs-of(&sigs-of)), 'Num', '具名无默认值给类型 Num';
    is param-candidate-detail('mix($unknown', :sigs-of(&sigs-of)), '', '签名里没有的参数占位返回空';
    is param-candidate-detail('mix(', :sigs-of(&sigs-of)), '', '空调用位不是参数候选返回空';
    is param-candidate-detail('mix ', :sigs-of(&sigs-of)), '', '尾随空白候选不挂参数详情';
    is param-candidate-detail('other(:all', :sigs-of(&sigs-of)), '', 'sigs-of 空列表返回空';
    is param-candidate-detail('mix(:all', :sigs-of(-> $n { die 'broken' })), '', 'sigs-of 抛异常被 try 兜底返回空';
    is param-candidate-detail('mix(:all'), '', '不传 sigs-of 时返回空';
}

# ── 2. 引擎 Session：symbol-snapshot 带 sigs 列表且零按键内省（C / V-452）──
{
    my $s = Rakuish::REPL::Session.new(:minimal(True));
    ok $s.eval-line(q[sub u-one(Int $a, Str :$b = 'x') { $a }]).ok, '声明用户 sub u-one 成功';
    ok $s.eval-line(q[class UT { has Int $.v }]).ok, '声明用户类型 UT 成功';
    ok $s.eval-line('use JSON::Fast;').ok, 'use JSON::Fast 成功';

    my %snap1 = $s.symbol-snapshot;
    my %snap2 = $s.symbol-snapshot;
    is (%snap2<gen> // 0).Int, (%snap1<gen> // 0).Int, '符号未变时重复取快照 gen 不变';
    my @its = %snap1<items>.List;
    ok @its.elems > 50, '快照 items 非空';
    is @its.map({ .keys.sort.join(',') }).unique.join('|'), 'kind,name,sig,sigs,source',
        '快照所有 item 键集合恰为 kind,name,sig,sigs,source';
    is @its.grep({ .<sigs> !~~ Positional }).elems, 0, '所有 item 的 sigs 都是列表';

    my %sub-it = @its.first(*<name> eq 'substr').Hash;
    ok %sub-it<sigs>.elems > 1, 'CORE 多重载 substr 的 sigs 有多个候选';
    is %sub-it<sigs>[0], %sub-it<sig>, 'substr sigs 首元素与 sig 一致';
    is %sub-it<sig>, '(str $s)', 'substr 的 sig 仍是首候选 (str $s)';

    my %u-it = @its.first(*<name> eq 'u-one').Hash;
    is %u-it<sigs>.elems, 1, '用户 sub 的 sigs 是单元素列表';
    is %u-it<sigs>[0], %u-it<sig>, '用户 sub 的 sigs[0] 等于 sig';

    my %t-it = @its.first(*<name> eq 'UT').Hash;
    is %t-it<kind>, 'type', 'UT 的 kind 为 type';
    is %t-it<sig>, '', 'UT 的 sig 为空串';
    is %t-it<sigs>.elems, 0, 'type 的 sigs 为空列表';

    my %fj = @its.first(*<name> eq 'from-json').Hash;
    ok %fj<sigs>.elems >= 1 && %fj<sigs>[0] eq %fj<sig>, 'use 导入 sub 的 sigs 非空且首元素等于 sig';

    my Int $g0 = $s.symbol-generation;
    $s.completions('substr("a", ', 'substr("a", '.chars);
    $s.completions('u-one(:', 'u-one(:'.chars);
    is $s.symbol-generation, $g0, '多重载参数补全后 symbol-generation 不变（零按键内省）';

    # 经 v2 JSON 协议跨进程序列化后 sigs 仍是字符串数组
    my IO::Path $libdir = $*CWD.add('lib');
    my $client = Rakuish::Eval::Client.new(:lib($libdir));
    $client.start;
    my %ws = $client.symbol-snapshot;
    $client.shutdown;
    my @wi = (%ws<items> // ()).List;
    my @wsub = @wi.grep({ ($_<name> // '') eq 'substr' });
    ok @wsub.elems >= 1 && @wsub[0]<sigs> ~~ Positional && @wsub[0]<sigs>.elems > 1
        && @wsub[0]<sigs>[0] eq @wsub[0]<sig>,
        '经 v2 symbols 帧 JSON 往返后 substr 的 sigs 完整且首元素等于 sig';
}

# ── 3. 父侧 Keymap：symbol-sigs / 菜单 (+N) / 参数详情列（C/D）──────────
{
    my @ms-sigs = ('(Int $x --> Int)', '(Str $s, Int $n --> Str)', '(Str $s, Int $n, Bool :$b = True --> Str)').List;
    my @items;
    @items.push(%( name => 'msub', kind => 'sub', sig => '(Int $x --> Int)', sigs => @ms-sigs, source => 'core' ));
    @items.push(%( name => 'single-fn', kind => 'sub', sig => '(Str $name, Bool :$loud = False --> Str)', source => 'user' ));
    @items.push(%( name => 'p2cfg', kind => 'sub',
        sig => '(Int $port = 8080, Bool :$tls = False --> Str)',
        sigs => ['(Int $port = 8080, Bool :$tls = False --> Str)', '(Str $host, Int $port, Num :$timeout = 1.5 --> Str)'],
        source => 'user' ));
    @items.push(%( name => 'SubTy', kind => 'type', sig => '', sigs => [], source => 'user' ));
    set-symbol-table(@items);

    is symbol-sig('msub'), '(Int $x --> Int)', 'symbol-sig 仍返回首候选 sig';
    is symbol-sigs('msub').List, @ms-sigs, 'symbol-sigs 返回全部 3 个候选签名';
    is symbol-sigs('single-fn').List, ('(Str $name, Bool :$loud = False --> Str)',),
        '缺 sigs 键的旧格式 item 回退为单元素 sigs 列表';
    is symbol-sigs('SubTy').List.elems, 0, 'type（sigs 空且无 sig）symbol-sigs 为空列表';
    is candidate-sig('msub'), '(+2) (Int $x --> Int)', '多重载菜单签名前缀标 (+2)';
    is candidate-sig('single-fn'), '(Str $name, Bool :$loud = False --> Str)',
        '缺 sigs 的单签名菜单签名不带 (+0)，与 1.43.0 逐字节一致';

    # sig 不变仅 sigs 变：指纹必须感知并更新
    set-symbol-table([
        %( name => 'msub', kind => 'sub', sig => '(Int $x --> Int)', sigs => ['(Int $x --> Int)', '(Str $s --> Str)'] ),
    ]);
    is candidate-sig('msub'), '(+1) (Int $x --> Int)', '仅 sigs 变化（sig 不变）也会刷新父侧缓存与 (+N)';

    set-symbol-table(@items);
    is candidate-param-detail('p2cfg(:tls'), 'Bool = False', '菜单参数详情 :tls 给 Bool = False';
    is candidate-param-detail('p2cfg(:!tls'), 'Bool = False', '菜单参数详情 :!tls 同样命中';
    is candidate-param-detail('p2cfg($port'), 'Int = 8080', '菜单参数详情 $port 取首个非空详情';
    is candidate-param-detail('p2cfg($host'), 'Str', '跨签名参数候选 $host 给 Str';
    is candidate-param-detail('p2cfg(1, $port'), 'Int = 8080', '参数候选按 cand 匹配（忽略已写位置序号），取首个非空 detail';
    is candidate-param-detail('p2cfg($unknown'), '', '未知参数占位不给详情';
    is candidate-param-detail('p2cfg'), '', '纯函数名候选不给参数详情';
    is candidate-param-detail('SubTy(:v'), '', 'kind=type 的同名参数样式不挂参数详情';

    # 菜单绘制：参数候选右列显示类型/默认值，插入串保持纯候选
    my $pc-line = 'p2cfg(:t';
    my @pc-cands = arg-completions($pc-line, $pc-line.chars, -> Str $n { '' },
        :sigs-of(-> Str $n { $n eq 'p2cfg' ?? [
            '(Int $port = 8080, Bool :$tls = False --> Str)',
            '(Str $host, Int $port, Num :$timeout = 1.5 --> Str)',
        ].List !! ().List })).List;
    is @pc-cands.grep(* eq 'p2cfg(:timeout').elems + @pc-cands.grep(* eq 'p2cfg(:tls').elems, 2,
        'arg-completions 返回的插入串仍是纯 :timeout / :tls 候选';

    my &gc = -> $l, $p { @pc-cands.List };
    my $cli = make-cli(:get-completions(&gc), :get-marks(-> $l { () }));
    my $f = $cli.input-class.new(:display-width(100), :field-start(0));
    $f.do-edit('insert-string', $pc-line);
    my $m = strip-a($f.do-edit('complete-list'));
    ok $m.contains('Bool = False') && $m.contains('Num = 1.5'),
        "菜单右列显示参数类型/默认值详情（实测：{$m.lines.map(*.trim).join(' | ')}）";
    my Int $maxw = 0;
    for $m.lines -> $ln { my $w = disp-w($f, $ln); $maxw = $w if $w > $maxw }
    ok $maxw <= 100, "带详情菜单每行宽度 <= 终端宽度（实测 $maxw）";
    $f.do-edit('menu-accept');
    ok @pc-cands.grep(* eq $f.buffer.contents).elems == 1,
        "菜单 Enter 插入的是纯参数候选串（实测：{$f.buffer.contents}）";
    $f.do-edit('menu-cancel');

    # 菜单绘制多重载函数名候选显示 (+2)，插入纯函数名
    my &gc2 = -> $l, $p { ('msub', 'p2cfg') };
    my $cli2 = make-cli(:get-completions(&gc2), :get-marks(-> $l { () }));
    my $f2 = $cli2.input-class.new(:display-width(100), :field-start(0));
    $f2.do-edit('insert-string', 'm');
    my $m2 = strip-a($f2.do-edit('complete-list'));
    ok $m2.contains('(+2)') && $m2.contains('(+1)'), '菜单里 msub 与 p2cfg 分别显示 (+2) 与 (+1)';
    $f2.do-edit('menu-accept');
    is $f2.buffer.contents, 'msub', '多重载菜单接受后插入纯函数名 msub（不含 (+2) 与签名）';
}

# ── 4. 提示条 B（高亮当前参数）与 C（Ctrl-G 循环重载）──────────────────
{
    my @ms-sigs = ('(Int $x --> Int)', '(Str $s, Int $n --> Str)', '(Str $s, Int $n, Bool :$b = True --> Str)').List;
    my @items;
    @items.push(%( name => 'msub', kind => 'sub', sig => '(Int $x --> Int)', sigs => @ms-sigs, source => 'core' ));
    @items.push(%( name => 'single-fn', kind => 'sub', sig => '(Str $name, Bool :$loud = False --> Str)', source => 'user' ));
    set-symbol-table(@items);

    my %d0 = signature-hint-detail('msub(1, ', 'msub(1, '.chars);
    is %d0<count>, 3, 'signature-hint-detail 报告 3 个重载';
    is %d0<index>, 0, '默认 overload 0 对应 index 0';
    ok %d0<text>.starts-with('msub (Int $x --> Int)') && %d0<text>.ends-with(' (1/3)'),
        '多重载提示文本带 (1/3) 序号后缀';
    is span-text(%d0<text>, %d0<start>, %d0<end>), '', 'sig0 只有 1 个位置参数，第 2 位置不强行高亮';
    my %d1 = signature-hint-detail('msub(1, ', 'msub(1, '.chars, :overload(1));
    is span-text(%d1<text>, %d1<start>, %d1<end>), 'Int $n',
        'signature-hint-detail overload 1 在第 2 位置高亮 Int $n';
    my %dn = signature-hint-detail('single-fn(:lo', 'single-fn(:lo'.chars);
    is span-text(%dn<text>, %dn<start>, %dn<end>), 'Bool :$loud',
        'signature-hint-detail 具名 :lo 段高亮 Bool :$loud';
    is signature-hint-detail('msub(', 5, :overload(-1))<index>, 2, '负 overload 取模回绕到最后一条重载';
    is signature-hint('single-fn(', 'single-fn('.chars), 'single-fn (Str $name, Bool :$loud = False --> Str)',
        'signature-hint 包装返回纯文本（无序号后缀，与 1.43.0 一致）';
    is signature-hint('customfn(', 'customfn('.chars, :sig-of(-> Str $n { '(Int $zz)' })), 'customfn (Int $zz)',
        '注入 :sig-of 时 signature-hint 只按单签名处理（兼容旧测试）';

    my $cli = make-cli(:get-completions(-> $l, $p { ('msub', 'single-fn') }), :get-marks(-> $l { () }));
    bind-interaction-keys($cli);
    sub fresh-f() { $cli.input-class.new(:display-width(100), :field-start(0)) }

    {
        my $f = fresh-f();
        $f.do-edit('insert-string', 'msub(');
        my $h1 = $f.do-edit('sig-help');
        ok $h1.contains("\r\n") && strip-a($h1).contains('msub (Int $x --> Int) (1/3)'),
            '多重载第 1 次 Ctrl-G 画第 1 条重载并带 (1/3)';
        is hl-text($h1), 'Int $x', 'B：第 1 次提示黄色高亮当前参数 Int $x（不含外层括号）';
        ok strip-a($h1).contains('msub('), '提示条下方输入行完整重画';

        my $h2 = $f.do-edit('sig-help');
        ok $h2.starts-with("\e[1A\r\e[J") && strip-a($h2).contains('(2/3)'),
            '多重载第 2 次 Ctrl-G 先上移清旧提示再画 (2/3)（行数账本自洽）';
        is hl-text($h2), 'Str $s', 'B：第 2 次提示在 msub( 位置高亮 sig1 的第 1 个参数 Str $s';

        my $h3 = $f.do-edit('sig-help');
        ok strip-a($h3).contains('(3/3)') && strip-a($h3).contains('Bool :$b'), '第 3 次 Ctrl-G 显示 (3/3) 含 :b';
        is hl-text($h3), 'Str $s', 'B：第 3 次提示在 msub( 位置高亮 sig2 的第 1 个参数 Str $s';

        my $h4 = $f.do-edit('sig-help');
        ok strip-a($h4).contains('(1/3)'), '第 4 次 Ctrl-G 循环回绕到 (1/3)';
        is hl-text($h4), 'Int $x', '回绕后高亮区间也回到第 1 条重载';

        # 光标/输入变化后重置循环，从 (1/3) 重新起算
        my $c = $f.do-edit('insert-string', '1, ');
        ok $c.starts-with("\e[1A\r\e[J") && !$c.contains("\r\n"), '循环中途敲字先干净收起提示条';
        my $h-next = $f.do-edit('sig-help');
        ok strip-a($h-next).contains('(1/3)'), '换到新参数位后重新从 (1/3) 开始循环';
        # msub(1,  在第 2 位置：overload 0 无第二位置，按 Ctrl-G 切到 overload 1 应高亮 Int $n
        my $h-next2 = $f.do-edit('sig-help');
        is hl-text($h-next2), 'Int $n', 'msub(1,  下切到第 2 重载时高亮其第 2 个位置参数 Int $n';
    }

    {
        # 具名段高亮随重载切换各自匹配（sig0/sig1 没有 :b 时不高亮，切到 sig2 高亮 Bool :$b）
        my $f = fresh-f();
        $f.do-edit('insert-string', 'msub(:b');
        my $n1 = $f.do-edit('sig-help');
        is hl-text($n1), '', '当前重载 sig0 无 :b 时不误高亮其它参数';
        $f.do-edit('sig-help');
        my $n3 = $f.do-edit('sig-help');
        is hl-text($n3), 'Bool :$b', '切到含 :b 的第 3 条重载后高亮 Bool :$b';
        my $mv = $f.do-edit('move-char-back');
        ok $mv.starts-with("\e[1A\r\e[J") && !$mv.contains("\r\n"), '移动光标先收掉多重载提示条';
    }

    {
        # 单签名保持开关语义（即便敲了具名段，第一次高亮，第二次收起）
        my $f = fresh-f();
        $f.do-edit('insert-string', 'single-fn(');
        my $o1 = $f.do-edit('sig-help');
        is hl-text($o1), 'Str $name', '单签名第 1 次 Ctrl-G 高亮 Str $name';
        my $o2 = $f.do-edit('sig-help');
        ok $o2.starts-with("\e[1A\r\e[J") && !$o2.contains("\r\n") && !strip-a($o2).contains('Str $name'),
            '单签名同位置第 2 次 Ctrl-G 收起提示条（不循环）';
    }

    {
        # 多重载与菜单互斥
        my $f = fresh-f();
        $f.do-edit('insert-string', 'msub(');
        my $m = $f.do-edit('complete-list');
        ok strip-a($m).contains('1/2'), '先开菜单正常';
        my $h = $f.do-edit('sig-help');
        ok $h.contains("\r\e[J") && strip-a($h).contains('(1/3)') && !strip-a($h).contains('1/2  '),
            '菜单开着按 Ctrl-G 收掉菜单改画签名提示';
        my $m2 = $f.do-edit('complete-list');
        ok strip-a($m2).contains('1/2') && !strip-a($m2).contains('(1/3)'), '提示条开着开菜单收掉提示条';
        $f.do-edit('menu-cancel');
    }

    set-symbol-table([]);
}

done-testing;
