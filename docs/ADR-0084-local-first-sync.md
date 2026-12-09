# ADR-0084：本地优先同步层（HLC + 字段级 LWW + 删除 LWW）

- **日期**：2026-12-09
- **对象**：`main` @ 1.19.0
- **状态**：已实施（里程碑 1：`Clock` / `Store` / `Journal` / `Merge`；里程碑 2 的中继与快照压缩见 [ADR-0085](ADR-0085-sync-relay-snapshot.md)）
- **输入**：`docs/DESIGN-SYNC.md` §13 的部署修订 —— 本地 SQLite、弱远端、不做中心化权威存储、必须自动字段合并
- **完整设计**：[`DESIGN-SYNC.md`](DESIGN-SYNC.md) §13
- **相关**：[ADR-0069](ADR-0069-rakuish-duckula-boundary.md)（关系代数归 Duckula）、
  [ADR-0080](ADR-0080-no-external-kv-store.md)（不引入外部 KV 存储）
- **影响条款**：V-410

## 1. 问题

`DESIGN-SYNC.md` §2 原本按「中央租约 + Fencing Token」设计：写者唯一性由租约
保证，写请求由 fence 代际号在服务端事务内校验。这套方案要求远端做行级锁、
事务与条件 UPDATE，前提是「有一个足够强的中央权威」。

实际部署正好相反：**远端很弱、没有中心化权威存储、业务数据只该落在各设备本地
SQLite**。在这个前提下，租约心跳与 409 裁决既没有执行点，也把弱机拖进不必要的
复杂度。需要的不是「防陈旧写」，而是**离线可写、联网后自动收敛**。

## 2. 决定

**权威数据只存在各设备本地 SQLite；同步以「每 origin 只追加自己的日志」+
字段级 LWW 合并完成，不引入租约、fence 与人工裁决。**

1. **无中心**：每个 origin 的日志只由它自己的设备追加，因此中继侧天然单写者、
   纯 append，不需要 CAS / 事务 / 租约。中继只存不可变 oplog 段，不存业务状态。
2. **字段是寄存器**：`_field_hlc(tbl, pk, field)` 记录每个字段最后一次生效的
   `hlc + origin`。远端 op 只在该寄存器输给 incoming 时才写入业务列。
3. **比较规则唯一**：

   ```text
   incoming 更新 ⇔ reg 为空
               OR hlc > reg.hlc
               OR (hlc = reg.hlc AND origin > reg.origin)
   ```

   生成端与 apply 端逐字一致，否则交换律与 tie-break 都会破。
4. **删除也走 LWW**：墓碑写入 `_row_del(tbl, pk, hlc, origin)`。一行是否可见由
   「删除寄存器 vs 该行所有字段寄存器」物化而来：

   ```text
   deleted := _row_del 存在
              AND ( _row_del.hlc > maxf
                    OR (_row_del.hlc = maxf AND _row_del.origin > maxf.origin) )
   ```

   晚于墓碑的字段编辑使该行**复活**并保留较新字段值；`_deleted` 因此是
   **物化值**，不再是真值来源。
5. **幂等**：apply 前查 `_applied(origin, seq)`，与业务写同事务；重复 op 直接
   跳过。整批 apply 失败则连同 `_applied` 一起回滚。
6. **HLC 定宽**：18 字符（13 位 Unix 毫秒 + 5 位同毫秒计数），字符串字典序即
   时间全序，比较无需解析；不要求 NTP，也不信任墙钟。
7. **本地写入口唯一**：业务行与 `_oplog` 在同一事务内提交；`seq` 由单行
   `UPDATE ... RETURNING` 分配，保证同一 origin 内连续无空洞；删除只写墓碑。

## 3. 模块划分

```text
Rakuish::Sync::Clock      HLC 生成 / 编码 / 比较 / 观察远端 HLC
Rakuish::Sync::Store      SQLite 连接、WAL、事务、seq、UUIDv7、辅助表
Rakuish::Sync::Journal    字段级 oplog（before / after）与统一写入口
Rakuish::Sync::Merge      _field_hlc / _row_del / _applied + 字段级与删除 LWW + 物化
```

- `Store` 不实现租约、pull / push 或冲突裁决，也不感知业务字段语义；
  `DB::SQLite` 是运行时可选依赖，缺失时抛 `X::Rakuish::Unsupported`。
- `Merge` 的 `apply` 返回 `skipped` / `applied` / `lost` 计数；
  `apply-op` 是单条便捷入口；`snapshot-hash` 给出稳定的业务表摘要，用于
  「任意到达顺序 → 相同终态」的收敛断言。
- `X::Rakuish::Sync` 的 `kind` 区分 `clock` / `store` / `journal` / `merge`，
  与其他模块的异常族保持同一形状。

## 4. 关键边界

- **前提**：参与同步的业务表除主键外，其余列应可空或带默认值 —— 远端 insert
  是逐字段到达的，需要先建出只含主键的壳行再由字段 op 填充。
- **单连接**：`Store` 持有一个 SQLite 连接，按单写者使用；不做连接池。
- **不静默丢数据**：被 LWW 覆盖的旧值写入 `_conflict`，保留可解释性，但不阻塞流程。
- **压缩是必做项**：弱机约束下 oplog 线性膨胀，每 origin 需定期生成快照并截断
  `seq <= snapshot_seq`；新设备走「快照 + 增量」而非从 `seq = 1` 重放。
- **不做的事**：不实现 `Lease`、不带 fence 的 409 裁决、不做同主键人工裁决 ——
  这些由 LWW 取代。`Relay` 与快照压缩作为里程碑 2 另行落地（ADR-0085）。

## 5. 验证

- `t/114-sync-store.t`（81 条）：事务原子性、HLC 定宽 / 单调 / 可比较、
  字段级 before / after、seq 连续无空洞、本地 oplog 无孤儿行。
- `t/115-sync-merge.t`（32 条）：字段级 LWW、较旧 op 丢弃、幂等、
  同 HLC 按 origin 字典序 tie-break、墓碑 / 复活、正逆序终态一致、
  批量 apply 原子性、与 `Journal` 互通且 integrity 无孤儿行。
- 两组测试都在 `DB::SQLite` 缺失时整组 skip，不把可选依赖变成硬前提。
- 里程碑 2 的端到端验收见 ADR-0085：`t/116-relay.t`（64 条，中继与快照/压缩）
  与 `t/117-sync-e2e.t`（34 条，两设备收敛 + 快照接入 + 压缩后增量）。

## 6. 代价

- 需要维护四张辅助表与一条物化规则；业务写入必须统一经过 `Journal`，
  绕过它就等于绕过同步事实。
- LWW 只保证收敛，不保证业务语义正确：同字段并发编辑总有一方被覆盖，
  解释成本落在 `_conflict` 与 HLC / origin 上。
- 中继不存业务状态、不做裁决，只按 origin 追加不可变日志；压缩阈值、鉴权与
  部署形态留待后续讨论（里程碑 2 已完成 Relay 与快照压缩本身）。
