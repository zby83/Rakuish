use v6.d;
use Test;
use lib 'lib';
use Rakuish::Config;
use Rakuish::Loop;

# ══════════════════════════════════════════════════════════════
# t/66 — v2 单进程模型：会话状态跨格（设计文档 §11 Phase 3）
# ══════════════════════════════════════════════════════════════
# 为什么要这道关：
#   v0.1 的 `!cmd` 是把命令丢给 `rakuish-sh` **子进程**跑的，cd / export
#   只改子进程自己的状态，下一格完全看不见（每格还多一次 ~800ms 往返）。
#   v0.2 改成新栈在 REPL 进程内执行 ⇒ cd / export / alias 是**真·会话状态**。
#   谁把 shell 行又推回 daemon，这些用例会立刻红。
#
# 直接测 Loop::shell-run（REPL 与 --json 服务端都走它，是唯一的 shell 出口）。
# legacy 是回退通道，语义故意保持旧行为，不在此约束（见 t/54、t/22 等）。
# ══════════════════════════════════════════════════════════════

my $saved-mode = %*ENV<RAKUISH_PARSER>;
%*ENV<RAKUISH_PARSER> = 'new';

# 会话状态会真的改本进程 cwd，跑完必须还原，别污染后面的测试
my $orig-cwd = $*CWD;
LEAVE {
    chdir($orig-cwd);
    with $saved-mode { %*ENV<RAKUISH_PARSER> = $_ }
    else { %*ENV<RAKUISH_PARSER>:delete }
}

my sub sh(Str $cmd --> Any) {
    Rakuish::REPL::ShellDispatch::shell-run($cmd, Hash.new, :capture(True));
}

plan 7;

is parser-mode(), 'new', '前置：v2 栈（否则本文件无意义）';

# ── ① cd 跨格生效（真·会话 cwd）─────────────────────────────────
my $cd = sh('cd lib');
is $cd.code, 0, 'cd 成功';
ok $*CWD.Str.ends-with('lib'), "cd 之后本进程 cwd 已经是 lib（实际：{$*CWD}）";

my $pwd = sh('pwd');
ok $pwd.stdout.contains('lib'), "同一会话里的 pwd 看到 lib（实际：{$pwd.stdout.trim}）";

# ── ② export 跨格生效（真·会话环境）────────────────────────────
my $ex = sh('export RAKUISH_T66=on');
is $ex.code, 0, 'export 成功';
is sh('echo $ENV{RAKUISH_T66}').stdout.trim, 'on',
   'export 的环境变量对后续格子可见';

# ── ③ alias 同样是跨格会话状态 ──────────────────────────────────
sh('alias t66hi=echo');
is sh('t66hi hi').stdout.trim, 'hi', 'alias 注册后下一格可用';

done-testing;
