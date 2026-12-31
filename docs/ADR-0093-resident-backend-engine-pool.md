# ADR-0093：常驻后端引擎池与快照契约

- 状态：Accepted（1.37.0）
- 相关：ADR-0021（引擎子进程）、ADR-0022（会话快照）、ADR-0051（求值协议）、ADR-0062（Session role 拆分）

## 1. 背景

交互 REPL 的提示符已经通过乐观 prompt 提前出现，但首格仍需等引擎启动（1.58.0 仍保留乐观 prompt，仅把引擎侧预热改为 ready 后分片异步，见 ADR-0112）
（Windows 热态约 0.55 s）。对单机用户收益有限；对 AI / Agent 多会话、并发
子任务，每次开短会话都重复付启动成本，且需要隔离崩溃。另一方面，Rakudo 的
运行时会话状态（类、闭包、模块、Out/history、外部连接）无法可靠卸载重置，
因此不能把用过的引擎 reset 后借给下一个会话。

## 2. 决策

### 2.1 常驻后端引擎池（opt-in）

- 抽象是 **warm engine lease pool**，不是数据库式连接池：每个新租约拿到
  一个全新 worker，会话结束后销毁补货；不复用旧状态。
- 后端 broker（`Rakuish::Backend::run-server`，命令 `rakuish backend serve`）
  预启动 N 个 headless `Eval::Server`（`serve-engine(:pool)`）；worker 先初始化
  Session 并报 `pool-ready`，broker 收到租约后发 `lease-start`（带客户端 cwd），
  worker `rebase-cwd`、跑启动 hook、发 `ready`。
- 传输：broker ⇄ worker 沿用 stdin/stdout JSON 行协议；客户端 ⇄ broker 走
  loopback TCP **双连接**（上行 client→broker 只写，下行 broker→client 只读），
  避免同一 socket 并发读写触发 Rakudo 解码/句柄竞争。broker 只按行转发，不解析
  eval 帧。
- 粘性会话：`ready` 帧带 `backend-session`；客户端断开后 broker 在 `--session-ttl`
  秒内保留空闲引擎（上限 `--max-sticky`），带同一 session id 重连直接接回原引擎，
  零重放。显式 `shutdown` / `backend-control: release` 或超时则销毁补货。
- 开关：`rakuish --backend` / `RAKUISH_BACKEND=1`（交互 REPL、notebook 客户端）；
  首次会自动拉起脱离进程的 daemon（Windows 用 `Start-Process` ShellExecute +
  隐藏窗口/quiet，避免继承调用方管道句柄；POSIX 用 `nohup ... &`），也可手动
  `rakuish backend serve`。后端不可用时回退本地引擎。
- 有界：`--pool`（默认 2）、`--session-ttl`（默认 300）、`--max-sticky`（默认 16）。
  worker 崩溃/断开后由 broker 补货；池空时按客户端现起 worker（不阻塞已有租约），
  热池随后补齐。MCP 当前仍是进程内 Session，不在此模式内（后续可接入）。

### 2.2 快照契约（缩小契约，不追运行时堆）

- 快照定义为“可重放会话子集”：顶层声明源码重放 + 白名单纯值解码构造；绝不
  `EVAL` 快照文本。白名单：Nil / Bool / Int / Num / Rat / Str / DateTime / Date /
  IO::Path / Version / Array / List / Hash；自定义对象用 `register` 的
  freeze/thaw（rc 后可用 `thaw-pending`）。
- 正式 schema 标识 `rakuish-snapshot/3`（`Rakuish::Snapshot::schema-id` /
  `contract()`），底稿带 `schema` 字段；恢复回执含 `lost-reasons`，逐变量给出
  不可恢复原因（闭包 / 资源 / 超限 / 未注册 thaw / 旧 `.raku` 文本等）。
- 崩溃恢复仍是 best-effort；不承诺保存任意堆对象、闭包、NativeCall 指针、
  线程/锁/连接。

### 2.3 检查点与脚本导出

- 会话命令 `checkpoint [--script <文件>] [--json]`：用户/Agent 主动立即折叠写入
  快照，返回 schema、声明/变量/未保存计数；可选同时导出可重放脚本（复用
  `cells --text`，只含输入、每格补分号、失败格也保留原样）。不自动重放用户格，
  避免重复副作用；rc 由前端在恢复后重新执行。
- 恢复策略：同一会话期间不切换 worker，不需要重放；只有崩溃/迁移时才走
  “声明 + 纯值”的降级恢复。

## 3. 可观察验收

- `t/130-backend.t`：租约、eval、并发 4 租约隔离、粘性重连保留状态、显式释放。
- `t/131-snapshot-contract.t`：schema/contract 字段、lost-reasons（闭包/资源等
  原因可读、thaw-pending 后移除）、`snapshot` 命令显示契约、`checkpoint` 回执与
  `--script` 导出可重放脚本。
- 版本 1.37.0；META6 provides/warmup 加入 `Rakuish::Backend`。
