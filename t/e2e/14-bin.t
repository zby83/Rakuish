use Test;

sub repo-root(--> IO::Path) {
    # 从当前工作目录往上找 META6.json（测试与工具都从仓库根启动）。
    # 不用 $?FILE：Win32 上它常丢盘符（形如 \Users\...），拼出来的路径
    # 会被当成"当前盘根相对"，导致 lib / bin 都找错地方（实测）。
    my IO::Path $d = $*CWD.IO.absolute.IO;
    loop {
        return $d if $d.add('META6.json').e;
        my IO::Path $up = $d.parent;
        return $d if $up.absolute.Str eq $d.absolute.Str;
        $d = $up;
    }
}

# 启动器冒烟：bin/rakuish（V3 默认入口）得一直存在、可执行、
# 首行是 shebang、且语法检查通过（两实现分别跑各自的那份 raku）。
# Phase 5a 起还要锁住 v2 兼容入口 bin/rakuish-v2 仍在且语法正确 ——
# 用户还没决定整体下线 v2，这条回归线不能少。
# 注意：真正的"读终端"那段靠 Prompt，只能在 pty 里人工/集成冒烟，
# 这里只锁住"启动器本身没坏"这条 cheapest 的回归线。

my $proj = repo-root();                       # 向上找 META6.json，与目录层级解耦
my $bin  = $proj.add('bin/rakuish');
my $bin2 = $proj.add('bin/rakuish-v2');

plan 6;

ok  $bin.e,                    'bin/rakuish 存在';
# Windows 没有 x 位，且 Rakudo 的 IO::Path.x 在 Windows 上会抛
# `rindex search target requires a concrete string, but got null`
# （PATHEXT 里空扩展名项），所以这条断言只在 POSIX 上有意义。
ok  $*DISTRO.is-win || $bin.x, 'bin/rakuish 有可执行位';

my $first = ($bin.lines.first // '');
ok  $first.starts-with('#!'),  '首行是 shebang';

# 用正在跑这份测试的 raku 自己去做 -c，保证 MoarVM / rakupp 各自校验自己那份
my $proc = run($*EXECUTABLE.Str, '-c', $bin.Str, :out, :err);
my $rc   = $proc.exitcode;
ok  $rc == 0,                  "raku -c 语法检查通过 (rc={$rc})";

ok  $bin2.e,                   'v2 兼容入口 bin/rakuish-v2 仍存在';
my $proc2 = run($*EXECUTABLE.Str, '-c', $bin2.Str, :out, :err);
my $rc2   = $proc2.exitcode;
ok  $rc2 == 0,                 "v2 兼容入口 raku -c 语法检查通过 (rc={$rc2})";
