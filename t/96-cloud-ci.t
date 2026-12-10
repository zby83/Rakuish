use Test;

# ADR-0072：云端 CI 的结构守卫。
#
# 这里守的是四条纪律，不是"YAML 长什么样"：
#   ① 云端与本地跑**同一个入口**（tools/ci.sh），不复制判据；
#   ② Rakudo 由自建 runner **预装**，workflow 只校验版本，不下载、不 build；
#   ③ 版本下限只有一个口径，且不低于 docs/CI.md 记的下限；
#   ④ 没有"装不上就算了"的逃生口（`|| true`、continue-on-error）。
#
# 没验证的部分（GitHub runner 上第一次是否绿）不在测试能覆盖的范围，
# 由 docs/CI.md 首行状态 + 日志链接把关（ADR-0072 §2 / §6.4）。

my $root = $*CWD;

# 工作流有两个位置：仓库里给 GitHub 用的 `.github/workflows/ci.yml`，
# 以及发布包里的副本 `tools/ci/github-workflow.yml`。
# raku-pm dist 不打包点目录，所以从 tarball 装的时候只能看到后者。
# 两份都在时必须逐字节一致（防止改了一份忘了另一份）。
my $wf-gh = $root.add('.github/workflows/ci.yml');
my $wf-dist = $root.add('tools/ci/github-workflow.yml');
ok $wf-gh.e || $wf-dist.e, '工作流存在（仓库或发布包副本）';
ok !($wf-gh.e && $wf-dist.e) || $wf-gh.slurp eq $wf-dist.slurp,
    '两份工作流逐字节一致';

my $wf = $wf-gh.e ?? $wf-gh !! $wf-dist;
my Str $y = $wf.e ?? $wf.slurp !! '';

# 文件开头是注释（四条纪律），所以"第一行是 name"要看**第一条非注释行**。
my Str $code = $y.lines.grep({ .trim.chars && !.trim.starts-with('#') }).join("\n");
ok $code.lines.first.trim.starts-with('name:'), '工作流有 name（第一条非注释行）';
ok $y.contains('runs-on: [self-hosted, linux, raku]'),
    '跑在自建 runner（self-hosted, linux, raku）上';
ok $y.contains('branches: [main]'), 'push 到 main 触发';
ok $y.contains('workflow_dispatch'), '可以手动触发（便于第一次验绿）';

# ── 入口唯一 ─────────────────────────────────────────────────────
ok $y.contains('bash tools/ci.sh'), '云端跑的是 tools/ci.sh（唯一入口）';
nok $y.contains('prove6'), '云端没有另写 prove6 命令';
nok $y.contains('raku -Ilib t'), '云端没有另写逐文件测试命令';

# ── Rakudo 由 runner 预装，workflow 只校验 ────────────────────────
# `$*RAKU.version` 是语言版本 v6.d；编译器版本在 `$*RAKU.compiler.version`。
ok $y.contains('$*RAKU.compiler.version'),
    '版本断言看 compiler.version（不是语言版本 v6.d）';
nok $y.contains('rakudo-moar-'), '不下载 Rakudo tarball（由自建 runner 预装）';
nok $y.contains('rakubrew download'), '不走 rakubrew 下载';

# ── 没有逃生口 ───────────────────────────────────────────────────
# 判据看**代码行**：头部注释里就写了「绝不走 `|| true`」这句，会被 $y 搜到。
nok $code.contains('|| true'), '没有 `|| true` 吞掉依赖安装失败';
nok $code.contains('continue-on-error'), '没有 continue-on-error';

# ── Rakudo 版本：一处口径，且不低于文档下限 ──────────────────────
my $vm = $y.match(/ 'RAKU.compiler.version >= v' (<[0..9.]>+) /);
my Str $ver = $vm ?? ~$vm[0] !! '';
ok $ver.chars > 0, "工作流里能读出 Rakudo 下限（{$ver}）";

my Str $ci-doc = $root.add('docs/CI.md').slurp;
my $fm = $ci-doc.match(/ 'Rakudo ≥ ' (<[0..9.]>+) /);
my Str $floor = $fm ?? ~$fm[0] !! '';
ok $floor.chars > 0, "docs/CI.md 记了 Rakudo 下限（{$floor}）";
if $ver.chars && $floor.chars {
    my @v = $ver.split('.').map(*.Int);
    my @f = $floor.split('.').map(*.Int);
    ok (@v[0] > @f[0]) || (@v[0] == @f[0] && @v[1] >= @f[1]),
        "云端 Rakudo 下限 {$ver} 不低于文档下限 {$floor}";
}

# ── 报告可查 + 决定可查 ──────────────────────────────────────────
ok $y.contains('upload-artifact'), '失败/成功都上传报告（可查）';
ok $y.contains('ci-report.txt'), '上传的是 ci.sh 的机器可读报告';
ok $root.add('docs/ADR-0072-cloud-ci.md').e, 'ADR-0072 存在';
ok $ci-doc.contains('.github/workflows/ci.yml'), 'docs/CI.md 指向这份工作流';

done-testing;
