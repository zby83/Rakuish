# ADR-0085：同步中继与快照压缩（里程碑 2）

- **日期**：2026-12-09
- **对象**：`main` @ 1.20.0
- **状态**：已实施（`Relay` / `Relay::Server` / `Snapshot`）
- **输入**：`docs/DESIGN-SYNC.md` §13.3（中继契约）、§13.7（压缩、快照与规模）、
  §13.9（里程碑 2）
- **完整设计**：[`DESIGN-SYNC.md`](DESIGN-SYNC.md) §13
- **相关**：[ADR-0084](ADR-0084-local-first-sync.md)（字段级 LWW 与本地权威）、
  [ADR-0080](ADR-0080-no-external-kv-store.md)（不引入外部 KV 存储）
- **影响条款**：V-410（扩展）

## 1. 问题

里程碑 1 已让各设备本地 SQLite 成为唯一权威，并用 HLC + 字段 / 删除 LWW
自动收敛；但设备之间还没有传输通道，oplog 也会线性增长。需要补上：

1. 一条**足够弱**的中继：只负责保存和转发每个 origin 的不可变 oplog 段，
   不存业务状态、不持有租约、不做冲突裁决。
2. 一套**快照 + 压缩**：定期把全量业务状态与字段寄存器固化，随后截断已快照
   的旧段；新设备走「快照 + 增量」，避免从 `seq = 1` 全量重放。

## 2. 决定

**用一个极简 HTTP 中继 + 本地文件存储承载 append / read / origins / snapshot /
compact；压缩只截断中继侧已快照的日志段，本地 oplog 保持完整。**

1. **每 origin 单写者**：某 origin 的日志只由它自己的设备追加，因此中继侧
   天然纯 append，不需要 CAS、事务或租约。`seq` 从 1 连续、无空洞；整批
   append 先校验再落盘，重放同一批只忽略，不产生重复行。
2. **中继不存业务状态**：读接口只按 `after` / `limit` 返回原始 op 段，
   合并语义仍由各设备的 `Merge.apply` 决定。
3. **存储布局**（`Relay::Server` 的 `dir` 下）：

   ```text
   meta/<hex>.json       origin / last_seq / compacted_through
   log/<hex>.jsonl        每行一个 compact JSON op（必须单行）
   snapshots/<hex>.json   调用方上传的任意 JSON（需含 snapshot_seq）
   ```

   `<hex>` 是 origin UTF-8 字节的十六进制，避免路径非法字符；meta 与日志
   最后一行 `seq` 在读取时对账取最大值，防止崩溃后计数漂移。
4. **快照是全量寄存器状态**：`Snapshot.capture` 输出每行的业务字段值及其
   `hlc / origin / seq`，以及删除寄存器与各 origin 的游标；`Snapshot.restore`
   把这些寄存器折成 pseudo-op 交给 `Merge.apply`，再在同一事务内抬高
   `_peer_cursor`，因此新设备可以直接进入「快照 + 增量」。
5. **压缩前置**：调用方必须先上传快照，再 `compact(origin, upto)`；
   中继只删除 `seq <= upto` 的段并单调推进 `compacted_through`，`last_seq`
   保持不变，之后的新增量仍从原 `seq` 继续。
6. **本地 oplog 不裁剪**：本里程碑只截断中继侧。本地 `Journal` 的
   `integrity` 依赖 oplog 最大 `seq` 与 `last_local_seq` 对齐，贸然裁剪会破坏
   自检；本地归档阈值另行讨论。

## 3. 协议（最小集）

```text
POST /log/{origin}              { ops: [ ... ] }   追加一批 op
GET  /log/{origin}?after=N&limit=N                 seq > N 的 op
GET  /origins                                      origin 列表
POST /snapshot/{origin}                            上传快照（须含 snapshot_seq）
GET  /snapshot/{origin}                            读取快照；无则 404
POST /compact/{origin}          { upto: N }        截断 seq <= N 的段
```

- origin 可含任意 Unicode（例如「设备A」），路径段按 UTF-8 百分号编码。
- 客户端把非 2xx 归一为 `X::Rakuish::Sync`（`kind<relay>`）；
  `get-snapshot` 对 404 返回 `Nil`，因为新 origin 本来就可以没有快照。
- 服务端把非法请求归一为 400，未知路由 404，方法不匹配 405。

## 4. 关键边界

- **无鉴权**：按 §13.9 的约定，鉴权、TLS 与部署形态留待后续；当前中继
  只适合可信内网 / 本机联调。
- **单进程**：`Relay::Server` 用单线程 accept 循环；`stop` 先置停止标志再
  自连一次唤醒 `accept`（Windows 上从其他线程关闭监听 socket 不会唤醒）。
- **快照用于新设备**：恢复假定 origin 不同，不重建历史 oplog；同一 origin
  的历史仍以本地 oplog 为准。
- **压缩不是数据删除**：只要快照在、`last_seq` 在，增量语义不变。

## 5. 验证

- `t/116-relay.t`（64 条）：append 幂等 / 空洞 / 重复 / origin 不一致 /
  非法 HLC / 未知 kind；read 的 after / limit；origins；快照往返与校验；
  compact 截断与单调；handle 的 404 / 405 / 400；URI 编解码；HTTP 端到端
  （含中文 origin）；stop 与非法 URL。
- `t/117-sync-e2e.t`（34 条）：两台设备离线编辑、字段冲突、删除 / 复活、
  收敛哈希；第三方 origin 经中继复活墓碑；快照上传 / 恢复；压缩后
  「快照 + 增量」接入新设备；origins 与两端 `integrity` 自检。
- 两组测试都在 `DB::SQLite` 缺失时整组 skip。

## 6. 代价

- 中继是无状态的哑管道，运维需要自己保证磁盘、备份与网络可信。
- 压缩由调用方驱动：忘记先传快照就压缩会丢失增量恢复能力，因此顺序必须
  由上层流程约束。
- 快照是全量业务状态，大表的传输与落盘成本由调用方按需安排。
