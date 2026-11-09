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
use Rakuish::REPL::Magic;   # run-magic 已迁出 Loop
use Rakuish::Eval;

class Sink {
    has @.lines;
    method say($s --> Nil) { @.lines.push: $s.Str; Nil }
    method text(--> Str) { @.lines.join("\n") }
}

sub run-magic-capture(Str $cmd --> Sink) {
    my $sink = Sink.new;
    temp $*OUT = $sink;
    run-magic($cmd);
    $sink
}

my $dir = $*CWD.add('08-tmp');
$dir.mkdir;
my $script = $dir.add('demo.sh');
$script.spurt("#!/bin/sh\necho hello-from-script\n");

subtest "run-magic：跑通脚本并给汇总块", {
    my $s = run-magic-capture('run ' ~ $script.Str);
    ok $s.text.contains('exit 0'),     '汇总块有 exit 0';
    ok $s.text.contains('stdout 1'),   'stdout 1 行（脚本输出一行）';
};

subtest "run-magic：--numbers 给行号", {
    my $s = run-magic-capture('run --numbers ' ~ $script.Str);
    ok $s.text.contains('1 ' ~ chr(0x2502) ~ ' hello-from-script'),
       '第一行带行号';
    ok $s.text.contains('exit 0'), '仍有汇总块';
};

subtest "run-magic：脚本不存在给报错 + 127 汇总", {
    my $s = run-magic-capture('run nope-not-here.sh');
    ok $s.text.contains('找不到脚本'), '有报错';
    ok $s.text.contains('exit 127'),   '汇总 exit 127';
};

subtest "run-magic：无参数给用法", {
    my $s = run-magic-capture('run');
    ok $s.text.contains('用法'), '提示用法';
};

# run-magic 会在 $dir 里留下不止 $script 本身的东西，直接 rmdir 会抛
# "directory not empty"，让整文件 rc=1（断言全绿却判失败）。递归清干净。
sub nuke(IO::Path $d) {
    return unless $d.e;
    for $d.dir { .d ?? nuke($_) !! (try .unlink) }
    try $d.rmdir;
}
nuke($dir);

done-testing;
