use Test;
use lib 't/lib';
use Rakuish::Data::Table;
use Rakuish::Doc;
use Rakuish::REPL::DslComplete;
use Rakuish::REPL::Session;

# ══════════════════════════════════════════════════════════════════
# 134-dsl-complete.t —— DSL 函数补全（1.39.0 / ADR-0094 / V-431）
# ══════════════════════════════════════════════════════════════════
# 目标：
#   1. `bind-ses<Tab>` → `bind-session`（DSL 导出的 sub 名进名字补全）
#   2. `ls(` / `:re` → 该 sub 的参数名（位置参数占位 + 具名参数）
#   3. `:type<` / `:type('` / `type => '` → 有限枚举值
#   4. `describe('表名` → 会话 Engine 的表名
# 数据源与 `doc dsl` 同源（Rakuish::Doc 的 DSL 目录），零 EVAL。

# ── 1. 名字表：与 Doc 的 DSL 目录同源 ────────────────────────────
my @catalog = Rakuish::Doc::dsl-catalog().List;
my @subs = @catalog.grep({ ($_<kind> // 'sub') eq 'sub' }).map(*<name>);
my @names = dsl-sub-names();
is @names.elems, @subs.elems, 'dsl-sub-names 与 Doc 目录的 sub 数一致';
is @names.elems, 50, '50 个 DSL sub';
is @names.elems, @names.unique.elems, '名字去重';
is @names.List.sort, @names.List, '名字有序';
ok @names.grep(* eq 'bind-session').elems, '含 bind-session';
ok @names.grep(* eq 'ls-table').elems, '含 ls-table';
ok @names.grep(* eq 'chart').elems, '含 chart';
nok @names.grep(* eq 'HTML').elems, '包装类不进 sub 名字补全';

# ── 2. 参数表：解析 catalog 签名 ─────────────────────────────────
my %ls = dsl-params('ls');
is-deeply %ls<pos>.List, ('$p',), 'ls 的位置参数是 $p';
ok %ls<named>.map(*<cand>).grep(* eq ':all').elems, 'ls 具名含 :all';
ok %ls<named>.map(*<cand>).grep(* eq ':recursive').elems, 'ls 具名含 :recursive';
ok %ls<named>.map(*<cand>).grep(* eq ':follow-symlinks').elems, 'ls 具名含 :follow-symlinks';

my %bs = dsl-params('bind-session');
is-deeply %bs<pos>.List, ('$s',), 'bind-session 的位置参数是 $s';

# `:@names` 形态 → 具名候选不带 sigil（Raku 里写 `:names(...)`）
my %st = dsl-params('stream');
ok %st<named>.map(*<cand>).grep(* eq ':names').elems, ':@names → :names';
ok %st<named>.map(*<cand>).grep(* eq ':format').elems, 'stream 具名含 :format';

# 多签名（read 有 3 行）取并集；`*@rest` / `*%opts` 这类 slurpy 不补
my %rd = dsl-params('read');
ok %rd<named>.map(*<cand>).grep(* eq ':context').elems, 'read 多签名并集含 :context';
ok %rd<named>.map(*<cand>).grep(* eq ':enc').elems, 'read 含 :enc';
ok %rd<pos>.List.grep(* eq '$s').elems, 'read 含位置 $s';
my @allcand;
for @catalog.grep({ ($_<kind> // 'sub') eq 'sub' }) -> $e {
    my %p = dsl-params(($e<name> // '').Str);
    @allcand.push(|%p<pos>.List);
    @allcand.push(|%p<named>.map(*<cand>));
}
is @allcand.elems > 50, True, '候选表够大';
is @allcand.grep(-> $c { !($c ~~ /<[\w\-:$@%&]>+/) }).elems, 0,
    '所有候选都非空（无空串漏洞）';

# ── 3. 纯函数：参数名补全 ─────────────────────────────────────────
my @l1 = dsl-completions('ls(', 3);
is @l1[0], 'ls($p', 'ls( 首位是位置参数占位 $p';
ok @l1.grep(* eq 'ls(:all').elems, 'ls( 给 :all';
ok @l1.grep(* eq 'ls(:recursive').elems, 'ls( 给 :recursive';
ok @l1.grep(* eq 'ls(:max-depth').elems, 'ls( 给 :max-depth';

ok dsl-completions('bind-session(', 13).grep(* eq 'bind-session($s').elems,
    'bind-session( 给位置参数 $s';
ok dsl-completions('ls(:re', 7).grep(* eq 'ls(:recursive').elems,
    ':re 前缀过滤到 :recursive';
ok dsl-completions('ls(:re', 7).grep(* eq 'ls(:all').elems == 0,
    ':re 不带 :all';

# 已写过的具名参数不再出现在候选里；第二个参数段不再给位置占位
my @l2 = dsl-completions('ls(:recursive, ', 15);
nok @l2.grep(* eq 'ls(:recursive,').elems, '已写的 :recursive 不重复';
nok @l2.grep(* eq 'ls($p').elems, '第二段不给位置占位';
ok @l2.grep(* eq 'ls(:recursive, :all').elems, '第二段仍给 :all';

# ── 4. 纯函数：枚举值补全 ────────────────────────────────────────
ok dsl-completions('chart(:type<', 12).grep(* eq 'chart(:type<bar>').elems,
    ':type< → bar>';
ok dsl-completions('chart(:type<l', 13).grep(* eq 'chart(:type<line>').elems,
    ':type<l → line>（前缀过滤）';
ok dsl-completions("chart(:type('l", 14).grep(* eq q{chart(:type('line')}).elems,
    ":type('l → 'line')";
ok dsl-completions('chart(:type(', 12).grep(* eq q{chart(:type('bar')}).elems,
    ':type( 自动补引号';
ok dsl-completions("chart(type => 'li", 18).grep(* eq q{chart(type => 'line'}).elems,
    'type => 引号形态也认';
ok dsl-completions('open-db(:engine<', 17).grep(* eq 'open-db(:engine<duckdb>').elems,
    'open-db :engine → duckdb>';
ok dsl-completions('seek(:engine<', 14).grep(* eq 'seek(:engine<rg>').elems,
    'seek :engine → rg>';
ok dsl-completions('stream(:format<', 16).grep(* eq 'stream(:format<csv>').elems,
    'stream :format → csv>';
ok dsl-completions('chart([3, 5], :type<l', 21).grep(* eq 'chart([3, 5], :type<line>').elems,
    '括号/方括号里的逗号不切段';

# ── 5. 不该接管的情形 ────────────────────────────────────────────
is dsl-completions("ls('docs", 9).elems, 0, '字符串里不接管（交给路径/SQL）';
is dsl-completions('ls($d', 5).elems, 0, '变量片段不接管（交给会话名字）';
is dsl-completions('! ls(', 6).elems, 0, '! 行是 shell，不补 DSL';
is dsl-completions('if (', 4).elems, 0, '非 DSL 调用不接管';
is dsl-completions('foo(', 4).elems, 0, '未知函数不接管';
is dsl-completions('chart(:type<bar>', 17).elems, 0, '括号已闭合不接管';
is dsl-completions('ls(', 0).elems, 0, '光标在 ( 之前不算';

# ── 6. 表名补全：describe('表名 → Engine.tables ───────────────────
class DslStubEngine {
    method tables() {
        Rakuish::Data::Table.from-rows([
            { name => 'sales' }, { name => 'users' },
        ]);
    }
}
my $eng = DslStubEngine.new;
is-deeply dsl-table-completions("describe('", 10, :engine($eng)).List,
    ("describe('sales", "describe('users"), 'describe( 给全部表名';
is-deeply dsl-table-completions("describe('sa", 12, :engine($eng)).List,
    ("describe('sales",), 'describe( 按前缀过滤';
is dsl-table-completions("describe('sa", 12, :engine(Any)).elems, 0,
    '没有 Engine 时零候选';
is dsl-table-completions("xsales('sa", 10, :engine($eng)).elems, 0,
    '不是 describe 不接管';

# ── 7. Session 端到端 ───────────────────────────────────────────
my $s = Rakuish::REPL::Session.new;
ok $s.completions('bind-ses', 8).grep(* eq 'bind-session').elems,
    'bind-ses<Tab> → bind-session';
ok $s.completions('ls(', 3).grep(* eq 'ls(:all').elems,
    'ls( → 参数候选';

# 与 Shell 命令同名的仍在命令位保持命令形态（`ls ` 在前）
my @lsx = $s.completions('ls', 2).List;
ok @lsx.grep(* eq 'ls ').elems, 'ls 命令形态保留';
ok @lsx.grep(* eq 'ls-table ').elems, 'ls-table 命令形态也在';

# 会话名/命令补全不受影响
ok $s.completions('se', 2).List.grep(* eq 'seek ').elems, 'se 仍补 seek 命令';
ok $s.completions('help ls', 7).List.grep(* eq 'help ls ').elems, 'help ls 照旧';

# Session 里的枚举值
ok $s.completions('chart(:type<l', 13).grep(* eq 'chart(:type<line>').elems,
    'Session：chart(:type<l → line>';

# Session 里的表名（注入 stub Engine）
$s.engine = $eng;
ok $s.completions("describe('sa", 12).grep(* eq "describe('sales").elems,
    'Session：describe( 用会话 Engine 的表名';
is $s.completions("describe('zz", 12).elems, 0, '无匹配表名时不瞎补';

done-testing;
