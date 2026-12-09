use Test;
use JSON::Fast;
use Rakuish::Sys;
use Rakuish::Feature;
use Rakuish::REPL::Session;

# 1.21.0 / ADR-0086：可插拔功能包。
#   注册表是纯数据；配置 / 环境变量 / REPL 命令三条入口合并到同一份状态；
#   关闭的功能必须给出明确提示，不能静默落回 Raku。

my $dir = $*TMPDIR.IO.add("rakuish-feature-{$*PID}");
$dir.mkdir;
LEAVE {
    try { for $dir.dir -> $f { $f.unlink } }
    try { $dir.rmdir }
}

# ── §1 注册表与默认值 ────────────────────────────────────────────────
is feature-names().join(','), 'chart,debug-tui,grammar-debug,seek,sync',
   '功能包名单稳定';

my %def = feature-defaults();
ok %def<chart>,          'chart 默认开';
ok %def<debug-tui>,      'debug-tui 默认开';
ok %def<grammar-debug>,  'grammar-debug 默认开';
nok %def<sync>,          'sync 默认关';
ok %def<seek>,          'seek 默认开（无必装依赖）';

is feature-spec('sync')<deps>.List.join(','), 'DB::SQLite', 'sync 声明可选依赖';
is feature-spec('seek')<commands>.List.join(','), 'seek', 'seek 声明命令';
is feature-spec('nope').elems, 0, '未知功能返回空 spec';

# ── §2 解析优先级：默认 < 配置 < 环境变量 ────────────────────────────
ok resolve-features(%(features => %(sync => True)))<sync>,
   '配置 features 段可打开 sync';
nok resolve-features(%(features => %(chart => 'off')))<chart>,
   '配置里的字符串 off 也当关闭';
nok resolve-features(%(), env => '-chart')<chart>,
   '环境变量可关闭默认开启的功能';
nok resolve-features(%(features => %(chart => True)), env => '-chart')<chart>,
   '环境变量优先于配置';
ok resolve-features(%(features => %(sync => False)), env => '+sync')<sync>,
   '环境变量 + 可打开配置关闭的功能';

# ── §3 命令行 flag 解析 ──────────────────────────────────────────────
my %f = feature-flag-argv(('--enable=sync,seek', '--disable=chart', '-e', '1 + 1'));
is %f<rest>.join(' '), '-e 1 + 1', '功能选项之后的首参原样保留';
is %f<enable>.join(','), 'sync,seek', '--enable 收到多个名字';
is %f<disable>.join(','), 'chart', '--disable 收到名字';
is flag-env-tokens(%f), 'sync,seek,-chart', 'flag 折成环境变量 token';

my %show = feature-flag-argv(['--features']);
ok %show<show>, '--features 置 show';
is %show<rest>.elems, 0, '--features 不残留参数';

ok feature-report().contains('sync'), '报告列出 sync';
ok feature-report().contains('off'),  '报告标出 off';

# ── §4 会话：配置关闭 → 命令被拦截 → enable 恢复 ─────────────────────
my $cfg-a = $dir.add('a.json');
$cfg-a.spurt(to-json(%(features => %(grammar-debug => False))));

{
    temp %*ENV<RAKUISH_CONFIG> = $cfg-a.Str;
    temp %*ENV<RAKUISH_FEATURES> = '';
    my $sys = Rakuish::Sys.new(:root($dir), :cwd($dir));
    my $s = Rakuish::REPL::Session.new(:sys($sys));

    nok $s.feature-on('grammar-debug'), '配置能关闭 grammar-debug';

    my $r = $s.eval-line('gprof x.raku');
    nok $r.ok, '关闭后 gprof 被拦截';
    ok $r.err.contains('未启用'), '拦截信息说明功能未启用';
    is $r.code, 2, '拦截用退出码 2';

    my $ft = $s.eval-line('features');
    ok $ft.ok, 'features 命令可用';
    ok $ft.out.contains('grammar-debug'), 'features 列出 grammar-debug';
    ok $ft.out.contains('off'), 'features 显示 off';

    my $e = $s.eval-line('enable grammar-debug');
    ok $e.ok, 'enable 成功';
    ok $s.feature-on('grammar-debug'), 'enable 后状态为 on';
    ok from-json($cfg-a.slurp)<features><grammar-debug>, 'enable 写回配置';

    my $r2 = $s.eval-line('gprof x.raku');
    nok $r2.err.contains('未启用'), '重新启用后不再被功能开关拦截';

    my $d = $s.eval-line('disable chart');
    ok $d.ok, 'disable chart 成功';
    nok $s.feature-on('chart'), 'disable 后 chart 为 off';

    my $c = $s.eval-line('chart x.csv');
    nok $c.ok, '关闭后 chart 被拦截';
    ok $c.err.contains('未启用'), 'chart 的拦截信息明确';

    my $u = $s.eval-line('enable nope');
    nok $u.ok, '未知功能报错';
    ok $u.err.contains('未知功能'), '未知功能提示可用清单';

    my $bare = $s.eval-line('enable');
    nok $bare.ok, '裸 enable 给出用法';
    ok $bare.err.contains('用法'), '裸 enable 是用法错误';
}

# ── §5 会话：环境变量入口 ────────────────────────────────────────────
my $cfg-b = $dir.add('b.json');

{
    temp %*ENV<RAKUISH_CONFIG> = $cfg-b.Str;
    temp %*ENV<RAKUISH_FEATURES> = '-chart';
    my $sys = Rakuish::Sys.new(:root($dir), :cwd($dir));
    my $s = Rakuish::REPL::Session.new(:sys($sys));
    nok $s.feature-on('chart'), 'RAKUISH_FEATURES 可关闭 chart';
    ok $s.feature-on('sync').not, '未开启的 sync 仍为 off';
}

done-testing;
