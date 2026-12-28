# 设计：`rakuish mcp` 面向 AI 调用的 token 优化（1.48.1 → 1.49.0）

- **日期**：2026-12-28
- **对象**：`C:\Users\Administrator\rakuish`，起点版本 1.48.1，终点版本 **1.49.0**
- **性质**：**破坏性**（MCP 工具面 7 → 2）＋ 新增 `--timeout` 看门狗。配套 ADR 编号 **0104**（实施时写 `docs/ADR-0104-mcp-ai-tool-surface.md`，并更新 `docs/ADR-INDEX.md`）。
- **参考实现**：Raku++（`ash/rakupp`，`HEAD` = `0b690faa2536f199697a27cf054ae51042950859`）
  - `src/McpServer.cpp`（714 行，MCP 服务器全部实现）
  - `docs/guide/integrations/MCP.md`（196 行，设计说明）
  - `tools/mcp-smoke.raku`（201 行，冒烟）
- **读者**：接手实施的 AI。本文档自包含，不需要再看 Raku++ 源码也能开工；需要对照时 §11 给了行号表。

---

## 1. 问题：现状哪里在「每轮都花钱」

MCP 的成本结构和 HTTP 接口不一样，两笔账：

1. **常驻成本**：`tools/list` 返回的全部 schema 会被客户端放进**每一轮**的上下文（不是每会话一次——多数客户端每轮重发）。所以「工具个数 × 每个描述长度」是每轮都要付的税。
2. **回合成本**：Agent 一次调用拿不到答案就再来一次，每次往返 = 一次完整推理。**错误文本不可操作、输出装饰过多、卡死超时**，三种都在额外烧回合。

实测（2026-12-28，本机，脚本 `tmp/measure-tools.raku`）：

| 指标 | Rakuish 现状（1.48.1） | Raku++（rakupp） |
|---|---|---|
| 工具数 | **7**（`eval` `repl` `inspect` `info` `history` `capabilities` `snapshot`） | **2**（`raku` `raku-parse`） |
| `tools/list` 载荷 | **1245 字符 / 1747 字节**（中文描述占大头） | 描述文本 1799 字符（英文，实测源码字面量合计）+ JSON 结构 |
| 每轮 token 粗估 | **≈ 1.6–2.4k token**（中文 ≈ 1.3–1.9 token/字） | **≈ 0.55–0.6k token**（英文 ≈ 4 字符/token） |
| `initialize` 的 `instructions` | 无 | 有（约 700 字符，一次性讲清服务器用途） |
| 工具结果的 `isError` 键 | **每次都带**（`true`/`false` 都发） | 仅 `true` 时发（规范默认 false；省 ~15 字节/次） |
| `capabilities` 输出 | `to-json(:pretty)` **带缩进美化** | —（无此工具） |
| 执行失败的错误文本 | `编译错误: Missing required term after infix（第 4 格）` — 「第 4 格」是**服务端历史编号**，模型无从对应 | `parse` 失败给 `{matched:false, diagnosis:{pos,line,column,rule}}` |
| 卡死（`while 1 {}`） | 无超时、无 cancel，服务器永久卡死（`MCP.rakumod:28-31` 明写） | `--timeout` 默认 120s：对在飞请求回 isError 后**退出进程**，客户端下次调用自动重启 |
| 未知工具 / 缺参 | 走 `isError` 工具错误（`MCP.rakumod:369-371`） | 走 JSON-RPC `-32602`（符合 MCP §tools） |
| 降权模式 | 无（ADR-0092 §1 有意不做） | `--mcp --sandbox`（本次**不抄**） |

> 说明：两边的工具结果都是纯 `text` 块（没有 `structuredContent`），这一点现状是对的，见 §4.4。

---

## 2. 设计原则（每条都对应一笔省下来的 token / 回合）

**P1 工具是常驻成本，能合就不开。** 每多一个工具，每轮多一段 schema。只保留「每次会话都可能用到且不能由另一个工具完成」的工具；会话内省类（info/history/inspect/capabilities）是一个族，合成一个 `session(what=…)`。

**P2 共享语义只写一次，放 `initialize.instructions`。** 服务器通用说法（"会话跨调用持久"、"失败后会话还在"）不该在 7 个工具描述里各抄一遍。`instructions` 是 MCP 2025-06-18 的规范字段（`InitializeResult.instructions`），客户端把它当系统提示的一部分，比塞进每个工具描述便宜得多。

**P3 工具描述是提示词，写给模型看。** 每条描述必须回答：这个工具做什么、**坑在哪**（能省掉一次白跑的调用）、成功/失败长什么样。Raku++ 的做法值得抄：它把 `exit()` 不会结束服务器、`$*IN` 被钉到 EOF、迭代 grammar 时必须传 `name` 三条坑写进描述/instructions —— 都是「不写就得靠模型试一次才知道」的东西。

**P4 输出即证据：不许有终端装饰、不许有重复、不许有默认值。**
- 不回 `Out[n]`、不回 ANSI、不回渲染副本；
- 空段不出（stderr 为空就不出现 `STDERR:`）；
- 默认值不发（`isError` 仅 true 时发）；
- 一份数据只发一次（不做 text + structuredContent 双份）；
- 不 pretty-print（`to-json(:pretty)` 的缩进和换行是纯浪费）。

**P5 错误分两级，且错误文本必须能直接改下一步。**
- **协议层**（客户端拼错帧 / 参数形状错 / 工具名不存在）→ JSON-RPC error `-32602`，这是规范要求，也让客户端不去重试；
- **执行层**（Raku 代码编译/运行失败、`!` 命令非 0 退出）→ 工具结果 `isError=true`，是正常返回路径；
- 文本要给**能定位的东西**：行号（本次提交代码内的行号，不是「第 N 格」）+ 原始消息。Rakuish 有现成的 `last-error-kind` / `last-error-loc`（见 §4.3），不要自己从字符串里猜。

**P6 永远有回应：一次调用一定有一个帧。** 卡死 = 客户端等超时 = 白烧 token + 会话冻结。参考 Raku++ 的看门狗：答一帧 isError 然后退出，让客户端重启一个干净进程（状态丢失要写在错误文本里）。

---

## 3. 目标工具面（终态规格）

### 3.1 两个工具

| 工具 | 语义 | 为什么保留 |
|---|---|---|
| `eval` | 一格输入 = 一个 REPL 格（Raku 源码 / `!` 外部命令），跨调用持久 | 核心能力；名称保持 `eval`（不改成 rakupp 的 `raku`——Rakuish 不只是 Raku 解释器，还有 `!` 与 DSL 命令；且改名没有任何 token 收益） |
| `session` | 只读会话内省，`what=info\|history\|inspect\|capabilities` | 把 4 个只读内省工具合成一个；`snapshot`（有写盘副作用）**移出 MCP 工具面**，CLI 照旧 |

**移除的独立工具与去向**

| 旧工具 | 去哪儿 |
|---|---|
| `info` | `session(what="info")` |
| `history` | `session(what="history")` |
| `inspect`（`name`） | `session(what="inspect", name=…)` |
| `capabilities` | `session(what="capabilities")`（改紧凑 JSON，不 pretty） |
| `repl`（渲染上一格） | **删除**。它回的是带终端装饰的渲染副本，`eval` 已经回过内容；MCP 是给 Agent 的，不是给终端回放的。内部方法可留（`t/120` 之外无消费者的话直接删） |
| `snapshot` | **删除**（写盘副作用，且 Agent 不需要；如 CLI 有等价命令照旧） |

不做兼容别名。会话开始时客户端才拉 `tools/list`（不持久化工具名），旧调用只出现在历史会话里；CHANGELOG 标「破坏性」。

### 3.2 `tools()` 最终文案（**逐字使用**，字符数已实测）

> 模板：`lib/Rakuish/MCP.rakumod` 的 `our sub tools(--> List)` 整个函数体替换为下面这组（Raku 写法，注意 `~` 拼接与 `=>` 对齐团队风格）。

```raku
our sub tools(--> List) is export {
    [
        {
            name        => 'eval',
            description => 'Evaluate one Rakuish cell. Raku code runs with REPL semantics; '
                ~ 'input starting with `!` runs an external command in argv form (`!ls -la`). '
                ~ 'Code may span multiple lines. State persists across calls: variables, subs, '
                ~ 'classes and cwd. No TTY and no .rakuishrc; prompt() fails. When the code '
                ~ 'prints nothing, its last value is shown as `=> value`. A failed cell returns '
                ~ 'isError=true with the message and the session survives.',
            inputSchema => {
                type       => 'object',
                properties => {
                    code => { type => 'string',
                        description => 'Raku code or a `!` command; may span multiple lines' },
                },
                required             => ['code'],
                additionalProperties => False,
            },
        },
        {
            name        => 'session',
            description => 'Read-only view of the session eval uses. '
                ~ 'what: info | history | inspect (needs name) | capabilities. '
                ~ 'capabilities is compact JSON; the rest is plain text.',
            annotations => { readOnlyHint => True },
            inputSchema => {
                type       => 'object',
                properties => {
                    what => {
                        type => 'string',
                        enum => ['info', 'history', 'inspect', 'capabilities'],
                        description => 'info: cwd, cell index, history/plugin counts. '
                            ~ 'history: inputs so far. inspect: kind, type and value of `name`. '
                            ~ 'capabilities: kernel capability matrix.',
                    },
                    name => { type => 'string',
                        description => 'name to inspect (variable, sub or type); required when what=inspect' },
                },
                required             => ['what'],
                additionalProperties => False,
            },
        },
    ];
}
```

**预算（实测，脚本 `tmp/measure-target.raku`；实施后把该脚本留在 `tools/` 或删掉都可，但数字要复核）**：

| 项 | 字符 |
|---|---|
| 整份 `tools/list` JSON | **1280**（英文，bytes=chars） |
| `eval` 描述 / schema | 419 / 174 |
| `session` 描述 / schema | 154 / 433 |

→ 粗估 **≈ 320–350 token**（英文 ~4 字符/token），对比现状 **≈ 1.6–2.4k token**，**每轮省 ~80%**。
若还想压：把 `what` 的 `description` 删掉（enum 已自解释），-3xx 字符；**不要**为此砍掉 `eval` 的坑位说明（P3）。
验收门（写进测试）：`to-json(Rakuish::MCP::tools().List, :!pretty).chars <= 1300`。

### 3.3 `initialize` 的 `instructions`（**逐字使用**）

单行字符串常量 `our constant INSTRUCTIONS = '…'`，在 `initialize` 的 result 里加 `instructions => INSTRUCTIONS`（MCP 2025-06-18 的 `InitializeResult` 标准字段，与 `protocolVersion` / `capabilities` / `serverInfo` 平级——**不是**顶层键，帧顶层仍然只许 `{jsonrpc, id, result}`，`t/120` 的 pydantic 坑禁止顶层外溢）。

```text
rakuish is a local Raku REPL and shell: every eval call is one REPL cell, and state
(variables, subs, classes, cwd) persists across calls. Input starting with `!` runs an
external command in argv form. Use session(what=...) for info, history, inspect, or the
capability matrix. A failed cell returns isError=true and the session survives; a
compile/runtime error names the line inside the code you submitted. There is no TTY and
no .rakuishrc.
```

约 430 字符（≈ 110 token）。**一次性**讲清四件事：它是 REPL、跨调用持久、`!`、session 的四个 what。工具描述里就不必重复这几句之外的话。

### 3.4 迁移对照（写给 CHANGELOG / README / MANUAL）

| 之前 | 之后 |
|---|---|
| `tools/call{name:"info"}` | `tools/call{name:"session", arguments:{what:"info"}}` |
| `tools/call{name:"history"}` | `… {what:"history"}` |
| `tools/call{name:"inspect", arguments:{name:"$x"}}` | `… {what:"inspect", name:"$x"}` |
| `tools/call{name:"capabilities"}` | `… {what:"capabilities"}` |
| `tools/call{name:"repl"}` / `{name:"snapshot"}` | 无（删除） |
| 未知工具 → `isError` | → JSON-RPC `-32602` |

---

## 4. 输出规格（逐条可验收）

### 4.1 `eval` 的文本装配（保留现状顺序，只改固定词）

现状（`MCP.rakumod:402-438`，**不要重排**，顺序有审查踩坑记录）：

1. `$r.out` 非空 → 用它（`chomp`），`$r.err` 非空则追加换行 + err；
2. 否则 `$r.err` 非空 → 用它；
3. 否则 `$r.value` 是 `WriteResult` → `wrote N bytes to <path>[ (backup: <path>)]`（已是英文，不动）；
4. 否则 `$r.op eq 'exec'` → 英文固定词：`(command finished, no output)` / `(command failed)`（替换现中文 `(命令完成，无输出)` / `(命令失败)`）；
5. 否则走 `Display::bundle-from($r).to-hash(:format<text>)`；空 → `(no output)`（替换现 `(无输出)`）。

**新增（抄 rakupp 的 `=> value` 约定，`McpServer.cpp:435-451`）**：当 `$r.out` 与 `$r.err` 都为空、`$r.value` 已定义且非 `Nil`、且 bundle 给不出文本时，回 `=> <gist>`。
⚠ 实施前先在 REPL 上核对 `bundle-from` 对 `7*7`（现状实测已经是 `49`，见 §8 表），**不要**把已经正常出值的形态改成 `=> 49`——只在 `bundle` 内容为空、`value.defined` 的分支补 `=> {gist}`（`gist` 用 `try { $r.value.gist } // (try { $r.value.raku } // '(unprintable value)')`，照抄 `McpServer.cpp:239`）。

同一调用还要保持现状的两件事：`$!session.log-line(...)` 照写（`repl` 工具没了，但 cells 记账与审计仍要）；`is-error = !$r.ok`。

### 4.2 `session` 四个 what 的输出

| what | 输出（纯文本，单块） |
|---|---|
| `info` | 单行：`cwd=<cwd> cells=<index> history=<n> plugins=<n>`（**去掉** `mcp-protocol=` 行——模型不需要） |
| `history` | 逐行 `N: <input>`（现状实现照搬，`MCP.rakumod:461-470`） |
| `inspect` | `$!kernel.inspect($name)` 的 `text`（现状照搬） |
| `capabilities` | `to-json(%h)` **紧凑**（去掉 `:pretty`，加 `:!pretty` 或直接省略参数）——这是本次唯一允许的「改一个词就省一截」 |

`name` 参数在 `what != inspect` 时**忽略**（不报错，省一次往返）。

### 4.3 失败文本：编译/运行错误要带「提交代码内的行号」

现状实测（`tmp/probe-mcp-out.jsonl`）：

```
id=5  eval "my $x = ;"   → text = "编译错误: Missing required term after infix（第 4 格）"
id=6  eval "die \"boom\"" → text = "运行错误: boom（第 5 格第 1 行）"
id=7  eval "!"           → text = "! 后面没有命令"
```

问题：「第 N 格」是**服务端会话历史编号**，模型看不到也对不上；它要的是「本次 code 里第几行」。

**规格**：`MCP.rakumod` 的 `!eval` 在文本产出后做一次规范化（放一个纯函数 `our sub mcp-error-text(Str $text --> Str)` 便于单测）：

| 原文形态 | 规范后 |
|---|---|
| 前缀 `编译错误: ` | `compile error: ` |
| 前缀 `运行错误: ` | `runtime error: ` |
| 后缀 `（第 <N> 格第 <M> 行）` | ` (line <M>)` |
| 后缀 `（第 <N> 格）` | ` (in this cell)`——无行号时不要瞎给行号 |
| 其余（含 `!` 命令的 message、`\n  · 提示：…`） | **原样保留**（提示是能省回合的，别砍） |

**数据来源（不要解析文本猜）**：`Rakuish::REPL::Session` 有 `last-error-kind` / `last-error-loc` 两个访问器（`Session.rakumod:359-362`），在 `!eval-raku` 的 CATCH 里写（`Session.rakumod:984-991`）；`loc` 由 `Rakuish::REPL::Parse.error-loc($ex, :prelude-lines, :cell)` 生成（`Parse.rakumod:33-50`，返回 `第 N 格第 M 行` / `第 N 格` / `''`）。

推荐实现路径（二选一，选前者）：
- **A（推荐）**：给 `Parse.error-loc` 加 `Bool :$no-cell = False`，为真时返回 `第 M 行`（只有行）或 `''`；同时给 Session 加 `last-error-line(--> Int)`（0=无）。MCP 的 `!eval` 直接用 `$!session.last-error-line` 拼 ` (line N)`，文本里那份 `（第 N 格…）` 用正则 `.subst` 去掉。**`error-loc` 默认行为不变**（会话错误显示 `short` 格式，别动 `t/` 里钉着「第 N 格第 M 行」的断言）。
- **B（保底）**：不去动 `Parse` / `Session`，只对 `$r.out` 做上面那张表的正则替换。行号从 `（第 \d+ 格第 (\d+) 行）` 里捕。

⚠ **现状事实（实测，`tmp/probe-mcp-out.jsonl`）**：编译错误的 `error-loc` 给的是 `第 4 格`（`rel <= 0`，没有行号，`Parse.rakumod:48`），运行错误才给 `第 5 格第 1 行`。所以编译错误规范后是 `compile error: … (in this cell)`（**无行号，不许编**），运行错误才是 `runtime error: … (line M)`。别为了给编译错误补行号去动 Rakudo 的诊断（超范围）。

验收样例（`t/120` 新增）：

```
eval "my $x = ;"                           → isError true, text /^compile error: /，含 "(in this cell)"，不含 "格"
eval "my $a = 1;\ndie \"boom\""（多行）    → isError true, text 以 "runtime error: boom" 开头，含 "(line 2)"
eval "die \"boom\""                        → isError true, text 含 "(line 1)"，不含 "第 .* 格"
eval "!"                                   → isError true, text 与现状一致（"! 后面没有命令"）
```

### 4.4 结果帧的形状（不变，写清免得被「优化」改坏）

- `tools/call` 结果 = `{ content:[{type:'text', text:…}], isError?:true }`；
- `isError` **只在 true 时出现**（照抄 `McpServer.cpp:137-147` 的理由：「规范默认 false，消息小一点上下文窗口舒服一点」）。`t/120` 里 `%r<result><isError>` 的断言要改成 `!(%r<result><isError>:exists)` 或 `.so` 语义；
- 单块 text，**不加** `structuredContent` / `outputSchema`（会双份发送同一份数据；2025-06-18 的 `structuredContent` 是可选，模型看 text 足够）；
- `content` 数组仍用 `@content.push(%content)` 组装（Rakudo 2026.11 的 `[ %(...) ]` 摊平坑，`ADR-0092 §3.3`）。

---

## 5. 协议层规格

**保留现状（都是踩出来的，别动）**：`MCP.rakumod:238-313`、`:485-533` 的行帧处理——
- `id` 键存在（含 `id:null`）→ 必须回帧；无 `id` 键 → 通知不回；`is-notification` 标记（`Call` 类）；
- 坏 JSON → `-32700`（`id:null` 帧）且服务器不死；合法 JSON 但非对象（数组/标量）→ `-32600`；缺 `method` → `-32600`；未知 method → `-32601`；
- 未 `initialize` 调 `tools/*` → `-32002`；`ping` → `result:{}`；`logging/setLevel` → 空结果（真实客户端会发）；
- 响应帧顶层恰 `{jsonrpc, id, result|error}`；`initialize` 的 `result` 内**不混** `jsonrpc`/`id`；
- 输出走 `$!proto-out.write(Blob)` + LF（Windows 绕开 CRLF，`MCP.rakumod:206-220`）；
- 协议句柄在 `BUILD` 抓死；`input-handler` 注入 die（`prompt()` 绝不读协议流，`MCP.rakumod:166-175`）；
- `protocolVersion` **保持固定 `2025-06-18`，不要抄 Raku++ 的回显**——规范（2025-06-18 §lifecycle）说的是「支持客户端请求的版本才回同一版，否则回一个自己支持的版本」。固定版本是合规且诚实的；Raku++ 回显只是因为它的实现只用了「所有版本都有的地板」。（这条会写进 ADR 的「不抄清单」。）

**本次要改的**：

| 位置 | 现在 | 改为 |
|---|---|---|
| `!run-tool` 的 `default`（`MCP.rakumod:369-371`） | `die X::Rakuish::MCP(:detail("未知工具: $name"))` → 变成 `isError` 工具错误 | 改由 `!handle` 的 `tools/call` 分支前置校验：未知 `name` → 回 **JSON-RPC error `-32602`**，message `unknown tool: <name> (this server has eval and session)` |
| `eval` 缺 `code` / 非字符串 / 空白（`:341-343`） | `isError` | **`-32602`**，message `eval requires a string argument \`code\`` |
| `session` 的 `what` 不在枚举 / 缺 `what` | — | **`-32602`**，message 列出四个合法值 |
| `session` 的 `what=inspect` 缺 `name` | — | **`-32602`**，message `session: what=inspect requires \`name\`` |
| `initialize` result | 无 `instructions` | 加 `instructions => INSTRUCTIONS`（§3.3） |

参数校验放在 `!handle` 的 `tools/call` 分支（抛出 `X::Rakuish::MCP`，由主循环的 `catch` 统一发 `error` 帧）——但**注意**现有主循环对 `X::Rakuish::MCP` 的处理路径（`:516-529`）是「发 error 帧」，可以直接复用；`!call-tool` 的 `try` 只包「执行」部分，不要把参数校验也包进去，否则出错又会退化成 `isError`。

错误码表（终态，写进 `ADR-0104`）：

| 情形 | 帧 |
|---|---|
| 坏 JSON | `-32700` + `id:null` |
| 非对象帧 / 缺 method | `-32600` |
| 未知 method | `-32601` |
| 未 initialize 调 tools/* | `-32002` |
| 未知工具 / 缺参 / 参数类型错 / 枚举外 what | **`-32602`**（新增） |
| 代码编译/运行失败、`!` 非 0 退 | 工具结果 `isError:true`（不是 JSON-RPC error） |
| 看门狗超时 | 工具结果 `isError:true` + 进程退出（§6） |

---

## 6. 看门狗（`--timeout`，新增）

**动机**：`eval` 里 `while 1 {}`、`sleep ∞`、`!` 跑一个不返回的命令，都会把单线程主循环钉死。现状文档写的是「要中断只能关连接」（`MCP.rakumod:28-31`）；对 Agent 来说客户端不会主动关——它等的是响应，等到自己超时。P6：一次调用必须有一帧。

**行为规格（照抄 Raku++ `McpServer.cpp:155-227` 的取舍，实现用 Raku）**：

- 命令：`rakuish mcp [--timeout=SECS]`，默认 **120**；`--timeout=0` = 关；非法值（负 / 非数字）→ stderr 一行 + 退出码 2（**stdout 一个字节都不能写**）。
- 只在 `tools/call` **执行段** armed：`eval` 和 `session` 都 arm（`session` 快，但 `inspect` 可能慢）。排队读帧、`initialize`、`ping` 不 arm。
- 到点：用**预先序列化好的** id 字符串 + 手写 JSON 行写出 `{"jsonrpc":"2.0","id":<id>,"result":{"content":[{"type":"text","text":"<下面这句>"}],"isError":true}}`，flush，然后退出进程。
  - 不要在这条路径上用 JSON::Fast 或 `Session`——主线程可能正卡在 EVAL 里持着锁/内存，看门狗线程只做「拼字符串 + write + flush」。
  - id 在 `arm` 时用 `to-json($id)` 一次性序列化成 Str 存起来（id 可能是 Str/Int）。
- 错误文本（一行，说清后果与恢复）：
  `evaluation ran longer than <N>s and the engine cannot be interrupted mid-evaluation, so this server exits now; the next call starts a fresh session (state is lost). Raise the limit with rakuish mcp --timeout=SECS (0 disables).`
- 退出码 **0**（对客户端是「正常断开」，它会按需重启；写非 0 某些客户端会当崩溃并弹日志）。
- 退出用 `exit 0`（Raku 里 `exit` 走 `END` 块；MCP 没有需要在这里跑的清理——`MCP.rakumod:538-541` 的 `serve()` 没有 END 块依赖。**实施后核对** `exit` 从非主线程调用在 Windows / Linux 都 OK，本机 probe 见下）。
- 主循环本来就有 `$!dead` 优雅退出与 `CATCH`（`:473-534`），看门狗是**兜底**，不替换它们。

**Raku 可行性已验证**（2026-12-28，本机 Rakudo 2026.11，脚本 `tmp/wd-probe.raku`）：
主线程 `loop { }` 死循环时，`start { sleep 2; $*OUT.write(...); $*OUT.flush; exit 0 }` 线程照常被调度，2 秒后写出帧并 `exit 0`，**实测 rc=0、耗时 2.78s**。
→ 说明 MoarVM 的 Raku 线程能在主线程卡死时调度；**⚠ 必须在 WSL Fedora（Rakudo 2026.12）复验一遍**（同一脚本 `raku tmp/wd-probe.raku`，期望 2 秒出帧 rc=0）。
若远端复验失败（线程被主线程大循环饿死），**退回方案**：不做看门狗，把 `--timeout` 解析保留但只会写 stderr 提示「不支持」，并把这行事实写进 ADR——**不要**为它引入 `Proc::Async` 子引擎架构（那是 1.48 之后的另一件事）。

**实现骨架**（放在 `Server` 内）：

```raku
has Int  $!timeout = 120;
has Str  $!wd-id   = '';
has atomicint $!wd-armed = 0;

submethod BUILD(:$session = Nil, :$audit = Nil, :$timeout = 120) { ...; $!timeout = $timeout; self!start-watchdog; }

method !start-watchdog(--> Nil) {
    return unless $!timeout > 0;
    start {
        loop {
            sleep 0.25;
            next unless $!wd-armed && $!wd-id.chars;
            # 简化：记下 armed 的时间点，超过 timeout 就发帧退出（别用锁，`sleep` 轮询足够）
        }
    };
}
```

（实现者自行把「轮询 + 计时」写正确：`arm` 记 `now`，线程每 0.25s 看 `now - arm-t0 >= $!timeout`；注意 `:$timeout` 传参、`BUILD` 签名别破现有调用方 `Server.new` 的默认值。）

---

## 7. 代码改动清单（文件 → 具体位置）

| 文件 | 改什么 |
|---|---|
| `lib/Rakuish/MCP.rakumod` | ① `tools()` 整段替换（§3.2）；② 新常量 `INSTRUCTIONS`；③ `initialize` 分支加 `instructions`（`:250-267`）；④ `tools/call` 分支前置参数校验 → `-32602`（`:289-295` 前）；⑤ `!run-tool` 收窄到 `eval` / `session`，删 `repl`/`info`/`history`/`inspect`/`capabilities`/`snapshot` 分支（`:338-389`）；⑥ `!send` / `!run-tool` 的 `isError` 只在 true 写（`:384-388`）；⑦ `!eval` 固定词英文化 + `=> gist` 兜底（§4.1）+ `mcp-error-text`（§4.3）；⑧ `capabilities` → 紧凑 JSON；⑨ `info` 单行（§4.2）；⑩ 看门狗 + `serve(:$timeout)`（§6）；⑪ `SERVER-VERSION` 1.49.0 |
| `lib/Rakuish/Entry.rakumod` | `:37-40` 的 `mcp` 分流：把 `@args.skip(1)` 传给 `Rakuish::MCP::serve(...)`，让它解析 `--timeout[=N]`；未知参数 stderr + 返回 2 |
| `lib/Rakuish/CLI.rakumod` | `:489-495` 的 `when 'mcp'` 同上（进程内调用路径），版本常量 1.49.0 |
| `lib/Rakuish/Kernel/Notebook.rakumod` | 仅版本常量 |
| `bin/rakuish` | 版本常量 `$v = '1.49.0'` |
| `t/120-mcp.t` | 见 §8 改动矩阵 |
| `tools/session-driver.raku` | `driver-mcp()`：`tools/list 含 eval 等 7 个工具` 那条 check（`:205-207` 附近）改 2 个工具断言；新增 `-32602`、无 isError 键、instructions、protocolVersion 三条 check |
| `t/133-driver-mcp.t` | 若有对 7 工具或 `isError` 键的硬断言同步改（先读再改） |
| `tmp-smoke/mcp-client.py` | 官方 Python 客户端冒烟：把 `info/history/inspect` 调用改 `session(what=…)`；去掉 `repl/snapshot` |
| 文档 | `docs/ADR-0104-mcp-ai-tool-surface.md`（新）+ `docs/ADR-INDEX.md`（条目 103→104、版本行）；`docs/MANUAL.md:76` 那一行补 `--timeout` 与 2 工具口径；`docs/SESSION-DRIVER-CONTRACT.md` §1（:78 起）的「工具面」「无超时」两段要改（`:128` 明确写着「无超时/无 notifications/cancelled」）；`README.md:120-131`；`HANDOFF.md`；`SPEC.md`；`CHANGELOG.md` 顶部新段 `## 1.49.0 — 2026-12-28`（写「破坏性」）。⚠ 版本常量文件 grep `1\.48\.1` 共 12 个（`CLI` `Entry` `Kernel/Notebook` `MCP` `bin/rakuish` `META6.json` `README.md` `SPEC.md` `HANDOFF.md` `docs/ADR-INDEX.md` `docs/DATUM-D6-SMOKE.md` `docs/MANUAL.md` `docs/SESSION-DRIVER-CONTRACT.md`），**排除 `CHANGELOG.md`** 的历史段和 `lib/.precomp` |

**不动的**：审计（`origin=x-mcp` 保留）、`Kernel.execute` 单入口（V-182）、`Session.log-line` 记账、`!` 命令语义、`prompt()` die、`input-handler`、Windows LF 写出、`require-init`。

---

## 8. 测试与验收

### 8.1 本次实测基线（用 `tmp/probe-mcp-frames.jsonl` 喂 `raku -Ilib bin/rakuish mcp` 得到，实施后应保持/按表变化）

| 请求 | 现状返回（`text`） | 实施后期望 |
|---|---|---|
| `eval "say 1"` | `1` | `1`（不变） |
| `eval "7*7"` | `49` | `49`（不变） |
| `eval "my $a = 2;\nsub double($n) { $n * 2 }\ndouble($a)"`（多行） | `4` | `4`（多行代码可用，别弄坏） |
| `eval "my $x = ;"` | `编译错误: Missing required term after infix（第 4 格）` | `compile error: Missing required term after infix (in this cell)` |
| `eval "die \"boom\""` | `运行错误: boom（第 5 格第 1 行）` | `runtime error: boom (line 1)` |
| `eval "my $a = 1;\ndie \"boom\""` | `运行错误: boom（第 1 格第 2 行）`（实测） | `runtime error: boom (line 2)` |
| `eval "!"` | `! 后面没有命令` | 同（`isError:true`） |
| `eval "ls"` | 无 ANSI 的列表文本 | 同 |
| `tools/call{name:"bogus"}` | `isError:true` `工具 bogus 失败: 未知工具: bogus` | **JSON-RPC error `-32602`** |
| `inspect $a` | `$a : Int\n  = 2` | `session what=inspect name=$a` → 同文本 |
| `info` | `cwd=…\nindex=4\nhistory=7\nplugins=0\nmcp-protocol=2025-06-18` | `cwd=… cells=4 history=7 plugins=0`（单行，去 mcp-protocol） |
| `history` | `1: say 1\n2: 7*7…` | 同 |
| `repl` | 渲染文本 | **不存在**（`-32602 unknown tool`） |
| `initialize` | `{protocolVersion, capabilities, serverInfo}` | 多一个 `instructions` 键；`protocolVersion` 仍 `2025-06-18` |

### 8.2 必须新增的断言（`t/120-mcp.t`，纯函数 + 真进程两段，参照现有风格）

1. `tools()` 恰 2 个：`eval`、`session`；且 `tools/list` JSON `chars <= 1300`；
2. `session` 的 `inputSchema<properties><what><enum>` 恰四个值；
3. `initialize` 结果含 `instructions` 且 `chars > 200`；顶层仍只有 3 键（保留现有 pydantic 形状断言）；
4. `tools/call{name:"bogus"}` → `error.code == -32602`（不是 `isError`）；
5. `eval` 缺 `code` / `code:""` / `code:123` → `-32602`；
6. `session{what:"bogus"}` → `-32602`；`session{what:"inspect"}` 无 `name` → `-32602`；
7. `session{what:"info"}` 文本单行且不含 `mcp-protocol`；
8. `session{what:"capabilities"}` 文本 `!~~ /\n  /`（无缩进，`from-json` 能 parse）；
9. 成功结果帧 `result` **不含** `isError` 键（`%r<result><isError>:exists == False`）；失败帧 `isError == True`；
10. `eval "my $x = ;"` 文本以 `compile error:` 开头、含 `(in this cell)`、不含 `格`；`eval "my $a = 1;\ndie \"boom\""` 含 `(line 2)`（两行代码提交，验证行号是提交内的行）；
11. 看门狗：以 `--timeout=2` 启动 `rakuish mcp`，`initialize` 后发 `eval "sleep 60"` → 2–8s 内收到那一帧 `isError:true` 文本含 `fresh session`，随后进程退出码 0（用 `t/120` 现有的 `run-server` 或 `t/133` 的 pty 无关的 `spawn-lines` 方式；**别用 30s 固定超时**，用驱动里已有的 `BOOT` 风格等待）；
12. `--timeout=0` 下同样调用不应在 5s 内回帧（可省，或只断言参数被接受）。

### 8.3 回归

- `raku -Ilib t/120-mcp.t`
- `raku -Ilib t/133-driver-mcp.t`（改完后跑，注意该文件有 900s 总预算与冷 `.precomp` 假失败坑，见 skill）
- `raku -Ilib tools/session-driver.raku mcp` 看 `checks[]` 汇总
- `raku -Ilib t/51-meta-provides.t`（版本同步守护）
- `raku -Ilib t/23 t/25 t/57 t/63 t/89 t/91 t/92 t/127 t/134`（Doc/DSL 补全守护，`tools()` 改动不应波及，跑一遍便宜）
- `python tmp-smoke/mcp-client.py`（若本机有 `mcp` 包；没有就跳过并在提交说明里写）

---

## 9. 版本 / 提交 / 推送

- 版本 **1.49.0**（新功能 + 破坏性变更；仓库历史上 1.x 内做破坏性变更先例 = 1.48.0 的 `==>` 改写，故不上 2.0）。
- 提交拆两条更好审：① `feat(mcp): 工具面收敛为 eval+session，英文短描述与 instructions（1.49.0）`；② `feat(mcp): --timeout 看门狗，超时回 isError 后退出（1.49.0）`。或者一条也行，但 **CHANGELOG 顶部必须同时写清两件事 + 「破坏性：7→2 工具」**。
- 双推：`git push origin main` 后 `git push github main`（仓库名大写 `Rakuish`；github 抖动按 skill 重试 3 次，别把 `ls-remote` FAIL 当推送失败）。
- 提交前 `raku -Ilib t/51-meta-provides.t` 必绿。

---

## 10. 明确不做（防过度设计）

- **不做** `--sandbox`（ADR-0019 / ADR-0092 §1 口径不动：本地全权 shell；要降权是另一条 ADR）；
- **不做** `structuredContent` / `outputSchema`（双份数据 = 双份 token）；
- **不做** `notifications/cancelled` 消费（引擎不支持中断，看门狗已覆盖后果）；
- **不做** `resources` / `prompts` / `sampling` / `listChanged`；
- **不改** `Kernel` / `Session` / 引擎协议，只改 MCP 模块 + 校验 + 看门狗；
- **不抄** Raku++ 的 `protocolVersion` 回显、method 缺失静默丢弃、非对象 JSON 报 `-32700`、单行 64KB `LineReader`（Rakuish 用 `$*IN.get` 行读，本来就没行长度上限）——四处的理由见 §5 与 §11。

---

## 11. Raku++ 参考位置表（`src/McpServer.cpp` @ `0b690fa`，需要对照时看这里）

| 它做的事 | 行号 | 抄不抄 |
|---|---|---|
| `toolText()`：单 text 块，`isError` 仅 true 时写 | 135-147 | **抄** |
| 看门狗：`arm/disarm` + 到点手写 JSON + `_Exit(0)` + 错误文本 | 155-227 | **抄取舍**（Raku 版见 §6） |
| 解析器 `rk_set_input("")` 把 Raku 的 stdin 钉到 EOF | 286 | 对应 Rakuish：`input-handler` die（已有，不新增） |
| `runEval`：先输出流、无输出才 `=> gist`、失败 isError | 420-453 | **抄**（§4.1） |
| `raku-parse`：match 树 / `{matched:false, diagnosis}` | 455-518 | 不抄（Rakuish 没有 grammar shim；是另一个工具的形态） |
| `toolsList()`：2 工具、英文、描述含坑位 | 524-598 | **抄形态**（§3.2） |
| `initialize`：`instructions` + 回显 protocolVersion | 600-627 | 抄 `instructions`；**不抄**回显 |
| 读帧 `LineReader` 直接 `read(0)` | 79-105 | 不抄（Raku 的 `$*IN.get` 够用） |
| `writeLine` 用 `fwrite` + `\n`（未见 `_setmode`，Windows 可能是 CRLF） | 107-114 | 不抄（Rakuish 的 `write(Blob)` + LF 已修，`MCP.rakumod:206-220`） |
| 非对象 JSON → `-32700`、缺 method 静默 `continue` | 645-652 | 不抄（应为 `-32600`，Rakuish 已对） |
| 未知工具/缺参 → `-32602` | 673-706 | **抄**（§5） |

冒烟参考：`tools/mcp-smoke.raku`（201 行，钉握手、两工具、持久、错误码、看门狗）。

> 附：验证看门狗写法用的两个 probe 脚本放在 `tmp/`（`tmp/wd-probe.raku`、`tmp/measure-tools.raku`、`tmp/measure-target.raku`、`tmp/probe-mcp-frames.jsonl`、`tmp/probe-mcp-out.jsonl`），**都是临时物**，实施完成后删掉或挪进 `tools/` 自定，别进 `MANIFEST`。
