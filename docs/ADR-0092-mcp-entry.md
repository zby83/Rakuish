# ADR-0092 · MCP 接入口：本地可信 stdio 服务器

- **日期**：2026-12-12
- **对象**：`main` @ 1.29.1 → 1.30.0
- **状态**：已实施
- **相关**：[ADR-0019](ADR-0019-local-full-privilege-shell.md)（Agent 线删除与恢复路径）、
  [ADR-0002](ADR-0002-agent-serve.md)（旧 Agent 协议，已撤销）、
  [ADR-0021](ADR-0021-eval-worker.md)（引擎子进程）

## 1. 决策

Rakuish 提供 `rakuish mcp` 子命令：一个本地 **MCP（Model Context Protocol）stdio
服务器**（JSON-RPC 2.0，协议版本 2025-06-18）。任意支持 MCP 的客户端
（Claude Desktop 等）可以把 Rakuish 当工具调。

这是 ADR-0019 §5「恢复路径」的**窄化重开**：当时撤 Agent 线的前提是
「不可信输入 + 并发」；MCP 客户端由本机用户自己启动，与 REPL / `-e` 处于
同一信任域，因此：

- **不做**沙箱、白名单、token —— 与 ADR-0019 的「全权限本地 shell」一致，
  不给 ADR-0019 §6 反对的「牌子」留还魂的入口；
- 求值走 `Kernel.execute`（V-182 不变式），审计 origin 记 `x-mcp`
  （0.112 的 `x-` escape hatch），`audit` 分账能查到 MCP 侧跑过什么；
- 与引擎协议（`Rakuish::Eval::Protocol`）**互不复用**：那是 REPL 父进程 ↔
  引擎子进程的私有线格式（seq / event 帧），塞一层 JSON-RPC 转译会让两个
  前端互相污染。MCP 走独立进程，`Session` 直接构造。

## 2. 工具面

只列真的能调的（Kernel capabilities 同一条纪律）：

| 工具 | 语义 |
|---|---|
| `eval` | 一行输入 = REPL 一格：Raku 表达式 / `!` 命令；**跨调用持久**（变量、声明、cwd） |
| `repl` | 重放上一格的终端视图（含 `Out[n]`） |
| `inspect` | `Session.inspect-name`（与 `名字?` 同一份实现） |
| `info` / `history` / `capabilities` / `snapshot` | 会话信息 / 历史 / 能力矩阵 / 快照 |

错误语义：求值失败 → `isError=true` 的**工具结果**（不是 JSON-RPC error）；
未知 method → `-32601`；未 initialize 就调 tools → `-32002`；坏 JSON →
`-32700` 且服务器不死（下一帧照常处理）。

## 3. 实测协议坑（都钉进 t/120）

1. **Windows CRLF**：MoarVM 的 `print` 出去是 CRLF（`nl-out` 属性改不动
   `$*OUT` 的实际转换），官方 Python 客户端按行分割把 `\r` 留在行尾，
   pydantic 校验直接拒帧 → emit 走 `write(Blob)`，完全绕开行层。
2. **帧顶层**：响应帧顶层必须恰为 `{jsonrpc, id, result|error}` 三键；
   把 `protocolVersion` 混到顶层会被判非法。
3. **`[ %( … ) ]` 摊平**：Rakudo 2026.11 上这个字面量把内层 Hash 摊成
   Pair 序列（JSON::Fast 输出两个假元素）→ content 数组必须 push 组装。
4. **null result**：`ping` 的 result 必须是 `{}` 不是 null。

## 4. 后果

**好的**：Rakuish 的会话（含 DSL / `!` / 数据引擎）可以被外部 Agent 驱动；
审计分账保留「谁干的」；懒加载不影响 `-e` / REPL 启动时间。

**代价**：一个新进程形态要维护（但比 0.80 的 Agent 线小一个数量级：
协议只有 initialize / tools/list / tools/call，无 stream / cancel / op 白名单）。
`tools/list` 的增量变更通知（`listChanged`）未实现，恒为 False。

## 5. 验证

- `t/120-mcp.t`：30 断言全绿（协议帧契约 + 真进程 e2e）。
- `python tmp-smoke/mcp-client.py`：官方 `mcp` Python 客户端全流程 `ALL OK`。
