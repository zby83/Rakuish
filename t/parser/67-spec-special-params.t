use v6.d;
use Test;
use lib 'lib';
use Rakuish::Config;
use Rakuish::Loop;

# ══════════════════════════════════════════════════════════════
# t/67 — SPEC S-206..S-209：`$?` / `$$` / `$0` / `~`
# ══════════════════════════════════════════════════════════════
# 这四条是 v0.1 有、v0.2 一度丢掉的东西：
#   - `$?` 让 `!cmd && test $? -eq 0` 这类写法能成立；
#   - `$$` / `$0` 是脚本里定位"谁在跑"的最低成本手段；
#   - `~` 不展开 ⇒ `! cd ~` 直接报错，是最容易被用户踩到的缺口。
#
# 三个特殊参数**不占** `$name` 命名空间：用户 export 一个叫 `?` 的变量
# 不该能把 `$?` 顶掉。这一点单独断言。
#
# legacy 是回退通道，语义故意保持旧行为，不在本文件约束。
# ══════════════════════════════════════════════════════════════

my $saved-mode = %*ENV<RAKUISH_PARSER>;
%*ENV<RAKUISH_PARSER> = 'new';

my $orig-cwd = $*CWD;
LEAVE {
    chdir($orig-cwd);
    with $saved-mode { %*ENV<RAKUISH_PARSER> = $_ }
    else { %*ENV<RAKUISH_PARSER>:delete }
}

my sub sh(Str $cmd --> Any) {
    Rakuish::REPL::ShellDispatch::shell-run($cmd, Hash.new, :capture(True));
}

plan 14;

is parser-mode(), 'new', '前置：v2 栈（否则本文件无意义）';

# ── S-206 `$?` 逐条更新 ─────────────────────────────────────────
sh('echo seed');                                   # 先把 $? 置 0
is sh('echo $?').stdout.trim, '0', 'S-206：成功命令后 $? = 0';

sh('nonexistent-cmd-for-t67');
is sh('echo $?').stdout.trim, '127', 'S-206：命令未找到后 $? = 127';

sh('test -f META6.json');
is sh('echo $?').stdout.trim, '0', 'S-206：test 判定为真后 $? = 0';

sh('test -f no-such-file-t67');
is sh('echo $?').stdout.trim, '1', 'S-206：test 判定为假后 $? = 1';

# 短路跳过的命令不该改 $?（`&&` 左侧失败 ⇒ 右侧根本没跑）
sh('test -f no-such-file-t67 && echo yes');
is sh('echo $?').stdout.trim, '1', 'S-206：短路跳过后 $? 保持左侧结果';

# ── S-207 / S-208 `$$` `$0` ─────────────────────────────────────
is sh('echo $$').stdout.trim, $*PID.Str, 'S-207：$$ = 宿主进程 pid';
is sh('echo $0').stdout.trim, 'rakuish', 'S-208：$0 = rakuish';

# 上一格是 `echo $0`（成功），所以这里的 $? 读到的应当是 0
my Str $pid = $*PID.Str;
is sh('echo "p=$$ s=$?"').stdout.trim, "p={$pid} s=0", 'S-206/207：引号内也能插值';

# ── 不占 $name 命名空间 ────────────────────────────────────────
sh('export qmark=zzz');
is sh('echo $qmark').stdout.trim, 'zzz', 'S-210：export 之后 $qmark 可读';
is sh('echo $?').stdout.trim, '0', 'S-206：`$?` 仍是退出码，不是同名变量';

# ── S-209 `~` ─────────────────────────────────────────────────
is sh('echo ~').stdout.trim, $*HOME.Str, 'S-209：裸词 ~ 展开成 home';
is sh('echo "~"').stdout.trim, '~', 'S-209：引号里的 ~ 不展开';

# ── S-204 未定义变量 = 退出码 2（语法级错误，不是普通失败 1）────────
is sh('echo $no-such-var-t67').code, 2, 'S-204：裸词位置未定义变量 ⇒ 退出码 2';

done-testing;
