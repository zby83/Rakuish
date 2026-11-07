use v6.d;
use Test;
use lib 'lib';
use Rakuish::Config;
use Rakuish::Shell::Exec;

# ══════════════════════════════════════════════════════════════
# t/54 — 新栈开关（§11.1）：RAKUISH_PARSER=new 才走新栈，默认 legacy
# ══════════════════════════════════════════════════════════════
# 这道关有三件事必须钉死：
#   1. 默认不设环境变量 ⇒ legacy（旧栈一行都不变，可回退）
#   2. 设了 RAKUISH_PARSER=new ⇒ 新栈真的接管（且返回值语义与旧栈同形）
#   3. 环境变量必须是**运行时**读，不能被 precomp 固化
#      （曾经的坑：模块体里 env-switch 一次，之后改 env 永远读回 legacy）
# ══════════════════════════════════════════════════════════════

my $saved = %*ENV<RAKUISH_PARSER>;

# ── 1. 默认 legacy ────────────────────────────────────────────
%*ENV<RAKUISH_PARSER>:delete;
is parser-mode(), 'legacy', '不设环境变量 ⇒ legacy';
nok new-engine(), '不设环境变量 ⇒ 新引擎关闭';

# ── 2. 显式 new ───────────────────────────────────────────────
%*ENV<RAKUISH_PARSER> = 'new';
is parser-mode(), 'new', 'RAKUISH_PARSER=new ⇒ new';
ok new-engine(), 'RAKUISH_PARSER=new ⇒ 新引擎开启';

# 别名也认（v2 / v0.2）
%*ENV<RAKUISH_PARSER> = 'v0.2';
is parser-mode(), 'new', 'v0.2 别名 ⇒ new';

# ── 3. 环境变量必须实时生效（防 precomp 固化）────────────────
%*ENV<RAKUISH_PARSER> = 'legacy';
is parser-mode(), 'legacy', '环境变量改回 legacy 立刻生效（没被 precomp 固化）';
%*ENV<RAKUISH_PARSER> = 'new';
is parser-mode(), 'new', '再改回 new 也是立刻生效';

# ── 4. 新栈执行链：echo / 退出码 / 未知命令 ──────────────────
my $echo = run-shell-line('echo hi-new', :capture(True));
is $echo.code, 0, '新栈：echo 退出码 0';
is $echo.stdout.trim, 'hi-new', '新栈：echo 输出正确';

my $and = run-shell-line('echo a && echo b', :capture(True));
is $and.stdout.lines».trim.join('|'), 'a|b', '新栈：&& 顺序执行且输出合并';

my $nope = run-shell-line('rakuish-no-such-cmd-xyz', :capture(True));
is $nope.code, 127, '新栈：未知命令 ⇒ 127（与 shell 语义一致）';
ok $nope.stderr.contains('command not found'), '新栈：未知命令要报 in stderr';

# ── 5. 新栈重定向落地（> 覆盖 / >> 追加）─────────────────────
my $tmp = 't-new-stack-out.tmp';
LEAVE { $tmp.IO.unlink if $tmp.IO.e }

my $r1 = run-shell-line("echo one > {$tmp}", :capture(True));
is $r1.code, 0, '新栈：> 重定向退出码 0';
is $tmp.IO.slurp.trim, 'one', '新栈：> 写入文件';

my $r2 = run-shell-line("echo two >> {$tmp}", :capture(True));
is $r2.code, 0, '新栈：>> 重定向退出码 0';
is $tmp.IO.slurp.lines».trim.join('|'), 'one|two', '新栈：>> 追加而不是覆盖';

# ── 6. 空行不炸 ───────────────────────────────────────────────
my $blank = run-shell-line('   ', :capture(True));
is $blank.code, 0, '新栈：空行 ⇒ 0，不报错';

# ── 7. 切回 legacy，旧栈仍是旧栈 ─────────────────────────────
%*ENV<RAKUISH_PARSER> = 'legacy';
is parser-mode(), 'legacy', '切回 legacy 后 parser-mode 正确';
my $old = run-shell-line('echo hi-legacy', :capture(True));
is $old.code, 0, 'legacy：echo 仍然工作';
is $old.stdout.trim, 'hi-legacy', 'legacy：echo 输出正确';

# 收尾：恢复调用方环境
LEAVE {
    with $saved { %*ENV<RAKUISH_PARSER> = $_ }
    else { %*ENV<RAKUISH_PARSER>:delete }
}

done-testing;
