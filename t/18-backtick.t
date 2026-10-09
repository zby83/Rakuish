use Test;
use lib 'lib';
use Rakuish::Loop;
use Rakuish::Eval;
use Rakuish::Slow;

plan 4;

sub clean-store {
    for store-keys() -> $k { store-del($k) }
}

# 1) 分类与去引号
subtest 'kind-of / strip-backticks', {
    plan 4;
    is kind-of('`echo hi`'), 'shellq', '反引号整行 = shellq';
    is kind-of('`x`'),        'shellq', '单字符命令也算';
    is kind-of('`'),           'raku',  '只有反引号（无闭合）当 Raku';
    is strip-backticks('  `echo hi`  '), 'echo hi', '去首尾反引号并 trim';
};

# 2) 渲染：单行同行、多行原样
subtest 'render-shell-capture', {
    plan 3;
    my $one = render-shell-capture(3, 'hi', :color(False));
    ok $one.contains('Out[3]:') && $one.contains('hi'), '单行显示 Out[n] 与值';
    my $multi = render-shell-capture(4, "a\nb\n", :color(False));
    ok $multi.contains('  a') && $multi.contains('  b'), '多行每行原样、加 2 空格缩进';
    my $empty = render-shell-capture(5, '', :color(False));
    ok $empty.contains('Out[5]:'), '空输出仍打印标签';
};

# 3) 真实 shell 捕获基础设施
subtest 'run-shell 捕获 stdout', {
    plan 1;
    my $r = run-shell('echo captured-xyz', :capture(True));
    ok $r.stdout.contains('captured-xyz'), '捕获到 shell 输出';
};

# 4) 端到端：反引号走 shellq，Out[n] 显示捕获值，并写入 %STORE<_>
subtest '端到端 run-loop 反引号捕获', {
    plan 3;
    clean-store();
    class Sink {
        has @.lines;
        method say($s --> Nil)   { @.lines.push: $s.Str; Nil }
        method print($s --> Nil) { @.lines.push: $s.Str; Nil }
        method text(--> Str) { @.lines.join("\n") }
    }
    my $sink = Sink.new;
    my &rd = reader-from('`echo captured-xyz`', '%quit');
    {
        temp $*OUT = $sink;
        run-loop(:color(False), :read-line(&rd));
    }
    ok $sink.text.contains('Out[1]:'), '反引号 cell 显示 Out[1]';
    ok $sink.text.contains('captured-xyz'), '捕获的 shell 输出出现在 Out';
    is store-get('_'), 'captured-xyz', '捕获值存入 %STORE<_> 可复用';
};

done-testing;
