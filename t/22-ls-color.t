use lib "lib";
use Test;
use Rakuish::Loop;

# 输出收集器：把 $*OUT 换成只实现 say 的对象，截住 drive 的全部输出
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

plan 14;

# ── 单元：list-dir-colored ──
ok list-dir-colored('', :color(True)).contains("\e["),      '彩色含 ANSI 转义';
ok list-dir-colored('', :color(True)).contains('lib/'),    '彩色列出 lib/（目录带 /）';
ok !(list-dir-colored('', :color(False)).contains("\e[")), '无颜色时不含 ANSI';
ok list-dir-colored('', :color(False)).contains('lib/'),   '无颜色也正常列出 lib/';
ok list-dir-colored('', :long(True), :color(False)).contains('d lib/'), 'll 长格式含 d 前缀';
ok list-dir-colored('/no/such/dir', :color(False)).contains('不是目录'), '错误目录给中文报错';

# ── 集成：裸 ls / ll 走内建 ──
my $s = run-capture('ls', :color(True));
ok $s.text.contains('lib/'), 'drive: 裸 ls 列出目录';
ok $s.text.contains("\e["),  'drive: ls 带 ANSI 颜色';
my $s2 = run-capture('ll', :color(False));
ok $s2.text.contains('d lib/'), 'drive: 裸 ll 长格式';

# ── 单元：ls-colorize（给真实 shell 的 ls 补 --color=always）──
is ls-colorize('ls'),          'ls --color=always',       '裸 ls 补 --color=always';
is ls-colorize('ls -l'),       'ls --color=always -l',    '带参数时插在 ls 之后';
is ls-colorize('ls --color=auto'), 'ls --color=auto',     '已带 --color 不重复加';
is ls-colorize('echo hello'),  'echo hello',              '非 ls 原样返回';

# ── 集成：!ls 走真实 shell（直通路径，输出到终端而非收集器，只验证不崩）──
lives-ok { run-capture('!ls', :color(False)) }, 'drive: !ls 走真实 shell 不崩';

done-testing;
