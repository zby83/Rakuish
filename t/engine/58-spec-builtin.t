use v6.d;
use Test;
use lib 'lib';
use Rakuish::Platform;
use Rakuish::Parser;
use Rakuish::Executor;

# ══════════════════════════════════════════════════════════════
# t/58 — SPEC 第 10 章：内建命令
# ══════════════════════════════════════════════════════════════
# 只测"内建契约"：返回值形状、退出码、Nil 安全、边界纪律。
# 不测 ls 的着色、不测 rm 的交互 —— 那些是宿主层的事。
#
# 注意：Rakuish::Builtin::Core 导出了 class Test，与 Test 模块同名，
# 所以这里用 require 而不用 use（不导入符号，避免撞名）。

require ::('Rakuish::Builtin::Core');

my $ex = Rakuish::Executor::Executor.new;
my %b = &::('Rakuish::Builtin::Core::core-builtins')();
for %b.values { $ex.register($_) }

# ── 注册表（S-10xx）─────────────────────────────────────────
for <cd pwd echo env export test read exit which ls mkdir rm mv cp alias source> -> $n {
    ok %b{$n}:exists, "内建已注册：{$n}";
}
ok %b{'['}:exists, '内建已注册：`[`（test 的别名）';

# ── `[` 是 test 的别名（S-10xx 表）──────────────────────────
my $br = %b{'['};
isa-ok $br, ::('Rakuish::Builtin::Core::TestBracket'), '`[` 注册成 TestBracket';
my ($v1, $s1) = $br.call({ :plat($ex.plat), :executor($ex) }, words-of('[ -f README.md ]'));
ok $v1, '`[ -f README.md ]` 判定为真';
is $s1.exit-code, 0, '`[` 为真时退出码 0';

my ($v2, $s2) = $br.call({ :plat($ex.plat), :executor($ex) }, words-of('[ -f no-such-file-xyz ]'));
nok $v2, '`[ -f 不存在 ]` 判定为假';
is $s2.exit-code, 1, '`[` 为假时退出码 1';

# ── §7.3 Nil 安全：Windows 上 uid/gid 未定义必须 False 不崩 ──
my $tst = %b<test>;
my ($u, $us) = $tst.call({ :plat($ex.plat), :executor($ex) }, words-of('test -u 0 README.md'));
isa-ok $u, Bool, 'test -u 返回 Bool（不是崩）';
nok $u, 'test -u 在 uid 缺失时给 False';
my ($g, $gs) = $tst.call({ :plat($ex.plat), :executor($ex) }, words-of('test -g 0 README.md'));
nok $g, 'test -g 在 gid 缺失时给 False';

# ── ls 返回对象（S-40x 对象管道的输入）──────────────────────
my ($lsv, $lss) = %b<ls>.call({ :plat($ex.plat), :executor($ex) }, words-of('ls lib'));
is $lss.exit-code, 0, 'ls 退出码 0';
ok $lsv.elems > 0, 'ls 返回非空列表';
ok $lsv.grep({ $_.isa(Rakuish::Platform::Path) }).elems == $lsv.elems,
    'ls 默认返回 Path 对象（供对象管道消费）';

# ── ls 选项：只有 -l / --text，其余一律明确说不支持 ──────────
my $ctx = { :plat($ex.plat), :executor($ex) };

my ($lv, $lst) = %b<ls>.call($ctx, words-of('ls'));
is $lst.exit-code, 0, 'ls 无参数退出码 0';
ok $lv.elems > 0, 'ls 无参数返回非空列表';

# 默认列**全部**条目：隐藏项的取舍是管道的选择，不是罗列动作的固有属性
my ($hv, $hst) = %b<ls>.call($ctx, words-of('ls lib'));
is $hst.exit-code, 0, 'ls lib 退出码 0';
ok $hv.map({ .basename }).grep({ .starts-with('.') }).elems,
    'ls 默认就列出隐藏项（过滤交给管道 where）';

my ($tv, $tvst) = %b<ls>.call($ctx, words-of('ls --text lib'));
is $tvst.exit-code, 0, 'ls --text 退出码 0';
ok $tv ~~ Str, 'ls --text 返回文本';
ok $tv.contains('.precomp'), 'ls --text 只给名字，且同样不过滤隐藏项';
nok $tv.contains($ex.plat.get-cwd.Str), 'ls --text 给的是名字不是绝对路径';

my ($lov, $lost) = %b<ls>.call($ctx, words-of('ls -l'));
is $lost.exit-code, 0, 'ls -l 退出码 0';
ok $lov ~~ Str, 'ls -l 走长格式（返回文本）';
ok $lov.contains('README.md'), 'ls -l 列出了仓库根的内容';
ok !$lov.contains('no such path'), 'ls -l 没把 -l 当成路径';

# -a / -A / -h / -1 是别人的选项：我们不做，就明说（不静默吃掉、不假装支持）
for ('-a', '-A', '-h', '-1', '-la', '-alh') -> $opt {
    my ($uv, $ust) = %b<ls>.call($ctx, words-of("ls {$opt}"));
    is $ust.exit-code, 2, "ls {$opt} ⇒ 退出码 2（明确说不支持）";
    nok $uv.defined, "ls {$opt} 不产出值";
}

my ($mv, $mst) = %b<ls>.call($ctx, words-of('ls lib README.md'));
is $mst.exit-code, 0, 'ls 多目标退出码 0';
ok $mv.elems >= 2, 'ls 多目标：目录内容与文件都给出来';
ok $mv.map({ .basename }).grep({ $_ eq 'README.md' }).elems, 'ls 多目标：文件目标也在结果里';

my ($zv, $zst) = %b<ls>.call($ctx, words-of('ls -z'));
is $zst.exit-code, 2, '未知选项 ⇒ 退出码 2（明确说不支持）';
nok $zv.defined, '未知选项不产出值';

# ── where 的文本比较：字面量 + 取反 + 首尾 ──────────────────────
# `ls` 默认全列之后，「跳过隐藏项」就落在管道身上：`ls | where name !^= '.'`。
# 所以这条管道必须真的有测试盯着，否则文档里的例子又是一句空话。
my @wp = (Rakuish::Platform::Path.new(str => '/x/.precomp'),
          Rakuish::Platform::Path.new(str => '/x/Rakuish'));

# where 属于对象管道内建（Rakuish::Engine::Builtin::where），不在 core-builtins 表里
require ::('Rakuish::Engine::Builtin::where');
my $wh = ::('Rakuish::Engine::Builtin::where::Where').new;

sub where-keep(Str $expr --> Str) {
    my ($wv, $) = $wh.call({ :plat($ex.plat), :executor($ex), :input(@wp.List) },
                           words-of("where " ~ $expr));
    $wv.List.map({ .basename }).join(',');
}

is where-keep("name !^= '.'"), 'Rakuish',   q{where name !^= '.'：跳过隐藏项};
is where-keep("name ^= '.'"),  '.precomp',  q{where name ^= '.'：只留隐藏项};
is where-keep("name =~ 'Rak'"), 'Rakuish',  q{where name =~ 'Rak'：包含};
is where-keep("name !~ 'Rak'"), '.precomp', q{where name !~ 'Rak'：不包含};
is where-keep(q{name $= 'comp'}), '.precomp', q{where name $= 'comp'：结尾匹配};
is where-keep(q{name = 'Rakuish'}), 'Rakuish', q{where name = 'Rakuish'：全等};

# 反面：Raku 的 `~~` / 花括号闭包**不是**我们的语法。以前它会被切歪成
# `!~` + 值 `~ /.../`，于是恒真、整列全过 —— 文档写着「能过滤隐藏项」，
# 实测一个都没滤掉。现在必须明确拒绝（退出码 2），不许静默放行。
{
    my ($bv, $bst) = $wh.call({ :plat($ex.plat), :executor($ex), :input(@wp.List) },
                              words-of(q{where { .basename !~~ /^'.'/ }}));
    is $bst.exit-code, 2, q{where { .basename !~~ ... }：明确说不支持（退出码 2）};
    nok $bv.defined, q{where 不支持时不给半截结果（不静默全列）};
}

# 裸字段过滤：size 是 Int，不是 Bool —— 以前这里调 .truthy 会崩
{
    my ($nv, $nst) = $wh.call({ :plat($ex.plat), :executor($ex), :input(@wp.List) },
                              words-of('where basename'));
    is $nst.exit-code, 0, '裸字段过滤不崩（Int 字段不炸 truthy）';
    ok $nv.defined, '裸字段过滤有返回值';
}

# ── read 走 plat.read-line，不直接碰 $*IN（S-1002）──────────
my ($riv, $ris) = %b<read>.call({ :plat($ex.plat), :input("hello\nworld\n") }, ());
is $riv, 'hello', 'read 从 $ctx<input> 取第一行';

# ── S-1002 静态纪律：内建源码不得直连系统 ───────────────────
# 只看代码行（注释里正大光明写着"不得…"，不能算违规）
my Str $src = 'lib/Rakuish/Builtin/Core.rakumod'.IO.slurp;
my Str $code = $src.lines.grep({ !.trim.starts-with('#') }).join("\n");
nok $code.contains('.IO.dir'), 'S-1002：内建不直接 .IO.dir（必须走 plat.list-dir）';
nok $code.contains('%*ENV'), 'S-1002：内建不读 %*ENV（必须走 plat.env/get-env）';
nok $code.contains('chdir'), 'S-1002：内建不直接 chdir';
nok $code.contains('$*IN.get'), 'S-1002：内建不直接读 $*IN';

# 小工具：把命令行拆成 Str 参数列表给内建
# 内建 call(@args) 拿到的是**不含 argv0** 的参数（Executor 负责切掉命令名）
sub words-of(Str $line --> List) {
    my @w = Rakuish::Parser::parse-ast($line).pipelines[0].commands[0].words.List;
    @w.tail(*-1).List;
}

done-testing;
