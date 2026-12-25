use Test;
use lib 'lib';
use JSON::Fast;

# t/133-driver-notebook.t —— 会话驱动契约（notebook 段）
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
for <notebook> -> $mode {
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
    my %nb = %drv<notebook><json>;
    my @names = (%nb<checks> // []).List.map({ (.<name> // '').Str });
    ok @names.first({ .contains('ready') }).defined, 'notebook：钉住首帧 ready';
    ok @names.first({ .contains('busy>execute_input>execute>idle') }).defined, 'notebook：钉住 execute 帧序';
    ok @names.first({ .contains('input_request') }).defined, 'notebook：钉住 prompt/input_reply 往返';
}

done-testing;
