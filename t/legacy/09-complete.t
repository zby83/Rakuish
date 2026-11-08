use lib "lib";
use Test;

# ── 平台网关（0.26.x · Windows 验证轮）──────────────────────────────
# 本文件断言的是 **POSIX 后端**的行为：要真 bash/sh、要 printf/ls/tr/printenv、
# 要 /tmp 与 /home、要 /etc/passwd 解析 ~user。Windows 上这些东西不存在 ——
# 项目的既定承诺是「Windows 只承诺 native 后端」，所以这里整文件跳过，
# 而不是把断言改软（改软就等于不再验证 bash 语义了）。
#   · Linux/CI：照常跑，一条不少。
#   · Windows 上想强制跑：设环境变量 RAKUISH_TEST_POSIX=1。
if $*DISTRO.is-win && !%*ENV<RAKUISH_TEST_POSIX> {
    print "1..0 # SKIP Windows 无可用 bash / POSIX 工具（本项目 Windows 只承诺 native 后端；设 RAKUISH_TEST_POSIX=1 可强制跑）\n";
    exit 0;
}
use Rakuish::Loop;
use Rakuish::REPL::Completer;   # 补全实现已迁出 Loop（0.27.2）
use Rakuish::Eval;

subtest "magic 名补全（% 前缀）", {
    my @c = complete-at('%ru', 3);
    ok @c.elems == 1 && @c[0] eq '%run', '输入 %ru 补全为 %run';

    my @all = complete-at('%', 1);
    ok @all.grep(* eq '%help').elems > 0, '只有 % 列出全部 magic';
    ok @all.grep(* eq '%run').elems  > 0, '包含 %run';
};

subtest "shell 命令名补全（! 前缀）", {
    my @c = complete-at('!sh', 3);
    ok @c.grep(* eq '!sh').elems > 0, '能补全出 !sh';
};

subtest "store 键补全（Raku 上下文）", {
    store-set('myvar', 42);
    my @c = complete-at('say myv', 7);
    ok @c.grep(*.ends-with('myvar')).elems > 0, '补全出 myvar';
};

subtest "文件名补全（当前目录）", {
    my @c = complete-at('cat li', 6);
    ok @c.grep(*.ends-with('lib')).elems > 0, '补全出 lib';
};

subtest "返回类型是 List", {
    my @c = complete-at('xyz', 3);
    ok @c ~~ List, '返回 List';
};

done-testing;
