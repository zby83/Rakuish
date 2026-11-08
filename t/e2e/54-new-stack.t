use v6.d;
use Test;
use lib 'lib';
use Rakuish::Config;
use Rakuish::Shell::Exec;

# ══════════════════════════════════════════════════════════════
# t/54 — 栈开关（API v2 · §11.1）：默认走新栈，legacy 是显式回退
# ══════════════════════════════════════════════════════════════
# 这道关有四件事必须钉死：
#   1. 默认（不设环境变量）⇒ new（v2 起新栈就是唯一的默认路径）
#   2. RAKUISH_PARSER=legacy/v1 ⇒ 旧栈接管，回退通道始终可用
#   3. 环境变量必须是**运行时**读，不能被 precomp 固化
#      （曾经的坑：模块体里 env-switch 一次，之后改 env 永远读回 legacy）
#   4. 认不出来的值不静默吞，按 v2 走
# ══════════════════════════════════════════════════════════════

my $saved = %*ENV<RAKUISH_PARSER>;

# ── 1. 默认 new（v2）─────────────────────────────────────────
%*ENV<RAKUISH_PARSER>:delete;
is parser-mode(), 'new', '不设环境变量 ⇒ new（v2 默认）';
ok new-engine(), '不设环境变量 ⇒ 新引擎就是默认引擎';

# ── 2. 显式回退 legacy ───────────────────────────────────────
%*ENV<RAKUISH_PARSER> = 'legacy';
is parser-mode(), 'legacy', 'RAKUISH_PARSER=legacy ⇒ legacy';
nok new-engine(), 'RAKUISH_PARSER=legacy ⇒ 新引擎关闭';

# v1 别名也认（回退通道要好记）
%*ENV<RAKUISH_PARSER> = 'v1';
is parser-mode(), 'legacy', 'v1 别名 ⇒ legacy';

# 别名也认（v2 / v0.2）
%*ENV<RAKUISH_PARSER> = 'v0.2';
is parser-mode(), 'new', 'v0.2 别名 ⇒ new';

# ── 3. 环境变量必须实时生效（防 precomp 固化）────────────────
%*ENV<RAKUISH_PARSER> = 'new';
is parser-mode(), 'new', '环境变量改成 new 立刻生效（没被 precomp 固化）';
%*ENV<RAKUISH_PARSER> = 'legacy';
is parser-mode(), 'legacy', '再改回 legacy 也是立刻生效';

# ── 4. 认不出的值 ⇒ 按 v2 走，不静默崩 ──────────────────────
%*ENV<RAKUISH_PARSER> = 'whatever-stack';
is parser-mode(), 'new', '未知取值 ⇒ 回落 v2（新栈）';

# ── 5. 新栈执行链：echo / 退出码 / 未知命令 ──────────────────
%*ENV<RAKUISH_PARSER>:delete;
my $echo = run-shell-line('echo hi-new', :capture(True));
is $echo.code, 0, '新栈：echo 退出码 0';
is $echo.stdout.trim, 'hi-new', '新栈：echo 输出正确';

my $and = run-shell-line('echo a && echo b', :capture(True));
is $and.stdout.lines».trim.join('|'), 'a|b', '新栈：&& 顺序执行且输出合并';

my $nope = run-shell-line('rakuish-no-such-cmd-xyz', :capture(True));
is $nope.code, 127, '新栈：未知命令 ⇒ 127（与 shell 语义一致）';
ok $nope.stderr.contains('command not found'), '新栈：未知命令要报 in stderr';

# ── 6. 新栈重定向落地（> 覆盖 / >> 追加）─────────────────────
my $tmp = 't-new-stack-out.tmp';
LEAVE { $tmp.IO.unlink if $tmp.IO.e }

my $r1 = run-shell-line("echo one > {$tmp}", :capture(True));
is $r1.code, 0, '新栈：> 重定向退出码 0';
is $tmp.IO.slurp.trim, 'one', '新栈：> 写入文件';

my $r2 = run-shell-line("echo two >> {$tmp}", :capture(True));
is $r2.code, 0, '新栈：>> 重定向退出码 0';
is $tmp.IO.slurp.lines».trim.join('|'), 'one|two', '新栈：>> 追加而不是覆盖';

# ── 7. 空行不炸 ───────────────────────────────────────────────
my $blank = run-shell-line('   ', :capture(True));
is $blank.code, 0, '新栈：空行 ⇒ 0，不报错';

# ── 8. 切回 legacy，旧栈仍是旧栈 ─────────────────────────────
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
