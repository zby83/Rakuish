# ADR-0080：不引入 LMDB / FastMmap / CDB 作为缓存或存储后端

- **日期**：2026-12-05
- **对象**：`main` @ 1.6.2 → 决策记录（不改行为）
- **状态**：已接受（暂不实施）
- **输入**：外部建议——单进程用 `%hash` + 手写 LRU，多进程共享才用
  `Cache::FastMmap`，持久 / 跨进程 / 超内存用 `LMDB_File`，只读静态表用
  `CDB_File`，并提醒「别把 FastMmap 当数据库」
- **相关**：[ADR-0022](ADR-0022-session-snapshot.md)（会话快照）、
  [ADR-0026](ADR-0026-structured-pipe.md)（结构化管道）、
  [ADR-0069](ADR-0069-rakuish-duckula-boundary.md)（分析查询归 Duckula）、
  [ADR-0019](ADR-0019-local-full-privilege-shell.md)（本地全权限）
- **影响条款**：无（行为零变化）

## 1. 问题

Rakuish 的状态与数据分三层：

| 层 | 载体 | 规模 / 生命周期 |
|---|---|---|
| 会话热状态 | 内存 `%!state`、符号表、命令表、补全缓存 | 单进程、小、随进程结束 |
| 跨崩溃恢复 | 快照 JSON（白名单解码、按 key 增量写，V-217…V-220） | 单会话、KB～MB |
| 分析数据 | `Table` / `Stream` / DuckDB / Parquet / Duckula | 可达 GB，列式扫描与聚合 |

外部建议把前两层换成 mmap / LMDB / CDB，理由是「快、跨进程、持久、可遍历」。
需要判断：这些收益是否对应真实负载。

## 2. 方案对比

| 方案 | 适配点 | 与 Rakuish 冲突 | 结论 |
|---|---|---|---|
| `%hash` + 手写 LRU | 单进程热状态 | 无；但当前缓存规模小，LRU 尚未有必要 | 需要时再加，不预置 |
| `Cache::FastMmap` | 多进程共享热缓存 | 单进程 REPL + 求值子进程不共享缓存；Windows 原生不稳定 | 不做 |
| LMDB | 持久 KV、MVCC、范围扫描 | 不是列式引擎，做不了列清单 / 模式扫描 / 统计；为会话快照引入原生 dll 得不偿失 | 不做 |
| CDB | 只读静态表 | 白名单 / 命令表是启动期小 Hash；Raku 无成熟模块 | 不做 |
| 现状 | 内存 Hash + JSON 快照 + DuckDB | —— | 保持 |

关键事实：

- 「列清单、按模式匹配、做统计」正是 DuckDB / Duckula 的职责
  （ADR-0069 已划边界）。LMDB 是 KV，选它意味着自己写扫描与聚合，
  比现状更费劲。
- LMDB 的「零拷贝读」在 Raku NativeCall 绑定里通常仍要构造 `Str` / `Buf`
  （发生复制）；真正零拷贝要自己管 native buffer 生命周期。
- `LMDB_File` / `CDB_File` 是 Perl 模块，Raku 侧没有等价物；引入意味着
  维护 NativeCall 绑定、Windows dll 分发与 CI 矩阵。
- Rakuish 当前依赖是纯 Raku 核心 + 可选 `DB::DuckDB` / `DB::SQLite`
  （`META6.json`），安装简单是产品约束。

## 3. 决定

**不引入外部 KV / DBM 依赖**。分层职责保持：

1. 热状态：内存 Hash；出现实测热点再手写 LRU（不引入模块）。
2. 跨崩溃：快照 JSON，保持可读、可 diff、可迁移。
3. 分析与遍历：DuckDB / Parquet / Duckula；KV 不承担列扫描与聚合。

重新评估的触发条件（满足任一，且需带基准数字）：

1. 多个 rakuish 进程需要并发共享 **>100 MB** 的热 KV；
2. 需要崩溃安全的 MVCC + 范围扫描，且数据形态不适合 SQL；
3. 现有快照 / 查询路径被实测证明是瓶颈（给出 profile）。

若触发，LMDB 只能作为**独立可选包**（不写进核心 `depends`），并同时给出
基准、回退路径与 Windows 验收。

## 4. 不做的事

- 不写 LMDB NativeCall 绑定，不做 Windows dll 分发。
- 不移植 CDB，不为静态表引入原生依赖。
- 不把 `Cache::FastMmap` 当数据库，也不把它接进会话状态。
- 不为「以后可能会长」预留存储抽象；等触发条件出现再按 ADR 提案。

## 5. 验证

- 本 ADR 不改代码：`prove6 -Ilib t` 仍为 **101 文件 / 5,166 断言**通过
  （1.6.2 基线）。
- 现有边界测试继续生效：快照 / 冻结 `t/95-split-freeze.t`、
  `t/79-p0-regressions.t`，结构化管道 `t/46-stream.t`，
  DuckDB 边界 `t/93-duck-boundary.t`。

## 6. 边界与代价

- 承认：纯 KV 场景下 LMDB 比 JSON 快照更省内存、并发更好；本决策牺牲的是
  假设性的未来性能，换取零原生依赖、快照可读与安装简单。
- 代价：若真的出现多进程共享缓存需求，需要重新走 ADR 并补绑定与基准；
  这是刻意推迟的成本，不是被忽略的风险。
