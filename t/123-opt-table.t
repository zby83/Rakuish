use Test;
use Rakuish::REPL::OptTable;

# t/123 —— OptTable：PATH 命令参数结构表（1.32.0）。
# 覆盖：resolve / 指纹 / probe / update+save+load 往返 / 指纹失效 /
# 子命令提取与 opts-of / scan（并发 + 预算）/ off 开关。
# 全部用临时目录当 PATH、临时文件当缓存，不碰真实的 ~/.rakuish/opt-table.json。

my $dir = $*TMPDIR.IO.add("rakuish-opt-table-{$*PID}");
$dir.mkdir;
my $cf = $dir.add('opt-table.json');

my Str $path-key = $*DISTRO.is-win ?? 'Path' !! 'PATH';
my $old-path  = %*ENV{$path-key} // '';
my $old-cache = %*ENV<RAKUISH_OPT_CACHE> // '';
%*ENV<RAKUISH_OPT_CACHE> = $cf.Str;
%*ENV{$path-key} = $dir.Str;

# 夹具：带子命令的「git 型」程序（Windows 用 .cmd、POSIX 用可执行 sh 脚本）。
my $fake;
if $*DISTRO.is-win {
    $fake = $dir.add('rakopt.cmd');
    $fake.spurt("@echo off\r\n"
        ~ "if \"%1\"==\"stash\" (echo usage: rakopt stash [--all] [--keep-index] & exit /b 0)"
        ~ " else if \"%1\"==\"push\" (echo usage: rakopt push [--force] & exit /b 0)\r\n"
        ~ "echo usage: rakopt [--verbose] [--dry-run] [-v] [-q]\r\n"
        ~ "echo Common subcommands:\r\n"
        ~ "echo   stash  Save changes\r\n"
        ~ "echo   push   Upload\r\n");
}
else {
    $fake = $dir.add('rakopt');
    $fake.spurt("#!/bin/sh\n"
        ~ "case \"\$1\" in\n"
        ~ "  stash) echo 'usage: rakopt stash [--all] [--keep-index]';;\n"
        ~ "  push) echo 'usage: rakopt push [--force]';;\n"
        ~ "  *) echo 'usage: rakopt [--verbose] [--dry-run] [-v] [-q]';\n"
        ~ "     echo 'Common subcommands:';\n"
        ~ "     echo '  stash  Save changes';\n"
        ~ "     echo '  push   Upload';;\n"
        ~ "esac\n");
    $fake.chmod(0o755);
}
LEAVE {
    %*ENV<RAKUISH_OPT_CACHE> = $old-cache;
    %*ENV{$path-key} = $old-path;
    Rakuish::REPL::OptTable::forget;
    try { $cf.unlink };
    try { $fake.unlink };
    try { $dir.rmdir };
}

# ── resolve / probe / 子命令提取 ────────────────────────────────────
my $r = Rakuish::REPL::OptTable::resolve-executable('rakopt');
ok $r.defined && $r.Str.contains('rakopt'), 'resolve-executable 找到夹具';

my %e = Rakuish::REPL::OptTable::probe-command('rakopt');
ok %e<options>.grep(* eq '--verbose').elems == 1, '命令级选项提取 --verbose';
ok %e<subcommands>.grep(* eq 'stash').elems == 1, '子命令名提取 stash';
nok %e<subcommands>.grep(* eq 'changes').elems, '描述词不混进子命令名';

# ── update + save + 重新 load 的 lookup 命中 ────────────────────────
Rakuish::REPL::OptTable::update('rakopt', %e);
Rakuish::REPL::OptTable::save;
ok $cf.e, '表已落盘';
Rakuish::REPL::OptTable::forget;                     # 丢内存表，模拟下次进程
my %l = Rakuish::REPL::OptTable::lookup('rakopt');
ok %l.elems, '从磁盘重载后 lookup 命中';
is %l<options>.grep(* eq '--verbose').elems, 1, '重载后选项一致';

# ── 指纹失效：改文件（内容仍可探测）→ lookup 变 miss → 重扫拿新选项 ──
$fake.spurt($*DISTRO.is-win
    ?? "@echo off\r\nif \"%1\"==\"stash\" (echo usage: rakopt stash [--all] & exit /b 0)\r\necho usage: rakopt [--new-opt] [--verbose]\r\necho Common subcommands:\r\necho   stash  Save again\r\n"
    !! "#!/bin/sh\ncase \"\$1\" in stash) echo 'usage: rakopt stash [--all]';; *) echo 'usage: rakopt [--new-opt] [--verbose]'; echo 'Common subcommands:'; echo '  stash  Save again';; esac\n");
nok Rakuish::REPL::OptTable::lookup('rakopt').elems, '文件变化后指纹失效';
my %e2 = Rakuish::REPL::OptTable::probe-command('rakopt');
ok %e2<options>.grep(* eq '--new-opt').elems == 1, '改动后可探测到新选项';
Rakuish::REPL::OptTable::update('rakopt', %e2);
Rakuish::REPL::OptTable::save;

# ── scan：命令级 + 子命令级（opts-of）──────────────────────────────
Rakuish::REPL::OptTable::forget;
Rakuish::REPL::OptTable::scan(:budget(40), :concurrency(2));
my %s = Rakuish::REPL::OptTable::entry-of('rakopt');
ok %s<options>.grep(* eq '--new-opt').elems == 1, 'scan 跳过已指纹新鲜的命令级';
ok (%s<opts-of><stash> // ()).grep(* eq '--all').elems == 1,
    'scan 扫到子命令选项 stash --all';

# ── off 开关：lookup 空、不写盘 ─────────────────────────────────────
%*ENV<RAKUISH_OPT_CACHE> = 'off';
Rakuish::REPL::OptTable::forget;
nok Rakuish::REPL::OptTable::lookup('rakopt').elems, 'off 时 lookup 为空';
my Int $before = $cf.e ?? $cf.s !! 0;
Rakuish::REPL::OptTable::update('rakopt', %e2);
Rakuish::REPL::OptTable::save;
is $cf.e ?? $cf.s !! 0, $before, 'off 时不写表';

done-testing;
