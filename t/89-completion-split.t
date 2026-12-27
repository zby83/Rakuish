use v6.d;
use Test;
use lib 'lib';

# 0.151.0 / V-355 / ADR-0065：Session 拆分第六步的**结构守卫**。
#
# 与 t/84..t/88 同一套路：不测补全行为本身（行为由 t/10 的 shell 补全、
# t/23 的 SQL 补全、t/25 的 describe 补全、t/63 的方法补全覆盖），只钉住
# 「补全这一簇真的搬进 Completion role、Session 没有又长回去」。
# 0.150.0 的 Session 是 2,868 行；这一刀切掉 203 行后是 2,672 行 ——
# 上限 2,750 允许正常增长，但不允许把补全管线写回 Session。

my IO::Path $root = 'lib/Rakuish/REPL'.IO;
my IO::Path $sess = $root.add('Session.rakumod');
my IO::Path $comp = $root.add('Session/Completion.rakumod');

ok $sess.e, 'Session.rakumod 在';
ok $comp.e, '补全层文件在（Session/Completion.rakumod）';

my Str $sess-text = $sess.slurp.subst("\x[FEFF]", '');
my Str $comp-text = $comp.slurp.subst("\x[FEFF]", '');

# ── 声明的形状：role + does + use ────────────────────────────────────
my Str $comp-head = $comp-text.lines.first({ .trim && !.trim.starts-with('#') }).trim;
is $comp-head, 'unit role Rakuish::REPL::Session::Completion;',
     '补全层是 unit role Rakuish::REPL::Session::Completion';

for <Commands Config> -> $r {
    like $sess-text, /"does Rakuish::REPL::Session::{$r}"/,
         "Session 仍声明 does ...{$r}（静态组合，带属性）";
}
# 1.34.0 / Phase 3 角色优化：其余 role（含 Completion）改为运行期按需组合。
for <Diagnostics Persistence Cells Replay Completion> -> $r {
    like $sess-text, /"require Rakuish::REPL::Session::{$r};"/,
         "Session 懒组合 {$r}（1.34.0 运行期 require）";
}

# ── 反方向：补全管线不许留在 Session ─────────────────────────────────
for <completions resolve-type> -> $m {
    my Str $sig = 'method ' ~ $m ~ '(';
    nok $sess-text.contains($sig), "$m 不在 Session（否则就是又长回去了）";
    ok $comp-text.contains($sig), "$m 在补全层";
}
for <!session-name-completions !method-completions !completion-value> -> $m {
    my Str $sig = 'method ' ~ $m ~ '(';
    nok $sess-text.contains($sig), "$m 不在 Session（否则就是又长回去了）";
    ok $comp-text.contains($sig), "$m 在补全层";
}

# ── 错误态标红留在 Session：它跟补全只是都读 @.decls，不是同一条管线 ──
for <error-marks !known-name !path-names> -> $m {
    my Str $sig = 'method ' ~ $m ~ '(';
    ok $sess-text.contains($sig), "$m 留在 Session（错误态标红用）";
    nok $comp-text.contains($sig), "$m 不在补全层";
}

# ── 类型缓存：属性留 Session，role 拿活容器 ──────────────────────────
ok $sess-text.contains('has %!type-cache;'), '类型缓存仍是 Session 的私有属性';
ok $sess-text.contains('method !type-cache(--> Hash)'),
   'Session 提供 !type-cache 活容器入口（私有，不是公开 API）';
ok $comp-text.contains('self!type-cache'), '补全层经 self!type-cache 拿缓存';
ok $sess-text.contains('%!type-cache = %()'), '新 use 时清空缓存的那句仍在 Session';

# ── role 的卫生：不许碰类私有属性、不许裸 EVAL ───────────────────────
nok $comp-text ~~ /<[$@%&]>\!<[A..Za..z]>/, '补全层没有任何类私有属性引用';
ok $comp-text.contains('self!eval-in-session'),
   '类型解析的 EVAL 走 Session 的 !eval-in-session（ADR-0062 §3）';
nok $comp-text.contains(' EVAL "'), '补全层没有裸 EVAL（会把用户声明落到 role 包名下）';
for <Complete Methods SqlComplete> -> $m {
    # 1.33.1 / Phase 2：依赖声明改方法内 require（懒加载）后，use 或 require 都算
    # —— 只要不是靠 Session 的 use 泄漏。
    ok $comp-text.contains("use Rakuish::REPL::{$m};")
        || $comp-text.contains("require Rakuish::REPL::{$m};"),
       "补全层自己 use/require 了 {$m}（Session 的 use 不泄漏进 role）";
}

# ── 规模上限：拆分后不该再长回去 ─────────────────────────────────────
my Int $sess-lines = $sess-text.lines.elems;
cmp-ok $sess-lines, '<', 2750,
       "Session 行数 {$sess-lines} 低于 2,750（不再把补全层长回来）";
cmp-ok $sess-lines, '>', 1700,
       "Session 行数 {$sess-lines} 仍大于 1,700（防空跑：文件没被截断）";

# ── META6 provides：新增文件必须登记（t/51 也会查，这里显式钉住）─────
my Str $meta = 'META6.json'.IO.slurp;
ok $meta.contains('"Rakuish::REPL::Session::Completion": "lib/Rakuish/REPL/Session/Completion.rakumod"'),
     'META6 provides 登记了 Completion';

# ── 运行时：role 组合后真的能用，不是只搬了文本 ─────────────────────
use Rakuish::REPL::Session;
my $s = Rakuish::REPL::Session.new(:snapshot-on(False));

# 1.36.x：懒 role 真正按需——Completion 首次调用 completions 时才组合。
nok $s.^can('completions').elems > 0, 'Completion 未使用前保持懒加载（^can=False）';
$s.completions('', 0);
ok $s.^can('completions').elems > 0, 'Session 实例上有 completions（role 按需组合生效）';

# 内置例程补全（!session-name-completions 的上下文 3）
is $s.completions('pri', 3).List.grep(* eq 'print').elems, 1,
   '内置例程补全：pri → print';

# 会话变量补全（%!state → %.state）
$s.eval-line('my $alice = 5;');
is $s.completions('$ali', 4).List.grep(* eq '$alice').elems, 1,
   '会话变量补全：$ali → $alice';

# 数组 / sub 带 sigil 的形式
$s.eval-line('my @rows = 1, 2, 3;');
is $s.completions('@ro', 3).List.grep(* eq '@rows').elems, 1,
   '数组补全也带 sigil';
$s.eval-line('sub frob { 1 }');
is $s.completions('&fro', 4).List.grep(* eq '&frob').elems, 1,
   '& 补全给出 &sub';

# use 语句上下文（模块名补全）
is $s.completions('use JSON', 8).List.grep(* eq 'use JSON::Fast').elems, 1,
   'use 上下文补出模块名';

# 1.2.1 / V-384：光标在行中间时也要补 —— 候选是「词前文本 + 候选」的整段
# 前缀（LineEditor 替换 0..光标，与 Shell / 方法名 / SQL 补全同口径）。
is $s.completions('say $ali', 8).List.grep(* eq 'say $alice').elems, 1,
   '行中变量补全：say $ali → say $alice';
is $s.completions('my $b = $ali', 12).List.grep(* eq 'my $b = $alice').elems, 1,
   '赋值右侧补全保留词前文本';
is $s.completions('say @ro', 7).List.grep(* eq 'say @rows').elems, 1,
   '行中数组补全';
is $s.completions('say &fro', 8).List.grep(* eq 'say &frob').elems, 1,
   '行中 &sub 补全';
is $s.completions('say fro', 7).List.grep(* eq 'say frob').elems, 1,
   '行中函数名补全';
is $s.completions('ls pkg/al', 9).List.grep(*.contains('alice')).elems, 0,
   '行首是 Rakuish 命令：不把会话名字混进路径补全';

# 方法名补全（!method-completions → !completion-value → !resolve-type 全链）
$s.eval-line('class Box { method hi { 42 } }');
my @meth = $s.completions('Box.', 4).List;
ok @meth.grep(* eq 'Box.hi').elems >= 1, '类型名后的方法补全走通整条链';
ok @meth.grep(* eq 'Box.clone').elems >= 1, '类型对象本身的方法也在候选里';

# In[n] / Out[n] 引用补全（@.out 与 @.history 的口径不同）
$s.eval-line('1 + 1');
$s.eval-line('say 3');
ok $s.completions('Out[', 4).List.grep(* eq 'Out[1]').elems == 1,
   'Out[n] 引用补全（@.out）';
ok $s.completions('In[', 3).List.grep(* eq 'In[1]').elems == 1,
   'In[n] 引用补全（@.history）';

# 空行 / 纯空白不该崩（契约：永远返回 List）
my @blank = $s.completions('', 0).List;
ok @blank ~~ List, '空行补全返回 List（不崩、不返回 Nil）';

# ── 1.3.1：名字匹配放宽（大小写不敏感 + 子序列）──────────────────────
# use 模块：JSN / json 都能命中 JSON::Fast
ok $s.completions('use JSN', 7).List.grep(* eq 'use JSON::Fast').elems,
   'use 模块名支持子序列（JSN → JSON::Fast）';
ok $s.completions('use json', 8).List.grep(* eq 'use JSON::Fast').elems,
   'use 模块名大小写不敏感（json → JSON::Fast）';

# 变量（$alice 已在上面声明）：大小写不敏感 + 子序列
ok $s.completions('$ALI', 4).List.grep(* eq '$alice').elems,
   '变量名大小写不敏感（$ALI → $alice）';
ok $s.completions('$alce', 5).List.grep(* eq '$alice').elems,
   '变量名支持子序列（$alce → $alice）';

# 动态变量：$*IN / $*OUT / $*CWD …… 此前一个都补不出来
ok $s.completions('$*OU', 4).List.grep(* eq '$*OUT').elems,
   '动态变量补全（$*OU → $*OUT）';
ok $s.completions('$*', 2).List.grep(* eq '$*CWD').elems,
   '`$*` 列出动态变量';

# 裸标识符：模糊回退作用于用户名字与过滤 Shell 同名后的内置名（1.46.0 起扩范围）
ok $s.completions('alce', 4).List.grep(* eq 'alice').elems,
   '裸标识符支持子序列（alce → alice）';

done-testing;
