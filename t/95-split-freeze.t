use Test;

use Rakuish::REPL::Session;

# ADR-0071「Session 拆分到此为止」的结构守卫。
#
# 这里守的不是「文件越小越好」，而是三条会**悄悄退化**的东西：
#   ① 求值核心与渲染段回到（或被搬出）Session —— 它们没有边界；
#   ② 出现新的 role 文件而没人更新 SPEC / ADR —— 冻结决定被绕过；
#   ③ role 里又开始读私有状态 —— 接缝重新变成隐式契约。
#
# 1.16.0（V-407 / ADR-0081）：第九个 role `Debug` 是调试子系统的命令入口，
# 不是 Session 拆分（Session 一行没搬走）。它按上面第 ② 条走了 ADR + SPEC 流程。
# 1.17.0（ADR-0082）：第十个 role `GrammarDebug` 同理，grammar/regex 调试命令。
# 1.22.0（ADR-0087）：第十一个 role `Search` 同理，`seek` 搜索子系统的命令入口。
# 1.23.0（ADR-0088）：第十二个 role `Sync` 同理，`sync` 同步控制面。
#
# 测不了的部分（方法之间怎么调、搬完是否 byte-identical）属于审阅范围，
# 0.156.0 起由 ADR-0071 §3 的四条判据把关，不是测试能自动判的。

my $root = $*CWD;
my $lib  = $root.add('lib/Rakuish/REPL');
my $sess = $lib.add('Session.rakumod');
my $role-dir = $lib.add('Session');

ok $sess.e, 'Session.rakumod 存在';
ok $role-dir.d, 'Session/ 目录存在';

my Str $sess-text = $sess.slurp;
my Int $sess-lines = $sess-text.lines.elems;

# ── 规模上下界 ────────────────────────────────────────────────────
# 上界 = 冻结没有失守（0.152.0 起 2,376 → 0.156.0 2,425 → 0.160.0 2,520）。
# 0.160.0 的那 +95 行是 `py` 命令（`!cmd-py` + 三个辅助）—— 它是**会话命令面**，
# 不是求值核心；ADR-0075 §6 记了这一笔，所以线跟着抬到 2,600。
# 1.17.0 的接线只有命令表三行 + role，Session 本身几乎不长；另留余量到 2,650。
# 1.31.1 的启动探针打点（~8 行）把文件推到 2,656，越线没被发现（t/95 漏跑）。
# 1.31.2 延迟加载（Py/Plugins/Script/Snapshot/Store 改方法内 require）净增 ~10 行，
# 且 1.31.1 那笔还没抬线，两笔一起抬到 2,680（探针 +8、延迟加载 +10，共 +18）。
# 下界 = 没有把求值核心也搬走（否则下面几条会先红，这里是双保险）。
cmp-ok $sess-lines, '<', 2_680, "Session 行数 {$sess-lines} 在冻结线以内（< 2,680）";
cmp-ok $sess-lines, '>', 1_700, "Session 行数 {$sess-lines} 没有空壳化（> 1,700）";

# ── 十二个 role，不多不少 ─────────────────────────────────────────
my @role-files = $role-dir.dir.grep({ .extension eq 'rakumod' }).sort(*.basename);
is @role-files.elems, 12, 'Session/ 下正好 12 个 role 文件（第十三个要先改 SPEC §3.91 与 ADR-0071）';

my @expected = <
    Cells Commands Completion Config Debug Diagnostics Exec GrammarDebug Persistence Replay Search Sync
>;
is-deeply @role-files.map(*.basename).List, @expected.map({ "{$_}.rakumod" }).List,
    '十二个 role 文件就是这十二个（名字与顺序）';

my @role-texts;
for @role-files -> $f {
    my Str $text = $f.slurp;
    @role-texts.push($text);
    ok $text.contains("unit role Rakuish::REPL::Session::{$f.basename.subst('.rakumod')};"),
        "{$f.basename} 声明为 role";
}
ok @role-texts.elems == 12, '十二个 role 都可读';

# ── Session 的 role 接线（1.34.0 / Phase 3 角色优化）────────────────
# 2 个带属性的 role 静态 does（Rakudo 不能在实例创建后补属性槽）；
# 其余 10 个无属性 role 改为运行期按需组合：!compose-lazy-role 里静态 require
# + ^add_role + ^compose，首次调用其方法时由 FALLBACK 触发；非 minimal 会话在
# TWEAK 里一次性组合全部 10 个，语义与原 does 等价。
my Str $does-block = $sess-text.lines.grep({ .contains('does Rakuish::REPL::Session::') }).join("\n");
is $does-block.match(:g, /'does Rakuish::REPL::Session::' (\w+)/).elems, 2,
    'Session 静态 does 2 个带属性的 role（Commands / Config）';
for <Commands Config> -> $r {
    ok $does-block.contains("does Rakuish::REPL::Session::{$r}"), "Session does {$r}";
}
for @expected -> $r {
    next if $r eq 'Commands' || $r eq 'Config';
    ok $sess-text.contains("require Rakuish::REPL::Session::{$r};"),
        "Session 懒组合 {$r}（运行期 require + ^add_role）";
}

# ── 求值核心留在 Session，且不在任何 role 里 ──────────────────────
# 这五个是「会话本身」：状态在它们手里，搬走等于让 role 反向拥有会话状态。
# 0.2xx.0 组合式重构：纯解析方法（!pure-decl / !scan-cell / !error-loc）
# 随输入解析层搬进 Parse.rakumod（docs/design-session-composition.md §4.1），
# 求值核心保留 !eval-raku / !eval-line-body（EVAL 词法包约束，见该文档 C1）。
my @core = <!eval-raku !eval-line-body>;
for @core -> $m {
    ok $sess-text.contains("method {$m}("), "求值核心 {$m} 留在 Session";
    my @in-roles = @role-texts.grep({ .contains("method {$m}(") }).elems;
    is @in-roles, 0, "求值核心 {$m} 不在任何 role 里";
}

# 解析层搬到独立模块：不在 Session、不在 role、在 Parse.rakumod
my IO::Path $parse = $lib.add('Parse.rakumod');
ok $parse.e, 'Parse.rakumod 在';
my Str $parse-text = $parse.slurp;
for <pure-decl scan-cell error-loc> -> $m {
    ok $parse-text.contains("method {$m}("), "解析层 {$m} 在 Parse.rakumod";
    nok $sess-text.contains("method !{$m}("), "解析层 !{$m} 不在 Session";
    my @in-roles = @role-texts.grep({ .contains("method !{$m}(") }).elems;
    is @in-roles, 0, "解析层 !{$m} 不在任何 role 里";
}

# 渲染段同理：0.2xx.0 组合式重构第二步随渲染层搬进 Render.rakumod
# （docs/design-session-composition.md §4.2），门面只留委托方法。
my IO::Path $render-file = $lib.add('Render.rakumod');
ok $render-file.e, 'Render.rakumod 在';
ok $render-file.slurp.contains('method render('), 'render 在 Render 模块';
ok $sess-text.contains('$!render.render($r)'), 'Session 的 render 是委托（逻辑在 Render）';
is @role-texts.grep({ .contains('method render(') }).elems, 0, 'render 不在任何 role 里';

# ── 接缝规则：role 不许读会话的私有状态、必须自带 use ──────────────
# 判别式要排除两种合法情形，否则测的是噪声不是规则：
#   ① 注释里提到私有名（讲解为何不搬）；
#   ② `$!.message` —— 这是 Raku 的异常变量，不是会话状态。
# Commands 例外：ADR-0060 允许「类方法也必须写的属性」随方法搬走，
# 它确实拥有三个（last-error-kind / last-error-loc / error-mode）。
my regex priv-state { <[$@%&]>\!<[A..Za..z_]> [<[A..Za..z_]>|<[0..9]>|\-]* }
my @commands-owned = <last-error-kind last-error-loc error-mode>;
for @role-files -> $f {
    my Str $name = $f.basename;
    my @lines = $f.slurp.lines.grep({ !.trim.starts-with('#') })>>.subst(/\$\!\./, '', :g);
    my Str $code = @lines.join("\n");
    my @hits = $code.match(:g, /<priv-state>/).list.map(*.Str).unique.sort;
    @hits = @hits.grep({ my $h = $_; !@commands-owned.grep({ $h.contains($_) }).elems }) if $name eq 'Commands.rakumod';
    is @hits.elems, 0, "{$name} 不读会话的私有状态（ADR-0060 §3.2 / 0071 §8.1）";
}
for @role-files -> $f {
    my Str $text = $f.slurp;
    # 1.33.1 / Phase 2：交互前端依赖改方法内 require（懒加载）后，role 的
    # 依赖声明可以是顶层 use 也可以是 require —— 只要不是靠 Session 的 use 泄漏。
    ok $text.lines.grep({ my $t = .trim; $t.starts-with('use ') || $t.starts-with('require ') }).elems > 0,
        "{$f.basename} 自带 use/require（ADR-0063：Session 的 use 不泄漏进 role）";
}

# ── 冻结决定本身要可查 ────────────────────────────────────────────
my $adr = $root.add('docs/ADR-0071-session-split-freeze.md');
ok $adr.e, 'ADR-0071 存在';
ok $adr.slurp.contains('四条**同时**满足才动') || $adr.slurp.contains('四条'),
    'ADR-0071 写了再拆的判据';
ok $root.add('SPEC.md').slurp.contains('## 3.91'),
    'SPEC 有 §3.91（冻结章节）';

done-testing;
