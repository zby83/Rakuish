use v6.d;
use Test;
use lib 'lib';
use Rakuish::Executor;
use Rakuish::Parser;
use Rakuish::Control;

require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');

# ══════════════════════════════════════════════════════════════
# t/68 — 从 v1（t/legacy）提炼的「值得保留」语义，按 SPEC 重写
# ══════════════════════════════════════════════════════════════
# 来源与去向（t/legacy 里对应文件 → 本文件处理方式）：
#   36-shell-andor           → 保留：&& / || 左结合、与管道混用、跳过后退出码（S-601~604）
#   35-shell-session         → 保留：export 会话变量、子进程继承（S-210）；heredoc/子 shell 见 §9
#   39-shell-special-params  → 保留：$? 跨格（S-206）；brace 展开、${VAR} 按 §9 断言为不支持
#   40-shell-arith           → 淘汰实现，改按 §9 断言 $(( )) 报错退出码 2
#   42-shell-engine          → 保留：unset 不属于内建（§10 只给 export -u）；v1 双后端委托语义淘汰
#   22-ls-color              → 淘汰：SPEC 不承诺 ls 着色（v2 不补 --color）
#   47-run-display           → 保留：捕获态下 stderr 不混进 stdout
#
# 原则：只断言 SPEC 写下来的东西，不跟 bash 对拍（S-1401）。
# 取数约定：成功侧一律用 `echo`（退出码 0、输出可预期），
#          失败侧用不存在的命令（127，报错只进 stderr，不污染 stdout）。
#          不用 `test`：内建会把 True/False 打进 out，断言会变脆。

my $ex = Rakuish::Executor::Executor.new;
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }

# 与 Engine 同构：空行 → 0；控制流异常 → 它自己的退出码；其余异常 → 2
sub run-capture(Str $line --> Hash) {
    my Str $t = $line.trim;
    return %(code => 0, out => '', err => '') if $t eq q{};

    $ex.capture-mode(True);
    my $r = try { $ex.run(Rakuish::Parser::parse-ast($t)) };
    my %h;
    if $r.defined {
        %h = code => $r.exit-code.Int, out => $ex.out-buffer, err => $ex.err-buffer;
    }
    else {
        my $e = $!;
        $! = Nil;
        my Str $msg = $e.message;
        %h = code => $e ~~ X::Rakuish::Control::Exit ?? $e.code.Int !! 2,
             out => $msg, err => $msg;
    }
    $ex.capture-mode(False);
    %h;
}

my constant $OK   = 'echo OKCMD';                  # 退出码 0
my constant $FAIL = 'no-such-cmd-rakuish-zz';      # 退出码 127

sub out-of(Str $c) { run-capture($c)<out>.trim }
sub code-of(Str $c) { run-capture($c)<code>.Int }

subtest 'S-601 / S-602：&& 与 || 的短路' => {
    is code-of("$OK && echo YES"), 0, '&& 前件成功 → 退出码 0';
    is out-of("$OK && echo YES"), "OKCMD\nYES", '&& 前件成功 → 执行后半段';

    is code-of("$FAIL && echo YES"), 127, '&& 前件失败 → 退出码保持 127';
    is out-of("$FAIL && echo YES"), q{}, '&& 前件失败 → 后半段不执行';

    is code-of("$FAIL || echo ALT"), 0, '|| 前件失败 → 执行后半段';
    is out-of("$FAIL || echo ALT"), 'ALT', '|| 前件失败 → 执行后半段';
    is out-of("$OK || echo ALT"), 'OKCMD', '|| 前件成功 → 后半段不执行';
};

subtest 'S-604：同优先级、左结合' => {
    # (失败 && A) || B ⇒ 只有 B
    is out-of("$FAIL && echo A || echo B"), 'B',
        'a && b || c 等价 (a && b) || c';

    # (失败 || A) && B ⇒ A、B 都跑
    is out-of("$FAIL || echo A && echo B"), "A\nB",
        'a || b && c 等价 (a || b) && c';

    # 三段全成功的链按顺序执行
    is out-of("$OK && echo A && echo B"), "OKCMD\nA\nB",
        '三段 && 链从左到右依次执行';
};

subtest '&& 与管道混用' => {
    is out-of("$FAIL && echo X | sort"), q{}, '前半段失败 → 整条管道跳过';
    is out-of("$OK && echo X | sort"), "OKCMD\nX", '前半段成功 → 管道照跑';
};

subtest '跳过的流水线不改退出码' => {
    is code-of("$FAIL && echo A"), 127, '短路跳过 → 退出码仍是左侧的 127';
    is code-of("$OK || echo A"), 0, '|| 跳过 → 退出码仍是左侧的 0';
};

subtest 'S-210：export 之后 $name 可读' => {
    run-capture('export RK68=hello');
    is out-of('echo $RK68'), 'hello', 'export 的值在后续命令里可读';
    is out-of('echo "v=$RK68"'), 'v=hello', '引号内同样插值';

    # SPEC §10：export 只调 plat.set-env ⇒ 子进程的环境里能拿到
    my Str $probe = 'raku -e "say %*ENV<RK68> // q{NONE-ENV}"';
    is out-of($probe), 'hello', 'export 的值传到子进程（envp 真的被改了）';
};

subtest '§10：撤销变量只有 export -u，unset 不是内建' => {
    run-capture('export RK68U=tmp');
    is out-of('echo $RK68U'), 'tmp', '先确认已设置';

    is code-of('export -u RK68U'), 0, 'export -u 成功';

    my %after = run-capture('echo $RK68U');
    is %after<code>.Int, 2, '撤销后裸词位置报未定义变量（退出码 2）';
    like %after<err>, /'undefined variable'/, '报错文案是 undefined variable';

    # SPEC §10 的内建表没有 unset，只有 export -u：把这条边界钉住
    my %uns = run-capture('unset RK68U');
    is %uns<code>.Int, 127, 'unset 不是内建 → 127 命令未找到';
    like %uns<err>, /'command not found'/, 'unset 报 command not found';
};

subtest 'S-206：$? 逐条更新，跨格也正确' => {
    is code-of($FAIL), 127, '失败命令退出码 127（先落进会话状态）';
    is out-of('echo $?'), '127', '跨格读 $? = 上一条命令的退出码';

    is code-of($OK), 0, '成功命令退出码 0';
    is out-of('echo $?'), '0', '成功命令后跨格 $? = 0';

    is out-of("$FAIL || echo \$?"), '127', '|| 右侧读到的 $? 是左侧的退出码';

    # 短路跳过的那半段不刷新 $?
    code-of($FAIL);
    code-of("$OK && echo SKIP");
    is out-of('echo $?'), '0', '跳过发生时不引入额外状态（$? 是左侧结果）';
};

subtest '捕获态：stderr 不混进 stdout' => {
    my %both = run-capture('raku -e "note q{ERR-LINE}; say q{OUT-LINE}"');
    is %both<code>.Int, 0, '外部程序成功';
    is %both<out>.trim, 'OUT-LINE', 'stdout 只有正常的输出行';
    is %both<err>.trim, 'ERR-LINE', 'stderr 单独进错误缓冲';

    my %err-only = run-capture('raku -e "note q{ONLY-ERR}"');
    is %err-only<out>.trim, q{}, '只有 stderr 时 stdout 为空';
    is %err-only<err>.trim, 'ONLY-ERR', 'stderr 完整保留';

    my %mixed = run-capture('echo pre; raku -e "note q{E2}"');
    is %mixed<out>.trim, 'pre', '内建输出之后，stderr 仍不污染 stdout';
    is %mixed<err>.trim, 'E2', 'stderr 独立成行';
};

subtest 'S-9xx：明确不支持的构造一律退出码 2' => {
    my @cases =
        '$(( )) 算术'          => 'echo $((1+2))',
        '${var} 参数扩展'      => 'echo ${HOME}',
        '${var:-default}'      => 'echo ${NOPE:-/tmp}',
        '( ) 子 shell'         => '(echo hi)',
        '$( ) 命令替换'        => 'echo $(echo hi)',
        '{ ... } 复合命令'     => '{ echo hi; }',
        '后台 &'               => 'echo hi &',
        'here-doc <<'          => "cat <<EOF\nhi\nEOF",
        '[[ ]] 条件表达式'     => '[[ -d lib ]]',
    ;
    for @cases -> $p {
        my %r = run-capture($p.value);
        is %r<code>.Int, 2, "{$p.key} → 退出码 2（S-802）";
        like %r<err>, /'unsupported construct'|'syntax error'/, "{$p.key} → 报错指向不支持/语法";
    }
};

done-testing;
