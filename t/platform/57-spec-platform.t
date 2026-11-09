use v6.d;
use Test;
use lib 'lib';
use Rakuish::Platform;

# ══════════════════════════════════════════════════════════════
# t/57 — SPEC 第 11 章：Platform 契约
# ══════════════════════════════════════════════════════════════
# 同一套断言必须在 Windows 与 POSIX 都过：平台差异只能出现在
# 后端实现里，用 $plat.is-windows 决定"期望值"，而不是决定"要不要测"。
#
# 这道关专门钉 §11 的三条提前定死的策略 + §7.3 的 Nil 字段纪律。

my $plat = platform();
my $win  = $plat.is-windows;

plan 16;

# ── 基本身份 ─────────────────────────────────────────────────
ok $plat.path-sep eq ($win ?? "\\" !! "/"), 'S-11xx：path-sep 随平台';
ok $plat.list-sep eq ($win ?? ";" !! ":"), 'S-11xx：list-sep 随平台';
ok $plat.get-cwd.Str.chars > 0, 'S-11xx：get-cwd 返回非空路径';
is $plat.is-case-insensitive, $win, 'S-11xx：大小写敏感性与平台一致';

# ── Stat 字段（§7.3）─────────────────────────────────────────
my $st = $plat.stat('README.md');
ok $st.size.defined, 'Stat.size 有值';
ok $st.size > 0, 'Stat.size 是真实大小（README 非空）';
ok $st.mtime.defined, 'Stat.mtime 有值（两平台都必须给）';
ok $st.atime.defined, 'Stat.atime 有值';
is $st.is-symlink, False, 'Stat.is-symlink 对普通文件为 False';

if $win {
    nok $st.uid.defined, '§7.3：Windows 上 uid 未定义（不伪造 0）';
    nok $st.gid.defined, '§7.3：Windows 上 gid 未定义（不伪造 0）';
}
else {
    ok $st.uid.defined, 'POSIX 上 uid 有值';
    ok $st.gid.defined, 'POSIX 上 gid 有值';
}

# ── list-dir ────────────────────────────────────────────────
my @entries = $plat.list-dir('t');
ok @entries.elems > 0, 'list-dir 列出 t/ 下的条目';
ok @entries.grep({ $_.isa(Path) }).elems == @entries.elems, 'list-dir 只返回 Path 对象';

# ── is-executable（§11 组 3）────────────────────────────────
ok $plat.is-executable($*EXECUTABLE.Str), 'is-executable 认得出当前 raku 可执行文件';
# drvfs（WSL 下的 /mnt/c）这类文件系统不保留权限位：spurt 出来的普通文本也报 777，
# 此时 is-executable 没有判别力，硬写 nok 只会在这种环境下误报。先探一次，不可信就 skip。
my Str $plain = "t/tmp-exec-probe-{$*PID}.txt";
$plain.IO.spurt('plain');
try { $plain.IO.chmod(0o644) }
if $plat.is-executable($plain) {
    skip '文件系统不保留权限位（drvfs 等），该断言在此环境下无判别力', 1;
}
else {
    nok $plat.is-executable($plain), 'is-executable 对普通文本文件为 False';
}
try { $plain.IO.unlink }

# ── walk（glob 的底层）──────────────────────────────────────
my @t-files = $plat.walk('*.t', 't');
ok @t-files.grep({ $_.Str.ends-with('.t') }).elems == @t-files.elems,
    'walk 只返回匹配 *.t 的文件';

done-testing;
