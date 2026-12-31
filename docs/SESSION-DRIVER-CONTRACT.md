# SESSION-DRIVER-CONTRACT —— 最小可脚本化会话驱动契约（1.38.1 / R1，Datum D6 输入）

状态：**已固化（1.38.1）**。本文只描述 **当前实现已经成立** 的线协议与启动行为，
不改任何既有 CLI 语义；每条断言都由可运行 fixture 钉住：

- 参考驱动：`tools/session-driver.raku <mcp|notebook|pty|backend>`
  （stdout 只输出一行 JSON 汇总 `{mode, ok, checks:[{name, ok, got}], ...}`；
  全部检查通过 exit 0，否则 exit 1；临时目录在 `$*TMPDIR` 下并自清理）。
- 契约验收：`t/133-driver-mcp.t t/133-driver-notebook.t t/133-driver-pty.t t/133-driver-backend.t`（四模式端到端 + R2 边界）。
- 后端租约专项：`t/132-backend-lease.t`（TTL / max_sticky / release / busy 边界）。

读者：Datum（D6 会话驱动）、AI-Integration、以及以后改这四条路径的人。
**改实现前先改本文与 fixture**：证伪契约要么是 bug、要么是有意的契约升级。

范围与优先级（给驱动方的选型建议）：

| 驱动方式 | 适用 | 稳定性 |
|---|---|---|
| `rakuish mcp`（JSON-RPC 行帧） | 脚本/Agent 求值、跨调用持久会话 | 最推荐；协议最稳 |
| `rakuish-notebook`（stdin/JSON 行） | 需要格号、提示补全、结构化 display、`prompt()` 往返 | 推荐 |
| `Rakuish::Eval::Client` 后端序列 | 多个会话复用常驻引擎池（租约/粘性） | 进阶；需处理回退与租约 |
| PTY 交互 `rakuish` | 只有「必须真终端」的交互能力（如 `! --tty`）才用 | 最后选择；行编辑器流需剥 ANSI |

---

## 0. 共同约定

### 0.1 启动命令

源码树内（cwd = 仓库根）：

```sh
raku -Ilib bin/rakuish mcp                  # MCP stdio
raku -Ilib bin/rakuish-notebook             # notebook 行协议
raku -Ilib bin/rakuish                      # PTY 交互
raku -Ilib bin/rakuish backend serve ...    # 后端 daemon（通常由客户端自动拉起）
```

安装后对应 `rakuish mcp` / `rakuish-notebook` / `rakuish` / `rakuish backend ...`。

### 0.2 帧（Frame）

- 四条非 PTY 路径都是 **一行一个 UTF-8 JSON 对象，行尾 LF (`\n`)，对象内不得换行**。
  读方按行切分再 `from-json`；写方不要带 BOM、不要多行 pretty、不要在帧间夹别的字节。
  （`JSON::Fast` 的 `to-json` 默认带缩进 —— 必须 `to-json($x, :!pretty)`。）
- MCP 在 Windows 上专门绕过 `say/print` 的行转换，用 `write(Blob)` 发 LF；读方对
  CRLF 容忍（`get` 去行尾），但契约按 LF 写。
- 「请求/响应」字段名大小写、嵌套层次严格按各节表格；**帧顶层不多不少**。

### 0.3 环境隔离（所有驱动共用的推荐配方）

脚本驱动一律隔离用户 HOME / 配置 / 审计，避免污染本机并保证可复现：

```sh
HOME=<tmpdir>            USERPROFILE=<tmpdir>     # Windows 两者都要设
RAKUISH_NO_RC=1          # 不加载 .rakuishrc
RAKUISH_NO_SNAPSHOT=1    # 不读写快照
RAKUISH_NO_AUDIT=1       # 或 RAKUISH_AUDIT=<tmpdir>/audit.jsonl
RAKUISH_CONFIG=<tmpdir>/config.json               # 仅 PTY 需要（是文件路径，不是目录）
NO_COLOR=1
# 并清掉可能继承的 RAKUISH_BACKEND* / RAKUISH_BACKEND_SESSION / RAKUISH_BACKEND_RUNTIME
```

> 平台坑（Rakudo 2026.11 / Windows 实测）：`Proc::Async.new(:env(%hash))` 不会把自定义
> 键带进子进程（子进程读到 `UNSET`）。要么用 `run(..., :env(%env))`（测试常用），要么在
> 驱动进程里改 `%*ENV` 再让 `Proc::Async` 继承（`tools/session-driver.raku` 的做法）。
> `Proc::Async` 的 stdout/stderr tap 在 Windows 上可能直接给 `Str` 而不是 `Blob`，解码前
> 先判断。

### 0.4 超时与退出

- 非 PTY 路径：EOF（关 stdin）是正常结束信号，退出码 0；坏帧不杀进程（见各节）。
- 建议客户端超时：普通请求 30 s；首格（冷启动引擎）≥ 25 s；后端启动/lease ≥ 30 s。
- 非 PTY 路径没有取消协议：阻塞求值会卡住服务端，只能杀进程（见 §1.6）。

---

## 1. `rakuish mcp` —— JSON-RPC 行帧（MCP 2025-06-18 stdio）

实现：`lib/Rakuish/MCP.rakumod`（`Server` / `serve`）。既有测试：`t/120-mcp.t`。

### 1.1 传输

- 启动：`rakuish mcp`。**stdin 只读请求帧，stdout 只写响应帧**；stderr 是诊断日志
  （客户端可忽略/收集，不参与协议）。无 banner、无 ready 帧。
- 空行忽略（`next unless $line.trim.chars`）。
- 读到 EOF 返回退出码 **0**；stdout 对端先关导致写失败 → 也优雅返回 0。
- 单线程顺序处理：上一条请求（含 `tools/call eval`）处理完才会读下一行；**没有并发/乱序**。

### 1.2 帧形状

请求：`{"jsonrpc":"2.0","method":"<name>","params":{...},"id":<int|str|null>}`

- **有没有 `id` 键**决定它是请求还是通知：
  - 无 `id` 键 = 通知 → 不回任何帧（即使处理出错，也只写 stderr）。
  - 有 `id` 键（值可以是 `null`）= 请求 → **必须**回一帧，`id` 原样回显（含 `null`）。
- 响应顶层**恰好**三键：`{"jsonrpc":"2.0","id":<same>,"result":{...}}` 或
  `{"jsonrpc":"2.0","id":<same>,"error":{"code":<int>,"message":"...","data"?}}`。
  多余顶层字段会让官方 MCP 客户端校验失败（实测）。
- 不支持 JSON 批量数组帧。

### 1.3 方法表

| 方法 | 初始化后要求 | result | 说明 |
|---|---|---|---|
| `initialize` | — | `{protocolVersion:"2025-06-18", instructions:"…", capabilities:{tools:{listChanged:false}}, serverInfo:{name:"rakuish",version:"1.49.2"}}` | 设置已初始化；重复调用仍成功 |
| `notifications/initialized` | — | 无响应 | 通知（即使带 id 也不回帧） |
| `ping` | — | `{}` | `result` 必须是对象不是 `null` |
| `logging/setLevel` | — | `{}` | 未宣告 logging 能力也接受 |
| `tools/list` | 是 | `{tools:[{name,description,inputSchema},...]}` | 2 个工具（见 §1.4） |
| `tools/call` | 是 | `{content:[{type:"text",text:"..."}], isError?:true}` | 工具级失败走 `isError:true`（**仅失败时出现**），不是 JSON-RPC error |

错误码：`-32700` 非 JSON（`id:null`，继续服务）、`-32600` 非对象帧 / 缺 `method`、
`-32601` 未知方法、`-32002` 初始化前调 `tools/list` / `tools/call`、`-32602` 未知工具 /
缺参 / 枚举外 `what`（1.49.0 新增）、`-32603` 内部异常。
错误对象一律 `{code, message, data?}`。

### 1.4 工具（2 个，1.49.0 / ADR-0104 收敛）

`eval`（`code` 必填，单行 Raku 或 `!` 外部命令；`! --tty` 会失败）、`session`
（只读内省，`what = info | history | inspect | capabilities`；`inspect` 需要 `name`）。
`inputSchema` 是 JSON Schema 子集：`type/properties/required/additionalProperties`。

**`eval` 的 `text` 是值/命令输出本身，不带 `Out[n] = ` 标签**（例：`eval("my $drv = 40")`
→ text `"40"`，再 `eval("$drv + 2")` → `"42"`）；无输出时回 `=> <gist>` 纯值兜底。
跨调用状态（变量、声明、`cd` 后的 cwd）持久。错误文本规范化：`compile error:` /
`runtime error: (line N)`，行号是**提交代码内的行**（不是服务端「第 N 格」）。

边界：不加载 `.rakuishrc`；没有 stdin —— `prompt()` 直接抛错变成 `isError:true`
（文本含 `MCP 模式没有 stdin`），绝不会去读协议管道；1.49.0 起 `rakuish mcp
--timeout=SECS` 看门狗（默认 120s，0 = 关）：`while 1 {}` 等长求值到点时回一帧
`isError:true`（文本含 `fresh session`）然后进程退出（rc=0），客户端下次调用
自动重启干净进程；无 `notifications/cancelled`。

### 1.5 最小驱动序列（可直接照抄）

```text
→ {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"d6","version":"1"}}}
← {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"rakuish","version":"1.49.2"},"capabilities":{"tools":{"listChanged":false}}}}
→ {"jsonrpc":"2.0","method":"notifications/initialized"}            （通知：无回帧）
→ {"jsonrpc":"2.0","id":2,"method":"ping"}
← {"jsonrpc":"2.0","id":2,"result":{}}
→ {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"eval","arguments":{"code":"my $drv = 40"}}}
← {"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"40"}],"isError":false}}
→ {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"eval","arguments":{"code":"$drv + 2"}}}
← {"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"42"}],"isError":false}}
→ {not json
← {"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error（不是合法 JSON）"}}
→ {"jsonrpc":"2.0","id":5,"method":"ping"}
← {"jsonrpc":"2.0","id":5,"result":{}}                              （坏帧后继续服务）
（关闭 stdin → 进程退出 0）
```

驱动实现要点：每条请求发一行后**按顺序读一行响应**（没有乱序/通知混流）；校验
`id` 相同；把 `result.content[*].text` 拼接即工具输出；`isError` 当正常返回处理。

---

## 2. `rakuish-notebook` —— stdin/JSON 行协议

实现：`lib/Rakuish/Kernel/Notebook.rakumod`（`serve` / `Frontend` / `Kernel`）。
既有测试：`t/65-notebook-frontend.t`。设计：`docs/ADR-0037-notebook-frontend.md`。

### 2.1 启动与首帧

启动 `rakuish-notebook`（源码树 `raku -Ilib bin/rakuish-notebook`）后，**第一帧必定是**：

```json
{"event":"ready","language":"raku","pid":1234,"engine_pid":5678,
 "cwd":"C:\\...","version":"1.49.2","startup_out":"","startup_err":""}
```

`engine_pid` 是本机引擎子进程 pid（后端模式下为租约 worker 的 pid）；`startup_*` 是启动
hook/rc 的输出（隔离配方下为空）。若设置 `RAKUISH_BACKEND`，notebook 自动走
`Rakuish::Backend::client-args()`（见 §4），否则起本地引擎子进程。

### 2.2 请求/响应

- 请求：`{"op":"<name>", "id":<str|int>?, ...}`。响应：`{"op":"<name>", "ok":true|false, ...}`。
  请求带 `id` 时响应用 `id` 原样回显（前端靠它认领）。
- 空行跳过。非 JSON 或非对象（如 `oops`、`[1]`）→
  `{"op":"","ok":false,"error":"请求不是 JSON 对象"}`，进程继续服务。
- 未知 op → `{"op":"<原样>","id"?,"ok":false,"error":"未知 op: <name>（支持 kernel_info / execute / complete / is_complete / inspect / history_request / interrupt_request / input_request / input_reply / shutdown）"}`。
- 调用 `execute` 时，**回复前后有主动推送帧**（也带 `op:"execute"` 和 `id`）：
  区分回复与推送看 `event` 键（回复没有 `event`）。

| op | 请求字段 | 主要响应字段 |
|---|---|---|
| `kernel_info` | — | `ok:true, language_info:{name:"raku",version:"6.d",mimetype:"text/plain",file_extension:".raku"}, implementation:"rakuish", implementation_version:"1.49.2", protocol_version:"5.3", banner, help_links:[]` |
| `execute` | `code` | `ok, code:0, out, err, display:{content,format,mime:{text/plain,text/html,application/json?},formats:[...],meta:{ok,op:"eval",kind,source,code}}, streamed, cwd, execution_count`；错误时 `ok:false, code!=0, ename, evalue, traceback:[...]`，`display.content` 是错误文本 |
| `complete` | `code, cursor_pos` | `ok:true, matches:[...], cursor_start, cursor_end` |
| `is_complete` | `code` | `ok:true, status:"complete"\|"incomplete", indent` |
| `inspect` | `name` | `ok:true, found:<bool>, text` |
| `history_request` | `hist_access_type:"tail"\|"range"`, `n` / `start`,`stop` | `ok:true, history:[[input, null], ...]`（第二项如实给 null） |
| `interrupt_request` | — | `ok:true, interrupted:false, note:"格与格之间没有正在执行的求值"`（单线程，无法打断正在跑的 EVAL） |
| `input_request` | — | `ok:false, error:"input_request 是内核→前端的请求；客户端请发 input_reply"` |
| `input_reply` | `value` | 有等待中的 `prompt()`：`{op:"input_reply",ok:true}`（立即回，见 §2.4）；无等待：`ok:false, error:"没有待处理的输入请求（notebook 内核暂不支持 stdin）"` |
| `shutdown` | — | `{op:"shutdown", ok:true, id?}`，随后协议循环退出 |

### 2.3 `execute` 帧序（必须按序消费）

```text
→ {"op":"execute","id":"e1","code":"my $nb = 5; $nb * 2"}
← {"op":"execute","event":"busy","id":"e1"}
← {"op":"execute","event":"execute_input","code":"my $nb = 5; $nb * 2","execution_count":1,"id":"e1"}
← {"op":"execute","ok":true,"code":0,"out":"","err":"","streamed":false,"cwd":"...",
   "execution_count":1,
   "display":{"content":"10","format":"text",
              "mime":{"text/plain":"10","text/html":"<pre ...>10</pre>","application/json":"[10]"},
              "formats":["text","html","json"],
              "meta":{"ok":true,"op":"eval","kind":"scalar","code":0,"source":"value"}},
   "id":"e1"}
← {"op":"execute","event":"idle","ms":1075,"id":"e1"}
```

- 顺序恒为 `busy → execute_input → execute 回复 → [display_data ...] → idle`。
  `busy`/`execute_input`/`idle` 不是必须等请求才发的响应之外的噪音，而是这一格的组成。
- 格里调用 `display(...)` 时，回复**之后**、`idle` **之前**逐条发
  `{"op":"execute","event":"display_data","id"?,"data":{<mime>...},"metadata":{...}}`；
  `execute` 回复的 `display` 仍保留（旧前端只认单帧回复）。
- `execution_count` 会话内递增（第一格 1）；`execute_input` 广播的是 +1 之后的值。
- 运行错误仍然回 `idle`：回复 `ok:false, code:1, err:"运行错误: ...", ename:"X::AdHoc", evalue, traceback:[...]`，接着 `event:idle`。

### 2.4 `prompt()` 往返（stdin 通道）

执行中（`busy` 之后、回复之前）引擎遇到 `prompt("name? ")` 会推：

```json
{"event":"input_request","prompt":"name? ","password":false}
```

客户端**在任何时刻**（不必等当前请求结束）向 stdin 写：

```json
{"op":"input_reply","value":"Datum"}
```

服务端读线程会立刻回 `{"op":"input_reply","ok":true}`，并把值交给 `prompt()`，
随后该格继续并正常给出 `execute` 回复与 `idle`。一格内可多次 `prompt()`（每次一条
`input_request` / 一条 `input_reply`）。**不答就会一直阻塞**（没有超时）。

### 2.5 结束边界

- `shutdown` 只回一帧并退出协议循环；`ops` 读线程仍阻塞在 stdin 上（非守护线程），
  所以**客户端还必须关 stdin（EOF）进程才会以 0 退出**（`t/65` 同一做法，驱动里
  `close-stdin` 后再等退出）。直接关 stdin（不发 shutdown）也会以 0 退出。
- 空闲期引擎死亡会推 `{"event":"engine","kind":"dead","alive":false,"reason":"..."}`
  （执行中死亡由该格 traceback 体现，不重复推）。

### 2.6 最小驱动序列

```text
（起进程）→ 读 ready 帧
→ {"op":"kernel_info","id":"k1"}      → 读 {op:"kernel_info", ok:true, id:"k1", ...}
→ {"op":"execute","id":"e1","code":"my $nb = 5; $nb * 2"}
   读 4 帧：busy / execute_input / execute 回复（display.content == "10"）/ idle
→ {"op":"execute","id":"e2","code":"$nb + 1"}
   同 4 帧；execute 回复 execution_count == 2、display.content == "6"
→ {"op":"execute","id":"e3","code":"my $ans = prompt(\"name? \"); $ans ~ \"!\""}
   读到 input_request（prompt == "name? "）→ 发 {"op":"input_reply","value":"Datum"}
   读 {op:"input_reply",ok:true} → execute 回复 display.content == "Datum!" → idle
→ {"op":"execute","id":"e4","code":"die \"boom\""}
   读到回复 ok:false、err/traceback 非空 → idle
→ {"op":"shutdown","id":"s1"}         → 读 {op:"shutdown", ok:true, id:"s1"}
→ 关闭 stdin → 等进程退出码 0
```

驱动实现要点：按行泵读并**按 `id`/帧类型分派**；不要假设一次 `read_line` 就是一整格；
遇到 `input_request` 立即回写 `input_reply`（不要等 `idle`）；看到 `idle` 才算这一格结束。

---

## 3. PTY 启动 / 首格（交互式 `rakuish`）

实现：`lib/Rakuish/CLI.rakumod`（交互主循环、乐观 prompt；1.58.0 起引擎侧预热改为 ready 后分片异步，不改变驱动契约）、`lib/Rakuish/REPL/Chrome.rakumod`
（banner / prompt）、行编辑器。相关：`docs/ADR-0068-startup-budget.md`、`tools/tty-check.py`。

只有需要**真终端**语义（行编辑、分页、`! --tty`）才走 PTY；纯求值请用 §1/§2。
没有 TTY 的管道模式（`rakuish < file`）不打印 banner/prompt（SPEC V-116），不是本契约的形态。

### 3.1 启动与确定性配置

```sh
# 隔离 HOME + 配置后，在 PTY 里跑：
raku -Ilib bin/rakuish        # cwd = 仓库根；PTY 必须开（Windows 用 ConPTY/Proc::Async :pty）
```

`$RAKUISH_CONFIG` 指向**配置文件**（不是目录），内容（驱动用）：

```json
{"color":"off","prompt-style":"plain","banner":"off","clock":"off","git":"off","timing":"off","hints":"off"}
```

（配置键：`color auto|on|off`、`prompt-style full|compact|plain`、`banner`、`clock`、`git`、
`timing`、`hints` 均为 `on|off`。）再配合 §0.3 的 `NO_COLOR=1` / `RAKUISH_NO_RC=1` /
`RAKUISH_NO_SNAPSHOT=1` / `RAKUISH_NO_AUDIT=1` 与隔离 `HOME`（历史/快照不落用户目录）。

此配置下：

- banner 关闭（输出中无 ASCII art / `Rakuish v...` 横幅）；
- 提示符为纯文本：`<shorten-path(cwd)>  > `（plain 样式、无颜色、无时间/git/耗时）；
  首格之后带格号：`<shorten-path(cwd)>  [1]  > `；续行提示符：`  ··· `。
  `shorten-path` 把 home 下路径缩成 `~/...` 或 `.../` 形式，**驱动不要匹配具体路径**，
  只匹配结尾的 `>`。
- PTY 把 stdout/stderr 合并到同一流（Windows 上 `Proc::Async` 的 `:pty` 不能同时 `:e`）。

### 3.2 就绪判据（不要用固定 sleep）

1. 读 PTY 输出，**先剥 ANSI**（行编辑器即使 `color off` 也会发 CSI 光标移动/擦除；
   提示符会被逐字重画，例如 `>` → `> 1` → `> 1+1` 带 `\b`/擦除序列）。
2. 就绪 = 剥离后的缓冲以 prompt 结尾：匹配 `/ '  >' \s* $/`。
   **不要要求 `> ` 带尾随空格**：行编辑器会擦掉尾随空格再做光标定位，剥离后实际
   可能是 `...  >` 或 `...  > `（两种都合法）。
3. 乐观 prompt：提示符在引擎 ready 之前就可能出现（首格里才会 `finalize-engine`
   等引擎）。因此**出现提示符 ≠ 引擎已就绪**；发第一条输入是允许的，但**首格超时要放宽**。
   1.58.0 起引擎的模块预热改为 ready 之后分片异步（请求优先），仍不改变本判据。
4. 超时建议：提示符 30 s；首格判据（见 §3.3）≥ 25 s。实测 Windows 冷启动
   （含引擎子进程）首格 0.35 s–3.5 s，波动主要来自磁盘/并发；不用把 25 s 写死为等待时长，
   用「轮询直到模式出现或超时」。
5. **等正则，不要等秒数；超时要带诊断**（1.48.1）：判据一律是「屏幕文本命中正则即放行」，
   等待失败时断言里不能只写 `TIMEOUT` —— 要带「等了多久 + 当时屏幕末尾」，因为 raku-pm
   前台只印第一条断言（没有这行等于没写）。参考实现 `tools/session-driver.raku` 的 `$wait-for`
   有两个 scope，对应 VHS 的 `Wait Line` / `Wait Screen`：
   - `line`：只看最后一行非空文本 —— 判「prompt 刚出来」这类当前行判据，也防「早先
     出现过一次、之后每次等待都假命中」；
   - `screen`：整份可见 transcript —— 判「输出里出现了某段」。
   所有等待共享一份墙钟预算（`PTY_BUDGET = 200 s`，留在 raku-pm 单文件 300 s 看门狗之下）；
   单次超时被 `min(请求值, 剩余预算)` 收紧，用尽立即判超时并写明「预算用尽」。

### 3.3 输入

- **Enter 必须发 CR (`\r`)**。实测在 PTY 行使里发 LF (`\n`) 只会回显字符、**不会提交**；
  发送 `"1+1\r"` 才能求值。
- 一行一格；未闭合结构（如 `if True {`）会得到续行提示 `  ··· `，继续发下一行（仍以 `\r` 结尾）。
- 首格求值结果输出形态：
  - 表达式结果：`Out[1] = 2`（下一格起 `Out[2]`…，写在独立行）；
  - `say` 输出原样打印（不占 `Out[n]`）；
  - 运行错误输出错误文本（同样回到提示符）；
  - 期望「首格成功」= 输出流中出现 `Out[1] = 2` 且随后出现带 `[1]` 的提示符。
- 退出：在空提示符发 Ctrl-D (`\x04`)。1.46.0（ADR-0101）起行编辑器在 POSIX 下改用
  `poll` + 原生 `read` 的 TTY 输入句柄，并在离开 raw 前等 parser 线程退出，**首次 Ctrl-D**
  即稳定生效：`tools/session-driver.raku` **只发一次**（5 s 内未退出判失败并 `kill`，
  不再重发第二次）。不要用「提示符消失」判断退出，等进程退出码。

### 3.4 最小驱动序列

```text
1. 隔离 HOME/配置/环境，spawn PTY: raku -Ilib bin/rakuish（cwd=仓库根，cols>=80）
2. 泵读输出→剥 ANSI→等到 /'  >' \s* $/（≤30s）            # 就绪
3. 写 "1+1\r"                                               # CR 提交
4. 等到 'Out[1] = 2'（≤25s）                                 # 首格结果
5. 等到 /'[1]' .* '  >' \s* $/（≤15s）                       # 回到提示符，格号 [1]
6. 写 "\x04"（只发一次）→ 等进程退出码 0（≤15s）→ 兜底 kill
```

`tools/session-driver.raku pty` 就是这 6 步的参考实现（含逐字节 ANSI 剥离器；Raku 正则
里 ESC/字符类容易写错，建议照抄 ord 级状态机）。它输出的 `transcript_tail` 可直接对照。

---

## 4. `Rakuish::Eval::Client` 后端序列（常驻引擎池 / 租约）

实现：`lib/Rakuish/Backend.rakumod`（broker/租约/客户端参数）、`lib/Rakuish/Eval.rakumod`
（`Eval::Client` 的 backend 分支）、`lib/Rakuish/Eval/Server.rakumod`（引擎协议）。
ADR：`docs/ADR-0093-resident-backend-engine-pool.md`；引擎线协议：`docs/DEVELOPMENT.md §3`。
测试：`t/130-backend.t`（happy path）、`t/132-backend-lease.t`（TTL/淘汰/释放/忙边界）。

### 4.1 开关与 daemon

- 启用：`RAKUISH_BACKEND=1`（非空即启用；也接受 `--backend` 旗标，见 `Backend::enabled`）。
  客户端（REPL/notebook）读 `Rakuish::Backend::client-args()` 得到连接参数。
- 自动拉起：runtime 文件不存在/进程死时，`ensure-daemon` 起 `rakuish backend serve`
  并等 runtime 就绪。相关环境变量：
  `RAKUISH_BACKEND_RUNTIME`（runtime JSON 路径）、`RAKUISH_BACKEND_SESSION`（粘性 session id）、
  `RAKUISH_BACKEND_POOL`（默认 2）、`RAKUISH_BACKEND_TTL`（默认 300，单位秒，0=关闭粘性）、
  `RAKUISH_BACKEND_MAX_STICKY`（默认 16，0=关闭粘性）、`RAKUISH_BACKEND_DEBUG`、`RAKUISH_BACKEND_QUIET`。
- 手起 broker（脚本/测试推荐，port=tmp 隔离、不碰用户 HOME）：

```raku
use Rakuish::Backend;
run-server(("--runtime", $rt.Str, "--pool", "1", "--session-ttl", "2", "--max-sticky", "2"));
# 等价命令行：rakuish backend serve --runtime=<path> --pool=1 --session-ttl=2 --max-sticky=2
```

runtime JSON 关键字段：`port, token, pid, pool, session_ttl, max_sticky, backend_version, ...`
（`rt-of($path)` 读、`ping-runtime(%rt)` 探活、`query-stats(%rt)` 取统计）。
`{"op":"ping"}` 回 `{"event":"pong","version":1}`。

### 4.2 线协议（loopback TCP，一行一 JSON，LF）

两条 TCP 连接组成一个会话：**stream 下行**（只读） + **lease/控制上行**。

| 方向 | 帧 | 说明 |
|---|---|---|
| 上行 | `{"op":"ping","token":"..."}` | 回 `{"event":"pong","version":1}`（token 校验在 lease/release/stats 也生效） |
| 上行 | `{"op":"stats","token":"..."}` | 回 `{"event":"stats", ready, idle, busy, spawning, failed, pool, ttl, session_ttl, max_sticky, sessions:[sid...], leases:[{session,busy,cwd,idle_s}], started_at, uptime_s}` |
| 上行(stream sock) | `{"op":"stream","token":"...","id":"st-<随机>"}` | **无响应**；该连接登记为下行通道。id 由客户端生成（`st-` 前缀） |
| 上行 | `{"op":"lease","token":"...","cwd":"...","stream":"st-...","session":"s-"...?}` | `session` 可选：带上则尝试粘性重连。成功：**下行**收到引擎 `ready` 帧，多两个字段 `"backend":true,"backend-session":"s-..."`（新建租约的 sid 由 broker 生成 `s-` + 12 位；重连时原样回旧 sid 并**重放**创建时的 ready 帧，不重启引擎）；之后上行就是引擎协议帧（`{"seq":N,"cmd":"eval","line":"..."}` 等），下行逐字转发引擎事件帧 |
| 上行 | `{"op":"release","token":"...","session":"s-..."}` | 回 `{"event":"released","session":"s-..."}`；杀 worker、删租约。未知 sid 也回 released（幂等） |
| 上行 | `{"backend-control":"release"}` | 已租约连接上的控制行：broker 杀该连接的 worker、删租约并关闭两条连接（`Eval::Client.shutdown()` 在 backend 模式发这个） |

错误帧统一 `{"event":"error","error":"<code>", ...}`：
`unauthorized`（token 不匹配）、`bad-request`、`bad-stream`、`unknown-op`、
`stream-required`（lease 没登记/缺 stream）、`session-busy`（session 正被另一连接持有，
发在 down 上）、`no backend worker`、`worker-not-ready`（发在 down 上）。

### 4.3 `Eval::Client` 调用序列与语义

```raku
my $c = Rakuish::Eval::Client.new(:lib($repo.add('lib')), :backend, :backend-host('127.0.0.1'),
    :backend-port(%rt<port>), :backend-token(%rt<token>), :backend-session($sid-or-empty));
$c.start;            # ensure-daemon → 开 stream sock + lease sock → 等 down 的 ready 帧
$c.lease-id;         # 后端模式 = ready<backend-session>（"s-..."）；回退本地引擎时 = ""
$c.eval($code, :config(%()));   # 引擎语义的格求值；返回 %(text=>"Out[1] = 21", err=>..., ...)
$c.detach;           # 关两条 socket，租约留在 broker（空闲，粘性）
$c.shutdown;         # backend 模式发 {"backend-control":"release"}：杀 worker 删租约
```

- **start 失败自动回退**：下行收到 `event:error`（如 `session-busy`）或连接失败时，
  `start` 关闭后端连接并**起本地引擎子进程**，`lease-id == ""`；求值仍成功但状态是新的。
  所以「重连后 `lease-id` 变成 `''`」= 发生了回退（通常是旧租约仍 busy），不是崩溃。
- `detach` 后向同一 sid 重连（`backend-session => $sid`）：同进程、同变量、同 `lease-id`。
- `shutdown` 后再用旧 sid 连接：拿到**新** sid、状态清零（旧租约已删）。
- 兼容 API：`Rakuish::Eval::Proxy` 用 `Eval::Client`；notebook 在 `RAKUISH_BACKEND` 下即走此路径。

### 4.4 租约 / TTL / `max_sticky` 语义（1.38.1 起，R3 钉住）

| 事实 | 行为 |
|---|---|
| 粘性开关 | 仅当 `session-ttl > 0 && max-sticky != 0`。`ttl=0` 或 `max-sticky=0` → **断开即销毁**（detach/crash 后租约立即消失，旧 sid 重连 = 新会话） |
| 空闲计时 | 最后一次连接断开（detach 或 EOF）时设置 `idle-since`；重连期间 busy 不计 TTL |
| reap 周期 | broker 每 1 s 扫一遍：TTL 过期 → 杀 worker 删租约；空闲租约数 > `max-sticky` → 按 `idle-since` 最老的先淘汰到上限；之后补池。**busy 租约不计入空闲上限、不会被淘汰/过期** |
| acquire 边界（1.38.1 修复） | 带 `session` 的 lease 在 **acquire 当场**也判 TTL：`!busy && ttl>0 && (now - idle-since) >= ttl` → 删租约、杀 worker、建新会话。不再出现「TTL 已过但 reap 还没跑到，重连复活过期租约」的 ≤1s 窗口 |
| 忙 | 同 sid 在已有连接持有时再 lease → down 收 `session-busy`，后到者回退本地引擎；持有者不受影响 |
| 死亡 | worker 进程死掉（eof）→ 该租约在 reap 或下次 acquire 时按「不存在」处理，重建新会话 |
| 释放 | `release` op 或 `backend-control:release` → worker 被杀、租约删除、连接关闭；未知 sid 的 release 幂等回 released |

`t/132-backend-lease.t` 用 4 个并行 broker（ttl=2 / ttl=60,max_sticky=2 / ttl=0 / ttl=60,max_sticky=0）
逐条钉住上表，共 52 条断言。

### 4.5 最小脚本序列（参考 `tools/session-driver.raku backend`）

```text
1. 起 broker（--runtime=<tmp>/backend.json --pool=1 --session-ttl=5 --max-sticky=2），
   轮询 runtime 文件 + ping 成功（≤30s）
2. 原始 socket：发 {"op":"ping","token":...} → 读到 {"event":"pong","version":1}
3. c1 = Eval::Client(:backend, port/token)；start；lease-id = s1（s-* 前缀）
   eval("my $b = 21") → text "Out[1] = 21"
4. c1.detach；sleep 0.3；stats 里 leases 含 {session:s1, busy:false}
5. c2 = Eval::Client(..., :backend-session(s1))；start；lease-id == s1
   eval("$b * 2") → text "Out[2] = 42"                          # 状态保留
6. c2.shutdown；sleep 0.3；stats 里 s1 已消失
7. c3 = Eval::Client(..., :backend-session(s1))；start；lease-id == s2 != s1
   eval("$b") → err 编译错误（新会话状态清零）
8. c3.shutdown；杀 broker；删临时目录
```

---

## 5. R2 结论：`rakuish mcp` 在 `RAKUISH_BACKEND=1` 下复用后端池？

**结论（1.38.1）：暂不实现；现状是「明确忽略」并已用测试钉住边界。**
`rakuish mcp` 不读 `RAKUISH_BACKEND*`、不接触 `Rakuish::Backend`、不拉起 daemon：

- 代码事实：`lib/Rakuish/MCP.rakumod` 无 `Backend` 引用；`Server.BUILD` 直接
  `Rakuish::REPL::Session.new(:color(False))`（进程内 Session，与 `-e` 同一信任形状）。
- 行为事实：`RAKUISH_BACKEND=1 RAKUISH_BACKEND_RUNTIME=<tmp>/x.json rakuish mcp ...`
  与不设置时输出一致，`<tmp>/x.json` 不会被创建、无后端进程（`t/133` 的 R2 边界用例；
  `t/120-mcp.t` 未改动、继续通过）。
- 架构事实：ADR-0092 明确 MCP 走独立进程 + 直接构造 Session；ADR-0093 把 MCP 划在
  后端池之外（「后续可接入」）。

不能「把 Session 换成 `Eval::Proxy` 就完事」的阻塞点（后续接入的工作清单）：

1. `repl` 工具依赖 `$!session.log-line` 记格 + `render`/`cells` 渲染；`Proxy.log-line`
   是 no-op（CLI 父进程自己记账），Proxy 没有本地格记录 → 接上后 `repl` 会报
   「上一格没有渲染文本」。
2. `snapshot` 工具调用 `Session.save-snapshot` / `snapshot-path`；Proxy 无此方法，
   引擎协议也没有「保存快照」op。
3. `info` 读 `$!session.plugins.names`；Proxy 暴露的是 `plugin-names`，形状不同。
4. `prompt()` 语义不同：MCP 是注入 input-handler 直接 die（「MCP 模式没有 stdin」）；
   后端的 `prompt()` 走引擎 → down 的 `input` 帧 → `Client.input-handler`。要保留
   「拒绝并变 isError」得在引擎/客户端侧把这类请求翻成错误，而不是挂起等 `input_reply`。
5. 审计：MCP 的默认 Audit origin 是 `human`（`default-audit`），notebook 是 `notebook`；
   接后端后引擎进程与 MCP 进程各有一份审计，需要先定口径（双写还是只记一侧）。
6. MCP 是单线程阻塞语义；后端引擎协议按格顺序执行，本身兼容，但「阻塞求值 + 租约 TTL」
   组合下 detach/shutdown 不会打断正在跑的格——要补生命周期测试。

若后续要做（P2 以后），建议顺序：
(a) 扩展 `Proxy`/加 MCP 适配壳：本地 cells/log-line/render、`plugins` 兼容属性、
`save-snapshot` 或工具显式 `isError` 说明；(b) 引擎/Client 侧 `input` 帧拒绝策略；
(c) `MCP::Server` 按 `Backend::enabled` 选择 `REPL::Session` 或后端 `Proxy`，失败回退本地；
(d) 测试：`RAKUISH_BACKEND=1` 下 mcp 的 initialize→eval→repl→info→snapshot + 并发同
`RAKUISH_BACKEND_SESSION` 的 busy 回退；`t/120` 必须原样绿。
在那之前，D6 若需要「mcp + 后端池」的组合，请用 `rakuish-notebook`（已支持 §4）或
直接驱动 `Eval::Client`；不要假定 `rakuish mcp` 会复用池。

---

## 6. 参考实现与测试索引

| 文件 | 作用 |
|---|---|
| `tools/session-driver.raku` | 四模式最小驱动参考（mcp / notebook / pty / backend），输出单行 JSON 汇总 |
| `t/133-driver-mcp.t t/133-driver-notebook.t t/133-driver-pty.t t/133-driver-backend.t` | 契约端到端验收（调用上面的驱动 + 抽查关键项 + R2 边界） |
| `t/132-backend-lease.t` | 租约 TTL、`max_sticky` 淘汰、release、busy、ttl=0/max_sticky=0 边界（52 断言） |
| `t/120-mcp.t` | MCP 既有契约测试（本次未改） |
| `t/65-notebook-frontend.t` | notebook 既有协议测试 |
| `t/130-backend.t` | 后端 happy path（连接/重连/释放/并发忙） |
| `docs/DEVELOPMENT.md §3` | 引擎线协议（cmd/event/seq）细节 |
| `docs/ADR-0092-mcp-entry.md` | MCP 入口设计 |
| `docs/ADR-0093-resident-backend-engine-pool.md` | 后端引擎池与粘性租约设计 |
| `docs/ADR-0037-notebook-frontend.md` | notebook 前端协议 |
| `docs/DATUM-D6-SMOKE.md` | Datum D6（0.12.0）跨项目最小 smoke 命令与实测记录（R4） |

本地验证命令（Windows git-bash，仓库根）：

```sh
prove6 -Ilib t/132-backend-lease.t t/133-driver-mcp.t t/133-driver-notebook.t t/133-driver-pty.t t/133-driver-backend.t
# 或单独看驱动输出：
raku -Ilib tools/session-driver.raku mcp
raku -Ilib tools/session-driver.raku notebook
raku -Ilib tools/session-driver.raku pty
raku -Ilib tools/session-driver.raku backend
```

---

## 7. 已知边界 / 坑清单（驱动方注意）

1. **PTY Enter 是 `\r`**；`\n` 只回显不提交。
2. **PTY 输出必须剥 ANSI**（即使 `color off`）；剥完 prompt 可能是 `>` 结尾也可能是 `> ` 结尾。
3. **PTY Ctrl-D 只发一次**（1.46.0 起产品侧已根治首次不退出，驱动不再二次补发）；
   用进程退出码判退出，不用提示符消失。
4. **PTY 乐观 prompt**：提示符先于引擎就绪出现；首格超时给足 25 s（1.58.0 起
   引擎侧预热改为 ready 后分片异步，不再拖住 ready，但提示符仍先于 ready）。
5. **notebook `shutdown` 后要关 stdin 进程才退**（读线程阻塞）；响应帧会先到。
6. **notebook `prompt()` 不答会永久阻塞**；看到 `event:input_request` 必须回 `op:input_reply`。
7. **MCP `eval` 的 text 没有 `Out[n] = ` 标签**；要格渲染用 `repl` 工具。
8. **MCP 无超时/不可取消**；不要发永不返回的代码，卡住只能杀进程。
9. **MCP `id:null` 是请求必须回帧**；只有无 `id` 键才是通知。
10. **`to-json` 默认 pretty**：线帧必须 `:!pretty`（单行）。
11. **后端重连后 `lease-id` 变 `""` = 回退本地引擎**（通常因原租约 busy）；不是崩溃，
    但状态已丢，驱动需要按新会话处理。
12. **`ttl=0` 或 `max_sticky=0` 都是「关闭粘性」**（不是「永不淘汰」/「不限」）。
13. **后端 `session-busy` 不会抢夺持有者**，后到客户端回退本地引擎；原持有者状态不受影响。
14. **Rakudo Windows 的 `Proc::Async(:env(%hash))` 不传自定义环境变量**（实测）；
    脚本/测试用 `run(..., :env(%env))`，或改 `%*ENV` 后由子进程继承。
15. **`RAKUISH_BACKEND=1` 对 `rakuish mcp` 无效果**（§5），不要据此推断用了池。
