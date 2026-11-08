use lib 'lib';
use Test;
use Rakuish::Executor;
use Rakuish::Parser;
use Rakuish::Control;
use Rakuish::Platform;
require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');

# ══════════════════════════════════════════════════════════════════
# t/62-spec-interrupt.t —— 设计文档 §6.5「中断处理」
# ══════════════════════════════════════════════════════════════════
#
# 三条硬要求：
#   1. 没有前台作业时中断不退出 REPL（由 REPL 保证，这里只测 Engine 不炸）
#   2. 中断后 ExitStatus.interrupted = True，`&&` 链不再往下走
#   3. 正在 wait 的进程能被打断并返回

class StubInt does Rakuish::Executor::Builtin {
    has $.ex;
    method name(--> Str) { 'boom' }
    method call(Hash $ctx, @args --> List) {
        $!ex.interrupt;
        ('', ExitStatus.new(:exit-code(0)));
    }
}

sub make-executor(--> Rakuish::Executor::Executor) {
    my $ex = Rakuish::Executor::Executor.new;
    for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
    for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }
    $ex.register(StubInt.new(:$ex));
    $ex.capture-mode(True);
    $ex;
}

sub rc(Rakuish::Executor::Executor $ex, Str $line --> Hash) {
    my $ast = Rakuish::Parser::parse-ast($line);
    my $r = $ex.run($ast);
    %(
        code        => $r.exit-code.Int,
        found       => $r.found,
        interrupted => $r.interrupted,
        out         => $ex.out-buffer,
        err         => $ex.err-buffer,
    );
}

# ── 1. 未中断时的基线 ────────────────────────────────────────────
{
    my $ex = make-executor();
    my %r = rc($ex, 'echo hello');
    is %r<interrupted>, False, '未中断：interrupted 为 False';
    is %r<code>, 0, '未中断：退出码 0';
}

# ── 2. 中断 → interrupted 为真，退出码 130 ───────────────────────
{
    my $ex = make-executor();
    my %r = rc($ex, 'boom');
    is %r<interrupted>, True, '中断后：ExitStatus.interrupted 为 True';
    is %r<code>, 130, '中断后：退出码收敛为 128+2=130';
}

# ── 3. 中断后 `&&` 链不再往下走 ──────────────────────────────────
{
    my $ex = make-executor();
    my %r = rc($ex, 'boom && echo SHOULD-NOT-RUN');
    nok %r<out>.contains('SHOULD-NOT-RUN'), '中断后：&& 后半段不执行';
    is %r<interrupted>, True, '中断后：&& 链的最终状态仍是 interrupted';
}

# ── 4. 中断后 `;` 也停（bash 的 SIGINT 语义） ────────────────────
{
    my $ex = make-executor();
    my %r = rc($ex, 'boom ; echo SHOULD-NOT-RUN');
    nok %r<out>.contains('SHOULD-NOT-RUN'), '中断后：; 后半段也不执行';
}

# ── 5. 下一次命令要回到正常状态（标记不粘手） ────────────────────
{
    my $ex = make-executor();
    rc($ex, 'boom');
    my %r = rc($ex, 'echo after');
    is %r<interrupted>, False, '下一次运行：interrupted 已复位';
    is %r<code>, 0, '下一次运行：退出码正常';
    ok %r<out>.contains('after'), '下一次运行：输出正常';
}

# ── 6. Platform 侧的 interrupt-job 在空作业组上不炸 ──────────────
{
    my $plat = Rakuish::Platform::platform();
    my $job = $plat.create-job;
    lives-ok { $plat.interrupt-job($job) }, 'interrupt-job 在空作业组上不抛异常';
    lives-ok { $plat.release-job($job) }, 'release-job 不抛异常';
}

# ── 7. 真进程：跑到一半被 interrupt 打断并返回 ───────────────────
{
    my $ex = make-executor();
    my $ast = Rakuish::Parser::parse-ast(q{raku -e 'sleep 5'});
    my $done = Promise.new;
    my $res;
    start {
        $res = $ex.run($ast);
        $done.keep(True);
    }
    sleep 1;
    $ex.interrupt;
    await $done;
    ok $res.defined, '前台进程被中断后 run 能返回（wait 可被打断）';
    is $res.interrupted, True, '前台进程被中断后 interrupted 为 True';
    ok $res.exit-code <= 255, '退出码在合法区间（未被 Windows 的大整数污染）';
}

done-testing;
