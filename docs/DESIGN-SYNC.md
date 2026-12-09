# 本地优先双向同步设计（单写者锁模型）

> 状态：设计稿（里程碑 1、2 已实施：`Clock` / `Store` / `Journal` / `Merge` /
> `Relay` / `Relay::Server` / `Snapshot`）· 日期：2026-12-09 · 目标版本：1.19.0 起
>
> 本文定义一套引擎无关的本地优先（local-first）双向同步机制：本地用 SQLite
> 承载可写副本，离线可完整读写；联网后通过「租约 + Fencing Token」的单写者
> 协议，把本地变更日志按序上行，并把远端变更增量下行，最终收敛到一致状态。
>
> **本文只描述设计，不代表已实现**。落地前的环境前提见 §11，与现有
> `Rakuish::Data::Engine::SQLite` 的衔接见 §12。
>
> **部署修订（2026-12-09）**：面向「本地 SQLite + 弱远端 + 不做中心化权威
> 存储 + 字段级自动合并」的实际部署，见 **§13**。§13 以「字段级 LWW + 哑
> HTTP 中继」取代 §2（租约/fence）、§5.3（同主键人工裁决）、§6.2（409 裁决）
> 与 §12.2 的模块清单在本部署模式下的行为；§1 目标、§3 本地结构、§4 铁律、
> §7 演进路径、§8 验证清单仍然有效。

## 摘要

三句话概括核心决策：

1. **写者唯一性由租约保证，写请求合法性由 fence 代际号保证**。fence 单调递增，
   服务端在写事务内校验，不匹配即 409，从机制上排除「陈旧写覆盖新数据」。
2. **本地写入与变更日志写入同一个事务**，日志按「字段级 + before/after」粒度
   记录，从第一天起就为多人演进留好地基。
3. **删除只做墓碑软删，冲突不做静默覆盖**，被拒绝的本地变更导出为 patch 交由
   用户裁决，全过程可审计、可重放。

一致性目标是**最终收敛 + 冲突可解释 + 过程可审计**，明确不追求强一致，
也不引入分布式事务。

---

## 1. 定位与前提

### 1.1 设计约束

| 约束 | 取值 | 说明 |
|---|---|---|
| 部署形态 | 本地 SQLite（应用内嵌） | 无服务端数据库依赖；SQLite 是可选的运行时能力 |
| 写者模型 | 单写者（租约 + fence） | 多副本轮流持有写权，不并行写同一 scope |
| 一致性 | 最终收敛 | 不追求强一致，不引入分布式事务 |
| 时钟 | HLC | 不要求 NTP，不信任墙钟 |
| 删除 | 墓碑软删 | 业务代码禁止物理 `DELETE` |
| 冲突 | 人工裁决 | 不静默覆盖，导出 patch |
| 传输 | 增量 change_log + 游标 | 按单调 `version` 拉取，按 `seq` 推送 |
| 单字段大小 | ≤ 64 KB | 超出走附件表，只同步引用键 |
| 引擎 | 关系库即可 | 需要主键/唯一约束、事务、行级写串行化 |
| 扩展依赖 | 不依赖 SQLite Session | 主链路零扩展；Session 仅作可选兜底 |

### 1.2 一致性目标

| 目标 | 含义 | 明确不保证 |
|---|---|---|
| 最终收敛 | 无新写入后，所有副本收敛到相同状态 | 任意时刻状态相同 |
| 冲突可解释 | 冲突能给出 before/after、来源与原因 | 自动合并的业务语义正确 |
| 过程可审计 | 每次写入可追溯到 origin / seq / hlc | 强一致读、跨表原子可见 |

这三个目标直接决定两条不可退让的红线：**上行写必须带 fence、
日志粒度必须是字段级**。前者防陈旧写，后者防未来重构。

### 1.3 术语与标识

| 术语 | 含义 |
|---|---|
| scope | 同步域（如 `db:main`），租约与 fence 的作用范围 |
| holder | 租约持有者标识（设备 + 进程），同一时刻最多一个 |
| fence | 服务端授予的持有代际号，单调递增；写请求必须精确匹配 |
| lease | 有 TTL 的持有权；到期后可被他人抢占 |
| origin | 副本标识，客户端生成，稳定不变 |
| seq | origin 内单调递增的写入序号，从 1 开始、无空洞 |
| hlc | 18 字符定宽混合逻辑时钟，负责排序 |
| oplog | 本地变更日志，字段级、含 before/after |
| tombstone | 墓碑：`_deleted = 1`，表达「已删除」这一可同步事实 |
| version | 远端全局单调的变更版本号，逐行分配 |
| watermark | `sync_watermark(origin, last_seq)`，已知副本的处理进度 |
| canonical_hash | 对规范化行内容计算的摘要，用于收敛断言 |

---

## 2. 单写者租约（Lease + Fencing Token）模型

### 2.1 远端租约表

租约表存放于远端数据库，由所有副本共享：

```sql
CREATE TABLE sync_lease (
  scope      TEXT        PRIMARY KEY,
  holder     TEXT        NOT NULL,
  fence      BIGINT      NOT NULL DEFAULT 0,
  expires_at TIMESTAMPTZ NOT NULL
);
```

其他引擎按同语义改写，均需具备主键/唯一约束与事务。

### 2.2 获取与续约：条件 UPDATE 实现 CAS

获取和续约合并为同一条语句，靠 `WHERE` 条件区分两种情形：

```sql
-- 获取 / 续约 / 抢占三合一
UPDATE sync_lease
   SET holder     = :me,
       fence      = fence + 1,
       expires_at = :now + :ttl          -- 服务端当前时间 + TTL，如 60 秒
 WHERE scope = :scope
   AND (holder = :me OR expires_at <= :now);
```

判定规则：

- **受影响行数 = 1** → 抢占或续约成功，读回 `fence` 作为本次会话的代际号。
  续约也 `+1` 是刻意的：把每次续约视为新的持有代际，续约之前发出的写请求
  自然携带旧 fence 而失效。
- **受影响行数 = 0** → 未获得租约（holder 是别人且未过期）。进入只读待命：
  本地读写照常（本地优先不因此阻塞），但不发送上行。
- **行不存在** → 首次部署，先 `INSERT` 初始化（`fence = 1, holder = :me`），
  受主键约束保护，并发插入只有一方成功。

并发正确性的三点要求：

1. **不要「先查后改」**。判定依据只能是 `UPDATE` 的受影响行数
   （SQLite `changes()` / PG `rowCount`）。
2. **依赖同一行的写串行化**。主流行级锁引擎会对同一行的并发 `UPDATE` 串行
   执行并重新评估 `WHERE`，两个抢占者只有一个成功。不具备该语义的引擎
   （部分分析型/云数仓）不适用本方案。
3. **`expires_at` 只能由服务端时钟计算**。客户端传入时间会让租约时长失去意义。

### 2.3 上行写请求的 fence 校验

客户端每次 push 都携带 `(scope, holder, fence)`。服务端必须在**同一个写事务**
内完成校验与写入：

```sql
BEGIN;
  -- 步骤 1：取租约行的锁并校验（两种写法任选）
  --   a) SELECT holder, fence FROM sync_lease WHERE scope = :scope FOR UPDATE;
  --   b) UPDATE sync_lease SET holder = holder WHERE scope = :scope
  --        AND holder = :holder AND fence = :fence;   -- 受影响行数 = 0 即失败
  IF 未取到行 OR holder <> :holder OR fence <> :fence THEN
      ROLLBACK;
      RETURN 409 { code: "STALE_FENCE",
                   current_fence: <库中当前值>,
                   current_holder: <库中当前值> };
  END IF;

  -- 步骤 2：逐条幂等 apply（见 §5.4）
  -- 步骤 3：分配 version、写入 change_log
COMMIT;
```

校验语义有三处必须写死：

1. **校验与写入必须同事务**。先校验、提交、再另开事务写入，中间存在被抢占的
   窗口，fence 全部失去意义。
2. **只比 `holder` 与 `fence`，不要求 `expires_at > now()`**。二者同时匹配
   说明这一代持有权从未被接管，此时租约即使刚过期也仍安全。强制要求未过期
   会误拒「刚过期但无人抢」的请求，迫使客户端重取租约（fence 变大）→ 全量
   重拉，只为规避一个不存在的风险。
3. **409 必须回传库中当前 `fence`**。客户端据此区分「网络重放的旧请求」与
   「自己确实被抢占」：`current_fence > my_fence` 即被抢占。

### 2.4 为什么必须用 fence 代际号，而不是时间戳

用「客户端时间戳 / 服务器时间戳」做陈旧写检测，在以下场景都会失败：

| 场景 | 时间戳判定的问题 |
|---|---|
| 客户端时钟回拨 | 新写看起来比旧写还旧，被误拒或误接受 |
| 客户端时钟超前 | 旧设备的写因时间戳更大而覆盖新数据 |
| 请求延迟 / 重放 | 旧请求晚到，时间戳仍可能「更大」 |
| 服务端时间精度不足 | 同毫秒内多次写无法区分先后 |

fence 不受上述影响：它是服务端在授予持有权时分配的整数，只增不减，与任何
时钟无关。它表达的不是「什么时候写的」，而是「写的时候我是第几代持有者」，
这是因果上可判定的事实。服务端只需一次整数相等比较，就能挡掉上一代持有者
遗留的、迟到的、重放的请求。

**职责边界**：fence 解决「谁有权写」，不解决「两个合法写者的写入如何排序」。
后者由 HLC 承担（§3.6）。fence 管互斥，HLC 管顺序。

### 2.5 边界情形处理

| 情形 | 处理 |
|---|---|
| 租约行不存在 | `INSERT` 初始化 `fence = 1`；主键冲突则退回条件 `UPDATE` |
| 续约与写并发 | 续约使 `fence + 1`，此前发出的写请求必然 409 |
| 服务端时钟回拨 | 只影响 `expires_at`，不影响 fence；租约可能提前/延后到期 |
| 同一 holder 进程重启 | 允许按 holder 续约，fence + 1，旧进程请求失效 |
| 长时间无写但有心跳 | 正常续约，fence 持续递增 |
| 心跳停止 | TTL 到期后可被他人抢占 |
| 网络分区 | 本地可写、上行暂停；恢复后先 pull 再 push |
| 409 被抢占 | 冻结 ops → 重取租约 → 重拉 → 用户裁决（§6.2） |
| 多 scope | 每个 scope 独立租约与 fence，互不影响 |

---

## 3. 本地数据结构（SQLite 完整 DDL）

### 3.1 命名与全局约定

- 所有同步辅助列与辅助表以 `_` 前缀命名，业务表名与业务列名禁止使用 `_` 前缀。
- 业务主键必须是客户端可生成的稳定标识（推荐 UUIDv7 文本），禁止自增整数。
- 本地库开启 `PRAGMA journal_mode = WAL;`；`PRAGMA foreign_keys = ON;` 由应用层按需设置。
- 时间一律存 UTC，展示层再转时区。

### 3.2 业务表附加列

以 `note` 表为例：

```sql
CREATE TABLE note (
  id       TEXT    PRIMARY KEY,              -- 客户端生成 UUIDv7
  title    TEXT    NOT NULL,
  body     TEXT,
  -- ↓ 同步附加列（每张业务表都必须有，含义相同）
  _hlc     TEXT    NOT NULL DEFAULT '',      -- 该行最后一次写入的 HLC，18 字符定宽
  _origin  TEXT    NOT NULL DEFAULT '',      -- 该行最后一次写入的来源副本
  _seq     INTEGER NOT NULL DEFAULT 0,       -- 该行最后一次写入的来源序号
  _deleted INTEGER NOT NULL DEFAULT 0
           CHECK (_deleted IN (0, 1))        -- 墓碑标记，1 = 已删除
);

CREATE INDEX idx_note_alive ON note(_deleted);
CREATE INDEX idx_note_hlc   ON note(_hlc);
```

- `_hlc/_origin/_seq` 共同构成「行级最后写入者」的三元证据；仅靠 `_hlc`
  不足以排序，必须保留 `_origin` 做最终 tie-break。
- `_deleted` 只允许 0/1，物理清理由墓碑水位机制统一处理（§4.3），业务代码
  不得直接 `DELETE`。

### 3.3 变更日志表 `_oplog`

全系统的核心表，一次本地写入产生若干行（字段级）：

```sql
CREATE TABLE _oplog (
  op_id    TEXT    PRIMARY KEY,              -- UUIDv7，全局唯一，含时间前缀
  origin   TEXT    NOT NULL,                 -- 产生该 op 的副本
  seq      INTEGER NOT NULL,                 -- origin 内单调递增，从 1 开始、无空洞
  txn      TEXT    NOT NULL,                 -- 本地事务标识，同事务多行共享
  hlc      TEXT    NOT NULL,                 -- 18 字符定宽 HLC
  tbl      TEXT    NOT NULL,                 -- 业务表名
  pk       TEXT    NOT NULL,                 -- 业务主键值
  kind     TEXT    NOT NULL
           CHECK (kind IN ('insert', 'update', 'delete')),
  field    TEXT,                             -- 字段名；NULL 表示整行操作
  val      TEXT,                             -- after 值（序列化文本）
  prev     TEXT,                             -- before 值（序列化文本），首次插入为 NULL
  applied  INTEGER NOT NULL DEFAULT 0
           CHECK (applied IN (0, 1)),        -- 0 = 未确认上行，1 = 服务端已确认
  UNIQUE (origin, seq)                       -- 上行幂等键
);

CREATE INDEX idx_oplog_pending ON _oplog(origin, seq) WHERE applied = 0;
CREATE INDEX idx_oplog_pk      ON _oplog(tbl, pk, applied);
CREATE INDEX idx_oplog_txn     ON _oplog(txn);
```

关键取舍：

- `seq` 是行级而非事务级：一个本地事务写 3 个字段就占 3 个 seq。push 可按
  seq 断点续传，服务端返回 `last_seq` 即可批量确认。
- `op_id` 用 UUIDv7：前 48 位是毫秒时间戳，天然按生成时间有序，且可离线生成。
- `prev` 不可省：它是「冲突可解释」与「patch 可裁决」的物理基础。
- `val` / `prev` 存文本序列化（推荐 JSON 标量），同步层不感知业务类型；
  apply 时必须做显式类型还原与校验。
- 不支持大对象内联；单字段序列化建议上限 64 KB。

### 3.4 同步状态表 `_sync_state`

```sql
CREATE TABLE _sync_state (
  id                  INTEGER PRIMARY KEY CHECK (id = 1),  -- 单行表
  origin              TEXT    NOT NULL,         -- 本副本 origin
  holder              TEXT    NOT NULL DEFAULT '',
  base_fence          INTEGER NOT NULL DEFAULT 0,  -- 当前持有 fence；0 = 从未获取
  lease_expires_at    INTEGER NOT NULL DEFAULT 0,  -- 本地记录的到期（Unix 秒）
  last_local_seq      INTEGER NOT NULL DEFAULT 0,  -- 本地 seq 分配器（只增）
  last_pushed_seq     INTEGER NOT NULL DEFAULT 0,  -- 已确认上行的最大 seq
  last_pulled_version INTEGER NOT NULL DEFAULT 0,  -- 已应用的最大远端 version
  schema_version      INTEGER NOT NULL DEFAULT 1,  -- 本地 schema 版本
  updated_at          INTEGER NOT NULL DEFAULT 0
);

INSERT INTO _sync_state (id, origin) VALUES (1, '');
```

- `id = 1` 的单行约束用 `CHECK` 强制，防止多行导致状态错乱。
- `last_pulled_version` 与 `last_pushed_seq` 必须在各自完成后单独提交，且只能
  单调前进，任何情况下不得回退。

### 3.5 冲突暂存表 `_conflict`

```sql
CREATE TABLE _conflict (
  conflict_id  TEXT    PRIMARY KEY,        -- UUIDv7
  created_at   INTEGER NOT NULL,
  origin       TEXT    NOT NULL,
  from_seq     INTEGER NOT NULL,           -- 涉及的 op 序号区间
  to_seq       INTEGER NOT NULL,
  reason       TEXT    NOT NULL,           -- 'stale_fence' | 'same_pk_dirty'
  remote_fence INTEGER NOT NULL DEFAULT 0, -- 拒绝时的服务端 fence
  patch        TEXT    NOT NULL,           -- JSON：完整 ops 数组（含 before/after）
  resolved     INTEGER NOT NULL DEFAULT 0  -- 0 = 待裁决
);
```

### 3.6 HLC 编码与排序规则

HLC 编码为 18 字符定宽字符串：

```text
前 13 位：物理毫秒（Unix epoch 毫秒，零填充，不足位左补 0）
后  5 位：同毫秒内的逻辑计数器（零填充，上限 99999）
例：0001754701234 00007   → "000175470123400007"
```

生成规则：

1. 读本地墙钟 `wall = now_ms`。
2. 若 `wall > last_phys`，则 `phys = wall`，`counter = 0`。
3. 否则 `phys = last_phys`，`counter += 1`（溢出则等待下一毫秒）。
4. 接收远端 `hlc_remote` 时执行 `last_phys = max(last_phys, hlc_remote.phys)`。

排序规则（用于 LWW 判定）：

```text
compare(a, b):
  1) a.hlc 与 b.hlc 按字符串字典序比较（定宽编码，字典序即全序）
  2) 相等时，比较 a.origin 与 b.origin 的字典序
  → 结果稳定、可复现、不依赖任何运行时状态
```

第 2 步的 tie-break 必须存在：两个 origin 完全可能产生相同的物理毫秒与
计数器，缺了 origin 比较会出现「谁先算谁赢」的不确定性，直接摧毁收敛性。

### 3.7 事务化写入模板

所有业务写入必须套用同一模板（以 `note` 字段更新为例）：

```sql
BEGIN IMMEDIATE;

-- 1) 取下一个 seq（同一 origin 内单调，靠单行 UPDATE 保证）
UPDATE _sync_state SET last_local_seq = last_local_seq + 1
 WHERE id = 1
 RETURNING last_local_seq;   -- SQLite 3.35+；低版本用 SELECT + UPDATE 同事务

-- 2) 写业务行（含同步附加列）
UPDATE note
   SET title = :new_title, _hlc = :hlc, _origin = :origin, _seq = :seq
 WHERE id = :pk;

-- 3) 同一事务内写变更日志（每个被修改字段一行）
INSERT INTO _oplog (op_id, origin, seq, txn, hlc, tbl, pk, kind, field, val, prev)
VALUES (:op_id, :origin, :seq, :txn, :hlc, 'note', :pk, 'update', 'title', :new_title, :old_title);

COMMIT;
```

要点：

- **`BEGIN IMMEDIATE`**：立即取得写锁，避免读事务升级写事务时失败重试。
- 低版本 SQLite 不支持 `RETURNING` 时，用同事务内 `SELECT` + `UPDATE`，
  语义等价。
- **步骤 2 与 3 的 `prev` 必须来自同一次读取**：在事务内先 `SELECT` 旧值再
  `UPDATE`，不能在事务外读旧值。

---

## 4. 四条铁律

### 4.1 铁律一：op log 写入与业务写必须在同一个本地事务内

业务表变更与其对应的 `_oplog` 行，要么一起提交，要么一起回滚。不允许
「先改数据，后台异步补日志」。

**理由**：这是「改了必有记录」的唯一保证。异步补日志会在崩溃、断电、强杀时
留下「数据已变、日志为空」的状态。同步层看到的只是「这条数据从来没变过」，
于是本地修改永远不会上行，而用户以为已经同步；下一次 pull 还会用远端旧值
覆盖它。

**验证**：注入「业务 UPDATE 之后、提交之前 kill 进程」，重启后校验只有两种
合法组合：业务未变且无日志，或业务已变且有对应日志。

### 4.2 铁律二：每次上行必须带 fence，服务端 CAS 校验，绝不做无条件写入

push 请求体必须包含 `(scope, holder, fence)`；服务端在**同一写事务内**校验，
不通过前不得写入任何业务数据；不存在「跳过校验」的内部通道或管理接口。

**理由**：fence 是唯一能拦住陈旧写的机制。一旦留下无条件写入的旁路，它会
变成数据修复脚本、批量导入的默认做法，最终所有人绕过协议。同时无条件写入会
使 409 失去权威性，客户端再也无法判断「我是否被抢占」。

**验证**：构造 `fence = 当前值 - 1` 的请求，断言 409 且业务表零变更、
`change_log` 零新增；再断言代码库中不存在仅按 `scope` 或 `pk` 直接写入业务表
的路径。

### 4.3 铁律三：删除必须用墓碑软删，禁止硬删

删除写为 `_deleted = 1` 并记录 `kind = 'delete'` 的 op；业务代码与同步代码均
不得对业务表执行物理 `DELETE`。

**理由**：双向同步中硬删不可表达。副本 A 物理删除后，副本 B 无法区分「被删除」
与「还没收到」，pull 时要么把删除撤销（幽灵复活），要么把本地副本当新数据
推上去。

**墓碑清理条件（必须同时满足）**：

1. 该墓碑的删除 op 已被所有已知且活跃的 origin 处理完毕
   （对每个 `o`，`sync_watermark(o).last_seq >= 该 op 的 seq`）；
2. 该墓碑已存在超过保留期（建议不少于 30 天）；
3. 该行没有任何未处理的冲突记录。

清理依赖 `sync_watermark(origin, last_seq, last_seen_at)` 表。已知死角：设备
离线超过保留期并被标记退役后墓碑被清理，若它重新上线，本地旧行会复活。
对策是 `origin_registry(origin, status, last_seen_at)`：退役设备重新上线必须走
重新注册（清空本地副本并从远端全量重建），并在客户端识别到「本 origin 已被
标记退役」时强制触发。

### 4.4 铁律四：op log 从第一天起就按「字段级 + before/after」粒度记录

即使当前是单人模式、字段级信息暂时没有消费者，`_oplog` 也必须逐字段记录
`field / val / prev`，不得只记录「整行已变更」。

**理由**：这是未来平滑升级到多人模式的唯一保险。整行粒度会让两个人分别改
标题和正文也被判为冲突；没有 before 值则无法生成可读 diff 与可回放 patch，
且历史 before 值无法补录，只能全量重做迁移。字段级日志存储代价很小，补录
代价是重建整个变更历史。

**验证**：代码评审强制检查任何写业务表的路径是否整行写日志；抽查历史日志，
断言每条 update 的 `field` 非空且 `prev` 有值（首次插入除外）。

---

## 5. 同步流程（三轮）

### 5.1 总览

一轮同步固定为 **pull → merge → push**，顺序不可调整（先拉后推，才能在上行前
知道自己是否已被抢占、基线是否已变）：

```text
[获取/续约租约] → fence = N
      ↓
[1] pull  : 从 last_pulled_version 起，增量拉取远端变更
      ↓
[2] merge : 逐条判定 apply / 冲突
      ↓
[3] push  : 按 seq 升序推 oplog，携带 fence = N
      ↓
   成功 → 更新 last_pulled_version / last_pushed_seq，结束
   409  → 降级处理（§6.2），本轮终止
```

若当前无租约（`base_fence = 0` 或已过期被抢占），跳过 pull 与 push 的写路径，
只允许 read-only 的 pull 用于展示（可选），不得推送。

### 5.2 pull：按远端单调 commit version 增量拉取

远端维护全局单调计数器 `sync_seq(value)` 与变更流水表：

```sql
CREATE TABLE sync_change_log (
  version   BIGINT   PRIMARY KEY,   -- 全局单调，每个变更行一个
  tbl       TEXT     NOT NULL,
  pk        TEXT     NOT NULL,
  kind      TEXT     NOT NULL,       -- insert / update / delete
  field     TEXT,                    -- NULL 表示整行
  val       TEXT,
  prev      TEXT,
  hlc       TEXT     NOT NULL,
  origin    TEXT     NOT NULL,
  seq       BIGINT   NOT NULL,
  txn       TEXT
);
CREATE INDEX idx_change_log_version ON sync_change_log(version);
```

拉取语句：

```sql
SELECT version, tbl, pk, kind, field, val, prev, hlc, origin, seq
  FROM sync_change_log
 WHERE version > :last_pulled_version
 ORDER BY version ASC
 LIMIT :batch;                      -- 建议 200~500
```

三条实现约束：

1. **version 必须逐行分配**，不能「每事务一个号」。同一 version 的多行被切在
   两页时，用「最后一行 version」作游标会漏行。写事务内一次性取 N 个连续号
   （`value = value + N`），逐行分配。
2. **兜底全量重建**：`last_pulled_version` 落后于远端清理水位时，不能增量拉取，
   必须全量快照重建，并把 `base_fence` 清零重新获取租约。
3. **pull 不校验 fence**：拉取是只读操作；但应用受 merge 规则约束，不能无脑
   覆盖本地待推数据。

### 5.3 merge：逐条判定 apply 或冲突

对 pull 到的一批变更，按 `(tbl, pk)` 分组后逐组判定：

| 本地状态 | 远侧变更 | 处理 |
|---|---|---|
| 无该行 | insert / update | 直接 apply |
| 无该行 | delete | 记为墓碑（幂等跳过） |
| 有该行、无待推 op | 任意 | 按 LWW 比较后 apply |
| 有该行、有待推 op | 任意 | 判 `same_pk_dirty`，进 `_conflict` |
| 本地墓碑、无待推 op | 任意 | 按 LWW 比较后 apply |
| 本地墓碑、有待推 op | 任意 | 判冲突，不自动复活 |

apply 的写入口必须带 LWW 保护，而不是无条件覆盖：

```sql
-- 仅当远端事件更新时才应用，保证重放幂等
UPDATE note
   SET title = :val, _hlc = :hlc, _origin = :origin, _seq = :seq
 WHERE id = :pk
   AND ( _hlc < :hlc
      OR (_hlc = :hlc AND _origin < :origin) );   -- 与 emit 端 tie-break 严格一致
-- 受影响行数 = 0 表示本地已更新或相同，属于正常跳过
```

**为什么「同主键即冲突」而不做字段级自动合并**：A 改价格、B 删除整行，两个
变更作用在不同「字段」，机械合并会得到「一行被标记删除但价格是新的」这种
语义上不成立的状态。缺乏业务语义时，自动合并风险高于收益。

**可选放宽项（默认关闭）**：同一主键上的待推字段集合与远端字段集合完全不相交，
且都不是 `kind = 'delete'` 时，允许分别保留。需业务方签字，开启后必须写
`_conflict.reason = 'auto_merged'` 以便审计。

### 5.4 push：按 seq 顺序推送，服务端幂等 apply

客户端请求体：

```json
{
  "scope": "db:main",
  "holder": "dev_A:pid_2311",
  "fence": 17,
  "last_pulled_version": 88213,
  "schema_version": 1,
  "ops": [
    {"op_id": "0193...", "origin": "dev_A", "seq": 1041,
     "hlc": "000175470123400007", "txn": "t_01",
     "tbl": "note", "pk": "n_01", "kind": "update", "field": "title",
     "val": "\"新标题\"", "prev": "\"旧标题\""}
  ]
}
```

服务端在事务内完成（接 §2.3 的 fence 校验）：

```text
FOR op IN ops ORDER BY seq ASC:
    -- a) 幂等：已应用过的直接跳过
    IF EXISTS (SELECT 1 FROM sync_applied WHERE origin = op.origin AND seq = op.seq):
        CONTINUE;

    -- b) 应用（field 级）
    IF op.kind = 'insert' / 'update' THEN
        UPSERT 业务行，写入 op.val 到 op.field，更新 _hlc/_origin/_seq
    ELSIF op.kind = 'delete' THEN
        置 _deleted = 1，更新 _hlc/_origin/_seq

    -- c) 记录已应用（与 b 同事务，缺一不可）
    INSERT INTO sync_applied (origin, seq, applied_at) VALUES (op.origin, op.seq, :now);

    -- d) 分配 version 并写 change_log，供其他副本拉取
    v := nextval(sync_seq);
    INSERT INTO sync_change_log (version, ...) VALUES (v, ...);
END FOR
```

返回体：

```json
{"last_seq": 1041, "last_version": 88237, "fence": 17}
```

要点：

- `sync_applied(origin, seq)` 的唯一约束是幂等基石，必须与业务写入同事务。
- **服务端不做冲突判定**。服务端只负责「在当前合法写者下按序应用」，冲突判定
  全部前置在客户端 merge。这是单写者模型的关键简化。
- 批量返回 `last_seq`，客户端据此把 `seq <= last_seq` 的本地日志标记
  `applied = 1`。
- 批次上限建议 ≤ 200 ops 或 ≤ 512 KB，取先到者；超大批次会拉长持锁时间，
  增加租约到期风险。同一 `txn` 的 ops 不得拆到两批。

### 5.5 失败与重试策略

| 失败 | 重试 | 说明 |
|---|---|---|
| 网络错误 / 超时 | 指数退避（1s→2s→…→30s，带抖动） | 幂等键保证重复 push 安全 |
| 429 / 5xx | 退避重试 | 遵循 `Retry-After` |
| 409 `STALE_FENCE` | 不自动重试 | 进入 §6.2 |
| 426 `UPGRADE_REQUIRED` | 不重试 | 停止同步，提示升级 |
| 401 / 403 | 不重试 | 提示重新授权 |
| 批次过大 | 拆批 | 同一 txn 不拆 |
| 服务端部分应用 | 事务回滚 | 客户端按 `last_seq` 续传 |

---

## 6. 离线与分叉处理

### 6.1 离线宽限期

租约 TTL 建议 60 秒，续约心跳 20 秒一次。本地据此定义四个状态，供 UI 提示
（但不阻断本地写入）：

| 状态 | 判定 | 行为 |
|---|---|---|
| `online` | 心跳成功且 fence 有效 | 正常 pull / merge / push |
| `grace` | 最近心跳在 TTL 内但当前失败 | 继续本地写，暂停上行；不立即重取租约 |
| `offline` | 超过 TTL 但未确认被抢占 | 本地写，暂停上行；继续尝试续约 |
| `revoked` | 409 且 `current_fence > my_fence` | 停止推送，冻结冲突，重取租约 |

宽限期的意义：区分「网络抖动」与「真正离线」，避免每次抖动都触发重取租约
（fence 跳变 → 可能不必要的重拉）。宽限期内本地写入完全不受影响——同步状态
永远不能成为写入的阻塞条件。

### 6.2 上行被 409 拒绝时不得静默覆盖

拿到 409 且 `current_fence > my_fence`，说明另一台设备已接管写权并可能已写入。
此时禁止任何形式的自动处理：

- **禁止自动重试**：会用新 fence 把旧变更强推上去，等于用过期意图覆盖他人成果。
- **禁止自动丢弃本地改动**：用户离线数小时的内容会无声消失。
- **禁止自动拉取覆盖**：同上，只是方向相反。

正确流程：

1. **冻结**：把本轮涉及的 ops 原样写入 `_conflict`
   （`reason='stale_fence', remote_fence, patch=JSON`）。
2. **保留**：这些 op 留在 `_oplog` 且 `applied=0`，但标记为冲突状态，不再进入
   push 队列。
3. **重取**：重新获取租约，fence 变为新值。
4. **重拉**：从 `last_pulled_version` 增量 pull + merge（本地冲突行不含未推 op，
   可直接 apply 远端值）。
5. **裁决**：向用户呈现冲突清单。

用户可选的两条裁决路径：

| 路径 | 语义 | 前提 |
|---|---|---|
| 基于最新数据重放 | 以最新基线重新表达用户意图 | `prev` 与远端现值相等时可直接重放；否则需人工确认 |
| 放弃本地变更 | 保留远端值，导出 patch 存档 | 用户明确选择 |

「基于最新数据重放」的关键：不是把旧 op 再推一遍，而是以最新基线为起点重新
表达意图。判定依据是 `prev` 是否仍与远端现值相等——这是 before/after 粒度
带来的直接收益。

导出 patch 格式：

```json
{
  "conflict_id": "0193a1...",
  "reason": "stale_fence",
  "detected_at": "2026-12-09T10:12:33Z",
  "local_fence": 17,
  "remote_fence": 18,
  "ops": [
    {"tbl": "note", "pk": "n_01", "field": "title",
     "before": "旧标题", "after": "新标题", "hlc": "000175470123400007"}
  ]
}
```

### 6.3 崩溃恢复

| 崩溃点 | 重启后的恢复 | 依据 |
|---|---|---|
| 本地事务提交前 | 业务与日志都回滚 | 同事务（铁律一） |
| 本地提交后、push 前 | `oplog.applied=0`，继续推 | 幂等 |
| push 已发、响应丢失 | 重推，服务端按 `(origin, seq)` 去重 | `sync_applied` 唯一键 |
| pull apply 中途 | 从 `last_pulled_version` 重放 | version 单调 + LWW |
| 游标更新前 | 重复 apply，结果不变 | LWW 幂等 |

pull 侧可安全重放的前提：apply 语句带 `_hlc` 比较，同一远端事件应用两次，
第二次受影响行数为 0。这要求 emit 端与 apply 端的 tie-break 规则严格一致，
属于必须单元测试覆盖的不变量。

---

## 7. 多人演进路径：不换地基，只换锁粒度

### 7.1 三阶段对照

| 阶段 | 写者 | 冲突处理 | oplog 要求 |
|---|---|---|---|
| 一：单人 | 单写者 | 无 | 字段级（为未来预留） |
| 二：多人轮流 | 租约单写者 | 409 + patch 裁决 | 字段级 |
| 三：并行编辑 | 多写者 / 字段级 | 字段级 LWW，必要时局部 CRDT | 字段级 + 可选字段 HLC |

每一阶段都不修改 `_oplog` 结构，也不修改上传请求格式。

### 7.2 为什么现有 oplog 无需重构

逐条对照阶段三所需的全部输入：

| 阶段三需要 | 现有 oplog / 业务表是否具备 |
|---|---|
| 谁改了哪个字段 | `field` |
| 改前 / 改后 | `prev` / `val` |
| 何时改 | `hlc` |
| 哪个副本 | `origin` |
| 顺序 | `seq` |
| 事务边界 | `txn` |
| 行级最后写入者 | 业务表 `_hlc` / `_origin` / `_seq` |

唯一需要补的是「字段级 HLC 的存储」。推荐从历史 `_oplog` 重建：按
`(tbl, pk, field)` 分组取最大 HLC 即可回填。这正是「字段级日志从第一天就
记录」的兑现点。

### 7.3 为什么不是「直接从 CRDT 起步」

CRDT 解决的是「多写者并发合并」。当前真正的问题是「如何确保陈旧写不覆盖新
数据」，用租约 + fence 即可解决，成本低一个数量级。提前引入 CRDT 会让同步层
从现在开始承担「任意并发合并 + 语义正确」的证明负担，而单人阶段没有收益。
等到阶段三，若字段级 LWW 被证明不足，再针对特定字段类型局部引入 CRDT；
那时 `_oplog` 的字段级结构仍是可用输入。

---

## 8. 一致性验证清单

每条都应作为 CI 中的独立测试用例，而不是一次性手工验收。

| 编号 | 断言 |
|---|---|
| C1 | apply 幂等：同一批 ops 应用两次，`canonical_hash` 相同 |
| C2 | 本地事务原子性：业务写与 oplog 写同生共死 |
| C3 | 服务端 fence 校验与写入同事务 |
| C4 | 409 零副作用：业务表与 `change_log` 均无新增 |
| C5 | 游标单调：`last_pulled_version` / `last_pushed_seq` 永不回退 |
| C6 | 崩溃点 1/2 恢复后只有两种合法组合 |
| C7 | pull 重放幂等：重复 apply 结果不变 |
| C8 | 墓碑不复活：删除后各副本最终均为 `_deleted = 1` |
| C9 | 不存在「业务行已变但无对应 oplog」 |
| C10 | HLC 全序：同毫秒并发写按 `(hlc, origin)` 得到确定顺序 |
| C11 | 字段级日志完整：update 的 `field` 非空、`prev` 有值 |
| C12 | seq 无空洞：`origin` 内 seq 连续，`last_pushed_seq` 自洽 |

`canonical_hash` 必须在测试代码中唯一实现、全场景共用，否则「收敛」会退化为
「看起来一样」。

---

## 9. 明确的边界与做不到的事

本节是诚实声明：以下每一项都是已知限制，不是待修 bug。

### 9.1 跨表原子性

**做不到**：本地一个事务改了两张表，同步到远端后不能保证其他副本同时看到两张
表都变了。

**原因**：push 批次在一个服务端事务内提交，同批次内跨表可原子；但批次有上限，
大事务会被拆批，中间状态对外可见。pull 侧逐条 apply，也无法知道「这几条来自
同一个本地事务」。

**缓解**：`_oplog.txn` 记录本地事务标识，同一事务的 ops 永不拆到两批；服务端
在 change_log 保留 `txn`，供展示层合并呈现。做到「可见但不撕裂业务语义」，
做不到「物理原子的多表可见性」。

### 9.2 DDL 不同步

**做不到**：表结构变更不通过同步协议传播。

**规则**：

- 远端引入 `schema_version`（单调整数），push 请求携带本地版本；
- 不匹配时返回 `426 UPGRADE_REQUIRED`，客户端停止同步并提示升级；
- 禁止离线 DDL；必须先在线、先升级所有活跃副本，再切版本号。

### 9.3 部分同步的可见性

**做不到**：同步不是原子的，用户可能看到「一半新一半旧」的界面。

**缓解**：pull 完成后写「同步轮次完成」标记，UI 只在标记存在时刷新受影响的
视图；或对受影响主键集合做一次性重渲染。这是展示层补偿，不是一致性保证。

### 9.4 时钟不可信：必须用 HLC 而非墙钟

**做不到**：假设各副本时钟同步。系统不要求 NTP。

**规则**：所有排序判定只用 HLC。HLC 的物理部分只用于「大致时间感」，绝不用于
冲突裁决。任何同步判定路径出现 `ORDER BY modified_at` 或
`WHERE updated_at >` 即为缺陷。同一物理毫秒超过 99999 次写入时等待下一毫秒
（需有保护分支，不得静默溢出）。

### 9.5 其他明确不支持

| 项 | 说明 |
|---|---|
| 全文检索内容同步 | 只同步结构化字段 |
| 附件 / 二进制内容 | 只同步引用键，内容走附件通道 |
| DDL | 见 §9.2 |
| 跨 scope 事务 | 不支持，scope 之间相互独立 |
| 服务端冲突合并 | 服务端只按序 apply |
| 强一致读 | 最终一致 |
| 时钟同步 | 不要求 NTP |
| 离线 DDL | 禁止 |
| 自动冲突裁决 | 默认关闭，需业务签字 |

---

## 10. 规模估算

以下为工程估算（逻辑单元数 × 复杂度），不是实测数据，用于量级对比与排期参考。

### 10.1 本方案 vs CRDT 方案

| 模块 | 本方案（约） | CRDT 方案（约） |
|---|---|---|
| 变更捕获（写入口 + oplog） | 60 行 | 60 行 |
| 本地日志 / 墓碑 / 状态表 | 200 行 | 300 行 |
| HLC | 80 行 | 80 行 |
| 租约 / fence | 150 行 | 0 行 |
| pull / merge / push | 400 行 | 500 行 |
| 冲突裁决 / patch | 250 行 | 150 行 |
| 测试与夹具 | 600 行 | 1200 行以上 |
| **合计** | **约 1.7k 行** | **约 2.3k 行以上** |

量级差距的来源不在代码行数本身，而在可验证性：单写者模型的正确性可以从
「互斥 + 幂等 + 单调游标」三条性质推导；CRDT 的正确性依赖合并函数的交换律、
结合律、幂等律在业务类型上成立，每新增一个字段类型都要重新论证。

### 10.2 引入 cr-sqlite 的适用边界

**适合**（同时满足）：明确要求多设备实时并行编辑同一行；数据以文本 / 集合 /
计数器为主；团队能审核 changeset 合并语义；能加载原生扩展。

**不适合**（命中任一即坚持本方案）：强业务语义字段（金额、状态机、库存、审批
流）；存在跨表约束；需要过程可审计；部署环境无法加载外部扩展或引擎可能更换。

**结论**：当前阶段（单人、引擎未定、强业务语义数据为主）应实施本方案。等到
阶段三的实际压力出现，再对特定字段类型局部引入 CRDT，并保留 `_oplog` 作为
审计与回放的旁路。

---

## 11. 依赖前提与运行环境实测（2026-12-09）

本章回答一个具体问题：本方案在本地实现时是否依赖 SQLite Session 扩展；
如果依赖，本机现在能不能跑。

标注约定：**[已实测]** 表示在本机实际执行并取得结果；**[需另行确认]** 表示
当前无法验证，不得作为既定行为依赖。

### 11.1 Raku 侧模块状态 [已实测]

| 模块 | 状态 | 证据 / 说明 |
|---|---|---|
| `DB::SQLite` | **未安装** | `use DB::SQLite` 编译报 `Could not find DB::SQLite` |
| `Rakuish::Data::Engine::SQLite` | 代码存在、当前不可用 | 运行时 `require DB::SQLite`，缺模块时抛 `X::Rakuish::Unsupported` |
| `sqlite3` 原生库 | 可用 | `C:\Windows\System32\winsqlite3.dll`，`sqlite3_libversion()` = 3.53.4 |
| Session 扩展 | 不可用 | `sqlite3_compileoption_used('ENABLE_SESSION')` = 0 |

**注意**：`try require DB::SQLite` 失败时返回的是 `Failure`，不是 `Nil`。
用 `=:= Nil` 判断会误报「已加载」，必须以 `use` / `$*REPO.resolve` 或
`try` + 结果检查为准。

**结论**：当前环境中不存在可用的 SQLite 引擎实现。§3 的全部 DDL 与本地事务
在 Raku 侧的落地前提尚未满足（需先 `zef install DB::SQLite`）。

### 11.2 SQLite 原生库可得性 [已实测]

`lib/Rakuish/Data/Engine/SQLite.rakumod` 第 7 行为：

```raku
sub sqlite3_interrupt(Pointer) is native('sqlite3') {*}
```

`native('sqlite3')` 声明的是**运行时解析**的库句柄，不是加载期强绑定。库不可见
时模块本身可以正常加载、`use` 不报错，故障推迟到第一次真正调用该 native 子程序
时才暴露。因此验收标准不能只验证「进程起来了」，必须验证「一次真实的 SQLite
查询成功返回」。

### 11.3 本机可找到的 `sqlite3.dll` 与 Session 支持

全盘常见位置共找到 8 个 `sqlite3.dll`。对其中 4 个来源逐个独立进程做符号探测：

| 版本 | `ENABLE_SESSION_used` | `sqlite3session_*` | `sqlite3_preupdate_hook` | 结论 |
|---|---|---|---|---|
| 3.43.1 | 0 | 不可调用 | 不可调用 | 无 Session |
| 3.45.1 | 0 | 不可调用 | 不可调用 | 无 Session |
| 3.50.4 | 0 | 不可调用 | 不可调用 | 无 Session |
| 3.53.4 | 0 | 不可调用 | 不可调用 | 无 Session |

探测可信性：同一次探测中 `sqlite3_compileoption_used` 可正常调用（返回 YES），
`libversion` 也能取出正确版本号，证明动态库已加载、符号表可查询，因此上面的
NO 是符号确实缺失，而不是探测工具失效。

另有 4 个位置未做符号探测（部分为同版本副本），列为候选但状态未知
**[需另行确认]**。从大小看，1,539,352 字节那一批与 Knowledgebase 探测样本
一致，推测为同一构建产物（同样不带 Session），但推测不能作为结论。

### 11.4 官方口径 [官方明确]

Session 扩展默认关闭。启用方式：

```text
Unix：    ./configure --enable-session
Windows： nmake SESSION=1
手工编译：加 -DSQLITE_ENABLE_SESSION 与 -DSQLITE_ENABLE_PREUPDATE_HOOK
```

依据为 SQLite 官方源码 check-in 注释（"The session extension is disabled by
default..."）。这解释了一个常见误解：SQLite 版本新不等于有 Session。3.53.4
已经相当新，`ENABLE_SESSION_used` 仍为 0。

依赖关系：`sqlite3session_*` 的变更集捕获强依赖 `SQLITE_ENABLE_PREUPDATE_HOOK`，
启用 Session 必须同时打开两个开关。

### 11.5 本机编译能力 [已实测]

| 工具链 | 状态 | 说明 |
|---|---|---|
| MSVC / nmake | 不可用 | 官方推荐的 `nmake SESSION=1` 路径走不通 |
| MinGW gcc | 可用 | 可编译 SQLite amalgamation |
| clang | 可用 | 可编译 SQLite amalgamation |

**结论**：具备自行编译带 Session 的 `sqlite3.dll` 的条件，但必须走 MinGW /
clang 路线。

### 11.6 启用 SQLite Session 扩展的三项前置条件与失败表现

| 条件 | 内容 | 失败表现 |
|---|---|---|
| P1 | `DB::SQLite` 已安装且 `require` 成功 | 模块加载失败 |
| P2 | 带 Session 的 `sqlite3.dll` 位于进程可见路径 | 首次调用报找不到库 / 符号 |
| P3 | 该库确实带 `ENABLE_SESSION` 与 preupdate hook | Session API 不可用 |

三点补充：

- **P1 与 P2/P3 的耦合 [需另行确认]**：`DB::SQLite` 自身是否在加载期用
  `native('sqlite3')` 绑定，本次未实测（模块未安装）。若它是加载期绑定，P2/P3
  缺失会表现为「安装成功但加载失败」；若惰性绑定，则可独立满足。
- **P2 与 P3 不能互相替代**：放一个不带 Session 的库到可见路径只解决 P3 的
  前半句；放一个带 Session 的库到不可见路径等于什么都没做。
- **P3 的实际风险高于表面**：本机 8 个 DLL 分散在多个产品目录。借用别的产品
  目录会得到与宿主产品版本绑定的隐式依赖，在开发机看不出问题，到用户机器上
  会因为对方未安装该产品而整体失效。

### 11.7 判定：同步主链路不依赖 Session 扩展

| 机制 | 是否依赖 Session |
|---|---|
| op log 记录 | 否，应用层写入口生成 |
| HLC 排序 | 否 |
| 墓碑软删 | 否 |
| 单写者 fence | 否 |
| 幂等回放 | 否，`sync_applied` 唯一键 |
| 游标拉取 | 否，`version` 单调 |
| 漏记检测 | 原定用 Session，可用写入口 + 对账替代 |
| 同步后对账 | 原定用 changeset，可用摘要比对替代 |

**明确判定**：同步主链路不依赖 SQLite Session 扩展。Session 的原定角色是
校验与兜底层，用来发现「主链路自己漏了账」，而不是主链路本身。缺少它，方案的
正确性保证不降级（正确性来自 §8 的 12 条断言与 §4 的四条铁律），只损失一层
事后发现能力。

因此：**不因 Session 不可用而对方案做减配**。§10.1 中「变更捕获约 60 行」
本来就是应用层实现，无需修订。

### 11.8 两项原定用途的替代实现

#### 11.8.1 漏记检测（原用途：preupdate hook / changeset 比对）

**替代方案 A（主方案）：写路径统一收口。**

- 所有写操作只允许经由单一入口函数（如 `write_op()`），在同一本地事务内完成
  「业务写入 + `_oplog` 插入 + `_seq` 自增」；
- 业务代码不直接执行 DML（代码审查 + 静态检查约束）；DDL 与批量导入走单独的、
  显式标记「不记日志」的通道；
- 自检靠 C9（无「业务变但无日志」）、C12（seq 空洞）与 C6/C7（崩溃恢复）覆盖。

强度低于 hook：hook 能捕获「绕过入口的写入」，方案 A 只保证「走入口的写入一定
被记录」。这是用架构约束换取零依赖，可接受，因为绕入口写入本身就是代码缺陷。

**替代方案 B（可选补充）：触发器。**

SQLite 触发器不属 Session 扩展，任何构建都可用。可为关键表挂
`AFTER INSERT / AFTER UPDATE / AFTER DELETE` 触发器，直接向 `_oplog` 写行：

```sql
CREATE TRIGGER IF NOT EXISTS trg_note_log_update
AFTER UPDATE ON note
FOR EACH ROW
WHEN OLD._seq IS NOT NEW._seq          -- 避免日志写入自身触发
BEGIN
  INSERT INTO _oplog (op_id, origin, seq, hlc, tbl, pk, kind, field, val, prev, applied)
  VALUES (lower(hex(randomblob(16))), NEW._origin, NEW._seq, NEW._hlc,
          'note', NEW.id, 'update', NULL, NULL, NULL, 0);
END;
```

触发器代价：

| 代价 | 说明 |
|---|---|
| 粒度过粗 | 触发器看不到「哪个字段被业务代码改了」，只能整行记 |
| 递归风险 | 需 `WHEN` 防自触发 |
| 迁移成本 | DDL 变更必须同步更新触发器 |
| 调试困难 | 隐式写入，日志来源不直观 |
| 与入口重复 | 走入口的写入会被记两次，需去重 |

建议：主方案 A 必选；方案 B 仅在「存在确实无法改造的历史写入路径」时对少数
关键表启用。

#### 11.8.2 同步后对账（原用途：changeset 比对）

改为摘要比对，不依赖 Session：

| 层级 | 内容 | 频率 |
|---|---|---|
| L1 | 各表行数 + 聚合指纹 | 每次全量同步后 |
| L2 | 行级 checksum（客户端计算） | 怀疑不一致时 |
| L3 | 差异行定位与 patch | 确认有差异后 |

能力边界 **[需另行确认]**：SQLite 核心不内置 `sha256()` 一类摘要函数。在确认
之前，L2 应采用「服务端只做确定性排序与分页，摘要由客户端计算」，不要把
「SQL 里直接算 hash」写进实现约定。

### 11.9 决策建议

**结论：先按「无 Session」推进，不把 Session 列入当前迭代的依赖项。**

| 阶段 | 动作 |
|---|---|
| 现在 | 按 §3–§5 实现；验收以 §8 的 12 条断言为准 |
| 触发条件 | 出现「确实怀疑漏记、且 L1/L2 对账查不出」的实际案例 |
| 届时 | 再评估自编译带 Session 的二进制，或扩大触发器覆盖 |

自维护二进制的成本清单：

| 项 | 成本 |
|---|---|
| 编译环境 | MinGW / clang |
| 版本升级 | 跟随 SQLite 安全更新重新构建 |
| 签名 / 分发 | Windows 需考虑签名与 DLL 搜索路径 |
| 与 `DB::SQLite` 联调 | 每次升级回归 |
| 32 / 64 位 | 需分别构建与测试 |

权衡：这些成本换来的只是一层「事后发现能力」，而主链路的正确性已有 §8 的
12 条断言覆盖。在没有实际案例之前，不建议投入自维护二进制。

### 11.10 前置条件检查清单（施工前逐项核对）

**A. 基础可运行（阻塞级）**

- [ ] A1 `DB::SQLite` 已通过 `zef install DB::SQLite` 安装，且 `use` / `require` 成功
- [ ] A2 可解析到 `sqlite3.dll`（应用目录 / 进程可见路径 / 显式加载路径）
- [ ] A3 库位宽与进程位宽一致（32 / 64 位）
- [ ] A4 一次真实 SQLite 往返成功：建表 → 插入 → 查询返回预期值
- [ ] A5 `open-db(:engine<sqlite>)` 返回可用引擎实例，`tables` / `schema` 正常

**B. Session 扩展（增强级，不满足可继续施工）**

- [ ] B1 `sqlite3_compileoption_used('ENABLE_SESSION')` 返回非 0
- [ ] B2 同一次探测中 `sqlite3_compileoption_used` 自身返回正常
- [ ] B3 `sqlite3session_create` 可解析
- [ ] B4 `sqlite3changeset_start` 可解析
- [ ] B5 `sqlite3_preupdate_hook` 可解析（缺它等于半残）
- [ ] B6 若为自编译产物：两个 `-D` 开关均已加、记录编译命令与来源版本、与 `DB::SQLite` 联调完成

**C. 无 Session 路线的替代实现（必须完成）**

- [ ] C1 所有写操作收口到统一入口，入口内「业务写 + oplog 写」同一事务
- [ ] C2 存在静态检查或代码审查规则，禁止绕过入口直接 DML
- [ ] C3 `seq` 空洞自检（C12）已实现并纳入常规巡检
- [ ] C4 对账 L1 聚合指纹接口已实现
- [ ] C5 对账 L2 行级 checksum 已实现，排序规则两端一致
- [ ] C6 若启用触发器方案：确认无递归触发、DDL 迁移与触发器同步更新

**D. 环境记录（便于复盘）**

- [ ] D1 记录实际加载的 `sqlite3.dll` 绝对路径与文件大小
- [ ] D2 记录 `sqlite3_libversion()` 返回值
- [ ] D3 记录 Raku / Rakudo Star 版本号
- [ ] D4 记录 `ENABLE_SESSION` 探测结果（0 / 非 0）

### 11.11 本章与其他章节的一致性说明

- 本章不修改 §1.1 的引擎选择、§3 的 DDL、§4 的铁律、§5 的同步流程。
- §10.1 中「变更捕获约 60 行」与本章 §11.7 的判定一致；若后续启用触发器方案，
  该模块行数会上升（每表每字段一段分支），届时应同步更新估算。
- §8 的 12 条断言是「无 Session」路线下正确性的主要保障，其重要性因本章结论
  而上升：C1、C6/C7、C9、C12 从「锦上添花」变为「必须实现」。

---

## 12. 与 Rakuish 现有实现的衔接

本节补充本文与仓库现状的对应关系，实施时以这里的边界为准。

### 12.1 与 `Rakuish::Data::Engine::SQLite` 的分工

| 维度 | 现有 `Data::Engine::SQLite` | 同步层（拟新增） |
|---|---|---|
| 定位 | 查询 / 分析适配器，默认只读 | 本地可写副本与同步事务 |
| 连接 | 固定一个连接，`:memory:` 不走池 | 独立连接，WAL + `busy_timeout` |
| 事务 | 只读为主；写事务显式开启 | `BEGIN IMMEDIATE`，业务 + oplog 同事务 |
| 依赖 | 运行时 `require DB::SQLite` | 同一可选依赖；缺失时同步整体不可用 |
| 失败语义 | 首次调用才暴露 native 缺失 | 启动自检必须做一次真实往返（A4） |

边界：**同步层不把 `Data::Engine` 当作事务执行器**。`Engine` 的 `query/execute`
面向上层 SQL 与只读分析；同步的事务边界、`RETURNING`、`changes()` 判定应在
同步层自己的连接上完成，避免把「用户可发起的 SQL」和「同步内部写」混在一个
事务语义里。

### 12.2 建议的模块落点（实施时再定稿）

```text
Rakuish::Sync::Store      本地 SQLite 打开、DDL 迁移、事务包装
Rakuish::Sync::Clock      HLC 生成 / 比较 / 持久化 last_phys
Rakuish::Sync::Journal    统一写入口（业务写 + _oplog）、seq 分配
Rakuish::Sync::Lease      租约获取 / 续约 / fence 校验（客户端侧）
Rakuish::Sync::Pull       version 游标、分页、LWW apply
Rakuish::Sync::Push       seq 批次、幂等确认、409 处理
Rakuish::Sync::Conflict   _conflict、patch 导出与裁决
```

这些模块只在需要时引入，不提前建空壳；首个里程碑只落
`Store` + `Clock` + `Journal` 与对应测试。

### 12.3 测试策略

- **不依赖真远端**：租约与 change_log 用本地 SQLite 夹具模拟，验证 CAS 语句的
  受影响行数与 409 路径。
- **崩溃点注入**：在业务 UPDATE 与提交之间、push 响应丢失处设故障点，
  对应 §8 的 C2 / C6。
- **收敛性**：多个本地库夹具按不同顺序应用同一批 ops，比较 `canonical_hash`。
- **Session 缺失**：默认测试环境本就没有 Session，正好覆盖「无 Session」路线；
  若将来启用，另加一组可选测试。

### 12.4 实施顺序（建议）

1. `DB::SQLite` 安装与真实往返验收（A1–A5）。
2. `Store`：建表 / 迁移 / WAL / `BEGIN IMMEDIATE`。
3. `Clock`：HLC 编码、比较、接收远端后的 `last_phys` 更新。
4. `Journal`：统一写入口、seq 分配、字段级 oplog 与 before/after。
5. 夹具与 §8 的 C1 / C2 / C9 / C10 / C11 / C12 测试。
6. 再进入 pull / merge / push 与租约、冲突。

在步骤 1 未通过前，不开始写同步模块——否则会把「SQLite 不可用」伪装成
「同步层 bug」。

---

## 13. 部署修订：无中心 + 字段级 LWW + 哑 HTTP 中继

> 本节记录面向实际部署的架构修订。部署约束为：**本地 SQLite（用户无感）、
> 远端机器性能弱、不做中心化权威存储、必须自动字段合并**。满足该约束的组合
> 不是 §2 的「租约 + 中央串行」，而是「字段级 LWW + 无中心 anti-entropy」。
>
> **取代关系**：本节在**本部署模式**下取代 §2（租约/fence）、§5.3（同主键
> 人工裁决）、§6.2（409 裁决）与 §12.2 的模块清单；§1 目标、§3 本地结构、
> §4 铁律、§7 演进路径、§8 验证清单仍然有效。

### 13.1 为什么放弃中央租约

| 维度 | 租约单写者（§2） | 字段级 LWW（本节） |
|---|---|---|
| 正确性来源 | 中央 CAS 串行 + fence | 合并算子本身交换、幂等 |
| 远端要求 | 行级锁、事务、条件 UPDATE | 只需要 append + 按游标读 |
| 冲突 | 409 + 人工裁决 | 按 HLC 自动定序 |
| 弱机负担 | 需维持租约心跳 | 无心跳，按需同步 |
| 适用愿望 | 防陈旧写、近强一致 | 最终收敛 + 自动合并 |

既然已经接受最终一致与字段级自动合并，LWW 的交换律已足以保证收敛，中央
串行与 fence 不再必要。「单写者轮流」退化为**减少冲突的 UX 约定**，不再承担
正确性职责。

### 13.2 架构

```text
[设备A (SQLite)] ──append 自己的 origin 日志──▶ [哑 HTTP 中继] ◀──append── [设备B]
        │                                              │
        └── merge 所有 origin 的增量（字段级 LWW） ◀─────┘

权威数据：仅在各设备本地 SQLite；中继只存不可变 oplog 段，不存业务状态。
```

关键性质：**每个 origin 日志只由它自己的设备追加**，因此中继侧天然是单写者、
纯 append，无需 CAS / 事务 / 租约。这是「无中心权威存储」得以成立的核心。

### 13.3 中继协议（最小集）

| 方法 | 路径 | 语义 |
|---|---|---|
| POST | `/log/{origin}` | 追加一批 ops；按 seq 单调幂等（`seq <= 已存 last_seq` 的重放直接忽略） |
| GET | `/log/{origin}?after={seq}&limit=N` | 读取该 origin `seq > after` 的 ops |
| GET | `/origins` | 已知 origin 及各自 max seq（发现与游标初始化） |
| POST/GET | `/snapshot/{origin}` | 快照二传（新设备接入 / 压缩） |

存储：每 origin 一个追加段文件 + 段清单；游标即 `(segment, offset)` 或 max seq。
写入纯 append，弱机可承受。认证：每个 origin 一个写 token，读可共享 token。

### 13.4 客户端数据模型增量（全部为新增表，不改业务表结构）

```sql
create table if not exists _field_hlc (
  tbl    text not null,
  pk     text not null,
  field  text not null,
  hlc    text not null,
  origin text not null,
  primary key (tbl, pk, field)
);
create table if not exists _row_del (
  tbl    text not null,
  pk     text not null,
  hlc    text not null,
  origin text not null,
  primary key (tbl, pk)
);
create table if not exists _peer_cursor (
  origin   text primary key,
  last_seq integer not null default 0
);
create table if not exists _applied (            -- 幂等基石
  origin text not null,
  seq    integer not null,
  primary key (origin, seq)
);
```

`_field_hlc` 可从历史 `_oplog` 按 `(tbl, pk, field)` 取 `max(hlc)` 回填。
业务表沿用已有 `_hlc/_origin/_seq/_deleted`；其中 `_deleted` 变为**物化值**，
由 `_row_del` 与 `_field_hlc` 推导，不再是真值来源。

### 13.5 合并规则

对每个远端 op `(tbl, pk, kind, field, val, hlc, origin)`：

1. **字段寄存器**（insert / update）：仅当 `hlc` 胜过
   `_field_hlc(tbl, pk, field)` 时写入业务列并更新寄存器。比较规则与生成端
   逐字一致：
   ```text
   incoming 更新 ⇔ reg 为空
               OR hlc > reg.hlc
               OR (hlc = reg.hlc AND origin > reg.origin)
   ```
2. **删除寄存器**（delete）：把 tombstone 写入 `_row_del`，同样按 LWW 覆盖。
3. **物化 `_deleted`**：设 `maxf` 为该行所有 `_field_hlc` 的 HLC 最大值，则
   ```text
   deleted := _row_del 存在
              AND ( _row_del.hlc > maxf
                    OR (_row_del.hlc = maxf AND _row_del.origin > maxf.origin) )
   ```
   即：只要存在比 tombstone 更晚的字段编辑，该行就**复活**并保留较新字段值。
   这正是「删除也走 LWW」的落地。
4. **幂等**：apply 前查 `_applied(origin, seq)`，与业务写同事务；重复 op 直接跳过。
5. **审计**：被 LWW 覆盖的旧值写入 `_conflict`（不阻塞流程），保留可解释性。

### 13.6 必须单测锁死的不变量

| 不变量 | 断言 |
|---|---|
| 交换律 | 同一批 ops 任意顺序 apply，终态 `canonical_hash` 相同 |
| 幂等 | 任意 op apply 两次，结果一致 |
| tie-break 一致 | emit 端与 apply 端 HLC / origin 比较规则逐字一致 |
| delete/update 交叉 | 「删除后再更新」「更新后再删除」「乱序到达」三种终态一致 |
| 复活 | 晚于 tombstone 的字段更新必然使 `_deleted` 回到 0 |

### 13.7 压缩、快照与规模

- 每 origin 定期生成**快照**（全量业务状态 + 各字段 HLC + 游标），随后可截断
  `seq <= snapshot_seq` 的 oplog 与中继段文件。
- 新设备接入走「快照 + 增量」，避免从 `seq = 1` 全量重放。
- 弱机约束下 oplog 会线性膨胀，**压缩是必做项而非优化**。

### 13.8 与已实现代码的对应

| 模块 | 状态 | 说明 |
|---|---|---|
| `Rakuish::Sync::Store` | 已实现 | 连接、WAL、事务、seq、uuid7 —— 直接复用 |
| `Rakuish::Sync::Clock` | 已实现 | HLC 生成与比较 —— 直接复用 |
| `Rakuish::Sync::Journal` | 已实现 | 字段级 oplog —— 正是 LWW 的输入 |
| `Rakuish::Sync::Merge` | 已实现（1.19.0） | 字段 / 删除寄存器 + 物化 `_deleted` |
| `Rakuish::Sync::Relay` | 已实现（1.20.0） | 极简 HTTP 客户端（append / read / origins / snapshot / compact） |
| `Rakuish::Sync::Relay::Server` | 已实现（1.20.0） | 本地文件中继：每 origin 一段 jsonl + meta 对账 + 快照文件 |
| `Rakuish::Sync::Snapshot` | 已实现（1.20.0） | 全量业务状态 + 字段 HLC + 游标；新设备快照恢复 |
| `Rakuish::Sync::Lease`、`Push` 的 409 路径、`Conflict` 人工裁决 | 不实现 | 本模式由 LWW 取代 |

### 13.9 里程碑 2（建议）

1. 本文 §13 定稿。
2. `Merge`：`_field_hlc` / `_row_del` / `_applied` + 字段级与删除 LWW + 物化，
   覆盖 §13.6 全部不变量。（**1.19.0 已完成**，见 `t/114` / `t/115`）
3. `Relay`：极简 HTTP `append` / `read` / `origins` / `snapshot`（本地文件存储）。
   （**1.20.0 已完成**，见 `t/116`，含客户端与服务端）
4. 两设备端到端：离线各改不同字段 → 全自动合并；同字段 → 按 HLC 定序；
   删除与编辑交叉 → 按 LWW 复活 / 保持；乱序、重放、快照接入。
   （**1.20.0 已完成**，见 `t/117`，含压缩后「快照 + 增量」）
5. 再讨论压缩阈值、鉴权与部署形态。
