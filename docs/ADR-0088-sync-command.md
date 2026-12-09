# ADR-0088：`sync` 控制面命令（status / init / push / pull / snapshot / compact）

- **日期**：2026-12-09
- **对象**：`main` @ 1.23.0
- **状态**：已实施（`Rakuish::REPL::Session::Sync` / `sync`）
- **相关**：[ADR-0084](ADR-0084-local-first-sync.md)（本地优先同步层）、
  [ADR-0085](ADR-0085-sync-relay-snapshot.md)（中继与快照压缩）、
  [ADR-0086](ADR-0086-pluggable-features.md)（功能包 `sync` 默认关）、
  [ADR-0071](ADR-0071-session-split-freeze.md)（第十二个 role 的冻结流程）、
  [ADR-0087](ADR-0087-rak-search.md)（并行版本的命令入口形态）
- **影响条款**：V-413

## 1. 问题

1.19 / 1.20 已经把同步层做完了：`Clock` / `Store` / `Journal` / `Merge` /
`Snapshot` / `Relay` / `Relay::Server` 都有测试（`t/114`–`t/117`），但**只有
Raku API**。用户要在 REPL 里完成「这台设备叫什么、推到哪、拉到哪、中继怎么
压缩」，只能写一段脚本调这些类；这与 Rakuish「命令即会话能力」的定位不一致。

难点是**边界**：同步的正确性全在 `Rakuish::Sync::*` 里（HLC、字段寄存器、
幂等 apply、快照）。命令层如果顺手实现一套「差不多」的推送 / 合并逻辑，
就会长出第二个真值源，`t/117` 也守不住。

## 2. 决定

**命令只做控制面：读配置、开本地 store、调既有模块、汇报结果；不新增同步语义。**

1. **子命令固定为六个**：
   - `status`（缺省）：db / origin / relay / local-seq / pushed / pending / peers；
   - `init ORIGIN`：绑定设备名，并把 `sync.origin` / `sync.db` / `sync.relay`
     写回配置；
   - `push`：`Journal.pending` → `Relay.push` → `Journal.mark-applied(本批最大 seq)`；
   - `pull`：`Relay.origins`（排除本地，`--from` 可限定）→ 按 `_peer_cursor`
     增量 `Relay.pull` → `Merge.apply` → 推进 peer 游标；
   - `snapshot`：`Snapshot.capture`，`--out FILE` 经 `Sys.write` 落 JSON；
   - `compact`：`capture(缺省 last-pushed-seq)` → `put-snapshot` → `Relay.compact`。
2. **写入入口不变**：命令不提供 `sync set KEY VALUE` 之类的业务写接口；
   业务行仍由应用代码调用 `Journal.insert/update/delete`。命令只处理
   「已经躺在 `_oplog` 里的 op」。
3. **配置是唯一设备身份来源**：`sync.db` / `sync.origin` / `sync.relay` 三个
   扁平键，命令行选项只做**本次覆盖**；`init` 才持久化。缺省 db 是
   `<cwd>/.rakuish-sync.db`。这样 REPL 重启后 `sync status` 仍指向同一台设备。
4. **懒加载与失败收敛**：`DB::SQLite` 仍是运行时可选依赖；每次子命令临时
   构造 `Store`，`LEAVE` 关闭。缺失时返回 `Result(:!ok, code=1)` 与
   `zef install DB::SQLite` 提示，不把异常抛到 REPL 外层。`sync --help`
   不碰数据库，因此在没有 `DB::SQLite` 的机器上也能看用法。
5. **不阻塞 REPL**：不提供 `sync serve`。中继进程用
   `Rakuish::Sync::Relay::Server`（或 `-e` 脚本）启动，避免一条命令占住
   会话输入。
6. **功能包门**：`sync` 默认关闭（依赖 `DB::SQLite`），三入口与 `rak` / `debug`
   一致：配置 `features.sync`、`enable sync`、启动 `--enable=sync`。关闭时由
   `!dispatch-command` 统一拦截，命令表里仍保留条目。

## 3. 备选方案与取舍

| 方案 | 否决理由 |
|---|---|
| 把 push/pull 逻辑写进命令 role | 会复制 `Merge` 的幂等 / LWW 语义，出现第二个真值源；算法已经测试过，不该再写一遍 |
| 做 `sync serve` 在当前会话起中继 | 阻塞式命令会占住 REPL；中继是独立进程，用已有 `Relay::Server` 更清楚 |
| 用环境变量而不是配置键 | 设备身份需要跨会话稳定，配置键已经有三入口读写机制；环境变量只适合临时覆盖 |
| 提供 `sync set` 直接写业务表 | 绕开 `_oplog` 与 HLC，等于把同步层降级成普通 SQLite；破坏 `t/117` 的收敛前提 |

## 4. 后果

- **正面**：同步能力从「库」变成「会话能力」；`sync status` 一眼看出本地
  游标与 peer 进度；push / pull / snapshot / compact 都有可脚本化的 Result。
- **负面**：命令层新增 11 个方法（292 行），第十二个 role 触发 `t/95` 冻结流程；
  必须在 §3.91 与 ADR-0071 的记录里登记。
- **不变**：`Rakuish::Sync::*` 的 API 与语义、`t/114`–`t/117` 全部保留；
  命令只调用它们，不修改它们。

## 5. 验证

- `t/120-sync-command.t`：34 条断言，覆盖功能门、`--help`、未知子命令、缺值参数（无需
  `DB::SQLite`）；两台设备经哑中继完成 init / status / push / pull /
  snapshot / compact，断言 peer 游标、业务行与快照 JSON。
- `t/91`：命令表 34 项与 `sync` 的顺序 / mode / feature 门。
- `t/95`：role 数 12、文件名顺序与 `does` 列表。
- `t/51` / `t/52`：provides 计数、裸加载、版本号一致。
