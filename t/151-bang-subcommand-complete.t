use Test;
use Rakuish::Sys;
use Rakuish::REPL::OptTable;
use Rakuish::REPL::Shell;
use Rakuish::REPL::Session;

# t/151 —— `!` / `!!` 子命令与选项补全回归（1.58.1 / ADR-0102 补记）。
# 覆盖：
#   ① 本地化分组帮助（含 UTF-8 0x85 字节）不被 latin1 拆行，能提取子命令；
#   ② 只有 .bat/.cmd 包装的命令在 `!cmd -` 探测时不再异步裸抛崩引擎；
#   ③ `!!cmd ` 子命令补全、`!!cmd pub` 过滤、`!!cmd publish --` 子命令选项；
#   ④ 仅支持 `help <sub>` 的命令在 probe-subcommand(:help-sub) 下提取选项；
#   ⑤ 非零退出但仍有帮助文本时不丢选项；超时/失败不发散。
# 夹具跨平台：Windows 用 .cmd（UTF-8 无 BOM），POSIX 用可执行 sh 脚本。

my $dir = $*TMPDIR.IO.add("rakuish-bang-sub-{$*PID}");
$dir.mkdir;
my $root = $dir.add('root');
$root.mkdir;
my $cf = $dir.add('opt-table.json');

my Str $path-key  = $*DISTRO.is-win ?? 'Path' !! 'PATH';
my Str $old-path  = (%*ENV{$path-key} // '').Str;
my Str $old-cache = (%*ENV<RAKUISH_OPT_CACHE> // '').Str;
%*ENV<RAKUISH_OPT_CACHE> = $cf.Str;
%*ENV{$path-key} = $dir.Str;

# 夹具：顶层是中文分组帮助（`包` 的 UTF-8 是 E5 8C 85，含 0x85 NEL 字节），
# 子命令选项只从 `help <sub>` 可得；`<sub> -h` / `<sub> --help` 刻意失败，
# 用来证明 help-sub 分支和 probe-args 对非零退出的容错。
my $fake;
if $*DISTRO.is-win {
    $fake = $dir.add('rktool.cmd');
    my @bat = (
        '@echo off',
        'if "%~1"=="" goto bad',
        'if "%~1"=="--help" goto top',
        'if "%~1"=="-h" goto top',
        'if "%~1"=="help" goto help',
        ':bad',
        'echo bad usage 1>&2',
        'exit /b 1',
        ':top',
        'echo 用法: rktool [--verbose] [--dry-run]',
        'echo.',
        'echo 包管理   publish  install  help',
        'exit /b 0',
        ':help',
        'if "%~2"=="publish" goto pubhelp',
        'if "%~2"=="install" goto insthelp',
        'exit /b 1',
        ':pubhelp',
        'echo 用法: rktool publish [--dry] [--force] [--remote]',
        'exit /b 0',
        ':insthelp',
        'echo 用法: rktool install [--global] [--user]',
        'exit /b 0',
    );
    $fake.spurt(@bat.join("\r\n") ~ "\r\n");
}
else {
    $fake = $dir.add('rktool');
    $fake.spurt(
        "#!/bin/sh\n"
        ~ "case \"\$1\" in\n"
        ~ "  --help|-h)\n"
        ~ "    printf '%s\\n' '用法: rktool [--verbose] [--dry-run]' '' '包管理   publish  install  help'\n"
        ~ "    exit 0 ;;\n"
        ~ "  help)\n"
        ~ "    case \"\$2\" in\n"
        ~ "      publish) printf '%s\\n' '用法: rktool publish [--dry] [--force] [--remote]'; exit 0 ;;\n"
        ~ "      install) printf '%s\\n' '用法: rktool install [--global] [--user]'; exit 0 ;;\n"
        ~ "      *) exit 1 ;;\n"
        ~ "    esac ;;\n"
        ~ "  *)\n"
        ~ "    printf '%s\\n' 'bad usage' >&2\n"
        ~ "    exit 1 ;;\n"
        ~ "esac\n");
    $fake.chmod(0o755);
}

LEAVE {
    %*ENV{$path-key} = $old-path;
    %*ENV<RAKUISH_OPT_CACHE> = $old-cache;
    Rakuish::REPL::OptTable::forget;
    try { $cf.unlink }
    try { $fake.unlink }
    try { $root.rmdir }
    try { $dir.rmdir }
}

my $r = Rakuish::REPL::OptTable::resolve-executable('rktool');
ok $r.defined && $r.Str.contains('rktool'), 'resolve-executable 找到夹具（含包装后缀）';

# ── ① probe-args：0x85 等 C1 控制字符不得拆行 ─────────────────────────
my ($pt, $ptimed) = Rakuish::REPL::OptTable::probe-args($r, ['--help'], :budget(2.5e0));
ok !$ptimed, 'probe-args 探测顶层帮助不超时';
nok $pt.ords.first({ $_ >= 0x80 && $_ <= 0x9F }).defined,
    'probe-args 清理了 latin1 高位控制字符（0x80..0x9F），不会被 NEL 拆行';
ok $pt.contains('¤'), '高位字节被压成非 ASCII 占位符';
ok $pt.lines.first({ .contains('¤') && .contains('publish') }).defined,
    '中文分组头与 publish 保持在同一行';

# ── ② probe-command / 分组本地化帮助 ─────────────────────────────────
my %e = Rakuish::REPL::OptTable::probe-command('rktool', :budget(2.5e0));
ok (%e<options> // ()).grep(* eq '--verbose').elems == 1, '顶层选项提取 --verbose';
ok (%e<options> // ()).grep(* eq '--dry-run').elems == 1, '顶层选项提取 --dry-run';
for <publish install help> -> $sub {
    ok (%e<subcommands> // ()).grep(* eq $sub).elems == 1,
        "中文分组帮助提取子命令 {$sub}";
}

# ── ③ probe-subcommand：help <sub> 优先，非零退出不丢/不崩 ──────────────
my ($ht, $htimed) = Rakuish::REPL::OptTable::probe-subcommand(
    $r, 'publish', :budget(2.5e0), :help-sub(True));
ok !$htimed, 'probe-subcommand(:help-sub) 不超时';
my @hopts = Rakuish::REPL::OptTable::extract-opts($ht);
for <--dry --force --remote> -> $o {
    ok @hopts.grep(* eq $o).elems == 1, "help publish 提取选项 {$o}";
}

my ($nt, $ntimed) = Rakuish::REPL::OptTable::probe-subcommand(
    $r, 'publish', :budget(2.5e0), :help-sub(False));
ok !$ntimed, '子命令 -h/--help 非零退出时 probe-subcommand 正常返回';
is Rakuish::REPL::OptTable::extract-opts($nt).elems, 0,
   '失败子命令不产生伪选项';

# ── ④ Shell：`!cmd -` 不崩，`!!cmd ` 子命令，`!!cmd sub --` 选项 ────────
my $sys = Rakuish::Sys.new(:root($root), :cwd($root));
my $sh  = Rakuish::REPL::Shell.new(:sys($sys));

my Str $opt-line = '!rktool -';
my @oo = $sh.completions($opt-line, $opt-line.chars);
ok @oo.grep({ $_ eq '!rktool --verbose ' }).elems == 1,
   '!cmd - 在 .cmd/.sh 包装上正常补出 --verbose（旧 Proc::Async 裸 spawn 崩溃路径）';
ok @oo.grep({ $_ eq '!rktool --dry-run ' }).elems == 1,
   '!cmd - 同时补出 --dry-run';

my Str $sub-line = '!!rktool ';
my @subs = $sh.completions($sub-line, $sub-line.chars);
for <publish install help> -> $sub {
    ok @subs.grep({ $_ eq "!!rktool {$sub} " }).elems == 1,
        "!!cmd 空格后补出子命令 {$sub}";
}
nok @subs.first({ .contains('--verbose') }).defined,
    '子命令位不混入顶层选项';

my Str $pub-line = '!!rktool pub';
my @pub = $sh.completions($pub-line, $pub-line.chars);
is @pub.elems, 1, '!!cmd pub 前缀过滤只剩 publish';
is @pub[0], '!!rktool publish ', '!!cmd pub 候选为完整替换行';

my Str $po-line = '!!rktool publish --';
my @po = $sh.completions($po-line, $po-line.chars);
for <--dry --force --remote> -> $o {
    ok @po.grep({ $_ eq "!!rktool publish {$o} " }).elems == 1,
        "!!cmd sub -- 补出子命令选项 {$o}";
}
nok @po.first({ .contains('--verbose') }).defined,
    '子命令选项位不混入顶层 --verbose';

my Str $meta-line = '! --tty rktool ';
my @meta = $sh.completions($meta-line, $meta-line.chars);
ok @meta.grep({ $_ eq '! --tty rktool publish ' }).elems == 1,
   '! --tty cmd 空格后同样按子命令补全';

# ── ⑤ Session 合并层（真实 REPL 补全入口）保留这些候选 ─────────────────
my $sess = Rakuish::REPL::Session.new(:sys($sys), :minimal(True));
my @sc = $sess.completions($sub-line, $sub-line.chars);
ok @sc.grep({ $_ eq '!!rktool publish ' }).elems == 1,
   'Session.completions 保留 !! 子命令补全候选';
my @sp = $sess.completions($po-line, $po-line.chars);
ok @sp.grep({ $_ eq '!!rktool publish --remote ' }).elems == 1,
   'Session.completions 保留 !! 子命令选项补全候选';

done-testing;
