use lib "lib";
use Test;
use Rakuish::Loop;

# 与 t/04-loop.t 同款输出收集器：把 $*OUT.say 截进 Sink
class Sink {
    has @.lines;
    method say($s --> Nil) { @.lines.push: $s.Str; Nil }
    method text(--> Str) { @.lines.join("\n") }
}
sub run-capture(*@script, Bool :$color = False --> Sink) {
    my $sink = Sink.new;
    temp $*OUT = $sink;
    drive(reader-from(@script), :$color);
    $sink
}

my $start = $*CWD.Str;

subtest "change-dir 直接调用", {
    my $m = change-dir('/tmp');
    ok $m.contains('cd →'), '返回成功信息';
    is $*CWD.Str, '/tmp', 'cd /tmp 后 $*CWD 更新';
    my $bad = change-dir('/no/such/dir/xyz');
    ok $bad.contains('不是目录或不存在'), '不存在目录报错';
    my $h = change-dir('');
    ok $h.contains('cd →'), '无参 cd 回家目录';
    is $*CWD.Str, (%*ENV<HOME> // $*HOME.Str), '回到家目录';
};

subtest "drive 拦截：裸 cd", {
    my $s = run-capture('cd /tmp');
    ok $s.text.contains('cd → /tmp'), '裸 cd /tmp 输出切换信息';
    is $*CWD.Str, '/tmp', '裸 cd 改了 REPL 目录';
};

subtest "drive 拦截：!cd 与 %cd", {
    my $s1 = run-capture('!cd /tmp');
    ok $s1.text.contains('cd → /tmp'), '!cd /tmp 生效';
    is $*CWD.Str, '/tmp', '!cd 改了 REPL 目录';
    my $s2 = run-capture('%cd /tmp');
    ok $s2.text.contains('cd → /tmp'), '%cd /tmp 生效';
};

subtest "drive 拦截：cd 含 \$HOME 展开", {
    my $s = run-capture('cd $HOME');
    ok $s.text.contains('cd →'), 'cd \$HOME 展开并切换';
    is $*CWD.Str, (%*ENV<HOME> // $*HOME.Str), '切到 HOME';
};

subtest "drive 拦截：相对路径 cd", {
    change-dir('/tmp');
    my $s = run-capture('cd ..');
    ok $s.text.contains('cd →'), 'cd .. 生效';
};

# ── 0.16.3：相对路径必须**归一化** ──────────────────────────────────────
# 以前 `cd ..` 停在 `/tmp/..`、`cd ../..` 拼出 `/home/zby/../..//..` ——
# 提示符、`pwd`、`PWD` 一直挂着脏路径（用户实测截图）。bash 的行为是
# `cd ..` 之后 `pwd` 打印父目录本身，所以这里锁「归一化」而不是「能进」。
subtest "相对路径 cd 归一化：裸 cd", {
    change-dir('/tmp');
    my $s = run-capture('cd ..');
    is $*CWD.Str, '/', 'cd .. 落在父目录本身，不是 /tmp/..';
    ok !$s.text.contains('/tmp/..'), "输出里不残留未归一化的路径：{$s.text}";
};

subtest "相对路径 cd 归一化：多段相对路径", {
    change-dir('/tmp');
    my $s = run-capture('cd ../..');
    is $*CWD.Str, '/', 'cd ../.. 落在 /';
    ok !$s.text.contains('//'), "输出里没有双斜杠：{$s.text}";
};

subtest "相对路径 cd 归一化：%cd（走 change-dir 那条路）", {
    change-dir('/tmp');
    my $s = run-capture('%cd ..');
    is $*CWD.Str, '/', '%cd .. 落在父目录本身';
    ok !$s.text.contains('/tmp/..'), "输出里不残留未归一化的路径：{$s.text}";
};

subtest "相对路径 cd 归一化：change-dir 直接调用", {
    change-dir('/tmp');
    my $m = change-dir('..');
    ok $m.contains('cd →'), '返回成功信息';
    is $*CWD.Str, '/', 'change-dir("..") 落在父目录本身';
    ok !$m.contains('/tmp/..'), "输出里不残留未归一化的路径：{$m}";
};

# 复位，避免本进程遗留非预期 cwd
change-dir($start);
done-testing;
