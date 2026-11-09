use lib 'lib';
use Test;
use Rakuish::Platform;

# ══════════════════════════════════════════════════════════════════
# t/64-spec-argv.t —— 设计文档 §3.5 里必须提前定死的两条策略
# ══════════════════════════════════════════════════════════════════
#   S1. Windows 盘符 CWD 的简化模型：`cd C:` ⇒ `C:\`
#   S3. 命令行字符串转义**只**发生在 Platform::*::spawn 里，
#       上层永远只传 @args 数组；这里直接验证"参数原样到达子进程"。

my $plat = platform();

# ── S1：盘符当前目录 ─────────────────────────────────────────────
if $plat.is-windows {
    my Str $old = $plat.get-cwd.Str;
    LEAVE { try { $plat.set-cwd($old) } }

    ok $plat.set-cwd('C:'), 'S1：cd C: 返回成功';
    is $plat.get-cwd.Str.subst('\\','/',:g).lc, 'c:/', 'S1：cd C: 落到 C:\（而不是留在原盘目录）';

    ok $plat.set-cwd($old), 'S1：能切回原目录';
}
else {
    pass 'S1：非 Windows 平台跳过盘符用例';
    pass 'S1：非 Windows 平台跳过盘符用例';
    pass 'S1：非 Windows 平台跳过盘符用例';
}

# ── S3：argv 原样透传（转义只在本层）─────────────────────────────
my @argv = 'plain', 'has space', 'back\slash', 'trail\\', 'quote"inside';
my @probe = ($*EXECUTABLE.Str, '-e', 'for @*ARGS { .say }');

# 用 raku 自己当探针：它按 MSVC 规则解析命令行，正好检验 @args 是否走样。
# 注意：`-e` 之后的参数原样进 @*ARGS，不要再加 `--`（Rakudo 会把它也当成参数）。
{
    my $h = $plat.spawn(Path.new(str => @probe[0]),
                        (@probe[1..*], |@argv).List,
                        Path.new(str => $*CWD.Str), %(),
                        IoSpec.pipe, IoSpec.pipe, IoSpec.inherit);
    my $out = $h.raw.out.slurp(:close);
    $plat.wait($h);

    my @got = $out.lines;
    is @got.elems, @argv.elems, 'S3：参数个数原样到达子进程';
    is-deeply @got.List, @argv.List, 'S3：含空格/反斜杠/引号/行尾反斜杠的参数一字不差';
}

# 已知限制（不是我们的转义问题，是 Rakudo 自身在 Win32 上丢空参数）：
# 原生 `run` 与 `Platform::Win32.spawn` 行为一致，空串直接消失。
# 这里把"已知行为"锁进测试：将来 Rakudo 修好了，这条会变红，提醒同步更新文档。
{
    my $h = $plat.spawn(Path.new(str => @probe[0]),
                        (@probe[1..*], 'a', '', 'b').List,
                        Path.new(str => $*CWD.Str), %(),
                        IoSpec.pipe, IoSpec.pipe, IoSpec.inherit);
    my $out = $h.raw.out.slurp(:close);
    $plat.wait($h);
    # Win32 的 Rakudo 会丢空串；POSIX 上会原样保留 —— 断言按平台取期望值。
    my @want = $plat.is-windows ?? ('a', 'b') !! ('a', '', 'b');
    is-deeply $out.lines.List, @want.List,
        'S3：空串参数行为与平台一致（Win32 Rakudo 丢弃，已知限制）';
}

done-testing;
