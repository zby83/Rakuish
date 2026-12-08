use Test;
use Rakuish::Sys;
use Rakuish::Data::Table;
use Rakuish::Data::Duck;
use Rakuish::Data::Stream;
use Rakuish::Chart;
use Rakuish::Display;
use Rakuish::DSL;
use Rakuish::Result;
use Rakuish::Py;

# ══════════════════════════════════════════════════════════════════
# 110-frame-interop.t —— Duckula::Frame 作为 Rakuish 消费端一等输入（1.14.0）
# ══════════════════════════════════════════════════════════════════
# 设计：Table 仍是 eager 值类型；Frame 不转换成 Table 才能用的二等公民，
# 而是 chart / describe / stream / Display / save-data / py-put-table 的
# 合法输入。能下推就下推（选列 / limit / 聚合），拿不下再 table-from-frame
# 全量兜底。本文件只测「用户实际拿到 DataFrame 后能不能直接消费」。

# 缺依赖探测：沿用 t/76 的写法（默认 False + CATCH 里显式改回），
# 不用 `my $x = try {...}`（Rakudo 上 try 失败可能得到 VMNull）。
my Bool $have = False;
{
    CATCH { default { $have = False } }
    $have = Rakuish::Data::Table.new(
        :columns(<a>), :rows([{ a => 1 }]), :types({ a => 'int' })
    ).sql('select count(*) as c from t').defined;
}
if !$have {
    skip 'Duckula / DuckDB 未安装，跳过 Frame 互操作测试', 1;
    done-testing;
    exit;
}

require Duckula;
my $sess = Duckula.WHO<Session>.new;
my $df = $sess.sql(
    q{select i as n, 'row' || i as k, i * 1.5 as v from range(1,7) t(i)}
);

my $base = $*TMPDIR.IO.add("rakuish-frame-{$*PID}");
$base.mkdir;
LEAVE {
    try {
        $base.dir>>.unlink;
        $base.rmdir;
    }
}
my $sys = Rakuish::Sys.new(:root($base), :cwd($base));

# ── §1 Duck 助手：识别 / 类型 / 下推取行 ─────────────────────────────
ok Rakuish::Data::Duck::frame-value($df), 'frame-value 识别 Duckula::Frame';
nok Rakuish::Data::Duck::frame-value(Rakuish::Data::Table.new(
    :columns(<a>), :rows([{ a => 1 }]))), 'frame-value 不误判 Table';

my %kinds = Rakuish::Data::Duck::frame-kinds($df);
is %kinds<n>, 'int', 'frame-kinds：整数列 → int';
is %kinds<k>, 'str', 'frame-kinds：文本列 → str';
is %kinds<v>, 'num', 'frame-kinds：浮点列 → num';

my $h = Rakuish::Data::Duck::frame-head($df, :limit(2), :cols<n k>);
is $h.elems, 2, 'frame-head :limit 只取 2 行';
is $h.columns.List, ('n', 'k'), 'frame-head :cols 只取需要的列';
is $h.rows.List[0]<n>, 1, 'frame-head 第一行值正确';

my $h1 = Rakuish::Data::Duck::frame-head($df, :limit(1), :offset(4), :cols<n>);
is $h1.rows.List[0]<n>, 5, 'frame-head :offset 下推正确（单列 :cols<n>）';

my $hd = Rakuish::Data::Duck::frame-head($df, :limit(2), :cols<n k>);
is $hd.rows.List.map(*.<n>).List, (1, 2), 'frame-head 保持行序';

# ── §2 下推版 describe ──────────────────────────────────────────────
my $desc = Rakuish::Data::Duck::frame-describe($df);
is $desc.elems, 3, 'frame-describe 每列一行';
is $desc.columns.List,
   <name type nullable non_null distinct total sample>,
   'frame-describe 列集合与 Table.describe 一致';
my $drow = $desc.rows.List.first({ .<name> eq 'k' });
is $drow<total>, 6, 'frame-describe total 用 SQL count(*)';
is $drow<distinct>, 6, 'frame-describe distinct 用 SQL count(distinct)';
is $drow<nullable>, False, 'frame-describe nullable 正确';
ok $drow<sample>.chars > 0, 'frame-describe 给出 sample';

# ── §3 chart：Frame 直接出图，且 limit / 选列下推 ────────────────────
my %c1 = chart-run($sys, $df, :type<bar>, :x<n>, :y<v>,
                   :open(False), :out($base.add('chart.html').Str));
ok %c1<ok>, 'chart-run 接受 Duckula::Frame';
is $base.add('chart.html').slurp.comb('<rect x=').elems, 6,
   'Frame bar 图 6 个数据点';

my %c2 = chart-run($sys, $df, :type<line>, :x<n>, :y<v>, :limit(3),
                   :open(False), :out($base.add('line.html').Str));
ok %c2<ok>, 'Frame + :limit 生成成功';
is $base.add('line.html').slurp.comb('<circle').elems, 3,
   'Frame :limit 只取 3 行（下推 LIMIT）';

# 没有严格数值 dtype（全 VARCHAR）时退回按值探测。
my $vdf = $sess.sql(
    q{select 'a' as k, '10' as amt union all select 'b', '20'}
);
my %c3 = chart-run($sys, $vdf,
                   :open(False), :out($base.add('varchar.html').Str));
ok %c3<ok>, '全 VARCHAR 数值列也能出图（按值探测兜底）';
is $base.add('varchar.html').slurp.comb('<rect x=').elems, 2,
   'VARCHAR 数值列画出 2 个数据点';

# ── §4 DSL describe / stream 接 Frame ───────────────────────────────
my $dsl-desc = describe($df);
is $dsl-desc.elems, 3, 'DSL describe(Frame) 走 SQL 聚合';

my $st = stream($df);
is $st.table.elems, 6, 'DSL stream(Frame) 收集 6 行';
is stream($df).where({ .<n> > 3 }).select(<n v>).columns.List, ('n', 'v'),
   'stream(Frame) 链式 where/select 后列元数据保留（1.14.1 回归）';

my $batched = Rakuish::Data::Stream.from-frame($df, :batch(2));
is $batched.count, 6, 'Stream.from-frame 分批后 count 正确';
is $batched.table.rows.List.map(*.<k>).List,
   ('row1', 'row2', 'row3', 'row4', 'row5', 'row6'),
   'Stream.from-frame 跨批保持顺序';

# ── §5 save-data / to-table 兜底 ────────────────────────────────────
require Rakuish::Data;
my $t = Rakuish::Data::to-table($df);
is $t.elems, 6, 'to-table 把 Frame 全量物化';
is $t.columns.List, ('n', 'k', 'v'), 'to-table 保留列名';

my $csv = $base.add('out.csv');
Rakuish::Data::save-data($sys, $csv.Str, $df);
ok $csv.e, 'save-data 接受 Frame 并落盘';
is $csv.slurp.lines.elems, 7, 'CSV 有表头 + 6 行数据';

# ── §6 Display：notebook MIME 档 ────────────────────────────────────
my $b = bundle-from(Result.new(:ok(True), :op('eval'), :value($df)));
ok $b.has('html'), 'Frame 展示包提供 text/html';
ok $b.has('markdown'), 'Frame 展示包提供 markdown';
ok $b.has('json'), 'Frame 展示包提供 json';
ok $b.meta<frame>, '展示包 meta 标记 frame';
is $b.meta<rows>, 6, '展示包 rows 是实际取到的行数';
ok $b.text.contains('row1'), '展示包正文来自 Frame 前 N 行';

# ── §7 py-put-table：全量兜底给 Python ──────────────────────────────
my Bool $py-ok = False;
{
    CATCH { default { $py-ok = False } }
    $py-ok = Rakuish::Py.py-eval('1').ok;
}
if $py-ok {
    my $pr = py-put-table('df', $df);
    ok $pr.ok, 'py-put-table 接受 Frame';
    my $back = py-get-table('df[df.n > 4]');
    is $back.defined ?? $back.elems !! -1, 2, 'Python 侧收到 6 行并可过滤';
}
else {
    skip 'Python 不可用，跳过 py-put-table(Frame)', 2;
}

done-testing;
