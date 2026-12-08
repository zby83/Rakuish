use v6.d;
use Test;
use lib 'lib';

use Rakuish::REPL::Session;
use Rakuish::Sys;

# 1.17.0 / ADR-0082：grammar / regex 调试（gprof / gdebug / rxdebug）测试。
#
# 三个命令全部跑在独立子进程里，所以默认只测**可离线判定**的部分：
#   · 命令表派发（op）、用法文案、参数校验、脚本不存在的错误；
#   · 引擎 / notebook 模式（input-handler 已注入）一律拒绝；
#   · 用法路径不写 history（LEAVE 里的 !mark-recorded）。
#
# live 冒烟需要 Grammar::Profiler::Simple / Grammar::Debugger / Grammar::Tracer，
# 由 RAKUISH_GRAMMAR_LIVE=1 门控；缺模块时逐项 skip（与 t/112 同一口径）。
# 临时脚本放在会话 cwd 下，用来顺带验证 Chdir 子进程 cwd 确实生效。

# 收集器：只实现 role 用到的 print / say / flush。
class Sink {
    has Str $.buf is rw = '';
    method print($s) { $!buf ~= $s.Str }
    method say($s)   { $!buf ~= $s.Str ~ "\n" }
    method flush()   { }
}

# 与 role 相同的探测方式：只查仓库，不在测试进程里加载 Grammar::*（避免
# 安装它们的 EXPORTHOW，污染本进程后续的动态编译）。
sub module-present(Str $name --> Bool) {
    (try { $*REPO.resolve(CompUnit::DependencySpecification.new(:short-name($name))) }).defined;
}

sub fwd(IO::Path $p --> Str) { $p.Str.subst('\\', '/', :g) }

my Bool $live = (%*ENV<RAKUISH_GRAMMAR_LIVE> // '') eq '1';

# ── 场景 1：命令表派发、用法与参数校验 ───────────────────────────────
{
    my $s = Rakuish::REPL::Session.new;
    for <gprof gdebug rxdebug> -> $cmd {
        my $r = $s.eval-line($cmd);
        ok $r.ok, "{$cmd} 裸写返回用法（不报错）";
        is $r.op // '', $cmd, "{$cmd} 经命令表派发（op={$cmd}）";
        like ($r.out // ''), /'用法: ' $cmd/, "{$cmd} 打印用法";
    }
    is $s.history.elems, 0, '三个用法命令都不写 history（!mark-recorded）';

    my $rx1 = $s.eval-line('rxdebug a');
    nok $rx1.ok, 'rxdebug 少一个参数返回失败';
    is $rx1.op // '', 'rxdebug', '参数不足仍标记 op=rxdebug';
    like ($rx1.err // ''), /'两个参数'/, 'rxdebug 错误文案指出需要两个参数';

    for <gprof gdebug> -> $cmd {
        my $r = $s.eval-line("{$cmd} no-such-file-xyz.raku");
        nok $r.ok, "{$cmd} 不存在的脚本返回失败";
        is $r.op // '', $cmd, "{$cmd} 失败仍标记 op={$cmd}";
        like ($r.err // ''), /'脚本不存在'/, "{$cmd} 错误文案指出脚本不存在";
    }
}

# ── 场景 2：引擎 / notebook 模式拒绝（没有可交互终端）────────────────
{
    my $s = Rakuish::REPL::Session.new;
    $s.input-handler = -> $msg { '' };

    for <gprof gdebug> -> $cmd {
        my $r = $s.eval-line("{$cmd} anything.raku");
        nok $r.ok, "{$cmd} 在引擎 / notebook 模式拒绝启动";
        like ($r.err // ''), /'终端'/, "{$cmd} 拒绝文案说明没有可交互终端";
    }

    my $rx = $s.eval-line(Q{rxdebug '\d+' '123'});
    nok $rx.ok, 'rxdebug 在引擎 / notebook 模式同样拒绝';
    like ($rx.err // ''), /'终端'/, 'rxdebug 拒绝文案同样说明没有终端';
}

# ── 场景 3：live 冒烟（默认跳过）────────────────────────────────────
# 每个命令各自判断模块，缺哪个就只 skip 那一条。

{
    if !$live {
        skip 'live 冒烟未开启（设 RAKUISH_GRAMMAR_LIVE=1 才跑）', 1;
    }
    elsif !module-present('Grammar::Tracer') {
        skip 'Grammar::Tracer 未安装', 1;
    }
    else {
        my $tmp = $*TMPDIR.add("rakuish-113-rx-{$*PID}");
        $tmp.mkdir unless $tmp.d;
        my $sys = Rakuish::Sys.new(:all-drives);
        $sys.cd($tmp);
        my $s = Rakuish::REPL::Session.new(:sys($sys));
        my $sink = Sink.new;
        my $r;
        { my $*OUT = $sink; $r = $s.eval-line(Q{rxdebug '\d+' '123'}); }
        ok $r.ok, 'live：rxdebug 正常退出（exit=0）';
        like $sink.buf, /'MATCH: 123'/, 'live：rxdebug 输出匹配结果';
        try { $tmp.rmdir if $tmp.d && !$tmp.dir };
    }
}

{
    if !$live {
        skip 'live 冒烟未开启（设 RAKUISH_GRAMMAR_LIVE=1 才跑）', 1;
    }
    elsif !module-present('Grammar::Profiler::Simple') {
        skip 'Grammar::Profiler::Simple 未安装', 1;
    }
    else {
        my $tmp = $*TMPDIR.add("rakuish-113-prof-{$*PID}");
        $tmp.mkdir unless $tmp.d;
        my $script = $tmp.add('p.raku');
        $script.spurt(
            'grammar G { token TOP { \d+ } }' ~ "\n"
            ~ 'my $m = G.parse("42");' ~ "\n"
            ~ 'say "parsed" if $m.defined;' ~ "\n"
            ~ 'say "rel-ok" if "rel.txt".IO.slurp.trim eq "rel-ok";' ~ "\n"
        );
        $tmp.add('rel.txt').spurt("rel-ok\n");

        my $sys = Rakuish::Sys.new(:all-drives);
        $sys.cd($tmp);
        my $s = Rakuish::REPL::Session.new(:sys($sys));
        my $sink = Sink.new;
        my $r;
        { my $*OUT = $sink; $r = $s.eval-line('gprof ' ~ fwd($script)); }

        ok $r.ok, 'live：gprof 正常退出（exit=0）';
        like $sink.buf, /'parsed'/, 'live：gprof 跑完脚本本身';
        like $sink.buf, /'规则耗时报告'/, 'live：gprof 结束时打印耗时报告';
        like $sink.buf, /'TOP'/, 'live：报告里有脚本的规则名';
        like $sink.buf, /'rel-ok'/, 'live：子进程在会话 cwd 里运行（Chdir 生效）';

        try { $script.unlink if $script.e };
        try { $tmp.add('rel.txt').unlink if $tmp.add('rel.txt').e };
        try { $tmp.rmdir if $tmp.d && !$tmp.dir };
    }
}

{
    if !$live {
        skip 'live 冒烟未开启（设 RAKUISH_GRAMMAR_LIVE=1 才跑）', 1;
    }
    elsif !module-present('Grammar::Debugger') {
        skip 'Grammar::Debugger 未安装', 1;
    }
    else {
        my $tmp = $*TMPDIR.add("rakuish-113-gdb-{$*PID}");
        $tmp.mkdir unless $tmp.d;
        my $script = $tmp.add('d.raku');
        $script.spurt(
            'grammar G { token TOP { \d+ } }' ~ "\n"
            ~ 'G.parse("42");' ~ "\n"
        );

        my $sys = Rakuish::Sys.new(:all-drives);
        $sys.cd($tmp);
        my $s = Rakuish::REPL::Session.new(:sys($sys));
        $s.read-line = -> { 'q' };
        my $sink = Sink.new;
        my $r;
        { my $*OUT = $sink; $r = $s.eval-line('gdebug ' ~ fwd($script)); }

        ok $r.ok, 'live：gdebug 在 q 之后正常退出';
        like $sink.buf, /'gdebug'/, 'live：gdebug 打出就绪提示';

        try { $script.unlink if $script.e };
        try { $tmp.rmdir if $tmp.d && !$tmp.dir };
    }
}

done-testing;
