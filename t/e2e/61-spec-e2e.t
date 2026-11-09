use v6.d;
use Test;
use lib 'lib';
use Rakuish::Executor;
use Rakuish::Parser;
use Rakuish::Control;

require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');

# ══════════════════════════════════════════════════════════════
# t/61 — SPEC 第 4~10 章的端到端真值
# ══════════════════════════════════════════════════════════════
# 这一份是"SPEC 能不能照着做出来"的总检：每个条款至少一条断言。
# 不跟 bash 对拍（S-1401），只断言 SPEC 自己写下来的行为。
# 外部程序的取样统一用当前 raku 可执行文件（PATH 里必然有，跨平台同名），
# 避免 test/cat/ls 这类在 Windows 上不存在的命令。

my $ex = Rakuish::Executor::Executor.new;
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }

# 每个进程一个独立沙箱：并行 prove 时不会互相踩文件
my Str $dir = "t/tmp-e2e-{$*PID}";
my $scratch = $dir.IO;
$scratch.mkdir unless $scratch.e;
# 管道用例的对象源放沙箱里，别拿 lib/ 当素材：lib/ 的内容会随 precomp 编译变动，
# 拿它断言对象行数会变成 flaky（实测在连续跑测试时偶发 0 行）。
for <alpha.txt beta.txt> -> $n { ($scratch.add($n)).spurt('x') }

LEAVE {
    try { $scratch.dir.grep(*.f).map(*.unlink) }
    try { $scratch.rmdir if $scratch.e }
}

# 与 Engine 同构的取数：空行 → 0；控制流异常 → 它自己的退出码；其余异常 → 2
sub run-capture(Str $line --> Hash) {
    my Str $t = $line.trim;
    return %(code => 0, out => '', err => '') if $t eq q{};

    $ex.capture-mode(True);
    my $r = try { $ex.run(Rakuish::Parser::parse-ast($t)) };
    my %h;
    if $r.defined {
        %h = code => $r.exit-code.Int, out => $ex.out-buffer, err => $ex.err-buffer;
    } else {
        my $e = $!;
        $! = Nil;
        my Str $msg = $e.message;
        %h = code => $e ~~ X::Rakuish::Control::Exit ?? $e.code.Int !! 2,
             out => $msg, err => $msg;
    }
    $ex.capture-mode(False);
    %h;
}

# ── §4 管道：四种载体组合都必须通（S-401~404）───────────────
{
    # 外部程序直接写自己的 stdout（不经内建的 emit），所以末段接一个内建回灌 capture 缓冲
    my %r = run-capture('echo hi | raku -e \'say $*IN.slurp.uc\' | echo');
    is %r<code>, 0, 'S-401：字节 → 外部程序，退出码 0';
    ok %r<out>.contains('HI'), 'S-401：外部程序真的读到了上游字节';
}
{
    my %r = run-capture("ls {$dir} | where name =~ '.txt'");
    is %r<code>, 0, 'S-402：对象 → 内建，退出码 0';
    ok %r<out>.lines.elems > 0, 'S-402：where 有产出';
    nok %r<out>.contains('Path<'), 'S-402：对象未被中途 Str 化';
}
{
    # 这条必须用 q{} 拼、不能写成双引号字符串：双引号会把 $*IN 当插值求值，
    # 于是**测试进程自己**去 slurp stdin —— 在非交互环境（prove / zef install，
    # stdin 是打开且无数据的管道）下永久阻塞，且期间看不到任何子进程，极难定位。
    my %r = run-capture(
        'ls ' ~ $dir
        ~ q{ | raku -e 'say ($*IN.slurp.lines.grep(*.chars).elems ?? "MANY" !! "NONE")'}
        ~ q{ | echo});
    is %r<code>, 0, 'S-403：对象 → 外部程序，退出码 0';
    ok %r<out>.contains('MANY'), 'S-403：对象被序列化成行文本喂给了外部程序';
}
{
    my %r = run-capture('echo alpha | read');
    ok %r<code> == 0, 'S-404：字节 → 内建，退出码 0';
    ok %r<out>.contains('alpha'), 'S-404：内建读到了上游文本';

    my %r2 = run-capture('echo rakumod-line | where name =~ \'.rakumod\'');
    ok %r2<code> == 0, 'S-404：文本进对象内建不炸（按行切成 Str）';
}
{
    my %r = run-capture('echo x | useless-cmd-xyz | echo after');
    is %r<code>, 127, 'S-4xx：中段命令不存在 → 整条管道 127';
}

# ── §5 重定向（S-501~508）───────────────────────────────────
{
    run-capture("echo one > {$dir}/o1.txt");
    is "{$dir}/o1.txt".IO.slurp.trim, 'one', 'S-501：> 覆盖写入';

    run-capture("echo two >> {$dir}/o1.txt");
    is "{$dir}/o1.txt".IO.slurp.lines.elems, 2, 'S-502：>> 追加';

    my %r = run-capture("read < {$dir}/o1.txt");
    is %r<code>, 0, 'S-503：< 把文件接到 stdin';
    ok %r<out>.contains('one'), 'S-503：内建读到了重定向的 stdin';
}
{
    my %r = run-capture("raku -e 'note \"boom\"; exit 3' 2> {$dir}/e1.txt");
    is %r<code>, 3, 'S-504：外部程序退出码透传';
    ok "{$dir}/e1.txt".IO.e, 'S-504：2> 建出了文件';
    ok "{$dir}/e1.txt".IO.slurp.contains('boom'), 'S-504：stderr 落进了文件';
}
{
    my %r = run-capture("raku -e 'say \"o\"; note \"e\"' &> {$dir}/both.txt");
    is %r<code>, 0, 'S-506：&> 可用';
    my Str $body = "{$dir}/both.txt".IO.slurp;
    ok $body.contains('o'), 'S-506：&> 收了 stdout';
    ok $body.contains('e'), 'S-506：&> 收了 stderr';
}
{
    my %r = run-capture('echo hi >');
    is %r<code>, 2, 'S-508：缺目标 → 退出码 2';
}
{
    %*ENV<RAKUISH_E2E_OUT> = "{$dir}/envout.txt";
    my %r = run-capture('echo viaenv > $ENV{RAKUISH_E2E_OUT}');
    is %r<code>, 0, 'S-507：目标可以是变量';
    ok "{$dir}/envout.txt".IO.e, 'S-507：变量目标真的写到了文件';
    %*ENV<RAKUISH_E2E_OUT>:delete;
}

# ── §6 控制流（S-601~603）───────────────────────────────────
{
    ok run-capture('test -d lib && echo yes')<out>.contains('yes'), 'S-601：&& 前件成功才执行';
    nok run-capture('test -d no-such-dir-xyz && echo yes')<out>.contains('yes'), 'S-601：&& 前件失败则短路';
    ok run-capture('test -d no-such-dir-xyz || echo alt')<out>.contains('alt'), 'S-602：|| 前件失败才执行';
    ok run-capture('test -d no-such-dir-xyz ; echo after')<out>.contains('after'), 'S-603：; 无条件继续';
}

# ── §7 退出码 ──────────────────────────────────────────────
{
    is run-capture('no-such-command-xyz')<code>, 127, '退出码：命令未找到 → 127';
    is run-capture('test -f no-such-file-xyz')<code>, 1, '退出码：判定为假 → 1';
    is run-capture('')<code>, 0, '退出码：空行 → 0';
    is run-capture('raku -e \'exit 5\'')<code>, 5, '退出码：外部程序原样透传';
}

# ── §8/§9 报错格式与不支持构造 ─────────────────────────────
{
    my %r = run-capture('echo "unterminated');
    is %r<code>, 2, 'S-801：语法错误退出码 2';
    ok %r<out>.contains('syntax error'), 'S-801：前缀是 syntax error';
    ok %r<out>.contains('^'), 'S-803：有插入符定位';
}
{
    for '(cd /tmp && ls)', '{ ls }', 'echo $((1+2))', 'echo ${x:-d}', 'ls &',
        'cat <<EOF' -> $bad {
        my %r = run-capture($bad);
        is %r<code>, 2, "S-90x：`{$bad}` 明确不支持 → 2";
        ok %r<out>.contains('is not supported') || %r<out>.contains('syntax error'),
            "S-90x：`{$bad}` 明确报错而不是静默执行";
    }
}

# ── §10 内建（对象管道族 + source/alias/exit）──────────────
{
    my %r = run-capture('ls lib/Rakuish | select name | sort name | where name =~ \'.rakumod\'');
    is %r<code>, 0, 'S-10xx：select/sort/where 串起来能跑';
    ok %r<out>.lines.elems > 0, 'S-10xx：三段过滤后有产出';

    is run-capture('alias g = echo gogo')<code>, 0, 'S-10xx：alias 注册成功';

    "{$dir}/s.rakuish".IO.spurt("echo sourced\n");
    ok run-capture("source {$dir}/s.rakuish")<out>.contains('sourced'), 'S-10xx：source 在进程内执行脚本';

    is run-capture('exit 7')<code>, 7, 'S-10xx：exit 的退出码穿过执行器到宿主';
}

done-testing;
