# Rakuish 交接文档

- **版本**：`1.58.1`（API v3）
- **日期**：2026-12-22
- **面向**：接手开发者 / 下一个 AI
- **先读**：[`docs/MANUAL.md`](docs/MANUAL.md) → 本文 → [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md) → [`SPEC.md`](SPEC.md) → [`docs/ADR-0001-raku-native.md`](docs/ADR-0001-raku-native.md) → ~~ADR-0002（Agent 服务，**已撤销**）~~ → [`docs/ADR-0019-local-full-privilege-shell.md`](docs/ADR-0019-local-full-privilege-shell.md) → [`docs/ADR-0003-repl-experience.md`](docs/ADR-0003-repl-experience.md) → [`docs/ADR-0004-cursor-worker.md`](docs/ADR-0004-cursor-worker.md) → [`docs/ADR-0005-data-workbench.md`](docs/ADR-0005-data-workbench.md) → [`docs/ADR-0006-data-profile.md`](docs/ADR-0006-data-profile.md) → [`docs/ADR-0007-tty-passthrough.md`](docs/ADR-0007-tty-passthrough.md)

> **完整开发文档**：[`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md)
> —— 从架构与进程模型讲到每个功能怎么实现、怎么用、边界在哪，并记录了方案选型理由、
> 走过的弯路与踩过的坑、新增功能/协议/数据的落点与发布流程。首次接手先通读它。
>
> **跨仓库工具链手册**（Datum 仓库维护）：[`docs/TOOLCHAIN-MANUAL.md`](https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md)
> —— Datum / Rakuish / RakuBench / Prof / Precache / raku-pm / Reku 七仓如何串成一套工具链（本地副本 `C:\Users\Administrator\Datum\docs\TOOLCHAIN-MANUAL.md`）。
>
> **Arrow 数据通路另有一份交接**：[`docs/HANDOFF-2026-11-24-arrow.md`](docs/HANDOFF-2026-11-24-arrow.md)
> —— 跨 Rakuish / DB::DuckDB / Duckula 三仓库的分层、当前版本（1.2.2 / 1.4.3 / 0.54.0）、
> 以及唯一遗留的「C data 逐层读」旁路（含改法、验收标准、坑）。接了 Arrow 相关任务先读它。
>
> **1.38.1 / Wave 1（R1/R2/R3）交接**：会话驱动契约已固化在
> [`docs/SESSION-DRIVER-CONTRACT.md`](docs/SESSION-DRIVER-CONTRACT.md)（mcp JSON-RPC 行帧 /
> notebook stdin JSON 帧 / PTY 启动与首格 / `Eval::Client` 后端序列；Datum D6 直接照做）。
> 可运行参考实现 `tools/session-driver.raku <mcp|notebook|pty|backend>`，契约验收
> `t/133-driver-{mcp,notebook,pty,backend}.t`；后端租约 TTL / `max_sticky` / 释放 / 忙边界见
> `t/132-backend-lease.t`（并修了 `Broker.acquire` 的 TTL 当场判定）。
> R2 结论：`rakuish mcp` 在 `RAKUISH_BACKEND=1` 下**不复用**后端池（明确忽略、不拉 daemon，
> 已测）；接入阻塞点与后续顺序写在契约文档 §5。`t/120` 未改动。
>
> **1.41.0（ADR-0096）符号快照补全与函数/类型高亮**：不引入独立 LSP。`Session` 维护
> `CORE-SUB-NAMES`（101 个）+ `use` 导出（`!collect-use-syms` 在主线程安全点、声明插回
> `@.decls` 后按单行 src 各内省一次）+ `@.decls` 声明（sub 签名用 `!decl-sub-sig` 零 EVAL 截取）；
> 新 op/终帧 `symbols`（协议仍 v2）由 `CLI.sync-symbols` 在引擎就绪与每格后同步给 `Keymap`
> `%SYM-KINDS`，`highlight-line` 的 `:sym-kinds` 给 sub 上 `b-cyan`、type 上 `b-green`
> （关键字与错误 `@cover` 优先）。P0 顺带修了 `Parse.pure-decl` 把签名默认值里的 `'{'` 当
> sub 体起点导致跨格 prelude 炸掉的存量 bug（改 `find-body-open`）；Keymap marks 按
> `(buffer, 续行源码)` 缓存。新增守卫 `t/136-symbol-snapshot.t`（62 条）与 `t/41` symbols 段。
>
> **1.42.0（ADR-0097）P1.5 手感收尾与 `use` 完整性（V-442…V-445）**：① 行尾紧贴光标、属于已知名字
> 严格前缀的首词豁免 command 红（`Highlight.error-marks` 加可选 `prefix-of-known` 默认 False；
> `Session.!prefix-of-known` 只读内存四池，零 IO 零内省）。② 修掉两个存量会话 bug：`@uses` 原先在 EVAL
> 前 push 进 `@.decls` 且混合格失败不回滚（`use No::Such; say 1` 失败后下一格 `1+1` 也炸），现只在 `if $ok`
> 里 `!put-decl`；`Parse` 新增 `use-semi-pos` 与 `use-continues-after` 修多行 `use` 被提前插分号、`:tags<;>`
> 被 `index(';')` 截残句，`collect-uses` 收多行完整 `use`，`!collect-use-syms` 支持含换行 `src`。
> ③ `symbols` 增量在 Server 层用进程级 `$last-sym-gen`（初始 -1），`gen` 未变回 `items: []`；`CLI` 只在
> `items` 非空时更新父侧，`Session.symbol-snapshot` 公开方法仍返全量，跨重启无 gen 串台。④ `Keymap`
> 缓存 `%SYM-SIGS` 并提供导出 `symbol-sig($name)`（备 P2 菜单签名/提示）。守卫 `t/137-use-and-prefix-polish.t`
> （46 条）、`t/41`（112 条）；`t/136` 未改保持 62 条。
>
> **1.43.0（ADR-0098）P2 普通函数参数补全、菜单签名列与显式签名提示（V-446…V-448）**：
> ① 新纯模块 `Rakuish::REPL::ArgComplete`（已入 META6 provides）做签名参数解析、调用上下文与参数补全，
> 引擎 `Session.!sub-sig-for` 只读内存按「会话 `@.decls` sub > `use` 签名 > CORE 预热表」给 `sig`，
> `Completion.completions` 排在 `DslComplete` 之后、SQL/路径/名字之前；零 EVAL、零内省、不触发收集。
> ② 父侧菜单签名列 `candidate-sig`（排除尾随空白命令/参数/变量/方法候选）只画显示层、不污染插入串，
> 行宽恒 ≤ 终端宽。③ `Ctrl-G` / `Alt-?` 显式签名提示读父侧 `%SYM-SIGS`（`signature-hint`），提示条画在
> 原输入行（锚点行 R）上方、输入行落到 R+1，收回用 `\e[1A\r\e[J` 回 R 再画 `$PROMPT` + `refresh-string`；
> 与菜单互斥、不跨行、开关收起；**不绑 `Alt-/`**——上游 ANSIParser 把 `0x2F` 当 ESC 中间字节，`ESC+/`
> 不立即产事件而挂起粘连后续按键（`Alt-?` 的 `?` 立即终止 `SimpleEscape`，真 PTY 实测通过）。
> 守卫 `t/138-arg-complete-and-sig-help.t`（91 条）。
>
> **1.44.0（ADR-0099）多重载函数参数补全（P2 边界打磨只做 A：V-449…V-450）**：
> ① `Session` 的 `SYM-SIG-HELPER` 拆出 `__rakuish-sig-list`（收集全部非 proto 空壳候选 gist，折叠空白、
> ≤120 字符、去重），`__rakuish-sig` 取首元素保证 `sig` 与 1.43.0 逐字节一致；`!collect-core-syms` /
> `!collect-use-syms` 内层行追加第 3 列 `\x1e` 分隔的签名列表，写入新增内存表 `%!sym-core-sigs` /
> `%!use-sym-sigs`（不新增模块、不动 `META6 provides`、`symbol-snapshot` item 仍只有 `kind,name,sig,source`）。
> ② 新增 `Session.!sub-sigs-for`（只读内存、零 EVAL/内省/IO、不触发收集、`$!sym-gen` 不变），遮蔽与空串穿透
> 顺序同 `!sub-sig-for`（会话 `sub` 只给 `!decl-sub-sig` 单签名列表——`@.decls` 按 `sub:<name>` 键覆盖，跨格
> `multi sub` 本来就只重放最后一条，不伪造 overload）。③ `ArgComplete.arg-completions` 加可选 `:&sigs-of`
> （空/异常/无有效签名回退 `&sig-of`）：位置占位取第一个覆盖第 `arg-index` 位的候选签名，具名按跨签名首现
> 顺序合并去重再滤已写；`:&sigs-of` 省略或单签名时与 1.43.0 逐字节一致。菜单签名列与 `Ctrl-G` 提示条仍只
> 展示首候选 `sig`（B/C/D 未做）。协议仍 v2、无新 RPC op。守卫 `t/139-multi-sig-arg-complete.t`（67 条；35 基线回归 2450 + 67 = 2517 条全绿，真 PTY 15/15）。
>
> **1.45.0（ADR-0100）P2 边界打磨 B/C/D：当前参数高亮、多重载展示/循环与参数详情（V-451…V-454）**：
> ① C 协议增量：`symbol-snapshot` items 键变为 `kind,name,sig,sigs,source`——`sig` 仍首候选、`sigs` 为候选签名
> 列表（CORE/use 全量、会话 sub 单元素、type 空列表），指纹含 `sigs`；`Server`/`Client`/`Proxy`/`CLI` 原链路 JSON
> 透传，协议仍 v2、无新 op。`t/139` 键集合断言相应更新为 5 键（`kind,name,sig,sigs,source`）。
> ② `ArgComplete` 新增纯函数 `param-segments-info`（偏移以与提示条相同的 `clean` 归一化串为准，`start..end`
> 只含「类型+参数名」不含默认值，`detail` ≤40 字符）、`active-param-span`（`:name`/`!` 先精确后前缀、不回退位置；
> 否则按非具名 `arg-index`；注意 Raku 正则 `[...]` 是非捕获分组，名字捕获要写 `([ \w | '-' ]*)`）、
> `param-candidate-detail`（只匹配 `:name`/`$x` 形参占位段）。
> ③ B/C 父侧 `Keymap`：`%SYM-SIGS-LIST` + `symbol-sigs`（缺 `sigs` 回退单元素，指纹含 `sigs`）；`candidate-sig`
> 对多重载前缀 `(+N)`（N 为额外重载数，前缀防右列截断）；`signature-hint-detail` 返回 `text/start/end/index/count`，
> `signature-hint` 薄包装其 `text`；`!hint-draw-line` 先 `fit-width` 纯文本再拼 `%CLR<yellow>` 高亮段；
> `!sig-help-string` 靠 `$SIG-HINT-KEY`/`$SIG-HINT-OVERLOAD`（在 `make-cli` / `!hint-clear-cursor` / 空提示时清零）
> 实现「单签名同位置再按收起、多重载同位置连按 `(1/N)`→…→`(N/N)`→`(1/N)` 循环」，敲字/移动先收提示并重置游标。
> ④ D：`candidate-param-detail`（仅 `%SYM-KINDS` 为 `sub` 时查 `sigs`）接入 `!menu-lines` 右侧灰列（仅当
> `candidate-sig` 为空时），插入串保持纯 `$x` / `:name` 不变。守卫 `t/140-param-hint-overload-detail.t`（111 条）、
> `t/139`（更新后 68 条）、`t/138`（91 条不变）。

> **1.46.0（ADR-0101）P3 三件套：模糊补全调优、`theme` 主题色板、首次 Ctrl-D 根因修复（V-455…V-458）**：
> ① 模糊：`Complete.subsequence-rank` 改为贪心落点非负代价分（基础 `8`，边界 `-4`，大小写精确 `-1`，缺口 `4+2g`，
> 末尾 `3*first`），`fuzzy-words` 前缀分支逐字节不变；`Session/Completion` 上下文 3 零前缀命中的模糊回退扩为
> `(|@user, |@builtin).unique`（`@builtin` 已剔除 `$.shell.command-names` 同名项），`sbtr` 能补 `substr`；
> 行首命令位若 Shell 命令名有 `fuzzy-words` 命中则让位给 Shell（`cd`/`ru`/`ls` 首项不被 `chdir`/`round` 截胡）。
> ② 主题：`Chrome` 新增 `theme-names`/`apply-theme`/`current-theme`/`active-clr(--> Map)`，
> 内置 `default`（`%( %CLR )`，与历史输出逐字节一致）/`light`/`bright`/`mono` 四套 11 角色色板；`Chrome`/`Highlight`
> （删 `S-*` 常量）/`Render`（10 处 `%CLR` 清零）/`Keymap`/`CLI` hints 全改读 `active-clr()`；父侧 `CLI` 每格
> `apply-theme(conf('theme','default'))`，引擎侧 `Eval::Server` 在 `'eval'` 同步 config 后 `apply-theme`，
> 故 `config set theme` 当格双进程生效并持久化，未知主题回退 `default`，`NO_COLOR`/`color off` 优先级不变。
> ③ Ctrl-D 根因：上游 parser 池线程 `IO::Handle.read(1)` 实为 `READ(1MB)` 全程持 `$*IN` `MVMOSHandle` 锁阻塞 `read`，
> 跨线程 `finish` 投递慢于 parser 再次进 `read`，`leave-raw-mode` 只 `TCSETSW` 恢复 `ICANON` 不唤醒不等待 → 主线程下轮
> `$.input.t`（`MVM_io_is_tty`）抢同一把锁死锁、首个 `0x04` 被规范模式当 VEOF 吞。POSIX 修在 `Keymap`：注入
> `RawInputHandle`（NativeCall `poll` 50ms + 原生 `read` ≤64B，不碰 `$*IN` 锁），`InterruptCLIInput` 跟踪
> `start-parser` Promise，`leave-raw-mode` 先 `stop-reader`/`set-done` 限时 `await` parser 退出再 `callsame()`
> 恢复 termios；`begin-reader` 只复位 `$!stop` **不清 `@!q`**（上游每行重进 raw，粘贴多行预读余字节必须跨轮保留）；
> Windows 保持 `$*IN` 原路径。`session-driver.raku` 只发一次 `\x04`（`await-exit($started, 5)`，已删二次补发分支）。
> 契约演进：`t/34` 两条「禁 theme 示例」`nok` 改 `ok`（仍 66 条）。协议仍 v2、无新 RPC op、不新增模块（108 个文件），
> `Session.rakumod` 仍 2408 行。守卫 `t/141`（35 条）、`t/142`（102 条）、`t/143`（22 条）；
> 40 文件全量 **2788** 条全绿；`t/133` 单次 Ctrl-D 驱动 `taskset -c 0` **10/10** + 多核 **10/10** 通过；
> 真 PTY 主题 **18/18**、模糊 **6/6**、8 场景双模式 Ctrl-D **16/16**（退出 0.054–0.104s）全过。
>
> **1.47.0（ADR-0102）Windows `.bat`/`.cmd` spawn 兜底（V-459）**：现场 `!! raku-pm` 报
> `Failed to spawn process raku-pm: no such file or directory (error code -4058)`（并因 TTY 直通的
> 异步 spawn 失败冒 `Unhandled exception in code scheduled on thread 4` 带走引擎）——根因是
> CreateProcess 只执行 `.exe`，而 zef 工具在 Windows 上只有 `.bat` 包装 + 无扩展名脚本。
> `Sys::Proc` 层新增 `win-bat-fallback-argv`（裸名按 `$*CWD → PATH` 找：有 `.exe` 不改写，只有
> `.bat/.cmd` 才改写为 `cmd.exe /d /c <^转义一整行>`；`PATH` 走大小写不敏感的 `win-env-path`；
> 含 `"`/CR/LF/NUL 参数拒绝改写），接入 `spawn()`（管道自动覆盖）与 `tty-exec()` 的 Windows
> `Proc::Async` 分支，`Result.value<win-cmd-fallback>` 如实标记；与 ADR-0049 的 cmd 内建重写互补。
> 裸名 `! raku-pm` / `!! raku-pm` 直接可用；不新增模块、协议仍 v2。新增 `t/144`（Windows 20 条全绿）。
>
> **1.48.0（ADR-0103）feed 链末尾 `routine.method` 改写（V-460）**：REPL 里写
> `ls('.') ==> grep(*.extension eq 'raku') ==> sort.say` 会报 Rakudo 编译错误（`==>` 右端只允许
> 例程调用或可 `.append` 的变量，`sort.say` 是对例程对象调方法）。`Parse.rewrite-feed-method()`
> 在 EVAL 前把该形态改写为 `(ls('.') ==> ... ==> sort).say`；边界：顶层分号/赋值前缀/变量方法/
> `<==`/heredoc/字符串注释内的 `==>` 不改写，未改写且命中该错误的形态附一条可操作提示。
> 新增 `t/145`（28 条）。版本守卫：`t/51` 全绿（ADR 共 **103** 份）。
>
> **1.48.1（工具）session-driver PTY 等待语义**：`$wait-for` 合并两个旧闭包，带
> `:scope<line|screen>`（对应 VHS 的 `Wait Line` / `Wait Screen`，line 只看当前行、旧文本不再假命中）
> + 全模式 200s 墙钟预算（各段 `BOOT = 180` 相加会吃穿 raku-pm 单文件 300s 看门狗）
> + 超时诊断 `超时(waited=…ms, 上限=…s) tail=…`；新增 2 条自检，`t/133-driver-pty.t` 2 条钉子
> （合计 30 → 32）。契约文档 §3.2 第 5 条同步。
>
> **1.58.0（ADR-0112）补全与输入手感打磨**：① `Complete.suggest-suffix` 尾部倒扫 +
> 原始串早判，2000 条历史建议扫描 6ms → <0.5ms/次；② `Keymap::live-complete-refresh`
> （渲染锁 + stale 复核 + 菜单/提示/符号态守卫）让 `LiveComplete` 算完当轮立即重绘，
> 历史已有灰字时不冗余重画；③ `Session::Completion` 在完整候选集算完公共前缀后
> 保序封顶 200；④ 裸标识符保留来源优先级（`s`→`say`、`p`→`print`），主线程最近 64 条
> 历史经 `:history-hint` 在截断前优先排序；`! r` 不混入 Raku 内置名、`! ` 命令位只给 PATH；
> ⑤ `Eval::Client` 前台代际 `$!fg-gen`，后台 complete/error-marks 只在 `eval-pending`
> 时让路，彼此在 `io-lock` 上排队；⑥ **Keymap 同进程五层**：`Bindings` / `Modes` /
> `Overlay` / `View` / `Services`（登记 `META6.json` provides），`Keymap` 只留 TTY /
> LineEditor 适配，不拆进程、无按键 IPC；⑦ 历史 provider 只在主线程刷新快照，后台
> `render-history`/`history-hint` 只读不可变快照（修 WSL 真 PTY 的 MoarVM panic）；
> ⑧ 裸 Esc 35ms 合成 0x80、PATH native 扫描只判一次（`! ` 冷 ShiftTab ~1.1s→106ms）；
> ⑨ `prewarm-heavy` 增加 `require Rakuish::Sys::Proc`（受 `RAKUISH_NO_HEAVY_PREWARM`
> 控制），预热改为 **ready 之后的分片异步调度**（22 片：逐模块 require、首次
> native `list-dir`、补全热路径、`Sys::Proc` 依赖；协议读线程投递 Channel，
> 主循环每片前先 poll，请求优先；轻/中/重片空闲门槛 0.20/0.40/0.80s，请求前后
> 重置；全程仍在本线程，避开后台 require 的编译锁崩溃）；`CLI` **保留**原有的
> ready 前乐观 prompt 与首格 `finalize-engine` 设计，不改启动契约。
> 协议仍 v2；新增 `t/149`（30 条）+ `t/150`（136 条）；WSL 真 PTY 连续 10 条命令
> 150 字逐键 p50 1.44ms / p95 7.61ms / max 9.35ms、0 丢字；warm 提示符
> 0.81–1.14s（冷 precomp 0.87–0.92s）；预热完成后首条 `!` 143.6–147.3ms、
> 第二条 37–59ms；立刻输入时首格 331–427ms（引擎就绪/符号缓存首次收集，预热
> 尚未启动）；冷 precomp 停 4s 后首条 `!` 133.7ms（主线程不可中断 require；
> 冷编译进行中输入仍等当前片）；`t/59` 7/7。
>
> **1.58.1（ADR-0102 补记）`!` / `!!` 子命令补全与 Windows 包装探测修复**：
> ① 旧 `Shell.!probe-options → !probe-live` 用 `Proc::Async.new` 裸 spawn
> `raku-pm`（Windows 只有 `.bat` 包装）会在补全时异步裸抛带走引擎；现统一走
> `OptTable::resolve-executable` + `probe-args`（`run` 线程 + `try`），并删除
> Shell 内旧的裸 spawn 方法；② `probe-args` 容忍非零退出（`in.close` 包 `try`），
> 并把 latin1 高位字节压成 `¤`，修 U+0085（NEL）拆碎中文帮助；③
> `extract-subcommands` 增加本地化分组帮助兜底（收紧分组头，不误配用法行），
> `OPT-TABLE-VERSION` 1→2；④ `!!cmd <Tab>` / `! --tty cmd <Tab>` 补子命令，
> `!!cmd sub --<Tab>` 对带 `help` 的命令优先 `help <sub>` 探测选项；超时不写
> 空缓存；⑤ 新增 `t/151`（31 条）；真实 Windows `raku-pm`：54 子命令、
> `publish --` 8 选项；`t/10` / `t/34` / `t/123` / `t/135` / `t/51` 全绿。

---

## 1. 一句话

Rakuish 是一个 **Raku 原生的命令、脚本与数据环境**：

- REPL 里可以写 Raku，也可以用 shell 习惯的 `cd/ls/read/rm/...`；
- 系统操作收敛到会话级 `Sys`，外部命令只接 argv；
- 数据能力用 `Table` + DuckDB/SQLite，不把一切变成文本；
- **本地、全权限**：没有沙箱、没有 token、没有权限闸门（ADR-0019）；
- 每次操作一条结构化审计（用户硬约束，与安全壳无关）。

**它不是 bash，不是 POSIX，不是“Raku 写的 shell 模拟器”，也不再是 Agent 服务。**
凡是看起来像“再补一个 bash 语义”的需求，先回到 ADR-0001。

---

## 2. 当前基线

```bash
git clone <repo>
cd rakuish
raku -Ilib t/01-sys-fs.t     # 单文件
bash tools/run-all.sh        # Linux / WSL 全套（首选入口）
bash tools/ci.sh             # 平台无关 CI 入口 → tmp/ci-report.txt
zef install . --force-install
rakuish --version            # 1.58.1
git tag --list 'v*'          # v0.80.0 … v0.163.0 / v1.3.0 / … / v1.22.0 / v1.23.0 / v1.23.1 / v1.23.2 / v1.23.3 / v1.23.4 / v1.23.5 / v1.24.0 / v1.24.1 / v1.24.2 / v1.24.3 / v1.24.4 / v1.24.5 / v1.24.6 / v1.24.7 / v1.24.8 / v1.24.9 / v1.24.10 / v1.25.0 / v1.25.1 / v1.25.2 / v1.25.3 / v1.25.4 / v1.25.5 / v1.25.6 / v1.25.7 / v1.25.8 / v1.25.9 / v1.25.10 / v1.25.11 / v1.25.12 / v1.26.0 / … / v1.31.0 / v1.31.1 / v1.31.2 / v1.31.3 / v1.35.1 / v1.37.1 / v1.38.1 / v1.38.2 / v1.47.1 / v1.49.0 / v1.49.1 / v1.49.2
```

无 TTY 的构建机：`Terminal::API` 上游测试会中断 `zef install .`，按
`docs/CI.md` §2.1 先 `--force-test --force-install` 装依赖再装本包。

交付流程（分支命名 / Gitee PR / 必须检查 / GitHub 镜像回写）：[`docs/DELIVERY.md`](docs/DELIVERY.md)。

| 项 | 当前值 |
|---|---|
| Windows 测试 | 118 个文件（v1.25.2 计数；断言总数待下一轮实测更新，上一版 116 文件 / 6,007 条）。（t/43 在该平台 skip 12 条，t/56 / t/59 整段 skip；`t/66` 缺 Python 时 skip 5 条；`prove6` 在**去掉 Git `usr/bin` 的 PATH** 上也复跑过，防夹具依赖 Git 自带 exe） |
| Linux 测试 | 与 Windows 同一套断言，但**断言数更少**：平台条件块（`t/02` / `t/10` / `t/43` / `t/56` / `t/59` / `t/71` …）在 Linux 上整段跳过 —— 别再写成一个相同的数字。0.142.0 修掉了 `t/10` 的两条 Linux 红（大小写不敏感断言、`! dir` 假定无 `dir.exe`），**Linux 侧待复测**确认 `not ok` = 0（本机无 Linux 发行版，见下） |
| `META6.api` | 3 |
| 模块 provides | 95 |
| 入口 | `bin/rakuish`（唯一） |
| 可选依赖 | `DB::DuckDB:ver<1.3.1+>`（依赖 `Alien::Libduckdb:ver<1.2.1+>`）、`DB::SQLite`；`Table.sql` 另需 `Duckula:ver<0.54+>`（它自己要求 `DB::DuckDB:ver<1.4.3+>`）；`debug` 的分屏界面另需 `Anolis`（缺省自动降级文本界面） |
| 核心依赖 | `JSON::Fast`、`Terminal::LineEditor`、`Terminal::API`、`Arrow::IPC`（硬依赖；最低 Rakudo 2025.12） |
| 最新 tag | `v1.50.2`（修复 1.50.1 的渲染崩溃根因：CLI 把 live 开关回调写成 `-> Bool {...}`（声明了 1 个位置参数），Keymap 渲染路径 0 参调用 `&LIVE-ENABLED()` → 每次渲染抛 "Too few positionals passed; expected 1 argument but got 0" → prompt 异常 → 行编辑器反复重建（真终端实测 + WSL t/27 同一根因）。改为无参闭包；`set-live-complete` 参数改标量（`:&x = Nil` 默认值在本版 Rakudo 绑定失败）；t/146 增 3 条接线契约回归。发布后打 annotated tag 并双推）。前序 `v1.50.1`（修复 1.50.0 真终端启动崩溃：require 后全限定名实例化被编译期解析成 CLI 嵌套桩，改 `::(...)` 动态查；t/133-driver-pty 加 ConPTY 环境守卫；t/135 等待窗放宽）。`v1.50.0`（输入即补全 + 异步候选，ADR-0105）。再往前 `v1.38.1`（1.38.1 见上；前序 `v1.35.1`：`use Rakuish::Data::Duck` 脚本里限定名 `Rakuish::Data::to-table` 编译期解析回归：Duck 编译期 `need Rakuish::Data`，DSL 补 `to-table` 导出；`v1.35.0` t/30 真 PTY 契约环境守卫：`nested_ready=0`（`! --tty` 子进程拿不到终端，部分 WSL2 / 远端终端）整段 skip 而非失败——修复这类环境下 `zef install .` 被 PTY 契约测试误拦；与既有 first_eval gate 同款，正常环境仍严格走 8 条断言）。`v1.32.0`（命令参数结构表：`!probe-options` 会话缓存 → `~/.rakuish/opt-table.json`（key=平台+PATH+PATHEXT，指纹失效自动重建，`RAKUISH_OPT_CACHE=off` 关闭）→ 未命中时按需探测并写回；子命令位（`git stash -`）查 `opts-of`；启动后闲时后台并发扫描 PATH 命令程序更新参数表，Tab 补全从「每次现探测」升级为「先扫后补」；探测用 `run` 而非 `Proc::Async`（2026.11 spawn 失败异步裸抛崩进程）。新增 `Rakuish::REPL::OptTable` 模块 + t/123 13 条；provides 95 → 96）。`v1.31.6`（启动提速：PluginManager 真正懒加载（`session.plugins` 370ms→0.1ms，v1.31.2 只挪进构造器没真懒）；CLI 顶层 `use` 链瘦身（Session/Chrome/Shell/Kernel/Factory/Eval/Proxy/Pager 改函数内 require + 转发 stub）；`-e` 3.1s→~1.5s、`--version` 1.4s→~0.7s）。`v1.31.5`（glob / ls 支持绝对路径与 `~` 模式：`FS.glob` 把绝对模式的静态前缀当 root（`/home/zby/*.log` → root=/home/zby）、`**` 递归跨目录，`~` / `~/xxx` 展开到 `$*HOME`（`Sys.resolve` 统一收口）；无元字符的绝对路径按字面返回；相对模式行为不变；t/18 补 20 条）。`v1.31.4`（seek 终端流式路径闭包 `return` 提前退出修复：v1.31.0 流式重构把路径相对化抽成 `&shown` 闭包并用了块内 `return %r` —— Raku 里闭包的 `return` 返回最近的例程（`!cmd-seek`）而非闭包，终端流式路径（`stream-out` && 搜索目录 == cwd）命中 `return %r if $same-root` 时方法带着行 Hash 提前退出，`--> Result` 守卫报 `Type check failed for return value; expected Result but got Hash`；CATCH 拦不住（`return` 非异常），测试 harness 全走非 TTY 路径复现不出。修复：`&shown` 改回末表达式语义 + 恢复注解；t/119 / t/05 / t/52 全绿；t/90 / t/91 冻结线同步抬到 2,680）。`v1.31.3`（`seek` 两处修复：① `Search.rakumod` 补 `use MONKEY-SEE-NO-EVAL` —— 动态正则编译用的 EVAL 在部分发行版 Rakudo（Fedora 2026.06 实测）默认被拒，seek 在这些环境连模块都编译不过；② `!cmd-seek` 的搜索/渲染段加 CATCH 兜底，任何后端异常收成 `seek 出错` err Result，不再让命令以类型检查异常崩溃。注：「cmd-seek 返回 Hash 类型错误」真根因在 v1.31.4 定位并修复（闭包 `return` 提前退出），见上）。`v1.31.2`（Session 依赖延迟加载：Py/Plugins/Script/Snapshot/Store 改方法内 require，`-e` 中位数 ~1.03s、REPL ~0.55s；t/95 冻结线上抬到 2,680 并记两笔账）。`v1.31.1`（启动探针 + 快照清理节流：`session.snapshot` 1652.7→1.7ms）。`v1.31.0`（`seek` 终端流式输出）。`v1.25.12`（`ci.yml` 加 `concurrency` 且 `cancel-in-progress: true`：自建 runner 单并发，新 push 不再排队等旧 run）。`v1.25.11`（三个真 PTY 测试在 CI 无控制终端时显式 skip，本地与 `RAKUISH_PTY_STRICT=1` 照常跑；`t/26` 的 `exec` 超时 400 → 2500 ms 消除 race）。`v1.25.10`（`seek --engine rak` 在命令行被白名单挡掉：`parse-args` 仍只接受 `auto / rg / builtin`，而 `normalize-spec` / `detect-engine` / 文档早已支持 `rak`；同时 `spec-error` 经 `normalize-spec` 把 `error` 键丢掉，导致所有选项错误被静默吞掉。两处都修了，小窗标题也显示显式指定的引擎；`t/119` 补 8 条守卫）。`v1.25.9`（自建 runner 的 `TERM` 是 `dumb`：t/30、t/56、t/59 三个真 PTY 测试在渲染/交互断言上挂；unit 增加 `Environment=TERM=xterm-256color`，workflow 也加 job 级 `env.TERM`；`tools/ci/github-workflow.yml` 副本同步）。`v1.25.8`（`t/96-cloud-ci.t` 的结构守卫跟着 1.25.3 的自建 runner 改动同步：不再断言 `ubuntu-latest` / `RAKUDO_VERSION` tarball，改为断言 `[self-hosted, linux, raku]`、`$*RAKU.compiler.version` 版本下限；`tools/ci/github-workflow.yml` 副本重新与 `.github/workflows/ci.yml` 逐字节一致，修掉 `zef install .` 时 t/96 的 4 条失败）。`v1.25.7`（CI job 超时 45 → 120 分钟：自建 runner 上全套 118 个文件约需 60 分钟，45 分钟会在 t/60 前后被杀）。`v1.25.6`（runner 进程缺 `HOME`：zef 的 `guess-path` 读到 Nil，`zef --version` 直接崩，job 在「校验 Rakudo 与 zef」以 exit 1 结束；unit 补 `Environment=HOME=/root`，workflow 加 `export HOME=${HOME:-/root}`）。`v1.25.5`（CI runner 的 PATH 修复：systemd unit 没继承 rakubrew，step 里 `command -v raku` 失败后又撞上 `set -u` 下未定义的 `$HOME`；unit 补 `Environment=PATH=…`，workflow 兜底改用 `${HOME:-/root}` 并覆盖 `versions/<ver>/bin/raku`）。`v1.25.4`（CI 版本断言修正：`$*RAKU.version` 是语言版本 `v6.d`，1.25.3 的自建 runner 因此在第 3 步失败；改用 `$*RAKU.compiler.version`，`docs/CI.md` 同步）。`v1.25.3`（CI 改自建 runner：云主机 `149.104.27.133` 上注册 `raku-ci-01`（`/opt/actions-runner`，runner v2.338.2，Rakudo v2026.11），`runs-on` 换成 `[self-hosted, linux, raku]`；workflow 不再下载 Rakudo / 不再用 `actions/cache`，只校验 ≥ 2025.12；依赖补上漏装的 `Arrow::IPC`；`docs/CI.md` 新增 §8 部署与安全边界）。`v1.25.2`（1.25.1 全项目静态审计的工程修复：`.gitignore` / `.distignore` 补 `output/` 与 `.trae/`，堵住 37 MB 业务数据进提交与发布包；GitHub Actions 从 0 job 失败的根因是 `ci.yml` 的 job `name` 引用 `env` 上下文，共 114 次，已改字面量并同步 `docs/CI.md` 口径；`HANDOFF` 测试文件数 116 → 118；审计报告入库 `docs/AUDIT-2026-12-10.md`；V-425）。`v1.25.1`（两个终端小窗共用基元：`seek` 的 `Search::Panel` 与 `Debug::Frontend::Tui` 原先各写一份的宽字符区间、备用屏序列与读行逻辑，收进 `Rakuish::Term::Width` / `Rakuish::Term::Screen`；只共享基元、不合并窗口类，Panel 保持零依赖、Tui 的 Anolis 仍可选；provides 94 → 96，新增 `t/121` 25 条，ADR-0091 / V-424）。`v1.25.0`（搜索后端角色化：`role Rakuish::Search::Backend` + `Search::Builtin` / `Search::Ripgrep` / `Search::Rak`；`auto` 链 `rg > rak > builtin`，`rak` 为可选模块、未装时静默回落；provides 90 → 94，`t/119` 165 → 203 条；ADR-0090 / V-423）。`v1.24.10`（`seek` 小窗输入导致主进程静默退出：引擎钩子是 Block，内层 `return` 会返回到 `run()` 本身、跳过整个主循环；四个钩子统一改成块值写法，V-422 / `t/120`）。`v1.23.5`（`debug <脚本>` 在引擎子进程的 REPL 里可用：输出走 chunk 帧、输入走 `input-handler`，不再以「没有可交互终端」拒绝；顺带修 `Proc::Async.pid` 的 Promise 赋值与 `MoarVM::Remote` 的符号查找；ADR-0081 §4 同步）。`v1.23.4`（`rak` 新增 `t:xxx` 文本前缀，与 `f:` / `r:` 对称；此前 `t:xxx` 会被当成字面查询，用户按对称性输入后拿不到结果；USAGE 同步，`t/119` 61 → 62 条）。`v1.23.3`（引擎子进程 REPL 里小窗可用：交互判定改用「`tty` + `live-out` / `stream-out` / `chunk-handler`」，输出经 chunk 帧写到持有终端的父进程、输入经 `input-handler` 逐行提示；`Rakuish::Search::Panel` 的输出改为可调用 sink、由调用方用 `:paint` 决定是否绘制；修掉 `$panel.notice(...)` 属性误调用（潜伏 bug，之前因小窗不可达从未触发）；`t/119` 53 → 61 条，SPEC §3.119 同步）。`v1.23.2`（`rak` 外部层恢复自动采用，但加硬护栏：`Proc::Async` + 超时（默认 8 秒，`RAKUISH_RAK_TIMEOUT` 可调）超时即 `kill` 并回落内置，输出最多捕获 8 MiB、启动失败或空结果同样回落；`RAKUISH_RAK_ENGINE=builtin\|rak\|App::Rak` 可强制任意层，`RAKUISH_RAK_BIN` 可指定可执行文件路径；Windows 上探测改用 `$p.e && ($*DISTRO.is-win \|\| $p.x)`，避开 `IO::Path.x` 在 `%PATHEXT%` 缺失时的异常；`t/119` 51 → 53 条，README / SPEC §3.119 / ADR-0087 §7 同步）。`v1.23.1`（`rak` 默认不再自动采用 PATH 上的同名 `rak` 可执行文件：叫 `rak` 的工具很多、遍历规则和上限不可预期，在 `~` 下搜索会像卡死；当时只自动探测 `App::Rak` 模块，外部可执行文件要 `RAKUISH_RAK_ENGINE=rak` 显式指定（`builtin` / `App::Rak` 也可强制），其余走内置层；`t/119` 49 → 51 条，README / SPEC §3.119 / ADR-0087 补记同步）。`v1.23.0`（`sync` 控制面：`sync status` 看设备名 / 本地 seq / 待推送数 / peer 游标，`sync init NAME` 绑定设备并把 `sync.db` / `sync.origin` / `sync.relay` 写回配置，`sync push` 推 `Journal.pending` 后 `mark-applied`，`sync pull` 按 `_peer_cursor` 增量拉取并 `Merge.apply`，`sync snapshot [--out FILE]` 经 `Sys.write` 落 JSON，`sync compact` 先传快照再截断中继段；命令只做控制面、不新增同步语义，业务写入仍走 `Journal`；`DB::SQLite` 仍是运行时可选依赖，缺失时 `code=1` 并给安装提示，`sync --help` 不碰数据库；无 `sync serve`，中继用 `Relay::Server` 独立进程；第十二个 role `Session/Sync`（292 行 / 11 方法）；命令归功能包 `sync`（默认关）；provides 89 → 90，命令表 33 → 34，role 11 → 12；ADR-0088 / V-413；测试 `t/120` 34 条）。`v1.22.0`（`rak` 搜索：`rak 关键词` / `rak -f 名字`，`f:` / `r:` 前缀；`Rakuish::Search` 三层兜底（`App::Rak` 模块 → PATH 上的 `rak` → 内置 glob + 文本 / 模糊），外部层空结果回落内置、模块只在探测时 `require`；内置文本大小写不敏感、`/.../` 与 `r:xxx` 走 `EVAL "rx:i:s/ … /"`，遍历跳过 VCS / `node_modules` / 虚拟环境并嗅探 NUL，默认 20,000 文件 / 1 MiB / 200 条；`Rakuish::Search::Panel` 备用屏 + 行式输入、CJK 宽度截断、小于 40×8 或非终端退化为 `path:line:text`；第十一个 role `Session/Search` 只做参数与前缀解析；命令归功能包 `rak`（默认关）；provides 86 → 89，命令表 32 → 33，role 10 → 11；ADR-0087 / V-412；测试 `t/119` 51 条）。`v1.21.0`（可插拔功能层：新增 `Rakuish::Feature` 纯数据注册表（`chart` / `debug-tui` / `grammar-debug` / `sync` / `rak`，各带命令清单、可选模块与依赖、默认值、since、摘要），加载注册表不碰任何可选依赖；状态按「内置默认 < 配置 `features` 段 < 环境变量 `RAKUISH_FEATURES`」合并，CLI 的 `--enable=a,b` / `--disable=c` 只折叠成环境变量并按同一链生效，`rakuish --features` 打印后退出；默认「增强开、重功能关」。REPL 新增 `features` / `enable` / `disable` 三个会话命令：`enable` 先 `require` 模块、成功才写回配置（失败回滚），`disable` 只改状态不卸载。命令始终留在 `SESSION-COMMANDS` 里，表项带可选 `feature`，关闭时返回 `code=2` / `op=feature` 并提示 `enable NAME`，不静默落回 Raku；Shell 侧用 `SHELL-FEATURES` 同理。本地插件（`config set plugins on`）不并入。provides 85 → 86，命令表 29 → 32；ADR-0086 / V-411；测试 `t/118` 43 条）。`v1.20.0`（同步里程碑 2：极简 HTTP 中继 + 快照压缩。`Rakuish::Sync::Relay` 是哑客户端（`push` / `pull` / `origins` / `put-snapshot` / `get-snapshot` / `compact`，origin 走 UTF-8 百分号编码，404 快照返回 `Nil`）；`Relay::Server` 用本地文件存每 origin 的 `log/<hex>.jsonl` + `meta/<hex>.json` + `snapshots/<hex>.json`，整批 append 先校验后落盘、重放忽略、`seq` 连续，读取时 meta 与日志末行对账，`start` 支持 0 端口自动分配、`stop` 自连唤醒 accept；`Snapshot` 采集全量业务状态 + 字段 HLC + 删除寄存器 + 各 origin 游标，恢复折成 pseudo-op 交给 `Merge.apply` 并抬高 `_peer_cursor`，新设备走「快照 + 增量」，压缩必须先传快照再截断 `seq <= snapshot_seq`、`compacted_through` 单调、本地 oplog 不裁剪；`Merge` 物化在同一事务多字段共享 HLC 时按 `seq` 取最后一条，保证本地写与远端合并的 `_seq` 一致；中继无鉴权、单线程，留待后续；provides 82 → 85；ADR-0085 / V-410；测试 `t/116` 64 条 / `t/117` 34 条）。`v1.19.0`（本地优先同步层：新增 `Rakuish::Sync::Clock` / `Store` / `Journal` / `Merge` 四个模块，本地 SQLite 是唯一权威，中继只存不可变 oplog 段；HLC 为 18 字符定宽、字符串序即全序；字段级 LWW（`_field_hlc`）+ 删除 LWW（`_row_del`），`_deleted` 由「墓碑 vs 各字段 HLC」物化、晚于墓碑的字段编辑使行复活；比较规则 `hlc > reg.hlc OR (hlc = reg.hlc AND origin > reg.origin)` 在生成端与 apply 端逐字一致；`_applied(origin, seq)` 保幂等，整批失败连带回滚；`seq` 连续无空洞、业务写与 oplog 同事务、删除只写墓碑；新增 `X::Rakuish::Sync`，`DB::SQLite` 仍为运行时可选依赖；不实现租约 / fence / 409 裁决 / 人工裁决，`Relay` 与压缩留里程碑 2；provides 78 → 82；ADR-0084 / V-410）。`v1.18.0`（`debug` 的 Anolis 分屏 TUI：新增 `Rakuish::Debug::Frontend::Tui`，用 Anolis 1.1.0 的 `Screen` / `Cell` 字符网格作模型、布局与 ANSI 绘制自绘 —— 左栏源码（当前行 `>` + 反显）、右栏断点 / 调用栈 / 变量、底部程序输出 / 提示 / `(dbg)`；只实现既有 `Debug::Frontend` role，Session 状态机与命令解释不改，`render-stop` 增加 `script/breakpoints/frames/locals` 视图键（Plain 忽略，`locals` 不额外发协议请求）；Anolis 仍是可选运行时依赖，缺包 / 非控制台 / 终端小于 60×14 自动降级 Plain 并提示 `zef install Anolis`；新增 1 个模块（provides 77 → 78），`Session/Debug` 80 → 94 行；测试断言 `screen-text` 文本网格、不做 ANSI 快照；ADR-0083 / V-409）。`v1.17.0`（grammar / regex 调试：`gprof <脚本>` 用 `Grammar::Profiler::Simple` + 报告模块在 `END` 打规则耗时表，`gdebug <脚本>` 用 `Grammar::Debugger` 逐规则单步（父进程只逐行转发 stdin，`q` / EOF 退出），`rxdebug <正则> <文本>` 用 `Grammar::Tracer` 整段匹配；三个命令全部跑独立子进程、不复用单步调试内核，主进程与 `Eval::Server` 不改；模块探测用 `$*REPO.resolve` 零副作用、不加载 `EXPORTHOW`；Rakudo 2026.11 的 `Proc::Async` 忽略 `:cwd` / `:env`，改用 `RAKUISH_DEBUG_CWD` + `Chdir` 在 mainline 切目录；`LEAVE` 里 `!mark-recorded`，引擎 / notebook 拒绝；新增 4 个模块，命令表 26 → 29，第十个 role `GrammarDebug`；ADR-0082 / V-408）。`v1.16.0`（单步调试模式：`debug <脚本>` 把脚本交给 MoarVM 调试服务器在独立 debuggee 进程里断点 / 单步执行，主进程与 `Eval::Server` 不改、调试期间引擎空闲；命令 `s/n/f/c`、`b/d/bl`、`p/l`、`bt`、`ls`、`threads`、`h/q`；复用可选运行时依赖 `MoarVM::Remote`（`require`，不进 depends），只连 `::1`、每请求带超时、失败杀 debuggee；`p` 只读词法变量不求值；裸 `debug` 仍等价 `tb`，`tb` 只留 `backtrace` 别名；新增 5 个模块，Anolis TUI 留后续，regex/grammar 调试另案；ADR-0081 / V-407）。`v1.15.0`（网络输入源：`http(s)://` 可作为数据源交给 `open-data` / `stream` / `open --net`；`Rakuish::Data::Net` 负责受控下载 —— 双闸（逐次 `:allow-network` + `net.hosts` 白名单）、scheme 默认仅 https、默认拒绝字面私有 / 回环地址、`max-bytes` / `timeout-ms` / `redirects` 限额、下载到 `.rakuish-tmp` 后复用现有加载器并即时删除；新增 `X::Rakuish::Net`（`io/tls/status/timeout/denied/unsupported`）与 `mask-url` token 打码；`HTTP::Tiny` 为运行时可选依赖；DNS rebinding 属已知限制）。`v1.14.1`（Stream 链式阶段丢列元数据的修复：`where` / `sort-by` / `limit` / `skip` / `unique` 之后 `.columns` 不再变空，`.text` / `.csv` 表头顺序稳定，`.drop` 恢复列清单；根因是 `!derive` 用空具名 slurpy 的 `.defined` 判断，改为未定义才继承上游列、显式空列表（`map`）仍清空；与 Frame 无关，Table 来源的流同样受影响）。`v1.14.0`（Duckula `Frame` 一等消费输入：`chart` / `describe` / `stream` / `Display` / `save-data` / `py-put-table` 直接接受 Frame；能下推就下推 —— chart 只选需要的列 + `LIMIT`（默认上限 50,000 行）、describe 用 SQL 聚合、stream 按 `LIMIT/OFFSET` 分批，拿不下再 `table-from-frame` 全量兜底；新增 `to-table` 公共入口。`Table` 仍是 eager 值类型，Frame 只作为输入、不作为返回值）。`v1.13.6`（SQL 桥热路径去冗余 + DuckDB 预热：`first-per-column` 每表只扫一遍、表名 `check-name` 不再重复校验、删掉未使用变量；引擎在某格产出 `Table` 后趁用户看结果的空档同步预热 Duckula / libduckdb，首次 SQL 不再现装载，`RAKUISH_NO_DUCK_PREWARM=1` 可关）。`v1.13.5`（路径显示全项目收口：在 1.13.4 基础上，把 `/` 口径推广到 `Sys::FS` / `Sys` 的全部报错、`Display` 的列表/记录/标量/JSON 档、`Stat` 与 `WriteResult.to-hash`（含 `backup`）、`Table` 的 CSV 单元格、`Shell` 的 `dirs` / 书签 / `which`、`Chart` 返回路径、`cells` 导出、插件加载、`source` / `-e` 脚本报错、诊断定位与 py 解释器报错、eval 启动文件与行号标签；普通字符串中的 `\` 不受影响）。`v1.13.4`（路径显示彻底统一：1.13.2 只覆盖了 `ls-table` / `ls --json` / `ls -R`，REPL 里单个 `IO::Path` 结果（如 `ls(:all).pick`）仍是 `C:/cwd\child`；现在 `Out[n]`、`stat` / `write` 路径行、`pwd`、表格单元格全部显示为 `/`，底层 IO::Path 不变。`v1.13.3` 为 Windows 修改时间修复：Rakudo 2026.11 / Windows 上 `IO::Path.modified` 返回 1969 假值，`ls -l` 日期列、`ls-table` 的 `modified` 列、`ls -t` 排序、`stat` 与 `recent` 的时间过滤全部失效；新增 `Sys::FS::mtime-instant` 用 `nqp::stat(STAT_MODIFYTIME)` 兜底，快照裁剪同步改用。`v1.13.2` 为补全与路径显示修复：`! -t` / `! --tty` 只有紧跟标志的那一词按外部程序名补全，其后参数位补当前目录文件；`ls-table` / `ls --json` / `ls -R` 的路径分隔符统一为 `/`。`v1.13.1` 为终端柱状图每根柱右侧附数值：`bar` 为原始值、`hist` 为计数，数值列右对齐、宽度从柱宽中扣除；V-405 补充。`v1.13.0` 为终端的 bar / hist 改用 `Terminal::QuickCharts` 出真横向柱状图，line / scatter 仍由 Text::Plot 负责；新增 `Chart::QuickCharts`（priority 85，bar|hist → dumb），dumb 的 auto 顺序变为 quickcharts > terminal > gnuplot > plotext，`--backend` 白名单同步；V-405。`v1.12.0` 为会话快照生命周期收尾：Windows `MoveFileExW` 原子替换底稿 + `.bak` 轮转兜底（T2）、启动时清理历史快照（T1）、`RAKUISH_SNAPSHOT_MAX_VARS` 条数上限与「超限必须可见」（T3）、只读 `snapshot` 命令（T4）、`RAKUISH_CELL_OUT_MAX` 单格输出上限（T5）；新增 V-220a。`v1.11.0` 为 `chart` 后端补齐 V-404：新增纯 Raku `terminal`（Text::Plot，priority 80）与 Python `plotext`（45），dumb 的 auto 顺序为 terminal > gnuplot > plotext，`--backend` 白名单同步；两者都是运行期探测的可选依赖，显式不可用直接报错、不静默降级。`v1.10.2` 修复未安装 Text::Plot 时 `chart-text-run` 只回 `ok/error`；`v1.10.1` 为 Windows gnuplot PATH 兜底；`v1.10.0` 为 `chart` 后端选路层 V-403：native / gnuplot / matplotlib，`--to html|svg|png|dumb`、`--backend auto|native|gnuplot|py`。1.9.0 为终端文本图，1.8.0 为内存值，1.7.0 为 chart 命令 + 自包含 SVG/HTML，更早历史见 `CHANGELOG.md`） |
| CI | `tools/ci.sh` 双平台实测；GitHub 侧 1.25.3 起由自建 runner `raku-ci-01`（`149.104.27.133`，`/opt/actions-runner`，Rakudo v2026.11）执行，首个绿跑待确认；Gitee 侧不触发。部署与安全边界见 `docs/CI.md` §8 |

**安装时如果 precomp 或 `rakuish.exe` 被锁**：先结束残留 `rakuish` / `rakudo`
进程；Windows 上测试/交互进程可能持有 precomp 内存映射。不是代码 bug。

---

## 3. 架构地图

```text
bin/rakuish
  ├─ REPL（TTY）──> Rakuish::Eval::Proxy ──协议──> 子进程 Rakuish::Eval::Server
  │                  │                             └─ Rakuish::REPL::Session（真的那个）
  │                  │                                ├─ 输入分类（! / Shell 薄层 / Raku）
  │                  │                                ├─ 当前格 EVAL + 顶层状态扫描
  │                  │                                ├─ rc / prompt / set -o（0.90）
  │                  │                                └─ 渲染 / 历史 / 配置 / hooks
  │                  ├─ 行编辑 / prompt / banner / 补全 UI
  │                  ├─ Kernel.execute（Policy + 审计）
  │                  ├─ `!` 的 chunk 帧 → 终端（0.90，ADR-0024）
  │                  └─ `! --tty` 的真实执行（父进程持终端）
  ├─ -e / 脚本 / 管道 ──> 进程内 Rakuish::REPL::Session（整份源码一个 cell）
  └─ 引擎崩溃 ──> Eval::Proxy 重启子进程 + 从快照恢复 + 重跑 rc + 如实报告

lib/Rakuish/
  Sys                  会话 cwd/env/root + resolve + try-op + jobs
  Sys::FS              文件 API（IO::Path）
  Sys::Proc            argv-only 进程 API（Proc::Async 真流式）
  Result               Result/Stat/WriteResult/异常族 + render 门面
  Result::Renderer     text/json/markdown
  Data                  open/save + JSON/CSV
  Data::Table           结构化值 + where/select/join/schema/types
  Data::Engine          引擎角色（query/execute/tx/tables/schema）
  Data::Engine::DuckDB  可选 DuckDB 适配器
  Data::Engine::SQLite  可选 SQLite 适配器
  Data::Pager           explore 分页
  Chart                 自包含 SVG/HTML 渲染 + chart-run（内存值 / 落盘 / 浏览器）+ chart-text-run（TTY ASCII，Text::Plot 可选）
  DSL                   普通 sub + bind-session + cmd 桥
  Command               Command/CommandSpec/Registry
   Kernel                前端唯一入口：Request / Policy / execute（0.76，ADR-0013）
   Display               内容级展示包：text/markdown/json + 协商（0.78，ADR-0016）
   Audit                 统一审计：字段白名单 / seq / 落盘 / 轮转（0.80，ADR-0018）
   Eval                  引擎子进程父侧客户端：协议 / 崩溃检测 / 重启（0.83，ADR-0021）
   Eval::Server          引擎子进程入口（它才是完整 Session 的宿主）
   Eval::Proxy           冒充 REPL::Session，让 Kernel 与审计不感知进程边界
   Snapshot              会话快照：可序列化判定 / 捕获 / 原子落盘（0.84，ADR-0022）
   Sync::Clock / Store / Journal / Merge   本地优先同步（1.19.0，ADR-0084）
   Sync::Relay / Relay::Server / Snapshot  中继与快照压缩（1.20.0，ADR-0085）
   Feature               可插拔功能层：注册表 + 三入口 + 懒加载（1.21.0，ADR-0086）
   Search / Search::Panel  `seek` 精确搜索：过滤器组合 + rg 加速（1.24.0，ADR-0089）
   REPL::Session/Sync    `sync` 控制面命令（1.23.0，ADR-0088）
  REPL::Chrome          banner/prompt/颜色/耗时格式（纯展示，0.62）
  REPL::Session         会话、扫描器、渲染、配置、_ / Out
  REPL::Shell           日常命令薄层
  Incomplete            多行续行

（0.81.0 / ADR-0019 删除：Sandbox、Agent、Agent::Server、Agent::Worker、
  bin/rakuish-agent。Agent 代码在 v0.80.4 tag 里，需要时按 ADR-0019 §5 取回。）
```

### 3.1 四条边界

1. **所有文件/进程操作必须过 `Sys`**。REPL 对象、快捷键、Shell 薄层都不能
   绕过 `Sys` 直接 `spurt` / `Proc::Async`。
   **理由不是安全**（0.81.0 起没有沙箱），而是三件事：统一审计能落在同一处、
   `Result` 语义一致、`root` 边界与超时/输出上限只有一套实现。
   0.76 起再加一层：**前端只能调 `Kernel.execute(Request)`**，不直接调
   `Session.eval-line`（V-182）；`Policy` 由内核强制执行、前端只能收窄（V-183）。
   0.78 起 `op` 通道只开 `capabilities`（不碰文件/进程/源码），其余 501 ——
   Agent 删除后这个通道只是 `Kernel` 的自描述接口，**没有第二个前端在用**。
2. **外部命令只接 argv**，永不拼 shell 字符串。
3. ~~Agent 只接结构化 op~~ —— **0.81.0 撤销**（ADR-0019）。现在**只有本机**
   REPL / `-e` / 脚本，Raku 源码直接 `EVAL`，`!` 直接起进程，没有
   `allow-exec` / `allowlist` / `allow-code-exec` / `allow-sql` 任何开关（V-198）。
   **不要再加回「默认关闭 + 开关打开」的形态**：那等于承认「打开就安全」，
   是 0.79–0.80 反复否掉的牌子。
4. **显示分两层，不要混**（0.78）：`Display::Bundle` 管**内容**
   （text 必有 + 可选 markdown/json），`Session.render` 管**装饰**
   （颜色、`Out[n]`、`COLUMNS` 分列）。颜色塞进 bundle 会让它退化成 TTY 专用；
   `Out[n]` 塞进去会让 Agent 收到终端标签。
5. **审计只有一个写入函数**（0.80）：`Rakuish::Audit.record`。Kernel 走
   `LEAVE`（正常/拒绝/异常都记）。0.81.0 起 Agent 删除，写入点只剩这一个 ——
   所以「每次操作一条」比之前**更容易**保证，不是更难。
   `Audit`（安全）/ `log-line`（人读抄本）/ `trail`（调试）/`display`（内容）
   四者**不合并**（V-196）。

### 3.2 求值模型（重要）

REPL 不重放历史。每格：

1. 扫描当前源码的顶层 `my/our/state`，转成 `%STATE` 别名；
2. 顶层 `class` / `role` / `grammar` 统一改写成 `my class` / `my role` /
   `my grammar`，避免 `EVAL` 把包装进 `GLOBAL` 导致重放时 Redeclaration；
3. 缓存纯 `sub` / `use` / `class` / `role` / `grammar` 声明格；类型声明
   **原位替换**缓存以保持继承/组合的依赖顺序，失败时回滚；含 phaser 或
   混有其它语句的格不缓存；
4. 只 EVAL **当前格 + 纯声明 prelude**，绝不重放执行语句；
5. 成功值进入 `@!out`，供 `_` / `Out[n]`。

不要通过“重放整份历史”来修任何状态问题，会重新引入 P0-1 的副作用问题。
持久的是**名字可见性，不是类型对象身份**（SPEC V-153）。

---

## 4. 从 v1 到 v3：为什么换架构

### 4.1 v1：Raku eval 环境

最早仓库是 `raku-eval`，后来改名 Rakuish。v1 的结构大致是：

- `RakuEval::Incomplete`：多行输入判定；
- `Rakuish::Platform`：平台差异隔离；
- `Rakuish::Eval`：求值 + `Out[n]` 渲染；
- `Rakuish::Loop`：交互循环、历史、补全、`%magic`；
- `Rakuish::Slow`：慢档/真 `sh` 后端；
- 后续加入 shell 引擎、后台 daemon、JSON server、`.repl` 重放、配置/alias。

v1 的产品形态是 **IPython 式 Raku 环境 + shell 逃生口**：
`!` 走 shell，反引号捕获，`%run/%load/%time/%config` 等 magic，
auto-shell 会把“看起来像命令”的输入交给 shell。

**贡献**：`Out[n]`、行编辑/补全、历史、配置、`%time`、脚本运行这些交互体验
方向是正确的；问题在于它逐渐长成“两套语言 + 两套执行栈”。

### 4.2 v2：API v2 的 bash 子集

v2 是 v1 的“新栈”：

```text
Parser → AST → Executor → Builtin
```

- 用 Raku 实现 bash 子集：`$VAR`、`|`、`>`、`&&`、`test`、`export`、
  heredoc、glob、`[[ ]]` 等；
- 独立 shell 引擎进程 `bin/rakuish-sh`，真 `bash` / `native` 双后端；
- `%magic` 第二套命令语言；
- 后台 daemon、JSON batch / TCP server；
- 自建 `Platform::Path` / `Stat`；
- v2 与 v1 legacy 栈可切换，长期并存。

**为什么失败**：不是差几个 bug，而是底座选择错误。v2 审计列出的 7 个 P0
（`rm -r`、`test -L`、`ls -la`、管道挂死、TCP 无认证、双栈漂移等）是
“自建 bash 语义”的必然产物：

- 自建 Path 丢 `IO::Path` 能力；
- 自建 Lexer 要自己解析 flag；
- 用临时文件模拟管道，挂死/撑盘；
- shell 字符串协议 + 手写 socket，认证/编码都难；
- 两套语言、两套执行栈长期漂移。

**贡献**：v2 的 `Result` 化、错误展示、配置/alias、补全、JSON 传输思路被保留；
但它不应被“修好”，而应被删除。

### 4.3 v3：Raku 原生（当前）

0.29–0.34 逐步落地，0.34.0 删除 v2：

- `Rakuish::Sys` 会话级系统出口；
- `IO::Path` 替代自建 Path；
- argv-only 进程 API；
- `Result` 类型 + 多格式渲染；
- DSL / Command 注册表；
- 无 magic 的 REPL；
- ~~Agent 结构化 op + Sandbox~~（0.81.0 删除，见 ADR-0019）；
- 0.39 以后加数据层、DuckDB/SQLite、`explore`、配置/hooks。

**关键提交**（Git 历史可查）：

- `6c04f15` 建仓，`c547827` Incomplete；
- `71860a9` v1 真 sh Slow 后端；
- `29de8c4` API v2 新栈接管；
- `278b4ee` 删除 v2，0.34.0；
- `3ee1980` / `360eb38` / `3275149` / `dfd1cb6` v3 Phase 1–4；
- 0.39–0.61 见 `git log --oneline`。

---

## 5. 现在这套架构是最优的吗？

### 5.1 对“本地全权限 shell + 数据环境”这个目标：是正确底座

**优点**：

- 单一语义：输入落到哪一层明确，没有 auto-shell / magic 歧义；
- `Sys` 是唯一出口，审计与 `Result` 语义都能集中在一处；
- `IO::Path` / `Proc::Async` 直接使用 Raku/OS 能力，不自建半套；
- 结构化 Result / Table 对交互与脚本都友好；
- 数据层与系统层分离，DuckDB/SQLite 可选，不拖核心安装。

### 5.2 但它不是“绝对最优”

以下是下一任接手者应该知道的真实弱点：

1. **REPL 状态扫描器是权宜方案**
   - 顶层 `my/our/state` 与纯声明格（含 `class/role/grammar`）可跨格；混合格、
     嵌套块内声明、含 phaser 的声明仍不持久。
   - 类型声明每格前置重放，生成**新** type object：对象身份不跨格，`.^name`
     带外层包名。持久编译器/常驻 cell 服务是更彻底的方案，但工程量大。
2. **Shell 薄层是影子 API**
   - `ls/read/...` 在 `Sys` 之上又有一套参数解析；要持续防止两套语义漂移。
   - 新命令应先问：这是 `Sys` API，还是 Shell 观感？不要两边都加。
   - **命令名登记已收口**（0.77.0 / V-188 / ADR-0015 §2）：`COMMAND-GROUPS`
     是唯一声明处，`COMMANDS` / `SHELL-COMMANDS` / 帮助索引 / 补全 / 渲染层的
     op 名单都由它生成。新增命令从 ~9 处降到 4 处（组声明 / `usage()` 文案 /
     `OPTIONS`（仅当真有 flag）/ `given` 分发体）。
   - 仍手写的两处由 `t/37` 双向守着：`usage()` 每个名字都要有文案，
     `given` 分发表里不许有表外分支、表里每个名字都要有分支。
   - 历史教训（别再犯）：`hint` / `plugin` 有完整用法、`help hint` 可查，
     却从不在 `COMMANDS` 里 —— Tab 一直补不出来。任何「新命令要手工登记 N 处」
     的设计都会重演这个错误。
3. **记账已收口，但只到 history 这一层**（0.77.0 / V-189 / ADR-0015 §3）
   - `eval-line` 已拆成 `!eval-line-body`（执行）+ `!finish`（记账），会话级命令
     与失败的 Raku 格都进 `history`，`!-1` / `!n` 与 `history` 编号同源。
   - **`@!out` / `$!index` 仍留在原来的三处**（`!eval-raku` / `!` 执行 /
     Shell 薄层）：格号语义与「失败格不占 `Out[n]`」的既有契约绑在一起，
     动它会让编号全面漂移。想让「记账」也覆盖 `@!out` 时，必须同时改
     `t/07` 的契约断言，而不是悄悄挪写点。
   - 0.75 的会话日志仍挂在入口主循环（唯一同时拿到输入/结果/渲染文本的位置），
     等 `DisplayBundle` 落地再决定是否并入 `!finish`。
4. **超时不是 kill**：`exec` 的底层超时会真的终止子进程（V-148），但 Raku
   线程无法强杀 —— 纯文件 I/O 被判超时后仍在后台跑完（结果丢弃）。
   别把「响应及时」当成「已 kill」。0.81.0 删掉 Agent 后，
   「deadline 回 504 / worker 硬取消」那两套都随之删除（ADR-0002 / ADR-0004）。
5. **`root` 是防误操作，不是安全隔离**（0.81.0 改名定性）
   - canonical symlink 校验能挡「手滑越出工作目录」，挡不住任何有意的访问；
     同一用户能做的事，Rakuish 里都能做 —— 这是设计目标（V-199）。
   - 异常类 `X::Rakuish::Sandbox` 已改名 `X::Rakuish::Bound`；见到旧名说明
     读的是 0.80.x 及更早的文档。
6. **Table / query() 仍以物化为主**（0.67 提供 Cursor 旁路）
   - `query(:max-rows)` 把 LIMIT 下推进 SQL、`batches` 惰性分批、
     渲染有 `:max-rows` 上限，大结果不再一次拼成巨型字符串 / JSON。
   - `query()` 与 `Table` 仍是全量行 Hash；0.67 起需要惰性执行时改用
     `Engine.cursor()`（DuckDB `:stream` / SQLite 逐行，V-158 / ADR-0004）。
     两者并存，不要把 `Table.batches` 当成惰性查询。
   - Parquet 是显式授权的外部访问例外（V-152），别把它当默认能力。
7. ~~常驻服务~~ —— **0.81.0 删除**（ADR-0019）。Rakuish 没有守护进程、
   没有监听端口、没有客户端连接；唯一形态是一个前台进程。
   需要远程/并发调用时按 ADR-0019 §5 重开，不要在应用层再长一套。
   - 仍是本地可信服务：无开机自启、无跨进程 Engine 共享、无速率限制。

### 5.3 建议的方向

- **保留 v3 底座**，不要回退到 bash/parser；
- 0.67 已交付 **流式 Cursor / 连接级 worker 硬取消**（ADR-0004），
  0.68 已交付 **CSV 受控外部读写 / Engine 元数据补全**（ADR-0005），
  0.69 已交付 **CSV 方言 / describe 值 API / 补全增强**（ADR-0006），
  0.66 已交付 Vi/hints / 插件；**SQL AST 级补全与可恢复游标已明确不做**，
  剩余未排期方向只有 CSV 方言精细控制、SQL 元数据 `describe` 的扩展统计，
  不是再加 shell flag；
- REPL 若要彻底解决状态，做 **持久求值器**，而不是历史重放；
- 不要为了“像 shell”恢复 `%magic` 或 auto-shell。

---

## 6. v1/v2 中值得保留的东西

| 来自 | 东西 | 现状 |
|---|---|---|
| v1 | `Out[n]` / 历史 | 已完成，且补了 `_` |
| v1 | 行编辑 / Tab 补全 / 历史文件 | 已接 `Terminal::LineEditor` |
| v1 | 配置 / alias / 启动配置 | 已做 `config`/`alias`/`hook` |
| v1 | `%time` 计时 | 变成 `timed` / `bench` / `perf` + prompt 每格耗时（0.62），不恢复 magic |
| v1 | `%load` 载入文件 | 用 Raku `EVALFILE` / 脚本；未做专用命令 |
| v1/v2 | 错误展示 / 结果渲染 | 收敛到 `Result.render` |
| v2 | `Result` 化、JSON 传输 | 保留并重做 |
| v2 | Shell 日常观感 | 保留为薄层，但不接 bash 语义 |

**不要复活**：

- `Parser` / `Pipeline` / 临时文件管道；
- 自建 `Platform::Path` / `Stat`；
- 独立 shell 引擎 / daemon / shell 字符串协议；
- `%magic` / auto-shell / 反引号 shellq；
- v1/v2 双栈并存；
- 无界历史重放。

---

## 7. 必须守住的契约

1. **入口不猜**：`!` 与 Raku 表达式由用户显式选择；没有隐藏的第三层。
2. **argv-only**：外部命令不经过 shell。
3. **会话级 cwd/env**：不 `chdir`、不改 `%*ENV`。
4. **一条出口**：所有文件/进程操作过 `Sys`。
5. ~~Agent 无 eval~~ —— **0.81.0 撤销**（ADR-0019）：只有本机，源码直接 EVAL、
   `!` 直接起进程。**不要加回任何「默认关闭 + 开关」的权限闸门**（V-198）。
6. **Result 双形态**：结构化 `value/out` + text 渲染缓存。
7. **不重放历史副作用**。
8. **Shell 薄层不绕过 `Sys`**（审计与 `Result` 语义靠这条成立，不是为了安全）。

违反其中任何一条，先停下来改设计，不要用测试“修绿”。

---

## 8. 文件与职责

| 文件 | 职责 | 改动注意 |
|---|---|---|
| `bin/rakuish` | 入口、REPL、`-e`、脚本、hooks | 版本常量与 META 同步 |
| `Sys.rakumod` | cwd/env/root/resolve/try-op/jobs | 任何路径操作过 resolve；中间 symlink 逐段 readlink 校验（V-157）；Windows 用 `all-drives`；`root` 只做防误操作（V-199） |
| `Sys/FS.rakumod` | 文件 API | 读/写/stat 抛异常；rm/cp 返回 Result |
| `Sys/Proc.rakumod` | argv 进程 / `tty-exec` 直通 / `pty-exec` 捕获 | `Proc::Async.start(:cwd,:ENV)`；直通用 `bind-stdio`、无超时；PTY 用 `:pty`、可超时/截断 |
| `Result.rakumod` | 类型 + 异常 | 不破坏 render 契约 |
| `Result/Renderer` | text/json/markdown | 稳定键序、路径 `/` |
| `Data.rakumod` | JSON/CSV/Parquet open/save | 只经 Sys；Parquet/CSV 外部读写需显式 `:allow-external` |
| `Data/Table.rakumod` | Table 值/schema/types/describe/batches | 单行 Hash 归一化、类型保留 |
| `Data/Cursor.rakumod` | 惰性游标（batches/rows/take/close） | 显式 Iterator + fetch；不嵌套 gather |
| `Data/CsvOptions.rakumod` | CSV 方言白名单 | 纯函数；读用 ? 绑定、写只拼校验过的字面量 |
| `Data/Engine*` | 数据库适配 | 可选依赖、只读默认、超时、`cursor()`、`describe()`、CSV/Parquet 外部读写 |
| `Data/Pager.rakumod` | 分页 | 非 TTY 返回文本 |
| `DSL.rakumod` | 短 sub / cmd | 不引第二套语法 |
| `REPL/Chrome.rakumod` | banner/prompt/颜色/耗时格式 | 纯展示，不求值、不解析输入 |
| `REPL/Keymap.rakumod` | Vi/Helix 模态语义 + 行编辑器子类 | 只绑已有 edit action；构造失败自动回退 |
| `REPL/Hints.rakumod` | 上下文提示 | 纯函数；管道下不输出 |
| `REPL/Plugins.rakumod` | 显式本地 Raku 插件 | 默认关闭；加载即执行本地代码，不是沙箱 |
| `REPL/SqlComplete.rakumod` | SQL 上下文补全 | 纯函数；别名/前缀列/大小写；异常退化成空补全 |
| `REPL/Complete.rakumod` | 补全/建议纯函数（0.100） | 公共前缀、子序列模糊回退、建议后缀；无状态 |
| `REPL/Session.rakumod` | 输入分类/EVAL/渲染 | 不重放历史；顶层类型词法化；`need Rakuish::Data` 避免同名导出覆盖（V-165） |
| `REPL/Shell.rakumod` | shell 观感 | 只翻译成 Sys；文件名参数只展开 `* ?` |
| `Audit.rakumod` | 统一审计账本 | 字段白名单；源码只记指纹 + 字节数；落盘失败不能弄崩业务 |
| `Incomplete.rakumod` | 续行 | 纯逻辑 |

测试：

- `t/01` FS、`t/02` Sys、`t/03` Proc、`t/04` DSL/Command；
- `t/05` REPL、`t/07` 入口；
- `t/08` 渲染、`t/09` 展示、`t/10` Shell、`t/11` Table；
- `t/12` DuckDB、`t/13` SQLite、`t/14` explore、`t/15` 界面与计时、
  `t/17` Parquet / 大结果、
  `t/18` 类型声明跨格 / glob 转义与嵌套 brace、
  `t/19` Vi/Helix 模式 / hints / 插件、
  `t/20` 流式 Cursor、
  `t/22` CSV 受控外部读写、`t/23` SQL 上下文补全、
  `t/24` CSV 方言 / V-165 名字解析、`t/25` describe 值 API / 补全增强、
  `t/26` 交互式子进程 TTY 直通（非 TTY 守卫 / 元选项 / 真 PTY 集成）、
  `t/27` Ctrl-C 中断输入（值 API + 真 PTY）、
  `t/28` PTY 捕获 / 超时 / 截断、
  `t/29` PTY 能力探测失败路径 / 先剥离后截断 / 结果标记、
  `t/30` `tty-exec` 期间 SIGINT 归属契约（真 controlling terminal + `\x03`，
  Windows skip）、
  `t/32` 进程组交接（`posix_spawnp` SETPGROUP，Windows skip）、
  `t/33` 结果着色与输入行高亮的纯文本等价 / 非 TTY 零 ANSI、
  `t/34` 用户层命令（选项补全 / doc 内省 / 目录栈 / 会话日志）与 P0 订正、
  `t/35` 内核入口与策略（双路径逐字段对账 / 拒绝不推进 `Out[n]`）、
  `t/36` Windows 控制台码页（非交互不改 / 还原幂等 / 管道中文）、
  `t/37` 命令名单一数据源与输入序/格号分离（双向一致 / `!-1` 语义）、
  `t/38` 展示包（格式协商 / 降级如实 / 内容与装饰分界）、
  `t/39` 流式分帧与取消（帧顺序 / 超限 / cancel 三条边界 / 传输层）、
  `t/40` 统一审计（字段白名单 / 每次操作一条 / 早返回回归 / 双前端对账 / 落盘）、
  `t/31` `tty-exec` 交接期 termios 快照恢复（canonical 基线 PTY，
  Windows 只跑 2 条退化断言）；
  `t/18` 另含 0.69.1 失败格 stderr 回归；
- `t/51` provides/版本与文档守卫（README / MANUAL / HANDOFF / ADR-INDEX / CHANGELOG / README.en）、`t/52` 全模块加载。
- `t/62`…`t/82`（0.116 之后陆续补充）：use/import、方法补全、`who`/`rerun`、notebook 前端与 Jupyter 包装、
  audit 命令、source、导出、Arrow IPC 三件、Windows Job Object、`MAIN` 分派、buf 渲染、Ctrl-C 子进程、
  Table 上的 SQL、P0 回归、显示协议、`store`、`errors` + `recall`（文件名即契约）。
- `t/83-pipe.t` 管道三段（引擎内 / 父进程交互式 / `--pipe` 透传）、`t/84-session-split.t`
  Session 拆分的结构守卫（34 条：role 归属正反两向 + 行数上限 + 组合后运行时）。
- `CHANGELOG.md`（逐版本变更日志，0.142.0 起）与 `README.en.md`（英文入口）由 `t/51` 守着：
  最新一节必须等于 META6 版本，中英 README 必须互链。
- `tools/ci.sh`（可复核的 CI 入口）、`docs/CI.md`（CI 状态与启用配方）、
  `docs/ADR-INDEX.md`（ADR 的仓库内决策索引与品类变更登记）
  均为 0.80.1 新增；**云端自动触发未启用**，见 `docs/CI.md`。

---

## 9. 开发流程

```bash
# 1. 改代码
# 2. 单测
raku -Ilib t/xx.t
# 3. 全量
bash tools/run-all.sh
bash tools/ci.sh             # 平台无关；报告写进提交说明
# 4. 安装验证
zef install . --force-install
# 5. 版本
# META6.json + bin/rakuish + bin/rakuish-agent
# 6. 文档三联
# README / MANUAL / SPEC / ROADMAP / HANDOFF
# 7. 提交
```

规则：

- 新模块必须加入 `META6.provides`（`t/51`）。
- 新能力必须有正向 + 反向断言。
- `lib/` 改动后跑全模块 `require`（`t/52`）。
- 版本常量与 `META6` 同步；`t/51` 守护。
- **推送前跑 `bash tools/ci.sh`**（0.80.1），把 `files/assertions/result`
  写进提交说明；只看退出码或只数 `not ok` 都会漏判，见 `docs/CI.md` §3。
- **每个发布版本打 annotated tag**（0.80.1 起）：`git tag -a v0.x.y -m ...`，
  推送后用 `git ls-remote --tags origin` 核对。0.7x 整段漏打是 0.80.1 补的账，
  最新 tag 曾长期停在 `v0.26.0`。**0.130.0–0.136.0 七个版本在 2026-11-26 补打**
  （tagger 日期取各自发布提交的日期，消息末尾标「补打」）；补打前最新 tag 停在
  `v0.129.0`，与「版本号已到 0.136.x」自相矛盾。
- **发布后核对版本三元组**：`META6.json` / `bin/rakuish` / `CLI.FALLBACK_VERSION` /
  `Kernel::Notebook.KERNEL-VERSION` 与 README / MANUAL / HANDOFF / ADR-INDEX
  标题必须一致（`t/51` 只覆盖其中一部分，其余靠肉眼比对）。
- **临时夹具必须在测试开头清理**（0.79.1）：`$*PID` 会复用、上次测试中断时
  结尾清理根本不执行；`Sandbox.audit` 是 `:append`，残留两行就能让「2 行」
  变成 4 行（只在 `zef install` 里暴露，`prove6` 反而全绿）。
- **涉及 Failure 的修复要用压力循环 + `$*ERR` 重定向验收**（0.79.1）：
  unhandled Failure 在 DESTROY（GC 时）才吐，单次调用看不到是运气，
  不是修好了。`t/33` 的做法可直接抄。
- Windows/Linux 都跑 `tools/run-all.sh`；Linux/WSL 另跑
  `python3 tools/tty-check.py` 做真 TTY 交互自检；Windows 的**控制台模式**
  （termios 对应物）不在 `prove6` 覆盖范围内，跑
  `python3 tools/tty-termios-win.py`（真 ConPTY，退出码 0/1/2）。

---

## 10. 已知缺口与风险

| 项 | 现状 | 风险 |
|---|---|---|
| ~~Agent OS 级硬取消~~ | 已随 Agent 线删除（0.81.0） | 需要硬取消时按 ADR-0019 §5 重开；`exec` 自身的超时仍会终止直接子进程（V-148） |
| 多客户端 daemon | 已随 Agent 线删除（0.81.0） | 现在没有任何监听端口；需要远程执行时按 ADR-0019 §5 重开 |
| ~~worker 模式~~ | 0.67 的 `--worker` 已删除（0.81.0）；0.83 起是**求值引擎子进程** | 引擎子进程不是 daemon：一会话一进程，协议串行 |
| CSV 外部读写 | 与 Parquet 共用 `:allow-external`（0.68）+ 7 项方言白名单（0.69，V-162） | 不做编码 / 多行字段精细控制 / 分区写出；方言只在 Raku 层 |
| describe 值 API | Table.describe + Engine.describe 默认实现（0.69，V-163） | 大表 count(distinct) 不承诺性能；不做直方图 |
| SQL 上下文补全 | 纯函数 + 别名/前缀列/大小写（0.68 / 0.69） | 只识别 '...'/"..."；**不做 SQL AST 解析**（V-908） |
| REPL 同名导出 | Session 改 `need Rakuish::Data`（0.69，V-165） | 新增导出同名 sub 时仍需留意 EVAL 词法作用域 |
| Table 大结果 | 0.67 `Engine.cursor()` 真惰性；`query()` 仍物化 | 游标一次性、无事务一致性快照 |
| `class/role/grammar` 跨格 | 纯声明格可持久（0.65） | 混合格 / 类型对象身份仍受限 |
| glob 转义/嵌套 brace | 已实现（0.65，`Sys.glob` / Raku `glob()`） | Shell 薄层文件名参数只展开 `* ?` |
| Vi/Helix 模态 | 已实现（0.66，ADR-0003）；0.70 `tools/tty-check.py` 自动验收 | 真实终端光标手感仍需人工确认；子类依赖 LineEditor 0.0.23 内部 |
| 交互式子进程 | 0.70 `tty-exec` / `! --tty` 显式 TTY 直通（V-167 / ADR-0007） | 输出不进 `_`；无超时需自行结束；行编辑器挂起读理论上可能吞首字符（PTY 测试已验证未发生） |
| PTY 捕获 | 0.72 `pty-exec`；0.72.2 版本+isatty 双检、先剥离后截断（V-170 / V-172） | 只捕获 stdout，stderr 合流（`value<stderr-merged>`）；**没有 stdin 写入**，跑交互式 REPL 会挂到超时（要真交互用 `tty-exec`）；超时 kill 直接子进程、不承诺杀孙进程；需 Rakudo ≥ 2025.12，旧版返回 `code=127` 而非静默降级 |
| Ctrl-C 中断 | 0.71 输入中断（V-168）；0.85 起求值中由 `Eval::Client` 接管 SIGINT，归因 `op=interrupted` / `code=130`（V-221…V-225 / ADR-0023） | 输入阶段仍是行编辑器；求值中是 kill 引擎 + 重启 + 快照恢复（状态可能不完整）；子类构造失败回退原生 `CLIInput` 时是 0.70 行为 |
| `tty-exec` 期间 Ctrl-C | 0.72.3 真 PTY 契约（V-173 / ADR-0009）；0.73.0 起由进程组交接实现，Ctrl-C 由终端驱动直接投给前台子进程组 | SIGINT tap 只剩交接窗口；Windows 与降级路径仍是同组 + tap；子进程忽略 SIGINT 时按无超时边界一直等 |
| job control / 进程组切换 | **0.73.0 已实施**（V-175 / ADR-0010 §6）：`posix_spawnp` + `SETPGROUP` + `tcsetpgrp` + 自建 `waitpid`，真 PTY 11 断言（`t/32`） | 只做前台交接：**不做 `&` / `jobs` / `fg` / `bg` / Ctrl-Z 作业管理**，Ctrl-Z 会把子进程停住而 REPL 等在那儿；不做 SIGWINCH 转发与孙进程树回收（V-905）；Windows 无对应语义（`CTRL_C_EVENT` 不能投递给进程组）；`cwd` 依赖 `posix_spawn_file_actions_addchdir_np`，缺失时降级并标 `job-control=False` |
| 结果着色 | 0.74.0：`Session` 按入口的颜色能力着色路径列表 / `ls -l` / `Out[n]` / 错误行 / `help()` / `env()` / `stat` / 写入结果（V-176 / ADR-0011） | 列宽按纯文本算，颜色只插零宽转义；`Result.render-result(text)` 与 Table 仍不掺 ANSI。**0.77.0 修**：`IO::Path.x` 在本版 Rakudo 的 Win32 上会抛、被 `try` 吞成 False，Windows 因此从未把 exe 标绿；现改为 POSIX 看执行位、Windows 看扩展名。**0.79.0 修**：`.l`/`.d` 对不存在的路径返回的是 Failure（不抛），`try` 挡不住，最后在 DESTROY 往 stderr 吐 unhandled Failure；**0.79.1 真修**：链式 `.so` 里的 Failure 仍是临时值、GC 时照样吐；改为先落到标量再 `.defined` 消费 |
| 输入行高亮 | 0.74.0：覆盖 `visible-input-field-string`（`HlField`），emacs / vi / helix 共用（V-177 / ADR-0011 §4）；**0.97.0 补跨行引号**：Session 续行时经 `set-continuation` 传已提交源码，下一行开头若在未闭合 `"..."` / `q[...]` 内则整段染字符串色（`t/33` 10 断言，纯文本等价仍成立） | 仍不染正则字面量 / heredoc / pod / 插值块 `{$x}` 里的代码（要真词法器）；**依赖 LineEditor 内部**（scroll-cursor / available-width）；回退到原生 `CLIInput` 时无高亮 |
| 大文件读 | 0.97.0：`head -n` / `tail -n` 走 `sys.read-lines(:head/:tail)` 流式按行读，不受 `read` 的 1 MiB 全文上限；`read` 超限报错给出 `read-lines` / `stream` / `:max-bytes` 三条出路（`t/10`） | `tail` 仍需扫到文件尾（只在内存留 n 行，不物化全文）；真正 O(n) 的尾部 seek 未做 |
| 展示包 | 0.78.0：`Display::Bundle`（text 必有 + markdown/json 可选 + 协商），`Kernel.bundle` / `present`（V-184 / ADR-0016）；**0.81.0**：Agent 的 `display` 字段随 Agent 线撤销，bundle 本身保留 | **不提供 `html`**（没有任何渲染路径能产出）；markdown 只对表格类内容（table / records）原生，其余降级为 text 并在 `format` 里如实标注；`Result.render('markdown')` 渲染的仍是 Result 外壳，与 bundle 不是一回事 |
| op 通道 | 0.78.0：`kind=op` 只开 `capabilities`（V-186 / ADR-0016 §6）；0.81.0 起它是 `Kernel` 的自描述接口，**没有第二个前端在用** | 文件/进程类 op 仍 501；`sandbox` 相关的 403 / root 越界语义随 Agent 删除 |
| 统一审计 | 0.80.0：`Rakuish::Audit` 唯一写入函数（V-194…V-196 / ADR-0018），默认落盘、`RAKUISH_AUDIT` 覆盖、`RAKUISH_NO_AUDIT` 关闭；`t/40` | **不防篡改**（同用户可写日志文件）、**不是事前阻止**；`Audit` / `log-line` / `trail` / `display` 四者刻意不合并 |
| 发布工程 | 0.80.1：`v0.80.0` tag、`tools/ci.sh` 双平台实测、清 `v/` 与 2 个测试残留、修 `HANDOFF` 日期 / `PROPOSAL` 状态 / 三份自审定位、补 `ADR-INDEX.md` 与 `CI.md` | **云端 CI 自动触发未启用**（Gitee Go 需网页端开通 + 构建机预装 Rakudo）；真 PTY / ConPTY / `zef install` 仍按 §9 验收清单手工跑；**拿真实任务用一两周**尚未开始 |
| §6 方向议题（权限交给系统 + 常驻引擎） | **已终结**（0.81.0）：三层探针证明 rakupp 缺 `:pty` 与 async socket 收尾，而那两项之所以成为问题，是因为要给 Agent 一个安全执行环境；用户据此决定放弃 Agent 线、做全权限本地 shell（ADR-0019） | V-906 标为**不做且已终结**；探针数据保留在 `docs/PROBE-2026-11-1*.md`；Agent 代码可从 `v0.80.4` 取回，重开前提见 ADR-0019 §5；**0.121.1 起 rakupp 线彻底终结**，只支持标准 Rakudo（ADR-0046） |
| 全权限本地 shell | 0.81.0：删除 Agent / Sandbox / 协议（1695 行），`X::Rakuish::Sandbox` 改名 `Bound`，SPEC 新增 V-197…V-199；**0.82.0：`Policy` 收敛到 3 字段**（V-211 / ADR-0020） | **没有权限闸门**；`root` 降级为防误操作；`allow-exec` / `read-only` / `allow-ops` / `limits` 已删 —— 它们没有执行点，留着只会被读成保护承诺 |
| 引擎子进程 | 0.83.0：交互式 REPL 的 `EVAL` 跑在 `raku` 子进程（V-212…V-216 / ADR-0021）；`exit` / 段错误 / `while 1 {}` 只带走引擎，`Eval::Proxy` 重启一次；`! --tty` 交回父进程执行（WSL 真 PTY `t/30` 10 断言全绿） | 协议串行、不并发；管道 / `-e` / 脚本仍是进程内 Session（没有「会话要继续」这回事） |
| 求值中断 | 0.85.0：`Eval::Client` 在等响应时接管 SIGINT、主动 kill 引擎（V-221…V-224 / ADR-0023）；归因 `op=interrupted` / `code=130`，文案「已中断当前求值」；清掉行编辑器的 `take-interrupt` 以免吞下一格；中断后照常从快照恢复（`t/43` 18 断言） | 不承诺中断立即生效（kill 是异步的）；语句格的中间状态不留（中断即丢该格）；协议仍串行，中断期间不能并发提交新格 |
| 真终端验收 | 0.86.0：`tools/ctrl-c-posix.py`（真 PTY）+ `tools/ctrl-c-win.py`（真 ConPTY）；两侧都带「不在求值时按 Ctrl-C 必须走输入中断」的对照；接进 `tools/ci.sh` 的 `console` 层，报告里 `console=pass`（V-225 / ADR-0023 §8）。**0.87.0：Windows 侧加场景二**——`! --tty` 期间 Ctrl-C 必须落到子进程、不带走宿主（t/30 的 Windows 对应物） | 只覆盖 Ctrl-C / tty-exec 这两条真终端契约；`tty-check.py` / `tty-termios-win.py` / `tty-cjk-win.py` / `zef install` 仍是手工项；无控制台且无 winpty 时记 `console=skip`（不算绿） |
| TTY 判定 | 0.87.0：**真实终端是不是 TTY 由入口注入**（V-226 / ADR-0021 §10）：`Session.tty` / `Shell.tty` + `Client.eval(:tty)` 每格推送。修掉了 0.83 引入的静默回归——`clear` 不输出、shell 彩色全灭、多列 `ls` 退化成单列（引擎的 `$*OUT` 是协议管道，`.t` 恒 False） | 凡是终端事实（TTY / 宽高 / 颜色）都必须由前端下发，引擎不许自己看 fd 属性；`RAKUISH_PAGER` 等环境在会话中改动仍以每格推送为准 |
| 分页 / 流式与协议 | 0.89.0：拆出 `live-out`（本进程 stdout 是不是终端），分页器与 `ls -R` 流式分支改判它（V-228 / ADR-0021 §12）。修掉 0.87 的事故：`explore` 大表会把表格写进 JSON 协议流并吞掉下一个请求，整个 REPL 卡死；`t/41` ⑧⑨ 用真子进程守住「操作后协议仍健康」 | **0.92.0 已补上**：分页搬到父进程（`Pager.paginate` 注入读/写回调，入口按 `term-size()` 切页，`RAKUISH_PAGER=auto/always/never`，V-245…V-249 / ADR-0027）；`t/47` 41 断言 + `tools/pager-posix.py` 真 PTY 验收（翻页 / q / never 对照），已接进 `tools/ci.sh` 的 console 层。剩下的边界：没有「上一页」/ 搜索 / 全屏备用屏；Windows 侧没有分页探针（只有 POSIX）；`always` 会让 `cat` 大文件也停下来（显式要求才这样） |
| `!` 流式输出 | 0.90.0：把 0.79 就存在的 `Handle.wait(:&on-out,:&on-err)` 真正接到 `exec`；Session 按 `stream-out` 分流，引擎发 `chunk` 帧、父进程实时打印；新增 `--capture` / `--timeout-ms` / `--no-timeout`（V-229…V-231 / ADR-0024）；`t/44` 32 断言 | 子进程 stdout 仍是**管道**不是 TTY（颜色 / 进度条不按终端走）；只在父进程 stdout 是终端时流式；捕获上限仍 1 MiB；块边界不保证整行 |
| 启动层 | 0.90.0：`~/.rakuish/rc.raku` 在引擎里逐格执行、不占 `Out[n]`，崩溃重启后重跑；`repl.prompt` 每格求值且吞掉噪声；`set -o` 五个有执行点的选项（V-232…V-236 / ADR-0025）；`t/45` 48 断言 | rc 只对交互式 REPL 生效（`-e` / 脚本不读）；不支持 bash 语法 / per-dir rc / 登录分层；prompt 是同步调用，里面跑外部命令会拖慢提示符；选项只在会话内有效，跨会话要写 rc |
| 结构化管道 | 0.91.0：`Rakuish::Data::Stream` —— 惰性记录流；`stream()` 接文本（lines/csv/tsv/json/jsonl/pattern）、`!` 的 `Result`、`Table`、`Cursor`；阶段 `where/select/drop/map/add-column/limit/skip` 惰性，`sort-by/unique/count-by/group-by` 物化；出口 `.table/.text/.json/.csv/.lines` 与 `.exec`（写子进程 stdin，走会话 Sys）；V-237…V-244 / ADR-0026；`t/46` 53 断言 | 不加管道语法（`|` 属 V-901；`|>` 在 Raku 语法里不可定义），管道就是方法链；**0.93.0 已补上**：`.exec` 的 stdin 改成流式（`Sys::Proc.spawn` 的 `:&in-chunks`，写一块 await 一块 = 背压，V-250…V-254 / ADR-0028；`t/48` 24 断言）；**0.94.0 已补上 `zip` / `join` / `tee`**（ADR-0029 / V-255…V-260，`t/49` 37 断言；`join` 仍只支持单键、`tee` 不是 fan-out）；**0.95.0 已补上 `interleave` / `append`**（ADR-0030 / V-261…V-264，`t/50` 32 断言；交替默认吐完长侧、`:shortest` 取短，append 首尾接且左读完不碰右；两者不改行不改名）；Cursor 来源的流只能读一次（第二次明确报错）；`stream()` 的 `:format` 对非文本入参无效 |
| 本地优先同步 | 1.19.0：`Rakuish::Sync::{Clock, Store, Journal, Merge}` —— 本地 SQLite 持可写副本，HLC（18 字符定宽）+ 字段级 LWW + 删除 LWW 自动合并；`_applied(origin, seq)` 保幂等、`snapshot-hash` 验收敛；业务写与 `_oplog` 同事务、`seq` 连续无空洞（V-410 / ADR-0084）；`t/114` 81 条 + `t/115` 32 条 | 中继（`Relay`）与压缩未实施，跨设备端到端待里程碑 2；不做租约 / fence / 409 裁决 / 人工裁决（由 LWW 取代）；`DB::SQLite` 是运行时可选依赖；业务表除主键外需可空或带默认值（逐字段到达先建壳行） |
| 作业控制 | 0.73.0 只做前台进程组交接（ADR-0010 选项 A，POSIX-only）；**0.96.0 补上 B 档 API**：`bg-exec` / `bg-jobs` / `fg` / `bg`（ADR-0031 / V-265…V-269，`t/54` 21 断言） | 纠正前提：ADR-0010 本就是 MoarVM 真 PTY 实测，换后端不解锁新东西；障碍是 V-901（不做 shell 语法）+ 双进程架构。作业表在父进程（引擎重启不丢），DSL 经 job 帧转过去；Ctrl-Z 停住时 fg 归还前台不卡死。仍不做 `&` 语法 / Ctrl-Z 键绑定 / SIGWINCH / 孙进程树（V-905）；Windows 返回 code=127 明确降级 |
| 终端尺寸 | 0.88.0：`Rakuish::Sys::Term::term-size()` —— POSIX `ioctl(TIOCGWINSZ)`、Windows `GetConsoleScreenBufferInfo`，经 `Client.eval(:width,:height)` 每格下发（V-227 / ADR-0021 §11）；`t/10` 9 条 + `t/41` 2 条覆盖「注入 + 排版随宽度变化」；真终端实测 40 列 → 每行 ≤40 | 不做 SIGWINCH 订阅（每格查一次，ioctl 是微秒级）；只问 stdout（重定向时返回 0，回落 80 列）；`COLUMNS` 仅在两种探测都失败时兜底，且可能是陈旧值 |
| 快照上限 | 0.87.0：单值上限可配 `RAKUISH_SNAPSHOT_MAX`（默认 1e6 字符，`0`/`off`/`none`/`unlimited` = 不限制，非法值回落默认）（V-218 修订）；整份总量上限 `RAKUISH_SNAPSHOT_TOTAL_MAX` 默认 4e6 字符，同规则 | 不限制时大数组会让每格写盘变慢（用户自担）；总量超限后同格剩余的变量一律标失效（不截断单个值） |
| 会话快照 | 0.84.0：每成功格写 `%!state` + `@!decls`（V-217…V-220 / ADR-0022）；崩溃重启重放声明与纯值，`t/42` 154 断言（含「副作用不重放」、白名单往返、旧记录不执行）；**值按白名单存自描述数据、恢复时不 `EVAL` 快照文本**（ADR-0022 §12）；资源 / 闭包 / 白名单外类型 / 超大值明确标失效并列出名字；格式 v2 = 底稿 + 增量日志（ADR-0022 §10），v1 读入后升级（旧 `.raku` 值不执行）；资源可注册 freeze/thaw 救回（ADR-0022 §11） | **语句格不重放**（副作用不幂等）；不承诺引用语义（`my $a := $b` 变两份拷贝）；只接受版本 1/2，别的版本整体忽略；用户类实例不再自动恢复，要跨会话需 freeze/thaw；rc 之前未注册 thaw 的 frozen 变量先占位 `Any`，注册后补解冻；快照含变量值，仅 chmod 600，不加密 |
| 流式 / 取消 | 0.79.0：`stream` 只对 `exec` 生效（V-190…V-193 / ADR-0017），帧 `start`→`chunk`*→`end`；`cancel` 只停 `exec`（137），其余 op 明确 409 | **0.79.2 / V-607 后默认配置下没有作用对象**：`STREAM-OPS = <exec>` 而 `exec` 默认 403 ⇒ 默认 `stream` 不发帧、`cancel` 恒 409，只有显式 `--allow-code-exec --allow-exec` 的 profile 可用（0.80.1 补登记，SPEC §3.11 / ADR-INDEX §3）；**非 cancel 请求仍串行执行**（顺序契约优先，没做请求并发）；`sql_query` / `pty_exec` 不流式；`max-output` 是帧预算，超限只停发不收回；取消只杀直接子进程（与 V-159 同边界，不承诺孙进程） |
| `tty-exec` 的 termios | 0.72.4 交接前快照、正常路径与 `LEAVE` 幂等恢复（V-174 / ADR-0009 §0） | 整份配置恢复、不猜测子进程改了哪些位；Windows 的 `GetConsoleMode` 分支 0.72.5 已在真 ConPTY 与 conhost 下实测（`tools/tty-termios-win.py`），vim / less 自身的恢复时序仍需人工 |
| SQL 补全形态 | 0.71 `q[...]` 与 `sql =>` / `:sql(`（V-169 / ADR-0008） | 不识别 `qq` / `Q` / heredoc / 嵌套 `q[]`；仍无 SQL AST；别名是词法启发式 |
| 本地 Raku 插件 | 已实现（0.66，默认 off） | 加载即执行本地代码，不是沙箱；只加载可信文件 |
| OS 隔离 | 同用户文件策略 | 不是容器级安全 |
| Windows 控制台码页 | 0.76.1 起交互前自动切 UTF-8 并还原 | 只处理「stdin 是终端」；非法字节仍会让 `LineEditor` 一直等（依赖内部循环，未私有化） |
| Windows 时间戳 | 可能 1969 | 已如实降级 |
| SQLite 连接并发 | 单连接 | 单写者 |
| `cmd` 递归 | 仅 REPL | 不用于脚本 |

---

## 11. 下一任 AI 的工作方式

1. **先读** `docs/MANUAL.md`、`SPEC.md`、本文件；不要凭文件名猜行为。
2. **先跑** `bash tools/run-all.sh`，确认基线；不要把已有失败当自己引入。
3. **不要重写架构**：v3 是刻意选的；要改先写 ADR/设计。
4. **不要加 bash**：新需求先问能否用 Raku/结构化值表达。
5. **不要重放历史**：修 REPL 状态用声明持久/持久求值器。
6. **不要绕过 Sys**：文件/进程一律经 `Sys`。
7. **默认不设闸门**（0.81.0 起）：本地全权限，新能力不给「默认关闭 + 开关」形态（V-198）。
   要限制什么，先问「这限制是给谁的」——没有不可信输入方时，闸门只是牌子。
8. **小步提交**：每个能力带测试、文档、版本；不要一次性大重构。
9. **保持诚实**：Windows/超时/安全边界的不确定性写进文档，不假装解决。

### 接手检查清单

- [ ] `prove6 -Ilib t` 全绿
- [ ] `tools/run-all.sh` 退出 0
- [ ] `python3 tools/tty-check.py` 全 PASS（Linux/WSL）
- [ ] `zef install . --force-install` 通过
- [ ] 版本/`provides` 同步
- [ ] README/MANUAL/SPEC/ROADMAP 同步
- [ ] 没有新增 shell 字符串解析
- [ ] 新 op 默认关闭、审计、限额
- [ ] 没有重放历史副作用

---

## 12. 术语

- **Session**：`Rakuish::REPL::Session`，一格 REPL。
- **Sys**：会话级系统出口。
- **Result**：结构化结果；`ok/code/value/out/err/op/elapsed`。
- **Table**：行 Hash + 列 + 类型。
- **Engine**：数据库适配器。
- **Shell 薄层**：日常命令翻译层，不是第二套 shell。
- **v1/v2/v3**：历史架构代际；只有 v3 在仓库中。
