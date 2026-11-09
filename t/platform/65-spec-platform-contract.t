use v6.d;
use Test;
use lib 'lib';
use Rakuish::Platform;

# ══════════════════════════════════════════════════════════════
# t/platform/65 — SPEC §11 Platform 契约收口
# ══════════════════════════════════════════════════════════════
# 这一份专门钉「契约签名 / 返回值语义」这类只在真实调用时才暴露的问题：
#   · lookup-executable 必须能只传 exe 名（S-1103：上层不自己拆 PATH）
#   · absolute 必须返回归一化路径
#   · read-file 对非 UTF-8 字节不得抛异常（外部命令输出常见 GBK）
#   · term-width 兜底值 == default-term-width（同一平台只有一个默认宽度）
#   · interrupt-job 是真终止，且 ExitStatus.interrupted 为 True（S-1102）

my $plat = platform();
my $win  = $plat.is-windows;

# ── 1. lookup-executable 契约形态 ─────────────────────────────
my $self-exe = $plat.lookup-executable($*EXECUTABLE.basename);
ok $self-exe.Str.chars > 0, 'lookup-executable 只传 exe 名也能解析（自行拆 PATH）';
ok $self-exe.Str.IO.e, 'lookup-executable 返回的路径真实存在';

my $ghost = $plat.lookup-executable('really-no-such-exe-xyz');
ok !$ghost.Str.chars, 'lookup-executable 找不到时返回空路径而不抛异常';

# ── 2. absolute 归一化 ───────────────────────────────────────
my $abs = $plat.absolute('..', $plat.get-cwd.Str);
ok $abs.Str.IO.is-absolute, 'absolute 返回绝对路径';
ok !$abs.Str.contains('..'), 'absolute 结果已消解 ..（不是原始拼接）';

# ── 3. read-file 编码容错 ────────────────────────────────────
my $tmpdir = $plat.temp-dir.Str ~ '/rk65_' ~ (10000..99999).pick;
$plat.mkdir($tmpdir);
my $gbk = $tmpdir ~ '/gbk.txt';
spurt($gbk, Buf.new(0xC4, 0xE3, 0xBA, 0xC3, 0x0A));   # GBK "你好"
my $txt;
my $threw = False;
try { $txt = $plat.read-file($gbk) } or $threw = True;
nok $threw, 'read-file 遇到非 UTF-8 字节不抛异常';
ok $txt.defined, 'read-file 仍返回 Str';

# ── 4. 默认宽度一致性 ───────────────────────────────────────
my $saved-columns = %*ENV<COLUMNS>;
%*ENV<COLUMNS>:delete;
is $plat.term-width, $plat.default-term-width,
    'term-width 兜底 == default-term-width（同一平台不出现两个默认宽度）';
is $plat.term-size[0], $plat.term-width, 'term-size 的宽度与 term-width 一致';
%*ENV<COLUMNS> = $saved-columns if $saved-columns.defined;

# ── 5. norm-code 归一 ───────────────────────────────────────
is $plat.norm-code(0), 0, 'norm-code(0) == 0';
ok 0 <= $plat.norm-code(70000) <= 255, 'norm-code 把超大码收敛到 0..255';

# ── 6. 中断语义（S-1102）────────────────────────────────────
my $long = $win ?? 'ping' !! 'sleep';
my @argv = $win ?? ('/c', 'ping', '-n', '25', '127.0.0.1') !! ('30',);
my $out  = $tmpdir ~ '/spin.txt';
$plat.write-file($out, '');

my $h = $plat.spawn(Path.new(str => $win ?? 'cmd' !! 'sh'),
                    @argv,
                    Path.new(str => $plat.get-cwd.Str),
                    %*ENV.Hash,
                    IoSpec.inherit,
                    IoSpec.write(Path.new(str => $out)),
                    IoSpec.inherit);

if $h.defined && $plat.pid-of($h).defined {
    my $pid = $plat.pid-of($h);
    ok $pid > 0, 'pid-of 返回正数 pid';

    my $job = $plat.create-job();
    $plat.add-to-job($job, $h);
    sleep 1;
    $plat.interrupt-job($job);
    my $st = $plat.wait($h);

    ok $st.interrupted, 'S-1102：interrupt-job 后 ExitStatus.interrupted 为 True';
    is $st.exit-code, 130, 'S-1102：中断退出码归一为 130（128+SIGINT）';
    $plat.release-job($job);
}
else {
    diag 'spawn 不可用，跳过中断用例';
}

# ── cleanup ────────────────────────────────────────────────
for $plat.list-dir($tmpdir) -> $e { $plat.remove-file($e.Str) if $plat.exists($e.Str) && !$plat.is-dir($e.Str) }
$plat.remove-dir($tmpdir);

done-testing;
