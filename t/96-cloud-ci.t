use Test;

# ADR-0072：云端 CI 的结构守卫。
#
# 这里守的是三条纪律，不是"YAML 长什么样"：
#   ① 云端与本地跑**同一个入口**（tools/ci.sh），不复制判据；
#   ② Rakudo 版本只有一个来源，且不低于 docs/CI.md 记的下限；
#   ③ 没有"装不上就算了"的逃生口（`|| true`、continue-on-error）。
#
# 没验证的部分（GitHub runner 上第一次是否绿）不在测试能覆盖的范围，
# 由 docs/CI.md 首行状态 + 日志链接把关（ADR-0072 §2 / §6.4）。

my $root = $*CWD;
my $wf = $root.add('.github/workflows/ci.yml');

ok $wf.e, '.github/workflows/ci.yml 存在';
my Str $y = $wf.e ?? $wf.slurp !! '';

# 文件开头是注释（三条纪律），所以"第一行是 name"要看**第一条非注释行**。
my Str $code = $y.lines.grep({ .trim.chars && !.trim.starts-with('#') }).join("\n");
ok $code.lines.first.trim.starts-with('name:'), '工作流有 name（第一条非注释行）';
ok $y.contains('runs-on: ubuntu-latest'), '跑在 ubuntu-latest 上';
ok $y.contains('branches: [main]'), 'push 到 main 触发';
ok $y.contains('workflow_dispatch'), '可以手动触发（便于第一次验绿）';

# ── 入口唯一 ─────────────────────────────────────────────────────
ok $y.contains('bash tools/ci.sh'), '云端跑的是 tools/ci.sh（唯一入口）';
nok $y.contains('prove6'), '云端没有另写 prove6 命令';
nok $y.contains('raku -Ilib t'), '云端没有另写逐文件测试命令';

# ── 没有逃生口 ───────────────────────────────────────────────────
# 判据看**代码行**：头部注释里就写了「绝不走 `|| true`」这句，会被 $y 搜到。
nok $code.contains('|| true'), '没有 `|| true` 吞掉依赖安装失败';
nok $code.contains('continue-on-error'), '没有 continue-on-error';

# ── Rakudo 版本：一处来源，且不低于文档下限 ──────────────────────
my $vm = $y.match(/ 'RAKUDO_VERSION:' \s* "'" (<[0..9.]>+) "'"/);
my Str $ver = $vm ?? ~$vm[0] !! '';
ok $ver.chars > 0, "工作流里能读出 RAKUDO_VERSION（{$ver}）";
ok $y.contains(q{rakudo-moar-${RAKUDO_VERSION}-01-linux-x86_64-gcc.tar.gz}),
    '用官方预编译 tarball（不 build、不 rakubrew）';

my Str $ci-doc = $root.add('docs/CI.md').slurp;
my $fm = $ci-doc.match(/ 'Rakudo ≥ ' (<[0..9.]>+) /);
my Str $floor = $fm ?? ~$fm[0] !! '';
ok $floor.chars > 0, "docs/CI.md 记了 Rakudo 下限（{$floor}）";
if $ver.chars && $floor.chars {
    my @v = $ver.split('.').map(*.Int);
    my @f = $floor.split('.').map(*.Int);
    ok (@v[0] > @f[0]) || (@v[0] == @f[0] && @v[1] >= @f[1]),
        "云端 Rakudo {$ver} 不低于文档下限 {$floor}";
}

# ── 报告可查 + 决定可查 ──────────────────────────────────────────
ok $y.contains('upload-artifact'), '失败/成功都上传报告（可查）';
ok $y.contains('ci-report.txt'), '上传的是 ci.sh 的机器可读报告';
ok $root.add('docs/ADR-0072-cloud-ci.md').e, 'ADR-0072 存在';
ok $ci-doc.contains('.github/workflows/ci.yml'), 'docs/CI.md 指向这份工作流';

done-testing;
