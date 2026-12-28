# ADR-0104：MCP 工具面收敛与 token 优化（7 → 2 + instructions + 看门狗）

- 日期：2026-12-28
- 版本：Rakuish 1.49.0
- 状态：Accepted（1.49.0，**破坏性**：MCP 工具面 7 → 2）
- 关联：SPEC（MCP 接入段）；演进 ADR-0092（MCP 收口）。实施细节与逐字文案见
  `docs/DESIGN-MCP-AI-TOKEN.md`（本文是决策记录，设计文档是施工图）。

## 1. 背景

MCP 的成本结构与 HTTP 接口不一样，两笔账：

1. **常驻成本**：`tools/list` 返回的全部 schema 会被客户端放进**每一轮**的上下文
   （多数客户端每轮重发）。所以「工具个数 × 每个描述长度」是每轮都要付的税。
   实测（本机，2026-12-28）：1.48.1 的 7 个工具 / 1747 字节 ≈ 1.6–2.4k token 每轮。
2. **回合成本**：Agent 一次调用拿不到答案就再来一次。**错误文本不可操作**
   （「第 N 格」是服务端历史编号，模型对不上）、**输出装饰过多**、**卡死无超时**
   （`while 1 {}` 永久钉死主循环，`MCP.rakumod` 明写「要中断只能关连接」），
   三种都在额外烧回合。

参考实现：Raku++（`ash/rakupp`）的 `McpServer.cpp`（714 行）只有 **2 个工具**、
英文短描述、`initialize.instructions`、`isError` 仅 true 时发、`--timeout` 看门狗
（到点回一帧 isError 后退出，客户端下次调用自动重启）。其取舍全部可复验。

## 2. 决策

### 2.1 工具面 7 → 2（破坏性，不做兼容别名）

| 保留 | 语义 |
|---|---|
| `eval` | 一格输入 = 一个 REPL 格（Raku 源码 / `!` 外部命令），跨调用持久 |
| `session` | 只读内省，`what = info \| history \| inspect \| capabilities` |

移除：`info` / `history` / `inspect` → 并入 `session(what=…)`；`capabilities` →
`session(what=capabilities)`（紧凑 JSON）；`repl`（回的是终端渲染副本，eval 已回过
内容）、`snapshot`（写盘副作用）→ 删除。会话开始时客户端才拉 `tools/list`，
旧调用只出现在历史会话，不做别名。

### 2.2 每轮 token 的三处削减

- **描述写给模型**：每条工具描述回答「做什么 + 坑在哪」（省一次白跑），共享语义
  只写一次进 `initialize.instructions`（2025-06-18 标准字段，客户端当系统提示）。
- **输出即证据**：不回 `Out[n]` / ANSI / 渲染副本；`isError` 仅 true 时发
  （规范默认 false）；`capabilities` 用 `:!pretty` 紧凑 JSON。
- **错误文本规范化**（纯函数 `mcp-error-text`）：`编译错误:` → `compile error:`、
  `运行错误:` → `runtime error:`、`（第 N 格第 M 行）` → ` (line M)`、
  `（第 N 格）` → ` (in this cell)` —— 行号是**提交代码内的行**，模型能直接定位。

验收门：`to-json(tools(), :!pretty).chars <= 1300`（实测 ~1280）。

### 2.3 协议层错误码（新增 -32602）

参数形状错误（未知工具 / `eval` 缺 `code` / `session` 的 `what` 不在枚举 /
`what=inspect` 缺 `name`）→ **JSON-RPC `-32602`**（规范要求，客户端不重试）；
执行失败（编译 / 运行 / `!` 非 0 退出）仍走工具结果 `isError=true`。

### 2.4 看门狗 `--timeout`（新增）

- 命令：`rakuish mcp [--timeout=SECS]`，默认 120s，`0` = 关；非法值 stderr + 退出码 2。
- 只在 `tools/call` 执行段 armed（排队读帧 / initialize / ping 不 arm）。
- 到点：看门狗线程用**预先序列化好的** id 写一条手写 JSON 的 isError 帧
  （绝不用 JSON::Fast / Session —— 主线程可能正卡在 EVAL 里持着锁），然后 `exit 0`
  （对客户端是「正常断开」，它按需重启；状态丢失写进错误文本）。
- 可行性已在本机 Rakudo 2026.11 复验（主线程死循环时后台线程照常被调度）。

### 2.5 会话构造

MCP `Server.new` 改用 **minimal 会话**（Phase 1 语义）：跳过 load-config /
apply-features / init-snapshot，快照整体关闭 —— 不再每格把 `%.state` 序列化落盘
（AI 会话的内存 / 磁盘大头）。功能包语义不受影响（`feature-on` 对空表回落默认值）。

## 3. 不做（防过度设计）

- **不做** `--sandbox`（ADR-0019 / ADR-0092 §1 口径不动：本地全权 shell）；
- **不做** `structuredContent` / `outputSchema`（双份数据 = 双份 token）；
- **不做** `notifications/cancelled` 消费（引擎不支持中断，看门狗已覆盖后果）；
- **不做** `resources` / `prompts` / `sampling` / `listChanged`；
- **不改** `Kernel` / `Session` / 引擎协议，只改 MCP 模块 + 校验 + 看门狗；
- **不抄** Raku++ 的 `protocolVersion` 回显（固定 `2025-06-18` 合规且诚实）、
  method 缺失静默丢弃、非对象 JSON 报 `-32700`（应 `-32600`，Rakuish 已对）。

## 4. 验收

- `raku -Ilib t/120-mcp.t`（新增 2 工具、-32602、无 isError 键、instructions、
  错误文本、看门狗 6 类断言）；
- `raku -Ilib t/51-meta-provides.t`（版本同步守护）；
- `tools/session-driver.raku mcp` 的 `checks[]` 汇总（工具面断言同步为 2）。
