use Test;
use Rakuish::DSL;
use Rakuish::Data::Duck;
use Rakuish::Data::Table;

# 126-to-table.t —— 1.35.1 回归：`use Rakuish::Data::Duck` 的脚本里
# 直接写限定名 `Rakuish::Data::to-table(...)` 不应因 Data 尚未加载而失败；
# DSL 也导出 `to-table(...)` 供脚本/REPL 直接使用。
my $rows = [{ id => 1, score => 1.5 }, { id => 2, score => 3.0 }];

my $q = Rakuish::Data::to-table($rows);
is $q.elems, 2, '限定名 Rakuish::Data::to-table 可物化普通行';
is $q.columns.List, ('id', 'score'), 'to-table 保留列顺序';

my $d = to-table($rows);
is $d.elems, 2, 'DSL to-table 可物化普通行';
is $d.columns.List, ('id', 'score'), 'DSL to-table 列名一致';
ok $d ~~ Rakuish::Data::Table, 'DSL to-table 返回 Table 对象';

my $same = to-table($q);
ok $same === $q, 'to-table 对 Table 原样返回';

done-testing;
