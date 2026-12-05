use Test;
use Rakuish::Sys;
use Rakuish::DSL;
use Rakuish::REPL::Session;
use Rakuish::Chart;
use Rakuish::Data::Table;

# t/107 —— 1.8.0 / V-401：chart 的内存值形态。
# 五种输入（Table / 行数组 / 列式 Hash / 单层 Hash / 数值数组）、x/y 自动推断、
# limit、错误路径，以及 DSL `chart($t)` 与 Shell 共用同一条 chart-run。

my $base = $*TMPDIR.IO.add("rakuish-chart-values-{$*PID}");
$base.mkdir;
LEAVE {
    try {
        my $cdir = $base.add('.rakuish-charts');
        $cdir.dir>>.unlink if $cdir.d;
        $cdir.rmdir if $cdir.d;
        $base.dir>>.unlink;
        $base.rmdir;
    }
}

my $sys = Rakuish::Sys.new(:root($base), :cwd($base));
Rakuish::DSL::bind-session($sys);

my Int $n = 0;
my sub out(--> Str) { 'v' ~ (++$n) ~ '.html' }
my sub run($data, |c --> Hash) {
    Rakuish::Chart::chart-run($sys, $data, :out(out()), :open(False), |c);
}

# ── §1 Table：自动推断 y（数值列）与 x（非数值列） ────────────────────

my $t = Rakuish::Data::Table.from-rows([
    { name => 'a', n => 3 }, { name => 'b', n => 5 }, { name => 'c', n => 4 },
]);

my %r1 = run($t);
ok %r1<ok>, 'Table 自动成图';
is %r1<ycol>, 'n', 'y 自动选数值列';
is %r1<xcol>, 'name', 'x 自动选非数值列';
is %r1<points>, 3, 'Table 三个数据点';
is %r1<skipped>, 0, 'Table 不跳行';
ok $base.add(%r1<path>.IO.basename).e, '输出文件存在';
is $base.add(%r1<path>.IO.basename).slurp.comb('<rect x=').elems, 3, 'Table 三根柱子';
ok !%r1<opened>, ':open(False) 不打开浏览器';
is %r1<open-error>, '', '未打开时没有浏览器错误';

my %r1x = run($t, :x<name>, :y<n>, :type<line>);
ok %r1x<ok>, 'Table 显式 x/y 成功';
nok %r1x<numeric-x>, '分类 x 不是数值轴';

# 脏数据：一列里混了非数值 → 退化为「含数值」列，并报告跳过数。
my $dirty = Rakuish::Data::Table.from-rows([
    { name => 'a', n => '3' }, { name => 'b', n => 'oops' }, { name => 'c', n => 5 },
]);
my %r2 = run($dirty);
ok %r2<ok>, '脏数值列仍可画';
is %r2<ycol>, 'n', '脏数值列被选中';
is %r2<skipped>, 1, '跳过非数值行并计数';
is %r2<points>, 2, '只画有效点';

my %r3 = run($t, :y<nope>);
nok %r3<ok>, '未知 y 列失败';
like %r3<error>, /'未知列'/, '未知列错误可读';

my %r4 = run(Rakuish::Data::Table.from-rows([{ a => 'x' }]));
nok %r4<ok>, '没有数值列的 Table 失败';
like %r4<error>, /'没有数值列'/, '没有数值列错误可读';

# ── §2 行数组 ────────────────────────────────────────────────────────

my %r5 = run([{ a => 'x', v => 1 }, { a => 'y', v => 2 }]);
ok %r5<ok>, '行数组成功';
is %r5<ycol>, 'v', '行数组 y 自动选数值列';
is %r5<xcol>, 'a', '行数组 x 自动选非数值列';
is %r5<points>, 2, '行数组两个点';

# 键并集 + 缺键：显式 y 时缺键行跳过，不整条失败。
my %r6 = run([{ a => 1, b => 2 }, { a => 3, c => 4 }], :y<a>);
ok %r6<ok>, '键不一致的行数组仍可画';
is %r6<points>, 2, '显式列存在时两行都有效';

my %r7 = run([{ a => 1 }, 5]);
nok %r7<ok>, 'Hash 与标量混合数组失败';
like %r7<error>, /'既不是全 Hash'/, '混合数组错误可读';

my %r8 = run([]);
nok %r8<ok>, '空数组失败';
like %r8<error>, /'空数据'/, '空数组错误可读';

# ── §3 列式 Hash（JSON 的对象-of-数组） ────────────────────────────

my %r9 = run({ x => [1, 2, 3], v => [10, 20, 30] }, :type<line>, :x<x>, :y<v>);
ok %r9<ok>, '列式 Hash 成功';
is %r9<xcol>, 'x', '列式 Hash 显式 x';
is %r9<ycol>, 'v', '列式 Hash 显式 y';
ok %r9<numeric-x>, '两个数值轴 → numeric-x';
is %r9<points>, 3, '列式 Hash 三个点';

my %r10 = run({ x => [1, 2, 3], v => [10, 20, 30] });
is %r10<ycol>, 'v', '列式 Hash 自动 y 取首个数值列';
is %r10<xcol>, '', '没有非数值列时 x 用行号';

my %r11 = run({ a => [1, 2], b => [3] });
nok %r11<ok>, '列长不一致失败';
like %r11<error>, /'长度必须一致'/, '列长错误可读';

my %r12 = run({ a => [], b => [] });
nok %r12<ok>, '空列失败';
like %r12<error>, /'列都是空的'/, '空列错误可读';

my %r13 = run({ a => [1, 2], b => ['p', 'q'] });
ok %r13<ok>, '数值列 + 文本列的列式 Hash';
is %r13<ycol>, 'a', '列式 Hash 选数值列作 y';
is %r13<xcol>, 'b', '列式 Hash 选文本列作 x';

# ── §4 单层 Hash：键当分类，值当 y ──────────────────────────────────

my %r14 = run({ apple => 3, pear => 5 });
ok %r14<ok>, '单层 Hash 成功';
is %r14<points>, 2, '单层 Hash 两个点';
is %r14<ycol>, 'value', '单层 Hash 的 y 是 value';
is %r14<skipped>, 0, '单层 Hash 不跳键';
my Str $flat = $base.add(%r14<path>.IO.basename).slurp;
ok $flat.contains('apple') && $flat.contains('pear'), '键名出现在分类标签里';

my %r15 = run({ a => 'x', b => 'y' });
nok %r15<ok>, '非数值单层 Hash 失败';
like %r15<error>, /'值不是数值'/, '非数值 Hash 错误可读';

# ── §5 纯数值数组：x = 行号 ─────────────────────────────────────────

my %r16 = run([3, 5, 4]);
ok %r16<ok>, '数值数组成功';
is %r16<xcol>, 'index', '数组 x 是行号';
is %r16<ycol>, 'value', '数组 y 是 value';
is %r16<points>, 3, '数组三个点';

my %r17 = run(['3', 'oops', 5]);
ok %r17<ok>, '含脏值的数值数组仍可画';
is %r17<skipped>, 1, '数组跳过非数值';
is %r17<points>, 2, '数组只画有效点';

# ── §6 limit 与默认输出路径 ─────────────────────────────────────────

my %r18 = run($t, :limit(2));
ok %r18<ok>, 'limit 成功';
is %r18<points>, 2, 'limit 只画前 N 行';
is %r18<limit>, 2, '返回值记录 limit';

my %r19 = Rakuish::Chart::chart-run($sys, $t, :open(False));
ok %r19<ok>, '默认输出路径成功';
ok %r19<path>.contains('.rakuish-charts'), '默认落在 .rakuish-charts';
ok %r19<path>.IO.e, '默认文件存在';

# ── §7 不支持的输入 / 类型 ──────────────────────────────────────────

my %r20 = run($t, :type<pie>);
nok %r20<ok>, '非法类型失败';
like %r20<error>, /'不支持的类型'/, '非法类型错误可读';

my %r21 = run(42);
nok %r21<ok>, '标量输入失败';
like %r21<error>, /'只支持 Table'/, '标量错误可读';

# ── §8 DSL chart($t) 与 Shell 共用 chart-run ────────────────────────

my Str $p = chart($t, :no-open, :out('dsl.html'));
ok $p.IO.e, 'DSL chart($t) 生成文件';
is $base.add('dsl.html').slurp.comb('<rect x=').elems, 3, 'DSL 与 Table 数据一致';
dies-ok { chart($t, :y<nope>, :no-open) }, 'DSL 未知列抛异常';

my $sess = Rakuish::REPL::Session.new(:sys($sys));
my $repl = $sess.eval-line(
    'chart(Rakuish::Data::Table.from-rows([{name => "a", n => 1}, {name => "b", n => 2}]), :no-open, :out("repl.html"))');
ok $repl.ok, 'REPL 里 chart(...) 表达式可求值';
ok $base.add('repl.html').e, 'REPL 表达式生成文件';
like $repl.value.Str, /'repl.html'/, 'REPL 返回路径';

done-testing;
