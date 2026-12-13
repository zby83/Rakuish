# 审查：MCP 接入口（1.30.0）待修清单

- **日期**：2026-12-12
- **对象**：`main` @ aa272d7（`lib/Rakuish/MCP.rakumod`、`bin/rakuish`、`t/120-mcp.t`）
- **性质**：代码审查，**未做任何修改**。所有条目都是实测跑出来的，不是读代码猜的。
- **验证环境**：Windows 11 / Rakudo 2026.11 / Python 3.15 + 官方 `mcp` 客户端

## 0. 一句话结论

协议层（帧契约、错误收敛、懒加载分流）扎实；**会话语义层有 3 个必须修的 bug**
（副作用重跑、协议流被吃、输出取值错），外加 4 个建议项和一批小问题。
修完必须给 `t/120-mcp.t` 补回归，否则同类 bug 还会漏网。

## 1. 复现方式（修之前先跑一遍确认）

```bash
# 仓库根目录，Windows 上 raku 用全路径
C:/rakudo/bin/raku.exe -Ilib t/120-mcp.t          # 现状 30 断言全绿（覆盖不足，见 §7）
C:/rakudo/bin/raku.exe -Ilib tmp-smoke/probe-x     # 下面各条的探针，脚本见 §8
```

单条最快的手工复现（不需要探针脚本）：

```bash
printf '%s\n' \
 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
 '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"eval","arguments":{"code":"say 1"}}}' \
 | C:/rakudo/bin/raku.exe -Ilib bin/rakuish mcp
# 现状：id=2 返回 text="True"（打印的 1 丢了）→ 🔴3
```

---

## 2. 🔴 阻塞项

### 🔴-1 `repl` 工具会**重跑**最后一行输入：副作用执行两遍，且不进审计

- **位置**：`lib/Rakuish/MCP.rakumod:363-370`（`method !last-cell`）
- **根因**：`my $r = $!session.eval-line($last);` —— 重新求值，而不是渲染已有结果。

**实测证据**（2026-12-12）：

1. `tools/call eval code='write("X", "probe-write.txt", :line(1))'` → 正常；
2. 紧接 `tools/call repl` → 仓库根目录出现文件 `X`，内容是
   `probe-write.txt` **两行**（同一写盘动作执行了两次）；
3. 审计里只有 2 条 `origin=x-mcp`（对应两次 eval），**repl 那次重跑 0 条**；
4. `history` 条目数 +1，`Out[n]` 序号漂移（渲染出 `Out[2] = Nil`）。

**三个问题叠加**：

| 问题 | 后果 |
|---|---|
| 副作用重复 | `write` / `save-data` / `!rm` / `cd` 全被第二遍执行 → **数据重复/损坏风险** |
| 绕过 `Kernel.execute` | 违反 SPEC V-182「前端不得直接调 `Session.eval-line`」 |
| 无审计记录 | 违反用户硬约束「每次操作都要有日志」；`audit` 分账查不到 repl 跑过什么 |

**建议修法**：渲染上一格改为读 cell 记录 —— Session 已经通过
`@.cells`（V-307 格记录）与 `log-line` 存了 `input / ok / op / rendered`，
直接取最后一条的 rendered 文本即可，**不要重新 eval**。

同时必须改两处文案（它们是这个 bug 的帮凶）：

- `MCP.rakumod:67-68` 工具描述「并把输出存进会话历史」→ 删掉这句；
- `MCP.rakumod:362` 注释「渲染 + 入会话历史（`!finish` 同一条收尾）」→ 改成纯渲染。

**若确实需要「重跑」语义**，则必须走 `Kernel.execute(Request...)`
（origin=`x-mcp`）以留下审计，并在工具描述里用 "re-run" 明说有副作用 —— 但
更推荐直接去掉重跑语义。

---

### 🔴-2 `prompt()` / `$*IN.get` 会吃掉协议流，客户端挂死

- **位置**：`lib/Rakuish/MCP.rakumod:147-156`（`submethod BUILD`）缺 `input-handler` 注入
- **根因**：MCP 服务器进程的 `$*IN` **就是**协议管道。用户代码里调用
  `prompt()`（Session 未注入 handler 时退回原生 `$*IN.get`）会读走
  **下一条 JSON-RPC 请求**当答案。

**实测证据**：

```
id=2 eval 'my $a = prompt("q? "); "got=$a"'
   → 返回 got={"params":{"name":"eval",...},"method":"tools/call","id":3}
   → id=3 那一帧被当成提示符答案消费掉，id=3 永远没有响应 → 客户端一直等
id=5 repl（重跑含 prompt 的那行）
   → 又吃掉了 id=6 那一帧
```

**对照**：`lib/Rakuish/Eval/Server.rakumod` 的 V-340 注释明确写了
「协议流必须与用户代码的 `$*IN` / `$*OUT` 无关」，并靠 `input-handler`
解决 —— MCP 这边漏接了同一个钩子（`Session.input-handler`，见
`Session.rakumod` 属性 `&.input-handler`）。

**建议修法**：BUILD 里注入一个 handler：

```raku
$!session.input-handler = -> Str $prompt {
    # MCP 没有可借的 stdin：给明确错误，绝不读协议句柄
    die X::Rakuish::MCP.new(:detail("MCP 模式没有 stdin，prompt 不可用（{$prompt}）"));
};
```

（具体抛法按 `prompt` 内部对 handler 的约定调整；关键是**返回错误而不是读 `$*IN`**。）
修完必须补回归用例（见 §7）。

---

### 🔴-3 `eval` 取值顺序错：stdout 经常丢，甚至把内部审计 Hash 吐给客户端

- **位置**：`lib/Rakuish/MCP.rakumod:349-360`（`method !eval`），取
  `Rakuish::Display::bundle-from($r).to-hash(:format<text>)` 的 `content`。
- **根因**：`bundle-from` 的 value-优先级是给终端/notebook 设计的；
  而 `op=exec` 时 `Result.value` 是**审计 Hash**，`out` 一为空就落到 value 分支
  → 内部结构泄漏；`display()` 返回 `Shown` 哨兵时 bundle 直接给空串。

**实测对照表**（2026-12-12）：

| 输入 | 现状返回 | 应该返回 |
|---|---|---|
| `say 1` | `"True"` | `1`（打印的输出） |
| `note 9` | `"True"`，`9` 落到服务器 stderr | 至少把 `9` 带回客户端 |
| `!cmd /c "echo ONLY-STDERR 1>&2 & exit 0"` | `argv=/c ... cancelled=False err-bytes=14 exe=cmd ...`（**审计 Hash 泄漏**，stderr 文本丢了） | stderr 文本 |
| `!cmd /c "echo OUT& ... & exit 3"` | `"ERR"`（`OUT` 丢了） | `OUT` + `ERR` |
| `display(42)` | `""`（空） | `42` |
| `write("X","f.txt",:line(1))` | `Rakuish::Result::WriteResult<3897457044416>` | `wrote 31 bytes to ...` |

**额外的不一致**：同一个 `write(...)` 输入，`eval` 工具给对象转储、
`repl` 工具（走 `$!session.render`）给 `wrote 31 bytes to ...` ——
**同一输入两个工具两种结果**。

**建议修法**：`!eval` 不要单靠 bundle，按下面顺序取文本：

1. `$r.out` 非空 → 用 `out`（这是打印出来的输出，最优先）；
2. `$r.err` 非空 → 追加（stderr 也要带回客户端，别只留在服务器 stderr）；
3. 否则 → `bundle-from(...).to-hash(:format<text>)` 的 `content`；
4. **硬规则**：`$r.op eq 'exec'` 时绝不渲染 `value`（那是审计 Hash）。

`is-error` 判断（`:358`）建议简化成 `!$r.ok`，见 §6。

---

## 3. 🟡 建议项

### 🟡-4 `history` 编号全是 1

- **位置**：`MCP.rakumod:384` → `@h.map({ "{++$}: {.Str}" })`
- **根因**：Raku 里 `$` **不是** `$_`，是独立的未初始化标量，每轮 `++` 都变 1。
- **实测**：`1: say 1\n1: note 9\n1: display(42)...`（应为 `1:` `2:` `3:`）
- **修法**：`{++$_}`。一行。
- **回归**：`eval 'say 1'` 后调 `history`，断言出现 `1:` 与 `2:` 两个不同编号。

### 🟡-5 协议边界：错误码不对 + `id:null` 不回帧

实测四条：

| 输入 | 现状 | 应该 |
|---|---|---|
| 批量数组帧 `[{...ping},{...ping}]` | 单帧 `-32700 Parse error`（`MCP.rakumod:394-405`） | `-32600 Invalid Request`（JSON 是合法的；MCP 2025-06-18 不支持批量，回错误可以但码要对） |
| `id: null` 的 `ping` | **一帧不回**（`MCP.rakumod:198` 的 `if $c.id.defined`） | 必须回一帧 `id:null` 的响应，否则客户端挂等 |
| 缺 `method` 的请求 | `-32601 "Method not found: "` | `-32600 Invalid Request` |
| `logging/setLevel`（真实客户端会发） | `-32601` | 至少回成功空结果，或明确记为已知未实现方法 |

`id:null` 这条最要紧：`!handle` 里 `my $id = %msg<id;` 拿到 Nil 后
`!send` 直接跳过 → 静默丢响应。修法：区分「**通知**（无 `id` 键）」和
「**请求**（有 `id` 键，值可为 null）」—— 判 `%msg<id>:exists` 而不是 `.defined`。

### 🟡-6 `!emit` 失败没兜底 → 提前关 stdout 时进程带栈 trace 退出

- **位置**：`MCP.rakumod:176-189`；调用点 `:396`（坏 JSON 分支）与 `:424`
  （`self!send($c)`）**都在 `try` 之外**。
- **风险**：客户端先关 stdout 再关 stdin（MCP 客户端关闭时常见顺序）→
  `write` 抛 `X::IO::...` → 一路抛出 `serve()` → 非零退出 + stderr 栈 trace。
  stderr 在 MCP 里是日志通道，会污染客户端日志。
- **修法**：`serve` 主循环整体套一层 `CATCH`，或把 `!emit` 内部的 write/flush
  包进 `try`，失败时记 `$*ERR` 一行并优雅结束循环（返回 0）。

### 🟡-7 `t/120-mcp.t` 覆盖缺口 —— 上面 1/3/4 全漏网

现状只**真正调用**了 `initialize` / `tools/list` / `eval`(数字、die)；
`repl` / `history` / `info` / `snapshot` / `inspect` **一次都没调用过**
（只在 `tools/list` 的名字里出现）。

**必须补的用例**（每条都对应一个已确认 bug）：

1. `eval 'say 1'` → 断言 text 含 `1` 且**不含** `True`（钉 🔴-3）；
2. `eval` 一次带副作用的输入，再调 `repl` → 断言**没有第二次副作用**
   （钉 🔴-1，比如用 `write` 到 tmp 文件，比对调用前后文件内容/行数）；
3. `repl` 之后调 `history` → 断言**条目数没有 +1**、编号不重复（钉 🔴-1 + 🟡-4）；
4. `eval` 里含 `prompt(...)` → 断言**下一条请求仍能收到响应**（钉 🔴-2）；
5. `history` → 断言编号 `1:` `2:` 递增（钉 🟡-4）；
6. `id: null` 的 `ping` → 断言收到响应帧（钉 🟡-5）；
7. `!cmd` stderr-only 成功 → 断言 text 是 stderr 文本、**不是** `argv=` 开头
   （钉 🔴-3 的审计 Hash 泄漏）。

**另有一处假绿风险**：`t/120:103` 断言 `%r4<frames>[1]<id> == 3`，
但错误帧同样带 `id` —— 这条区分不出「正常 result」和「错误 error」。
应改成断言 `frames[1]<result><result><content>[0]<text>` 有值或
`frames[1]<error>` 不存在。

---

## 4. 💭 小改进（不阻塞）

| 位置 | 问题 |
|---|---|
| `MCP.rakumod:373` | `my %i = $!session.^can('sys') ?? () !! %();` 死代码，删 |
| `MCP.rakumod:145` | `$!seq` 从未使用，删 |
| `MCP.rakumod:331` | else 分支按 `Result` 取 `.text` 已不可达（所有分支都返回 Hash），注释「$reply = Hash 或 Result」过期 |
| `MCP.rakumod:41` | `SERVER-VERSION = '1.30.0'` 与 META6 双写；t/51 只守 CLI 的 `FALLBACK_VERSION`，这里没人守 → 建议启动时读 META6，或加进 t/51 断言 |
| `MCP.rakumod:356-358` | is-error 启发式 `err.chars && !out.chars && !value-defined` **实际几乎不触发**：exec 的 value 是审计 Hash 恒 defined；eval 的 `$*ERR` 不进 `Result.err`（实测 `note 9` 打到服务器 stderr）。注释描述的场景与真实行为不符 → 简化成 `!$r.ok` 并改注释 |
| `t/120:44` | `RAKUISH_NO_RC=1` 是装饰性的 —— MCP 从不加载 rc，会误导读者；要么删，要么在 MCP 里真的实现 rc 加载 |
| 工具描述 `:52-55` | 未说明 MCP 会话**不加载 `.rakuishrc`**（与 `-e` 一致，算有意行为，但要写出来） |
| 工具描述 | `! --tty` / `!!cmd` 在 MCP 下无终端、未注入 `tty-handler` → 会失败，描述里应说明 |
| 模块头注释 `:23-30` | 缺「无超时 / 无 cancel」声明：`while 1 {}` 会永久卡死服务器，且阻塞在 eval 里读不到 `notifications/cancelled`。ADR-0021 对 REPL 有同样声明，MCP 应照抄一段 |

---

## 5. 👍 不要动的部分（审查确认没问题）

- **帧契约**：响应帧顶层恰为 `{jsonrpc, id, result|error}` 三键、`result` 内不外溢、
  `write(Blob)` 绕 Windows CRLF、`[ %(…) ]` 改 push 组装、`ping` 的 result 用 `{}` ——
  四个坑都是实测出来的，**已进 t/120，改协议层前先看 t/120**。
- **错误语义**：坏 JSON → -32700 且服务器不死；未 initialize → -32002；
  工具失败收敛成 `isError=true` 而不是 JSON-RPC error —— 三条都对。
- **懒加载分流**：`bin/rakuish` 在 require CLI 之前分流 `mcp`，`--version` /
  REPL / `-e` 启动零影响 —— 别改成走 CLI（会重新引入启动开销）。
- **Kernel 不变式**：eval 路径守住 V-182，`x-mcp` 审计分账可用 ——
  修 🔴-1 时**保持**这条，别为了省事绕过 Kernel。

---

## 6. 建议的修复顺序

1. 🔴-2 `input-handler`（独立、最小，先堵协议挂死）
2. 🔴-1 `repl` 改读 cell 记录（顺带改两处文案）
3. 🔴-3 `!eval` 取值顺序（含 exec 不渲染 value）
4. 🟡-4 一行 `{++$_}`
5. 🟡-5 协议边界（重点：`id:null` 用 `:exists` 判）
6. 🟡-6 `!emit` 兜底
7. 🟡-7 补 7 条回归 + 修 `t/120:103` 假绿
8. 💭 清理

每步跑一次 `t/120-mcp.t`，全部完成后跑全套（期望 `not-ok: 0`）+ 冒烟：

```bash
C:/rakudo/bin/raku.exe -Ilib t/120-mcp.t
python3.15 tmp-smoke/mcp-client.py     # 退出码 0 = 官方客户端全流程通过
```

> 注意：`mcp-client.py` 目前**没有**覆盖 §2 的三个 🔴（它没测 `say` 输出、
> 没测 `repl` 副作用、没测 prompt），所以它全绿不代表这三个 bug 修了 ——
> 以 §3 第 7 条的 7 个新用例为准。

---

## 7. 附：最小复现片段（可直接粘进 t/120 或手工跑）

```bash
# 🔴-3：say 的输出丢了
printf '%s\n' \
 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
 '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"eval","arguments":{"code":"say 1"}}}' \
 | C:/rakudo/bin/raku.exe -Ilib bin/rakuish mcp

# 🔴-2：prompt 吃掉下一帧 → id=3 无响应
printf '%s\n' \
 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
 '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"eval","arguments":{"code":"prompt(\"q?\")"}}}' \
 '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"eval","arguments":{"code":"7*7"}}}' \
 | C:/rakudo/bin/raku.exe -Ilib bin/rakuish mcp

# 🟡-5：id:null 无响应（期望 2 帧，现状 1 帧）
printf '%s\n' \
 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
 '{"jsonrpc":"2.0","id":null,"method":"ping"}' \
 | C:/rakudo/bin/raku.exe -Ilib bin/rakuish mcp

# 🟡-4：history 编号全是 1
printf '%s\n' \
 '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
 '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"eval","arguments":{"code":"say 1"}}}' \
 '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"eval","arguments":{"code":"say 2"}}}' \
 '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"history","arguments":{}}}' \
 | C:/rakudo/bin/raku.exe -Ilib bin/rakuish mcp
```
