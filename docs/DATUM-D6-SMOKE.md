# DATUM-D6-SMOKE —— Datum D6 ↔ Rakuish 最小跨项目 smoke（0.12.0 / 1.38.1，R4）

用途：给后续 **Reku K4 集成 QA** 直接照敲的最小命令集，验证 Datum 0.12.0（D6 会话驱动）
与 Rakuish 1.38.1 的会话契约仍然互相成立。

基线：
- Rakuish：`97852e0`（1.38.1，工作树干净）+ 本文档提交
- Datum：`0e8a975`（0.12.0，工作树干净）
- 平台：Windows 11 / git-bash / Rakudo（`raku` 在 PATH）

> **共享 shell 提醒**：若多个 Agent 共用同一个 shell 会话，cwd 可能被改掉；
> 每条命令都用绝对路径或先 `cd` 到对应仓库根再执行。

---

## 1. 一条命令（最小 smoke）

```sh
cd /c/Users/Administrator/Datum && raku -Ilib t/23-session-kind.t
cd /c/Users/Administrator/rakuish && for f in mcp notebook pty backend; do raku -Ilib t/133-driver-$f.t; done
```

两条都退出码 0 即通过。要直接看驱动输出，再跑 §2 的四模式。

只测 Rakuish 侧（不依赖 Datum 仓库）：

```sh
cd /c/Users/Administrator/rakuish
for f in mcp notebook pty backend; do raku -Ilib t/133-driver-$f.t; done
for m in mcp notebook pty backend; do raku -Ilib tools/session-driver.raku "$m"; echo "EXIT=$?"; done
```

---

## 2. 分步命令与实测结果（R4 本轮真实运行）

> 时间数字来自本机一次运行，仅作量级参考；验收只看退出码与 `ok` / 断言数。

### 2.1 Datum D6 全量（t/23）

```sh
cd /c/Users/Administrator/Datum && raku -Ilib t/23-session-kind.t
```

实测：`1..80` 全 ok，**退出码 0**，耗时约 47 s。
覆盖：validate/schema、四类 fixture（stdin/notebook/mcp/pty）、断言失败路径、超时/清理、
以及 **Rakuish 后端客户端序列**（`backend-client.raku`，真实 `Rakuish::Eval::Client`，
6 个断言全过、同租约重连 `same:true`、workspace 清理）。

### 2.2 Rakuish 契约验收（t/133）

```sh
cd /c/Users/Administrator/rakuish && for f in mcp notebook pty backend; do raku -Ilib t/133-driver-$f.t; done
```

实测：`1..30` 全 ok，**退出码 0**，耗时约 36 s。
覆盖：四模式驱动（mcp 16 检查 / notebook 35 / pty 7 / backend 10）+ R2 边界
（`RAKUISH_BACKEND=1` 下 `rakuish mcp` 不拉起 daemon、不写 runtime 文件）。

### 2.3 参考驱动四模式（逐条可复制）

```sh
cd /c/Users/Administrator/rakuish
raku -Ilib tools/session-driver.raku mcp;      echo "EXIT=$?"
raku -Ilib tools/session-driver.raku notebook; echo "EXIT=$?"
raku -Ilib tools/session-driver.raku pty;      echo "EXIT=$?"
raku -Ilib tools/session-driver.raku backend;  echo "EXIT=$?"
```

实测（本轮）：

| 模式 | 退出码 | 汇总 | 检查数 | 关键实测值 |
|---|---|---|---|---|
| mcp | 0 | `ok:true` | 16 | initialize 2025-06-18、serverInfo.name=rakuish、eval 40→42、坏帧 -32700 后继续、EOF 退出 0 |
| notebook | 0 | `ok:true` | 35 | ready 首帧、execute 帧序 `busy>execute_input>execute>idle`、`prompt()`/`input_reply` 往返、shutdown 后 close-stdin 退出 0、未知 op/坏帧不崩 |
| pty | 0 | `ok:true` | 7 | 就绪 prompt `/.../rakuish  >`、首格 `Out[1] = 2`（719 ms）、[1] 提示符、Ctrl-D 退出 0（exit_ms 5351，首次 Ctrl-D 未生效后重发） |
| backend | 0 | `ok:true` | 10 | ping→pong、租约 `s-*`、eval `Out[1] = 21`/`Out[2] = 42`、detach 后 idle、同 sid 重连、shutdown release、旧 sid 重连拿新租约且 `$b` 未声明 |

---

## 3. Datum D6 对 Rakuish 的用法核对（对照 `docs/SESSION-DRIVER-CONTRACT.md`）

结论：**未发现 Rakuish 侧问题，无需改 Rakuish 代码**；Datum 的驱动行为与契约一致。

| 契约点 | Datum 实现（`Datum/lib/Datum/Session.rakumod` / fixtures） | 结论 |
|---|---|---|
| PTY Enter 用 `\r` | `send` 步骤 `$is-pty ?? "\r" !! "\n"`（L438） | 符合 §3.3 |
| PTY 输出剥 ANSI / 去 CR | `strip-ansi`（L28-69），`cur-text`（L171-174）与 `out-text`（L630-635）剥后判断言 | 符合 §3.2 |
| PTY 就绪判据 | `ready-matched`（L255-265）：去尾空白后末行以 `>` 结尾 | 能匹配实际 prompt `...  >` / `...  > `（见下方 Datum 侧观察 1） |
| notebook `shutdown` 后关 stdin | `nb_shutdown`（L523-542）收到 shutdown 响应后 `close-stdin()` 再等退出，并断言未退出即失败 | 符合 §2.5 |
| notebook `prompt()` 往返 | `nb-request` 遇 `event:input_request` 或 `op:input_request` 立即回 `input_reply`（L295-299、L318-320） | 符合 §2.4 |
| notebook 帧序/id | 忽略 `event` 推送，按 `op`+`id` 认领回复，`execute` 后等 `idle`（L282-333） | 符合 §2.3 |
| MCP 通知不回帧 | `notifications/*` 不发 `id`（L545-551）；`initialize` 自动补 params（L564-570） | 符合 §1.2-1.3 |
| MCP `eval` 文本不带 `Out[n]` | 断言 `result.content.0.text` 为 `40`/`42`（`t/23-session-kind.t` L158-159） | 符合 §1.4 |
| MCP 坏帧后继续 | `mcp_raw` + `wait_json` `error.code == -32700` 后继续 ping（L149-151） | 符合 §1.3 |
| backend 隔离 runtime | fixture 设 `HOME`/`USERPROFILE` 到 `SESSION_BACKEND_HOME`（`${workspace}/backend`）、设 `RAKUISH_NO_*`、清 `RAKUISH_BACKEND*`，broker 显式 `--runtime <home>/backend.json`（`backend-client.raku` L26-51；t/23 L348-352） | 符合 §0.3 / §4.1 |
| backend 客户端语义 | 用官方 `Rakuish::Eval::Client`（stream+lease），detach→stats idle→同 sid 重连→shutdown release→旧 sid 新会话 | 符合 §4.3-4.5 |

### Datum 侧观察（**未改 Datum**，仅记录；不影响当前绿灯）

1. **PTY 就绪回退判据比契约更宽松**：Datum `ready-matched` 只要求末行以 `>` 结尾
   （`ends-with('>')`），而契约 §3.2 建议匹配 `/ '  >' \s* $/`。当前 PTY fixture 是
   `mini> `，能过；若以后把 Datum 的 pty fixture 换成真实 `rakuish`，某行普通输出以 `>`
   结尾可能被误判就绪。届时把判据收紧到 `'  >'` 后缀即可（属 Datum 侧改进，非 Rakuish bug）。
2. **notebook ready 等待硬编码 15 s**：`run-session` 等 ready 帧用 `15e0`（Session.rakumod L410-411），
   而契约 §0.4 建议普通请求 30 s、冷启动首格 ≥25 s。高负载机器上冷起引擎可能吃紧；
   如遇偶发 ready 超时可放宽（Datum 侧）。
3. **t/23 的 mcp / notebook / pty fixture 是契约迷你实现，不是真实 Rakuish**；
   只有 `backend-client.raku` 直接驱动真实 Rakuish 公共 API。因此「真实 Rakuish 的四条路径」
   由 Rakuish 自己的 `t/133` + `tools/session-driver.raku` 验证；Reku K4 做集成 QA 时两条都要跑，
   不要只跑 t/23 就推断真实 rakuish mcp/notebook/pty 已被端到端覆盖。

---

## 4. 清理与验收标准

- 验收：`t/23-session-kind.t` 退出 0（80 断言）；`t/133-driver-{mcp,notebook,pty,backend}.t` 退出 0（32 断言，1.48.1 起 pty 增 2 条 wait 语义钉子）；
  四模式驱动各自退出 0 且汇总 JSON `ok:true`。
- 两个测试与驱动均在 `$*TMPDIR` 下建临时目录并自清理；不读写用户 HOME；
  不装包、不 push、不打 tag。
- 失败排查：先单独跑对应模式的 `tools/session-driver.raku <mode>` 看失败 check 的 `got`；
  PTY 超时注意 Enter 必须是 `\r`、输出必须先剥 ANSI；notebook 卡住多半是没回 `input_reply`
  或 shutdown 后没关 stdin；backend 若回退本地引擎（`lease-id == ""`）通常是原租约仍 busy 或 TTL 过期。
