# Datum 测试套件（Rakuish）

用 [Datum](https://gitee.com/skyter10086/datum) 编排的 Rakuish 验收套件：CLI、管道 REPL、
notebook 行协议、MCP JSON-RPC、后端引擎池（租约/粘性/重连）。

## 运行

```sh
# 在 rakuish 仓库根目录（本文件位于 datum/ 下）：

# 校验配置
raku -IC:/Users/Administrator/Datum/lib C:/Users/Administrator/Datum/bin/datum validate datum/datum.json

# 全量运行（默认矩阵：11 场景 × isolated + 2 场景 × backend-pool = 13 cells）
raku -IC:/Users/Administrator/Datum/lib C:/Users/Administrator/Datum/bin/datum run datum/datum.json

# 只跑一类
raku -IC:/Users/Administrator/Datum/lib C:/Users/Administrator/Datum/bin/datum run datum/datum.json --scenario='notebook-*'

# 输出目录可指定；报告在 <out>/report.json / report.md
raku -IC:/Users/Administrator/Datum/lib C:/Users/Administrator/Datum/bin/datum run datum/datum.json --out=datum-runs/latest
```

> 若已 `zef install Datum`，可直接用 `datum validate datum/datum.json` 等，省掉 `-I`。

## 覆盖矩阵

| 场景 | kind | driver | 验证点 |
|---|---|---|---|
| cli-version | command | — | `--version` 退出 0、输出版本 |
| cli-help | command | — | `--help` 退出 0、含用法段 |
| cli-eval-say | command | — | `-e 'say 6*7'` → stdout 42 |
| cli-eval-binding | command | — | `-e '1+1'` → `Out[1] = 2`；启动分阶段剖析 |
| cli-run-script | command | — | `run` 跑脚本、参数进 `@*ARGS` |
| cli-die | command | — | `-e` 里 die → 退出码 1、错误文案 |
| cli-unknown-flag | command | — | 未知选项 → 退出码 2 + stderr |
| repl-piped | session | stdin | 管道批量输入到 EOF：Out 绑定、跨格变量 |
| notebook-session | session | notebook | `rakuish-notebook` 两格执行、shutdown |
| mcp-session | session | mcp | initialize / tools/list / 两次 eval 会话持久 |
| backend-session | session | backend | 真 broker + Eval::Client：租约/粘性/重连 |

### backend-pool 环境

`environments[1]` 走 `mode=backend-pool`：Datum prepare 阶段自动拉起
`rakuish backend serve` broker，并对每个 cell 做 `observe`（version + backend-runtime +
backend-stats 三件套）；CLI 场景在该环境下验证引擎池可用。

## 环境隔离

每个 cell 的 workspace 自动注入（Datum `Workspace::build-environment`）：
`HOME/USERPROFILE` 指向临时 workspace、`RAKUISH_NO_RC/NO_SNAPSHOT/NO_AUDIT`、
`NO_COLOR`，并把 `RAKUISH_AUDIT/BACKEND_RUNTIME/SNAPSHOT` 指到 workspace 内。

## 已知边界：repl-pty 不进默认矩阵

`scenarios/repl-pty.json`（PTY 交互 REPL）保留但**默认不跑**。原因：Windows 上 PTY
行编辑器在「提示符就绪后立即再次 Ctrl-D/exit」存在竞态——Rakuish 官方
`tools/session-driver.raku` 的 pty 分支用「Ctrl-D + 一次重试」也只在约 1/3 轮次
稳定退出（本机实测 3/3、1/3、0/3 波动）。Datum `wait_exit` 只有一次机会，无重试，
默认纳入会把套件变得 flaky。需要交互 REPL 覆盖时可手动：

```sh
raku -IC:/Users/Administrator/Datum/lib C:/Users/Administrator/Datum/bin/datum run datum/datum.json --scenario='repl-pty' --out=datum-runs/pty
```

若未来 Datum 支持 `retries` 或重复 Ctrl-D 收尾，可把它移回默认矩阵。

## 契约与参考

- Rakuish session 线协议：`docs/SESSION-DRIVER-CONTRACT.md`
- Datum D6 会话驱动：`Datum/docs/TOOLCHAIN-MANUAL.md`、`Datum/t/23-session-kind.t`
- backend fixture 源自 Datum `t/fixtures/session/backend-client.raku`，本套件
  改用官方 `rakuish backend serve` 子命令拉起 broker（绕开 Windows `-e` 转义）。