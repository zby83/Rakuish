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
