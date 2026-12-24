use Test;
use lib 'lib';
use JSON::Fast;

# t/133-session-driver-contract.t —— 会话驱动契约的端到端钉桩（1.38.1 / R1 + R2）
#
# 配套文档：docs/SESSION-DRIVER-CONTRACT.md
# 配套参考实现：tools/session-driver.raku（四个模式各自跑「最小可脚本化序列」）
# 这里只做进程级验收：驱动退出 0、汇总 JSON ok=true、没有失败检查项；
# 具体帧形状/顺序由 tools/session-driver.raku 的 checks 逐条断言并在失败时可见。
# 另加一条 R2 边界：RAKUISH_BACKEND=1 下 rakuish mcp 仍走进程内 Session，
# 不拉起后端 daemon、不写 runtime 文件（t/120 行为不受影响）。

my IO::Path $root = $?FILE.IO.parent(2).resolve;

sub run-driver(Str $mode, %extra = {}) {
    my $o = $*TMPDIR.add("rk133-{$mode}-out-{$*PID}.json");
    my $e = $*TMPDIR.add("rk133-{$mode}-err-{$*PID}.txt");
    try { $o.unlink }; try { $e.unlink };
    my %env = %*ENV;
    for %extra.kv -> $k, $v { %env{$k} = $v }
    my $fho = $o.open(:w);
    my $fhe = $e.open(:w);
    my $p = run($*EXECUTABLE, '-I', $root.add('lib').Str,
                $root.add('tools/session-driver.raku').Str, $mode,
                :out($fho), :err($fhe), :env(%env));
    # 驱动本身没有总超时：它挂死时这里会无限阻塞，raku-pm / CI 只看得到
    # 一条挂着的用例（前台只剩输出第一行）。给它一个总预算，超时杀掉并
    # 记成可诊断的失败（rc=999）。
    my $done = start { $p.exitcode };
    await Promise.anyof($done, Promise.in(900));
    my Int $rc = $done.so ?? $done.result.Int !! do { try { $p.kill }; 999 };
    $fho.close; $fhe.close;
    my Str $out = $o.e ?? $o.slurp(:enc('utf-8')) !! '';
    my Str $err = $e.e ?? $e.slurp(:enc('utf-8')) !! '';
    try { $o.unlink }; try { $e.unlink };
    my $j = try { from-json($out) };
    %( rc => $rc, json => ($j ~~ Hash ?? $j !! %()), out => $out, err => $err );
}

# ── 四种会话驱动契约 ────────────────────────────────────────────────
my %drv;
for <mcp notebook pty backend> -> $mode {
    my %r = run-driver($mode);
    %drv{$mode} = %r;
    my @checks = (%r<json><checks> // []).List;
    my @bad = @checks.grep({ !.<ok> });
    is %r<rc>, 0, "$mode：驱动退出码 0"
        ~ (%r<rc> != 0 ?? "（stderr: {%r<err>.lines.tail(3).join(' | ')}）" !! '');
    ok (%r<json><ok> // False), "$mode：汇总 ok=true";
    ok @checks.elems >= 4, "$mode：至少跑了 4 条检查（实际 {@checks.elems}）";
    is @bad.elems, 0, "$mode：全部检查通过"
        ~ (@bad.elems ?? "（失败: " ~ @bad.map({ "<{.<name>} => {.<got>}>" }).join('; ') ~ "）" !! '');
}

# ── 契约要点抽查（防止驱动被宽松改写后仍绿）────────────────────────
{
    my %mcp = %drv<mcp><json>;
    my @names = (%mcp<checks> // []).List.map({ (.<name> // '').Str });
    ok @names.first({ .contains('initialize.protocolVersion') }).defined, 'mcp：钉住 initialize 握手字段';
    ok @names.first({ .contains('坏 JSON → -32700') }).defined, 'mcp：钉住坏 JSON 回 -32700';
}
{
    my %nb = %drv<notebook><json>;
    my @names = (%nb<checks> // []).List.map({ (.<name> // '').Str });
    ok @names.first({ .contains('ready') }).defined, 'notebook：钉住首帧 ready';
    ok @names.first({ .contains('busy>execute_input>execute>idle') }).defined, 'notebook：钉住 execute 帧序';
    ok @names.first({ .contains('input_request') }).defined, 'notebook：钉住 prompt/input_reply 往返';
}
{
    my %pty = %drv<pty><json>;
    my @names = (%pty<checks> // []).List.map({ (.<name> // '').Str });
    ok @names.first({ .contains('就绪 prompt') }).defined, 'pty：钉住就绪 prompt 判据';
    ok @names.first({ .contains('Out[1] = 2') }).defined, 'pty：钉住首格输出格式';
}
{
    my %bk = %drv<backend><json>;
    my @names = (%bk<checks> // []).List.map({ (.<name> // '').Str });
    ok @names.first({ .contains('pong') }).defined, 'backend：钉住原始线帧 ping→pong';
    ok @names.first({ .contains('重连接回同一租约') }).defined, 'backend：钉住 detach→重连同 sid';
    ok @names.first({ .contains('释放后旧 sid 重连拿到新租约') }).defined, 'backend：钉住 release→旧 sid 失效';
}

# ── R2 边界：RAKUISH_BACKEND=1 下 rakuish mcp 不复用后端池、不拉起 daemon ──
{
    my IO::Path $rt = $*TMPDIR.add("rk133-no-daemon-{$*PID}.json");
    try { $rt.unlink };
    my %r = run-driver('mcp', %(
        RAKUISH_BACKEND         => '1',
        RAKUISH_BACKEND_RUNTIME => $rt.Str,
        DRIVER_KEEP_BACKEND     => '1',
    ));
    is %r<rc>, 0, 'R2：RAKUISH_BACKEND=1 下 mcp 驱动仍退出 0'
        ~ (%r<rc> != 0 ?? "（stderr: {%r<err>.lines.tail(3).join(' | ')}）" !! '');
    ok (%r<json><ok> // False), 'R2：RAKUISH_BACKEND=1 下 mcp 全部检查通过（行为与未设置时一致）';
    ok !(%r<json><runtime_created> // True), 'R2：mcp 没有在 runtime 路径上拉起/写出后端 daemon';
    ok !$rt.e, 'R2：RAKUISH_BACKEND_RUNTIME 文件不存在';
    try { $rt.unlink };
}

done-testing;
