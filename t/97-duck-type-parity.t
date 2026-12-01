#!/usr/bin/env raku
use lib 'lib';
use Test;
use Rakuish::Data::Duck;

# 97-duck-type-parity.t —— DuckDB 类型名的两份词汇表（0.158.0 / V-367 / ADR-0069 §10）
#
# 审计里提过「`duck-type` 该退役，改用 Duckula 的 `dtype-from-sql`」。复审后
# **不退役**，这份测试钉的是「为什么」以及「退役会破坏什么」：
#
#   ① 两个函数输出不是同一个词汇。`duck-type` 给 Rakuish 的七种 kind
#      （int / num / str / bool / datetime / list / map）；`dtype-from-sql` 给
#      `Duckula::Dtype` 的名字，实测：`BIGINT` → `Int64`、`VARCHAR` → `string`、
#      `DECIMAL(10,2)` → 原样 `DECIMAL(10,2)`、`TIMESTAMP WITH TIME ZONE` → 原样。
#      换过去不是删代码，是**搬家**，还得再写一张 Dtype → kind 的表。
#   ② `duck-type` 是纯字符串映射、**零依赖**；要调 `dtype-from-sql` 就得让
#      Duckula 在场，而 Duckula 是运行时可选依赖（桥用字面 `require Duckula;`
#      装载它，且**不能**写 `require ::('Duckula')` —— 软查找会静默返回 Nil，
#      这一点 Duck.rakumod 里有注释、这里也守着）。把纯映射挂到可选依赖上，
#      会让「读 duckdb 结果集」这条本来不需要 Duckula 的路也变成必须装 Duckula。
#
# 所以定的是：**一份实现（duck-type）+ 一条结构不变量**（下面第 2 组断言）。

plan 24;

# ── 1. duck-type 的映射表（纯函数，不需要任何依赖）──────────────────
my %cases =
    'BIGINT'                   => 'int',
    'INTEGER'                  => 'int',
    'TINYINT'                  => 'int',
    'HUGEINT'                  => 'int',
    'UHUGEINT'                 => 'int',
    'DECIMAL(10,2)'            => 'num',
    'DOUBLE'                   => 'num',
    'REAL'                     => 'num',
    'VARCHAR'                  => 'str',
    'BOOLEAN'                  => 'bool',
    'TIMESTAMP'                => 'datetime',
    'TIMESTAMP WITH TIME ZONE' => 'datetime',
    'DATE'                     => 'datetime',
    'VARCHAR[]'                => 'list',
    'STRUCT(a INTEGER)'        => 'map',
    'MAP(VARCHAR, INTEGER)'    => 'map';

for %cases.kv -> $sql, $kind {
    is duck-type($sql), $kind, "duck-type('{$sql}') = {$kind}";
}

# 未知类型一律 str：fail-safe 是这条映射的底线，不认识就当字符串，绝不猜成数字。
is duck-type('JSON'), 'str', '未知类型（JSON）落到 str';
is duck-type('UUID'), 'str', '未知类型（UUID）落到 str';
is duck-type('bigint'), 'int', '全小写也认（DuckDB 的 DESCRIBE 有时给小写）';

# ── 2. 结构不变量：duck-type 必须保持零依赖 ─────────────────────────
my Str $duck = $*CWD.add('lib/Rakuish/Data/Duck.rakumod').slurp;

ok $duck.contains('require Duckula;'),
    'Duckula 用字面 require 装载（软查找 require ::() 会静默返回 Nil）';
# 判据看**代码行**：44-45 行那句「不能写 require ::()」本身就是注释，会被正文搜到。
my Str $duck-code = $duck.lines.grep({ !.trim.starts-with('#') }).join("
");
nok $duck-code.contains('require ::('),
    '代码里没有 require ::() 的软查找（踩过：返回 Nil 让人以为没装）';
nok $duck.contains('use Duckula'),
    'Duckula 不是编译期依赖（use Duckula 会让装不上 Duckula 的机器连读 SQL 都不行）';
ok $duck.contains('DUCKULA-MIN-VERSION = v0.54.0'),
    '地板常量仍是 v0.54.0（columns-typed 的三条形状契约起点）';

# `duck-type` 自己不许出现 Duckula 的符号 —— 它是纯映射，换依赖就走样了。
my Str @lines = $duck.lines;
my Int $at = (@lines.first(/^ 'our sub duck-type'/, :k) // -1);
my Str $duck-type-body = $at >= 0
    ?? @lines[$at ..^ ([min]($at + 40, @lines.elems))].join("\n")
    !! '';
my Str $duck-type-code = $duck-type-body.lines.grep({ !.trim.starts-with('#') }).join("
");
nok $duck-type-code.contains('Duckula'),
    'duck-type 本体不引用 Duckula（纯字符串映射）';

done-testing;
