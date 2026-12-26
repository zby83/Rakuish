#!/usr/bin/env raku
use lib 'lib';
use Test;
use Rakuish::REPL::Session;
use Rakuish::REPL::Highlight;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Parse;
use Rakuish::Eval;

# t/137 —— P1.5：前缀误红豁免 / use 完整性与零污染 / symbols 增量 / sig 缓存
# （1.42.0 / ADR-0097 / V-442…V-445）
#
# 仓库约定：平铺断言、不用 subtest、done-testing。
# 夹具在开头清理；模块目录可能带 .precomp，用递归删除；临时目录名带 PID。

sub rm-tree(IO::Path $d --> Nil) {
    return unless $d.e;
    for $d.dir -> $p {
        if $p.d && !$p.l { rm-tree($p) } else { $p.unlink }
    }
    $d.rmdir;
}

sub command-marks($s, Str $line --> Int) {
    $s.error-marks($line).map({ .<kind> // '' }).grep(* eq 'command').elems;
}

my IO::Path $libdir = $*CWD.add('lib');

# 自建带标签模块：sp-plain 只在默认导出，sp-special 只在 :sp 标签导出。
my IO::Path $mdir = $*TMPDIR.add("p15-mod-{$*PID}");
rm-tree($mdir);
$mdir.mkdir;
my Str $mname = "P15Mod{$*PID}";
$mdir.add("$mname.rakumod").spurt(
    "unit module $mname;\n" ~ q:to/MOD/);
sub sp-plain is export { 11 }
sub sp-special is export(:sp) { 22 }
MOD
CompUnit::RepositoryRegistry.use-repository(
    CompUnit::Repository::FileSystem.new(:prefix($mdir.Str)));

# ── 1. V-442 前缀误红豁免 ─────────────────────────────────────────────
{
    my @m0 = Rakuish::REPL::Highlight::error-marks(
        'my-fo',
        known-command => sub (Str $w --> Bool) { False },
        path-exists   => sub (Str $w --> Bool) { True });
    is @m0.map({ .<kind> }).grep(* eq 'command').elems, 1,
        '纯函数不传 prefix-of-known 时行尾未知首词照旧标 command（向后兼容）';

    my @m1 = Rakuish::REPL::Highlight::error-marks(
        'my-fo',
        known-command => sub (Str $w --> Bool) { False },
        path-exists   => sub (Str $w --> Bool) { True },
        prefix-of-known => sub (Str $w --> Bool) { $w eq 'my-fo' });
    is @m1.map({ .<kind> }).grep(* eq 'command').elems, 0,
        '纯函数传入 prefix-of-known 命中时豁免 command';

    my @m2 = Rakuish::REPL::Highlight::error-marks(
        'my-fo ',
        known-command => sub (Str $w --> Bool) { False },
        path-exists   => sub (Str $w --> Bool) { True },
        prefix-of-known => sub (Str $w --> Bool) { $w eq 'my-fo' });
    is @m2.map({ .<kind> }).grep(* eq 'command').elems, 1,
        '词后已敲空格（非紧贴行尾）时即使前缀命中仍标 command';

    my $s = Rakuish::REPL::Session.new(:minimal(True));
    $s.eval-line('sub my-foo(Int $x) { $x }');
    is command-marks($s, 'my-fo'), 0, '会话声明 my-foo 后行尾前缀 my-fo 不标红';
    is command-marks($s, 'my-fo arg'), 1, 'my-fo arg（未敲全已分隔）仍标 command';
    is command-marks($s, 'nosuchcmdzz999'), 1, '非已知前缀的行尾乱词仍标 command';
    is command-marks($s, 'spr'), 0, 'CORE 前缀 spr（sprintf 前缀）不标红';
    is command-marks($s, 'my-foo'), 0, '敲全后的 my-foo 本身不标 command';

    # Shell 内置命令前缀：动态挑一个前两字符不是别的命令的命令名，避免硬编码漂移。
    my @cmds = $s.shell.command-names.List.map(*.Str).List;
    my Str $p2 = '';
    for @cmds -> $c {
        next unless $c.chars >= 3;
        my Str $pre = $c.substr(0, 2);
        next if $pre eq $c || @cmds.grep(* eq $pre);
        $p2 = $pre;
        last;
    }
    if $p2.chars {
        is command-marks($s, $p2), 0, "Shell 内置命令前缀 {$p2}（敲到一半）不标红";
    } else {
        skip '未找到合适的独立 Shell 两字符前缀', 1;
    }

    $s.eval-line('use JSON::Fast;');
    is command-marks($s, 'from-js'), 0, 'use 导入 sub 的行尾前缀 from-js 不标红';
    my Int $g0 = $s.symbol-generation;
    $s.error-marks('from-j');
    is $s.symbol-generation, $g0, '前缀豁免判定只读内存（symbol-generation 不变）';
}

# ── 2. V-443 失败 use 零污染与语句边界 ────────────────────────────────
{
    my Str $bad = "No::Such::ZZZ{$*PID}";
    my $s = Rakuish::REPL::Session.new(:minimal(True));
    my $r1 = $s.eval-line("use $bad; say 42");
    my $r2 = $s.eval-line('1 + 1');
    nok $r1.ok, '含未知模块的混合格本格失败';
    ok $r2.ok, '混合格失败后下一格 1+1 正常编译执行（存量污染 bug 回归）';
    is $s.decls.grep({ .<key>.contains($bad) }).elems, 0, '失败的 use 未留在 @.decls';

    my $r3 = $s.eval-line("use $bad;");
    my $r4 = $s.eval-line('2 + 3');
    nok $r3.ok, '纯未知模块 use 失败';
    ok $r4.ok, '纯失败 use 后下一格仍正常执行';

    my $s2 = Rakuish::REPL::Session.new(:minimal(True));
    $s2.eval-line('use JSON::Fast;');
    $s2.eval-line("use $bad; say 1");
    my $keep = $s2.eval-line("from-json('[5]')[0]");
    ok $keep.ok && $keep.value == 5, '另一格失败 use 不会弄丢先前已成功导入的 JSON::Fast';
    $s2.eval-line('use JSON::Fast;');
    is $s2.decls.grep({ .<key> eq 'use:use JSON::Fast;' }).elems, 1,
        '重复写同一 use 后 @.decls 不累积重复 key';

    my $p = Rakuish::REPL::Parse.new;
    my $t1 = q[use Foo :tags<;>;];
    my $s1 = $p.use-semi-pos($t1);
    is $s1.defined ?? $t1.substr(0, $s1 + 1) !! '', $t1, 'use-semi-pos 跳过 <> 词引用里的分号';
    my $t2 = q[use Foo :opt("a;b");];
    my $s2i = $p.use-semi-pos($t2);
    is $s2i.defined ?? $t2.substr(0, $s2i + 1) !! '', $t2, 'use-semi-pos 跳过双引号里的分号';

    my $m1 = "use Foo\n    :bar;";
    is $p.scan-cell($m1)<code>, $m1, 'scan-cell 对下一行是 :形容词 的多行 use 不插分号';
    my $m2 = "use Foo\n    :bar('x'),\n    :baz;";
    is $p.scan-cell($m2)<code>, $m2, 'scan-cell 对逗号/形容词多行参数延续不插分号';
    is $p.pure-decl("use Foo :tags<;>;")<src>, $t1, 'pure-decl 对标签内含分号的 use 截取完整语句';
}

# ── 3. V-443 多行 / 带标签 use 导出收集与持久化 ──────────────────────
{
    my $sd = Rakuish::REPL::Session.new(:minimal(True));
    $sd.eval-line("use $mname;");
    ok $sd.completions('sp-pla', 6).List.grep(* eq 'sp-plain'), '默认 use 导入补出 sp-plain';
    nok $sd.completions('sp-spe', 6).List.grep(* eq 'sp-special'), '默认 use 不带入 :sp 标签的 sp-special';

    my $ml = "use $mname\n    :sp;";
    my $s = Rakuish::REPL::Session.new(:minimal(True));
    my $r1 = $s.eval-line($ml);
    ok $r1.ok && $r1.op ne 'more', '多行带标签 use 整格成功（op 非 more）';
    ok $s.completions('sp-spe', 6).List.grep(* eq 'sp-special'),
        '未预热即补出 :sp 导出的 sp-special';
    nok $s.completions('sp-pla', 6).List.grep(* eq 'sp-plain'),
        ':sp 导入不混入默认导出的 sp-plain';
    is command-marks($s, 'sp-special arg'), 0, 'sp-special arg listop 不误标 command';
    my $rc = $s.eval-line('sp-special()');
    ok $rc.ok && $rc.value == 22, '下一格调用 sp-special() 返回 22（多行 src prelude 重放正常）';
    my %snap = $s.symbol-snapshot;
    my @hit = %snap<items>.List.grep({ ($_<name> // '') eq 'sp-special' });
    ok @hit.elems == 1 && @hit[0]<source> eq 'use' && (@hit[0]<sig> // '').chars > 0,
        '快照含 sp-special（kind/sub, source=use, 带非空签名摘要）';

    my $s2 = Rakuish::REPL::Session.new(:minimal(True));
    my $mx = $s2.eval-line("use $mname\n # 注释分号 ; 不参与切分\n :sp; say 9");
    my $mc = $s2.eval-line('sp-special()');
    ok $mx.ok, '混合格多行带注释 use 本格成功';
    ok $mc.ok && $mc.value == 22, '混合格多行带注释 use 跨格重放正常且导出可见';
}

# ── 4. V-444 symbols 协议增量与跨重启安全 ────────────────────────────
{
    my $c = Rakuish::Eval::Client.new(:lib($libdir));
    $c.start;
    my %s1 = $c.symbol-snapshot;
    ok %s1<items>.List.elems > 50, '引擎启动后首次 symbols 请求返回非空全量';
    my Int $g1 = (%s1<gen> // 0).Int;
    my %s2 = $c.symbol-snapshot;
    ok (%s2<gen> // 0).Int == $g1 && %s2<items>.List.elems == 0,
        'gen 未变时 symbols 帧回相同 gen 与空 items';
    $c.eval('sub p15-restart-probe(Int $x) { $x }', :config(%()));
    my %s3 = $c.symbol-snapshot;
    ok (%s3<gen> // 0).Int > $g1 && %s3<items>.List.elems > 50,
        '声明新 sub 后 gen 递增并重新返回非空全量';
    $c.restart;
    my %s4 = $c.symbol-snapshot;
    ok %s4<items>.List.elems > 50, '引擎重启后首次请求必回非空全量（不受旧 gen 数字影响）';
    $c.shutdown;
}

# ── 5. V-445 父侧 sig 缓存与 CORE 白名单自检 ─────────────────────────
{
    Rakuish::REPL::Keymap::set-symbol-table([
        %( name => 'alpha-fn', kind => 'sub', sig => '($a)' ),
        %( name => 'BetaTy', kind => 'type', sig => '' ),
    ]);
    is Rakuish::REPL::Keymap::symbol-sig('alpha-fn'), '($a)', 'symbol-sig 返回已缓存的签名摘要';
    Rakuish::REPL::Keymap::set-symbol-table([
        %( name => 'alpha-fn', kind => 'sub', sig => '($a, $b)' ),
    ]);
    is Rakuish::REPL::Keymap::symbol-sig('alpha-fn'), '($a, $b)',
        'kind 未变但 sig 更新时缓存同步刷新（sig 纳入指纹）';
    is Rakuish::REPL::Keymap::symbol-sig('missing-one'), '', '未知名称 symbol-sig 返回空串';
    Rakuish::REPL::Keymap::set-symbol-table([
        %( name => 'weird-one', kind => 'other', sig => '($x)' ),
    ]);
    is Rakuish::REPL::Keymap::symbol-sig('weird-one'), '', '非法 kind 条目不写入 sig 缓存';
    Rakuish::REPL::Keymap::set-symbol-table([]);
    is Rakuish::REPL::Keymap::symbol-sig('alpha-fn'), '', '清空符号表后 sig 缓存同步清空';

    my Str $src = 'lib/Rakuish/REPL/Session.rakumod'.IO.slurp;
    my $m = $src.match(/ 'constant CORE-SUB-NAMES = <' (.*?) '>' /);
    ok $m.defined, '从 Session 源文件解析到 CORE-SUB-NAMES 常量';
    my @names = $m.defined ?? $m[0].Str.words.List !! [];
    is @names.elems, 101, 'CORE-SUB-NAMES 恰为 SPEC V-439 声明的 101 个名字';
    is @names.unique.elems, @names.elems, 'CORE-SUB-NAMES 内无重复名字';
    my @bad;
    for @names -> $n {
        my $o;
        { CATCH { default { $o = Nil } }; $o = ::('&' ~ $n) }
        @bad.push($n) unless $o.defined && $o ~~ Callable;
    }
    is @bad.join(','), '', '101 个 CORE 名字在当前 Rakudo 下全部解析为 Callable';
}

rm-tree($mdir);
done-testing;
