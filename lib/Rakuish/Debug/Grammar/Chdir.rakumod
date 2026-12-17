# Rakuish::Debug::Grammar::Chdir —— 子进程侧的 cwd 切换（1.17.0 / ADR-0082）
#
# Proc::Async 的 :cwd 在 Rakudo 2026.11 / Windows 实测被忽略（子进程仍用父进程
# 的 cwd），而 rakuish 的 `cd` 只改会话值、不 chdir。父进程因此通过
# RAKUISH_DEBUG_CWD 传目标目录，本模块在编译期（脚本 mainline 之前）切过去。
#
# 只由 -M 预载，不导出任何东西；变量缺失或目录无效时安静地保持父进程 cwd。
unit module Rakuish::Debug::Grammar::Chdir;

# 用 mainline 而不是 BEGIN：模块被预编译后，BEGIN 只在预编译时跑过一次，
# 加载时不会重放（实测子进程 cwd 没变）；mainline 则在每次加载时执行。
{
        my $dir = %*ENV<RAKUISH_DEBUG_CWD>;
        if $dir.defined && $dir ne '' && $dir.IO.d {
            try { chdir($dir) };
        }
}
