use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use Rakuish::REPL::Session;
use Rakuish::Sys;

# 最小模式（1.33.0 / Phase 1）—— `-e` 一次性求值的轻量构造。
#
# 背景：`-e` 不需要用户 config（可重复性，ADR-0025）、功能包开关、会话
# 快照。minimal 模式下 TWEAK 跳过 load-config / apply-features / init-snapshot，
# 快照关闭（save-snapshot 首道守卫直接返回，连 Rakuish::Snapshot 都不加载）。
# 求值核心（C1）与命令分流不动 —— 这条必须钉住，否则「轻量」很容易在
# 后续 refactor 里悄悄把求值语义改掉。

my $s = Rakuish::REPL::Session.new(:minimal, :snapshot-prune(False));

ok $s.minimal, 'minimal 标志生效';
nok $s.snapshot-on, 'minimal 快照关闭（-e 无副作用）';
is $s.snapshot-path, '', 'minimal 不初始化快照路径（save-snapshot 首道守卫短路）';
is $s.config.keys.elems, 0, 'minimal 不读用户 config（-e 可重复，不随 ~/.rakuish-config.json 漂移）';
is $s.features.keys.elems, 0, 'minimal 不应用功能包开关';
ok $s.sys.defined, 'minimal 仍建 Sys（求值必需）';
ok $s.shell.defined, 'minimal 仍建 Shell（!eval-line-body 分流直接访问 $!shell，无守卫，C5 禁改）';

# 求值语义不变：minimal 只是少了启动杂项，不是换一条求值路径。
my $r = $s.eval-line('1+1');
ok $r.ok, 'minimal 求值 1+1 成功';
is $r.value, 2, 'minimal 求值结果 = 2';

# 声明重放（跨格变量）—— 组合式重构验证过的核心语义。
$s.eval-line('my $x = 7;');
my $r2 = $s.eval-line('$x * 3');
ok $r2.ok, 'minimal 跨格变量/声明重放成功';
is $r2.value, 21, '声明重放结果 = 21';

# 非 minimal（默认）对照：快照仍是默认开。
my $s2 = Rakuish::REPL::Session.new(:snapshot-prune(False));
ok $s2.snapshot-on, '默认 Session 快照仍开（交互 REPL 不受影响）';
nok $s2.minimal, '默认 Session 非 minimal';

# save-snapshot 在 minimal 下必须**不加载** Rakuish::Snapshot ——
# 间接断言：快照关闭 + 空路径时返回空，且不因缺模块而炸。
my @skips = $s.save-snapshot(:force);
is @skips.elems, 0, 'minimal save-snapshot 短路返回空（不加载快照模块）';

done-testing;
