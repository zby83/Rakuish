use Test;
use Rakuish::REPL::OptTable;

# t/124 —— OptTable::is-gui-exe 对 WindowsApps 断链 symlink 别名桩不抛 Failure。
#
# 回归背景：WindowsApps 下的 7z.exe / bash.exe 等是指向 UWP 应用的 symlink，
# 目标被更新后 symlink 会断链。旧实现第一行 `$f.s == 0` 在断链 symlink 上
# 抛 "Failed to find ... while trying to do '.s'" Failure，且 `try` 里的
# `return` 不消费 Failure，泄漏到外层帧，最后在 DESTROY 时裸报一屏 warning
# （`!! v` 后刷屏的正是这个）。修法：先走 `$f.e` 存在性检查，不读 size。

my $dir = $*TMPDIR.IO.add("rakuish-gui-{$*PID}");
$dir.mkdir;
LEAVE { try { $dir.rmdir } }

if $*DISTRO.is-win {
    # 断链 symlink：目标不存在
    my $target = $dir.add("missing-target.exe");
    my $link   = $dir.add("broken-link.exe");
    my $made = try { $link.symlink($target); True };
    if $made {
        my $r = Rakuish::REPL::OptTable::is-gui-exe($link);
        ok $r ~~ Bool && !$r, '断链 symlink 返回 False 且不抛 Failure';
    }
    else {
        skip 'symlink 在当前环境不可用';
    }

    # 0 字节 exe：WindowsApps 别名桩未断链时的形态
    my $zero = $dir.add("zero.exe");
    $zero.spurt('');
    ok !Rakuish::REPL::OptTable::is-gui-exe($zero), '0 字节 exe 返回 False';

    # 正常 console 程序不应误判为 GUI
    ok !Rakuish::REPL::OptTable::is-gui-exe($*EXECUTABLE), 'raku.exe 判为非 GUI';
}
else {
    skip '仅 Windows 测试';
}

done-testing;