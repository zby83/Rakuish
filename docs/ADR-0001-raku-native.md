# ADR-0001：Rakuish 不再实现 bash / POSIX 子集（API v3）

- **日期**：2026-11-09
- **状态**：Accepted（Phase 0–2 已落地，Phase 3–5 待续）
- **依据**：`docs/DESIGN-RAKU-NATIVE.md`、`docs/REVIEW-2026-11-09.md`
- **影响范围**：命令语言底座、文件 / 进程 API、REPL、脚本、Agent 接口

---

## 1. 背景

v2（`api = 2`，0.28.x）的 `SPEC.md` / `Parser` / `Engine::Pipeline` / `Shell::*` /
`bin/rakuish-sh` 是一套**用 Raku 实现的 bash 子集**：`$VAR`、`|`、`>`、`&&`、
`test`、`export`、`cd`、heredoc……

`docs/REVIEW-2026-11-09.md` 列出的 7 个 P0 不是零散 bug，而是这套底座的必然产物：

| 现象 | 根因 |
|---|---|
| `rm -r` 对非空目录失败 | 自建 `Platform::Path` 没有 `.d`；`IO::Path` 本来就有 |
| `test -L` 恒 False、`test -r` 只看存在 | 自建 `Stat.is-symlink` 硬编码 False |
| `ls -la` 被当路径 | 自建 Lexer 要自己解析 flag |
| `yes \| head -1` 挂死、撑盘 | 自建 Pipeline 用临时文件模拟管道 |
| TCP server 无认证、中文损坏 | shell 字符串协议 + 手写 socket 编解码 |
| `dispatch-kind` 无调用点、`run`/反引号走 legacy | 两套语言、两套执行栈长期并存 |

继续在这套语法上补 bash 语义，只会持续制造「实现 vs 文档 vs 测试」三处漂移。
**问题不是还差几个 bug，而是底座选错了。**

## 2. 决策

**Raku 是唯一的命令语言。** 命令是 Raku 函数 / 方法 / 对象，不是文本行。

1. 不再实现、不再扩展 bash / POSIX 语法；
2. 系统操作收敛到会话级 `Sys` 对象，路径一律用 `IO::Path`；
3. 外部命令只接 **argv 数组**，永不经过 shell；
4. 脚本就是 Raku 脚本（`.rakuish` = Raku + 预加载 DSL）；
5. Agent 接口用结构化 op，不用 shell 字符串；
6. 默认安全：本地绑定、token、root 沙箱、大小 / 超时上限、审计。

### 2.1 采纳的 6 条拍板结论（设计 §10 推荐值）

| # | 问题 | 本 ADR 采纳 | 落地阶段 |
|---|---|---|---|
| 1 | `.rakuish` 是否就是 Raku 脚本 | **是**，不再有独立命令语法 | Phase 3 |
| 2 | `!` 是否保留 | **保留，仅做 argv 分词**；不做 `$` / `*` / `\|` / `>` / `&&` / heredoc | Phase 3 |
| 3 | 文件 API 错误模型 | **读 / 写 / 列目录 / stat 抛异常**（Raku 风格）；`rm` / `cp` / `mv` 等破坏性或带 `dry-run` 的操作返回 `Result`；Agent 边界一律用 `Sys.try-op` 转 `Result` | Phase 1 |
| 4 | `Sys` 作用域 | **会话级**；`cwd` / `env` 是对象属性，不调 `chdir`、不改 `%*ENV` | Phase 1 |
| 5 | Agent 默认允许 `exec` | **默认不允许**；显式开启 + 白名单 | Phase 4 |
| 6 | Windows 支持范围 | **argv 外部命令 + 文件 API**；不承诺 bash / POSIX 语法 | Phase 2 |

> 这 6 条按设计文档推荐值采纳；如需改动，改本表并同步 `SPEC-v3.md`。

### 2.2 命名空间策略（本轮关键取舍）

v2 代码和测试仍在仓库里且全绿，P0 修复已在 `2952261` 单独合入。
**因此 Phase 1–2 都不删任何旧模块、不覆盖任何旧类**：

```
Rakuish::V3::Result        Result / Stat / WriteResult / X::Rakuish::V3::*
Rakuish::V3::Sys::FS       read / write / ls / stat / rm / cp / mv / mkdir / glob
Rakuish::V3::Sys           会话级 cwd / env / root / resolve / try-op
```

- 与 v2 完全隔离，`META6.provides` 追加条目即可加载；
- `api` 字段暂保持 `2`：在 Phase 5 删除 legacy、顶层名提升完成前，把 `api` 改成 `3`
  会让依赖方以为 v2 已经消失；
- Phase 5 再把 `Rakuish::V3::*` 提升为 `Rakuish::*`、`api = 3`、重写 SPEC / README。

这是**并行迁移**而不是「半吊子兼容层」：V3 不复用任何 v2 语义，也不接受 shell 字符串。

## 3. Phase 1–2 已落地的范围与明确不做的事

**做**：

- `Result` / `Stat` / `WriteResult` 类型化；
- `Sys::FS`：`read` / `write` / `append` / `ls` / `stat` / `rm` / `cp` / `mv` / `mkdir` / `glob`，
  全部基于 `IO::Path`；
- `Sys::Proc`（Phase 2）：argv-only `exec` / `spawn` / `wait` / `cancel`，
  真流式 Supply、timeout / cancel、UTF-8 安全的输出上限；`cwd` / `env` 通过
  `Proc::Async.start(:cwd, :ENV)` 下传，宿主进程全局不变；
- `Sys`：会话级 `cwd` / `env` / `root`，`resolve()` 做词法归一化 + root 沙箱校验，
  `try-op()` 把异常转成 `Result`；
- Windows + Linux 双平台回归 `t/v3/`（01 / 02 / 03，共 73 + 36 + 49 条断言）。

**不做**（写清楚，避免下一位接手者误判为「漏了」）：

| 不做 | 原因 / 阶段 |
|---|---|
| `Rakuish::DSL`、REPL 改为直接求值 Raku、`!` argv 分词 | Phase 3 |
| JSON-RPC 结构化 op、`Sandbox`、token、审计 | Phase 4 |
| 删除 `Parser` / `Pipeline` / `Shell::*` / `rakuish-sh` | Phase 5；会与已合入的 P0 修复及 v2 测试冲突，需整体下线 |
| `read` 的流式 / `:lines` 惰性读取、非法 UTF-8 替换策略 | Phase 2；本轮用 `max-bytes` 上限 + 明确异常兜住，不静默截断 |
| 完整 glob（`**`、字符集、brace） | Phase 2；本轮只支持 `*` / `?` 的基础匹配 |
| 符号链接中间目录的逐级沙箱校验 | Phase 4 `Sandbox`；本轮只校验路径本身是链接时的解析目标 |

**已知的跨平台诚实边界**：`IO::Path.mode` / `.modified` 在 Windows 上可能返回 0 或不可靠值
（v2 的 HANDOFF §7.17 已记录同类问题）。V3 `Stat` 如实返回，不编造 1970 年假时间；
取不到时 `modified` 未定义、`mode` 为 0，由调用方判断。

## 4. 迁移路线

| Phase | 内容 | 状态 |
|---|---|---|
| 0 | 本 ADR、v2 SPEC 标记 legacy、确定三核心类型 | ✅ 本轮 |
| 1 | `Sys::FS` + `Result` + `Stat` + `IO::Path`，双平台测试 | ✅ 本轮 |
| 2 | `Sys::Proc`（argv / stream / timeout / cancel） | ✅ 本轮（0.30.0） |
| 3 | `Rakuish::DSL` + REPL 直接求值 Raku + `!` 只做 argv | ⏳ |
| 4 | Agent JSON-RPC + `Sandbox`（root / token / allowlist / 审计） | ⏳ |
| 5 | 删除 legacy、顶层名提升、`api = 3`、重写 README / SPEC / META6 | ⏳ |

## 5. 后果

**正面**

- 文件 API 直接解决 `rm -r` / `test -L` / `ls -la` 这一类 bug 的**根因**：不再自建 Path / Stat；
- Agent 拿到的是可校验的类型化参数，不再有 shell 注入面；
- 多会话 cwd / env 互不污染。

**代价 / 风险**

- 短期内仓库里同时存在 v2 与 V3 两套 API，文档必须明确标注哪套是主线；
- Phase 3 改 REPL 会动到 `%magic` / `auto-shell` 等用户习惯，需要单独的产品确认；
- Phase 5 删除 legacy 前，现有 42 个 `.t` 与 bash 对拍工具仍在维护成本里。

## 6. 验收口径（Phase 1–2）

- `raku -Ilib t/v3/*.t`：Windows 与 Linux 均 `not ok = 0`；
  （01 文件 API 73 条 / 02 会话语义 36 条 / 03 进程 API 49 条）；
- `bash tools/run-all.sh`：V3 新增的 `t/v3/*.t` 必须稳定全绿；v2 全套存在**既有 flaky**
  （`61-spec-e2e.t` S-403，Linux 上连跑 3 次 2 失败 1 通过，详见 HANDOFF §12.3），
  因此验收以「失败清单不新增」为准，而不是只看「问题总数」这个数字；
- `META6.json` 版本按 semver 递增，`provides` 覆盖所有新模块；
- 每个新增能力有对应 `.t`；断言同时包含正向（必须含 Y）与反向（不得含 X）。
