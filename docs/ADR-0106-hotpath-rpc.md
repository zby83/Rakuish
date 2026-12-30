# ADR-0106：交互热路径零同步 RPC（热路径 RPC 清理）

- 日期：2026-12-30
- 版本：Rakuish 1.52.0
- 状态：Accepted（1.52.0）
- 关联：延续 ADR-0095（交互手感）/ ADR-0105（输入即补全 + 异步候选）；
  修订 ADR-0096（符号快照）/ ADR-0025（可编程 prompt）；废止 1.13.6 的
  「产出 Table 后同步预热 DuckDB」策略。

## 1. 背景

1.50.x/1.51.x 把补全候选改成了后台异步预取，但实测输入与格间路径上仍有
三处同步 RPC / 阻塞：

1. **Table 结果后的 DuckDB 同步预热**：`Eval::Server` 发出 result 帧后立刻在
   引擎主循环里 `require Duckula` + 建会话 + `select 1`。结果帧虽然已发出，
   但引擎单线程被卡住约 1.4 s，父进程随后的 `symbols` / `prompt` /
   `error-marks` RPC 全部排队 —— 这正是 1.51.3 记录的「首次 `ls-table` 后
   结果出来了但 prompt 不出来」。
2. **输入行 `error-marks` 仍是按键同步 RPC**：`Keymap.HlField` 每次缓冲区
   内容变化都会同步调 `GET-MARKS` → 引擎 `error-marks`，违背「输入线程零 RPC」。
3. **每格冗余 RPC**：`sync-symbols` 每格一次 `symbols` 请求（即使符号表没变）；
   `prompt-text` 每格一次请求（即使会话没有定义 `repl.prompt`），且
   `Session.symbol-snapshot` 每次调用都重建 100+ 条目。

## 2. 决策

### 2.1 P0：移除结果后的同步 DuckDB 预热

删除 `Eval::Server` 里 `prewarm-duck()` 及其调用，不再在 result 帧后阻塞
主循环；首次真正使用 SQL / Table 时按需装载。代价是首次 SQL 自己承担冷
装载，但不再拖慢 prompt、下一行输入与后台补全。

### 2.2 P1：`error-marks` 异步缓存（`Rakuish::REPL::LiveMarks`）

- 新模块 `LiveMarks` 复用 LiveComplete 同款模型：后台线程 50 ms 轮询
  `(line, continuation-source)`，内容变化后防抖 120 ms，再在后台线程调
  `error-marks` RPC；输入线程渲染只读 `cached(line, cont)`，未就绪时先不标。
- `Keymap` 新增异步 marks 槽位 `set-async-marks`；异步开启时
  `HlField.visible-input-field-string` 绝不调用同步 `GET-MARKS`；关闭时回落
  原同步路径（进程内模式 / 单测行为不变）。CLI 只在引擎模式接线，
  `config set marks.async off` 可退回同步。
- `Eval::Client` 新增 `$!eval-pending`：前台 `eval` 等待/执行期间，后台
  `complete` 与 `error-marks` 直接让路返回空，不抢 `io-lock`、不阻塞用户回车。

### 2.3 P2：result 帧附带符号增量与 custom-prompt

- `EvalReply` 增加两个**可选、向后兼容**字段（协议版本仍为 v2，必填字段表
  不变）：`symbols`（`%(gen, items)`）与 `custom-prompt`（Bool）。
- Server 在 result 帧中使用独立的 `$last-sym-push-gen` 游标附带符号增量
  （不影响显式 `symbols` RPC 的增量语义）；显式 `symbols` RPC 若已发过最新
  gen，也会同步该游标避免重复。
- Server 在 ready / rc / result 帧带上 `custom-prompt`；Client 存下并由
  Proxy 同步。`Proxy.prompt-text` 在未定义 `repl.prompt` 时本地返回空串，
  不再每格发 `prompt` RPC；定义时仍走原 RPC（每格动态求值语义不变）。
- `Proxy.symbol-snapshot` 优先消费 result 帧随附的符号增量（零 RPC），没有
  附带时回落显式 RPC（启动预热 / 旧引擎兼容）。
- `Session` 为符号快照增加脏标记与缓存：只有声明 / `use` 变化后才重建，
  未脏时直接返回缓存；`symbol-generation` 与增量语义保持不变。

## 3. 不做

- 不改协议版本、不把 `symbols` / `custom-prompt` 变成必填字段；
- 不在后台线程做 `require`（MoarVM 编译锁崩溃教训，ADR-0095 §2.3）；
- 不改变 `repl.prompt` 每格动态求值语义，只消除「未定义时也发 RPC」；
- 不为异步 marks 新增后台重绘通道：结果到达后的下一帧渲染生效（与异步补全
  灰字建议同款）。

> **1.55.1 勘误（推翻上一条与「未就绪先不标即可」的假设）**：
> ① CLI 的 `:get-cont` 闭包写了 `Rakuish::REPL::Continuation::continuation-source()`，
> 但 CLI 未编译期 `use` 该模块，闭包按包内相对名解析成未加载桩，每轮抛异常被
> `LiveMarks` 的 `try` 吞掉；同时 `MARKS-ASYNC-ENABLED` 为 True 关掉了同步
> `GET-MARKS` 兜底 → 异步与同步双双失效，未知命令不再标红（t/59 真 PTY 失败，
> 1.52.0–1.55.0 均受影响）。②「等下一帧渲染」在用户停手时不会到来（输入线程
> 阻塞在 read 上），灰字建议没暴露问题只是因为历史命中走了同步兜底。
> 修复见 CHANGELOG 1.55.1：顶层 `use Continuation` + `LiveMarks` 非空结果触发
> `live-marks-refresh` 在渲染锁内 stale/光标复核后补画一帧。

## 4. 验收

- `t/147-hotpath-rpc.t`（39 条）：Table 后下一 RPC 不被预热阻塞（实测
  < 20 ms，旧行为约 1390 ms）；LiveMarks 防抖 / 缓存 / 陈旧丢弃 / 开关；
  Keymap 异步渲染零同步 RPC；协议扩展往返；Session 符号缓存；Proxy 消费
  result 帧符号增量；eval 在飞时后台 `error-marks` 立即让路。
- 回归：`t/41`（112）、`t/45`（48）、`t/58`（50）、`t/135`（16）、
  `t/136`（62）、`t/137`（46）、`t/138`（91）、`t/146`（25）、`t/10`（237）、
  `t/51`（32）、`t/52`（112 模块）、`t/84`…`t/90` 结构守卫。
