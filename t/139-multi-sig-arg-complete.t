use Test;
use Rakuish::REPL::ArgComplete;
use Rakuish::REPL::Session;

# t/139 —— 多重载函数参数补全（1.44.0 / ADR-0099 / V-449、V-450）
#
# A：参数补全的多候选合并与位置占位挑选（1.44.0 范围）。
# 注：symbol-snapshot items 的 `sig` 仍为首候选签名；`sigs` 全量列表字段由 1.45.0 / ADR-0100 增加。
# 仓库约定：平铺断言、不用 subtest、done-testing。

# ── 1. ArgComplete 纯函数：多签名位置挑选与具名并集（V-449）──────────────
{
    my @mix-sigs = (
        '(Int $a, Bool :$alpha, Bool :$common --> Int)',
        '(Str $s, Num $t, Bool :$beta, Bool :$common --> Str)',
        '(:$gamma --> Bool)',
    ).List;

    my Int $sig-of-calls  = 0;
    my Int $sigs-of-calls = 0;
    my &mix-sig  = -> Str $n { $sig-of-calls++; $n eq 'unknown-fn' ?? '' !! '(FALLBACK $fb --> Str)' };
    my &mix-sigs = -> Str $n {
        $sigs-of-calls++;
        $n eq 'mix' ?? @mix-sigs.List !! ().List;
    };

    is-deeply arg-completions('mix(', 'mix('.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix($a', 'mix(:alpha', 'mix(:common', 'mix(:beta', 'mix(:gamma'),
        '多签名空参位：位置取首签名 $a，具名按跨签名首现顺序合并且 :common 只出现一次';
    is $sig-of-calls, 0, 'sigs-of 给出有效列表时不调用 &sig-of 单签名兜底';
    is $sigs-of-calls, 1, '一次 arg-completions 只调用一次 sigs-of（不按候选参数重复查表）';

    is-deeply arg-completions('mix(1, ', 'mix(1, '.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(1, $t', 'mix(1, :alpha', 'mix(1, :common', 'mix(1, :beta', 'mix(1, :gamma'),
        '第 2 位置跳过只有 1 个位置参数的第 1 签名，取第 2 签名的 $t';

    is-deeply arg-completions('mix(1, 2, ', 'mix(1, 2, '.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(1, 2, :alpha', 'mix(1, 2, :common', 'mix(1, 2, :beta', 'mix(1, 2, :gamma'),
        '超出所有签名位置参数个数时不硬塞占位，只给未写具名参数';

    is-deeply arg-completions('mix(:alpha(1), ', 'mix(:alpha(1), '.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(:alpha(1), $a', 'mix(:alpha(1), :common', 'mix(:alpha(1), :beta', 'mix(:alpha(1), :gamma'),
        '已写具名参数不占位置序号（仍给 $a），且已写的 :alpha 被排除';

    is-deeply arg-completions('mix(common=>1, ', 'mix(common=>1, '.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(common=>1, $a', 'mix(common=>1, :alpha', 'mix(common=>1, :beta', 'mix(common=>1, :gamma'),
        'fatarrow 写法 common=>1 也记入已写具名（位置序号仍从 0 起）';

    is-deeply arg-completions('mix(:', 'mix(:'.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(:alpha', 'mix(:beta', 'mix(:common', 'mix(:gamma'),
        ': 前缀分支对跨签名具名并集排序去重';
    is-deeply arg-completions('mix(:be', 'mix(:be'.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(:beta',), '具名前缀 :be 在多签名并集中只命中 :beta';
    is-deeply arg-completions('mix(:!c', 'mix(:!c'.chars, &mix-sig, :sigs-of(&mix-sigs)).List,
        ('mix(:!common',), ':! 否定前缀在多签名并集中命中 :!common';

    my &dup-sigs = -> Str $n {
        ('(Int $x, :$p)', '(Int $x, :$p)', 'no-paren', '', '(Str $y, Int $z, :$q)').List
    };
    is-deeply arg-completions('dup(1, ', 'dup(1, '.chars, &mix-sig, :sigs-of(&dup-sigs)).List,
        ('dup(1, $z', 'dup(1, :p', 'dup(1, :q'),
        'sigs-of 列表去重并滤掉空串/无括号项后再做位置与具名合并';

    # 回退与旧调用兼容
    my $fb-text = '(Int $only, Bool :$opt --> Int)';
    my &fb-sig = -> Str $n { $fb-text };
    is-deeply arg-completions('fb(', 'fb('.chars, &fb-sig, :sigs-of(-> Str $n { ().List })).List,
        ('fb($only', 'fb(:opt'), 'sigs-of 返回空列表时回退 &sig-of 单签名';
    is-deeply arg-completions('fb(', 'fb('.chars, &fb-sig, :sigs-of(-> Str $n { ('', 'no-paren', Nil).List })).List,
        ('fb($only', 'fb(:opt'), 'sigs-of 只返回垃圾/无括号项时回退 &sig-of';
    is-deeply arg-completions('fb(', 'fb('.chars, &fb-sig, :sigs-of(-> $n { Nil })).List,
        ('fb($only', 'fb(:opt'), 'sigs-of 返回未定义值（Nil）时回退 &sig-of';
    is-deeply arg-completions('fb(', 'fb('.chars, &fb-sig, :sigs-of(-> $n { die 'broken sigs source' })).List,
        ('fb($only', 'fb(:opt'), 'sigs-of 抛异常时 try 兜底回退 &sig-of（按键路径不炸）';
    is-deeply arg-completions('fb(', 'fb('.chars, &fb-sig).List,
        ('fb($only', 'fb(:opt'), '不传 :sigs-of 的旧三参调用行为保持 1.43.0 原样';

    my $one-text = '(Int $x, Int $y, Bool :$opt --> Int)';
    my &one-sig  = -> Str $n { $one-text };
    my &one-sigs = -> Str $n { ($one-text,).List };
    for 'f(', 'f(1, ', 'f(:opt(1), ', 'f(:o', 'f(:!o' -> $ln {
        is-deeply arg-completions($ln, $ln.chars, &one-sig, :sigs-of(&one-sigs)).List,
            arg-completions($ln, $ln.chars, &one-sig).List,
            "单元素 sigs-of 与不传 sigs-of 结果完全一致：$ln";
    }

    # 不接管边界在多签名模式下保持不变
    for '! mix(', 'mix("abc', q{mix('ab}, 'mix($va', 'mix([1, ', 'mix({a => ',
        'mix(1)', 'mix(1 + (2', 'unknown-fn(' -> $ln {
        is arg-completions($ln, $ln.chars, &mix-sig, :sigs-of(&mix-sigs)).elems, 0,
            "多签名模式下不接管片段仍返回空：$ln";
    }
    is arg-completions('mix(', 0, &mix-sig, :sigs-of(&mix-sigs)).elems, 0, '光标在 0 位不接管';
    ok arg-completions('mix(', 4, &mix-sig, :sigs-of(&mix-sigs)) ~~ List, 'arg-completions 返回类型为 List';
}

# ── 2. 引擎 Session：CORE 多签名池、零内省、snapshot 兼容、遮蔽（V-450）──
{
    my $cold = Rakuish::REPL::Session.new(:minimal(True));
    is $cold.symbol-generation, 0, '新会话初始 symbol-generation 为 0';
    is $cold.completions('substr(', 'substr('.chars).List.grep(*.starts-with('substr($')).elems, 0,
        '未预热时 substr( 不给位置占位（按键路径不内省多签名）';
    is $cold.completions('substr("abc", ', 'substr("abc", '.chars).List.grep(*.starts-with('substr("abc", $')).elems, 0,
        '未预热时 substr("abc", 不给第二位置占位';
    is $cold.completions('open(', 'open('.chars).List.grep(*.starts-with('open($')).elems, 0,
        '未预热时 open( 不给位置占位';
    is $cold.symbol-generation, 0, '冷会话多次多重载参数补全后 symbol-generation 仍为 0';

    my $s = Rakuish::REPL::Session.new(:minimal(True));
    $s.warm-symbol-cache;
    is-deeply $s.completions('substr(', 'substr('.chars).List, ('substr($s',),
        '预热后 substr( 给首位置占位 $s';
    is-deeply $s.completions('substr("abc", ', 'substr("abc", '.chars).List, ('substr("abc", $f',),
        '预热后 substr("abc", 跨签名给第二位置占位 $f（首签名 (str $s) 没有第二位）';
    is-deeply $s.completions('substr("abc", 1, ', 'substr("abc", 1, '.chars).List, ('substr("abc", 1, $c',),
        '预热后 substr("abc", 1, 跨签名给第三位置占位 $c';
    is-deeply $s.completions('open(', 'open('.chars).List, ('open($path',),
        'open( 跳过 ("-", |c) 空位置候选，命中 ($path, |c) 给 $path';
    is-deeply $s.completions('map(', 'map('.chars).List, ('map(&code',),
        '单候选 map( 仍给 &code（不受多重载池影响）';
    is-deeply $s.completions('join(', 'join('.chars).List, ('join($sep',),
        '预热后 CORE join( 单签名给 $sep（供第 3 节 use 同名遮蔽对照）';

    my Int $gw = $s.symbol-generation;
    $s.completions('substr(', 'substr('.chars);
    $s.completions('substr("abc", 1, ', 'substr("abc", 1, '.chars);
    $s.completions('open(', 'open('.chars);
    is $s.symbol-generation, $gw, '多次多重载参数补全后 symbol-generation 不变（只读内存）';

    my %snap = $s.symbol-snapshot;
    is %snap<items>.map({ .keys.sort.join(',') }).unique.join('|'), 'kind,name,sig,sigs,source',
        'symbol-snapshot items 字段为 kind,name,sig,sigs,source（1.45.0 增加 sigs 列表）';
    my %substr-it = %snap<items>.first(*<name> eq 'substr').Hash;
    is %substr-it<sig>, '(str $s)',
        'symbol-snapshot 中 substr 的 sig 仍是首候选 (str $s)';
    ok %substr-it<sigs> ~~ List && %substr-it<sigs>.elems > 1 && %substr-it<sigs>[0] eq '(str $s)',
        'symbol-snapshot 中 substr 的 sigs 为含全部候选的列表且首元素等于 sig';
    ok %substr-it<sig>.contains('$s') && !%substr-it<sig>.contains('$f'),
        'substr 的 sig 不含 $f，证明补全出的 $f 来自多签名池而非 sig 字段';

    ok $s.eval-line(q[sub substr(Int $mine-only, Bool :$custom = False) { $mine-only }]).ok,
        '声明会话自定义 sub substr 遮蔽 CORE substr';
    is-deeply $s.completions('substr(', 'substr('.chars).List, ('substr($mine-only', 'substr(:custom'),
        '会话 sub substr 遮蔽 CORE 多签名：只给会话声明的 $mine-only 与 :custom';
    is $s.completions('substr(1, ', 'substr(1, '.chars).List.grep(*.starts-with('substr(1, $')).elems, 0,
        '会话 sub 遮蔽后第二位置不再出现 CORE 的 $f/$c（不伪造 overload）';

    my $ms = Rakuish::REPL::Session.new(:minimal(True));
    ok $ms.eval-line(q[multi sub m-poly(Int $xi) { $xi }]).ok, '第一格声明 multi sub m-poly(Int $xi)';
    ok $ms.eval-line(q[multi sub m-poly(Str $xs, Int $yi) { 42 }]).ok, '第二格声明 multi sub m-poly(Str $xs, Int $yi)';
    is-deeply $ms.completions('m-poly(', 'm-poly('.chars).List, ('m-poly($xs',),
        '会话跨格 multi sub 在 @.decls 中按 sub: 键只存最后一条：参数补全只对应最后一条声明';
    is-deeply $ms.completions('m-poly("a", ', 'm-poly("a", '.chars).List, ('m-poly("a", $yi',),
        '会话跨格 multi sub 的第二位置按最后一条声明给 $yi';
}

# ── 3. 引擎 Session：`use` 导入多签名池与遮蔽优先级（V-450）──────────────
{
    my $mod-dir  = $*TMPDIR.IO.add('rakuish-t139-' ~ $*PID ~ '-' ~ (now.Int * 1000 + (1000.rand.Int)));
    $mod-dir.mkdir;
    my $mod-file = $mod-dir.add('T139Multi.rakumod');
    $mod-file.spurt(q:to/MOD/);
unit module T139Multi;
multi sub pick-item(Int $id, Bool :$zeta) is export { $id }
multi sub pick-item(Str $s, Int $n, Bool :$alpha) is export { $s }
sub join(Str $glue, Int $only-use) is export { $glue }
MOD

    my $us = Rakuish::REPL::Session.new(:minimal(True));
    my $mdir-raku = $mod-dir.Str.subst('\\', '/', :g);
    ok $us.eval-line("use lib '$mdir-raku';").ok, "会话 use lib 临时目录 $mdir-raku 成功";
    ok $us.eval-line('use T139Multi;').ok, '会话 use T139Multi 成功（成功收尾已自动收集导出签名）';
    is-deeply $us.completions('pick-item(', 'pick-item('.chars).List,
        ('pick-item($id', 'pick-item(:zeta', 'pick-item(:alpha'),
        'use 导入的多重载 sub 立即补全：位置取首候选 $id，具名按候选顺序给 :zeta 再 :alpha';
    is-deeply $us.completions('pick-item(1, ', 'pick-item(1, '.chars).List,
        ('pick-item(1, $n', 'pick-item(1, :zeta', 'pick-item(1, :alpha'),
        'use 导入的多重载第 2 位置跳过单参首候选给 $n（来自第二候选 (Str $s, Int $n, ...)）';
    is-deeply $us.completions('pick-item(:', 'pick-item(:'.chars).List,
        ('pick-item(:alpha', 'pick-item(:zeta'),
        'use 导入的多重载 : 前缀给出跨候选合并排序的 :alpha、:zeta';

    my %usnap = $us.symbol-snapshot;
    my %pi-it = %usnap<items>.first(*<name> eq 'pick-item').Hash;
    is %pi-it<sig>, '(Int $id, Bool :$zeta)',
        'use 多重载在 symbol-snapshot 的 sig 仍是首候选（单签名文本不变）';
    is %pi-it<source>, 'use', 'pick-item 在 symbol-snapshot 的 source 仍为 use';
    is %pi-it<kind>, 'sub', 'pick-item 在 symbol-snapshot 的 kind 仍为 sub';

    ok $us.eval-line('use JSON::Fast;').ok, 'use JSON::Fast 成功';
    is-deeply $us.completions('from-json(', 'from-json('.chars).List,
        ('from-json($text', 'from-json(:immutable', 'from-json(:allow-jsonc'),
        'from-json( 仍按原单候选签名给 $text、:immutable、:allow-jsonc';

    # 注：同一词法域里「会话 sub 与 use 导入同名」在 Raku 里恒为 Redeclaration 编译错误，
    # 因此 use 分支的遮蔽契约验证合法的「use 导入遮蔽 CORE 同名函数」（join 在 CORE-SUB-NAMES 内）。
    is-deeply $us.completions('join(', 'join('.chars).List, ('join($glue',),
        '遮蔽优先级 use 多签名 > CORE：use 导入的 join 覆盖 CORE join，只给 $glue';
    my %j-it = %usnap<items>.first(*<name> eq 'join').Hash;
    is %j-it<source>, 'use', '被 use 遮蔽的 join 在 symbol-snapshot 中 source 为 use';
    is %j-it<sig>, '(Str $glue, Int $only-use)', '被 use 遮蔽的 join 在 symbol-snapshot 中 sig 为导入签名';

    # 清理临时模块源码（precomp 缓存留在系统临时目录，随 TMPDIR 生命周期回收）
    try { $mod-file.unlink if $mod-file.f; $mod-dir.rmdir if $mod-dir.d }
}

done-testing;
