use Test;

# 1.35.0 / M6 Tier 1（`-e '<简单表达式>'` 快路径）守卫：
#   · bin/rakuish 先试 Rakuish::Tier1；返回 Nil 才落回完整 CLI；
#   · Tier1 的本地静态依赖只有 Audit + Startup（闭包 3 模块 ≤ 12）；
#   · 简单表达式成功路径行为与完整 CLI 一致；复杂/错误/命令走回退语义不变。

my $root = $*CWD;
my IO::Path $bin = $root.add('bin/rakuish');
my IO::Path $tier = $root.add('lib/Rakuish/Tier1.rakumod');
ok $bin.e, 'bin/rakuish 存在';
ok $tier.e, 'Rakuish::Tier1 模块存在';

my IO::Path $entry = $root.add('lib/Rakuish/Entry.rakumod');
ok $entry.e, 'Rakuish::Entry 入口调度模块存在';
my Str $bin-text = $bin.slurp;
my Str $tier-text = $tier.slurp;
my Str $entry-text = $entry.slurp;
ok $bin-text.contains('Rakuish::Entry') && $entry-text.contains('Rakuish::Tier1'),
    '入口（bin → Rakuish::Entry）保留 Tier 1 快路径接线';
ok $bin-text.contains('Rakuish::Entry') && $entry-text.contains('Rakuish::CLI'),
    '入口仍保留完整 CLI 入口（回退）';
ok $tier-text.contains('unit module Rakuish::Tier1;'), 'Tier1 是独立 unit module';

my @top-use = $tier-text.lines.grep({ .trim.starts-with('use Rakuish::') });
is @top-use.elems, 2, 'Tier1 只有两条 Rakuish 依赖 use（Audit / Startup）';
ok @top-use.join.contains('use Rakuish::Audit;'), 'Tier1 use Audit（审计记录）';
ok @top-use.join.contains('use Rakuish::Startup;'), 'Tier1 use Startup（启动探针）';
nok $tier-text.contains('require Rakuish::') || $tier-text.contains('use Rakuish::CLI'),
    'Tier1 不静态引用 CLI / Session 等重模块（回退由 bin 落回）';
nok $tier-text.contains('REPL::Session'), 'Tier1 不引用 Session';

# 闭包上界：Tier1(1) + Audit(1) + Startup(1) = 3 ≤ 12。
my Int $closure = 1 + @top-use.elems;
cmp-ok $closure, '<=', 12, "Tier1 本地模块闭包 {$closure} ≤ 12";

sub run-rakuish(*@args --> Hash) {
    my $out = $*TMPDIR.add("rakuish-tier1-out-{$*PID}-{now.Int}.txt");
    my $err = $*TMPDIR.add("rakuish-tier1-err-{$*PID}-{now.Int}.txt");
    my $oh = $out.open(:w);
    my $eh = $err.open(:w);
    my $p = run($*EXECUTABLE, '-Ilib', $bin.Str, |@args, :out($oh), :err($eh));
    my Int $rc = $p.exitcode;
    $oh.close; $eh.close;
    my Str $o = $out.e ?? $out.slurp !! '';
    my Str $e = $err.e ?? $err.slurp !! '';
    $out.unlink if $out.e;
    $err.unlink if $err.e;
    %( rc => $rc, out => $o, err => $e );
}

my %e1 = run-rakuish('-e', '1 + 1');
is %e1<rc>, 0, 'Tier1: -e 1 + 1 退出 0';
is %e1<out>.trim, 'Out[1] = 2', 'Tier1: -e 1 + 1 渲染 Out[1] = 2';

my %e2 = run-rakuish('-e', 'say 2 ** 8');
is %e2<rc>, 0, 'Tier1: -e say 退出 0';
is %e2<out>.trim, '256', 'Tier1: say 输出干净（Bool::True 不追加）';

my %e3 = run-rakuish('-e', 'True');
is %e3<rc>, 0, 'Tier1: -e True 退出 0';
is %e3<out>.trim, '', 'Tier1: Bool::True 不渲染';

my %e4 = run-rakuish('-e', 'die "boom"');
is %e4<rc>, 1, 'Tier1: 运行期错误退出 1';
ok %e4<out>.contains('运行错误') && %e4<out>.contains('boom'),
    'Tier1: 运行期错误按 Session 文案形状输出';

my %e5 = run-rakuish('-e', 'my %h = a => 7; %h<a>');
is %e5<rc>, 0, 'Tier1: 带分号声明格回退 CLI 退出 0';
ok %e5<out>.contains('7'), 'Tier1: 带分号声明格回退 CLI 输出 7';

my %e6 = run-rakuish('-e', 'git status');
isnt %e6<rc>, 0, 'Tier1: 编译错误回退 CLI 后非零退出';
ok %e6<out>.contains('Undeclared') || %e6<err>.contains('Undeclared'),
    'Tier1: 编译错误提示来自回退后的完整路径';

done-testing;
