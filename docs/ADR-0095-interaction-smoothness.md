# ADR-0095：交互手感治理（按键路径零扫描 / 后台任务让路 / 编译预热）

- 状态：Accepted（1.40.0）
- 相关：ADR-0034 / ADR-0035（REPL 手感层）、ADR-0051（前后端协议）、
  ADR-0094（DSL 补全，按需 require 的模块链即本 ADR 的预热对象）、
  0.142.0 / V-346（PATH 表磁盘缓存）

## 1. 背景

用户反馈：「启动后常用功能加载以及自动补全在后台扫描文件目录也非常影响使用
体验，如果在功能未加载完就使用这个功能还会造成长时间的假死」。本机实测三条
真凶（bench 脚本逐键模拟 `complete` + `error-marks` RPC）：

1. **按键路径同步扫 PATH**：`Session.!path-names`（error-marks 的
   known-command 判定，每按一键必经）自己遍历 25 个 PATH 目录 / 6000 条目，
   实测 **1.7–1.8 s 同步**——「敲第一个不像内置命令的词」= 整个 REPL 假死
   两秒。
2. **后台 --help 扫描抢 CPU**：OptTable `kick-scan` 以 8 路并发探测 PATH 命令
   （预算 1200 次），用户正在敲的每一键都与 8 个子进程抢 CPU；且首词补全的
   `path-executables()` 在磁盘缓存冷时也要同步现扫（~1.1 s）。
3. **首次按键编译**：DslComplete / Doc / Methods / Highlight / OptTable 全是
   「第一次 Tab / 第一键」才 `require`——预编译缓存冷时一次 **12 s** 假死，
   热时也要 120–160 ms；目录候选每键现列（~20 ms/键）。

参考系（bpython / ptpython 为什么跟手）：补全候选来自**内存里现成的符号表**，
任何 IO / 编译都不在按键路径上；昂贵计算全部在启动或空闲时做完。

## 2. 决策

### 2.1 按键路径零扫描（`path-executables-cached`）

- `Rakuish::REPL::Shell` 新增非阻塞快路径 `path-executables-cached()`：
  进程内缓存 → 磁盘缓存 → **命中即答；冷则后台 `start` 扫一轮（先 sleep
  0.4 s 让开当前这波键）、本次立刻返回空表**。`%PATH-COLD` 保证同一 PATH
  只起一轮后台扫描。
- `Session.!path-names` 改走它；**空表不落进程内缓存**（否则缓存铺好后该
  进程永远记着「PATH 里啥都没有」）。冷表窗口内未知命令仍标 `command`
  （t/60 语义不变），PATH 名表到位后自动停止误标。
- `path-scan` 从「全部目录同时开线程」改为 **4 目录一批 await**：总时长仍
  在百毫秒量级，CPU/IO 峰值小得多。

### 2.2 后台扫描让路（活动时钟）

- OptTable 新增 `note-activity` / `secs-since-activity`：Shell.completions
  每受理一次交互补全就戳一下。
- `scan` 加 `:yield` 参数（`kick-scan` 启动的那轮启用）：**每批探测前
  `wait-idle`**——距最近活动 < 0.8 s 就先睡（每批最多等 6 s，用户一直在敲
  也保证有界推进）。
- 并发 8 → 2、每会话预算 1200 → 300：工具表是跨会话慢慢铺的资产（指纹
  新鲜即跳过），不该用交互手感换。测试显式调 `scan` 时默认 `:yield False`，
  行为不变。

### 2.3 引擎侧编译预热（ready 之后）

> 1.58.0 / ADR-0112 修订：ready 之后仍跑补全与重模块预热，但改为**分片异步、
> 请求优先**（空闲门槛 0.20/0.40/0.80 s，仍在引擎主线程），保留乐观 prompt；
> 本节保留 1.40.0 当时决策记录。

- `Eval::Server` 在 ready 帧**发出之后**跑 `prewarm-completion()`：
  `completions('s')` / `completions('$x.')` / `error-marks('say (1')` 各一次，
  把 Complete / SqlComplete / DslComplete（→Doc）/ Methods / OptTable /
  Highlight 的 require + 首调用 JIT 全部做完，再 `path-executables-cached()`
  把 PATH 表读进内存（盘缓存命中即读，冷则后台铺）。
- 放在 ready 之后：提示符照常秒出，用户看 banner / 敲第一行的时间里预热在
  引擎线程跑完（必须本线程，同 Duckula 预热的编译锁教训）；
  `RAKUISH_NO_COMPLETE_PREWARM=1` 可关。收益主要在冷 .precomp（新装 / 升级后
  第一键）：12 s → 无感。

### 2.4 目录候选短缓存

- Shell 新增 `!completion-entries`：补全列目录走 1.5 s TTL 短缓存
  （key = cwd + 目录 + all 标志），连续敲键只列一次。
- 一致性边界：`handle`（任何 Shell 命令执行）整表作废 → cd / mkdir / rm 后
  立刻可见；Raku 代码里写的文件最多晚 1.5 s 出现。不用目录 mtime 判旧——
  Windows 上 `$!sys.stat` 一次 6 ms，比省下的 ls 还贵（实测）。

## 3. 不做什么

- **不引入独立 LSP 进程**：补全需要的状态（@.decls / %.state / @.out /
  会话 Engine 表名 / DSL 目录）全在引擎会话内存里，LSP 化 = 把这份状态复制
  到第二个进程再同步，正是「未加载完假死」的另一种形态。现架构已经是
  LSP 的读侧形态（`complete` / `error-marks` RPC），差距只在按键路径上
  还有 IO/编译——本 ADR 把它们清零。真正的语言服务（跨文件、悬停、跳转）
  留给外部 Raku 语言服务（Reku 的 LSP 在其路线图中仍是未实施的远期阶段；
  原文写的「RFC 6992」是 IETF IPv6 标准编号，属误引，1.41.0 更正）。若将来
  需要跨文件分析，经 `Rakuish::Lsp` 挂进补全链。
- 不预加载整个 REPL 模块树进父进程（违背懒加载启动的收益）；只预热引擎侧
  高频那串。
- 不做「后台线程预热 → 交互线程查标志」的两阶段降级：单进程内短缓存 +
  非阻塞快路径已经够。

## 4. 验收

- `t/135-repl-smoothness.t`（16 条）：冷 PATH 快路径不阻塞且后台补齐、
  error-marks 冷表不卡且语义不变、目录短缓存一致性（切目录 / 新建文件）、
  活动时钟与 `scan(:budget(0))` 立返。
- bench 逐键模拟（tmp/bench-typing2.raku，非入库）：`git status` 逐键
  complete+marks 每键 ≤ 50 ms（改前首词 1.7 s）；首 RPC 后全部候选/标记
  路径 ≤ 30 ms。
- 既有测试全绿：`t/10` 237、`t/57` 58、`t/60` 15、`t/89` 64、`t/92` 35、
  `t/45` 48、`t/19` 98、`t/134` 59、`t/23` 57、`t/25` 69、`t/63` 45、
  `t/34` 66、`t/127` 114、`t/42` 229、`t/65` 123、`t/07` 59、`t/122` 8、
  `t/124` 3；`t/123` 的 8 失败是 git-bash 大小写 PATH 的 baseline 问题
  （HEAD 对照确认，非本次改动）。
- 版本 1.40.0。
