use v6.d;
use Test;
use Rakuish::Shell::Platform;

# Platform 契约测试（docs/ARCH-REVIEW-WINDOWS.md §6.2）
# 这层是「唯一系统出口」，断言必须跨平台成立：MSWin32 与 linux 都绿。

plan 18;

# ── tmpdir ────────────────────────────────────────────────────────
my $td = tmpdir();
ok $td.defined, 'tmpdir 返回已定义值';
is $td.WHAT.raku, 'IO::Path', 'tmpdir 的契约类型是 IO::Path';
ok default-tmpdir().chars > 0, 'default-tmpdir 返回非空 Str';

# ── path-sep / path-dirs / env-path ───────────────────────────────
ok path-sep() (elem) (':', ';'), 'path-sep 只能是 : 或 ;';
is path-sep(), ($*DISTRO.is-win ?? ';' !! ':'), 'path-sep 与实际平台一致';

my @dirs = path-dirs();
ok @dirs.elems > 0, 'path-dirs 非空';
ok !@dirs.grep(*.trim.chars == 0), 'path-dirs 不含空段';
ok @dirs.grep({ .contains(path-sep) }).elems == 0, 'path-dirs 的每项都不含分隔符';

# ── which ─────────────────────────────────────────────────────────
my $self-exe = $*EXECUTABLE.IO.basename;
my $found = which($self-exe);
ok $found.defined, "which 能就地找到当前解释器（{$self-exe}）";
ok (which('rakuish-definitely-not-a-command-xyz')).defined == False,
   'which 对不存在的命令返回未定义的 IO::Path';

# ── spawn-capture ─────────────────────────────────────────────────
my %r = spawn-capture([$*EXECUTABLE, '-e', 'print "hi"; note "err"; exit 3']);
is %r<code>, 3, 'spawn-capture 拿到退出码';
is %r<stdout>, 'hi', 'spawn-capture 拿到 stdout';
ok %r<stderr>.contains('err'), 'spawn-capture 拿到 stderr';

my $probe-env = '%' ~ '*ENV<RAKUISH_PROBE>';
my %env-r = spawn-capture([$*EXECUTABLE, '-e', 'say ' ~ $probe-env], :env({ RAKUISH_PROBE => 'v42' }));
ok %env-r<stdout>.contains('v42'), ':env 能注入子进程环境';

# ── env-to-file / env-from-file ───────────────────────────────────
my $snap = $*TMPDIR.add("rakuish-envprobe-{$*PID}.txt");
my %in =
    'PLAIN'   => 'value',
    'EMPTY'   => '',
    'NEWLINE' => "a\nb",
    'BSLASH'  => 'c\d',
    'EQSIGN'  => 'e=f',
    'UTF8'    => '中文-值',
;
env-to-file(%in, $snap);
ok $snap.e, 'env-to-file 落盘';
my %out = env-from-file($snap);
is-deeply %out, %in, 'env 快照往返无损（换行 / 反斜杠 / 等号 / 中文）';
my %missing = env-from-file($*TMPDIR.add("rakuish-nonexistent-{$*PID}.txt"));
is %missing.elems, 0, 'env-from-file 对不存在的文件返回空 Hash';
$snap.unlink if $snap.e;

# ── norm-exitcode ─────────────────────────────────────────────────
is norm-exitcode(4294967295), -1, 'norm-exitcode 把 32 位无符号值归一为负数';

done-testing;
