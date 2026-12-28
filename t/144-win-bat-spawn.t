use Test;
use Rakuish::Sys::Proc;
use Rakuish::Sys;

# ══════════════════════════════════════════════════════════════════
# 144-win-bat-spawn.t —— Windows .bat/.cmd spawn 兜底（1.47.0 / ADR-0102）
# ══════════════════════════════════════════════════════════════════
# 要证的是：zef 装的工具在 Windows 上只有 .bat 包装（raku-pm / zef /
# rakuish …），CreateProcess 只认 .exe，直接 spawn 报 -4058 ENOENT。
# 兜底改写为 `cmd.exe /d /c` 后：
#   · 纯 .bat / 纯 .cmd 能跑，value 里如实带 win-cmd-fallback 标记；
#   · 显式 .bat 路径能跑；
#   · 存在同名 .exe 时**不改写**（CreateProcess 优先，轮不到 cmd）；
#   · 命令真不存在仍按原样报 spawn 失败（不假装成功）；
#   · 含引号的参数拒绝改写（没有可靠转义口径，宁可报错）；
#   · `& | < >` 等元字符被 ^ 转义成字面参数，不引入 shell 语义。

my Bool $win = $*DISTRO.is-win;

if !$win {
    skip '.bat/.cmd 兜底是 Windows 专属（POSIX 脚本本来就能直接执行）', 20;
    done-testing;
    exit;
}

my $dir = $*TMPDIR.IO.add("rakuish-bat-fallback-{$*PID}");
$dir.mkdir;

# 夹具：两个纯 .bat/.cmd 命令、一个回显参数的 .cmd。
my $b1 = $dir.add('rkbatch1.bat');
$b1.spurt("@echo off\r\necho BAT1-OK %1\r\n");
my $b2 = $dir.add('rkbatch2.cmd');
$b2.spurt("@echo off\r\necho BAT2-OK\r\n");
my $b3 = $dir.add('rkbatch3.cmd');
# 注意：批处理里 `%1` 展开后会再次参与分词，`a&b` 直接写 echo %1 会被
# 脚本自己拆成两条命令（夹具的坑，不是兜底的坑）——引号包住即可。
$b3.spurt("@echo off\r\necho ARG=\"%1\"\r\n");

my Str $path-key = $*DISTRO.is-win ?? 'Path' !! 'PATH';
my Str $old-path = %*ENV{$path-key} // '';
%*ENV{$path-key} = $dir.Str ~ ';' ~ $old-path;

LEAVE {
    %*ENV{$path-key} = $old-path;
    try { $_.unlink } for $b1, $b2, $b3;
    try { $dir.rmdir };
}

my $proc = Rakuish::Sys::Proc.new;

# ── 1. 纯 .bat：改写为 cmd.exe /d /c 并真正执行 ────────────────────
{
    my $r = $proc.spawn('rkbatch1', 'x').wait;
    ok $r.ok, '裸名 .bat 命令 spawn 成功（不再 -4058）';
    ok $r.out.contains('BAT1-OK x'), '.bat 正常执行且收到参数';
    is ($r.value<win-cmd-fallback> // ''), 'cmd.exe /d /c',
        'value 如实标记 win-cmd-fallback';
}

# ── 2. 纯 .cmd 同样覆盖 ─────────────────────────────────────────────
{
    my $r = $proc.spawn('rkbatch2').wait;
    ok $r.ok, '裸名 .cmd 命令 spawn 成功';
    ok $r.out.contains('BAT2-OK'), '.cmd 正常执行';
}

# ── 3. 显式 .bat 路径也改写（CreateProcess 也跑不了 .bat）──────────
{
    my $r = $proc.spawn($b1.Str, 'y').wait;
    ok $r.ok, '显式 .bat 路径 spawn 成功';
    ok $r.out.contains('BAT1-OK y'), '显式路径参数传递正确';
}

# ── 4. 有同名 .exe 时不改写 ────────────────────────────────────────
# 夹具目录里放 rkboth.bat，但 PATH 后续目录里有 cmd.exe：.exe 优先，
# 兜底必须返回空（否则会把 cmd.exe 错误地包进 cmd.exe /d /c）。
{
    my $both = $dir.add('cmd.bat');
    $both.spurt("@echo off\r\necho BAT-SHADOW\r\n");
    my $r = $proc.spawn('cmd', '/d', '/c', 'echo NO-FB').wait;
    ok $r.ok, '存在同名 .exe 时按原样 spawn';
    ok $r.out.contains('NO-FB'), '实际跑的是 cmd.exe（.exe 优先）';
    is ($r.value<win-cmd-fallback> // ''), '', '有 .exe 时 value 不带兜底标记';
    try { $both.unlink };
}

# ── 5. 真不存在的命令仍干净报失败 ──────────────────────────────────
{
    my $r = $proc.spawn('rkbatch-no-such-xyz').wait;
    nok $r.ok, '不存在的命令返回 ok=False';
    is $r.code, 127, 'spawn 失败 code=127';
    is ($r.value<win-cmd-fallback> // ''), '', '未命中兜底时不带标记';
    ok $r.err.contains('spawn') || $r.err.contains('spawn process'),
        '错误信息仍是 spawn 失败';
}

# ── 6. 含引号的参数拒绝改写（不静默改变语义）──────────────────────
{
    my $r = $proc.spawn('rkbatch1', 'a"b').wait;
    nok $r.ok, '含引号参数时拒绝改写（宁可按原样失败）';
    ok $r.err.contains('spawn'), '失败信息指向 spawn 而非半吊子执行';
}

# ── 7. 元字符转义：& | < > 是字面参数，不是 shell 语义 ─────────────
{
    my $r = $proc.spawn('rkbatch3', 'a&b').wait;
    ok $r.ok, '含 & 的参数 spawn 成功';
    ok $r.out.contains('ARG="a&b"'), '& 被转义成字面参数（未被当成命令分隔符）';
}

# ── 8. Sys 门面 exec 走同一兜底（管道/单命令都经 spawn）────────────
{
    my $sys = Rakuish::Sys.new(:$*CWD);
    my $r = $sys.exec('rkbatch1', 'z');
    ok $r.ok, 'Sys.exec 端到端走同一兜底';
    ok $r.out.contains('BAT1-OK z'), 'Sys.exec 输出正确';
}

done-testing;
