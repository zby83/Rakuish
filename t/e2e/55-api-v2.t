use v6.d;
use Test;
use lib 'lib';
use JSON::Fast;
use Rakuish::Config;
use Rakuish::Shell::Exec;

# ══════════════════════════════════════════════════════════════
# t/55 — API v2 契约（v0.2 新栈全面接管之后）
# ══════════════════════════════════════════════════════════════
# 这道关钉住「版本宣称」和「实际行为」不许再各说各话：
#   1. META6 的 api = 2，version 与 bin/rakuish 的 FALLBACK_VERSION 一致
#   2. 默认栈是 v2（新栈），legacy 只能显式开（回退通道）
#   3. %config<parser> 作为运行时开关，优先级低于环境变量
#   4. v2 基本能力：echo / 管道 / 重定向 / &&|| 短路 / 未知命令 127
# ══════════════════════════════════════════════════════════════

my $saved = %*ENV<RAKUISH_PARSER>;
%*ENV<RAKUISH_PARSER>:delete;

LEAVE {
    with $saved { %*ENV<RAKUISH_PARSER> = $_ }
    else { %*ENV<RAKUISH_PARSER>:delete }
}

# ── ① 版本宣称 ────────────────────────────────────────────────
my $meta = from-json('META6.json'.IO.slurp);
is $meta<api>.Str, '2', 'META6 的 api 标注为 2（API v2）';

my $bin = 'bin/rakuish'.IO.slurp;
ok $bin.contains("FALLBACK_VERSION = '{$meta<version>}'"),
    "bin/rakuish 的 FALLBACK_VERSION 与 META6 版本一致（{$meta<version>}）";

ok $meta<version> ~~ /^0\./ && $meta<version> ne '0.26.0',
    'v0.2 换栈之后版本号已推进（不再停在 0.26.0）';

# ── ② 默认栈 = v2 ─────────────────────────────────────────────
is parser-mode(), 'new', '默认栈是 v2 新栈';
ok new-engine(), '默认新引擎开启';

# ── ③ 开关优先级：环境变量 > %config ─────────────────────────
my $cfg-saved = %config<parser>;
%config<parser> = 'legacy';
is parser-mode(), 'legacy', '%config<parser>=legacy 在无环境变量时生效';

%*ENV<RAKUISH_PARSER> = 'new';
is parser-mode(), 'new', '环境变量优先于 %config';

%*ENV<RAKUISH_PARSER>:delete;
%config<parser> = $cfg-saved;
is parser-mode(), 'new', '恢复 %config 后又回到 v2 默认';

# ── ④ v2 基本能力（走真实 run-shell-line）─────────────────────
my $e = run-shell-line('echo v2', :capture(True));
is $e.code, 0, 'v2：echo 退出码 0';
is $e.stdout.trim, 'v2', 'v2：echo 输出正确';

# 对象管道：ls 产出 Path 列表 → sort 消费（echo 不读 stdin，别拿它测管道）
my $pipe = run-shell-line('ls lib | sort', :capture(True));
is $pipe.code, 0, 'v2：管道不炸';
ok $pipe.stdout.contains('Rakuish'), 'v2：对象管道把 ls 的条目交给下游内建';

my $and-fail = run-shell-line('rakuish-no-such-cmd-xyz && echo never', :capture(True));
nok $and-fail.stdout.contains('never'), 'v2：&& 左侧失败 ⇒ 右侧不执行';

my $or-ok = run-shell-line('rakuish-no-such-cmd-xyz || echo fallback', :capture(True));
is $or-ok.stdout.trim, 'fallback', 'v2：|| 左侧失败 ⇒ 右侧执行';

my $nf = run-shell-line('rakuish-no-such-cmd-xyz', :capture(True));
is $nf.code, 127, 'v2：未知命令 ⇒ 127';

my constant TMP-REDIR = 't-api-v2-out.tmp';
# 注意：unit 作用域里的 my 变量在 LEAVE 执行时已失效（读出来是 Any），
# 这里必须用 constant，否则 LEAVE 里 .IO 会抛 "No such method 'IO' for Any"。
LEAVE { TMP-REDIR.IO.unlink if TMP-REDIR.IO.e }
run-shell-line("echo v2-redir > {TMP-REDIR}", :capture(True));
is TMP-REDIR.IO.slurp.trim, 'v2-redir', 'v2：> 重定向落到文件';

# ── ⑤ legacy 是显式回退，不是默认 ────────────────────────────
%*ENV<RAKUISH_PARSER> = 'legacy';
is parser-mode(), 'legacy', '显式 legacy ⇒ 回退旧栈';
my $old = run-shell-line('echo still-works', :capture(True));
is $old.stdout.trim, 'still-works', 'legacy 回退通道可用';

done-testing;
