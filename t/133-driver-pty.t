use Test;
use lib 'lib';
use JSON::Fast;

# t/133-driver-pty.t —— 会话驱动契约（PTY 段）
# 配套：docs/SESSION-DRIVER-CONTRACT.md · tools/session-driver.raku
# 1.38.5 起由 t/133-session-driver-contract.t 按模式拆分（原因见 133-driver-mcp.t 头注释）。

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

my %drv;
for <pty> -> $mode {
    my %r = run-driver($mode);
    %drv{$mode} = %r;
    my @checks = (%r<json><checks> // []).List;
    my @bad = @checks.grep({ !.<ok> });
    # 失败详情并入【第一条】断言：raku-pm 对失败用例前台只印输出第一行，
    # 详情放第 4 条等于看不见（1.38.4/1.38.5 就是这样白跑一轮）；stderr 为空
    # 时更要靠这一行。
    my Str $bad-detail = @bad.elems
        ?? '（失败: ' ~ @bad.map({ "<{.<name>} => {.<got>}>" }).join('; ') ~ '）'
        !! '';
    is %r<rc>, 0, "$mode：驱动退出码 0$bad-detail"
        ~ (%r<rc> != 0 ?? "（stderr: {%r<err>.lines.tail(3).join(' | ')}）" !! '');
    ok (%r<json><ok> // False), "$mode：汇总 ok=true";
    ok @checks.elems >= 4, "$mode：至少跑了 4 条检查（实际 {@checks.elems}）";
    is @bad.elems, 0, "$mode：全部检查通过$bad-detail";
}

{
    my %pty = %drv<pty><json>;
    my @names = (%pty<checks> // []).List.map({ (.<name> // '').Str });
    ok @names.first({ .contains('就绪 prompt') }).defined, 'pty：钉住就绪 prompt 判据';
    ok @names.first({ .contains('Out[1] = 2') }).defined, 'pty：钉住首格输出格式';
    ok @names.first({ .contains('wait line scope') }).defined,
       'pty：钉住 wait 的 line scope 假命中守卫（早先出现过的文本不算命中）';
    ok @names.first({ .contains('wait 超时按预算返回') }).defined,
       'pty：钉住等待超时的诊断返回（waited-ms + tail）';
}

done-testing;
