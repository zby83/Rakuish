# ADR-0072：云端 CI 启用（V-365）

- **状态**：已采纳（0.157.0）
- **日期**：2026-12-01
- **相关**：`docs/CI.md`（入口与失败判据）、`tools/ci.sh`（唯一入口）、ADR-0039（Windows 子树回收，与本文无关但对 CI 有影响的既有事实）、ADR-0071（同批的拆分冻结）
- **测试**：`t/96-cloud-ci.t`（11 条，新）

## 1. 背景与上一条决定

0.120.1 的 `docs/CI.md` 做过一个决定：**不放进一个"看起来像 CI、但永远不会跑"的 YAML**。
理由是远端在 Gitee、Gitee Go 要网页端开通、构建机里没有 Rakudo，
而"写了不验证就等于挂牌子"。§7 还留了一句停止条件：

> 等真的把云端触发接通（并且第一次绿跑有日志链接可查）之后，再把状态改掉 —— 不要提前改。

这条决定是对的，但它把问题悬在那儿：`README`/评审都写着"无云端 CI"，
而这属于**工程成熟度**这一维度里唯一还能靠自己解决的一项（其余是生态）。

0.157.0 换个角度解决：**把"能不能跑"与"平台是否接通"拆成两个可验证的问题。**

## 2. 这次验证了什么、没验证什么

| 问题 | 这次怎么答 | 结论 |
|---|---|---|
| 干净机器上，从零装 Rakudo + 三个核心依赖 + 跑全套件，会绿吗？ | 在 WSL 里用一个**全新的** Rakudo 预编译 tarball（`/tmp/rktest2/...`）+ 新装的 JSON::Fast / Terminal::API / Terminal::LineEditor，跑 `bash tools/ci.sh` | **第一轮 RED、修完第二轮绿**（见 §4）——这一轮的价值全在这里 |
| Rakudo 怎么装最省事？ | 试了 `rakubrew download`（需要 `rakubrew init` / `mode shim`，CI 里要额外一次 shell hook 配置）与官方预编译 tarball | **tarball 胜**：19.9 MB，解压即用，**自带 zef**，无构建、无 shell hook、无 sudo |
| 工作流文件本身合法吗？ | `npx js-yaml .github/workflows/ci.yml` 解析 | 合法（结构、`on`、`jobs`、`steps` 均可读） |
| GitHub 上第一次跑会不会绿？ | **没验证** | 未知 |

最后一行必须明说：**本文不声称"云端已经绿过"**。`docs/CI.md` 的首行状态仍是
"云端自动触发未启用"，改它的条件也不变（有日志链接可查的第一次绿跑）。

第一轮 RED 是本轮**最有价值的产出**，它把三条只能靠"干净机器"才暴露的假设打掉了：

1. **`try` 的失败值不可依赖。** 五份测试用
   `my $probe = try { 需要依赖的调用 }; if !$probe.defined { skip ... }` 做依赖探测。
   Rakudo v2026.11 上实测：普通的 `die` / `X::….new(...).throw` / `require 不存在的模块`
   赋出来都是 **`Any`**（`.defined` 安全）；但「可选依赖缺失 → 深层抛 `X::Rakuish::Data`
   → 穿过带返回类型约束的多层调用」这条路上赋出来是 **`VMNull`**，而 `VMNull` 连
   `.defined` 都会再抛一次。于是"缺依赖 → 干净地 skip"在执行时变成"缺依赖 → 崩溃"。
   开发机上这些依赖都装着，`try` 永远走成功分支，所以这个洞**只会在干净机器上炸** ——
   正好就是 CI 这台机器。修法：默认 False + `CATCH { default { … } }`（别赌是哪一种失败值）。
2. **`done-testing` 只声明计划，不停止执行。** 探测失败后写
   `skip $why, $n; done-testing;` 会照样往下跑到需要依赖的代码上。必须再 `exit 0;`。
3. **`cmd-open` 也有同一个洞**：`open --external` 在缺 DuckDB 时不是给出可读错误，
   而是崩溃（`No such method 'defined' for invocant of type 'VMNull'`，栈顶
   `Shell.rakumod` 的 `cmd-open`）。这是**用户能碰到的真 bug**，不只影响测试。

这三条合起来说明一件事：`docs/CI.md` §4 原先那句"可选依赖缺失时相关用例按既有语义跳过"
是**愿望，不是事实**。

## 3. 决定

1. **入口只有 `bash tools/ci.sh`**：云端不另写一套测试命令。同一份退出码语义
   （runner 退出码 / `not ok` / 防空跑 / console 层）在本地与云端一致。
2. **Rakudo 用官方预编译 tarball**，版本只在 `RAKUDO_VERSION` 一处：
   `https://rakudo.org/dl/rakudo/rakudo-moar-<版本>-01-linux-x86_64-gcc.tar.gz`。
3. **依赖装不上就失败**，绝不 `|| true`。`Terminal::API` 的 `--force-test` 只跳**上游**测试
   （无 TTY 环境它的自测会失败，`docs/CI.md` §2.1 早有记录），Rakuish 自己的测试照跑。
4. **工作流放在 `.github/workflows/ci.yml`**，并在 `docs/CI.md` §5 写清：远端在 Gitee 时
   这份文件不会自己触发；要触发有两条路 —— 镜像到 GitHub，或在 Gitee Go 里按同一组
   命令手搓流水线（`docs/CI.md` §5 给出已实测的安装命令）。
5. **报告当制品上传**（`tmp/ci-report.txt` / `tmp/ci-runner.log` / `tmp/console.log`），
   让"红了"有东西可查，而不是只留一行结论。

## 4. 等价复现的证据（0.157.0，WSL2 / Ubuntu）

**第一轮（修之前）**：全新 Rakudo tarball + 三个依赖，`bash tools/ci.sh` 报

```
files=90   assertions=4176   not_ok=0   result=FAIL
问题总数（not ok + 非零退出码 + 缺 TAP plan）: 12
```

`not_ok=0` 却有 12 个问题 —— 全是"进程直接死掉 / 没打印 TAP"，看起来像环境问题，
实际是 §2 那三条假设集体失效：

```
10-repl-shell.t    MoarVM rc=1   plan=0   ← cmd-open 的 VMNull 洞
51-meta-provides.t MoarVM rc=3   notok=3  ← 快照取在工作树改到一半（ADR 计数）
74-arrow-read.t    MoarVM rc=255           ← 缺 Arrow::IPC，探测自己炸了
76-duck-sql.t      MoarVM rc=1   plan=0    ← 缺 Duckula，探测自己炸了
78-arrow-fast-path.t MoarVM rc=255         ← 同上
93-duck-boundary.t MoarVM rc=1   plan=0    ← 同上
```

**第二轮（修完）**：先单独复验五份测试在干净机器上 `rc=0 / notok=0`，再整套复跑。

**第三轮（最终树，`bash tools/ci.sh`）**：

```
ci_entry=tools/ci.sh   version=0.157.0   platform=linux
raku=Welcome to Rakudo™ v2026.11.
runner=bash tools/run-all.sh
runner_exit=0
files=92   assertions=4468   not_ok=0   console=pass
result=PASS
```

注意 `files=92` 与 Windows 的 `92` 相同、`assertions=4468` 比 Windows 的 `4,498` 少 30 条 ——
这是**正常**的：平台条件块（`t/02` / `t/10` / `t/43` / `t/56` / `t/59` / `t/71` …）在 Linux 上整段跳过，
HANDOFF 的「Linux 断言数更少」那条一直这么写着。手工对比过两边的 `not ok` 都是 0。

这份复现的价值不在"证明 GitHub 会绿"，而在**证明工作流里那三段 shell 是对的**，
并且顺手把"缺可选依赖时测试会不会老实跳过"这件事证伪了一遍。剩下不确定的只有
runner 镜像差异（预装了什么、有没有 TTY）。

## 5. 没采用的方案

- **`rakubrew`**：需要 `rakubrew init` 或 `mode shim`（实测 `rakubrew download` 在未 init 时
  直接报 "The shell hook required to run rakubrew … seems not to be installed"），
  多一层可失败的东西，换来的只是"能切版本"——本项目只需要一个版本。
- **从源码 build Rakudo**：CI 里 10+ 分钟起步，且需要配置构建缓存；预编译 tarball 已满足。
- **只在 Gitee Go 里配**：Gitee Go 的 YAML 我无法端到端验证，写成一份没人跑过的
  `.workflow/*.yml` 就正好落回 0.120.1 拒绝的那个坑。改为"同一组命令 + 文档配方"。
- **把 CI 拆成矩阵**（Linux × Windows × 多 Rakudo）：Windows 的 console 层要 winpty、
  真终端探针依赖 ConPTY，云端 runner 上无法保证；先只做 Linux 一条腿，红了再加。
- **在 CI 里装齐可选依赖**（DB::DuckDB / Duckula / Arrow::IPC）：那样 CI 会绿，
  但用的是"把依赖堆上去"的办法盖住测试探测本身的错。缺陷在探测，不在依赖。

## 6. 不变量

1. 云端与本地跑的是**同一个入口**（`tools/ci.sh`），判据不复制。
2. Rakudo 版本只有一个来源（工作流的 `RAKUDO_VERSION` 与 `docs/CI.md` §4 的下限同时成立）。
3. 依赖安装失败必须让 job 失败；`--force-test` 只用于上游自测。
4. `docs/CI.md` 首行状态只在实际绿跑后改，且必须带日志链接。
5. 工作流文件受 `t/96-cloud-ci.t` 守卫（入口、版本来源、制品上传、无 `|| true`）。
6. **依赖探测不许用 `= try { … }` + `.defined`**：失败值可能是 `VMNull`（见 §2 第 1 条的实测边界），`.defined` 自己会抛。
   要默认 False + `CATCH`（或先声明后赋值）。`skip` 之后必须 `exit 0`，因为
   `done-testing` 不停执行。这条写进 `docs/DEVELOPMENT.md` §8.7 的测试规范。
7. 库代码里凡是"可能因为缺可选依赖而抛"的调用，也走 `CATCH`（`cmd-open` 就是这么修的）。

## 7. 下一步

- 第一次云端实跑之后：把 `docs/CI.md` 首行改成"已启用"并贴日志链接，`t/96` 同步。
- 再之后可考虑：Windows 腿（要解决 winpty/ConPTY）、`zef install .` 冒烟 job
  （0.154.1 / 0.155.1 两个安装事故都发生在这一条路径上，值得单独一条）。
- 潜在同类洞（已扫出、未触发）：`t/01` / `t/18` / `t/19` / `t/65` 里还有几处
  `= try { … }` + `.defined` 的探测，目前它们从不抛所以没炸；等哪天那几处会抛要按 §6.6 改。
