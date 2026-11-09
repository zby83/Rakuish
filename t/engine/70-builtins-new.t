use v6.d;
use Test;
use lib 'lib';
use Rakuish::Platform;
use Rakuish::Engine::Executor;
use Rakuish::Parser::AST;

# ══════════════════════════════════════════════════════════════
# t/70 — 新栈内建命令独立测试（REVIEW-2026-11-09 2.8 / 2.4）
# ══════════════════════════════════════════════════════════════
# v0.28.0 起内建迁到 Engine::Builtin::*，但 t/engine 下无一条测试走新
# 注册表 —— 58-spec-builtin.t 还在用兼容壳 Rakuish::Builtin::Core。
# 本文件补上缺口，并锁死 rm -r 的递归删除（2.4 的回归点：旧实现判目录
# 用 `$io.d`，而 Platform::Path 没有该方法 ⇒ 必抛异常、删不掉非空目录）。

require ::('Rakuish::Engine::Builtin');
my %b = &::('Rakuish::Engine::Builtin::all-builtins')();

my $ex = Rakuish::Engine::Executor::Executor.new;
$ex.capture-mode(True);        # 静音：note/emit 都进缓冲，本文件只看退出码
for %b.values -> $cmd { $ex.register($cmd) }

# 内建拿 Word 对象（Engine 层不认裸 Str），这里造最小字面量词
sub w(Str $s --> Word) { Word.new(parts => (LiteralPart.new(text => $s),)) }
sub run-cmd(Str $name, *@args --> Int) {
    $ex.run-builtin($ex.builtin($name), @args.map({ w($_) }).List, Nil).exit-code;
}

my @want = <cd pwd echo env export test exit which ls mkdir rm mv cp alias source
            [ where select sort>;
my @missing = @want.grep({ !( %b{$_}:exists ) });
is @missing.elems, 0, 'Engine::Builtin 注册表覆盖全部内建名';

my $rm = $ex.builtin('rm');
is $rm.^name, 'Rakuish::Engine::Builtin::extra::Rm', 'rm 由 Engine::Builtin::extra 提供';

# ── 隔离工作区 ────────────────────────────────────────────────
my $root = $*TMPDIR.add("rakuish-t70-{$*PID}-{(now * 1000).Int}");
$root.mkdir;
END { try { $root.rmtree } }

# ── rm -r 空目录 ──────────────────────────────────────────────
my $d1 = $root.add('empty');
$d1.mkdir;
is run-cmd('rm', '-r', $d1.Str), 0, 'rm -r 空目录退出码 0';
nok $d1.e, 'rm -r 空目录已删除';

# ── rm -r 非空嵌套目录（2.4 回归点）────────────────────────────
my $d2 = $root.add('tree');
$d2.mkdir;
$d2.add('a.txt').spurt('A');
$d2.add('sub').mkdir;
$d2.add('sub/b.txt').spurt('B');
$d2.add('sub/deep').mkdir;
$d2.add('sub/deep/c.txt').spurt('C');
is run-cmd('rm', '-r', $d2.Str), 0, 'rm -r 非空嵌套目录退出码 0';
nok $d2.e, 'rm -r 已递归删掉整棵树';

# ── rm 删目录缺 -r 必须失败 ──────────────────────────────────
my $d3 = $root.add('keep');
$d3.mkdir;
nok run-cmd('rm', $d3.Str) == 0, 'rm 删目录未加 -r 必须失败';
ok $d3.d, 'rm 失败后目录原样保留';

# ── rm -f / 不存在 ───────────────────────────────────────────
is run-cmd('rm', '-f', $root.add('nope').Str), 0, 'rm -f 不存在文件不报错';
nok run-cmd('rm', $root.add('nope').Str) == 0, 'rm 无 -f 删不存在文件必须失败';

# ── mkdir 多级 ───────────────────────────────────────────────
is run-cmd('mkdir', $root.add('made/deep').Str), 0, 'mkdir 退出码 0';
ok $root.add('made/deep').d, 'mkdir 已建出多级目录';

# ── mv / cp ──────────────────────────────────────────────────
my $m1 = $root.add('m1.txt');
$m1.spurt('hello');
is run-cmd('mv', $m1.Str, $root.add('m2.txt').Str), 0, 'mv 退出码 0';
ok $root.add('m2.txt').f && !$m1.e, 'mv 完成改名';

is run-cmd('cp', $root.add('m2.txt').Str, $root.add('m3.txt').Str), 0, 'cp 退出码 0';
is $root.add('m3.txt').slurp, 'hello', 'cp 内容一致';

# ── alias ────────────────────────────────────────────────────
is run-cmd('alias', 'll=pwd'), 0, 'alias 赋值退出码 0';
is $ex.alias<ll>, 'pwd', 'alias 已写入执行器符号表';

# ── 符号链接：rm -r 只删链接本体，绝不跟进去 ──────────────────
my $tgt = $root.add('target');
$tgt.mkdir;
$tgt.add('keep.txt').spurt('K');
my $link = $root.add('alink');
my $link-ok = try { $link.symlink($tgt.Str); True } // False;
if $link-ok && $link.l {
    is run-cmd('rm', '-r', $link.Str), 0, 'rm -r 符号链接退出码 0';
    ok $tgt.add('keep.txt').e, 'rm -r 未跟随符号链接，目标目录内容仍在';
}
else {
    skip '当前环境无法创建符号链接（Windows 需开发者模式/管理员）', 2;
}

done-testing;
