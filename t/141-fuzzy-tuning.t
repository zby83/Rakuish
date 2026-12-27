use v6.d;
use Test;
use lib 'lib';

use Rakuish::REPL::Complete;
use Rakuish::REPL::Session;

# t/141 —— 1.46.0 / ADR-0101（P3-①）：模糊补全调优
#   · subsequence-rank：连续匹配 / 词首与分隔符 / 驼峰边界奖励、缺口与起点罚分、大小写精确微奖励；
#     非负整数分，O(hay) 左→右贪心早退，不命中或空 needle 返回 Nil。
#   · fuzzy-words：前缀分支保持原排序逐字节不变；零前缀命中按新分值排序并截断 $limit。
#   · Session 裸标识符：模糊回退扩到已剔除 Shell 同名命令的内置名单。
# 仓库约定：平铺断言、不用 subtest、done-testing。

# ── 1. subsequence-rank 基本契约 ───────────────────────────────────────
ok subsequence-rank('od', 'open-data') ~~ Int, 'rank 命中返回 Int';
cmp-ok subsequence-rank('od', 'open-data'), '>=', 0, 'rank 非负';
nok subsequence-rank('', 'anything').defined, '空 needle 返回 Nil';
nok subsequence-rank('abc', '').defined, '空 hay 不命中';
nok subsequence-rank('abcd', 'abc').defined, 'needle 比 hay 长时不命中（早退）';
nok subsequence-rank('xyz', 'open-data').defined, '字符不齐时不命中';

# ── 2. 打分因子逐项可观察 ─────────────────────────────────────────────
cmp-ok subsequence-rank('abc', 'abc'), '<', subsequence-rank('abc', 'axbyc'),
    '连续匹配优于分散缺口匹配';
cmp-ok subsequence-rank('abc', 'abc'), '<', subsequence-rank('abc', 'a---b---c'),
    '缺口越短分越小';

# 位置完全相同（0 和 2）、缺口长度完全相同（1）的两串，唯一差别是第 2 字符是否在边界：
cmp-ok subsequence-rank('bt', 'b-t'), '<', subsequence-rank('bt', 'bxt'),
    '分隔符后词首匹配优于普通串中字符（其余条件完全一致）';

# 驼峰交界也算词首：'a-P' 与 'axP' 的 P 都在下标 2，前者在 '-' 后、后者是小写接大写驼峰边界。
is subsequence-rank('aP', 'a-P'), subsequence-rank('aP', 'axP'),
    '驼峰大小写边界与分隔符后边界同权奖励';

cmp-ok subsequence-rank('abc', 'abcxxx'), '<', subsequence-rank('abc', 'xxabc'),
    '起点偏移越小分越低（靠前的命中优先）';

cmp-ok subsequence-rank('AB', 'AB'), '<', subsequence-rank('ab', 'AB'),
    '大小写精确一致有微奖励';
cmp-ok subsequence-rank('OD', 'open-data'), '>=', 0,
    '大小写不同仍大小写不敏感命中且非负';

# t/57 既有基线断言保持：
cmp-ok subsequence-rank('od', 'odd'), '<', subsequence-rank('od', 'open-data'),
    '基线：紧凑 odd 仍优于 open-data';
ok subsequence-rank('opdt', 'open-data').defined, '基线：opdt → open-data 子序列命中';

# ── 3. fuzzy-words 排序与边界 ─────────────────────────────────────────
# 旧分（跨度+缺口）会把 foobar-cfg 排在 foo-bar 前（gap 更小）；新分奖励 '-' 后词首 b，
# 用户敲 fb 想补命令 foo-bar 时 foo-bar 应排第一。
is-deeply fuzzy-words('fb', <foobar-cfg foo-bar>).List, ('foo-bar', 'foobar-cfg').List,
    '模糊排序把词首边界命中的 foo-bar 排在跨度更紧但非边界的 foobar 前';

is-deeply fuzzy-words('op', <open-data open-db export echo>).List,
    <open-data open-db>.List, '前缀命中时只给前缀候选且排序不变';
is-deeply fuzzy-words('OP', <open-data open-db export echo>).List,
    <open-data open-db>.List, '前缀分支大小写不敏感（OP → open-*）且排序不变';
is-deeply fuzzy-words('', <b a>).List, <a b>.List, '空 frag 给全部字典序';
is-deeply fuzzy-words('xyz', <open-data open-db>).List, (), '无命中返回空列表';
is fuzzy-words('e', <ee ee>).elems, 1, '候选去重仍生效';
# 模糊分支（零前缀命中）按 $limit 截断：'zz' 不匹配 <zazb ...> 的前缀，只走子序列。
is fuzzy-words('zz', <zazb zczd zezf>, :limit(2)).elems, 2, '模糊回退显式 :limit(2) 截断为 2 条';

# ── 4. Session 裸标识符：扩到过滤后的内置名，且不抢 Shell 同名命令 ──────
my $s = Rakuish::REPL::Session.new(:snapshot-on(False));

# 'substr' 不在静态精简名单里，但在 core-sub-names 内建名单里；'sbtr' 无任何前缀候选。
my @sb = $s.completions('sbtr', 4).List;
ok @sb.grep(* eq 'substr').elems >= 1, "裸标识符模糊回退命中内置例程 substr（实测：{@sb.join(',')}）";

# 内置模块名大小写回退：小写 json 前缀大小写敏感不匹配 JSON::Fast，模糊回退补上。
my @js = $s.completions('json', 4).List;
ok @js.grep(* eq 'JSON::Fast').elems >= 1, "裸标识符小写 json 能模糊补出 JSON::Fast（实测：{@js.join(',')}）";

# 用户自己的名字仍然照常模糊命中，前缀命中行为也不变。
$s.eval-line('my $alice = 42;');
ok $s.completions('alce', 4).List.grep(* eq 'alice').elems, '用户变量名子序列回退 alce → alice';
ok $s.completions('sub', 3).List.grep({ $_ eq any('substr', 'subset', 'sub') }).elems >= 1,
   '内置前缀命中仍照常工作';

# Shell 同名内置名已被 $cmd-set 从 @builtin 剔除：
# 'open' 是 Shell 命令，候选里必须有带尾随空格的 'open '，且绝不能有裸 'open'。
my @op = $s.completions('open', 4).List;
ok @op.grep(* eq 'open ').elems == 1, 'open 仍给出 Shell 命令形态 open （带空格）';
is @op.grep(* eq 'open').elems, 0, 'open 不出裸内置名（不抢 Shell 命令位）';

# 'ls' 同理：有 'ls '，没有裸 'ls'。
my @ls = $s.completions('ls', 2).List;
ok @ls.grep(* eq 'ls ').elems == 1, 'ls 给出 Shell 命令形态 ls ';
is @ls.grep(* eq 'ls').elems, 0, 'ls 不出裸内置名';

# 近似内置名也不能在行首命令位截胡 Shell 命令（P3 全量回归 t/92 / t/105 抓到的边界）：
is $s.completions('cd', 2).List.head(1), 'cd ', '命令位 cd 首位是 cd 而非模糊子序列 chdir';
is $s.completions('ru', 2).List.head(1), 'run ', '命令位 ru 首位仍是 Shell 命令 run ';
is $s.completions('ls', 2).List.head(1), 'ls ', '命令位 ls 首位仍是 Shell 命令 ls ';
ok $s.completions('1 + sbtr', 8).List.grep(* eq '1 + substr').elems,
   '非命令位表达式内 sbtr 仍走内置模糊回退补 substr';

# 模糊输入也不把 Shell 同名命令以裸形式塞进来（拿一个非前缀的乱序片段）：
# 'xyzqv' 不匹配任何内置名或命令时给空（或只有路径/其它来源候选中不含会话裸名）。
my @noise = $s.completions('qqqzzz', 6).List;
is @noise.grep(* eq any('run', 'open', 'cd', 'ls', 'cat')).elems, 0,
   '无匹配噪声片段不会凭空产出裸 Shell 同名内置名';

done-testing;
