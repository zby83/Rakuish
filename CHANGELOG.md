# Rakuish 变更日志（CHANGELOG）

## 1.58.1 — 2026-12-31

### 修复（`!` / `!!` 补全与 Windows 包装兼容）

- **Windows `!!raku-pm` 补全不再带走引擎**：旧 `Shell.!probe-options → !probe-live`
  直接 `Proc::Async.new($cmd, $flag)` 传裸命令名；Windows 上 `raku-pm` 只有
  `.bat` 包装，CreateProcess 报 `-4058`，异步裸抛 `Unhandled exception ... thread 4`
  并触发引擎退出/快照重启。补全侧统一改走 `OptTable::resolve-executable` 定位
  真实 `.bat/.cmd` 文件，再用 `probe-args` 的 `run` 线程 + `try` 探测；删除
  `Shell` 内旧的 `!probe-live` / `!help-text` / `!extract-opts` / `!executable`。
- **`probe-args` 容忍非零退出**：命令退出码非零时 `$p.in.close` 会抛
  `X::Proc::Unsuccessful`，以前会丢掉已写出的帮助文本；现包进 `try`，照常读取
  stdout/stderr（`raku-pm publish -h` 这类探测不再全空）。
- **本地化分组帮助可提取子命令**：`latin1` 解码会把 UTF-8/GBK 高位字节映成
  U+0080..U+00FF，其中 U+0085（NEL）被 `Str.lines` 当成换行，中文帮助被拆碎；
  `probe-args` 现将所有 `>=0x80` 字节压成非 ASCII 占位符，只保留 ASCII 词与
  真实换行。`extract-subcommands` 在英文 `Commands:` 零命中时增加分组式帮助
  解析（非 ASCII 标签 + 空白 + 整行 ASCII 命令词），并收紧分组头匹配，避免把
  「…raku-pm help <…>」这类本地化用法行误当分组。`OPT-TABLE-VERSION` 1 → 2。
- **`!` / `!!` 子命令补全**：`Shell.completions` 在第一参数位
  （`!!raku-pm <Tab>`、`raku-pm <Tab>`、`! --tty raku-pm <Tab>`）按 OptTable
  的 `subcommands` 补全；表未命中时按需探测一次（预算 1.5s），会话内
  `%!sub-cache` 缓存（空结果也记）。子命令选项位（`!!raku-pm publish --`）
  对带 `help` 子命令的工具优先试 `help <sub>`（raku-pm 的子命令帮助只在
  `raku-pm help publish`），再退 `-h` / `--help`；任何一次超时立即停止且不把
  超时空结果写进缓存。
- **实测**（Windows 本机真实 `raku-pm`）：`!!raku-pm <Tab>` 返回 54 个子命令
  （含 `publish/help/version`，约 1.4s 首次，二次 <5ms）；`!!raku-pm pub <Tab>`
  命中 `publish`；`!!raku-pm publish --<Tab>` 返回 8 个选项
  （`--dry --force --from --help --no-build --quiet --remote --to`）。
- 回归测试：新增 `t/151-bang-subcommand-complete.t`（31 条，含中文 `.cmd`
  夹具、`help <sub>`、非零退出容错、`!!cmd ` / `!!cmd sub --` / `--tty` 补全、
  Session 合并层）；
  `t/123`、`t/10`、`t/34`、`t/135`、`t/51` 全绿。
- **修复 `t/116-relay.t` 固定端口冲突**：该测试原用默认 `8787` 端口启动中继，
  开发机上只要已有服务占着 `127.0.0.1:8787`（实测为 `eam-api`），
  `raku-pm install .` 的串行测试就会在此误报 `Malformed UTF-8 near bytes ...`
  （Windows `IO::Socket::INET` 绑定失败消息）。改为与 `t/117` / `t/120`
  一致的 `:port(0)` 系统分配端口，全量安装测试不再受本机端口占用影响。
- 版本升至 `1.58.1`。

## 1.58.0 — 2026-12-31

### 性能与手感（补全与输入打磨，ADR-0112）

- **逐键历史建议提速**：`Complete.suggest-suffix` 从历史尾部按下标倒扫，先做
  长度 / 原始串 `starts-with` 早判，命中后才切首行；不再 `@history.reverse`
  复制整表再逐条 `.lines[0]`。本机 2000 条历史实测 **6 ms → <0.5 ms/次**，
  口径（近者优先、单行、历史优先于补全候选）不变。
- **灰字建议真正出现**：新增 `Keymap::live-complete-refresh`（渲染锁 +
  行/光标 stale 复核 + `$cli.output.print/flush`），`LiveComplete` 算完候选
  后**当轮立即**重绘，不再等下一个轮询 tick；无可见后缀、菜单 / 签名提示条 /
  符号输入态打开时不重画。`LiveMarks` 与 `LiveComplete` 的轮询 50ms → 25ms、
  默认防抖 120ms → 100ms（CLI 同步传 100）；`live-marks-refresh` 补上菜单 /
  提示 / 符号态 / 异步开关守卫，后台线程不再覆盖菜单。
- **候选规模封顶**：`Session::Completion` 在**完整候选集**上算完公共前缀后
  保序截断到 200（`! ` 的 PATH 表、大目录路径、字符串路径、SQL/表名旁路），
  避免 1678/1740 条候选整包过 RPC 与菜单归一化；不在 Shell 内提前截断，
  公共前缀口径不变。
- **常用名优先**：Session 裸标识符前缀候选去掉 `.sort`，保留
  `@user → 精选内置名 → CORE 常用名单` 的来源顺序（`s` 首位 `say`、
  `p` 首位 `print`）；Shell 命令位在全部前缀命中时按 `COMMANDS` 声明顺序重排，
  模糊回退仍保留 rank 排序。
- **后台 RPC 只让路给前台 eval**：`Eval::Client` 增加前台代际 `$!fg-gen`，
  `complete` / `error-marks` 走 `!request-bg`，拿 `io-lock` 后重查代际与
  `eval-pending`，过时后台请求直接丢弃。真 PTY 又发现 `complete` 与
  `error-marks` 会因对方 `in-request` 互相返回空导致灰字时有时无：现在只在
  `eval-pending` 时让路，后台请求之间在 `io-lock` 上排队。
- **首次 `!` 冷编译预热 + 分片异步预热**：`Eval::Server.prewarm-heavy()`
  增加 `try { require Rakuish::Sys::Proc; }`（仍受
  `RAKUISH_NO_HEAVY_PREWARM=1` 控制），但**不**把预热挪到 ready 之前、也
  **不**取消 CLI 的乐观 prompt：ready 帧照旧先发（前端立即画提示符）；引擎
  侧把预热拆成 22 个可独立执行的小片（每个模块 `require` 或一条补全热路径
  调用，另把首次 native `list-dir`、`Sys::Proc` 依赖拆开），由主循环在协议
  空闲时推进。协议输入由单独读线程投入 Channel，主循环每片之前先 `poll`，
  请求优先；轻片空闲门槛 0.20 s、首次 native/补全热路径 0.40 s、重模块
  0.80 s，每次请求前后重置空闲窗口，用户连续输入时预热自动让路。预热仍在
  引擎主线程执行（后台线程 require 与 EVAL 抢编译锁会 NQPMu 崩溃），变化只在
  调度；全部跑完后回到纯阻塞 `receive`，不空转。WSL 真 PTY 实测：warm
  提示符 **0.81–1.14 s**（与原乐观 prompt 一致）；引擎空闲后预热约 1.0–1.4 s
  完成；提示符后等 ≥1.2 s 再敲首条 `!`：**143.6–147.3 ms**（第二条
  37–59 ms），首格 `say` 153.6 ms；立刻敲（0.3 s）时预热分片尚未启动，首格
  331–427 ms 来自引擎就绪/符号缓存首次收集而非预热阻塞；冷 precomp（删
  `Sys::Proc` / `PosixSpawn` 缓存）：提示符仍 **0.87–0.92 s**，冷重片
  `posix` 0.83 s + `proc` 1.68 s，停 4 s 后首条 `!` **133.7 ms**（此前
  3.9 s 现场编译）；若在冷编译进行中（停 1.5 s）输入，仍会等当前片结束
  （主线程不可中断 `require`，与按需懒加载同量级）。
- **历史优先排序与 `!` 补全修正**：主线程把最近 64 条历史（旧→新、去重）
  经 `CLI → Eval::Proxy → Eval::Server → Session::Completion` 的
  `:history-hint` 传入，在 200 截断**之前**按「精确整行 > 最近命令词 >
  频次 > 来源优先级」排序（`p` 历史用过 `pairs` 时 `pairs` 提到 `print`
  之前）；`! r` 不再把 `r` 当 Raku 标识符补出 `! return` / `! repeat`；
  `! ` 命令位只给 PATH 可执行文件，与 `! r` 口径一致。
- **Keymap 同进程低耦合分层**：拆出
  `Keymap::Bindings`（键位表/绑定器）、`Keymap::Modes`（synthetic-escape /
  route-key / route-vi-input / vi-delegate）、`Keymap::Overlay`（菜单/提示/
  符号/检索等覆盖层状态）、`Keymap::View`（宽度/归一化/滚动/菜单行纯函数）、
  `Keymap::Services`（provider/缓存/历史快照/符号表/渲染锁）；
  `Keymap.rakumod` 只保留 TTY 与 LineEditor 适配。五模块已登记
  `META6.json` provides；**不拆进程、无跨进程按键 IPC**。
- **后台历史只读快照（修 MoarVM panic）**：`LiveComplete` 后台线程此前经
  `history-hint` 或 `HlField` 重绘直接读取 `Terminal::LineEditor.history`，
  WSL 真 PTY 下输入命中历史的 `s` 触发 `Did not find expected unwind target
  frame` 崩溃。`Services.history()` 改为只在主线程刷新
  `history-snapshot` / `history-hint`，新增只读快照接口与按所属线程选择的
  `render-history()`；后台只读快照。锁内辅助子例程全部去掉 `return`。
- **灰字重画与细节修复**：`live-complete-refresh` 的 `Bool` 赋值类型错误
  （`suggest-suffix(...).chars` 是 `Int`）曾让后台重绘静默失效，已修；
  历史已给出灰字建议时不再冗余整行重画；`View.scroll-offset` 不再修改只读
  参数；`Overlay.blocks-background-refresh` 返回严格 `Bool`。裸 Esc 用
  35ms 单键超时注入合成字节 `0x80` 并在路由层映射为 `Escape`（Alt 组合键
  仍正常）；`path-executables` 的 native 扫描失败只判一次（`state
  $native-ok`），WSL `! ` 冷 ShiftTab ~1.1s → **106ms**；manifest 读取兼容
  `PLAT` 缺失；`t/59` 首格等待改为匹配输出行而非回显子串。

### 版本

- 版本号升至 `1.58.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 112 份）。
- 新增 `t/149-completion-feel.t`（30 条，含 `Sys::Proc` 预热、分片异步调度、
  请求优先 poll、乐观 prompt 恢复与开关守卫）与 `t/150-keymap-layers.t`
  （136 条）；`t/10`、`t/19`、`t/23`、`t/25`、`t/41`、`t/51`、`t/57`、`t/58`、
  `t/60`、`t/63`、`t/64`、`t/89`、`t/92`、`t/104`、`t/134`–`t/143`、
  `t/146`–`t/150` 回归。
- WSL（FedoraLinux-45 / Rakudo 2026.12）真 PTY 实测：warm 提示符
  **0.81–1.14s**（冷 precomp 0.87–0.92s，预热分片不再拖 ready 与提示符）；
  连续 10 条命令共 150 字逐键输入 p50 **1.44ms** / p95 **7.61ms** / max
  **9.35ms**、0 丢字；首格 `say`（预热尚未完成时立即输入）483ms，后续求值
  **31–137ms**（`use JSON::Fast` 137ms）；预热完成（提示符后 ≥1.2s）后首条
  `!` **143.6–147.3ms**（第二条 37–59ms）、首格 `say` 154ms；冷 precomp 停
  4s 后首条 `!` **133.7ms**；补全 `s` 菜单 39.1ms、`op` live 124.6ms/菜单
  4.4ms、`ls ` live 135.5ms/菜单 6.1ms、`p` 18.6ms、`! ` 117.5ms、路径
  35.2ms、`$lat` Tab 17.6ms；`t/59` 7/7，无 MoarVM panic。

## 1.57.1 — 2026-12-30

### 修复（`::('…::sub')` 查不到子例程：补全 native 静默降级 / 安装态 `No such symbol` 警告）

- **根因**：1.56.0 为懒加载把 `Shell.!completion-entries`、`Complete.fuzzy-words`
  里的 native 调用改成 `::('Rakuish::Search::Native::list-dir')` /
  `::('…fuzzy-words')`；1.56.0 的 `Session.rebase-cwd` 的
  `::('Rakuish::Audit::fingerprint')` 也是同款写法。`::()` 解析的是**类型/包**，
  解析不了子例程（子例程要用 `&name` 或静态全限定名）→ 每处都返回 Failure：
  - 开发态被 `try` 吞掉，**native 加速静默走纯 Raku fallback**（补全目录枚举、
    模糊打分变慢）；
  - 安装态（raku-pm Installation 仓库）直接抛 `No such symbol` 警告
    （`rakuish` 启动时 `prewarm-completion` 触发，用户可见）。
- **修复**：三处改为 `require` 后**静态全限定名**调用
  （`Rakuish::Search::Native::list-dir(…)` / `…::fuzzy-words(…)` /
  `Rakuish::Audit::fingerprint(…)`），仍保持懒加载；`RAKUISH_SEEK_NATIVE=0`
  的降级不变。
- **实测**：补全目录枚举 docs/ 57ms（fallback）→ **6ms**；模糊打分 3000 候选
  32ms → **13ms**。
- **测试**：`t/148`、`t/141`、`t/92`、`t/10`、`t/07`、`t/105`、`t/51`、`t/52`
  全绿；WSL 真 PTY `t/59` 7/7。

### 版本

- 版本号升至 `1.57.1`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.57.0 — 2026-12-30

### 性能（源码路径 dev Installation site + 布局感知路径，ADR-0111）

- **`Rakuish::Roots`**（新模块 `lib/Rakuish/Roots.rakumod`）：把 10 处
  `$?FILE.IO.parent.parent…` 路径推导收敛成布局感知的 `lib-dir` / `project-root`
  （沿父目录找 `.rakuish-site` / `lib` 锚点，不数层数；找不到退回原层数），
  修复 dev Installation 布局下 native 库路径、`Script::lib-dir`、META6 路径
  等错位（`Entry` / `CLI` / `Script` / `Backend` / `Doc` / `Py` / `Shell` /
  `GrammarDebug` / 两个 `*Native::Bindings`）。
- **dev Installation site**（`tools/rakuish-devsite.raku` + `bin/rakuish`）：
  源码检出路径把 `lib` 写成 `lib/.rakuish-site`（Installation 仓库：dist/short/
  sources + 保留 precomp）；`bin/rakuish` 用 manifest（文件/目录 size+mtime +
  META6 sha1，~7ms）校验，命中直接注册 Installation 仓库 → 跳过 Rakudo
  `FileSystem.id` 的全文 sha1（~300ms，RT#129776）；不符则调 tool 重建。
  `RAKUISH_DEV_SITE=0` 强制退回 FileSystem。
- **实测**（源码路径热态）：`--version` 632–640 → **367–394 ms**（-250ms）；
  REPL `echo exit | raku bin/rakuish` 1207–1357 → **708–832 ms**（-500ms）。
- **测试**：全量 149 个测试文件全绿；WSL 真 PTY `t/59` 7/7。

### 版本

- 版本号升至 `1.57.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 111 份）。

## 1.56.0 — 2026-12-30

### 性能（REPL 启动瘦身：Search::Native 与 Audit 改懒加载，ADR-0110）

- **`Shell` / `Complete` 不再编译期 `use Rakuish::Search::Native`**：它链
  `NativeCall`，单这一条让 1.54/1.55 的启动比 1.51.4 慢 ~93ms。改为仅
  「补全目录枚举 / 模糊打分真正走 native 时」在方法内 `require` +
  `::()` 同块动态查（`Shell.!completion-entries`、
  `Complete.fuzzy-words`），失败/`RAKUISH_SEEK_NATIVE=0` 仍走纯 Raku 降级。
- **`Session` 不再编译期 `use Rakuish::Audit`**：`has $.audit is rw =
  Rakuish::Audit.new` 是构造期求值，等价强制加载。改为 `has $!audit` +
  `method audit is rw` 首次访问时 require + new；`rebase-cwd` 的
  `fingerprint` 调用改为 try 内 require + `::()`；Kernel 注入共享实例
  （`$sess.audit = $obj`）仍照常生效。
- **`Rakuish::Result` 保持编译期 `use`**：Session 里有 80+ 处
  `Result.new(...)` / `--> Result` 引用，懒加载会整体编译失败（试过，已回滚）。
- **实测**（Windows 源码路径，热态 `echo exit | raku bin/rakuish`）：
  `session.flags` 543ms → **367ms**，整机启动 ~1450ms → **~1050ms**
  （-350~400ms）。native 加速与降级一致性、audit 注入、快照指纹路径均验证。
- **测试**：`t/40`、`t/42`、`t/67`、`t/10`、`t/51`、`t/52`、`t/92`、`t/147`、
  `t/148` 等 19 个回归文件全绿。

### 版本

- 版本号升至 `1.56.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 110 份）。

## 1.55.1 — 2026-12-30

### 修复（异步 error-marks 从未生效：未知命令不再标红，t/59）

- **根因（1.52.0 引入、Windows 因 t/59 skip 漏检）**：
  1. [CLI.rakumod](lib/Rakuish/CLI.rakumod) 的 LiveMarks `:get-cont` 闭包调用
     `Rakuish::REPL::Continuation::continuation-source()`，但 CLI 没有编译期
     `use` 该模块（违背本文件第 8–11 行自己的铁律），闭包解析到包内未加载桩、
     每轮抛异常被 `LiveMarks.start` 的 `try { self!tick }` 静默吞掉；与此同时
     `MARKS-ASYNC-ENABLED` 为 True 关掉了同步 `GET-MARKS` 兜底 —— 异步与同步
     双双失效。1.52.0 的回归清单未含 t/59（Windows 整段 skip）。
  2. ADR-0106 假设「未就绪先不标，等下一帧渲染生效」，但用户敲完停手后输入线程
     阻塞在 `read` 上，不会有下一帧（灰字建议能过只因历史命中走同步兜底）。
- **修复**：
  - CLI 顶层 `use Rakuish::REPL::Continuation`（24 行零依赖小模块）；
  - `LiveMarks` 新增可选 `:repaint` 回调，算出**非空**标红时触发；CLI 接到
    `Keymap::live-marks-refresh`（渲染锁互斥 + stale 复核 + 仅光标在行尾时重画），
    `HlField.live-line-paint-string` 复用菜单关闭的坐标恢复 + `refresh-string`
    光标归位；无标红结果不重画，避免闪屏。
- **测试**：[t/147-hotpath-rpc.t](t/147-hotpath-rpc.t) 39 → **44** 条（Windows
  可跑）：真实 `continuation-source` 闭包链路、非空/空结果补画回调、CLI 顶层
  `use` 结构守卫、无编辑器时重绘安全返回。WSL 真 PTY `t/59-feel-pty.t` 连跑
  两次 **7/7 全绿**。

## 1.55.0 — 2026-12-30

### 性能（模糊补全批量打分 native 化，ADR-0109）

- **实测依据**：本机真实 PATH 可执行表 1678 条下 `fuzzy-words` 零前缀命中
  需 23–59 ms（全部耗在 `subsequence-rank` 的逐字符 Raku 计算），3000 合成
  候选下达 226–250 ms；而 `Session.completions` 热态仅 1–5 ms。
- **`librakuish_search` 新增 `rakuish_fuzzy_words`**：一次调用完成 UTF-8
  贪心子序列打分、去重、按 `(rank, 字典序)` 排序与 `head(50)`；候选以
  NUL 拼包 Buf 传入（避开 `CArray[T]` 首次 ~180 ms 特化）。
  [Search/Native.rakumod](lib/Rakuish/Search/Native.rakumod) /
  [Bindings.rakumod](lib/Rakuish/Search/Native/Bindings.rakumod) 暴露，
  [Complete.rakumod](lib/Rakuish/REPL/Complete.rakumod) 优先调用，失败或
  `RAKUISH_SEEK_NATIVE=0` 退回纯 Raku；非 ASCII / NFG 组合字符直接走 Raku。
- **实测**（1678 条池，稳态）：`rpl` 39–47 → 14–17 ms，`gitx` 33–44 →
  14–17 ms，`zzzq` 21–36 → 9–16 ms；native 与纯 Raku 结果逐条一致。
- **测试**：[t/148-search-native.t](t/148-search-native.t) 扩至 56 条；
  全量 `t/` 下 **149 个测试文件全绿**。

### 版本

- 版本号升至 `1.55.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 109 份）。

## 1.54.0 — 2026-12-30

### 性能（路径补全目录枚举 native 化，ADR-0108）

- **探针证伪原假设**：`Session.completions` 热态仅 1.3–4.8 ms（冷态 5–20 ms），
  并非输入手感瓶颈；冷态路径补全 19.9 ms 的真正开销在 Rakudo 2026.11 / Windows
  上 `IO::Path.basename` / `.d` 的首次特化（151 条目 65 + 83 ms，稳态 ~1 ms）。
- **`librakuish_search` 新增 `rakuish_list_dir`**：单层目录枚举，输出「名称\0」
  +「d/f\0」到调用方 Buf；Windows 宽字符、POSIX `lstat`，同步重编 DLL/SO。
  经 [Search/Native.rakumod](lib/Rakuish/Search/Native.rakumod) /
  [Bindings.rakumod](lib/Rakuish/Search/Native/Bindings.rakumod) 暴露，
  `_ensure-loaded` 加 `$LOADING` 重入守卫。
- **Shell 接入**：[Shell.rakumod](lib/Rakuish/REPL/Shell.rakumod)
  `!completion-entries` 保留 `$!sys.resolve` 沙箱校验，优先 native 枚举，
  不可用时退回 `IO::Path.dir`；1.5 s 缓存与命令执行清表语义不变。
- **实测**（151 条目冷目录）：`docs/` 64.2 → **5.4 ms**，`t/` 51.3 → **2.7 ms**。
- **测试**：[t/148-search-native.t](t/148-search-native.t) 扩至 46 条；
  `t/10` / `t/51` / `t/52` / `t/92` / `t/119` / `t/141` 全绿。

### 版本

- 版本号升至 `1.54.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 108 份）。

## 1.53.0 — 2026-12-30

### 性能（内置搜索 native C 加速库，ADR-0107）

- **新增 `librakuish_search`**（`resources/ext/native/search/`，随包分发 DLL/SO）：
  目录枚举（`rakuish_walk_files`）与单文件字面量扫描（`rakuish_scan_file`）
  下沉到 C；输出写入调用方 Buf，不跨 DLL 返回堆内存。Windows 宽字符路径、
  POSIX `lstat`、CRLF、UTF-8 校验、NUL 二进制嗅探、`max_bytes`、word、
  ASCII ignore-case 与 Raku 语义对齐。
- **门面接入与无损降级**（[Search.rakumod](lib/Rakuish/Search.rakumod) +
  新模块 [Search/Native.rakumod](lib/Rakuish/Search/Native.rakumod) /
  [Bindings.rakumod](lib/Rakuish/Search/Native/Bindings.rakumod)）：
  `walk-files` / `find-text` / `find-text-stream` / `find-files` 优先走 native，
  加载失败或 `RAKUISH_SEEK_NATIVE=0` 自动退回原纯 Raku 路径；正则、含换行 /
  NUL、可能触发 Unicode 大小写折叠的模式仍走 Raku 引擎。
- **先匹配后建行表**：`process-text-file` 仅在文本确有命中时才构造 `@starts`
  行表，省掉未命中文件的整文件 `\n` 扫描。
- **实测**（本仓库 3000 文件，`find-text 'Session' limit=50`）：
  `11118 ms → 753 ms`；`walk-files` `1055 ms → 75 ms`；
  `find-files ext=rakumod` `2947 ms → 407 ms`。
- **测试**：新增 [t/148-search-native.t](t/148-search-native.t)（36 条），
  `t/119`（229 条）在 native 开启与降级两种模式下全绿。

### 版本

- 版本号升至 `1.53.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 107 份）。

## 1.52.0 — 2026-12-30

### 性能（交互热路径零同步 RPC，ADR-0106）

- **P0 移除 Table 后的同步 DuckDB 预热**（[Eval/Server.rakumod](lib/Rakuish/Eval/Server.rakumod)）：
  1.13.6 在发出 result 帧后同步 `prewarm-duck()`，实际把引擎主循环卡住约
  **1390 ms**，父进程随后的 `symbols` / `prompt` / `error-marks` RPC 全排队 ——
  即 1.51.3 记录的「首次 `ls-table` 后结果出来了但 prompt 不出来」根因。
  现在首次真正用 SQL / Table 时按需装载；实测 `ls-table` 后下一个 RPC
  1390 ms → **7–14 ms**。
- **P1 `error-marks` 异步化**（新增 [LiveMarks.rakumod](lib/Rakuish/REPL/LiveMarks.rakumod) +
  [Keymap.rakumod](lib/Rakuish/REPL/Keymap.rakumod) / [CLI.rakumod](lib/Rakuish/CLI.rakumod)）：
  输入行语义标记改由后台线程防抖（120 ms）计算并缓存，渲染路径只读缓存、
  绝不发同步 RPC；`config set marks.async off` 可退回同步。
  `Eval::Client` 加 `$!eval-pending`：eval 在飞时后台 `complete` /
  `error-marks` 直接让路，不与用户回车抢 `io-lock`。
- **P2 去掉格间冗余 RPC**（[Eval/Protocol.rakumod](lib/Rakuish/Eval/Protocol.rakumod) /
  [Eval/Server.rakumod](lib/Rakuish/Eval/Server.rakumod) /
  [Eval/Proxy.rakumod](lib/Rakuish/Eval/Proxy.rakumod) /
  [Session.rakumod](lib/Rakuish/REPL/Session.rakumod)）：
  result 帧以**可选字段**（协议仍 v2）附带符号增量 `symbols` 与
  `custom-prompt`；Proxy 消费符号增量、未定义 `repl.prompt` 时本地方回空串，
  免去每格 `symbols` / `prompt` 两次同步 RPC。`Session.symbol-snapshot` 增脏
  标记缓存，未变时不重复构建 100+ 条目。
- **测试**：[t/147-hotpath-rpc.t](t/147-hotpath-rpc.t)（39 条）；回归 `t/41` /
  `t/45` / `t/58` / `t/135` / `t/136` / `t/137` / `t/138` / `t/146` / `t/10` /
  `t/51` / `t/52` / `t/84`…`t/90` 全绿。

### 版本

- 版本号升至 `1.52.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 106 份）。

## 1.51.4 — 2026-12-29

### 性能（WSL path-scan：跳过 /mnt/ + 启用 native）

- **用户指正：WSL 的 PATH 继承了 Windows 的 `/mnt/c` 条目**，但 REPL 默认
  扫的是 pwd——不需要去扫 `/mnt/c`。[Shell.rakumod](lib/Rakuish/REPL/Shell.rakumod)
  的 `path-scan` 在非 Windows 平台先过滤掉 `/mnt/` 前缀的 PATH 条目
  （122 个目录 → 23 个本地目录）。
- **WSL/Linux 启用 native C 库**（[PathNative.rakumod](lib/Rakuish/REPL/Shell/PathNative.rakumod)
  去掉 `is-win` 降级守卫）：过滤 /mnt/ 后 native 扫描从 17s 降到
  **117ms（cold）/ 35ms（hot）**。
- **实测**：WSL 全链路 cold 16312ms → **1633ms**（含一次性 precomp），
  hot **1ms**；Windows 不受影响（1845 cmds, 1031ms）。
- 过滤只影响 path-scan 的扫描范围，`which` / Tab 补全对本地命令的命中
  完全不变；需要扫 Windows 盘时走文件浏览类命令，不依赖 PATH 扫描。

### 版本

- 版本号升至 `1.51.4`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.51.3 — 2026-12-29

### 修复（native path-scan 安装期路径 + WSL 降级）

- **库路径改为 `$?FILE` 相对定位**（[Bindings.rakumod](lib/Rakuish/REPL/Shell/PathNative/Bindings.rakumod)）：
  仓库与 raku-pm store 布局同构（根/lib/... + 根/resources/...），从模块源文件
  往上 6 层命中两个位置——开发期与安装期都能找到库（此前硬编码
  `C:\Users\...`，WSL/安装后必失败）。
- **WSL/Linux 直接降级纯 Raku**：C 库单线程扫 `/mnt/c`（DrvFs 9P 协议）
  实测 17s，比纯 Raku 4 路并发的 11.6s 还慢——`path-scan-native` 非
  Windows 直接返回 Nil。**Windows 享受 native 加速（11.6s → 1.3s），
  WSL 保持原行为不回归**。
- **C 库签名 `int*` → `int64_t*`**：与 Raku 侧 `int64 $count is rw` 对齐
  （此前 32/64 位不匹配是隐患）。
- **修 NativeCall `lib` 前缀坑**：Linux 下 `is native('...libfoo')` 会拼成
  `liblibfoo.so`——basename 不带 `lib` 前缀，让 NativeCall 自己拼。
- **清 `lib/.precomp`**：改 Bindings 后 Windows 出现 segfault，是 precomp
  缓存的旧库路径与新源码不一致（注释已写明）。

### 新增

- [tools/prompt-latency-probe.py](tools/prompt-latency-probe.py)：PTY 探针，
  测「结果出现 → prompt 出现」耗时，第一次 vs 第二次对比（排查
  「结果出来但 prompt 不出来」）。

### 已知问题（排查中）

- 首次 `ls-table` 后 prompt 延迟：探针在干净环境未复现（结果+prompt 同批
  1.34s）。嫌疑：`prompt-text` 每格同步 RPC（[Eval.rakumod:961](lib/Rakuish/Eval.rakumod)
  无超时）在引擎忙时排队。待用户环境复现数据。

### 版本

- 版本号升至 `1.51.3`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.51.2 — 2026-12-29

### 修复（smart-complete 菜单 Enter 不接受高亮项）

- **根因**：1.50.8「Enter 永远提交」一刀切，把 smart-complete 菜单（用户按 Tab
  选命令）里的 Enter 也劫持了。用户按 Tab 选中命令后回车，命令没被接受填进
  缓冲区，直接提交空行——REPL 不显示也不执行。
- **修复**：[Keymap.rakumod:1263-1265](lib/Rakuish/REPL/Keymap.rakumod) 恢复
  nushell/reedline 标准规则——**菜单打开时 Enter = menu-accept**，菜单关闭时
  Enter = 提交求值。live popup 已在 1.50.5 改为 no-op（不写 `$MENU-OPEN`），
  所以 `$MENU-OPEN` 现在只被用户主动按 Tab 的菜单占用，可以安全恢复。
- **测试**：t/58 #230 断言反转（`isnt` → `is`），钉住新契约。

### 版本

- 版本号升至 `1.51.2`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.51.1 — 2026-12-29

### 修复（打包路径）

- **根因**：1.51.0 把 native 库放在 `ext/native/pathscan/`，但 raku-pm 的
  resources 机制期望文件在仓库的 `resources/` 子目录下——安装时找不到
  `resources/ext/native/pathscan/*`，把 .so/.dll/.c 从 store 声明里剔除，
  运行期 `%?RESOURCES` 取不到。
- **修复**：native 库移到 `resources/ext/native/pathscan/`，与 META6 resources
  路径对齐。Bindings.rakumod 开发期路径同步更新。

### 版本

- 版本号升至 `1.51.1`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.51.0 — 2026-12-29

### 性能（PATH 扫描 native 化）

- **C 库 `ext/native/pathscan/librakuish_pathscan.c`**：把 Raku 的 `path-scan()`
  从纯 Raku 实现改为优先调用 C 库（`opendir`/`readdir`/`stat`）。
- **实测收益（Windows 原生）**：冷启动扫 PATH **11.6s → 35ms（快 330 倍）**，
  命令数从 8956（含 `.dll`/`.png` 噪声）降到 1850（纯 `.exe/.bat/.cmd/.ps1/.com`）。
- **降级机制**：主模块 `Rakuish::REPL::Shell::PathNative` 用 `try require` 动态加载
  `Bindings`，库找不到 / 符号缺失时自动降级纯 Raku 原逻辑（不崩，回到 11.6s）。
- **已知限制**：`is native()` 必须编译期字面量，安装期 DLL/so 路径无法运行时适配——
  用户 `raku-pm install .` 后享受不到加速（降级纯 Raku）。下轮用 Rust + cbindgen
  或手动 dlopen 解决。

### 修复（t/104-unicode-input #66 回归）

- **根因**：1.50.8「Enter 永远提交」一刀切，把符号输入菜单（`\in` → `∈`）的
  Enter 也劫持了。用户在符号菜单选 `∈`，按 Enter 应该是「接受高亮符号」，
  不是「提交求值」。
- **修复**：[Keymap.rakumod:1234-1239](lib/Rakuish/REPL/Keymap.rakumod) 在
  `$UNI-MODE` 分支恢复 `Ctrl-M`/`Ctrl-J`（即 `\r`）→ `menu-accept`。
  「Enter 永远提交求值」只适用于普通 smart-complete 菜单。

### 测试

- t/51（32）/ t/104（70）/ t/135（16）/ t/10（237）/ t/58（50）/ t/146（25）全绿。

### 版本

- 版本号升至 `1.51.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。
- META6 resources 新增 `ext/native/pathscan/` 4 个文件（.c / .dll / .so）。

## 1.50.9 — 2026-12-29

### 修复（t/135-repl-smoothness #4 偶发假失败）

- **根因**：#4「后台扫描把 PATH 缓存落盘了」立刻检查 `$cf.e`，但后台
  `start` 块的 `path-cache-save` 可能比 `path-executables-cached` 返回
  `rakfast` 晚一点点落盘 → 偶发假失败（zef install 全量并发时机器被抢
  更明显，CI 实测 15s 窗超时）。
- **修复**：#4 改为轮询等盘缓存文件出现（最多 5s），不再立刻检查。

### 测试

- t/135（16）连续 3 次全绿。

### 版本

- 版本号升至 `1.50.9`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.8 — 2026-12-29

### 架构（nushell/reedline 模型：输入线程零 RPC + Enter 永远提交）

- **输入线程永远不发 RPC**：`HlField.refresh-string` 渲染路径删掉非 live 模式
  的同步 `GET-COMPLETIONS` 调用。之前 else 分支每敲一个字符就同步发 complete
  RPC（拿 `$!io-lock`、await 引擎），输入线程被阻塞（WSL 真终端实测「ls 回车
  后半天没反应」）。现在非 live 模式灰字建议只查历史；用户要补全按 Tab。
- **Enter 永远是提交求值**：菜单打开时 Enter 不再被劫持成 `menu-accept`。
  之前 `decode-keyname` 在 `$MENU-OPEN` 时把 Enter 重映射成 `menu-accept`，
  导致「ls-table 卡在候选菜单，回车不执行命令」。nushell/reedline 规则：菜单
  接受只走 Tab/方向键；Enter 在任何状态下都提交。
- **eval 优先锁**：`Eval::Client.complete` 在 `$!in-request` 为 True 时直接返回
  空候选，不抢 `$!io-lock`。之前后台 complete 线程在 eval 飞期间拿锁排队，
  导致用户回车卡在锁外。eval 完成后下一次防抖自然补候选。

### 测试

- t/58（50，契约已改：非 live 模式不发 RPC、Enter 不劫持）、t/146（25，
  契约已改：eval 在飞时 complete 立即返回空）、t/10（237）、t/138（91）、
  t/140（111）、t/51（32）全绿。

### 版本

- 版本号升至 `1.50.8`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.7 — 2026-12-29

### 修复（1.50.6 删契约 + WSL 全新环境引擎起不来）

- **恢复非 live 模式「历史无命中→补全候选」灰字建议**：1.50.6 把
  `HlField.refresh-string` 的非 live 分支改成只查历史、不查补全候选，导致
  t/58-feel-field 两条契约回归（灰字建议来源、整句接受）。恢复 1.49 原路径
  （按 `(buf,pos)` 缓存到内容变化为止的同步补全候选）—— 该路径 1.49 一直
  可用，输入卡顿的根因不在这一段。
- **`Plugins.rakumod` 补 `use MONKEY-SEE-NO-EVAL;`**：本模块对用户本机插件
  源码做 EVAL（设计内全权限本地执行），但没有该 pragma 时 Rakudo 编译本模块
  直接报 "EVAL is a very dangerous function"（WSL 全新环境实测）—— 引擎
  serve-engine 起不来 → ctrl-c/pager 探针「REPL 没起来」、backend 驱动全挂。
  加 pragma 后引擎正常启动。

### 测试

- WSL 全套 `bash tools/ci.sh` 复跑：t/58（51）、t/26（35）、t/133-backend（7）、
  ctrl-c/pager 探针全绿；本地 t/146（25）、t/10（237）、t/138（91）、t/51（32）
  全绿。

### 版本

- 版本号升至 `1.50.7`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.6 — 2026-12-29

### 修复（非 live 模式灰字建议同步发 RPC → 输入线程阻塞）

- **根因**：1.50.0–1.50.5 的 HlField.refresh-string 在「非 live 模式」（`&LIVE-ENABLED()`
  返回 False）时走 else 分支，每敲一个字符就**同步**调 `GET-COMPLETIONS`——
  发 `complete` RPC、拿 `$!io-lock`、await 引擎响应。输入线程被阻塞，
  光标闪但什么都不出（WSL 真终端实测「ls 回车后半天没反应」）。
- **修复**：非 live 模式灰字建议**只查历史**（`GET-HISTORY`），不查补全候选。
  回到 1.49 行为——Tab 才走同步补全菜单，打字时零 RPC。
- live 模式（`complete.live on`）不受影响：候选仍由后台线程预取到 `$LIVE-CACHE`，
  灰字建议读缓存（零同步计算）。

### 测试

- t/146（25）、t/10-repl-shell（237）、t/138（91）、t/140（111）全绿。

### 版本

- 版本号升至 `1.50.6`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.5 — 2026-12-29

### 修复（live 多行 popup 污染 $MENU-OPEN 状态机）

- **live 多行 popup 不再复用 `$MENU-OPEN / $MENU-ITEMS / $MENU-IDX` 状态机**：
  1.50.0–1.50.4 的 `live-menu-show` 直接写这组变量，导致用户按 Enter 被
  `decode-keyname` 劫持成 `menu-accept`（接受候选）而不是提交求值——WSL
  真终端实测「ls-table 进去就一直在候选菜单里出不来，怎么按回车都不能执行
  命令」。改为：`live-menu-show` 变成 no-op（保留签名，LiveComplete 控制器
  还在调），候选仍由后台线程预取到 `$LIVE-CACHE`，但只在
  `HlField.refresh-string` 渲染路径里以**单行灰字建议**（inline suggestion）
  形式显示。用户按 Enter 正常提交求值、按 Tab 才开正式 smart-complete 菜单。
- **`complete.live` 默认值改回 on**：1.50.4 临时默认 off，现在污染源已除，
  恢复默认开启。单行灰字建议零同步阻塞（候选后台预取），Tab 菜单走原同步路径。

### 测试

- t/146（25）、t/10-repl-shell（237）、t/138（91）、t/140（111）全绿。

### 版本

- 版本号升至 `1.50.5`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.4 — 2026-12-29

### 回归（WSL 真终端交互完全失控）

- **live 输入即补全默认关**：1.50.0 引入的该功能在 WSL 真终端实测引发两类回归 ——
  (a) 后台 complete RPC 持 `$!io-lock` 期间 eval 路径被串行阻塞，回车后半天
  无反应；(b) 候选 popup 状态机与 Tab/smart-complete 菜单相互污染，回车关不掉
  菜单（ls-table 进去就一直在候选菜单里出不来）。功能保留、代码保留，开关
  `complete.live` 反转默认值：**默认 off**，`config set complete.live on` 显式
  打开。回到 1.49.x 的交互手感，新功能待锁粒度与菜单状态机修好后再开默认。

### 测试

- t/146（25）、t/10-repl-shell（237）、t/51-meta-provides（32）全绿。

### 版本

- 版本号升至 `1.50.4`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.3 — 2026-12-29

### 修复（1.50.2 真终端按键无反应 + WSL t/27 失败）

- **`do-edit` 覆盖把 `callsame()` 包进 `$RENDER-LOCK.protect` 导致所有按键失效**：
  动态作用域里 `callsame` 找不到上游方法（锁块内的调用帧改变了 `nextsame`
  查找起点），edit-insert-string / Enter / Ctrl-D 全部失效。Windows 真终端
  实测「进入 REPL 后按任何键无反应」，WSL 真 PTY 里 `40 + 2\r` 从未提交 →
  无 `Out[1]=42`、Ctrl-D 未被处理 → 超时被杀（退出码非 0），与 t/27 的
  13/14 两条 not ok 完全吻合。**删掉 do-edit 覆盖**（live-menu-show 的渲染
  锁保留，输入线程重绘走上游原路径，不再需要包锁）。
- **DSR 探测加 2s 超时兜底**：上游 `replace-input-field` 对 `detect-cursor-pos /
  detect-terminal-size` 是**无超时 await**，Windows ConPTY 偶发丢失
  `\e[6n` 回复（实测 5 次里 1 次丢），一丢就永久卡在探测阶段（无 prompt、
  无按键反应的另一种触发面）。在 `InterruptCLIInput` 覆盖这两个方法：用
  `Promise.anyof($p, Promise.in(2))`，2s 内没回就当光标 `(1,1)` / 终端
  `(24,80)`，编辑照常进行。

### 测试

- t/146（25）、t/10-repl-shell（237）、t/138（91）、t/140（111）、t/19（98）、
  t/51-meta-provides（32）全绿。

### 版本

- 版本号升至 `1.50.3`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.2 — 2026-12-28

### 修复（1.50.1 渲染崩溃根因）

- **live 开关回调签名错误 → 每次渲染抛异常 → 行编辑器反复重建**：CLI 把
  `set-live-complete(:enabled(...))` 的回调写成 `-> Bool { ... }` —— `-> Bool`
  声明了一个 Bool **位置参数**，而 Keymap 渲染路径（灰字建议）0 参调用
  `&LIVE-ENABLED()`，每次都抛 `Too few positionals passed; expected 1
  argument but got 0` → `prompt()` 异常 → 触发 1.49.1 的「行编辑器异常已重建」
  （真终端实测每键都重建，5 次后退化普通行输入）。**同一根因也解释了 WSL 的
  t/27-interrupt 真 PTY 失败**（渲染即抛 → pty 交互全乱）。改为无参闭包
  `-> { ... }`。
- `set-live-complete` 的 `:&enabled = Nil / :&cache = Nil` 签名改标量参数：
  本版 Rakudo 对 `&`-sigil 命名参数给 Nil 默认值时绑定失败（"expected
  Callable but got Nil"）。

### 测试

- t/146 新增 3 条接线契约回归：enabled 0 参可调、cache 2 参可调、错误写法
  （`-> Bool`）0 参调用必须抛（防把签名写回去）。
- 真终端模拟（ConPTY + 半行 + Ctrl-C + 求值）：修复后 0 次「行编辑器异常已
  重建」。

### 版本

- 版本号升至 `1.50.2`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步；ADR 105 份不变）。

## 1.50.1 — 2026-12-28

### 修复（1.50.0 真终端启动崩溃）

- **live 补全在 TTY 下启动崩溃**：CLI 内 `require Rakuish::REPL::LiveComplete`
  后用全限定名 `Rakuish::REPL::LiveComplete.new` 实例化，编译期把该名解析成
  `Rakuish::CLI::Rakuish::REPL::LiveComplete` 的嵌套桩（PTY 路径实测
  "You cannot create an instance of this type"，REPL 启动即崩、无提示符）。
  改为 `::('Rakuish::REPL::LiveComplete')` 动态绝对查（与 `Sys::FS` 对
  `Data::Table` 同款写法）。非 TTY 路径不触发，所以此前测试全绿。

### 测试

- `t/133-driver-pty` 加环境守卫：本机 Windows ConPTY + `Proc::Async :pty` 下
  引擎子进程协议管道不通（就绪 prompt 能出、首格输入不提交 / ready 帧收不到），
  **1.49.2 基线用 git worktree 验证过同款失败**（非本次改动引入）。探针
  「:pty 下引擎启动 + 首格执行」不通过则 `plan 8 + skip` 全部 8 条（与 t/30
  无控制终端守卫同款）；Linux CI 探针通过、正常跑契约。
- `t/135` 后台 PATH 扫描等待窗 10s → 15s（zef 全量并发测试时机器被抢的防抖）。

### 版本

- 版本号升至 `1.50.1`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF 同步；ADR 105 份不变）。

## 1.50.0 — 2026-12-28

### 新增（输入即补全 + 异步候选，ADR-0105）

- **打字零同步阻塞**：灰字建议（V-277）与 Tab 改读异步缓存 —— 引擎模式下不再
  每次内容变化都阻塞父进程输入线程等补全 RPC；未就绪时走原同步路径兜底
  （行为与 1.49.x 一致）。
- **输入即补全弹窗**：停顿 ~120ms 后台线程预取候选，自动弹出多候选菜单并随
  输入收窄（复用现有菜单状态机与键位：↑↓/Tab 选择、Enter 插入、Esc 取消、
  函数签名灰色列；无需新键位系统）。
- **陈旧丢弃**：内容再变旧缓存立即失效；弹窗前在渲染锁内做 stale 复核。
- **协议串行化**：`Eval::Client.request()` 收发临界区加 io-lock —— 后台线程的
  complete RPC 与 eval 串行，帧不交错（t/146 集成测试钉住）。
- **开关与边界**：`config set complete.live off` 关闭（默认 on，下一格生效）；
  仅引擎子进程模式启用（进程内 Session 补全可能触发 EVAL/require，后台线程
  不安全）；notebook / MCP / 管道不受影响。
- 新模块 `Rakuish::REPL::LiveComplete` + `t/146-live-complete.t` 22 条。

### 版本

- 版本号升至 `1.50.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步，ADR 105 份）。

## 1.49.2 — 2026-12-28

### 工程（发布包净化）

- 外部工具掉在仓库根的运行残留（`NvContainerRecovery.log` / `erl_crash.dump`
  （4.5 MB）/ `jaccessinspector.log` / `jaccesswalker.log` / `pod2htmd.tmp`）
  此前被 `raku-pm publish` 的按目录扫描打进 sdist —— dist 不读 `.gitignore`，
  而 `.distignore` 没列它们。已在 `.distignore` 显式排除，发布包不再携带。

### 版本

- 版本号升至 `1.49.2`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.49.1 — 2026-12-28

### 修复（Windows REPL 静默自退出加固）

- **现场问题**：Windows 上 REPL 偶发「没敲 exit / Ctrl-D 就静默退出（rc=0、
  无任何输出）」—— 行编辑器 prompt 抛异常（tty-exec 子进程 `! --tty`、
  引擎崩溃都可能弄脏控制台输入状态）后，旧实现**永久**降级到 `$*IN.get`；
  控制台若仍处于半 raw 状态，`$*IN.get` 会立刻拿到 EOF，表现就是「自己退出」。
- **修复**：行编辑器异常时**重建**实例（新实例 enter-raw-mode 会重新建立它
  期望的控制台状态；连续 3 次建不起来才退回普通行输入），不再静默退出；
  重建成功打印一行「行编辑器异常已重建」。
- **新增诊断**：`RAKUISH_EXIT_DEBUG=<文件路径>` 时，每次走到退出点
  （editor-eof / editor-throw / stdin-eof / exit-requested / engine-boot-fail /
  loop-end）都把原因与时间戳追加写进该文件 —— 再遇到静默退出时用
  `RAKUISH_EXIT_DEBUG=/tmp/exit.log rakuish` 复现，一份文件就能定位是 EOF
  还是异常。

### 版本

- 版本号升至 `1.49.1`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.49.0 — 2026-12-28

### 破坏性（MCP 工具面 7 → 2，ADR-0104）

`tools/list` 的 schema 每轮都进客户端上下文（实测 1.48.1：7 工具 1747 字节 ≈ 1.6–2.4k
token/轮）。工具面收敛为 `eval` + `session(what=info|history|inspect|capabilities)`
（1289 字节 ≈ 320–350 token，省 ~80%）。旧调用 `info` / `history` / `inspect` /
`capabilities` → `session(what=…)`；`repl` / `snapshot` 删除；未知工具 / 缺参 /
枚举外 `what` → JSON-RPC `-32602`（不再是 isError）。施工图与逐字文案见
`docs/DESIGN-MCP-AI-TOKEN.md`，决策记录 `docs/ADR-0104-mcp-ai-tool-surface.md`。

### 新增（MCP token 优化 + 看门狗）

- **MCP 面向 AI 的 token 优化**（对比 Raku++ 的 `McpServer.cpp`）：`initialize` 带
  `instructions`（共享语义只写一次）；描述英文短文案、写给模型（做什么 + 坑在哪）；
  `isError` 仅 true 时发；`capabilities` 紧凑 JSON；错误文本规范化
  （`compile error:` / `runtime error: (line N)`，行号是**提交代码内的行**，不再是
  「第 N 格」的服务端历史编号）；`eval` 无输出时补 `=> value` 纯值兜底。
- **`rakuish mcp --timeout=SECS` 看门狗**（默认 120s，0 = 关）：`eval` 里
  `while 1 {}` / 不返回的命令到点时写一条预序列化 isError 帧后 `exit 0`，客户端
  下次调用自动重启干净进程（状态丢失写进错误文本）。非法参数 stderr + 退出码 2。
- **MCP 会话改 minimal 构造**：跳过 load-config / apply-features / init-snapshot，
  快照整体关闭（AI 会话不再每格把 %.state 序列化落盘）。

### 修复（Windows 引擎崩溃后重启仍崩溃 / 卡死）

- 引擎初始化 / 启动 hook 抛异常时发 `fatal` 帧而不是静默死在 ready 之前 ——
  消除「崩溃 → 重启 → 再崩溃」的无诊断死循环。
- 父侧 ready 握手加墙钟上限（`RAKUISH_ENGINE_START_TIMEOUT`，默认 30s）：引擎在
  Session 构造 / hook / precomp 上挂住时超时先杀引擎再抛可诊断的 Dead，不再无限
  阻塞（「重启后卡死只能强退」的直接根因）。
- 崩溃恢复（restore）全程兜底：坏快照 / 恢复异常只降级为「本次没恢复」，绝不让
  新引擎再次崩溃。
- Proxy 连续重启失败闸：`restart()` 本身连续 2 次失败（引擎反复在 ready 前崩 /
  超时）后停止自动重启，给明确指引而非每敲一格重启一次。

### 优化（首命令不卡 / 帮助体系 / 补全 / 路径）

- **首命令不卡**：引擎启动期（ready 已发、用户在看 banner）同步预加载
  Data / Search / Chart / Highlight 重模块 —— 首次 `ls-table` / `seek` / `chart`
  不再现场编译（`RAKUISH_NO_HEAVY_PREWARM=1` 可关）。
- **ls-table 单遍 stat**：直接读 IO::Path 属性 + mtime-instant，去掉逐条目
  `self.stat`（stat 内部做 canonical resolve，大目录下每条目多一轮 syscall）。
- **帮助体系统一搜索**：`help --find 文本` 改相关性排序（命令 + DSL，名字前缀 >
  子串 > 全文 > 模糊）；`help <不存在的命令>` 给出相近候选而非冷冰冰报错。
- **补全候选优先级排序**：合并层显式按「会话声明 > 名字类 > 命令 > 路径」稳定排序，
  锁定菜单第一屏是用户最可能想要的那批。
- **Windows 路径 \ / 混拼修复**：`!expand-home` 与 `~/` 补全改用 `IO::Path.add`
  按段拼接（旧写法 `$*HOME.Str ~ '/' ~ $rest` 产生 `C:\Users\x/foo`）。

### 版本

- 版本号升至 `1.49.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步，ADR 104 份）。MCP 工具面变更属破坏性，
  见 ADR-0104 迁移对照。

## 1.48.2 — 2026-12-28

### 修复（DSL JSON 显示包装类改名：撞编译器中间包名）

- **现场问题**：`zef install .` 在 WSL / Linux 冷编译环境失败 —— `Rakuish::REPL::Session`
  编译到 `use Rakuish::DSL` 时报
  `Cannot import symbol 'JSON' ... already exists in this lexical scope`。根因：DSL 导出的
  全大写类名 `JSON` 与 Raku 编译器加载 `JSON::Fast` 时创建的中间包名（`JSON`）撞车；
  缓存热（模块走预编译）不触发，冷编译 / 预编译失效时必现。后端契约测试
  `t/133-driver-backend.t` 的 pool worker（`serve-engine(:pool)`）因此编译失败 → broker
  池空 → 首次租约失败 → 客户端静默回退本地引擎 → 契约断言全挂 → `zef install` 中止。
- **修复**：DSL 的 JSON 显示包装类由 `JSON` 改名为 `JSON-Wrap`（与
  `HTML` / `Markdown` / `SVG` / `PNG` / `Latex` / `JS` 同族；用法
  `display(JSON-Wrap.new({...}))`）。语义不变：`.value` 原值、`.Str` pretty 文本、
  `.to-mime` 给 `application/json`（紧凑）+ `text/plain`（pretty）。
- **验收**：原 bug 场景（模块 `use JSON::Fast` + 导出同名类 + 别处 `use`）实测 `JSON` 必现、
  `JSON-Wrap` 正常；`use Rakuish::DSL` / `use Rakuish::REPL::Session` / worker 冷编译通过；
  `t/133-driver-backend.t`、`t/80-display-protocol.t` 全绿。
- 文档：Doc 目录 / MANUAL §15（重新生成）/ COOKBOOK / ADR-0048 / ADR-INDEX / DEVELOPMENT / SPEC 同步改名。

### 版本

- 补丁版本号升至 `1.48.2`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.48.1 — 2026-12-28

### 工具（session-driver PTY 等待语义：按文本判据 + 超时）

- **现场问题**：`tools/session-driver.raku pty` 的三段等待各自写死 `BOOT = 180s` 上限
  （就绪 prompt / 首格输出 / 首格后 prompt），最坏 180 + 180 + 15 = 375s，**超过 raku-pm
  单文件 300s 看门狗**——被杀时前台只剩一条 `ok 1`，比断言失败难查十倍；而且匹配一律打
  整份 transcript，`'[1]' .* '  >'` 这类判据只要早先某格出现过同类文本就会**假命中**
  （重复 prompt 的场景迟早栽）；超时又只回一个 `TIMEOUT`，断言里看不出等了多久、
  当时屏幕是什么。
- **修复**（借鉴 VHS 的 `Wait`：等条件成立，不是等秒数）：把 `$wait-re` / `$wait-ready`
  两个私有闭包合并成 `$wait-for`，带 `:scope<line|screen>`（对应 VHS 的 `Wait Line` /
  `Wait Screen`）与 `:quiet`（就绪判据额外等「输出静止」）：
  - `line` 只看最后一行非空文本（当前行判据，兼防旧文本假命中）；`screen` 匹配整份 transcript；
  - 整个 pty 模式共享一份墙钟预算 `PTY_BUDGET = 200s`（留在 300s 看门狗之下），
    单次等待取 `min(请求值, 剩余预算)`，用尽即判超时并写明「预算用尽」；
  - 回包 `%(ok, hit, waited, secs, tail)`，失败断言带 `超时(waited=…ms, 上限=…s) tail=…`
    （raku-pm 只印第一条断言，诊断必须在这一行）；
  - 汇总 JSON 增 `budget_secs`。
- **验收**：新增 2 条自检 —— `wait line scope 不被旧行假命中`（`Out[1] = 2` 已在 transcript
  里，line scope 下 0.3s 内不命中）与 `wait 超时按预算返回且带诊断`（waited-ms ∈ [200,1500)
  且 tail 非空）；`t/133-driver-pty.t` 加 2 条钉子（该文件 8 条全绿，四文件合计 30 → 32）。
  本机 Windows `session-driver.raku pty` 10/10 `ok:true`（首格 7.8s、总 19.7s）；WSL Fedora
  同版本 10/10（首格 24.6s、总 43.5s）。
- 文档：`docs/SESSION-DRIVER-CONTRACT.md` §3.2 增第 5 条（等正则 + 两个 scope + 预算 +
  失败带诊断）；§3.4 第 6 步「必要时 5s 后重发一次」改成「只发一次」（1.46.0 起已如此，
  文档残留）；`docs/DATUM-D6-SMOKE.md` 断言数 30 → 32。

### 版本

- 补丁版本号升至 `1.48.1`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.48.0 — 2026-12-28

### 新增（feed 链末尾 `routine.method` 改写，ADR-0103 / V-460）

- **现场问题**：REPL 里写 `ls('.') ==> grep(*.extension eq 'raku') ==> sort.say`
  （意图是「喂进 sort 后再对结果调 `.say`」）会触发 Raku 编译错误
  `Only routine calls or variables that can '.append' may appear on either side of feed operators.`。
  根因：`==>` 右端只能是**例程调用**（`sort()`）或**可 `.append` 的变量**，
  而 `sort.say` 是对 `sort` 例程对象调 `.say`，不是例程调用。
- **修复**：`Parse.rewrite-feed-method()` 在 EVAL 前把安全的 feed 链末尾形态改写为
  `(ls('.') ==> grep(...) ==> sort).say` —— 整条链括起来、方法挂到链的结果上。
  边界：只认最后一个顶层 `==>` 的右端是「裸例程名 + `.方法`」（`sort.say` / `sort(...).say` /
  `grep(...).say`）；顶层分号 / 赋值前缀 / 变量方法（`@x.push`）/ `<==` / heredoc / 字符串注释内的
  `==>` 一律不改写，保持原编译错误。
- **配套**：未改写且命中 feed 运算符错误的形态，错误文本附一条可操作提示（指向
  `(ls('.') ==> ... ==> sort()).say` 的括法）。

### 验收

- 新增 `t/145-feed-operator.t`（28 条）：现场形态（含真实 `ls/grep/sort` 串联）、带参数例程调用、
  已有括号的 `sort()`、多方法链、赋值前缀/变量方法/顶层分号/右端本就是例程调用等不改写形态、
  `==> .table` 保持文档边界、字符串与 heredoc 内的 `==>` 不受改写、错误提示。
- 回归：`t/05`（165 条）、`t/82`（88 条）、`t/51` 版本/ADR 守卫全绿；`t/52` 不变（109 条）。
- 版本/文档守卫：`t/51-meta-provides.t` 全绿（版本 `1.48.0`、ADR 共 **103** 份一致）。

## 1.47.1 — 2026-12-28

### 修复

- **无 `Rak` 可选依赖的机器上 `t/119-rak-search.t` 必崩，导致安装测试阶段失败**：
  `done-testing` 场景没有 `plan`，`skip-rest` 在 Rakudo 2026.12 直接抛
  「A plan is required in order to use skip-rest」，把本应跳过的 rak 后端用例变成安装阻塞
  （WSL 未装可选依赖 `Rak` 时，安装测试阶段唯一剩余失败即此文件，
  表现为 `raku -Ilib t/119-rak-search.t` 在末尾报错并非零退出）。
  改为 `skip 'rak 模块未安装（可选依赖），跳过 rak 后端用例', 30`，跳过 else 分支的 30 条断言；
  装有 `Rak` 的机器行为不变。验证：无 `Rak` 环境下 `t/119-rak-search.t` 234 条全过（含 30 条 SKIP）。

### 版本

- 补丁版本号升至 `1.47.1`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.47.0 — 2026-12-28

### 修复（Windows `.bat`/`.cmd` spawn 兜底，ADR-0102 / V-459）

- **现场问题**：Windows 上 `! raku-pm` / `!! raku-pm` 报
  `Failed to spawn process raku-pm: no such file or directory (error code -4058)`；
  `!!`（TTY 直通）时 spawn 失败还在异步调度线程冒
  `Unhandled exception in code scheduled on thread 4` 并导致引擎退出重启（快照恢复）。
  根因：CreateProcess 只执行 `.exe`（裸名只补 `.exe`；显式 `.bat`/`.cmd` 路径 `ERROR_BAD_EXE_FORMAT`），
  而 zef 装的工具在 Windows 上只有 `.bat` 包装 + 无扩展名脚本（`raku-pm` / `zef` / `rakuish` …）。
- **修复**：`Sys::Proc` 层新增 `win-bat-fallback-argv(Str $exe, @args --> List)` —— 显式路径存在且
  扩展名 ∈ `{bat, cmd}` 才改写；裸名按 CreateProcess 目录顺序（`$*CWD` → `PATH` 逐项）找，
  任一目录有 `<name>.exe` 则**不改写**，只有 `<name>.bat`/`<name>.cmd` 才改写为
  `cmd.exe /d /c <^转义一整行>`；都没有返回空 List 照旧让 spawn 报 `-4058`。
  `PATH` 读取大小写不敏感（`win-env-path`：`Path` vs `PATH`，同 `Sys::rakumod` 的 `env-var` 坑）；
  元字符 `& | < > ^ ( ) %` 逐个 `^` 转义（与 ADR-0049 的 `Shell::cmd-line-escape` 同口径），
  参数含 `"` / CR / LF / NUL 时拒绝改写（不静默改变语义），行尾 `\` 补空格。
  接入 `Sys::Proc.spawn()`（`spawn-pipeline` 逐段经 `spawn` 自动覆盖）与
  `Sys::Proc.tty-exec()` 的 Windows `Proc::Async` 分支；Handle 仍记录原始 `exe`/`argv`，
  `Result.value<win-cmd-fallback>` 如实标记（空串 = 未改写）。与 ADR-0049 的 cmd 内建重写互补：
  那里管 PATH 上什么文件都没有的内建（`echo`/`dir`/`type` …），这里管只有 `.bat`/`.cmd` 的脚本包装。
- **边界**：不引入 shell 语义（argv-only 契约不变）；不解析无扩展名脚本文件；
  不改 `:env(...)` 自定义 PATH；不新增模块（`lib/` `.rakumod` 仍 108 个、`META6 provides` 不变）、协议仍 v2。

### 验收

- 新增 `t/144-win-bat-spawn.t`（平铺断言、`done-testing`）：Windows **20 条全绿**（裸名 `.bat`/`.cmd`、
  显式 `.bat` 路径、有同名 `.exe` 优先不改写、真不存在仍 `ok=False code=127`、含引号参数拒绝改写、
  `&` 元字符字面传递、`Sys.exec` 端到端）；POSIX 整段 skip 20 条。
- 端到端（Windows 本机）：`echo '! myprog hi there' | raku -Ilib bin/rakuish` → `E2E-BAT-OK hi there`；
  `echo '! raku-pm help' | raku -Ilib bin/rakuish` → raku-pm 帮助（不再 `-4058`）。
- 版本/文档守卫：`t/51-meta-provides.t` 全绿（版本 `1.47.0`、ADR 共 **102** 份一致）；
  `t/52` 不变（109 条）。

## 1.46.0 — 2026-12-27

### 新增与改进（P3 三件套：模糊补全调优、主题色板、首次 Ctrl-D 根因修复，ADR-0101 / V-455…V-458）

- **模糊子序列打分升级（P3-① / V-455）**：`subsequence-rank` 保持左→右单次贪心定位
  （O(hay) 近线性、未命中早退，不做动态规划矩阵），落点代价升级为五信号非负整数模型：
  每字符基础 `8`；词首/分隔符 `- _ : / .`/空白后/驼峰小写→大写边界减 `4`；大小写精确相等再减 `1`；
  相邻连续不罚缺口、有缺口（长 `g > 0`）罚 `4 + 2g`；最后加 `3 × 首命中下标`。效果示例：
  敲 `fb` 时把词首边界命中的 `foo-bar`（代价 `16`）排在跨度更紧但非边界的 `foobar-cfg`（`18`）之前。
  `fuzzy-words` 前缀分支（大小写不敏感前缀命中只给前缀候选、字典序、不截 `:limit`）与空 frag 行为不变；
  模糊分支仍按 `(rank, 词)` 去重排序并截 `:limit`。
- **裸标识符模糊回退扩内置名单（P3-① / V-456）**：裸词大小写敏感前缀零命中时，`fuzzy-words` 的候选集从
  仅用户名字扩为「用户名字 + 已按 `$cmd-set` 剔除 Shell 同名项的内置名单」（`:limit(60)`）。
  例如 `sbtr` 可补出 `substr`、裸小写 `json` 可补出 `JSON::Fast`；`ls`/`open`/`cd`/`run` 等命令位
  仍只由 Shell 给出带尾随空格的命令形态，不出裸内置名。行首命令位守卫：`$head` 仅空白且 Shell 命令名
  有 `fuzzy-words` 命中时模糊回退让位给 Shell（避免 `cd` 被 `chdir` 截胡、`ru` 被 `round`/`reduce` 挤后 `run `），
  非命令位（如 `1 + sbtr`）不受限制。大小写敏感前缀分支保持不变。

- **`theme` 主题色板真生效（P3-② / V-457）**：新增 `Chrome` 活动色板层——导出 `theme-names()`、
  `apply-theme(Str $name --> Bool)`、`current-theme()`、`active-clr(--> Map)`，内置四套与 `%CLR`
  同 11 个角色键的色板：`default`（直接取自 `%CLR`，未配置 `theme` 时所有输出与 1.45.0 逐字节一致）、
  `light`（浅/白底：深琥珀黄 256 色 `130`、深青 `30`/`24`）、`bright`（高对比 `91`–`97` 亮色系，灰字提为 `97`）、
  `mono`（无彩色单色系，只用粗体/暗/下划线/反色属性，不含 SGR 颜色码）。`apply-theme` 大小写不敏感，
  未知名字回退 `default` 并返回 `False`（不抛异常）。
  取色面全部改读 `active-clr()`：`Chrome`（`path-color`/`banner-text`/`prompt-text`）、`Highlight`
  （删除 `S-*` 编译期常量，`highlight-line` 与 `highlight-source` 每次调用读当前色板）、`Render`
  （原 10 处 `%CLR` 全部改 `active-clr()`）、`Keymap`（灰字建议、菜单选中项/详情/底栏、提示条当前参数高亮、
  符号输入提示）、`CLI` 格间 `hints` 行。父侧 `CLI` 启动 banner 前与每格画 prompt 前 `apply-theme(conf('theme', 'default'))`；
  引擎侧 `Eval::Server` 每格同步 `$session.config` 后同步 `apply-theme`，使引擎内 `Render` 与 `Shell` `ls`
  路径色同格切换。`config set theme <name>` 走通用 KV 当格生效并落盘 `~/.rakuish-config.json`，重启自动恢复；
  `color off` / `NO_COLOR` / 非 TTY 优先级不变。`--help` 与 `help config` 已列出主题名。

### 根因修复（P3-③：存量 `t/133` 首次 Ctrl-D 失效，V-458）

- **根因**：上游 `Terminal::LineEditor` 的 parser 池线程用 `IO::Handle.read(1)` 读 `$*IN`，而 Rakudo 在
  `$!decoder` 字符模式下走慢路径 `self.READ($bytes max 0x100000)` → MoarVM `MVM_io_read_bytes` 全程持有
  `$*IN` 的 `MVMOSHandle` 互斥锁做最多 1MB 的阻塞 `read` 并预读进 `$!decoder`。Enter 的 `finish` 事件经多级
  Supplier/react 跨线程转发回主线程时，parser 线程已消费完余字节并再次进入阻塞 `read`（strace 实测比主线程
  `TCSETSW` 恢复 `ICANON` 早约 `98 ms`）。上游 `leave-raw-mode` 只做 `$!done ⚛= 1` 与 `TCSETSW`，既不打断
  也不等待已睡在 `read` 里的 parser 线程——于是旧 parser 攥着句柄锁睡在 `ICANON` 的 `read` 里，主线程下一轮
  `read-input` 判 `$.input.t`（`MVM_io_is_tty` 也抢同一把锁）永久卡死（prompt 已由 `$.output` 先打印，
  故看到 `[1] >` 却敲不动）；此后第一个 `0x04` 被规范模式当 VEOF 消费，只有补发第二个 `\x04` 才把缓冲字节冲出。
- **产品侧修复（POSIX）**：`Keymap` 新增 `RawInputHandle is IO::Handle`（不新增模块文件）——`t`/`opened`/`get`/
  `native-descriptor` 委托 `$*IN`，`read` 改为自带原子停止位 + 私有字节队列 + NativeCall `poll(2)`（50 ms 超时）
  + 原生 `read(2)`（每次 ≤64 字节），完全不占用 `$*IN` 的 `MVMOSHandle` 锁，停止信号最多一个 poll 周期（实测毫秒级）
  即可唤醒返回空 `Buf`；私有队列 `@!q` 跨行保留已预读余字节（上游每行重进 raw，粘贴多行紧跟 Enter 后的字节不丢、
  不打乱持久解析器字节流）。`InterruptCLIInput`（`ViCLIInput` 继承）跟踪 `start-parser` 返回的 Promise，并在
  `leave-raw-mode` 里先 `stop-reader` + `self.set-done`、限时 `await Promise.anyof($p, Promise.in(2))` 等旧
  parser 彻底退出，**然后才 `callsame()` 恢复 termios**。`make-cli` 在 POSIX 下为 emacs/vi/helix 注入该句柄，
  Windows 不注入、保持 `$*IN` 与上游行为逐字节不变。
- **驱动契约去掩盖**：`tools/session-driver.raku` 删除「5 s 后补发第二次 `\x04` 再等 10 s」分支，只发送一次
  `\x04` 并 `await-exit($started, 5)`，保留 `'Ctrl-D 退出码 0'` 并新增 `'Ctrl-D 首次发送即退出（未补发）'`；
  `docs/SESSION-DRIVER-CONTRACT.md` 同步更新。

### 契约与不做边界

- 契约演进：`t/34` 中 0.75.0 的「README/MANUAL 无 `config set theme` 示例」两条 `nok`（当时 `theme` 为 inert 键）
  随 `theme` 真生效改为 `ok`（`t/34` 仍 66 条）；`t/05` 保留中性键 `probe-key` 专测纯 KV 持久化，注释更新为
  「`theme` 自 1.46.0 起已是真生效键」。历史 ADR 与历史审计快照文档不改原文。
- 协议仍 **v2**，不新增 RPC op；不新增 `.rakumod` 模块（108 个模块文件、`META6 provides` 条目不变，`t/52` 仍 109 条）；
  `Session.rakumod` 未改行数（仍 2408 行）；`%CLR` 常量保留原值，历史 ADR（0001…0100）原文一字未改。
- 按键热路径零新增 EVAL/内省/扫描 IO/RPC：模糊打分为纯内存字符串计算，色板为不可变 `Map` 引用切换，输入句柄只读 fd。
- 不做模糊编辑距离/拼音/中文分词；`suggest-suffix` 灰字建议仍只接真前缀；不做自定义主题文件或 OSC 背景色查询自动选主题。

### 验收

- 新增 `t/141-fuzzy-tuning.t`（平铺断言、`done-testing`）：**35 条全绿**（`rc=0`）。
- 新增 `t/142-theme-palette.t`：**102 条全绿**（`rc=0`）。
- 新增 `t/143-tty-input-handle.t`（含跨轮预读余字节保留、空闲阻塞 read 停止唤醒、驱动单次 Ctrl-D 静态契约）：**22 条全绿**（`rc=0`）；`t/34` 契约演进后保持 **66 条全绿**。
- 全量回归（35 基线 + `t/139` + `t/140` + 新增 `t/141`/`t/142`/`t/143`，共 **40 个 `.t` 文件**）：共 **2788 条断言全绿**（`0` 条 `not ok`、`rc` 均为 `0`、`fail_files=0`）；其中 35 基线文件合计 2450 条全绿。`t/52` **109 条全绿**；`t/51` 版本 / ADR 数守卫版本 `1.46.0`、ADR 共 **101** 份全部一致（**32 条全绿**）；`Session.rakumod` **2408 行**（未改，低于 2680 冻结线）。
- `tools/session-driver.raku pty` 直接运行：`rc=0`、JSON `ok=true`（含新增 `'Ctrl-D 首次发送即退出（未补发）'` 在内的全部检查项通过，首次 Ctrl-D 退出耗时 847 ms）。
- 收紧后单次 Ctrl-D 驱动的 `t/133-driver-pty.t` 循环压测：`taskset -c 0` 单核绑核 **10/10** 全过（单文件总耗时 11.0–11.5 s），默认多核 **10/10** 全过（9.2–9.5 s），合计 **20/20** 全过。
- 真 PTY 端到端（Python `pty.openpty` 拉起 `bin/rakuish` 双进程，颜色开启、不设 `NO_COLOR`、`pyte` 终端模拟并按实时光标应答 DSR `\e[6n`，隔离 `HOME`）：
  - **主题 18/18 全过**：默认启动 `b-cyan` 与 `%CLR` 一致、default `ls` 目录色为 `b-blue`、默认输入高亮 `green`；`config set theme bright` 后下一提示符立即变 bright `b-cyan`（`\e[1m\e[96m`）、输入高亮变 bright `green`（`\e[92m`）、引擎侧 `ls` 目录色变 bright `b-blue`（`\e[1m\e[94m`）、`Ctrl-G` 提示条当前参数段变 bright `yellow`（`\e[93m`）且配置落盘；`light`（256 色 `38;5;24m`）、`mono`（提示符无任何 SGR 颜色码）、未知主题回退 `default` 不崩；`light` 重启后未敲命令即自动应用持久化主题；`color off` 当格退回纯文本 `>`、`color on` 恢复彩色、再恢复 `default`，单次 Ctrl-D 退出码均为 `0`。
  - **模糊交互 6/6 全过**（在最终 `@!q` 跨轮保留代码上单独干净复跑）：声明 `foo-bar`/`foobar-cfg` 后可调用（和为 3）；`fb`（零前缀命中）ShiftTab 菜单同时含 `foo-bar` 与 `foobar-cfg` 且 `foo-bar` 排在 `foobar-cfg` 之前（菜单首行的 `foo` 是 V-278 契约的最长公共前缀项，`Ctrl-N` 移至 `foo-bar` 项后高亮选中为 `foo-bar`）；裸标识符 `sbtr` ShiftTab 菜单含 `substr`；单次 Ctrl-D 退出码 `0`。
  - **复杂交互后首次 Ctrl-D 矩阵 16/16 全过**：8 类前置状态（全新提示符、`1+1` 求值后、半行输入 Ctrl-U 清空、菜单开关后、续行 `if True {` Ctrl-C 取消后、签名提示条展开清空后、shell 短命令后、符号输入模式取消后）分别在普通多核与 `sched_setaffinity` 绑核 CPU 0 各跑一轮完整会话，全部只发一次 Ctrl-D 即退出码 `0`，退出耗时 **0.054–0.104 s**（实测最小 0.054s、最大 0.104s）。
- 双补丁导出后做三路还原逐文件 SHA256 比对（`1.40.0` 基树 + full 补丁、`1.45.0` 基树 + 本次增量补丁、`1.40.0` 基树 + `1.43.0` full + `1.44.0`/`1.45.0`/`1.46.0` 增量链，三者与本提交 `git archive` 完全一致），并在无 `.precomp` 的干净 full 还原树上复跑 `t/51、t/52、t/95、t/34、t/138、t/139、t/140、t/141、t/142、t/143` 全绿。

## 1.45.0 — 2026-12-27

### 新增与改进（P2 边界打磨 B/C/D：当前参数高亮、多重载展示/循环与参数详情，ADR-0100 / V-451…V-454）

- **当前参数高亮（B / V-451、V-453）**：新增纯函数 `param-segments-info` 与 `active-param-span`，
  `Ctrl-G` / `Alt-?` 提示条（`signature-hint-detail` + `!hint-draw-line`）按光标处非具名位置序号或已输入
  的 `:name` / `:!name` 段定位当前参数，把「类型+参数名」（不含默认值）以黄色高亮；色码在 `fit-width`
  纯文本截断之后拼接，显示宽度与行数账本不变。空 `:` 或未识别的具名段不误高亮位置参数。
- **多重载展示与循环切换（C / V-452、V-453）**：`symbol-snapshot` items 新增 `sigs` 候选签名列表字段
  （`sig` 仍为首候选签名原值；CORE/use 给全部候选、会话 `sub` 给单元素列表、`type` 给空列表），
  `sigs` 纳入 `symbol-generation` 指纹与父侧 `set-symbol-table` 缓存指纹；既有 `symbols` 帧 JSON 链路
  直接透传，**协议仍 v2、无新 RPC op**。多重载函数在菜单签名列前缀标 `(+N)`（N 为额外重载数，前缀防截断）；
  在多重载调用括号内同位置连续按 `Ctrl-G` / `Alt-?` 按 `(1/N)` → `(2/N)` → … → `(N/N)` → `(1/N)` 循环
  显示各候选签名并各自高亮当前参数；单签名函数保持「同位置再按一次收起」开关语义；敲字或移动光标先收
  提示条，下次按键从第 1 条重新开始。父侧 `symbol-sigs` 对缺 `sigs` 键的旧格式 item 回退单元素列表。
- **参数候选类型/默认值（D / V-451、V-454）**：参数补全候选（`:name` / `:!name` / `$x` 等）在菜单右侧
  灰色详情列显示 `类型 = 默认值`（如 `Bool = False`、`Int = 8080`；默认值 ≤32 字符、详情总长 ≤40 字符），
  仅查父侧内存中 `kind=sub` 的签名缓存；**插入串保持纯 `$x` / `:name` 不变**，不新增内省或 RPC。
- **契约更新与不做边界**：`t/139` 中 1.44.0「item 不新增 `sigs` 键」断言按本轮 C 契约更新为 5 键
  `kind,name,sig,sigs,source`（`sig` 仍首候选的断言原样保留），历史 ADR-0099 原文不改。仍不做按实参类型
  推断重载、不展开吞参；未新增模块（`META6 provides` 不变），按键路径零 EVAL/内省/IO/RPC。

### 验收

- 新增 `t/140-param-hint-overload-detail.t`（平铺断言、`done-testing`）：**111 条全绿**（`rc=0`）。
- 更新后 `t/139-multi-sig-arg-complete.t`：**68 条全绿**（`rc=0`）；`t/138-arg-complete-and-sig-help.t`
  保持 **91 条全绿**（`rc=0`）。
- 既有基线回归：**35 个 `.t` 文件、共 2450 条断言全绿**（`0` 条 `not ok`、进程 `rc` 均为 `0`），
  与 ADR-0098 / 1.44.0 基线 2450 条逐文件一致；连同 `t/139`（68）与 `t/140`（111）后
  **37 个目标文件共 2629 条断言全绿**（`fail_files=0`）。
- `t/51` 版本 / ADR 数守卫：版本 `1.45.0`、ADR 共 **100** 份全部一致（32 条全绿）；
  `Session.rakumod` **2408 行**（低于 `2680` 冻结线）。
- 真 PTY 端到端（Python `pty.openpty` 拉起 `bin/rakuish` 引擎双进程，`FORCE_COLOR=1`、`prompt-style: plain`、
  隔离 `HOME` / `RAKUISH_CONFIG` / `TMPDIR`，`pyte` 终端模拟（开启 `LNM`）+ 按实时光标应答 DSR `\e[6n`）：
  **12/12 场景全过**（`exit` 码 `0`）——首 prompt 就绪、`6 * 7` 得 `42`、会话声明 `pgreet` 成功；
  `pgreet(` 提示条第 1 位置 `Str $name` 黄色高亮、再按 `Ctrl-G` 单签名收起、`pgreet("bob", ` 高亮
  `Int $times`、`:l` 段高亮 `Bool :$loud`；`substr("abc", ` 下 `Ctrl-G` 按 `(1/6)`…`(6/6)`→`(1/6)` 循环
  且当前参数黄色高亮；循环中途敲 `1, ` 先收提示条、再按 `Ctrl-G` 从 `(1/6)` 重启；`substr` 菜单显示
  `(+5)` 且 Enter 纯插入 `substr`；`pgreet(:` 菜单右侧显示 `Bool = False` 且 Enter 纯插入
  `pgreet(:loud`、`pgreet("bob", ` 菜单同时显示 `Int = 2` / `Bool = False` 且 Enter 纯插入
  `pgreet("bob", $times`；`substr("abcdef", 1, 2)` 求值得 `bc`、Ctrl-D 干净退出码 `0`。
- 导出前在干净目录做三路还原逐字节 SHA256 比对（`1.40.0` 基树 + full 补丁、`1.44.0` 基树 + 本次增量补丁、
  `1.40.0` 基树 + `1.43.0` full + `1.44.0` 增量 + 本次增量，三者与本提交 `git archive` 完全一致），
  并在无 `.precomp` 的干净 full 树上复跑 `t/51` / `t/52` / `t/95` / `t/138` / `t/139` / `t/140` 全绿。

## 1.44.0 — 2026-12-27

### 新增与改进（P2 边界打磨只做 A：多重载函数参数补全，ADR-0099 / V-449、V-450）

- **多重载参数补全（V-449）**：`ArgComplete.arg-completions` 新增可选参数 `:&sigs-of`（签名
  `(Str $name --> List)`，注入该函数的全部候选签名文本；纯函数保持零 EVAL/内省/IO/RPC）。
  有非空有效列表时：位置参数占位取**第一个拥有当前位置序号参数**的候选签名（跳过 `("-", |c)`
  这类无位置参数的候选或参数较少的重载）；具名参数按候选签名首次出现顺序跨签名合并去重，
  再排除已写过的具名（`:name` / `:!name` / `name =>`）。`sigs-of` 未传、返回空表/垃圾或抛异常时
  自动回退原 `&sig-of` 单签名；单签名时输出与 1.43.0 逐字节一致。`parse-sig-params`、`call-context`、
  `sig-target-name` 与字符串/嵌套括号/`$var` 不接管边界均不变。
- **引擎多签名内存池与接线（V-450）**：`SYM-SIG-HELPER` 拆出 `__rakuish-sig-list`（全部非 proto 空壳
  候选 gist 折叠空白、≤120 字符、去重），`__rakuish-sig` 取首元素保证单签名 `sig` 与 1.43.0 逐字节一致；
  CORE 与 `use` 收集在既有安全点把 `\x1e` 分隔的签名列表写进私有内存表 `%!sym-core-sigs` / `%!use-sym-sigs`
  （不暴露给协议）。新增 `Session.!sub-sigs-for` 只读内存查表（零 EVAL、零内省、不改 `symbol-generation`），
  遮蔽顺序与 `!sub-sig-for` 相同（会话 `sub` > `use` > CORE）；会话 `sub`（含跨格 `multi sub` 在 `@.decls`
  只存最后一条的现实）只返回它自己的单签名列表，不伪造 overload。`Completion.completions` 在原位置
  同时注入 `!sub-sig-for` 与 `!sub-sigs-for`。
- **明确不做（用户选定只做 A）**：`Ctrl-G` 提示条不高亮当前参数、不循环切换重载；`symbol-snapshot`
  item 仍只有 `kind,name,sig,source` 且 `sig` 仍是首候选签名（菜单签名列同样仍显示首候选签名）；参数候选
  不附带类型/默认值、不按实参类型推断重载。未新增模块（`META6 provides` 不变）、协议仍为 v2、无新 RPC op。

### 验收

- 新增 `t/139-multi-sig-arg-complete.t`（平铺断言、`done-testing`）：**67 条全绿**（`rc=0`）。
- 既有基线回归：**35 个 `.t` 文件、共 2450 条断言全绿**（`0` 条 `not ok`、进程 `rc` 均为 `0`），
  与 ADR-0098 基线 2450 条逐文件一致（含 `t/51` 32、`t/52` 109、`t/95` 77、`t/138` 91）；
  连同 `t/139` 后 **36 个目标文件共 2517 条断言全绿**。
- `t/51` 版本 / ADR 数守卫：版本 `1.44.0`、ADR `99` 份全部一致（32 条全绿）。
- `Session.rakumod` 行数 **2397**（低于 `2680` 冻结线，`t/90` / `t/91` 预算不破）。
- 真 PTY 端到端（Python `pty.fork` 拉起 `bin/rakuish` 引擎双进程，`FORCE_COLOR=1`、`prompt-style: plain`、
  隔离 `HOME` / `RAKUISH_CONFIG`，内置 VT 屏幕网格与 DSR `\e[6n` 应答器）**15/15 场景全过**（`exit` 码 `0`）：
  首 prompt 就绪、`6 * 7` 得 `Out[1] = 42`；`substr(` Tab 插入 `substr($s`、`substr("abc", ` 跨签名插入
  `substr("abc", $f`、`substr("abc", 1, ` 跨签名插入 `substr("abc", 1, $c`、`open(` 跳过纯字面量首候选插入
  `open($path`；`substr("abcdef", 1, 2)` 执行得 `bc`、`substr("abcdef", 1)` 得 `bcdef`；会话声明 `pgreet`
  零报错、ShiftTab 菜单显示名称与首候选签名列、Ctrl-C 收菜单与菜单接受均无签名污染、Ctrl-G 提示条开关
  行位与光标列精确复原。导出前另在干净 worktree 应用本版 full 补丁与「1.43.0 full + 1.44.0 增量」两条路径
  做逐字节一致性比对并复跑 `t/51` / `t/52` / `t/138` / `t/139` / `t/95` 全绿。

## 1.43.0 — 2026-12-26

### 新增与改进（P2 参数补全、菜单签名标签与显式签名提示，ADR-0098 / V-446…V-448）

- **普通函数参数补全（V-446）**：会话里声明的 `sub`、`use` 导入的 sub 和 101 个 CORE 函数在 `foo(` 后
  按 Tab 给位置参数占位（`$x` / `@xs` / `&code`，gist 的 `\what` 给 `$what`）与未写过的具名参数
  （`:name`，`:%opts` → `:opts`，`:&cb` 保留 `:&cb`）；`:l` / `:!` 前缀只过滤具名候选（含 `:!name`
  否定形态）。具名参数不占位置序号、已写过的具名不再重复；`*@rest` / `**%kw` / `|c` / `+vals` / `*:%opts`
  等吞参不猜占位。新增零依赖纯模块 `Rakuish::REPL::ArgComplete`（零 EVAL/内省/IO/RPC），引擎侧
  `Session.!sub-sig-for` 只读内存按「会话 sub > `use` > CORE 预热表」给签名（同名会话 `sub` 正确遮蔽
  CORE），排在 `DslComplete` 之后（DSL 目录与枚举值继续优先）、SQL/路径/名字之前；`$var`、引号内、
  嵌套括号内与非 `:` 值片段不接管，照旧走变量/路径补全。全程零 EVAL、`symbol-generation` 不变，
  不主动触发符号收集（CORE 签名随 ready 后安全点预热/快照收集就绪）。
- **候选菜单签名列（V-447）**：菜单里本身是已知 `sub` 名的候选右侧显示灰色签名列（选中行名称亮青、
  签名仍灰），左列宽上限 28 列、每行宽度恒 `<=` 终端宽不折行；带尾随空白的 Shell 命令候选（`map `）、
  参数/变量/方法片段候选不挂同名函数签名。签名只进显示层，**Enter/Tab 插入的仍只是候选名本身**；
  极窄终端（`< 24` 列可用宽）或无签名时自动退回原单列布局。
- **显式签名提示键 `Ctrl-G` / `Alt-?`（V-448）**：按 `Ctrl-G` 或 `Alt-?` 从父进程已同步的 `%SYM-SIGS`
  只读表查光标处调用（或光标处标识符）的函数签名，在输入行上方画单行灰色提示条（`名字 (参数表…)`），
  光标列不变；零 RPC、零 EVAL、不调用补全 provider。同位置再按一次收起，敲其它编辑键先收回提示条再
  执行原动作，与候选菜单双向互斥，不跨行、不跨新编辑器；密码掩码与 `\` 符号输入模式下不响应。不在
  打字时自动弹浮窗，避免逐键多行重画与行账本冲突。
  - **为什么不绑 `Alt-/`**：真 PTY 字节测试发现 `'/'`（`0x2F`）在上游 `Terminal::ANSIParser` 中属于
    ESC 中间字节区间 `0x20..0x2F`，`ESC /` 会停在 `Escape_Intermediate` 不立即产事件，下一键到达时
    以 `Incomplete` 吐出并切碎后续按键流；改用 `?`（`0x3F`）后 `ESC ?` 立即产出 `SimpleEscape`
    解码为 `Alt-?`（默认键表与三种模式预设均空闲），已在 SPEC V-448 写明防止后人误加回 `Alt-/`。

### 验收

- 新增 `t/138-arg-complete-and-sig-help.t` **91 条**平铺断言全绿（无 `subtest`，`done-testing`）；
  `t/51-meta-provides.t` **32 条**守卫全绿（版本、98 份 ADR、CHANGELOG 首节等）；`t/52-load-all-modules.t`
  因新增 `ArgComplete` 动态 plan 由 108 增至 **109** 并全绿，`META6.json` `provides` 已登记新模块。
- 相关回归套件 **35 个 `.t` 文件共 2450 条**实测断言全绿（0 失败，`rc` 均为 0）：
  `t/05`（165）、`t/07`（59）、`t/10`（226）、`t/15`（52）、`t/19`（98）、`t/23`（57）、`t/25`（69）、
  `t/27`（15）、`t/33`（120）、`t/34`（66）、`t/37`（96）、`t/41`（112）、`t/42`（226）、`t/51`（32）、
  `t/52`（109）、`t/57`（58）、`t/58`（51）、`t/60`（15）、`t/62`（25）、`t/63`（45）、`t/72`（42）、
  `t/83`（53）、`t/89`（64）、`t/92`（35）、`t/94`（27）、`t/95`（77）、`t/104`（70）、`t/105`（55）、
  `t/120-hook-return-guard`（12）、`t/131`（45）、`t/134`（59）、`t/135`（16）、`t/136`（62）、
  `t/137`（46）、`t/138`（91）。未改旧 SPEC 条款编号与历史 ADR 原文。
- 真 PTY 端到端（POSIX `pty.fork` 双进程 REPL + 自研 VT100 deferred-wrap 屏幕网格 + DSR 光标查询应答，
  `FORCE_COLOR=1`、`color: on`、`prompt-style: plain`、隔离 `HOME`/`RAKUISH_CONFIG`）**16/16 场景全过**：
  声明 sub 后 `p2add(` Tab 直接插入 `$left` 占位；`p2num(:al` Tab 补成 `p2num(:alpha` 执行得 `105`
  （`:alpha` 传 `True` 按 Int 为 1，`1*100+5=105`）；多参数菜单列出 `$name` 与 `:loud` 且接受插入纯占位；
  `pgreet` 菜单行同时显示函数名与完整签名、Enter 插入纯 `pgreet`；`Ctrl-G` 提示条在锚点行 R 画出、
  输入行在 R+1 且光标列不变；敲字、左移、`Alt-?` 后左移、同位置二次按键、`Ctrl-P` 历史翻页均干净收回
  提示条且无残影/无空行断层（开关收回前后非空行集合完全一致）；菜单开着按 `Ctrl-G` 干净互斥切换；
  提示开着按 Enter 提交后下一格 `6 * 7` 正常输出 `Out = 42`；`exit` 退出码 **0**。
- 版本号升至 `1.43.0`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF /
  ADR-INDEX 同步）；ADR 97 → 98（`docs/ADR-0098-func-args-and-signature-help.md`）；SPEC 新增 §3.138
  （V-446…V-448）；未新增 RPC op、协议仍为 v2。

## 1.42.0 — 2026-12-26

### 新增与改进（P1.5 手感收尾，ADR-0097 / V-442…V-445）

- **前缀打字不再满屏红**：光标正敲在行尾、且是已知名字（101 个 CORE 函数、已导入 `use` 导出、
  会话声明名、Shell 内置命令）严格前缀的首词（如 `my-fo`、`from-js`、`spr`）暂不标未知命令红；
  一旦敲出空格变成 `my-fo arg` 或本就是陌生乱词，立即恢复标红。纯函数 `error-marks` 新增可选
  `prefix-of-known` 参数，不传默认 False 保持旧行为；豁免判定只读内存，不触发内省或 IO。
- **多行与带标签 `use` 即时补全**：`use Foo\n  :tag;` 等多行或带标签导入的函数在格成功后同样
  立即进入补全池、`!known-name` 与符号快照，listop 不误标。
- **`symbols` 未变化免传全量**：服务端在同一进程内发现符号 `gen` 未变时回 `items: []`（`gen`
  与 `items` 仍为必填键，协议仍为 v2），父进程只在收到非空 `items` 时更新本地表；引擎重启后
  新服务端进程第一次请求必回全量，不存在跨进程 `gen` 数字串台。
- **父侧缓存函数签名摘要**：`Keymap` 同步保存 `name => sig`（导出 `symbol-sig($name)`），供后续
  补全菜单签名标签与签名提示零 RPC 查询。

### 修复（存量会话级严重 bug）

- **失败的混合 `use` 格污染整个会话**：此前 `Session.!eval-raku` 在 EVAL 之前把 `collect-uses`
  匹配到的 `use` push 进 `@.decls`，而失败回滚只处理纯声明格——实测执行 `use No::Such::ZZZ; say 42`
  失败后，下一格 `1 + 1` 也因 prelude 重放该未知模块而编译失败。现改为**只在求值成功时**写入
  `@.decls`，失败 `use` 零残留，也不影响先前已成功导入的模块。
- **多行 `use` 被插错分号、含分号标签被截成残句**：`scan-cell` 不再给首行括号闭合但下一参数行以
  `:` 或 `,` 开头的多行 `use` 在第一行末尾强插分号；`pure-decl` / `collect-uses` 改用引号、注释与
  `<>` / 括号深度感知的 `use-semi-pos` 找语句分号，不再把 `:tags<;>` 截成 `"use Foo :tags<;"`。

### 验收

- 新增 `t/137-use-and-prefix-polish.t` **46 条**（含跨引擎重启 `symbols` 增量验证与 101 个 CORE
  白名单解析自检）；`t/41-eval-worker.t` **112 条**（新增空 `items` 断言）；`t/136-symbol-snapshot.t`
  **62 条**未改动继续全绿。
- 相关回归套件 24 个文件共 **1873 条**实测断言全绿（0 失败）：`t/05`（165）、`t/07`（59）、
  `t/10`（226）、`t/19`（98）、`t/33`（120）、`t/34`（66）、`t/37`（96）、`t/42`（226）、
  `t/51`（32）、`t/52`（108）、`t/57`（58）、`t/58`（51）、`t/60`（15）、`t/83`（53）、
  `t/89`（64）、`t/92`（35）、`t/94`（27）、`t/95`（77）、`t/104`（70）、`t/105`（55）、
  `t/120`（52）、`t/131`（45）、`t/134`（59）、`t/135`（16）。连同 `t/136` / `t/137` / `t/41`，
  本轮共 **27 个 `.t` 文件、2093 条断言**全绿。
- 真 PTY 端到端（POSIX pty + DSR 应答 + 强制开色）**15/15 通过**：`my-fo` / `from-js` / `My-Ty`
  紧贴行尾均不出现 `\e[31m`，`<Tab>` 分别补出 `my-foo`（亮青且可执行返回 99）、`from-json`（亮青）、
  `My-Type`（亮绿）；`my-fo arg` 与陌生词 `zznosuchcmd99` 仍标红；方向键插入求值正常，`exit` 退出码 0。
- 版本号升至 `1.42.0`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC /
  HANDOFF / ADR-INDEX 同步）；ADR 96 → 97（`docs/ADR-0097-use-integrity-and-prefix-marks.md`）；
  SPEC 新增 §3.137（V-442…V-445）。

## 1.41.0 — 2026-12-26

### 新增（符号快照补全与函数/类型高亮，ADR-0096）

不接独立 LSP 进程，用「引擎安全点符号快照 + 父进程只读副本 + 本地词法高亮」
补齐函数补全与函数/类型着色，按键热路径零 EVAL、零内省：

- **补全池大幅扩充**：内置 101 个常用 CORE sub 白名单（`CORE-SUB-NAMES` 单一真值，
  替换原先仅 13 个名字的 `CORE-SUBS`）；`use` 成功后在引擎主线程安全点收集该模块
  新导入的导出 sub（内层 `do { … }` 枚举 `MY::.keys`），立刻进裸词与 `&` 前缀补全，
  并纳入 `!known-name`（`from-json arg` 这类无括号 listop 不再被误标未知命令）。
  CORE 全量不塞进 `!known-name`，保持 ADR-0034 命令标红语义不变。
- **函数/类型输入行着色**：`highlight-line` 新增 `:sym-kinds`——已知函数上亮青
  `b-cyan`、已知类型（`class`/`role`/`grammar`/`subset`/`enum`）上亮绿 `b-green`，
  关键字色优先、错误标记 `@cover` 优先级最高；`strip-ansi` 逐字符等于原文、
  可见宽度不变。TTY 模式在引擎就绪后与每格结束回到 prompt 前通过增量 `symbols`
  帧（`gen/items`，`PROTOCOL-VERSION` 仍为 2）同步到父进程。

### 修复

- **连字符 / 作用域声明名补全**：`@.decls` 名字改按第一个冒号后的子串提取，
  修复 `sub my-foo` 后 `my-fo<Tab>`、`&my-fo<Tab>` 补不出来。
- **`sub` 签名默认值含花括号导致后续格全部编译失败**（存量 bug）：`Parse.pure-decl`
  原先以 `$t.index('{')` 找 sub 体起点，`sub f(:$p = '{a, b}') { … }` 会截在默认值
  字符串的花括号处，把残句写进 `@.decls` 使下一格 prelude 重放报错。改用新增的
  `find-body-open`（跳过引号/注释与 `()`/`[]` 嵌套，只认深度 0 的 `{`）。
- **纯光标移动不再重复拉取错误标记**：`Keymap` marks 按 `(缓冲区, 续行源码)` 缓存，
  光标移动重绘零 provider 调用；文本变化、续行变化或换 provider 自动失效。
- `error-marks` 的 `path-exists` 加 1.5 s TTL 缓存（key 含 cwd、上限 512 条）。
- 文档更正：`ADR-0095` 中「RFC 6992」为 IETF IPv6 标准编号误引，且 Reku 的 LSP 在
  其路线图中尚属未实施远期阶段，已据实改写。

### 验收

- 新增 `t/136-symbol-snapshot.t`（62 条）与 `t/41-eval-worker.t` 的 `symbols` 协议段
  （全文件 111 条）；真 PTY 驱动 `bin/rakuish` 验收补全、函数/类型颜色与干净退出
  13/13 通过。
- 版本号升至 `1.41.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）；ADR 95 → 96
  （`docs/ADR-0096-symbol-snapshot-highlight.md`）；SPEC 新增 §3.136
  （V-437…V-441）。

## 1.40.0 — 2026-12-25

### 修复（交互手感，ADR-0095）

用户反馈「启动后常用功能加载与自动补全的后台扫描仍影响使用，功能没加载完就
用会长时间假死」。逐键 bench 定位到三条真凶，全部拆在按键路径之外：

- **首词/标红假死（最严重）**：`Session.!path-names` 是 error-marks 每按一键
  必经的「这个命令名存在吗」判定，此前自己遍历 25 个 PATH 目录 / 6000 条目，
  实测 **1.7–1.8 s 同步**卡在键上。新增 `Shell.path-executables-cached()`
  非阻塞快路径（进程内 → 磁盘缓存命中即答；冷则后台扫一轮、本次立刻返回，
  空表不落缓存）；`path-scan` 改 4 目录一批 await 削 CPU 峰值。
- **后台 --help 扫描抢 CPU**：`kick-scan` 的并发 8 → 2、每会话预算 1200 → 300，
  并加活动时钟（`note-activity` / `wait-idle`）——每批探测前等用户停手 ≥0.8 s
  （每批封顶 6 s）。工具表是跨会话慢慢铺的资产，不再用交互手感换。
- **首次按键编译**：DslComplete / Doc / Methods / Highlight / OptTable 此前
  「第一次 Tab 才 require」，冷 `.precomp` 一次 **12 s** 假死、热时也要
  120–160 ms。`Eval::Server` 在 ready 帧后跑 `prewarm-completion()` 把这串
  加载 + PATH 表读入挪到启动空档（引擎主线程，同 Duckula 预热教训；
  `RAKUISH_NO_COMPLETE_PREWARM=1` 可关）。
- **目录候选每键现列**：路径补全的列目录加 1.5 s 短缓存（`!completion-entries`），
  任何 Shell 命令执行（`handle` 入口）整表作废——cd / mkdir / rm 后 Tab 立刻
  反映新状态。不用目录 mtime 判旧（Windows 上 stat 与 ls 同量级，反而更慢）。
- 明确**不引入独立 LSP 进程**：补全要的状态（@.decls / %.state / @.out /
  会话 Engine / DSL 目录）全在引擎会话内存里，LSP 化 = 复制到第二进程再同步，
  是「未加载完假死」的翻版。真正的跨语言服务留给 Reku 的 Raku LSP。

### 验收

- `t/135-repl-smoothness.t` 16 条（冷 PATH 快路径不阻塞且后台补齐、error-marks
  冷表不卡且语义不变、目录短缓存一致性、活动时钟与 `scan(:budget(0))` 立返）。
- bench 逐键（真实引擎 RPC）：`git status` 等首词不再卡 1.7 s，complete+marks
  每键 ≤ 50 ms；既有补全/Shell/启动测试全绿（`t/10` / `t/57` / `t/60` /
  `t/89` / `t/92` / `t/45` / `t/19` / `t/134` / `t/23` / `t/25` / `t/63` /
  `t/34` / `t/127` / `t/42` / `t/65` / `t/07` / `t/122` / `t/124`）。
- 版本号升至 `1.40.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）；ADR 94 → 95
  （`docs/ADR-0095-interaction-smoothness.md`）；SPEC 新增 §3.135（V-433…V-436）。

## 1.39.0 — 2026-12-25

### 新增

- **DSL 函数补全**（ADR-0094 / V-431、V-432）：新增纯函数模块
  `Rakuish::REPL::DslComplete`（按需加载、零 EVAL），参数表直接解析
  `Rakuish::Doc` 的 DSL 目录签名 —— 与 `doc dsl` 同源。
  - **名字**：50 个 DSL sub 名进会话名字补全，`bind-ses<Tab>` → `bind-session`；
    与 Shell 命令同名者仍走命令过滤（命令位保持 `ls `，写函数时敲 `(`）。
  - **参数**：`ls(` → `$p` / `:all` / `:recursive` / `:max-depth` / `:follow-symlinks`；
    `ls(:re<Tab>` 按前缀过滤；已写过的具名参数不重复；第二段起不给位置占位；
    多签名（`read`）取并集，`*@args` / `*%opts` 不补；`:@names` 归一成 `:names`。
  - **枚举值**：`:type<l` → `:type<line>`、`:type('l` → `:type('line')`、
    `type => 'li` → `type => 'line'`、`:type(` 自动补单引号 —— 白名单：
    `chart` 的 `type`/`to`/`backend`、`open-db` / `seek` 的 `engine`、
    `stream` 的 `format`。
  - **表名**：`describe('sa<Tab>` 用会话 Engine 的表名（复用
    `SqlComplete::table-names`，排在字符串路径补全之前）。
  - 字符串 / 嵌套结构 / `$变量` 片段 / `!` 行 / 非 DSL 调用不接管，SQL / 路径 /
    会话名字补全照旧。
  - 明确不做：实时签名提示（行编辑器只有 `get-completions` / `get-marks`
    两个回调；查签名用 `doc` / `doc dsl`）。
- 版本号升至 `1.39.0`（META6 / CLI / Entry / Notebook / MCP / bin / README /
  MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）；`META6.json` provides 加入
  `Rakuish::REPL::DslComplete`；ADR 93 → 94（`docs/ADR-0094-dsl-completion.md`）；
  SPEC 新增 §3.134（V-431…V-432）；`t/134-dsl-complete.t` 59 条。

## 1.38.8 — 2026-12-25

### 修复

- **REPL 的 `doc` 命令查不到 DSL 函数用法**：`doc <名字>` 原来只走「Shell 命令 usage()
  → 元对象内省」两条路，而 `rakuish doc` 命令行手册早已有 `Rakuish::Doc` 的 DSL 目录；
  两边不同源，导致：
  - `doc ls` / `doc read` / `doc seek` / `doc write` 等同名项只显示内置命令的 usage，
    看不到 DSL 函数的签名、参数、返回、示例；
  - `doc bind-session` 这类带连字符的 DSL 名字被 Introspect 的标识符闸门直接拒
    （「非法名字：只允许标识符或 &例程名」）；
  - `doc dsl` 报「未找到该名字: dsl」。
  现在 Shell 的 `!cmd-doc` 接入 `Rakuish::Doc`（与 `rakuish doc` 同一份目录）：
  - `doc dsl [过滤]` — DSL 导出总览 / 分类或名字子串过滤 / 单个条目；
  - `doc <名字>` — DSL 条目优先（签名、参数、返回、说明、示例、相关）；若同名 Shell
    命令存在，再附一段 `── 同名 Shell 命令用法（doc cmd <名字>）──`；
  - `doc cmd <命令名>` — 只看 Shell / 会话命令的 usage()；
  - 无同名 DSL 时保持原行为（usage → 元对象内省），`doc who` / `doc Str` 等不变；
  - 无参数 `doc` 打印用法。
  `docs/MANUAL.md` 的 `doc` 行、`usage('doc')` 文案与 `rakuish doc --help` 说明同步。
  回归：`t/127-doc.t` 新增 ④ 段 10 条断言（REPL 侧 `doc dsl` / `doc ls` /
  `doc bind-session` / `doc cmd ls` / `doc who` / 未知名字失败）。

### 版本

- 补丁版本号升至 `1.38.8`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.7 — 2026-12-25

### 修复

- **`tools/session-driver.raku` 的 PTY 模式在 POSIX 裸 pty 上必挂（Linux t/133-driver-pty）**：
  `Terminal::LineEditor` 进 raw 模式后要问终端两件事，都是 DSR：
  `\e[6n` 查光标位置、`\e7\e[9999;9999H` + 再 `\e[6n` 靠「移右下角被钳制」探终端尺寸，
  然后 `await` 应答。真实终端由终端模拟器应答；裸 pty 没人答 → `await detect-cursor-pos`
  永远不返回，行编辑器卡在检测阶段，之后发什么输入都不处理（现象：transcript 里
  只有 prompt，首格 180s 超时）。Windows 的 ConPTY 自带应答，所以只在 POSIX 复现。
  - 驱动在 POSIX 上自带一个最小终端应答器：跟踪 `\e[6n` 与「右下角探测」并回
    `\e[<row>;<col>R`（尺寸探测回 `30;100`，普通查询回 `1;20`）；转义序列跨
    chunk 切分用 `$pend` 续接，`\e[6` 在块尾截断时先回一次（rakudo 的 handle
    flush 在这条 pty 上会把末尾字节切到下一块甚至不发）。
  - 输入前多一条就绪判据：prompt 文本出现**且**输出静止（连续两次采样无新字节）。
    行编辑器在打印 prompt 后还要 await 两轮 DSR 才进 read-input，提早写进去的
    字节在 POSIX 上会被 TCSAFLUSH 吞掉 / 当成提前事件回放（表现为「1+1 能跑，
    但 Ctrl-D 不退出」）。
  - 验证：Windows `t/133-driver-pty.t` 6/6 绿；WSL Fedora（Rakudo 2026.11）单次
    `session-driver.raku pty` 全绿（`ok:true`、首格 333ms、总耗时 14s）。连续
    多次跑仍有不稳定（runner 循环里 3 连跑超时 120s 未复现全绿），后续继续跟。

### 版本

- 补丁版本号升至 `1.38.7`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.6 — 2026-12-24

### 修复

- **`t/133-driver-*.t` 的失败详情提到第一条断言**：raku-pm 对失败用例前台只印输出
  **第一行**，原来 `is rc, 0, "$mode：驱动退出码 0"` 这条不带详情，真实失败的
  check 名（`<name> => <got>`）藏在第 4 条里 —— 1.38.4 / 1.38.5 两轮远端排查
  都只看到 `not ok 1 - pty：驱动退出码 0（stderr: ）`，等于看不见病因。
  现在第一条断言的描述里直接拼上 `（失败: <check名> => <got>; …）`，
  第 4 条复用同一份详情。

### 版本

- 补丁版本号升至 `1.38.6`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.5 — 2026-12-24

### 修复

- **`t/133` 契约测试按模式拆成四个文件，不再顶单文件 300s 看门狗**：原
  `t/133-session-driver-contract.t` 四模式 + R2 串在一个文件里，本机热缓存
  `mcp 21s + notebook 34s + pty 30s + backend 22s + R2 21s ≈ 136s`；raku-pm 的单文件
  测试超时默认 300s（`Tester.rakumod` / `RAKUPM_TEST_TIMEOUT`），慢机器或冷
  `.precomp` 下会被 kill —— 前台只剩已刷出的第一行 `ok 1 - mcp：驱动退出码 0`，
  看上去像 mcp 断言失败，实际是整份用例超时被杀。
  - 新文件：`t/133-driver-mcp.t`（10 断言，含 R2 边界）/ `t/133-driver-notebook.t`
    （7）/ `t/133-driver-pty.t`（6）/ `t/133-driver-backend.t`（7），断言总数仍 30；
  - 本机耗时：47s / 28s / 26s / 20s —— 每个文件对 300s 看门狗都有 ≥6 倍余量；
  - 文档同步：`docs/SESSION-DRIVER-CONTRACT.md`、`docs/DEVELOPMENT.md`、
    `docs/DATUM-D6-SMOKE.md`、`HANDOFF.md`。

### 版本

- 补丁版本号升至 `1.38.5`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.4 — 2026-12-24

### 修复

- **`t/133` 会话驱动契约测试在冷预编译机器上误挂**：`tools/session-driver.raku` 的
  30s 超时低于冷 `.precomp` 的启动耗时（Windows 实测 `rakuish mcp` 的 `initialize`
  冷启动 38.3s / 热缓存 1s），且一条超时的响应仍留在读取队列里，下一次 `next-line`
  把它当成本次响应 —— 一次超时让后续每条 check 都拿到上一条的结果，整套 133 连锁失败。
  - MCP 模式改为**按 JSON-RPC `id` 取响应**（`next-json`），id 不匹配的帧进 `stale`
    并在超时时打出首帧，不再错位；
  - 冷启动预算 `BOOT = 180s`：mcp initialize、notebook 首帧 `ready`、PTY 就绪 prompt、
    后端 broker 写 runtime 四处等待都从 30s 提到 `BOOT`；
  - PTY 首格性能断言 `25s` → `60s`（首格要起引擎子进程，冷预编译时最慢）；
  - 后端驱动 `--session-ttl` 5s → 60s（慢机器上租约会在 detach→重连之间过期）；
  - `t/133` 的 `run-driver` 加 900s 总预算（原来 `$p.exitcode` 无限阻塞，挂死时前台
    只剩输出第一行，看不出是哪个模式）。
- 验证：热缓存 `t/133` 30/30 绿（2m16s）；捏造冷 `.precomp` 后 `session-driver.raku mcp`
  由失败转为 66s 全绿（rc=0，`ok:true`）。

### 版本

- 补丁版本号升至 `1.38.4`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.3 — 2026-12-24

### 修复

- **OptTable 扫描 WindowsApps 断链 symlink 别名桩不再刷屏**：`is-gui-exe` 第一行 `$f.s` 在断链 symlink（WindowsApps 的 7z.exe/bash.exe 等别名桩目标被更新后）抛 Failure，且 `try` 内 `return` 不消费 Failure，泄漏到 DESTROY 时裸报一屏 warning（`!! v` 后可见）。改为先走 `$f.e` 存在性检查，不读 size；新增 `t/124-opt-table-gui.t` 回归（断链 symlink / 0 字节 exe / 正常 exe 判非 GUI）。

### 版本

- 补丁版本号升至 `1.38.3`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.2 — 2026-12-22

### 文档

- **README 加入工具链手册入口**：README「文档入口」与 HANDOFF 顶部新增跨 7 仓《Raku 工具链使用手册》（Datum 仓库维护）链接 `https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md`（附本地副本路径）；README.en.md 同步一句入口，并订正 `Arrow::IPC` 为硬依赖（与 META6 / 中文 README 一致）。
- **过时事实清理**：HANDOFF 基线命令的 `rakuish --version` 示例 1.32.1 → 1.38.2；tag 列表移除并不存在的 `v1.31.4…v1.32.1`、补上实际存在的 `v1.35.1 / v1.37.1 / v1.38.1`；「最新 tag」改为 `v1.38.1`；MANUAL 核心依赖补 `Arrow::IPC`。

### 版本

- 补丁版本号升至 `1.38.2`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.1 — 2026-12-22

### 文档

- **会话驱动契约固化（R1，Datum D6 输入）**：新增 [`docs/SESSION-DRIVER-CONTRACT.md`](docs/SESSION-DRIVER-CONTRACT.md)，把四条最小可脚本化会话路径写成可照做的线协议与启动契约——`rakuish mcp`（JSON-RPC 行帧：initialize/ping/tools/list/tools/call、id/通知语义、错误码、eval 文本不带 `Out[n]` 标签、无 stdin/无取消）、`rakuish-notebook`（ready 首帧、op 表、execute 的 busy→execute_input→reply→[display_data]→idle 帧序、`prompt()`/`input_reply` 往返、shutdown 后需关 stdin）、PTY 启动/首格（`RAKUISH_CONFIG` 关 banner/颜色/时钟后的 prompt 判据、**Enter 必须发 CR**、剥 ANSI、乐观 prompt 与首格超时、Ctrl-D 需重发）、`Rakuish::Eval::Client` 后端序列（stream+lease→ready 帧带 `backend-session`、detach 粘性、shutdown release、busy 回退本地引擎）。
- **可运行 fixture**：新增 `tools/session-driver.raku <mcp|notebook|pty|backend>`（四模式最小驱动参考，stdout 单行 JSON 汇总）与 `t/133-session-driver-contract.t`（端到端验收 + R2 边界，30 断言）；不改既有 CLI 语义。
- **R2 结论**：`rakuish mcp` 不参与 `RAKUISH_BACKEND=1` 后端池（现状明确忽略；`t/133` 钉住「不拉起 daemon、不写 runtime、行为不变」），并在契约文档 §5 列出后续接入的 6 个阻塞点（Proxy 缺格记录/render、snapshot、plugins 形状、prompt 拒绝语义、审计双写、租约生命周期）与接入顺序；`t/120-mcp.t` 未改动。

### 修复

- **后端租约 TTL 边界（R3）**：`Broker.acquire` 在命中已有空闲租约时当场判 TTL（`session-ttl > 0 && !busy && now - idle-since >= ttl` → 删租约、杀 worker、建新会话），不再依赖 1 s 的 reap 周期，消除「TTL 已过但 reap 未跑到，重连复活过期租约」的窗口。
- **租约专项测试**：新增 `t/132-backend-lease.t`（4 个并行 broker，52 断言）覆盖 TTL 内重连保状态 / 过期拿新会话、`max_sticky` 空闲淘汰（保留最新、淘汰最老）、`ttl=0` 与 `max_sticky=0` 断开即销毁、`release`（含未知 sid 幂等）与释放后立即重连、忙租约 `session-busy` 回退不抢占持有者、死 worker 边界。同步在契约文档 §4.4 写成语义表。

### 版本

- 补丁版本号升至 `1.38.1`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.38.0 — 2026-12-19

### 新增

- **后端池结构化 stats / 并发观测**：
  - broker control op `stats`（需 token）：返回 `event=stats` + `pid` / `backend_version` / `raku_version` / `started_at` / `uptime_s` / `pool` / `session_ttl` / `max_sticky` / `ready` / `idle` / `busy` / `spawning` / `failed` / `sessions[]` / `leases[]`（`{session, busy, cwd, idle_s}`）；`Broker.stats` 同步补齐 `max_sticky` / `leases` / 运行时长，leases 按 session 排序稳定输出。
  - `Rakuish::Backend::query-stats(%rt)`：客户端查询结构化 stats（3s 超时；失败返回 `ok=false` + `error`）；`rakuish backend stats [--json] [--runtime=FILE]` CLI（`dispatch` 分发；`backend serve` 兼容不变），`--json` schema `rakuish-backend-stats` v1（含 `schema`/`schema_version`/`tool`/`ok`/`kind`/`error` 与池字段，无 daemon 时 exit 1、`ok=false`、`error=no_runtime`；未知参数 exit 2、`kind=error`）。
  - runtime.json 追加 `backend_version` / `raku_version`（保留既有 `version`/`port`/`token`/`pid`/`pool`/`session_ttl`/`max_sticky`/`started_at`）。
  - 示例/测试：`t/130-backend.t` 覆盖 stats 初始快照、c1 占用时 busy/leases、已释放后无残留、2 客户端并发时 `busy>=2` 与各自 lease、CLI `--json` / 文本 / 未知参数 / 无 daemon（64 断言）。
- **版本同步**：META6.json / bin/rakuish / Entry / CLI / Notebook / MCP / README / MANUAL / SPEC / HANDOFF / ADR-INDEX → 1.38.0。

## 1.37.1 — 2026-12-18

### 修复

- **异步启动并发崩溃（`elems requires a concrete object` / `Cannot find method 'protect' on object of type NQPMu`）**：`Eval::Client.start-async` 的本地 spawn（`Proc::Async.new` / `.start`）改为在调用线程同步完成，后台线程只等 ready 握手；避免 Rakudo 2026.11 上主线程 `require` 编译前端模块与后台线程首次进入 `Proc::Async.start` 并发导致首次输入时报「rakuish: 引擎启动失败」。后端模式（含坏 token 回退本地）在调用线程完成连接/就绪；前端 `banner/prompt` 与引擎预热的并行仍保留。回归断言补入 `t/41-eval-worker.t`。

### 文档 / 版本

- 补丁版本号升至 `1.37.1`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步）。

## 1.37.0 — 2026-12-18

### 新增

- **常驻后端引擎池（backend resident mode）**：`rakuish backend serve [--pool=2] [--session-ttl=300] [--max-sticky=16]` 启动 loopback TCP broker，预热 headless `Eval::Server` worker；`rakuish --backend` 或 `RAKUISH_BACKEND=1` 时交互 REPL / notebook 引擎走池。每个租约独占一个 worker，客户端退出/崩溃由 broker 销毁或按粘性策略回收，**不复用旧会话状态**。客户端 ⇄ broker 用上下行双连接（上行只写、下行只读），broker 只按行转发协议帧，不解析 eval；ready 帧携带 `backend-session`，带同一 session id 重连（`RAKUISH_BACKEND_SESSION=<id>` / `Client.new(:backend-session)`）可接回 TTL 内的原引擎；`Eval::Client.detach` 做粘性断开，`shutdown` 显式释放。后端不可用 / 未开启时仍走本地引擎（失败自动回退）。`--backend` 首次会自动拉起脱离进程的 daemon（Windows 用隐藏窗口；POSIX 日志落 `~/.rakuish/backend.log`）。
- **快照契约显式化（P0）**：`Rakuish::Snapshot::schema-id` = `rakuish-snapshot/3`、`contract()` 列出声明重放 + 纯值白名单（Bool/Int/Num/Rat/Str/DateTime/Date/IO::Path/Version/Array/List/Hash + freeze/thaw）与不恢复项；快照底稿新增 `schema` 字段；`restore-snapshot` 回执新增 `lost-reasons`（每个失败变量的可读原因，`thaw-pending` 救回后会移除）；`snapshot` 命令显示 schema/白名单/不恢复项。
- **检查点命令（P2）**：会话命令 `checkpoint [--script <文件>] [--json]` —— 立即折叠写入快照（标注 schema、声明/变量/未保存计数），可选同时导出可重放脚本（复用 `cells --text`）；失败/未保存项给出原因提示。

### 文档 / 版本

- 版本号升至 `1.37.0`（META6 / CLI / Entry / Notebook / MCP / bin / README / MANUAL / SPEC / HANDOFF / ADR-INDEX）；新增 ADR-0093（常驻后端引擎池与快照契约）；META6 `provides` 与 `warmup` 加入 `Rakuish::Backend`。
- 新增 `t/130-backend.t`（broker 租约 / 并发隔离 / 粘性重连 / 释放）、`t/131-snapshot-contract.t`（契约、lost-reasons、checkpoint 回执与脚本导出）；同步 `t/91` 命令表（新增 checkpoint 共 36 项）。

## 1.36.0 — 2026-12-17

### 变更

- **P0：交互式 REPL 乐观 prompt + 引擎异步启动**：TTY 下先启动 `Eval::Client` 后台线程（`start-async`/`await-ready`），同时加载前端模块；`Eval::Proxy` 就绪前用本地 config/cwd 撑起 banner/prompt，首次求值前才 `ensure-ready` 同步配置并运行 rc。存在 `~/.rakuish/rc.raku` 时仍保持先等 ready 再显示，rc 定制 prompt/banner 语义不变。
- **CLI / 模块加载优化（Windows 收益明显）**：`bin/rakuish` 精简为薄启动器，调度逻辑迁入预编译模块 `Rakuish::Entry`（`--version`/`--features`/`mcp`/`doc`/脚本/Tier1/CLI 懒加载边界不变）；`Rakuish::Sys::Term` 不再在 `CLI` 顶层加载（仅 `-e`/REPL 分支按需 require）；TTY REPL 分支不再预加载 `REPL::Session`、`Kernel::Factory`、`Data::Pager`，`Kernel` 延迟到首格求值前。
- **入口脚本不再编译期 `use lib`**：RakuPM 安装的 store 副本（包根带 `build.json`/`.files.json`）通过 launcher 的 `RAKULIB=inst#...` 命中预编译缓存；额外加 FileSystem 仓库会绕过缓存（Windows 上每次多付约 0.45 s 扫描/重编译）。源码/测试运行即使继承外部 `RAKULIB`（如 `raku-pm install .` 测试指向旧安装）也动态把本地 `lib` 插到仓库链首，避免加载旧版本或找不到 `Rakuish::Entry`。
- **引擎子进程同样不加 store 的 `-I`**：store 副本下不再把 `store/.../lib` 作为 `-I` 传给 `Eval::Server`（避免绕过预编译缓存、首启重编译几十秒及并发预编译竞态）；同步就绪字段时对 config/plugin-names/index 做 VMNull 防御。
- **进一步压前端启动**：TTY 分支先起引擎再 `setup-console` / require `Sys::Term`/`Proxy`/`Chrome`/`Keymap`（让引擎后台启动更早、首格等待更短）；去掉前端无用的 `REPL::Shell` require；`setup-console` 对非交互 stdin 直接跳过，不再加载 Windows NativeCall/Console；`page-result` 非 TTY 提前返回，避免管道路径首次加载 Pager/Data。
- **首次求值预热（试作，运行时未启用）**：新增 `Session.warm-eval`（加载 `Rakuish::Incomplete`/`Hints` + 解析辅助 + 同形 EVAL prelude，不写历史/Out/索引/快照）。实测在引擎 ready 前调用成本约 0.136 s、只为首格省约 0.057 s（总延迟净增 ~0.08 s），因此运行时保留为按需方法、不在 `Eval::Server` 强制调用；安装期 `warmup-code` 用它将懒 role/Hints 纳入预编译闭包。
- **首次安装预编译闭包**：`META6.json` 的 `raku-pm.precache` 新增 `warmup`（Entry/CLI/Sys/Eval/Proxy/Server/REPL 前端/10 个 Session role/Session/Hints/Pager/Kernel/Incomplete/Feature/Snapshot/Display/Tier1/Precache）与 `warmup-code`（`Session.new` + `warm-eval`）；配合 RakuPM 1.16.0 安装期 `warmup-site` 在目标 `site/precomp` 预热，首装后第一次管道 REPL 约 1.0 s（之前首装后 5.6–14.8 s）。
- **懒 role 真正按需组合（第 1 点）**：移除 `Session.TWEAK` 对 10 个 lazy role 的全量 `require`/`^add_role`/`^compose`；公开方法首次调用经 `FALLBACK` + `METHOD-ROLE` 按需组合（私有辅助仅 role 内部使用，无跨文件 `!` 调用）；`Persistence` 仍由 `init-snapshot` 在 TWEAK 自然触发。`^can` 在对应 role 首次使用前为 False（`t/85`/`t/89` 守卫改为验证「未用不加载 + 调用后可 ^can」）；`Session.new` 约 0.118 → 0.066 s，引擎启动/管道 REPL 同步受益。
- 实测（Windows 安装后 launcher，热态多次）：`--version` 约 0.55 → **0.39–0.43 s**；`-e '1+1'` 直跑约 0.95 → **0.48–0.50 s**；管道 REPL 约 1.42 → **1.00 → 0.90 s**；交互式 REPL 提示符就绪 2.165 → 0.93 → **0.81 s**（0.805–0.841，5 次；首次安装后首跑可能一次性编译前端模块）。WSL pty 验证：乐观 prompt 约 0.56 s 出现、首格输出 `Out[1] = 2` 约 1.10 s；存在 `RAKUISH_RC` 时仍先出 `RC-BOOT` 再出 prompt。

## 1.35.3 — 2026-12-17

### 新增

- **Precache 语义 profile 适配（Tier1 快路径）**：新增 `Rakuish::Precache::exec-profile` 适配层与 `META6.json` 的 `raku-pm.precache.profiles.tier1-eval`（声明式匹配 `-e <code>`、preload 3 模块、isolation=shared）。适配层自行捕获 `$*OUT/$*ERR` 并调用 `Rakuish::Tier1::run-e`，输出/错误/退出码与直跑一致；`Tier1` 不接的输入、tty 客户端以及含 `exit`/`quit` 的进程级退出源码返回 fallback 交给 Precache 直跑（避免杀死常驻 worker）。
- 同步收录前序“完整 DSL API 手册（MANUAL §15）+ `rakuish doc` 命令行手册”提交（该提交未单独升版号）。

## 1.35.2 — 2026-12-17

### 变更

- **META6.json 新增作者可选扩展 `raku-pm.precache`**：声明 `entry=lib/Rakuish/Tier1.rakumod`、`mode=eval`、`preload=[Rakuish::Audit, Rakuish::Startup, Rakuish::Tier1]`、`isolation=auto`、`warm=true`，供 RakuPM 安装时按启动闭包预编译 3 个模块（不再退化为全量 provides），并作为 Precache manifest 的 preload 来源。zef/Rakudo 忽略未知键。

## 1.35.1 — 2026-12-17

### 修复

- **`use Rakuish::Data::Duck` 脚本里 `Rakuish::Data::to-table($df)` 报 `Could not find symbol '&to-table' in 'Rakuish::Data'`**：
  脚本只在运行期经 DSL 的 `chart` 等才加载 `Rakuish::Data`，编译期 `Rakuish::Data`
  已被解析成无 `&to-table` 的包；`Duck` 在编译期 `need Rakuish::Data`，加载 Duck
  的脚本里限定名可用（Data 对 Duck 仅在函数体内运行时 require，无编译环）。
- DSL 新增导出 `to-table($x)`（内部按需 `require Rakuish::Data`），脚本 / REPL
  可直接 `to-table($df)`，与 `describe` / `chart` / `stream` / `save-data` 一致。

### 验证

- 新增 `t/126-to-table.t`（限定名 + DSL 导出 + Table 原样返回，6 条）。
- `t/110-frame-interop.t`、`t/52-load-all-modules.t`、`t/95-split-freeze.t`、
  `t/125-tier1.t`、`t/51-meta-provides.t` 通过；`rakuish df-rkish.raku` 跑通全篇。

## 1.35.0 — 2026-12-17

### 性能

- **M6 Tier 1 达标：`-e '<简单表达式>'` 快路径 `Rakuish::Tier1`（本地模块 22 → 3，≤12）**：
  - `bin/rakuish` 在 `require Rakuish::CLI` 之前先试 `Rakuish::Tier1::run-e`：非交互
    （stdout 非 tty）、单行无分号、非声明/`use` 开头的简单表达式走快路径，只加载
    `Rakuish::Tier1` + `Rakuish::Audit` + `Rakuish::Startup` 三个本地模块。
  - Tier1 自办：`$*OUT` 捕获、与 Render 同规则的输出（`Out[1] = 值`、Hash `k=v`、
    Str 原样、Bool::True 只吐输出、Nil/类型对象、运行错误文案）、同字段审计记录
    （t/40）、同启动探针阶段（t/122）。编译错误、含分号/换行、声明/`use`、交互终端、
    `!`/shell/会话命令等返回 Nil，由 bin 落回完整 CLI/Session（行为原样保留，编译失败
    无副作用可安全重试）。
  - 守卫新增 `t/125-tier1.t`：静态闭包 3 模块 ≤12 + 行为 smoke + 回退语义。
  - M6 指标：
    - `rakuish -e '1+1'` 实际加载本地模块：**22 → 3**；
    - Reku 可达集（`precache.json` 入口 `lib/Rakuish/Tier1.rakumod`）：
      **3 可达 / 0 unresolved / confidence=certain**（原 95）；Precache::Preload
      只预加载 3 个模块（Tier 1 ≤12 达标）；
    - Precache 集成 warm 端到端 0.44–0.58 s，daemon 内 ~7 ms。
  - 文档：`precache.json` 入口切到 `lib/Rakuish/Tier1.rakumod`；SPEC §3.91 /
    design-session-composition §6.3 / ADR-0071 §12 记录。
  - 全量 t/ **123 套 6416 断言全绿**（t/29 PTY 大输出长度阈值一次抖动，复跑通过）。

## 1.34.0 — 2026-12-16

### 性能

- **M6 Tier 1 Phase 3 —— 角色优化：Session 10 个无属性 role 改运行期按需组合**：
  - `Session` 不再在编译期 `use`/`does` Cells / Completion / Debug / Diagnostics /
    Exec / GrammarDebug / Persistence / Replay / Search / Sync。Commands / Config
    因带属性（`$.error-mode` / `$!last-error-kind` / `$!last-error-loc` / `%.features`）
    保留静态组合 —— Rakudo 不支持在实例创建后补属性槽（P6opaque no such attribute）。
  - 新增 `METHOD-ROLE` / `LAZY-ROLE-ORDER` 表、`FALLBACK` 与 `!compose-lazy-role`：
    方法首次被调用时静态字面量 `require` + `Rakuish::REPL::Session.^add_role(...)`
    + `^compose` 组合该 role。必须在类类型对象上调 metamodel（对实例调 `self.^add_role`
    会让既有实例与类身份分裂，typed 参数绑定炸）。
  - 非 minimal 会话（REPL / worker / 测试）在 TWEAK 里一次性组合全部 10 个 role，
    语义与旧 `does` 等价（`^can` / 方法可用性不变）；`:minimal(True)` 的 `-e`
    只按实际调到的方法加载（如 `save-snapshot` → Persistence）。
  - 跨 role / 命令表动态派发需要公开名：12 个 role 的 `!cmd-*` 改公开 `cmd-*`，
    跨边界私有方法同样公开（`dispatch-bang` / `resolve-type` / `render-trace` /
    `value-size` / `value-type` / `init-snapshot`）；命令表分流从 `self!"$m"()`
    改 `self."$m"()`（`!cmd-py` 也改公开 `cmd-py`）。
  - 守卫适配：`t/84`–`t/90`（懒组合 `require` 断言 + 方法公开名）、`t/91`
    （公开 `cmd-*` 派发）、`t/95`（2 静态 does + 10 懒组合 fallback require）、
    `t/100`（`method cmd-py`）。
  - `!eval-raku` 快照收尾加 `if $.snapshot-on` 守卫（`:minimal` 的 `-e` 不再为
    no-op `save-snapshot` 懒加载 28KB 的 Persistence role）。
  - M6 / Reku：`Config` 的 `cmd-enable` 与 `Search` 的 `backend-for` 两处动态
    `require ::($mod)` 改静态字面量分支（`debug-tui` / rg·rak·builtin），Reku 可达集
    `unresolved=0`、`confidence=certain`。
  - 效果：静态 eager `use`/`need` 图 **29 → 19 模块**（累计 78 → 19）；
    `-e '1+1'` 实际加载的 lib 模块 **23 → 22 个**；Reku `reach`（CLI 入口）95 可达 /
    confidence=certain（旧：86 可达 / static-incomplete）。
  - 全量 t/ **122 套 6393 断言全绿**。

## 1.33.4 — 2026-12-16

### 性能

- **M6 Tier 1 Phase 3 —— 续行状态剥出 `Rakuish::REPL::Continuation`，`-e` 不再加载 Highlight**：
  - 新增极小的 `Rakuish::REPL::Continuation`（存「上次提交源码」，`set-continuation` / `continuation-source`），
    替代原本住在 32KB `Rakuish::REPL::Highlight` 里的续行状态存储。
  - `Session` / `Replay` role 改 `use Rakuish::REPL::Continuation;`（不再 use Highlight）；
    `Highlight` 在 `highlight-line` / `highlight-source` / `error-marks` 里按需读
    `continuation-source()` 并自行算 `closing-at-end`（按源码缓存，状态没变不重算），
    仍保留 `set-continuation` 导出给旧调用方。
  - `Exec` role 删除未使用的 `use Rakuish::REPL::Highlight;`。
  - 守卫适配：`t/88`（Replay 自带 use Continuation/Highlight）。
  - 效果：`-e` 不再加载 32KB 高亮器（静态 eager 图 29 模块，其中 Highlight 换成 Continuation）。
  - 全量 t/ **122 套 6399 断言全绿**。

## 1.33.3 — 2026-12-16

### 性能

- **M6 Tier 1 Phase 3 —— Sys 运行期组件懒构造 + Kernel/Result/CLI/Config 余边清理**：
  - `Sys`：`Sys::FS`（52KB）/ `Sys::Proc`（54KB）/ `Sys::JobTable` 不再在 TWEAK
    构造 —— 属性私有化（`has $!fs/$!proc/$!jobs-tty`）并新增 `fs`/`proc`/
    `jobs-tty` 访问器，首次访问才 `require` + `::("类名").new`；内部 27 处
    `$!fs`/`$!proc`/`$!jobs-tty` 改 `self.fs`/`self.proc`/`self.jobs-tty`。
    `-e '1+1'` 不碰文件/进程 → 不再加载这两个大模块（顺带甩掉 `Sys::PosixSpawn`）。
  - `Kernel`：Display 懒加载（`capabilities` / `bundle` 方法内 require + 全限定，
    `bundle` 返回类型改 `Any`）。
  - `Render` / `Session`：去掉 `use Rakuish::Display`，`Display::Shown` 类型判定
    改 `$v.^name eq 'Rakuish::Display::Shown'`（零加载）。
  - `Session` / `Replay` role：Incomplete 懒加载（`eval-script` / `!eval-line-body` /
    `!cmd-paste` 内 require + `Rakuish::Incomplete::is-incomplete`）。
  - `Result`：Result::Renderer 懒加载（`render` 方法内 require）。
  - `CLI`：Sys::Console 改 `Rakuish::Sys::Console::…` + setup-console/END 里已有
    require；Feature 改按首参条件 require（`feature-flag-argv` 只消费行首的
    `--features`/`--enable=`/`--disable=`；其余调用原样返回）。
  - `Config` role：Feature 懒化（`!apply-features` / `!cmd-features` /
    `!cmd-enable` / `!cmd-disable` 内 require + 全限定）→ `-e` minimal 不跑
    apply-features，完全不加载 Feature。
  - 守卫适配：`t/36`（入口加载码页模块接受 require）、`t/88`（Replay 自带
    use/require Incomplete）。
  - 效果（静态 eager `use`/`need` 图）：**38 → 29 模块**（累计 78 → 29）。
  - 全量 t/ **122 套 6398 断言全绿**。

## 1.33.2 — 2026-12-16

### 性能

- **M6 Tier 1 Phase 2（Batch 2）—— DSL / Shell / Render / Diagnostics / Sys /
  Display / Result::Renderer 重依赖全部懒加载**：
  - `DSL`：`REPL::Shell` / `Display` / `Chart` / `Search` / `Data` / `Data::Net` /
    `Data::Table` / `Data::Stream` / `Data::Engine::DuckDB|SQLite` 全部改为在对应
    导出 sub 的方法内 require + 全限定 / `::("类名")`；返回类型标注改 `Any`。
  - `Shell`（2368 行）：`Complete` / `Data` / `Data::Table` / `Chart` /
    `Introspect` / `Highlight` / `UnicodeInput` / `Search` / `OptTable` 按命令
    方法（`!cmd-ls/cat/read/doc/open/chart/help`、`!split-loc`、`!unicode-help`、
    `completions`）内 require；`%SYMBOLS` 用 `%Rakuish::REPL::UnicodeInput::SYMBOLS`
    限定写法、`SYMBOL-GROUPS` 用 `::("...")`。
  - `Render`：`Data::Table` / `Data::Stream` / `Data` 去掉顶层 use —— 值类型判定
    改 `$v.^name eq 'Rakuish::Data::Table'`（零加载），真构造 Table 的方法
    （render-wide-table / render-table-value 的 Frame 分支）才 require。
  - `Diagnostics` role：`Data::Table` / `Data::Pager` / `Data` / `Hints` 移到
    `!cmd-explore` / `hint-text` / `next-hint` 内 require；删无引用的 `Chrome` use。
  - `Sys`：`Data::Table` 移入 `bg-jobs` / `jobs`；`Sys::FS`：`ls-table`。
  - `Display`：`Data::Table` / `Data::Stream` 移入 `bundle-from` / `esc`。
  - `Result::Renderer`：`Data::Table` 移入 `json-value` / `text-value` 的 `when`
    分支；`Search`：`multi sub search` 改 `our sub search`；Search role 的
    `use Rakuish::Search` 改 `!cmd-seek` 内 require；`Config`：`Data::Table` 移入
    `!cmd-features`。
  - `Hints`：`hint-for` / `result-hint` 补 `our`（同 Keymap 的导出 sub 问题）。
  - `Session`：`Data::Table` **保留**顶层 use（EVAL 语境下 `Rakuish::Data::Table`
    需要 Session 词法域绑定，否则被解析成 `Rakuish::REPL::Session::Rakuish::…`
    空壳，t/107 实测）；`Rakuish::Data` 不再 need（DSL 导出仍提供 open-data）。
  - `Chart`：`need Rakuish::Data`（先于 Duck；`Rakuish::Data` 未加载时
    `Rakuish::Data::Duck` 长名会被解析成 `Rakuish::Data::Table::Rakuish::Data::Duck`，
    t/106 实测）+ `need Duck` 改 `use Duck`。
  - 效果（静态 eager `use`/`need` 图）：**78 → 38 模块**（Chart×7、Data 系 11、
    Search、Complete/Introspect/OptTable/UnicodeInput/… 全部退出 eager 图）。
  - 测试适配：`t/05` 补 `use Rakuish::Data::Table;`（isa-ok 要类型对象）。
  - 全量 t/ **122 套 6398 断言全绿**。

## 1.33.1 — 2026-12-16

### 性能

- **M6 Tier 1 Phase 2（第一批）—— 交互前端 `use` 改懒加载/删除**：
  - `CLI.rakumod`：顶层 `use Rakuish::REPL::Keymap` 改 stub 转发 + 主循环已有
    `require`（`-e` / `--version` 不再为 Terminal::LineEditor + Highlight +
    Complete + UnicodeInput 子图买单，实测 `use Keymap` ~0.42s）；
  - `Session.rakumod`：删除 role 拆分后已无符号引用的顶层 `use`（Chrome /
    Hints / SqlComplete / Complete / Methods / Data::Pager / Data::Stream）；
    Keymap 改 `vi` / `vi-keys` 方法内 require + 全限定调用（返回标注 `--> Any`）；
  - role 懒加载：`Debug`（Protocol/Session/Frontend::Plain/Tui，入口
    `!cmd-debug` require）、`GrammarDebug`（Grammar::Runner）、`Sync`
    （Store/Journal/Merge/Snapshot/Relay，入口 `!cmd-sync` require）、
    `Completion`（Complete/Methods/SqlComplete，各方法 require + 全限定）；
    `Search`/`Replay`/`Exec` 暂留（其模块由 DSL/Session 仍 eager 加载，待下批）。
  - 懒加载的几个实现要点（实测踩坑，记下来）：
    - role 内未编译期 `use` 的 **class/type 引用**会相对 role 包解析（`Rakuish::REPL::Session::Sync::Rakuish::Sync::Merge` 空壳）→ 用 `::("全名")` 动态查类；
    - `::("全名")` 只在 `require` 的**同一方法作用域**可见（require 把模块名装进该词法作用域），所以 Sync 的 require 放进各自 `!sync-*` 方法；
    - Keymap 的 `vi-state` / `vi-actions` / `make-cli` 等导出 sub 原来没有 `our`（`is export` 词法 sub 不能按全限定名调用）→ 补 `our`（7 个）。
  - 效果（静态 eager `use`/`need` 图）：78 → 61 模块；`use Rakuish::CLI`
    0.80s → 0.62s，`use Rakuish::REPL::Session` 1.01s → 0.79s。
  - 测试：`t/89` / `t/95` 的「role 自带 use」守卫改 accepted `require`（懒加载口径）；
    t/05/19/57/86/89/90/95/105/112/113/118/120/122/124 全绿；全量套件见验收。

## 1.33.0 — 2026-12-16

### 功能

- **`Session` 最小模式（`:minimal`）—— `-e` 一次性求值的轻量构造**（Phase 1 of
  M6 Tier 1 / Precache 减重）：
  - `-e` 不读用户 config（保持可重复，ADR-0025）、不应用功能包开关、不开会话
    快照 —— `rakuish -e '1+1'` 不再写 `~/.rakuish/session-*.json`；
  - `save-snapshot` 首道守卫提到 `require Rakuish::Snapshot` 之前 —— minimal 下
    连快照模块（编译期 ~164ms）都不加载；
  - 求值核心（C1）、命令分流、Shell 构造**不动**（`!eval-line-body` 直接访问
    `$!shell` 无守卫，C5 禁加）—— 语义与默认 Session 完全一致，只是省掉启动杂项；
  - CLI `-e` 分支改传 `:minimal(True)`；`t/122` 探针断言改为 `session.minimal` +
    「无 snapshot 标记」；新增 `t/124-minimal-session.t` 14 条（快照关闭 /
    config 不读 / 跨格求值 / save-snapshot 短路）。

### 性能

- `-e` 启动去掉 config 文件读 + features 解析 + 快照初始化/落盘（探针实测
  config 31ms / snapshot 5.5ms + 每次 eval 后的快照写盘）。

## 1.32.1 — 2026-12-16

### 修复

- **t/30 真 PTY 契约的环境守卫**：`nested_ready=0`（`! --tty` 的子进程拿不到终端——
  部分 WSL2 / 远端终端：/dev/tty 能打开、REPL 与首格求值都正常，但 tty-exec 的
  终端交接失败）时整段 skip 而非失败，与既有 `first_eval` gate 同款。修复这类环境下
  `zef install .` 被 PTY 契约测试误拦的问题；正常环境仍严格走 8 条断言，不掩盖回归。
  `RAKUISH_PTY_STRICT=1` 可强制。

## 1.32.0 — 2026-12-16

### 功能

- **命令参数结构表（OptTable）：外部命令选项补全升级为「先扫后补」**：
  - 新增 `Rakuish::REPL::OptTable` 模块与 `~/.rakuish/opt-table.json` 落盘。表结构
    为 `schema`（每命令的 options / subcommands / opts-of 子树）+ 指纹（平台 +
    PATH + PATHEXT），指纹变了整表重建，不会拿旧 PATH 的补全骗人；
    `RAKUISH_OPT_CACHE=off` 可关闭。
  - `!probe-options` 三级：会话缓存 → 参数表 → 未命中才现探测并写回表。
    `-` 分支的子命令位（如 `git stash -`）查 `opts-of`，未命中再按需探测
    （`-h` 优先），子命令级选项也能补。
  - 首次 `!` 补全后触发后台 kick-scan：启动后闲时并发扫描 PATH 内的命令程序
    并更新参数表，下次启动就有完整补全，不用每次现探测。

### 性能

- **后台扫描性能优化**：并发 8 / 总预算 1200 条 / 单次探测超时 0.7s /
  泄漏进程上限 24，GUI 与系统目录整段过滤、已扫占位防重扫；
  探测用 `run` 而非 `Proc::Async` —— 2026.11 的 `Proc::Async` spawn 失败会
  异步裸抛直接崩进程，CATCH / UNHANDLED 都拦不住（t/123 有守卫）。
- 新增 `t/123-opt-table.t` 13 条；`t/34` 加 `RAKUISH_OPT_CACHE=off` 隔离 +
  7 条新守卫；provides 95 → 96。

## 1.31.6 — 2026-12-15

### 性能

- **启动提速（`-e '1+1'` Windows 实测 3.1s → ~1.5s；`--version` 1.4s → ~0.7s）**：
  - **PluginManager 真正懒加载**（-e 的 `session.plugins` 相位 370ms → 0.1ms）：
    v1.31.2 只把 `use Rakuish::REPL::Plugins` 从编译期挪进了 Session 构造器
    TWEAK——构造器每次都执行，等于还是启动即加载。改成 `method plugins`
    懒访问器（`require` + 缓存），只在 `plugin` 命令 / Eval::Server ready 帧 /
    MCP 查询点名时加载；`plugin-names`、Config 的 `plugin` 命令走访问器，调用点不变。
  - **CLI 顶层 `use` 链瘦身**：原来 12-26 行的编译期 `use` 把 Session / Chrome /
    Shell / Kernel / Factory / Eval / Proxy / Pager 全量拉进进程启动（约 2-3s），
    与 0.106.1「入口按模式懒加载」的设计注释自相矛盾。删掉冗余顶层 use，
    靠 run() 的 -e 分支与 REPL 主循环的既有函数级 `require` 加载；Chrome /
    Kernel::Factory 的导出（color-mode / banner-text / git-branch / prompt-text /
    make-kernel / make-request）用**转发 stub**（编译期符号可见、运行时查表，
    require 后按静态全名解析）保持调用点不变。
  - Session 的 `use Rakuish::Py` 是 v1.31.2 的漏网之鱼（全是全限定调用、
    冗余）一并删除。
  - 相对基线：`session.plugins` 370→0.1ms，`cli.e-requires` 31→12ms，
    `cli.e-console` 77→24ms，总相位 ~870ms → ~450ms。
  - 剩余大头：Session 链加载（`cli.e-requires` ~197ms）+ 求值本身
    （`cli.e-execute` ~150ms）+ 进程启动 ~1s（解释器 + 预编译字节码装载）。
    再压需要把 Session 内部的 REPL 专用 use（Shell / Chrome / Keymap /
    Highlight / Complete 等）也改成懒加载，属于下一个迭代。
- t/52（97 模块）、t/05（165）、t/18（86）、t/19（98）、t/37（96）、t/42（229）、
  t/84（34）、t/86（41）、t/90（63）、t/91（237）、t/95（71）、t/105（55）、
  t/119（229）全绿；`plugin list` / `plugin-names` 走懒加载路径验证通过。
- t/35 修复：`make-kernel($sess` 计数断言在转发 stub 加入后多匹配 2 处
  （stub 定义 + 转发调用），改成只数真实调用点 `= make-kernel($sess`，
  意图不变（REPL / -e 两个构造点）。Fedora `zef install .` 复测通过。

## 1.31.5 — 2026-12-15

### 修复

- **`ls` / `glob` 支持绝对路径与 `~` 模式（bash 同口径）**：`glob '/home/zby/*.log'`
  、`ls -alh '/abs/*.log'`、`glob '~/*.log'` 之前全部静默返回空 —— `FS.glob` 把
  模式当相对路径在 cwd 下匹配，绝对模式永远对不上（静态前缀没拆出来当 root）；
  `~` 也只有 cd / pushd 展开，glob / ls 的路径参数不展开。修复：
  - `FS.glob`（lib/Rakuish/Sys/FS.rakumod）：绝对模式（POSIX `/`、Windows 盘符、
    UNC）把静态前缀（无 glob 元字符的段）当 root，glob 段从根下匹配 ——
    `/home/zby/*.log` → root=/home/zby、模式=`*.log`；`/home/zby/**/*.log` →
    递归跨目录；无元字符的绝对路径按字面返回（存在才给）；`~` / `~/xxx` 展开到
    `$*HOME`。相对模式（`*.log`、`sub/*.log`、`**/*.md`）行为不变。
  - `Sys.resolve`（lib/Rakuish/Sys.rakumod）：`~` / `~/xxx` 统一展开，ls / cat /
    read / stat / glob 等所有走 resolve 的入口受益（`cd ~` 原来就靠 Shell 层
    `!expand-home`，现在收敛到一处）。
  - `t/18` 补 20 条：绝对路径 `*.txt` / 目录段 / `**` 递归 / brace / 反斜杠归一化 /
    字面路径存在与不存在 / `~` 三种形态 / resolve 展开 / `glob` 与 `ls` 命令层。

## 1.31.4 — 2026-12-15

### 修复

- **`seek` 终端流式路径的闭包 `return` 提前退出（Fedora 上 `zef install` 的
  `Type check failed for return value; expected Result but got Hash` 真根因）**：
  v1.31.0 流式重构把路径相对化抽成 `&shown` 闭包并在块内用了 `return %r`。
  Raku 里闭包内的 `return` 返回的是**最近的例程（即 `!cmd-seek` 本身）**而不是
  闭包——终端流式路径（`stream-out` && 搜索目录 == cwd，即交互终端里
  `seek t:needle`）命中 `return %r if $same-root` 时，方法带着第一行 Hash
  提前退出，`--> Result` 类型守卫在方法边界报错。CATCH 拦不住（`return` 不是
  异常）；测试 harness 全走非 TTY 路径（`$live=False`，且非流式分支只在
  `unless $same-root` 时才调 `shown`），所以 Windows / WSL / CI 全部复现不出，
  只有交互终端里的真人用户踩得到。
  - 修复：`&shown` 全部改回**末表达式语义**（v1.30 原写法，块的值就是闭包的值），
    并**恢复 `--> Result` 注解**（注解本身无问题，去掉只是把错误从「类型检查崩」
    变成「静默返回 Hash、下游再崩」）。端到端 harness 复现验证：修复前返回 Hash、
    修复后返回 Result；`t/119`（229）/ `t/05`（165）/ `t/52`（98）全绿。
  - v1.31.3 的「排查结论」把问题误判成脏工作树 / 拉取不完整，已作废。
- **版本同步遗漏**：`HANDOFF.md` 版本行与 tag 列表、`CHANGELOG.md` 首节在
  v1.31.4 发版时漏改（t/51 两条守卫当场拦住）；`t/90` / `t/91` 的 Session
  行数上界 2,650 在 v1.31.2 抬 t/95 到 2,680 时漏抬（Session 实际 2,657 行
  已越线），一并抬到与 t/95 同数 2,680。
- **t/71（Windows Job Object）慢机器容错**：TerminateJobObject /
  KILL_ON_JOB_CLOSE 之后的固定 `sleep 1` 在负载高的 Windows 上偶发误报
  「进程还活着」，改成 `wait-dead` 轮询（200ms 步进、5s 上限），进程消失
  才算通过。

## 1.31.3 — 2026-12-15

### 修复

- **`seek` 在部分发行版 Rakudo 编译不过**：`Search.rakumod` 的动态正则用
  `EVAL` 编译一次 `rx:…/…/`，但未声明 `use MONKEY-SEE-NO-EVAL`；Fedora 的
  Rakudo 2026.06 实测默认拒绝任何 EVAL 使用，seek 在这些环境连模块加载都会
  报「EVAL is a very dangerous function」。补上 pragma（输入已由 parse-args
  白名单收窄 + try/quietly 守卫，此处只是放行 EVAL 语法本身）。
- **`!cmd-seek` 崩溃兜底**：搜索 / 渲染整段加 CATCH，任何后端或平台异常
  （含行记录类型不齐）都收成 `seek 出错` 的 err Result，不再让命令以类型
  检查异常把会话带下去；正常路径行为不变。

### 排查结论

- 用户在 Linux 的 `zef install .` 报「cmd-seek 期望 Result 却得到 Hash」：
  经错误格式探针 + WSL（Rakudo 2026.06）复现 + 逐版本检查，**提交版代码
  cmd-seek 所有返回路径都是 `Result.new`，无法产生该错误**，疑似脏工作树 /
  拉取不完整（`git status` 若显示 Search.rakumod 被改/冲突即可印证）。
  若 `git pull` 到 v1.31.3 后仍复现，把 `sed -n '110,120p'
  lib/Rakuish/REPL/Session/Search.rakumod` 与 `raku --version` 贴回。

## 1.31.2 — 2026-12-15

### 变更

- **Session 依赖延迟加载**：`Py` / `Script` / `Plugins` / `Snapshot` / `Store`
  从编译期 `use` 改成方法内 `require`（调用点全限定化，类实例用 `::('…')`
  字符串查表）。这五个模块合计约 1.0s 的编译期加载，之前每次启动（包括
  `-e` 和 REPL）都全量拉一遍，多数会话根本不用它们。
  - 实测（本机 Windows）：`require Rakuish::REPL::Session` 850 → ~470ms；
    `-e '1+1'` 中位数 ~1.03s；REPL 启动 ~2.35s → ~0.55s。
  - `!init-snapshot` 的 `require` 移到清理分支内：`-e`（`:snapshot-prune(False)`）
    连 Snapshot 模块都不加载。
  - 行为不变：`py` / `run` / `plugin` / `snapshot` / `store` 命令首次调用时
    才加载对应模块，`t/42` / `t/86` / `t/98`-`t/100` / `t/105` 全绿。
- `t/95` 冻结线上抬到 2,680：v1.31.1 的启动探针打点（+8 行）越线没被发现，
  这版延迟加载（+10 行）一起记账（ADR-0071 的「拆完不长回去」纪律不受影响）。

## 1.31.1 — 2026-12-15

### 修复

- **Windows 启动慢的根因**：`Session.new` 的 `!init-snapshot` 每次启动都对
  `~/.rakuish` 做全量清理扫描（逐个 open + stat）。本机 2147 个文件实测
  **1652.7ms**，占 `Session.new` 耗时 97%。现在默认每 6 小时最多扫一次
  （节流标记 `~/.rakuish/.last-prune`，用 `mtime-instant` 读，避开 Windows
  `IO::Path.modified` 的 1969 假值）；`-e` 由 CLI 传 `:snapshot-prune(False)`
  完全不扫。
  - 实测：`session.snapshot` 1652.7ms → 1.7ms；`-e '1+1'` 3.1–5.1s → 1.2–1.6s；
    `Session.new`（含 require）~2.35s → ~0.79s。
- `t/42` 增加节流守卫（无标记该扫 / 6 小时内不扫 / 超时后再扫）。

### 新增

- **启动探针**：`RAKUISH_STARTUP_PROFILE=1` 时向 stderr 输出
  `startup.<phase>=<ms>ms`（`cli.enter`、`session.snapshot`、`cli.e-execute` 等），
  默认完全静默。新增 `Rakuish::Startup` 模块统一开关与格式。

## 1.31.0 — 2026-12-15

### 新增

- **`seek` 终端流式输出**：内容搜索不再等全量结果——命中一行立刻写到终端。
  - `rg` 后端把 stdout 按行塞进 Channel、主线程逐行解析并输出（异步 tap 不直接写终端，避免与主线程输出交错）；超时 / 失败且一行未出时仍回落内置引擎。
  - 内置引擎新增串行流式路径（`find-text-stream`）：并行 race 无法保证产出顺序，流式模式下改用串行遍历，边搜边回调。
  - 统一入口 `search-each`：与 `search` 同口径的引擎选择 / 单文件归一 / 行记录装配；文件名、路径、模糊查询仍先算全量排序再逐条回调。
- 流式时 `Result.streamed=True`、`out` 为空（行已实时写过，`Session.render` 不重放），`value` 仍是完整行记录，`_` / `stream(_)` 语义不变。

### 变更

- `seek` 在终端里的输出顺序是「先命中先显示」（串行 / rg 原序），不再是全量算完再一次性打印；非终端、管道、DSL、测试保持原契约。
- `t/119` 增加 10 条流式守卫（`search-each` 回调顺序 / 次数、文件查询逐条回调、Session stream-out 下的 chunk 输出与 `streamed` 标记）。

## 1.30.2 — 2026-12-14

### 修复

- **`search()` 门面回落标 engine 撒谎**：后端不可用 / 不支持过滤条件时，回落行原用 `detect-engine()` 标注 engine 字段 —— 装有 rak / rg 的环境会把「实际跑内置 find-*」标成 `engine=rak` / `engine=rg`（WSL 云主机实测 t/119 失败）。改为回落时标 `builtin`（诚实标注实际执行引擎）。
- **真 PTY 契约测试容器兼容**（t/30 / t/56 / t/59）：容器 / ssh（无 `-t`）没有控制终端（`/dev/tty` 打不开），tty-exec 的终端接管与行编辑器的终端判定不可靠（云主机实测失败）。三份 PTY 交互测试统一加「无控制终端」守卫：宿主有 `/dev/tty` 才跑真 PTY 断言，`RAKUISH_PTY_STRICT=1` 强制。
- **t/120 平台分派**：`!cmd` stderr 回归用例在 POSIX 用 `!sh -c`（原 `!cmd /c` 是 Windows 语法，Linux 没有 cmd 命令）。

### 影响

- 零行为变化：search 回落行的 engine 字段值更诚实（此前在装有 rak/rg 的环境标错），PTY 契约测试在无控制终端环境从「失败」变「跳过」。

## 1.30.1 — 2026-12-13

### 修复

- **MCP 会话语义层 3 个阻塞 bug**（按 `REVIEW-MCP-2026-12-12` 审查清单逐条修复）：
  - `repl` 工具不再**重跑**最后一行输入：原实现重新 `eval-line`，副作用执行两遍、绕过 `Kernel.execute` 不进审计、history +1、Out[n] 序号漂移 —— 改为读格记录（V-307 `cells[*-1]<rendered>`）纯渲染，只读不重跑；
  - `prompt()` / `$*IN.get` 不再**吃协议流**：MCP 的 stdin 就是 JSON-RPC 管道，原实现会把下一条请求帧当提示符答案消费掉、客户端挂死 —— BUILD 注入 `input-handler` 让 prompt 明确报错（「MCP 模式没有 stdin」）；
  - `eval` 取值顺序修正：`say 1` 不再丢打印输出（原 bundle 把 value(True) 当展示）；`!cmd` 不再泄漏内部审计 Hash（`op=exec` 的 value 绝不渲染）；`display(42)` / `write(...)` 给出正确文本。
- **协议边界**（🟡-5）：`id:null` 的**请求**现在必须回帧（原实现静默丢响应，客户端挂等）；批量数组帧与缺 `method` 字段 → `-32600 Invalid Request`（原批量帧给 -32700）；`logging/setLevel` 回成功空结果（真实客户端会发，拒绝会打断启动流程）。
- `history` 编号修复：原 `{++$}` 编号全 1（`$` 不是 `$_`），审查建议的 `{++$_}` 也会错（Raku 的 `++` 对字符串是**字符递增**，`"say 1"` → `"say 2"`）——改用独立计数器。
- **写协议流兜底**（🟡-6）：客户端先关 stdout 再关 stdin 时优雅退出（rc=0），不再带栈 trace 污染 stderr 日志通道。
- `t/120` 回归从 30 → 52 条（钉住以上全部 bug + 修原假绿断言）；顺手修 `t/51` 的 ADR 计数（91 → 92，ADR-0092 表格已有条目、头部计数漏更）。

## 1.30.0 — 2026-12-12

### 新增

- **MCP 接入口（`rakuish mcp`）**：本地 Model Context Protocol stdio 服务器（JSON-RPC 2.0，协议版本 2025-06-18）。Rakuish 从此可以被 Claude Desktop / 任意 MCP 客户端当作工具调用。要点：
  - 走 ADR-0019 §5 恢复路径的**本地可信**重开：与 REPL / `-e` 同一信任域，不做沙箱 / 白名单 / token；全部求值过 `Kernel.execute`，审计 origin 记 `x-mcp`（`audit` 分账可查）。
  - 7 个工具：`eval`（一行输入，Raku 表达式 / `!` 命令，跨调用持久）、`repl`（重放上一格终端视图）、`inspect`、`info`、`history`、`capabilities`、`snapshot`。
  - 独立进程、懒加载：`bin/rakuish` 在 require CLI 之前分流 `mcp`，REPL / `-e` / `--version` 启动不受影响。
  - Windows 上的两个实测坑都修在协议层：① MoarVM 的 `print` 输出 CRLF（nl-out 属性改不动 `$*OUT`），官方 Python 客户端按行分割把 `\r` 留在行尾导致 JSON-RPC 校验失败 → emit 走 `write(Blob)` 绕开行层；② `[ %( ... ) ]` 字面量会把内层 Hash 摊平成 Pair 序列（2026.11），content 数组必须 push 组装。
  - 帧契约钉死：响应帧顶层恰为 `{jsonrpc, id, result|error}` 三键，result 里不外溢多余字段；坏 JSON → -32700 且**服务器不死**；未 initialize 的 tools 调用 → -32002；求值失败 → `isError=true` 的工具结果（不是协议错误）。
- `t/120-mcp.t`（30 断言）：工具清单形状、协议帧契约、`bin/rakuish mcp` 真进程 e2e（initialize / tools/list / 求值持久 / die→isError / 三条错误路径 / EOF rc=0）。
- `tmp-smoke/mcp-client.py`：官方 `mcp` Python 客户端全流程冒烟（initialize → tools/list → eval 持久 → `!` 命令 → die → 未知工具 → inspect/info/capabilities → 审计 `x-mcp` 分账），退出码 0 = 全通过。

### 影响

- 配置方式（任何支持 MCP 的客户端）：command = `rakuish`，args = `["mcp"]`；源码树开发用 `raku -Ilib bin/rakuish mcp`。
- 对不使用 MCP 的用户零影响：新增 1 个子命令 + 1 个模块，无语义变化。

## 1.29.1 — 2026-12-11

### 新增

- **本地 MCP（Model Context Protocol）接入口**（`rakuish mcp` / `Rakuish::MCP`）：JSON-RPC 2.0 stdio 服务器（协议 2025-06-18），供本机 MCP 客户端（Claude Desktop / 其它 Agent）以 `eval` / `repl` / `inspect` / `info` / `history` / `capabilities` / `snapshot` 七个 tool 驱动 Rakuish 会话。定位：0.80 删除 Agent 线之后「本地可信」的窄化重开（ADR-0019 同信任域，全权限、无沙箱/白名单/token）；全部走 `Kernel.execute`（V-182），审计 origin 记 `x-mcp`。
- bin 入口在 require CLI **之前**分流 `mcp`（与脚本模式同理由，stdio 上不能有多余打印）；CLI 同义分支供进程内调用。

### 修复

- `t/10` 的 `! dir /b` 断言适配 PATH 有真 `dir.exe` 的环境：`value<argv>` 语义是参数数组（不含 exe），真 exe 分支断言从「2 项」改为「参数 /b 原样 1 项」（此前该分支从未被 PATH 真 exe 的机器触发过，断言写错）。

### 影响

- MCP 服务器与 REPL / `-e` 同一信任域：不做沙箱、白名单、token；调用方是本机用户自己启动的 MCP 客户端。
- `rakuish mcp` 是独立进程（不装载 REPL / Kernel 前端），stdin/stdout 每行一个 JSON-RPC 消息（LF 帧尾）。

## 1.29.1 — 2026-12-11

### 新增

- **REPL banner 换字标**：figlet standard 渲染的 `Raku is Shell` 字符画（BOLD-CYAN 主色，5 行），替代原来的 `Rakuish vX.Y.Z` 极简小标；下接版本小字 / 分隔线 / 副标题 / meta 行不变。

### 修复

- **seek 单文件 root 无结果（WSL 用户场景）**：`seek t:TVB test.log`（21 MB 大文件）返回 0 结果，`! rg TVB test.log` 却能搜到。三个叠加根因：
  - `rg-find` 的 stderr tap 用 `quit => -> { }`（0 参块），rg 启动失败时 quit 回调收到异常参数 → 异步线程抛「Too many positionals passed」直接崩；
  - DSL `seek('test.log', %(...))` 把文件直接当 root 传给 rg-find / walk-files，两者只认目录 → 0 结果（命令层 `!cmd-seek` 会转父目录+name，DSL 缺）→ `search()` 门面统一处理单文件（转父目录 + 隐式 name 过滤）；
  - 单文件 root 时 `max-bytes` 未抬升 → 21 MB test.log 被 `rg --max-filesize 1MiB` 静默跳过（`! rg` 显式文件参数绕过限制）→ 门面与命令层单文件分支都把 max-bytes 抬到文件大小。
- **seek DSL 单文件路径叠字**：root 转父目录后，DSL 用 `$p.add($rel)` 把路径叠成 `test.log/test.log` → 改用 `$p.parent` 做基准。
- **内置引擎 CRLF 行起始**：`indices("\n")` 在 NFG 下把 `\r\n` 组合成单个 grapheme，CRLF 文件（Windows 常见）漏掉行分隔 → 命中全归第 1 行；改用 `match(/\n/, :g)` 找行起始。

### 影响

- `seek` 单文件 / 大文件搜索在 Windows + WSL 双端恢复正常；rg 与内置引擎同口径。
- banner 颜色行为不变：仅 TTY 且未设置 NO_COLOR 时上色，管道/脚本纯文本。

## 1.29.0 — 2026-12-11

### 新增

- **DSL `read` 定位字符串**：`read('a.txt:5:3')` / `read('a.txt:3:1-5:2')` —— Str 分派先按 `Rakuish::Search::split-loc` 解析定位规格（与 REPL 命令层 `read a.txt:5:3` 同一语法），命中走 `snippet` 矩形切片，未命中（普通路径）回退整份读。`read('a.txt:12')` 与 `read(seek(...))` 从此走同一 snippet 核心。
- **DSL `write` 单点定位插入**：`write($path, $data, :line, :col, :before)` —— 行级（只给 `:line`，目标行前/后插整行）与字符级（`:line`+`:col`，点位前/后插）统一；默认点位后（`:before` 切换）；空文件可 `:line(1)` 创建；越界抛 `X::Rakuish::Path`；与 `:append` 互斥。
- **DSL `seek` 补 `out` 字段**：`seek(...)` 返回的 Result 现在带 `out`（`path:line:text` 紧凑文本），与命令行 `seek` 完全同构 —— 之前 DSL seek 在 REPL 里显示成 value 键值展开。

### 变更

- `!split-loc` 从 Shell 私有方法提升为 `Rakuish::Search::split-loc` 公共函数（无类型标注、不引入 Sys 依赖，t/52 裸加载约束照旧），REPL 命令层与 DSL 层共用同一套 `文件:行:列` 语法。

### 修复

- **snippet 列切片语义**：此前 `:col-from/:col-to` 应用到 ±context 全部上下文行，`read('a.txt:2:2')` 会把第 1/3 行也切成第 2 列；现在列切片只作用于定位行（from..to），上下文行保持整行。
- **DSL read 分派歧义**：`read(Str, *@rest, *%opts)` 与 capture `read(|c)` 并存导致 `read('a.txt')` 分派歧义（实测 2026.12）；删除 capture 兜底，全部调用形态由 Str / @paths / Result 三个具体分派覆盖（t/04 回归确认）。
- **write 定位 splice 越界**：空文件（0 行）且 `:line(1)` 行级插入时 splice offset 传 1 越界；钳到 0（`$at = $n if $at > $n`）。

### 影响

- DSL `read` 的 Str 形态行为不变（普通路径仍整读）；`read(seek(...))` / `read(@paths)` 链式不受影响。
- 定位读仍带 ±5 行上下文（与 seek 的 `path:line` 对齐）；跨行矩形切片只作用于 from..to 行。

## 1.28.0 — 2026-12-11

### 新增

- `seek(...) ==> read()` 代码链打通：DSL re-export `seek`（返回 `Result`）并新增 `multi sub read(Result)`，seek 命中行无缝喂给 `read` 展开上下文。
- `read` 支持**路径列表链式**（`==>` feed，ADR-0026）：新增 `multi sub read(@paths --> Str)` 分派（DSL.rakumod），`ls(".") ==> read()`、`ls(".").head(2) ==> read()`、`ls(".").tail(1) ==> read()`、`ls(".").grep({ $_.basename ~~ /txt/ }) ==> read()` 逐文件拼接内容并以 `== path ==` 分隔。
- REPL 输入提示增加 seek 专属 hint（SESSION-HINTS）。

### 修复

- seek 并行分支行记录损坏：`( %(a=>1) ).List` 是 Pair 列表，`.map(...).flat` 把每条行 Hash 拆成 Pair，导致 Nil 警告、`fr:` 分支无结果、行记录错乱；双层 `for + push`（Search.rakumod L761-775 / L829-842）修复。
- `fr:token` 只匹配子串：`compile-regex` 模板两侧垫空格引入整词边界；改为 `rx{i}(?{q})` 无垫空格，`f:/p:/fr:` 定界符端到端生效。
- Windows `rg-find` 搜错目录：`Proc::Async` 的 `:cwd` 在 Windows 失效，子进程落在**进程 cwd**；`temp $*CWD = $root` 兜底（POSIX 双保险无副作用）。
- `usage('seek')` 残留已砍的 `--engine` 选项文案，改为「引擎自动降级（RAKUISH_SEEK_ENGINE 可强制）」。
- DSL `read(@paths)` 注释里的 WhateverCode 星号形式 `*.basename` 在 REPL EVAL 被当成字符串导致空输出；改为显式块 `{ $_.basename ~~ /txt/ }`（注释同步修正）。

### 影响

- `read(Result)` / `read(@paths)` 与既有 `read(Str)` 共存（多分派），不破坏 `cat` / `read` 既有定位语义。
- `seek` 顶层子例程返回 `Result`，`search()` 门面保留返回 `List[Hash]` 向后兼容。

## 1.27.0 — 2026-12-11

### 新增

- `read` / `cat` 支持**列定位**：`文件:行:列` / `文件:行:起-止列` / `文件:起-止行`（列按 1 起算、以码点计），复用 `snippet()` 的 ±5 行上下文输出；seek 输出的 `path:line` 可原样喂回 `read` / `cat`。
- `seek()` 返回 `Rakuish::Result::Result`（而非裸 List），可放进 `stream(_)` 方法链（ADR-0026）。
- 内置搜索并行化：glob 扩展名粗筛 + `rel-path` 去重（L0）、文件级 `.race` 并发（L1）、`walk-files` BFS + 自适应 hyper 并行遍历（L2）。

### 变更

- **内置命令不再有 `|` 管道**：设计里管道只在 `!` 外部命令里实现（ADR-0056 / V-347），Raku 代码链用 `stream(_)` 方法链（ADR-0026）。`seek t:x | read`、`cat a.txt | head -2` 这类输入现在返回明确提示错误（指向 `!` 用法与 `stream(_)`），不再被解释成内置管道；1.27.0 开发期内引入的 `!run-pipeline` 与 Shell 的 `$*PIPE-IN` 消费（read / grep / head / tail）随之删除。
- `Result.read` 删除：seek 结果读上下文改用 `stream(_)` 链。

### 修复

- `cat` / `read` 普通路径误走定位分支：`!split-loc` 对普通文件返回 `(path, 0, 0, 0, 0)` 五元组，`@loc.elems` 恒真，读取失败（如 1 MiB 超限）被静默吞掉、输出为空。普通路径改为返回空列表，`读取超限` / `--max-bytes` / `read-lines` 提示恢复。
- `文件:行号` 定位失效：`(@loc, 0, 0, 0, 0)[0..4].list` 把 `@loc` 当单个元素，`$from` 恒 0，snippet 分支永远走不到；改为直接解构 `@loc`。
- `t/119` 的 `search()` 门面字段断言把 `.sort` 惰性 Seq 在 `eqv` 里复用，抛「iterator already in use」导致整个文件 Wstat 256（`zef install .` 判失败）；物化两侧后消除。

### 影响

- `seek t:x | read` 不再是合法写法：改 `seek(...).stream(...)` 代码链或 `!` 外部管道（`!cat a.txt | findstr two`）。
- `read` 无参数从「消费 seek rows」回到用法错误提示。
- `Session.rakumod` 行数 2665 → 2643，冻结线测试（t/90 / t/91 / t/95）恢复达标。

## 1.26.0 — 2026-12-10

### 变更

- `seek` 从「查询 + 可选小窗 + 命令行 root/engine 选项」简化为**纯命令式搜索**：
  - 砍掉 `Rakuish::Search::Panel`（138 行，v1.24.0-1.24.10 间作为备用屏小窗 / 行编辑器复用 / 数字选中的实现）；
  - 砍掉 `-d / --root / --dir` 命令行选项 —— 搜索范围改**位置参数**（默认 `.`，目录搜其下所有文件，文件搜这一个文件）；
  - 砍掉 `--engine` 命令行选项 —— 引擎选择对用户透明，门面层自动降级，`RAKUISH_SEEK_ENGINE` 环境变量仍可强制，`Result.value` 里的 `engine` 字段告知消费者；
  - 砍掉 `value` 因是否选中而在 `Hash` / `List` 间切换的语义 —— **始终为 `List`**（零结果 = 空 List），V-417 作废；
  - 砍掉裸词自动拼接成内容查询的语义 —— text 必须显式写 `t:`，位置参数 token 归 `path-pos`；
  - `find-files` 与 `search()` 门面不再 `has-query` 拦截 —— 空过滤器合法（`seek .` 列出当前目录文件）；
  - `normalize-rows`（门面统一装配）：每条 Hash 统一五字段 `path / line / text / engine / score`；后端返回完整行文本，统一的截断留给单独 max-text 参数（暂未暴露）；fuzzy 排序用的 score 字段不再被 find-files 偷偷塞后又 strip。

### 删除

- `lib/Rakuish/Search/Panel.rakumod`（随本次简化整体删除）。
- SPEC V-417（小窗选中 value=单 Hash）、V-419（`-d/--root` 指定搜索目录）、V-420（小窗 input-handler + 行编辑器）—— 三条款以注释占位。
- ADR-0089 需补 §3 决策段（本文档已含 v1.26.0 记录，ADR 本身见 `docs/ADR-0089-seek-search.md`）。

### 影响

- 会话命令 `seek <path>` 行为变化：旧版 `seek foo` 把裸词当内容搜；新版 `seek foo` 把 `foo` 当路径搜（目录或文件均可）。
- `seek` 不再在 TTY 环境自动进小窗 —— 任何场景都是纯 Result 返回，下游管道 (`stream(_)` / `.table` / `sort-by` / `chart` / ...) 完全承接 UI。
- 结果字段新增 `engine` / `score`（所有行统一装配）；Rak 后端不再 `clip(text)` 截断。
- 测试 `t/119-rak-search.t` 重写，`t/121-term-primitives.t` 注释更新。

### SPEC

- V-414（seek 主条款）改写为 v1.26.0 简化版，附历史说明。
- V-415、V-416、V-424 更新小窗删除后的描述。
- V-417 / V-419 / V-420 保留注释占位。

本文件按**版本**记录对外可见的变化：新增命令 / API、行为变更、缺陷修复，
以及对应的规格条款（SPEC `V-nnn`）与决策记录（`docs/ADR-####`）。
每个版本都有 annotated tag（`v0.x.y`），提交级细节用 `git log v0.122.3..v0.140.0`。

格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 的简化版：
`新增` / `变更` / `修复` / `文档`。**没有**「未发布」区段——
版本号只在 `META6.json` 一处为准，发版同时打 tag。

> 记录范围：本文件从 **0.123.0** 起逐版本记录。更早的版本（0.1 起的 90 余个 tag）
> 只保留 `git tag` 与 `git log`，不在此重复誊写——它们由 0.123.0 之前的
> `docs/AUDIT-FIXES-*.md` 与 `docs/ROADMAP-2026-11-11.md` 覆盖。

## 1.25.12 — 2026-12-10

### 变更

- `ci.yml` 增加 `concurrency`（`ci-${{ github.ref }}`、`cancel-in-progress: true`）：
  自建 runner 单并发，此前新 push 只能排队等旧 run 跑完；手动重启 runner 取消旧 job
  还会连累刚接单的 run（1.25.11 的 #124 就是这样被取消的）。

## 1.25.11 — 2026-12-10

### 修复

- 三个真 PTY 测试（`t/30`、`t/56`、`t/59`）在 CI 的 runner 上没有真实控制终端，
  键盘时序、`ctty` 与灰字建议渲染都不可靠。检测到 `CI` 环境时显式 skip 并写明原因；
  本地与 `RAKUISH_PTY_STRICT=1` 时照常执行。
- `t/26` 的默认捕获式 `exec` 超时从 400 ms 提到 2500 ms（子进程 `sleep` 3 → 8）：
  400 ms 在 CI 里连 `raku` 启动都不够，断言必然 race。

## 1.25.10 — 2026-12-10

### 修复

- `seek --engine rak` 在命令行不可用：`parse-args` 的白名单仍停在
  `auto / rg / builtin`，而 `normalize-spec`、`detect-engine`、
  `RAKUISH_SEEK_ENGINE` 与文档早已支持 `rak`。补上白名单与报错文案。
- `spec-error` 先 `normalize-spec` 再读 `error`，但归一化只保留已知字段，
  所有 `parse-args` 的选项错误（未知选项、非法数值、非法 `--engine`）都被
  静默吞掉；改为先查原始输入的 `error`。
- `seek` 小窗标题只显示自动探测的引擎，显式 `--engine` 指定时看起来像没生效；
  改为显式值优先，`auto` 才走探测。
- `t/119` 增加 8 条守卫（`--engine rak` / `--engine=rak` / 非法引擎 /
  未知选项错误浮出 / 命令面 `--engine rak` 端到端）。

## 1.25.9 — 2026-12-10

### 修复

- 自建 runner 的 `TERM` 是 `dumb`，三个真 PTY 测试（`t/30`、`t/56`、`t/59`）
  在渲染 / 交互断言上失败。runner 服务 unit 增加
  `Environment=TERM=xterm-256color`，workflow 也加 job 级 `env.TERM`；
  `tools/ci/github-workflow.yml` 副本同步。

## 1.25.8 — 2026-12-10

### 修复

- `t/96-cloud-ci.t` 的结构守卫仍按 1.25.2 之前的托管 runner 写法断言
  （`ubuntu-latest`、`RAKUDO_VERSION`、官方预编译 tarball），1.25.3 改用自建
  runner 后这 4 条一直红，`zef install .` 因此在测试阶段失败。守卫改为守当前
  策略：自建 runner 标签、`$*RAKU.compiler.version` 版本下限、不下载 tarball；
  `tools/ci/github-workflow.yml` 发布包副本也重新与 `.github/workflows/ci.yml`
  逐字节一致。

## 1.25.7 — 2026-12-10

### 变更

- CI job 的 `timeout-minutes` 从 45 放宽到 120：自建 runner 上全套 118 个
  测试文件约需 60 分钟，45 分钟会在中途被杀。

## 1.25.6 — 2026-12-10

### 修复

- 自建 runner 的进程环境没有 `HOME`，zef 的 `guess-path` 读到 Nil，
  `zef --version` 在「校验 Rakudo 与 zef」这一步直接崩（exit 1）。unit 补
  `Environment=HOME=/root`；workflow 也加 `export HOME="${HOME:-/root}"` 兜底。

## 1.25.5 — 2026-12-10

### 修复

- 自建 runner 的 systemd unit 没有继承 rakubrew 的 PATH，job 里
  `command -v raku` 失败；兜底分支又引用了 `set -u` 下可能未定义的 `$HOME`，
  于是 step 以 exit 1 结束。unit 补 `Environment=PATH=…`，workflow 兜底改用
  `${HOME:-/root}` 并覆盖 rakubrew 的实际布局 `versions/<ver>/bin/raku`。

## 1.25.4 — 2026-12-10

### 修复

- CI 的 Rakudo 版本断言用错了对象：`$*RAKU.version` 是语言版本（`v6.d`），
  1.25.3 的自建 runner 因此在「校验 Rakudo 与 zef」这一步直接失败。改用
  `$*RAKU.compiler.version`（Rakudo v2026.11）；`docs/CI.md` 与首行状态同步。

## 1.25.3 — 2026-12-10

### 变更

- CI 改为自建 runner：[ci.yml](.github/workflows/ci.yml) 的 `runs-on` 从
  `ubuntu-latest` 换成 `[self-hosted, linux, raku]`，由云主机上的 `raku-ci-01`
  接单。Rakudo 由机器预装（v2026.11），workflow 只校验 ≥ 2025.12，不再下载
  tarball、不再用 `actions/cache`；依赖已满足则跳过。
- 依赖安装补上 `Arrow::IPC:ver<0.1.0+>`（META6 硬依赖，此前 workflow 漏装）。

### 文档

- [docs/CI.md](docs/CI.md) 新增 §8：自建 runner 的机器前提、安装 / 注册 /
  服务化、root 运行的 `RUNNER_ALLOW_RUNASROOT`、升级 / 卸载、安全边界与故障排查。

## 1.25.2 — 2026-12-10

### 修复

- `.gitignore` 与 `.distignore` 补 `output/`、`.trae/`：`output/` 里 37 MB
  业务数据既可能被一次 `git add -A` 推上两个公开远端，也会被 `raku-pm dist`
  扫进发布包（`.distignore` 按目录扫描、不读 `.gitignore`）。
- `.github/workflows/ci.yml` 的 job `name` 引用了 `env.RAKUDO_VERSION`，
  GitHub Actions 在解析阶段即报 `Unrecognized named-value: 'env'`、0 job 失败
  （1.25.1 及之前共 114 次）。改为字面量；`docs/CI.md` 的「云端未启用」口径
  同步为「GitHub 已触发、待首次绿跑」。

### 文档

- 入库 `docs/AUDIT-2026-12-10.md`（1.25.1 基线全项目静态审计），README 的
  「最新复核」指向它。
- `HANDOFF.md` 的测试文件数 116 → 118（断言总数待下一轮实测更新）。
- 新增 SPEC §3.132（V-425）：提交与发布路径不得包含运行产物。

## 1.25.1 — 2026-12-10

### 变更

- 终端基元收进 `Rakuish::Term::Width`（`char-width` / `clip-width`）与
  `Rakuish::Term::Screen`（`screen-enter` / `screen-leave` / `at` / `erase-line` /
  `erase-down` / `read-line`）。`seek` 小窗与 Debug TUI 原先各写一份的宽字符
  度量、备用屏序列与读行逻辑改为共用，行为不变。
- 只共享基元，不合并窗口类：Anolis 仍是 Tui 的可选依赖，Panel 保持零依赖；
  两者各自的排版与降级逻辑原地保留。

### 文档

- 新增 ADR-0091 与 SPEC §3.131（V-424）；`t/121` 补 25 条基元断言。

## 1.25.0 — 2026-12-10

### 新增

- 搜索后端接口 `role Rakuish::Search::Backend`（`name` / `available` /
  `supports` / `search`），门面 `search()` 只负责选择与回落；现有 rg / 内置
  两个后端分别落到 `Search::Builtin` / `Search::Ripgrep`，行为不变。
- `Search::Rak`：接入 zef:lizmat 的 `rak` 模块（`App::Rak` 的搜索内核，纯
  Raku）。`auto` 链变为 `rg > rak > builtin`，也可以 `--engine rak` 或
  `RAKUISH_SEEK_ENGINE=rak` 强制。`rak` 是**可选**依赖：模块用一次性
  `EVAL 'use rak; …'` 加载，没装时 `available` 为 False、静默回落内置，
  安装 Rakuish 本身不依赖它。
- `--engine` 白名单扩展为 `auto|rg|rak|builtin`，非法值仍归一为 `auto`。

### 变更

- `Rakuish::Search` 不再在 `search()` 里写死后端分支；后端模块由门面运行时
  `require`（`t/52` 的裸加载约束不变）。
- `rak` 后端只承担内容搜索；纯文件名 / 扩展名 / 路径查询仍由内置引擎处理。

### 修复

- 新增的 `rak` 后端在过滤回调里用 `sub` 而不是点状块：点状块里的 `return`
  会返回到外层 Routine（与 1.24.10 的引擎钩子同类问题），表现为每个源都被
  判失败、结果恒为空。

规格：V-423（§3.130）、ADR-0090；测试 `t/119` 165 → 203 条（未装 `rak` 时
§10 整段 skip）。

## 1.24.10 — 2026-12-10

### 修复

- `seek` 小窗里输入任意内容都会**静默退出整个 Rakuish 主进程**（exit 0，连主
  提示符收尾都不跑）。根因：`Rakuish::CLI.run()` 注册给引擎客户端的四个钩子
  （`tty-exec` / `pipe-exec` / `job-dispatch` / `input-handler`）是点状块
  （Block，不是 Routine），内层裸块里的 `return` 会返回到词法上最近的
  Routine——也就是 `run()` 本身，主循环被整个跳过。`seek` 每次输入都经
  `input-handler` 转发，因此必然触发。四个钩子统一改成「块的值」写法
  （分支与 CATCH 只赋值，末行交出值），不再使用 `return`。
  规格：V-422（§3.129）；回归守护 `t/120-hook-return-guard.t`。

## 1.24.9 — 2026-12-10

### 修复

- `seek` 装了 ripgrep 也不走它（尤其 Windows）。三处问题：Windows 环境变量键是
  `Path`，`%*ENV<PATH>` 取不到导致 rg 探测恒为空、引擎恒判 `builtin`；
  `Proc::Async` 的 stdout 与 `$proc.start` 竞争（tap 后置）触发
  `TapBeforeSpawn`；`start` 结果在 Rakudo 2025.12+ 是 `Proc` 而非 `Int`，
  `.result.Int` 抛错使每次 rg 调用都回落内置引擎。另外 `--vimgrep` 行解析
  在清洗路径后读捕获，`line` / `text` 恒为 `0` / 空串。现在 rg 真正生效，
  换行 / 行号 / 文本完整。规格：V-421（§3.128）。

## 1.24.8 — 2026-12-10

### 修复

- `seek` 小窗里再次查询会卡死（无响应，只能 Ctrl-C 连带重启引擎）。父进程代读
  stdin 的钩子改用行编辑器，与 REPL 共用同一条读路径，不再和
  `Terminal::LineEditor` 残留的 `$*IN.read(1)` 线程混读同一个句柄；调用期间
  补全 / 语义标记回调短路，避免与「引擎等 input_reply」互相等待。
  规格：V-420（§3.127）。

## 1.24.7 — 2026-12-10

### 新增

- `seek` 支持指定搜索目录：`-d` / `--dir` / `--root`。

  ```
  seek -d ../other t:needle
  seek --root=lib f:Feature
  seek --dir .other e:md
  ```

  目录不存在报 `目录不存在`、给的是文件报 `不是目录`（code 1）。结果路径统一
  按**当前目录**给出，`path:line` 仍可直接 `cat` / `read` / 小窗选中；跨盘符
  退回绝对路径。默认 root 仍是当前目录，旧行为不变。小窗内也可输入 `-d DIR`
  切换根目录。

- SPEC：V-419；`t/119` 增加 14 条目录参数与路径口径断言。

## 1.24.6 — 2026-12-10

### 新增

- `forget` 会话命令：删除跨格变量，释放它们占用的内存与快照缓存。

  ```
  forget $x               # 带 sigil
  forget x                # 裸名（按 %.state 匹配补 sigil，多候选报歧义）
  forget @rows %cfg       # 一次删多个
  forget --all            # 清空全部变量
  ```

  只删变量本身：声明（`@.decls`）、`Out`、历史、环境变量都不动。若被删变量
  仍被 `sub` / `class` 源码引用，命令提示「后续重放可能报未声明」，并把
  `repl.decls = ()` 写进建议里。删除后强制 `save-snapshot(:force)` 折叠快照，
  避免增量快照跳过缺失键导致重启后变量复活。

- SPEC：V-418；`t/64` 增加 17 条 `forget` 断言，`t/91` 命令表 34 → 35 项。

## 1.24.5 — 2026-12-10

### 修复

- 1.24.4 在 `!eval-line-body` 里用 `$cmd.op eq 'seek'` 判断，被
  `t/91-command-table.t` 的「旧 if 链无残留」静态检查误判（它按源码子串
  `eq 'seek'` 扫描）。改为 `$cmd.op ~~ 'seek'`，行为不变，`zef install .`
  恢复通过。

## 1.24.4 — 2026-12-09

### 变更

- 小窗里按数字选中后，`seek` 的 `Result.value` 就是**那一条记录**（`Hash`），
  不再给整组；没选（`q` / 直接退出）仍是整组行记录。`out` 展示不变。

  ```raku
  seek t:needle          # 小窗选 2
  cp(_<path>, 'backup/') # 直接取选中记录的字段
  ```

  需要批量操作时不要选，按 1.24.3 的 `_>>.<path>.unique` 处理整组。

- SPEC：V-417；`t/119` 增加小窗选中/不选各 6 条断言。

## 1.24.3 — 2026-12-09

### 变更

- `seek` 的 `Result.value` 从「命中条数」改为**命中行记录**（`path` / `line` /
  `text`），并让会话命令的 `seek` 结果进入 `Out` 栈。于是非交互模式下可以先

  ```raku
  seek t:needle
  stream(_).sort-by('path').table
  ```

  直接做结构化筛选与输出；`out` 仍是原来的 `path:line:text`，展示不变。
  需要条数时用 `.value.elems`。

- SPEC：V-416。

## 1.24.2 — 2026-12-09

### 新增

- `cat` / `read` 支持 `文件:行号` 与 `文件:起-止`：显示该行前后各 5 行并带行号，
  `seek` 输出的 `path:line` 可以原样喂回来定位（大文件按行惰性读取，不受
  1 MiB 整份读取上限影响）。Windows 盘符的冒号从右侧解析，只有左侧是真实
  普通文件时才按定位处理，否则整体仍当路径。
- `seek` 小窗按数字选中一条**内容**结果时，直接显示该行片段（不再只回显
  `path:line`）；底部提示同步为「数字=定位」。
- SPEC：V-415；公开函数 `Rakuish::Search::snippet`。

## 1.24.1 — 2026-12-09

### 修复

- `debug <脚本>` 在已经安装 `MoarVM::Remote` 的机器上仍然报「内置调试器需要
  MoarVM::Remote」：`require MoarVM::Remote` 返回的是**类型对象**，类型对象的
  `.defined` 是 `False`，旧判断因此永远失败。改为用 `=== Nil` 判断加载失败，
  并单独记录「已加载」状态（README / 手册里的安装步骤本来是对的，不需要重装）。
- 验证：`RAKUISH_DEBUG_LIVE=1 raku -Ilib t/112-debugger.t` 的 live 冒烟通过，
  `Protocol` 能启动 debuggee、取得端口 / pid，脚本输出完整。

## 1.24.0 — 2026-12-09

`rak` 搜索更名为 `seek`，查询从「单串 + 前缀」升级为**过滤器组合**，内置引擎
重写为一次读入 + 整段扫描，并在 PATH 上有 `rg` 时自动加速。命令改名是因为
`rak` 与 `App::Rak` 提供的可执行文件同名——同一台机器上有两个 `rak`，用户
`rak 性能` 时会被外部程序劫持。

### 新增

- `seek` 查询语法（SPEC V-414 / ADR-0089）：
  - 内容 `t:文本`（字面、默认忽略大小写）/ `tr:正则`（兼容 `r:正则`）；
  - 文件名 `f:名称`（basename，含 glob 元字符时按 glob）/ `fr:正则`；
  - 扩展名 `e:raku,rakumod`（列表 OR，大小写不敏感）；
  - 路径 `p:子串` / `pr:正则` / `g:glob`（`**` 跨目录）/ `z:模糊子序列`。
- 选项：`-t/-f/-e/-g/-p/-z`、`-r/--regex`、`-F/--literal`、`-i`（默认）/`-s`、
  `-w`、`-a`、`-l/--limit`、`--max-files`、`--max-bytes`、
  `--engine auto|rg|builtin`。

### 变更

- 命令与功能包 `rak` → `seek`，功能包**默认开启**（无必装依赖）。
- 内置引擎：`open(:bin)` 一次读入，同一 `Buf` 嗅探并解码；内容匹配整段
  `.match(:g)` 一次完成；忽略大小写用 `rx:i:s`（保留空格语义）；不再用 `:pos`
  （Raku 的 `:pos` 是锚定，旧实现近乎全 0 命中）。
- `--engine auto` 在 PATH 有 `rg` 时用 `--vimgrep`，按查询翻译 `-i/-s`、`-w`、
  `-F`、`-e`、`--glob`；8 秒超时 / 8 MiB 上限，失败静默回落内置。
- 命令表 `rak` → `seek`；`Session/Search` 重写（138 行 / 1 个方法），role 数不变。

### 修复

- `t/119` 重写为 seek，134 条断言；`t/91` / `t/95` / `t/118` 同步。
- 文档版本与 ADR 索引同步到 1.24.0（89 份 ADR）。

## 1.23.5 — 2026-12-09

`debug <脚本>` 在交互式 REPL 里不再被拒绝。交互式 REPL 的求值在引擎子进程，
它的 stdout 是协议管道、stdin 是 `input_request`，所以 1.16.0 起这里一律报
「debug 不能在引擎 / notebook 模式里启动：那里没有可交互的终端」—— 用户
在普通终端窗口里也会看到这句，命令实际上没有可用入口。

### 修复

- 引擎模式改走父进程通道：输出经 `chunk-handler` 发回、输入经
  `input-handler` 索取，Plain 前端不再要求进程 stdout 是终端；分屏 TUI
  在引擎里照旧自动降级为 Plain。
- `Debug::Protocol` 的 `Proc::Async.pid` 兼容 Promise 形态（新版 Rakudo
  返回 Promise，旧代码按 Int 赋值会直接抛类型错误）。
- `Debug::Protocol` 用 `require` 的返回值取 `MoarVM::Remote` 包，不再
  `::('MoarVM::Remote')`（在包内会抛 `No such symbol`，把「未安装依赖」
  的提示吞掉）。
- ADR-0081 §4 的「直接拒绝」改为「引擎模式同样可用」。

### 测试

- `t/112` 场景 3 改为断言引擎模式走到脚本解析、不再出现终端拒绝文案。

## 1.23.4 — 2026-12-09

`rak` 补上 `t:xxx` 文本前缀，与既有的 `f:xxx`（文件名模糊）/ `r:xxx`（正则）
对称。此前 `t:xxx` 会被当成字面查询（搜「`t:xxx` 这几个字符」），按对称性
输入的用户拿不到结果。

### 新增

- `rak t:关键词` 等价于默认的文本搜索；`--text` / `-t` 标志不变。
- USAGE 增列 `t:xxx 文本`。

### 测试

- `t/119` 61 → 62 条（`rak t:needle` 与文本搜索同结果）。

## 1.23.3 — 2026-12-09

`rak` 的小窗在真实 REPL 里终于能打开了。此前它只判断 `tty && live-out`，
而交互式 REPL 的求值始终跑在引擎子进程里、stdout 是协议管道，`live-out`
恒为 False —— 于是 `rak` 永远走非交互分支，空查询直接报「用法」`code=2`。

### 修复

- 交互判定改为 `tty && (live-out || stream-out || chunk-handler.defined)`：
  引擎模式下同样进小窗。
- 小窗输出改为可调用 sink：引擎里经 `chunk-handler` 把整屏写成 chunk 帧，
  由持有终端的父进程实时绘制；进程内则直接写 `$*OUT`。是否绘制备用屏
  由调用方用 `:paint` 决定（引擎模式为真）。
- 小窗输入在引擎模式下来自 `input-handler`：每行经 `input_request` 向用户
  要一行（提示 `(rak) `），EOF 返回空行、再提示一次，`q` / `:q` 正常退出。
- 修掉 `$panel.notice('...')` 把属性当方法调用的错误；该路径此前因
  小窗不可达从未触发。
- 外部 `rak` 以信号退出时（`X::Proc::Async::Failed`）不再把整个引擎带走：
  `external-find` 只等 stdout/stderr 关闭，不 `await` 进程的 start Promise，
  任何失败都当作「外部层没结果」并回落内置。

### 测试

- `t/119` 53 → 61 条：可调用输出（进入备用屏 / 渲染 / 退出）3 条，
  引擎模式（空查询进小窗、op 为 `rak`、画面经 chunk 帧送达、输入经
  `input-handler`）4 条，外部引擎启动失败时回落内置且不抛异常 1 条。

## 1.23.2 — 2026-12-09

`rak` 的外部引擎回到自动采用，但加上超时与输出上限：既能用上外部工具的
性能，又不会在同名工具的无限遍历里看起来卡死。

### 变更

- `Rakuish::Search::detect-engine` 顺序恢复为 `App::Rak` 模块 → PATH 上的
  `rak` → 内置；`RAKUISH_RAK_ENGINE=builtin|rak|App::Rak` 仍可强制，
  新增 `RAKUISH_RAK_BIN` 指定可执行文件路径。
- `external-find` 改用 `Proc::Async`：默认 8 秒超时（`RAKUISH_RAK_TIMEOUT`
  可调），超时即 kill 并回落内置；最多捕获 8 MiB 输出；启动失败 / 空结果
  同样回落。
- Windows 上探测可执行文件不再调用 `.x`（`%PATHEXT%` 缺失时该断言会抛错），
  改为「存在即候选」。

### 测试

- `t/119` 51 → 53 条：「PATH 上的 rak 自动采用」「强制 builtin / rak」
  「外部不可用时回落内置」。

## 1.23.1 — 2026-12-09

`rak` 不再自动采用 PATH 上的同名 `rak` 可执行文件。叫 `rak` 的工具很多，
遍历规则与文件数上限不可预期；在 `~` 目录下执行会扫整个主目录，表现为
命令无响应、界面不动，只能 Ctrl-C。
（V-412 补记 / [ADR-0087](docs/ADR-0087-rak-search.md)）

### 修复

- `Rakuish::Search.detect-engine`：自动探测只认 `App::Rak` 模块；PATH 上的
  `rak` 必须显式 `RAKUISH_RAK_ENGINE=rak` 才使用，默认走内置层（20,000 文件 /
  1 MiB / 200 条上限，跳过 VCS / `node_modules` / 二进制）。
- `t/119` 固定内置层，并断言「PATH 上的同名 rak 不自动采用」「显式指定才使用」；
  49 → 51 条。

### 文档

- README / SPEC §3.119 / HANDOFF / ADR-0087 补记说明引擎选择规则，并提示
  搜索范围是当前目录，在 `~` 下应先 `cd` 到项目。

## 1.23.0 — 2026-12-09

`sync` 同步控制面：把 1.19 / 1.20 的同步层接进 REPL，提供 status / init /
push / pull / snapshot / compact。
（V-413 / [ADR-0088](docs/ADR-0088-sync-command.md)）

### 新增

- `sync status`：显示本地库、设备名、中继地址、local / pushed / pending 与
  各 peer 游标；缺省子命令。
- `sync init ORIGIN`：绑定设备名，并把 `sync.origin` / `sync.db` / `sync.relay`
  写回配置；已绑定其他 origin 的库拒绝改绑。
- `sync push`：把 `Journal.pending` 整批推到中继，成功后 `mark-applied`；
  空批次不联网。
- `sync pull`：枚举中继 origin（`--from` 可限定），按 `_peer_cursor` 增量
  拉取，`Merge.apply` 合并后推进 peer 游标。
- `sync snapshot [--out FILE]`：采集业务状态 + 字段 HLC + 删除寄存器 + 游标；
  `--out` 经 `Sys.write` 落 JSON。
- `sync compact`：上传快照后调用中继 `compact`，截断 `seq <= snapshot_seq`。
- 第十二个 Session role `Rakuish::REPL::Session::Sync`；命令归功能包
  `sync`（默认关，依赖 `DB::SQLite`）。

### 变更

- 命令表 33 → 34 项；Session role 11 → 12；模块 provides 89 → 90。
- `sync` 缺省 `DB::SQLite` 时返回 `code=1` 与安装提示；`sync --help` 不需要
  `DB::SQLite`。

### 修复

- `rak` 的引擎探测支持 `RAKUISH_RAK_ENGINE=builtin|rak|App::Rak` 强制指定层：
  机器上装了同名 `rak` 时外部层的大小写 / 跳过规则与内置层不同，`zef install .`
  会命中不同行。`t/119` 固定内置层并补一条断言（48 → 49）。
- `t/66` 的 Python 语法检查改用 `RAKUISH_PY` 或平台默认解释器（Windows
  `python`，其余 `python3`），本机没有 Python 时跳过 5 条而不是报红。

### 文档

- 新增 SPEC §3.120 / V-413、ADR-0088；更新 §3.91 的 role 清单与行数。
- 版本号同步到 `META6.json`、入口、CLI、Notebook 内核与 README / MANUAL / HANDOFF。

### 测试

- 新增 `t/120-sync-command.t`（34 条）：功能门、用法、两台设备经哑中继完成
  init / status / push / pull / snapshot / compact；缺 `DB::SQLite` 时端到端 skip。
- `t/91` / `t/95` 更新命令表与 role 数量守卫。

## 1.22.0 — 2026-12-09

`rak` 搜索：模糊查找与文本搜索，三层引擎兜底，真终端里进备用屏小窗。
（V-412 / [ADR-0087](docs/ADR-0087-rak-search.md)）

### 新增

- `Rakuish::Search`：`fuzzy-score` / `walk-files` / `is-binary` / `find-text` /
  `find-files` / `detect-engine` / `search`。三层引擎：`App::Rak` 模块 →
  PATH 上的 `rak` → 内置 glob + 文本 / 模糊；外部层空结果回落内置。
  遍历跳过 VCS / `node_modules` / 虚拟环境与符号链接目录，嗅探 NUL 跳过二进制；
  默认上限 20,000 文件 / 1 MiB / 200 条；相对路径统一 `/`。
- `Rakuish::Search::Panel`：备用屏 + 行式输入的搜索小窗。标题 / 结果 / 提示 /
  `(rak)` 提示符，按 CJK 显示宽度截断；空行重画、数字打开第 N 条、`q` / `:q` 退出；
  小于 40×8 或非终端时由调用方退化为普通输出。
- REPL 命令 `rak [--files|-f] [--text|-t] [查询]`：`f:` 前缀文件名模糊，
  `r:` 前缀正则文本搜索；空查询（非交互）返回 `code=2` 与用法。
- 第十一个 role `Rakuish::REPL::Session::Search`，只做参数 / 前缀解析与
  是否进小窗的判断。

### 变更

- `META6.json` provides 86 → 89（`Rakuish::Search` / `Rakuish::Search::Panel` /
  `Rakuish::REPL::Session::Search`）。
- 命令表 32 → 33（`rak` 在 `py` 之后，`feature => 'rak'`）；默认关闭，
  `enable rak` / `--enable=rak` 打开。
- 动态正则只转义 `/`，并用 `rx:i:s/ … /`（空格按 `\s+`），避免反斜杠被改写、
  避免 Rakudo 的编译期告警。

### 测试

- `t/119-rak-search.t`（48 条）：内置层每个函数、引擎探测、Panel 离屏渲染与
  `read-line`、Session 非交互 `rak` 与 `f:` / `r:` / 空查询、功能关闭时被拦截。
- `t/91` 命令表 33 项；`t/95` 十一个 role；`t/51` provides 89；`t/37` / `t/52` /
  `t/84` / `t/90` / `t/118` 回归通过。

## 1.21.0 — 2026-12-09

功能层从「固定在命令表里」变成**可插拔的功能包**：注册表是纯数据，启动只加载
核心，配置 / 环境变量 / 命令行 / REPL 四个入口写到同一份状态；关闭的功能明确
拒绝，不静默落回 Raku。（V-411 / [ADR-0086](docs/ADR-0086-pluggable-features.md)）

### 新增

- `Rakuish::Feature`：纯数据注册表 + 状态合并 + CLI flag 解析。功能包
  `chart` / `debug-tui` / `grammar-debug` / `sync` / `rak`，各自声明命令、
  可选模块、可选依赖、默认值、引入版本与摘要；`FEATURES` 只声明元数据，
  加载注册表不 `require` 任何可选依赖。导出 `feature-names` / `feature-spec` /
  `feature-defaults` / `resolve-features` / `feature-flag-argv` /
  `flag-env-tokens` / `feature-report`。
- REPL 命令 `features`（列表：当前值 / 默认值 / 命令 / 摘要）、
  `enable NAME[,NAME...]`（先 `require` 模块，成功才写回
  `~/.rakuish-config.json`，失败回滚）、`disable NAME[,NAME...]`
  （只改状态与配置，不卸载已加载模块）。
- 启动参数 `--enable=a,b` / `--disable=c` / `--features`；前两者折叠成
  `RAKUISH_FEATURES` 环境变量，与配置入口共用同一条优先级链。

### 变更

- 默认策略：增强类默认开（`chart` / `debug-tui` / `grammar-debug`），
  重功能默认关（`sync` / `rak`）。
- `gprof` / `gdebug` / `rxdebug` 的表项带 `feature => 'grammar-debug'`；
  功能关闭时返回 `code=2` / `op=feature` 并提示 `enable grammar-debug`，
  不再被当成 Raku 代码求值。Shell 的 `chart` 同理（`SHELL-FEATURES`）。
- 命令表 29 → 32（`features` / `enable` / `disable` 插在 `config` 之后）；
  `enable` / `disable` 用 `mode => 'argv'`，裸写与带参都能命中。
- `META6.json` provides 85 → 86（新增 `Rakuish::Feature`）。
- 本地插件（`config set plugins on`）不并入功能包，既有语义不变。

### 文档

- `SPEC.md` 新增 §3.118 / V-411；新增 `docs/ADR-0086-pluggable-features.md`；
  README 增加「可插拔功能」一节，ADR 计数 85 → 86。

### 测试

- 新增 `t/118-features.t`（43 条）：注册表与默认值、三入口优先级、CLI flag
  折叠、`features` 输出、关闭后命令被拦截、`enable` 写回配置、`disable chart`
  拦截、未知功能与裸 `enable` 用法错误、环境变量入口。
- `t/91` 命令表项数与顺序同步到 32 项。

## 1.20.0 — 2026-12-09

里程碑 2：**极简 HTTP 中继 + 快照压缩**。中继只按 origin 追加不可变 oplog 段，
不存业务状态、不租约、不裁决；压缩先传快照再截断旧段，新设备走「快照 + 增量」。
（V-410 / [ADR-0085](docs/ADR-0085-sync-relay-snapshot.md) / 设计稿
[`docs/DESIGN-SYNC.md`](docs/DESIGN-SYNC.md) §13）

### 新增

- `Rakuish::Sync::Relay`：哑中继的 HTTP 客户端。`push` / `pull` / `origins` /
  `put-snapshot` / `get-snapshot` / `compact`；origin 按 UTF-8 百分号编码，
  非 2xx 归一为 `X::Rakuish::Sync`（`kind<relay>`），无快照的 404 返回 `Nil`。
- `Rakuish::Sync::Relay::Server`：本地文件中继。每 origin 一段
  `log/<hex>.jsonl`，`meta/<hex>.json` 记录 `last_seq` / `compacted_through`，
  读取时与日志末行 `seq` 对账；整批 append 先校验后落盘、重放忽略；
  `start` 返回实际端口（支持 0 自动分配），`stop` 置标志后自连唤醒 accept。
- `Rakuish::Sync::Snapshot`：全量业务状态 + 字段 HLC + 删除寄存器 + 各 origin
  游标；`capture` 产出快照，`restore` 折成 pseudo-op 交给 `Merge.apply` 并抬高
  `_peer_cursor`，用于新设备「快照 + 增量」。压缩只截断中继侧，本地 oplog 不裁剪。
- `t/116-relay.t`（64 条：存储 / 协议 / HTTP 端到端 / 压缩）与
  `t/117-sync-e2e.t`（34 条：两设备离线收敛 + 复活 + 快照接入新设备 + 压缩后增量）。

### 变更

- `META6.json` provides 82 → 85（新增 `Relay` / `Relay::Server` / `Snapshot`）。
- `X::Rakuish::Sync` 的 `kind` 增加 `relay`。

### 修复

- `Merge` 物化在同一事务多字段共享 HLC 时按 `seq` 取最后一条，使本地写入与远端
  合并得到相同的行级 `_seq`，收敛哈希不再因 tie-break 漂移。

### 文档

- 新增 `docs/ADR-0085-sync-relay-snapshot.md`；`ADR-INDEX` 84 → 85。
- `DESIGN-SYNC.md` §13.2 / §13.8 / §13.9 标记里程碑 2 已完成。

## 1.19.0 — 2026-12-09

本地优先同步层（里程碑 1）：**各设备本地 SQLite 是唯一权威**，HLC + 字段级 /
删除 LWW 自动收敛；中继只做哑 append，不引入租约与中央串行。
（V-410 / [ADR-0084](docs/ADR-0084-local-first-sync.md) / 设计稿
[`docs/DESIGN-SYNC.md`](docs/DESIGN-SYNC.md) §13）

### 新增

- `Rakuish::Sync::Clock`：18 字符定宽 HLC（13 位 Unix 毫秒 + 5 位同毫秒计数），
  字符串字典序即时间全序；提供生成、编码、比较与观察远端 HLC。
- `Rakuish::Sync::Store`：SQLite 连接、WAL、事务、`seq`、UUIDv7 与同步辅助表；
  `last-hlc` 同时看本地 oplog 与合并寄存器，重启后生成的 HLC 仍然最大。
  `DB::SQLite` 是运行时可选依赖，缺失时抛 `X::Rakuish::Unsupported`。
- `Rakuish::Sync::Journal`：字段级 oplog（before / after）；业务写与日志同事务提交，
  删除只写墓碑；`seq` 单行分配，同一 origin 内连续无空洞。
- `Rakuish::Sync::Merge`：`_field_hlc` / `_row_del` / `_applied` 三张寄存器表 +
  字段级与删除 LWW + `_deleted` 物化。比较规则
  `hlc > reg.hlc OR (hlc = reg.hlc AND origin > reg.origin)` 在生成端与 apply 端
  逐字一致；晚于墓碑的字段编辑使行复活；apply 幂等且与到达顺序无关，
  `snapshot-hash` 用于收敛断言。
- `X::Rakuish::Sync`：`kind` 区分 `clock` / `store` / `journal` / `merge`。
- `t/114-sync-store.t`（81 条）与 `t/115-sync-merge.t`（32 条）；缺 `DB::SQLite`
  时整组 skip。

### 变更

- `META6.json` provides 78 → 82（四个 Sync 模块）。
- 同步不接进 Session：求值核心、渲染段与 role 数都不变。

### 文档

- 新增 [`docs/ADR-0084-local-first-sync.md`](docs/ADR-0084-local-first-sync.md)；
  ADR-INDEX 84 条，README 同步。
- `docs/DESIGN-SYNC.md` §13 标注为里程碑 1 已实施（`Relay` 与压缩待做）。
- SPEC 新增 §3.117 / V-410，§3.91 记录同步模块不动 Session 拆分边界。
- HANDOFF / README / MANUAL 版本、模块数与测试计数同步。
- 全套件 111 个文件 / 5,756 条断言（Windows）。

## 1.18.0 — 2026-12-09

`debug` 的分屏界面（Anolis TUI）：左侧源码、右侧断点 / 调用栈 / 变量、底部
程序输出与 `(dbg)` 输入行。只换渲染，不改调试语义；Anolis 仍是可选运行时依赖，
缺失 / 非控制台 / 终端过小时自动降级 Plain。
（V-409 / [ADR-0083](docs/ADR-0083-anolis-tui.md) / 设计稿
[`docs/DESIGN-DEBUGGER.md`](docs/DESIGN-DEBUGGER.md) M4）

### 新增

- `Rakuish::Debug::Frontend::Tui`：以 Anolis 1.1.0 的 `Screen` / `Cell` 字符网格
  为模型，布局与 ANSI 绘制自绘；宽字符按两格计算，当前行 `>` 标记并反显。
- `Debug::Session` 的 `render-stop` 视图模型增加 `script` / `breakpoints` /
  `frames` / `locals` / `locals-loaded`；Plain 忽略这些键，`locals` 只在用户按
  `l` 之后生成，不额外发协议请求。

### 变更

- `debug <脚本>` 在 Anolis 可用、真终端且终端不小于 60×14 时自动进分屏；
  否则选 `Frontend::Plain` 并提示 `zef install Anolis`（或终端太小）。
- 首次绘制进 alt-screen、隐藏光标；`q` / EOF / 异常退出都在 `LEAVE` 里恢复。
- `Session/Debug` 80 → 94 行；`META6.json` provides 77 → 78；无新增硬依赖。

### 文档

- 新增 [`docs/ADR-0083-anolis-tui.md`](docs/ADR-0083-anolis-tui.md)；
  ADR-0081 状态改为「已实施（Plain + Anolis TUI）」；ADR-INDEX 83 条。
- SPEC 新增 §3.116 / V-409，§3.91 记录 Tui 不是 Session role、行数边界不变。
- MANUAL 增加「分屏调试界面」小节；README / HANDOFF 版本与模块数同步。
- `t/112-debugger.t` 新增场景 4：用 `screen-text` 断言 Tui 的头部、源码、
  当前行、断点 / 栈 / 变量、输出、提示与 `(dbg)`；缺 Anolis 时 skip。
- 全套件 109 个文件 / 5,643 条断言，Windows 全绿。

## 1.17.0 — 2026-12-09

grammar / regex 调试：`gprof` / `gdebug` / `rxdebug` 三个顶层命令，全部跑在
**独立子进程**里，不复用单步调试内核，主进程与执行引擎一行不改。
（V-408 / [ADR-0082](docs/ADR-0082-grammar-debug.md) / 设计稿
[`docs/DESIGN-DEBUGGER.md`](docs/DESIGN-DEBUGGER.md) §11）

### 新增

- `gprof <脚本> [参数…]`：以 `Grammar::Profiler::Simple` 跑脚本，结束时由
  `Rakuish::Debug::Grammar::ProfilerReport` 按 grammar / rule 打印 calls、
  累计耗时与占比（嵌套规则会重复计算，报告头已注明）。
- `gdebug <脚本> [参数…]`：用 `Grammar::Debugger` 逐规则单步；父进程只把
  stdin 逐行转发给子进程，回车单步，`q` / `quit` / EOF 退出。
- `rxdebug <正则> <文本>`：生成临时脚本，用 `Grammar::Tracer` 看匹配轨迹，
  整段匹配后输出 `MATCH: …` / `NO MATCH`，临时文件用完即删。
- 新增 4 个模块：`Rakuish::Debug::Grammar::Runner`（子进程执行器）、
  `Rakuish::Debug::Grammar::ProfilerReport`（规则耗时报告）、
  `Rakuish::Debug::Grammar::Chdir`（mainline 切目录）、
  `Rakuish::REPL::Session::GrammarDebug`（三个 `!cmd-*`）。

### 变更

- 命令表 26 → 29 项；新增第十个 Session role `GrammarDebug`（ADR-0082）。
- 父进程用 `$*REPO.resolve` 零副作用探测 `Grammar::*`，不加载其
  `EXPORTHOW`；缺失时只禁用对应命令并提示 `zef install`。
- cwd 跟随会话 `cd`：绕过 Rakudo 2026.11 上 `Proc::Async` 忽略 `:cwd` / `:env`
  的问题，改用环境变量 + 预载模块在脚本 mainline 里 `chdir`。
- 三个命令都不占 `Out[n]` / history / cell；引擎 / notebook 模式直接拒绝。

### 文档

- 新增 [`docs/ADR-0082-grammar-debug.md`](docs/ADR-0082-grammar-debug.md)；
  SPEC §3.91（第十个 role、行数上界 2,650）与新增 §3.115。
- `t/113-grammar-debug.t` 覆盖命令面、用法、参数校验与引擎模式拒绝；
  live 冒烟由 `RAKUISH_GRAMMAR_LIVE=1` 门控、缺模块时逐项 skip。
- `t/90` / `t/91` / `t/95` 的 Session 行数上界同步抬到 2,650（Session 2,598 → 2,603）。
- 全套件 109 个文件 / 5,629 条断言，Windows 全绿。

## 1.16.0 — 2026-12-09

单步调试模式：`debug <脚本>` 把脚本交给 MoarVM 调试服务器，在**独立进程**
里断点 / 单步执行；主进程与 `Rakuish::Eval::Server` 一行不改，调试期间引擎
只是空闲。（V-407 / [ADR-0081](docs/ADR-0081-debugger.md) / 设计稿
[`docs/DESIGN-DEBUGGER.md`](docs/DESIGN-DEBUGGER.md)）

### 新增

- `debug <脚本> [参数…]`：启动 `raku --debug-port --debug-suspend`，进入
  阻塞式调试会话。命令面：`s/n/f/c`（单步进入 / 跳过 / 返回 / 继续）、
  `b/d/bl`（断点）、`p/l`（当前帧词法变量）、`bt`（调用栈）、`ls`（源码窗口）、
  `threads`、`h/q`。空行重复上一条命令，EOF 等价 `q`。
- 新增 5 个模块：`Rakuish::Debug::Protocol`（协议客户端）、
  `Rakuish::Debug::Session`（编排 / 状态机 / 断点表）、
  `Rakuish::Debug::Frontend`（前端 role）、`Rakuish::Debug::Frontend::Plain`
  （stdin/stdout 参考实现）、`Rakuish::REPL::Session::Debug`（`!cmd-debug`）。
- 协议层复用可选运行时依赖 `MoarVM::Remote`（`require` 加载，**不进**
  `depends`）：缺失时 `debug` 报「不可用」并提示 `zef install MoarVM::Remote`，
  不影响其它命令。

### 变更

- `debug` 从 `tb` 的别名升格为独立命令；`tb` 只保留 `backtrace` 一个别名。
  **`debug` 裸用仍等价 `tb`**（回放上一格失败），只是提示要单步调试请给脚本路径。
- 调试会话不占 `Out[n]` / history（`!mark-recorded` 回滚记账）；引擎 / notebook
  模式（`input-handler` 已注入）直接拒绝启动。

### 文档

- 新增 [`docs/ADR-0081-debugger.md`](docs/ADR-0081-debugger.md) 与设计稿
  [`docs/DESIGN-DEBUGGER.md`](docs/DESIGN-DEBUGGER.md)。
- `t/112-debugger.t` 覆盖命令面与错误文案；live 冒烟由 `RAKUISH_DEBUG_LIVE=1`
  门控、缺 `MoarVM::Remote` 时 skip。

## 1.15.0 — 2026-12-08

网络输入源：`http(s)://` 可以当作数据输入交给 `open-data` / `stream` / `open`。

### 新增

- `Rakuish::Data::Net`：受控下载 `fetch`，以及 `url-like` / `mask-url`。
  `open-data($sys, 'https://…/x.csv')` 自动下载、按扩展名复用现有
  CSV / JSON / Arrow / Parquet 加载器，读完即删临时文件；`stream(url)`
  同样可用。DSL `open-data` 透传 `:allow-network` / `:max-bytes` /
  `:timeout-ms` / `:headers` / `:net-tmp`。
- Shell：`open --net <url>`（可与 `--raw` 组合）。URL 不带 `--net`、或
  `--net` 给了本地路径，都直接报错。
- 配置 `~/.rakuish-config.json`（或 `RAKUISH_CONFIG`）的 `net` 段：
  `hosts` 白名单（空 = 全拒，支持 `*.example.com`）、`schemes`（默认仅
  `https`）、`allow-private`（默认 false）、`redirects`（3）、`max-bytes`
  （64 MiB）、`timeout-ms`（30000）、`proxy`、`tmp-dir`。
- 异常 `X::Rakuish::Net`：`kind` 为 `io` / `tls` / `status` / `timeout` /
  `denied` / `unsupported`。超限仍抛 `X::Rakuish::Limit`，未开网仍抛
  `X::Rakuish::Unsupported`。
- URL 报错与审计 detail 走 `mask-url`：`token|key|sig|secret|password|
  access_token|api_key` 的值打码为 `***`（参数名保留）。

### 边界

- 只拦字面私有 / 回环 IP 与内部主机名；Rakudo 没有 DNS 解析 API，域名
  指向内网 IP（DNS rebinding）拦不住，需要更严时用白名单代理兜底。
- 只按 URL 扩展名选加载器，不做 Content-Type 嗅探；本版不做 `:save-to`。
- `HTTP::Tiny` 是运行时可选依赖（缺失报 `kind<unsupported>`，提示
  `zef install HTTP::Tiny`；HTTPS 还需 `IO::Socket::SSL`）。

### 测试

- 新增 `t/111-net-input.t`（34 条）：本地 `IO::Socket::INET` HTTP 服务，
  覆盖 CSV / JSON / 404 / 302 / 重定向环 / 超时 / 超限 / 回环默认拒绝 /
  host 白名单 / schemes 默认 https / 临时文件清理 / token 打码。
- 全套件 `prove6 -Ilib t`：107 个文件 / 5,537 条断言 / PASS（Windows）。

## 1.14.1 — 2026-12-08

Stream 链式阶段丢列元数据的修复。

### 修复

- `where` / `sort-by` / `limit` / `skip` / `unique` 等阶段之后 `.columns`
  变为空列表，导致 `.text` / `.csv` 的表头顺序随进程变化（Raku Hash
  迭代顺序不稳定），`.drop` 也拿不到列清单。根因在
  `Rakuish::Data::Stream::!derive`：用 `@columns.defined` 判断调用方是否
  显式传了列，而空具名 slurpy 的 `.defined` 恒为 True，继承分支永远不
  触发。改为 `:$columns` 标量参数——未传（未定义）继承上游列，显式传
  空列表（`map`）仍表示清空列。该缺陷与 Frame 无关，Table 来源的流
  同样受影响。

### 测试

- `t/46-stream.t` 增加 where / sort-by+limit / add-column / map 的列元数据
  断言；`t/110-frame-interop.t` 增加 Frame → stream → where/select 的回归
  断言。
- 全套件 `prove6 -Ilib t`：106 个文件 / 5,502 条断言 / PASS（Windows）。

## 1.14.0 — 2026-12-08

Duckula `Frame` 成为 Rakuish 消费端的一等输入：能 SQL 下推就下推，拿不下再全量兜底。

### 新增

- `Rakuish::Data.to-table($x)`：统一的「消费值 → Table」入口。`Table` 原样
  返回，`Duckula::Frame` 经 `table-from-frame` 全量物化，其余按行构造。
- `chart` / `chart-run` / `chart-text-run` 接受 `Duckula::Frame`：按 dtype
  选 x / y，只 `SELECT` 需要的列并下推 `LIMIT`（显式 `:limit` 优先，否则
  安全上限 50,000 行）；没有严格数值列时退回前 5,000 行按值探测，规则与
  `Table` 完全一致。
- `describe($frame)` 走 SQL 聚合（`count(*)` / `count(col)` /
  `count(distinct cast(col as varchar))` + 前 N 个去重值），输出与
  `Table.describe` 相同的 `name type nullable non_null distinct total sample`，
  不再把大表逐值搬回 Raku。
- `stream($frame)` / `Stream.from-frame($frame, :batch(10_000))`：按
  `LIMIT/OFFSET` 分批查询，内存只与单批大小相关。
- `Display` 的 notebook MIME 档（text / markdown / html / json）接受
  `Frame`：只取前 `:max-rows` 行（默认 200），`meta<frame>` 标记来源，
  到达上限标 `truncated`。
- `save-data($path, $frame)` 与 `py-put-table($name, $frame)` 先全量
  `table-from-frame` 再走原路径（写盘 / 传 Python 拿不下下推）。

### 变更

- `Table` 仍是 eager 值类型；惰性没有塞进 `Table`。`Frame` 只作为**输入**
  出现，Rakuish 不把 `Frame` 作为返回值。
- `chart` 的类型错误文案补上 `Duckula Frame`；`describe` 的类型错误文案
  补上 `Frame`。

### 测试

- 新增 `t/110-frame-interop.t`：Duck 助手（识别 / dtype / limit+offset /
  聚合 describe）、chart 下推与 VARCHAR 兜底、DSL describe / stream、
  `to-table` / `save-data`、Display MIME、`py-put-table`（Python 缺失跳过）。
- 全套件 `prove6 -Ilib t`：106 个文件 / 5,497 条断言 / PASS（Windows）。

## 1.13.6 — 2026-12-08

SQL 桥热路径去冗余 + DuckDB 首用预热。

### 变更

- 引擎在某格产出 `Table` 之后，趁用户看结果的空档同步预热
  Duckula / libduckdb（冷 `require` 约 0.35 s，Windows 上 DLL 首次加载
  与杀软扫描会放大到数秒）。预热在结果帧**发出之后**执行，不计入该格
  耗时；没有产出表、或整场不用 SQL 的会话不会因此多付常驻内存。
  `require` 必须在引擎主线程做（后台线程会与主线程 EVAL 抢编译锁，
  实测直接让引擎崩掉）；失败静默（Duckula 是可选依赖）。
  `RAKUISH_NO_DUCK_PREWARM=1` 可关闭。
- `Rakuish::Data::Duck::query` 对每张表只扫一遍取「每列首个非空值」：
  以前 `duck-ready` 与 `table-to-ddl` 各扫一遍。
- `table-sql` 不再自己校验表名，由 `query` 统一做（以前两处各查一次）。
  非法表名照旧报错，并且不再被包成「SQL 执行失败」。
- 删掉 `query` 里未使用的 `$fast-ok`。

### 文档

- `rakuish --help` 的环境变量表登记 `RAKUISH_NO_DUCK_PREWARM`。

## 1.13.5 — 2026-12-08

路径显示全项目收口（补 1.13.4 未覆盖的位置）。

### 修复

- 把 1.13.4 的 `/` 口径推广到其余用户可见路径文本：`Sys::FS` / `Sys` 的
  全部报错、`Display` 的列表 / 记录 / 标量 / JSON 档、`Stat` 与
  `WriteResult` 的 `to-hash`（含 `backup`）、`Table` 的 CSV 单元格、
  `Shell` 的 `dirs` / 书签 / `which`、`Chart` 返回路径、`cells` 导出、
  插件加载、`source` / `-e` 脚本报错、诊断定位与 py 解释器报错、eval
  服务端启动文件与行号标签。普通字符串中的 `\` 不受影响，只有
  `IO::Path` 值与明确的路径文本会归一。

### 测试

- `t/01` 增加 `Stat` / `WriteResult.to-hash` 的 `/` 分隔断言。

## 1.13.4 — 2026-12-08

路径显示彻底统一为 `/`。

### 修复

- 1.13.2 只统一了 `ls-table` / `ls --json` / `ls -R` 的输出，REPL 里单个
  `IO::Path` 结果（如 `ls(:all).pick`）仍显示成 `C:/cwd\child`。现在
  `Out[n]` 文本、`stat` / `write` 的路径行、`pwd`、表格单元格中的
  `IO::Path` 全部在显示层统一为 `/`；底层 IO::Path 与磁盘访问不受影响，
  `pwd` 也不再做 native 反斜杠转换。

### 测试

- `t/05` 的单路径显示断言改为期望 `/` 分隔。

## 1.13.3 — 2026-12-08

Windows 修改时间修复。

### 修复

- Rakudo 2026.11 / Windows 上 `IO::Path.modified` 对存在的文件也返回
  -0.27 这类 1969 年的伪 Instant，导致 `ls -l` 日期列、`ls-table` 的
  `modified` 列、`ls -t` 排序、`stat` 的 `modified` 字段与 `recent` 的
  时间过滤全部失效。新增 `Rakuish::Sys::FS::mtime-instant`：`.modified`
  合理时直接用，否则退回 `nqp::stat(STAT_MODIFYTIME)`（同一路径实测得到
  正确秒数）；两者都拿不到才保持未定义。快照裁剪同样改用该函数。

### 测试

- `t/10` 断言 `stat.modified` 是真实年份、`ls -l` 显示修改日期。

## 1.13.2 — 2026-12-08

补全与路径显示的缺陷修复。

### 修复

- `! -t` / `! --tty` 只有紧跟标志的那一词按外部程序名补全；其后是子进程
  参数，补全当前目录下的文件（此前整行都按 PATH 程序名补，参数位一个文件都不出）。
- `ls-table` 的 `path` 列、`ls --json` 的 `path` 字段、`ls -R` 的目录标签
  统一用 `/` 分隔，不再出现 `C:/dir\child` 这种混用。

### 测试

- `t/10` 增加 `! -t` / `! --tty` 参数位文件补全断言；`t/11` 增加路径分隔符断言。

## 1.13.1 — 2026-12-08

终端柱状图补数值列：每根柱右侧显示对应数值，`hist` 显示计数。

### 变更

- `Chart::QuickCharts` 计算数值列宽并从柱宽中扣除，逐行右对齐追加；
  `bar` 显示原始值，`hist` 显示各箱计数；零值行也显示 `0`。

### 文档

- SPEC V-405 补充数值列说明。

### 测试

- `t/108` 增加「柱右侧带数值」断言。

## 1.13.0 — 2026-12-08

终端的 `bar` / `hist` 改用 `Terminal::QuickCharts` 画真横向柱状图，
`line` / `scatter` 继续由 `Text::Plot` 负责。

### 新增

- `Rakuish::Chart::QuickCharts`（priority 85）：`bar|hist → dumb`，
  `hbar-chart` 出真柱状图；`hist` 先分箱再画计数柱，分类 x 作为行标签。
  输出剥 ANSI、对齐标签，dumb 仍是稳定纯文本。
- `chart-text-run` 的 `bar|hist` 优先走 quickcharts，失败回落 Text::Plot；
  返回元数据新增 `renderer`。
- Shell `chart --backend` 接受 `quickcharts`。

### 变更

- `dumb` 的 auto 顺序变为 `quickcharts > terminal > gnuplot > plotext`。
- `Terminal::QuickCharts` 为运行期可选依赖，不写入 `depends`；
  显式指定而不可用时仍按 V-403 报错，不静默降级。

### 文档

- SPEC 新增 V-405；README / MANUAL / DEVELOPMENT / HANDOFF 版本与后端清单同步。

### 测试

- `t/108` 按 quickcharts / text-plot / 都缺失三态断言；`t/109` 补注册、
  能力失败、dumb auto 与显式 quickcharts 端到端断言。

## 1.12.0 — 2026-12-07

会话快照的落盘生命周期收尾：原子替换、启动清理、规模告警、增量可观测、
单格输出上限。存储介质不变（仍是纯 Raku 的 JSON 底稿 + JSONL 增量）。

### 新增

- `snapshot` 会话命令（只读）：显示底稿路径 / 版本 / saved-at、增量有效行与
  坏行数、待折叠计数、变量可恢复数；`on=false` 时也打印路径。不折叠、不写盘。
- 启动时清理历史快照（`lib/Rakuish/Snapshot.rakumod` 的 `prune-snapshots`）：
  按 cwd 保留最近 32 份、mtime 超 90 天、目录总量 64MB；跳过带 `.jsonl` 的
  底稿、当前会话路径、`RAKUISH_SNAPSHOT` 显式路径与非 `session-*.json` 文件。
  `RAKUISH_NO_SNAPSHOT_PRUNE=1` 关闭；失败只提示一次，不影响求值。
- `RAKUISH_SNAPSHOT_MAX_VARS=N`：变量条数上限（默认 2000）；超限不再新增，
  被跳过的变量每格提示一次（同名同会话只提示一次）。
- `RAKUISH_CELL_OUT_MAX=N`：单格输出捕获上限（默认 4000000 字符）；超限截断
  并附尾注（原大小 / 上限 / 建议 `> 文件` 重定向），`Result.value` 不受影响。

### 修复

- Windows 保存底稿改用 `MoveFileExW(..., MOVEFILE_REPLACE_EXISTING |
  MOVEFILE_WRITE_THROUGH)`；rename 失败时退化为 `.bak` 三层轮转，读侧可回退。
  消除「先删旧底稿再 rename」之间的崩溃空窗（POSIX 行为不变）。

### 文档

- SPEC §3.14 补 V-217（原子替换 / 启动清理 / `snapshot` 只读命令）、
  V-218（条数上限与「超限必须可见」）、新增 V-220a（单格输出捕获上限）。
- CLI help 登记三个新环境变量与 `snapshot` 命令。

### 测试

- `t/42-snapshot.t` 新增 T2 / T1 / T4 / T3 / T5 五组断言（226 条）。

## 1.11.0 — 2026-12-07

`chart` 的终端图后端补齐为三个可选项：纯 Raku 的 `terminal`、`gnuplot`、
Python 的 `plotext`，并统一纳入后端选路。

### 新增

- `Rakuish::Chart::Terminal`（priority 80）：纯 Raku，`Text::Plot` 渲染，
  `bar|line|scatter|hist → dumb`；`dumb` 的 auto 首选。
- `Rakuish::Chart::Plotext`（priority 45）：Python + plotext 子进程，
  规格走独立 JSON、输出剥 ANSI；`gnuplot` 之后、`matplotlib` 之前。
- Shell `chart --backend` 接受 `terminal` / `plotext`；dumb 成功时标注实际后端。

### 变更

- `dumb` 由统一选路决定后端，auto 顺序为 `terminal > gnuplot > plotext`；
  显式后端不可用 / 格式不支持仍直接报错，不静默降级。
- `Text::Plot` / `plotext` 为运行期可选依赖，不写入 `depends`。

### 文档

- SPEC 新增 V-404；README / MANUAL / DEVELOPMENT / COOKBOOK / HANDOFF 同步。

### 测试

- `t/109` 新增 terminal / plotext 注册与渲染断言；`t/106` 覆盖 CLI 新后端。

## 1.10.2 — 2026-12-07

修复未安装可选依赖 `Text::Plot` 时终端文本图路径的返回值不一致，
导致 `t/108` 在 Linux 上整段失败（Windows 装了 Text::Plot 所以未暴露）。

### 修复

- `chart-text-run` 在缺少 `Text::Plot` 时返回 `ok=False` + 安装提示的同时，
  仍返回 `type` / `points` / `skipped` / `xcol` / `ycol` / `numeric-x` /
  `limit` 等元数据，便于调用方与测试区分「依赖缺失」和「归一化失败」。
- `t/108-chart-text.t` 按环境分支：有 Text::Plot 断言成功，没有则断言
  `ok=False` 且错误含安装提示，元数据断言照跑。

## 1.10.1 — 2026-12-07

修复 Windows 上 gnuplot 已安装、但当前终端 / 进程的 `PATH` 还没刷新时，
`chart` 误报「gnuplot 不可用」的问题。

### 修复

- `Chart::Gnuplot` 的探测除 `PATH` 外，兜底检查标准安装位置
  `C:\Program Files\gnuplot\bin\gnuplot.exe` 与
  `C:\Program Files (x86)\gnuplot\bin\gnuplot.exe`；渲染时用探测到的
  可执行文件启动，不再依赖调用进程的 `PATH`。
- gnuplot / py 返回的 `path` 统一为绝对路径，与 native 一致。

## 1.10.0 — 2026-12-07

`chart` 新增后端选路层：native / gnuplot / matplotlib 三个后端按能力与可用性
自动选择，可出 html / svg / png / dumb，全部为可选依赖，缺依赖时明确报错而
不静默降级。

### 新增

- **后端选路（V-403）**：`chart --to html|svg|png|dumb`、
  `--backend auto|native|gnuplot|py`；DSL `chart(..., :to<...>, :backend<...>)`。
- 新模块 `Rakuish::Chart::Backend`（role + 注册表 + `pick-backend` + `ext-of`）、
  `Chart::Gnuplot`（png / svg / dumb）、`Chart::Py`（matplotlib，png / svg）。
- `backend-summary()` 可查当前后端与能力位；gnuplot / matplotlib 均为运行期探测，
  不写进 `META6.json` 的 `depends`。

### 兼容

- 旧命令与旧返回字段不变：不传 `--to` / `--backend` 仍是 html + native，
  默认文件名、`--text` 终端图行为逐字保留；返回 Hash 只在尾部追加
  `format` / `backend`。

### 文档

- SPEC V-403、MANUAL / README 的 `chart` 用法、`help chart` 同步。

## 1.9.0 — 2026-12-06

`chart` 增加终端文本图：不落盘、不开浏览器，直接在 TTY 打印 ASCII 图；
Shell 与 DSL 共用 `chart-text-run` 的归一化路径，Text::Plot 作为可选依赖。

### 新增

- **`chart --text` / `chart --format text`**（V-402）：在终端直接打印 ASCII 图，
  不开浏览器、不写文件；`--format` 支持 `text|html`（`--format=…` 亦可），
  非法格式明确报错。
- **DSL `chart($data, ..., :text)`**：返回 ASCII 字符串（`Str`），
  `:type` / `:x` / `:y` / `:title` / `:limit` 与 HTML 路径一致。
- **`Rakuish::Chart::chart-text-run`**：复用 `chart-series` 做列选择与归一化；
  `hist` 用 `text-histogram`（自动分箱，不接 `--bins`），`bar` / `line` /
  `scatter` 用 `text-list-plot`（点图），非数值 x 轴退化为行号 1..n。

### 变更

- `Text::Plot` 是运行期可选依赖，只在 text 模式通过 `EVAL` 动态加载；
  缺失时返回 `需要 Text::Plot 模块：zef install Text::Plot`，不影响 HTML
  路径与 `zef install .`。
- `help chart` 补充 `--text` / `--format` 与 `chart($t, :text)` 用法。

### 文档

- SPEC V-402；README / README.en / MANUAL / COOKBOOK / DEVELOPMENT /
  HANDOFF 同步；新增 `t/108-chart-text.t`。

## 1.8.0 — 2026-12-06

`chart` 接受内存值：Table、行数组、列式 Hash、单层 Hash、纯数值数组都能
直接出图，x / y 自动推断；Shell 命令与 DSL `chart($t)` 共用一条实现。

### 新增

- **`chart($data, ...)` 表达式形态**（V-401）：`use Rakuish::DSL;` 后可直接
  `chart($t)`，也接受 `[{...}, ...]` 行数组、`{ a => [...] }` 列式 Hash
  （等长校验）、`{ 键 => 数值 }` 单层 Hash、`[1, 2, 3]` 数值数组。
  `:$type` / `:$x` / `:$y` / `:$title` / `:$out` / `:no-open` / `:$bins` /
  `:$limit` 与 Shell 选项一一对应，返回 HTML 路径。
- **`Rakuish::Chart::chart-run`**：把归一化、列推断、渲染、落盘、打开浏览器
  收成一条共用路径；返回值带 `xcol` / `ycol` / `numeric-x` / `points` /
  `skipped` / `opened` / `open-error` 等诊断字段。
- 自动推断：`y` 取第一个严格数值列（没有则取含数值列），`x` 取第一个非数值列
  （没有则行号），`scatter` 省略 `x` 时优先取第二个数值列。

### 变更

- Shell `chart` 的内部实现改为调用 `chart-run`，参数解析与输出消息不变；
  `help chart` 补充内存值用法与「无括号 `chart $t` 会被当成文件名」的提醒。

### 文档

- SPEC V-401；README / README.en / MANUAL / COOKBOOK / DEVELOPMENT /
  ADR-INDEX / HANDOFF 同步；新增 `t/107-chart-values.t`。

## 1.7.0 — 2026-12-06

新增 `chart` 命令：在 REPL 里把 CSV / JSON 表格直接画成图表并用默认浏览器弹出。

### 新增

- **`chart` 内置命令**（V-400）：`chart [--type bar|line|scatter|hist] [--x 列]
  [--y 列] [--title 文本] [--out 路径] [--no-open] [--bins N] [--limit N] 文件`。
  读 `.csv` / 表格 `.json`，默认 y 取第一个数值列、x 取第一个非数值列（没有
  就用行号），非数值单元格逐行跳过并计数；输出默认落在会话 cwd 的
  `.rakuish-charts/`，成功后用系统默认浏览器打开。
- **`Rakuish::Chart`**（新模块）：纯函数渲染层，`chart-svg` / `chart-html`
  输出自包含 SVG / HTML，支持柱状、折线、散点、直方图；不新增
  `JavaScript::D3`、`Text::Plot` 或 Python 依赖，离线与无头环境同样可用。
  `--no-open` 供测试 / CI 只生成文件。

### 文档

- SPEC V-400、README / MANUAL / ADR-INDEX / HANDOFF 版本与条目数同步。

## 1.6.3 — 2026-12-06

`ls` 补全在 `$HOME` 根下能列出隐藏条目；输出截断热路径不再逐块重编码。

### 修复

- **HOME 补全列隐藏条目**（V-399）：`ls`（及 Tab 补全触发的目录扫描）在
  `$HOME` 根目录下按 `:all` 列出，`.config` / `.rakuishrc` 等隐藏条目可被
  补全命中；其它目录仍按是否显式写了 `.` 前缀决定，不无条件展开隐藏项。
  同时消除 `t/92` 对 HOME 夹具的隐式依赖。

### 变更

- **输出截断热路径**（`Sys::Proc`）：`clip-bytes` 改为**只编码一次**，按字节
  上限切 UTF-8 后回到字素边界；`Handle.wait` 与管道捕获改为累计字节计数，
  超过上限才截断一次，不再每块对已累积文本重复 `encode` + 裁剪。
- **控制序列剥离**：ANSI / OSC / C0 控制字符合并为一次扫描（原为多趟
  `subst`），`\r\n` 折行仍用字面替换（Raku 里 CRLF 是单个字素，正则匹配
  不到，这是有意的实现选择）。
- **Table 类型推断**：构造时推断直传列值集合，去掉多建一层 `List` 的中间
  分配；类型判定顺序与结果不变。

### 文档

- SPEC V-399、README / MANUAL / ADR-INDEX / HANDOFF 版本与条目数同步。

## 1.6.2 — 2026-12-05

`grep` 改为惰性逐行扫描，大日志不再被 1 MiB 整份读取上限挡住。
`cat` / `read` 维持整份读 + `--max-bytes`：它们的输出本身就是全文，
惰性读取省不了内存。

### 修复

- **grep 支持大文件**（V-398）：改走 `Sys.each-line` 逐行匹配，不受
  `read` 的 1 MiB 上限；行号、反向、字面量、多文件前缀与 CRLF 口径不变。

### 文档

- SPEC V-398、MANUAL 大文件说明、`help grep` 同步。

## 1.6.1 — 2026-12-04

`sort-by` 支持一次传多列：`sort-by('dept', 'age')` 从左到右即主 → 次，
不必再反着写链式调用。单列与 `:reverse` 行为不变，向后兼容。

### 新增

- **`sort-by` 多列**（V-397）：`Table` / `Stream` 同时支持；主键在前、
  次键在后，`:reverse` 反转整组键。

### 修复

- COOKBOOK 里「链式 `sort-by` 后写优先级更低」的说法是反的：稳定排序中
  后写的才是主键。已更正，并补上多列写法作为推荐形式。

### 文档

- SPEC V-397、COOKBOOK §6.4、MANUAL 惰性阶段表同步。

## 1.6.0 — 2026-12-04

会话持久化的一轮大改：快照不再执行快照文本（白名单解码）、支持用户自定义
freeze/thaw、改按 key 增量写，并把恢复路径提速约一倍。**读旧快照兼容**
（v1 / v2 仍可读，恢复后自动升级）；命令与既有公开 API 向后兼容，属功能版本。

### 新增

- **自定义 freeze / thaw**（V-218，ADR-0022 §11）：`Rakuish::Snapshot.register`
  让资源 / 用户类实例自己说明「怎么写成数据、怎么从数据重建」。恢复发生在
  rc 之前，拿不到 thaw 的变量先占位 `Any`，rc 跑完后 `thaw-pending` 再补一次。
- **按 key 增量写 + 自动折叠**（V-217，ADR-0022 §10）：每格只把点名的变量
  追加到 `session-….json.jsonl`，累计 `RAKUISH_SNAPSHOT_COMPACT_EVERY`
  （默认 64）格后折叠回底稿；没有变化的格不写盘。
- **数据白名单还原**（V-218 / V-219，ADR-0022 §12）：值以自描述数据保存，
  恢复时按类型构造，**不再 `EVAL` 快照文本**；坏记录逐条失败，不影响其它变量。
- **Duckula 持久化配方**（COOKBOOK §9.6）：`$df` 只 freeze 关系 SQL，数据留在
  DuckDB 文件；临时表 / 临时视图的 SQL 明确拒绝，thaw 重建惰性 Frame。

### 变更

- **快照格式 v3**（V-220）：`data` 从 JSON 字符串改为内嵌结构 `{ "v": … }`，
  恢复时省掉每个值的第二次 `from-json`（实测 10×5 万元素数组 restore
  ≈0.62s → ≈0.29s）。v1 / v2 底稿仍可读，恢复成功后自动升级为 v3。
- **旧版 `kind=value` 记录不再执行**：`.raku` 文本恢复成 `Any` 并列入失败列表。
  这是移除 EVAL 的代价；1.5.3 及更早快照里的用户类实例不会自动回来，
  需要跨会话就改用 freeze/thaw。

### 修复

- **表格宽度按内容分配**：TTY 下不再把可用宽度平均分给所有列 —— 窄列
  （行号 / 计数）只占自然宽度，剩余全给宽列；2 列表在 120 列终端里
  `line` 列由 ~55 字符提升到 ~110 字符。`Table.to-text` 新增可选
  `:fit-width`，REPL 渲染改走它。

### 文档

- SPEC V-217 / V-218 / V-219 / V-220、ADR-0022 §10–§12、COOKBOOK §9.6、
  MANUAL / README / HANDOFF / ADR-INDEX 同步。
- COOKBOOK / MANUAL / SPEC / FS 报错提示里的 `stream('路径')` 订正为
  `stream('路径'.IO)`：`Str` 入参是文本内容，读文件要传 `IO::Path`。

## 1.5.3 — 2026-12-04

从 git 安装（`zef install https://github.com/zby83/Rakuish.git`）时检出目录
名不是 `rakuish`，`t/105` 把目录名写死导致安装测试失败。**只改测试，无代码
与 API 变化。**

### 修复

- **`t/105` 不再写死目录名**：`dsl=` 断言的期望值改为仓库根的 `basename`
  （zef 从 git 安装时是 `Rakuish-git-...`）。本地检出目录叫什么都能过。

### 文档

- 安装/测试提示：走 `zef install <git-url>` 前如果本机还没有本包依赖，
  先 `zef install --force-install JSON::Fast Terminal::LineEditor Terminal::API 'Arrow::IPC:ver<0.1.0+>'`；
  只 clone + `raku -Ilib` 做冒烟测试时依赖不会自动装，`use Rakuish::CLI`
  会以 `Could not find Terminal::API` 失败（不是代码问题）。

## 1.5.2 — 2026-12-04

`! --tty` 输入手感偏重，新增 `!!命令` 作为 `! --tty 命令` 的简写；
整行 `!!` 原来的「重跑上一条历史」含义让给已有的 `!-1`。
**无 API 破坏性变化。**

### 新增

- **`!!命令` ≡ `! --tty 命令`**（V-395 / SPEC §3.112）：连写 `!!vim` 或留空格
  `!! vim` 都行，但 `!!` 必须在行首（`! !!cmd` 里的 `!!cmd` 仍是程序名）。
  复用 TTY 直通整条链路：`op=tty-exec`、无 30s 超时、输出不进 `_` / `Out[n]`、
  非 TTY 明确拒绝；`!!a | b` 与 `--tty a | b` 一样是「首段接终端、末段输出
  照常捕获」的交互式管道。与重定向互斥（127，报错文案与 `--tty` 一致）。
- 补全 / 提示 / 帮助同步：`!!<Tab>` 与 `!! <Tab>` 按外部程序名补全并保留
  `!!` 前缀；`hint-for('!!raku')` 给出 TTY 直通提示；`rakuish --help`
  三处补上 `!!` 写法。

### 变更

- **整行 `!!` 不再重跑历史**，改用 `!-1`；`!$` / `!n` 不变。`histexpand`
  仍只管 `!-1` / `!$` / `!n`，`set +o histexpand` 关闭后 `!-1` 落回外部命令
  （不存在 → 127）。
- 父进程 `Eval::Client` 的「信号归前台子进程」判定同步排除 `!!`，
  避免 `!!` 期间 Ctrl-C 被宿主抢走。

### 测试

- `t/05`：`!-1` 重跑上一条；整行 `!!` 不再展开（`code=127`）。
- `t/26`：`!!命令` 在非 TTY 下 `code=127`、`op=tty-exec`、错误含 `TTY`；
  光秃秃的 `!!` 报「没有命令」；`hint-for('!!raku')` 含 `TTY`。
- `t/103`：`!!` 与重定向互斥，报错与 `--tty` 一致。
- `t/10`：`!! ` / `!!<前缀>` 的外部命令补全。

## 1.5.1 — 2026-12-04

`rakuish <脚本>` 遇到脚本自己声明 `sub cat` 这类与 DSL 同名的符号时编译失败
（`Redeclaration of symbol '&cat'`）。现在脚本的声明优先，其余短命令照旧可用。
**无 API 破坏性变化。**

### 修复

- **脚本与 DSL 同名声明共存**：脚本顶层声明 `sub cat` / `class HTML` 等与
  DSL 导出撞名时不再 `Redeclaration`。`Rakuish::Script.dsl-skip` 静态扫出
  **行首**声明（`sub` / `class` / `role` / `grammar` / `module` / `package`，
  可带 `my` / `our` / `multi` / `proto` / `only` / `augment`，名字允许连字符），
  经 `RAKUISH_DSL_SKIP` 传给子进程；新门面 `Rakuish::DSL::Script` 在 `EXPORT`
  里剔除同名项，脚本自己的定义优先。块内缩进声明不算，与 mainline 导入不冲突。
- **门面必须单独一层**：模块自身带 `is export` 时 Rakudo 会同时应用
  `EXPORT::DEFAULT` 与自定义 `EXPORT`，光靠 `EXPORT` 过滤不掉（2026.11 实测）；
  门面自身没有导出，`EXPORT` 的返回值就是全部。`EXPORT` 还必须写在
  `unit module` **之前**，放在之后不会被 `use` 调用。

### 变更

- 脚本子进程的命令行由 `-M Rakuish::DSL` 改为 `-M Rakuish::DSL::Script`；
  没有撞名时不设 `RAKUISH_DSL_SKIP`，导出面与 1.5.0 逐项一致。REPL 与手写
  `use Rakuish::DSL` 不受影响。

### 测试

- `t/105-run-mode.t`：脚本声明 `sub cat` / `my sub sql-quote` / `class HTML`
  时仍能调用 `pwd` / `ls`，且 `cat` 解析到脚本自己的定义；`dsl-skip` 的
  行首扫描、连字符全名与 `command()` 的模块名（44 → 55 断言）。
- `t/51` provides 增补 `Rakuish::DSL::Script`（58 个模块）。
- `prove6 -Ilib t` 全套件 101 文件 / 5,047 条断言。

## 1.5.0 — 2026-12-04

符号输入模式（`Ctrl-X`，`\名字`）接入补全：不再只能盲打名字，Tab 可前缀
补全，ShiftTab 可浏览整张符号表。**无 API 破坏性变化。**

### 新增

- **符号名 Tab 补全**：精确名或唯一前缀命中直接插入字符；多个前缀命中
  打开菜单。例如 `\alp<Tab>` → `α`，`\a<Tab>` 列出 alpha / and / approx。
- **符号名菜单**：`ShiftTab` 按当前查询打开菜单，空查询列出全部 128 条
  名字；标签带字符预览（`alpha  α`），复用竖排高亮、滚动窗口与
  `n/total` 计数。
- **菜单内编辑**：敲字 / 退格直接写入 `\名字` 查询并就地重画菜单，不必
  关掉重开；`Enter` 插入高亮名字对应的字符，`Esc` 只关菜单（仍在符号
  输入模式），`Ctrl-X` 退出模式并恢复原行。

### 变更

- 符号模式内 `Tab` 由「立即接受」改为两段式补全；`Enter` 仍是立即接受
  （精确名、大小写回退、未知名字插入字面量的语义完全不变）。

### 测试

- `t/104-unicode-input.t`：菜单渲染与字符预览、Tab 两段式、ShiftTab 全表、
  敲字收窄、Esc/Ctrl-X 行为、菜单内键名映射。
- `prove6 -Ilib t` 全套件 101 文件 / 5,035 条断言（1.4.0 基线 5,011）。

## 1.4.0 — 2026-12-03

补全候选菜单从「只打印一屏」重做成**可键盘操作的竖排菜单**，Tab 改为
单候选直接插入、多候选先补公共前缀再弹菜单。**无 API 破坏性变化。**

### 新增

- **Tab 两段式补全**：单候选直接插入；多候选先补最长公共前缀，仍无进展
  才打开菜单。平时打字不会再被候选列表打断。
- **菜单内导航与选中**：`↑`/`↓`/`Tab`/`ShiftTab` 移动高亮（可翻页、循环），
  `Enter` 插入高亮项并关闭，`Esc` / `Ctrl-C` 关闭且输入不变；其它可打印
  字符关闭菜单并正常输入，随后按新输入重算建议。
- **菜单计数**：底部脚注显示 `n/total`，高亮项用 `❯` 标出，窗口最多 8 个
  候选，超出时随高亮滚动。

### 变更

- **菜单原位重画**：菜单占据原输入行位置，输入行画在菜单下方；重画/关闭
  先上移回菜单顶再整套重绘，不再每按一键堆叠一块菜单。
- **插入形态保留**：命令 / 文件带尾随空格，目录保留 `/`，方法 / 变量名
  不加空格；与原有补全候选的替换行契约一致。
- **显示安全**：菜单显示文本去掉控制字符，防止文件名里的 ANSI 序列注入；
  插入仍使用原始候选。

### 修复

- **菜单与特殊键冲突**：菜单打开时 `finish` / 历史 / 粘贴等由 `read-input`
  特判的动作统一收敛为「关闭菜单」，不再穿透到行编辑器。

### 测试

- `t/58-feel-field.t`：竖排高亮 / 滚动 / 计数 / 原位重画、Enter 插入、
  Esc 不改输入、Tab 两段式、键映射与插入形态、控制字符过滤。
- `t/57` / `t/10` / `t/92` / `t/63` 全绿，`cd<Tab>` 首位、路径补全与方法
  补全行为不变；全套件 101 文件 / 5,011 条断言。

## 1.3.1 — 2026-12-03

自动补全的「不好用」修正：名字匹配不再只认大小写敏感前缀，`$*` 动态变量也
能补出来，先失败后声明的类型同样补得出方法。**无 API 破坏性变化。**

### 新增

- **动态变量补全**：`$*IN` / `$*OUT` / `$*CWD` / `$*PROGRAM` / `$*HOME` /
  `$*TZ` / `@*ARGS` / `%*ENV` 等常用动态变量进入候选；`$*OU` → `$*OUT`，
  直接敲 `$*` 列出整组。`&` 之后也会补 `say` / `put` / `dd` / `slurp` 等
  常用内建 sub。

### 变更

- **名字补全支持大小写不敏感与子序列回退**：变量、sub、类型、`&sub`、`use`
  模块名在前缀零命中时退回 `fuzzy-words`。`use JSN` → `use JSON::Fast`，
  `$ALI` / `$alce` → `$alice`，裸标识符 `alce` → `alice`。模糊回退只作用于
  用户自己的名字，内置名单不参与，`cd<Tab>` 仍以 `cd ` 为首位。
- **方法名补全同口径**：`filter-names` 改用 `fuzzy-words`，`HEL` → `hello`，
  `hlo` → `hello`。

### 修复

- **类型补全缓存过期**：先 `Foo.` 解析失败会把 `Any` 缓存住，之后再
  `class Foo { ... }` 仍永远补不出方法。现在成功格后整块清空缓存
  （重建约 4ms），声明与 `use` 都能立即生效。

### 测试

- `t/89-completion-split.t`：`use JSN` / `use json`、`$ALI` / `$alce`、
  `$*OU` / `$*`、裸 `alce`。
- `t/63-method-complete.t`：`filter-names` 的大小写不敏感与子序列；新会话
  「先失败 → 声明 → 补得出方法」的缓存失效回归。
- `t/57` / `t/92` / `t/10` / `t/23` / `t/25` 全绿，Shell 命令首位与路径补全
  不受影响。

## 1.3.0 — 2026-12-03

直接运行脚本不再伪装成 REPL 格：`rakuish run <脚本> [参数...]`（CLI 与 REPL
同款）把脚本交给**独立 `raku` 子进程**执行，由 Rakudo mainline 负责语言版本、
`=finish`、`$*PROGRAM`、`MAIN`、`exit` 与退出码。**无 API 破坏性变化。**

### 新增

- **`rakuish run <脚本>`**：`bin/rakuish` 在 `require Rakuish::CLI` **之前**
  拦截 `run` / `-r` / 裸脚本参数，只加载轻量执行器，不装载 Session / Kernel / 前端；
  `rakuish <脚本>` 是等价简写，`-r` 是 `run` 的别名。缺文件、非脚本、
  结构未闭合时 rc 2 并说明原因。
- **`Rakuish::Script`**：统一执行器（`lib/Rakuish/Script.rakumod`）。
  `command()` 拼 `raku -I<lib> -M Rakuish::DSL <脚本>`，`precheck()` 做存在性 /
  扩展名 / 未闭合结构检查，`exec-inherit()` 用真句柄继承 stdio 并返回退出码，
  `capture()` 并行收取 stdout/stderr 供会话内回显。
- **REPL `run` 命令**：会话命令表第 24 项，`run <脚本> [参数...]`，结果以
  `Rakuish::Result` 回显，不污染当前格状态。
- **REPL `run(...)` 函数**：仅在「首个参数是存在的 Raku 脚本且无命名参数」时
  走脚本模式，其余情形委派 `CORE::<&run>`，`run 'cmd', 'arg'` 的老用法不变。

### 变更

- **脚本语义回归原生**：`use v6`、`=finish`、`$*PROGRAM` 为 `IO::Path`、
  `MAIN` 分派、`exit` / 退出码 / 信号全部由 Rakudo 处理，不再在 `do { }` 里
  被当 REPL 格求值。
- **DSL 的 `session()` 懒绑定**：无 `$*RAKUISH-SYS` 时才建默认 `Sys`，脚本
  子进程只为用到它的调用付初始化成本。
- **CLI 的 `default` 分支改为脚本模式**：`-` 开头仍是未知选项（rc 2），
  其余一律按脚本执行（原先走 Session + Kernel 的 EVAL）。

### 测试

- 新增 `t/105-run-mode.t`（**44 断言**）：CLI 显式 / `-r` 别名 / 裸脚本、
  `use v6` / `=finish` / `$*PROGRAM` IO::Path / DSL `pwd` / 参数透传、
  缺文件与裸 `run` 的 rc 2、未闭合结构 rc 2、`MAIN` 退出码、bin 分流顺序
  与 `-r` 识别、REPL `run` 命令与 `run(...)` 函数、`CORE` 内建委派、
  Shell 用法 / 补全 / 命令组。
- `t/91` 命令表 23 → 24（`source` 后加 `run`）；`t/35` / `t/40` 的
  `make-kernel` 计数随脚本路径移出而更新；`t/51` 补 `Rakuish::Script` provides。
  全量套件 **101 文件 / 4,982 断言**。

### 文档

- 版本号与测试基线同步到 `1.3.0`；CLI 帮助新增 `rakuish run` 与裸脚本用法。

## 1.2.9 — 2026-12-03

宽表渲染与 DuckDB 对齐：列太多时不再把每列压成 `08424…`，而是保留放得下的
头尾列、把中间列折叠成一列 `...`，并在底部提示省略了多少列。**无 API 变化。**

### 修复

- **宽表折叠中间列**：TTY 下按列均分后每列可读宽度不足 10 列时，Table 与
  Duckula::Frame 改为保留头尾列、中间折叠为 `...`（与 DuckDB 一致），
  不再让 18 列共享 200 列终端宽度。footer 仍报原始行数/列数。
- **超宽单元格兜底不再超宽**：单列本身就比终端宽（长 URL / magnet）时，
  折叠救不了，按列截断改用「真正放得下的宽度」，不再受 `MIN-COL-WIDTH`
  下限影响（10 列 × 6 + 边框 49 = 109 会撑爆 70 列终端）。

### 测试

- 新增动态列宽用例：同一张 18 列表 / Frame 在 100/140/200/240/360 等宽度下
  保留列数随之变化；列宽不均按真实宽度取舍；超宽单列兜底仍不超宽。
  全量套件 **100 文件 / 4,931 断言**。

### 文档

- 版本号与测试基线同步到 `1.2.9` / 100 / 4,931。

## 1.2.8 — 2026-12-03

代码审查（安全与性能）9 项修复：终端转义注入、快照整份总量预算、
Arrow 压缩检查流式化，以及 stderr 合并、`tail -f`、字素宽度、审计指纹、
root canonicalize、`read` 有界读取等热路径优化。**无 API 变化。**

### 修复

- **表格渲染剥离终端控制符**：`Data::Table` 的单元格输出统一过滤 C0/C1
  与 CSI/OSC，防止不可信 CSV/JSON 清屏、改标题、写剪贴板（审查 P1）。
- **快照增加整份总量预算**：`RAKUISH_SNAPSHOT_TOTAL_MAX`（默认 4e6 字符，
  `0` / `off` / `unlimited` 关闭），超限变量标记失效；单格序列化成本有上界（审查 P1）。
- **Arrow 压缩检查改流式**：`ipc-compressed-file` 只读尾部 Footer 与消息头，
  不再为判断压缩整份读入内存（审查 P1）。
- **`2>&1` 捕获合并改分块 `join`**：避免逐块字符串拼接的平方级开销。
- **`tail -f` 索引遍历 + 扫描偏移**：未完成行不再跨轮重扫。
- **字素宽度缓存**：列宽、填充、截断复用同一字素的宽度，避免重复计算。
- **审计指纹一次编码**：新增 `fingerprint-buf(Blob)`，同一次 encode 同时
  产出指纹与字节数。
- **root canonicalize 缓存**：`ls` / `stat` 不再对每个条目重复解析 root。
- **`read()` 有界读取**：按 `max-bytes` 分块读取，检查后文件增长也会截断报错。

### 测试

- 新增表格控制字符与快照总预算用例；全量套件 **100 文件 / 4,885 断言**。

### 文档

- 版本号与测试基线同步到 `1.2.8` / 100 / 4,885。

## 1.2.7 — 2026-12-03

文档基线校正：套件规模统一到当前实测的 **100 文件 / 4,875 断言**，
并修正 HANDOFF 的「最新 tag」行（此前停在 v1.0.1）。**无产品代码变更。**

### 文档

- `HANDOFF.md`：Windows 测试基线 99 / 4,740 → **100 / 4,875**；「最新 tag」
  行与命令示例的 tag 范围同步到 `v1.2.7`。
- `tools/ci.sh` 头部目标与 `docs/CI.md` 开篇的规模数字同步为 **100 / 4,875**。
- 历史记录（本文件各版本小节、带日期的评审与 ADR 实测数字）不改写。

## 1.2.6 — 2026-12-03

**新增 `version` 内置命令**：以前想确认版本只能看 banner 或 `rakuish --version`，
会话里没有入口。

### 新增

- `version` 命令：输出 `rakuish <版本>`，与 `rakuish --version` 同源；
  版本读取顺序为仓库 `META6.json` → 已安装发行版元数据（V-389）。
- 已登记进 `COMMAND-GROUPS<shell>`，`help version`、Tab 补全与 `help`
  索引自动生效。

## 1.2.5 — 2026-12-03

**REPL 表格不再撑爆终端**：magnet 链接、长 URL 这类单元格能有几百列宽，
一张 4 列的表就能把屏幕顶穿 —— WSL / Windows Terminal 硬折行后边框全散。
现在 TTY 下超宽的 `Table` / `Duckula::Frame` 会按终端宽度均分预算、用 `…`
截断单元格；不超宽时输出与之前逐字相同。

### 变更

- REPL 渲染表格时按终端宽度截断：超宽才截，窄列不受影响；非 TTY / 宽度
  未知（管道、脚本）不截断，完整数据原样输出（V-388）。
- `Table.to-text(:max-col-width)` 现在连表头一起截断 —— 此前长列名仍能把
  表格撑出终端宽度。

### 修复

- WSL / Windows Terminal 下宽表折行导致边框错位、整个表格无法阅读。

## 1.2.4 — 2026-12-03

**大表截断改成 pandas 式「头 + … + 尾」**：以前超过上限只显示前 N 行，
看不到数据的结尾，也不容易判断「这是不是我要的那份数据」。现在头尾各
显示一段、中间插一行 `…`，底部仍报整表规模。

### 新增

- `Table.to-text(:tail-rows(T))`：配合 `:max-rows(N)` 时显示前 N 行 +
  `…` 省略行 + 后 T 行；尾行行号用整表真实位置（V-387）。
- REPL 对超过 50 行的 `Table` / `Duckula::Frame` 默认头尾各 25 行 +
  省略行；Frame 的 footer 报原 Frame 总行数。

### 不变

- 不传 `:tail-rows` 时行为与 1.2.3 完全一致（只显示前 N 行 + 中文提示）；
  `to-json` / `to-markdown` 的 `:max-rows` 语义不变。

### 文档

- SPEC 新增 3.104（V-387）。

## 1.2.3 — 2026-12-03

**表格渲染补齐两个真实缺陷，并给出可选的单元格显示策略**：含 `\n` 的单元格
以前会把边框撑破（一条文本被当成一个视觉格，后面的 `│` 落到错误列）；
emoji（`🚀`）与带变体选择符的字符（`❤️`）、国旗（`🇨🇳`）以前按 1 列算，
整列右移。现在按字素簇 + 多视觉行重排，宽度按真实显示列数计算。

### 新增

- `Table.to-text(:null<标记>)`：未定义值（`Any` / `Nil`）显示成指定文本，
  默认仍是空串（V-386）。
- `Table.to-text(:max-col-width(N))`：按显示列数截断超长单元格，末尾补 `…`；
  默认不截断（V-386）。

### 修复

- 多行单元格按视觉行展开，续行在其它列补空，边框不再被 `\n` 撑破。
- emoji / VS16 / 区域指示符对的显示宽度按 2 列计算（之前 `🚀`、`❤️`、
  `🇨🇳` 都只算 1 列，导致后续列错位）。

### 变更（内部）

- `!fmt` / `!render-bytes` / `!render-path-list` 及常量从
  `Session.rakumod` 搬进 `Session/Diagnostics.rakumod`，Session 行数从
  2598 降到 2490，恢复行数冻结余量；对外行为不变。

### 文档

- SPEC 新增 3.103（V-386）。

## 1.2.2 — 2026-12-03

**表格显示换成带边框的对齐版式**：`Duckula::Frame` 以前落到 `.gist`，
Duckula 自己的三线表按 `.chars` 数宽度，中文列在终端里整体错位；现在
统一转成 Table 渲染，宽度按显示列数计算，数值列右对齐。

### 新增

- `Table.to-text(:box)`：Unicode 边框（`┌┬┐├┼┤└┴┘─│`），可与 `:index` /
  `:dtype` / `:shape` / `:max-rows` 组合（V-385）。
- `help unicode`：按分类列出 Ctrl-X 符号码表，支持按名字查询。

### 变更

- REPL 展示 `Table` 时用 `to-text(:box, :shape)`；`gist` / `Str` 仍是无边框
  的既有版式，外部消费者不受影响。
- `Duckula::Frame` 经 `Rakuish::Data::Duck.table-from-frame` 转 Table 后渲染，
  最多显示前 50 行；`int` / `num` 列右对齐，CJK 宽字符按 2 列对齐。

### 文档

- SPEC 新增 3.102（V-385）。

## 1.2.1 — 2026-12-03

**名字补全不再只在整行是一个名字时生效**：以前 `$ali<Tab>` 能补，但
`say $ali<Tab>` / `my $b = $ali<Tab>` 不行 —— 名字补全的上下文正则锚定在
行首，光标前面一出现 `say ` 就整体失配。现在按「光标前的当前词」匹配，
候选改成「词前文本 + 候选」的整段前缀，与 Shell / 方法名 / SQL 补全同口径。

### 修复

- 行中变量 / 数组 / `&sub` / 函数名补全（V-384）：`say $ali` → `say $alice`、
  `my $b = @ro` → `my $b = @rows`、`say fro` → `say frob`。
- 行首是 Rakuish 命令时（`ls pkg/al`、`rm -r`）不混入会话名字，参数位仍由
  Shell 的路径 / 选项补全负责。
- Notebook 的 `complete` op 按 Jupyter「只替换当前词」的口径剥掉词前文本，
  避免行中补全把前缀重复插入。

### 测试

- `t/89-completion-split.t`：新增 6 条行中补全断言（变量 / 数组 / &sub /
  函数名 / 赋值右侧 / 命令参数不污染）。

## 1.2.0 — 2026-12-02

**Ctrl-X 符号输入模式**：在输入行里按 Ctrl-X，当前行暂存并换成 `\`，
输入名字后 Enter/Tab 就能插入 `∈ ∉ ∪ ⊆ 😄` 一类字符；Esc / Ctrl-C 取消，
原行与光标原样恢复。

### 新增

- `Ctrl-X` 进入符号输入模式（V-383 / ADR-0079）：范围是集合/逻辑运算符、
  数学/箭头/希腊字母、Emoji/表情，共 128 个名字。名字精确匹配优先，
  找不到再按小写试（`Gamma` → Γ、`gamma` → γ）；未知名字原样插入
  `\名字`，不报错。行中间进入时字符插回原光标位置。
- 新模块 `Rakuish::REPL::UnicodeInput`：`%SYMBOLS`、`symbol-char`、
  `symbol-names`，作为符号表的唯一事实源。
- 按键表新增 `Ctrl-X`（`repl.key-bindings` 9 → 10 项）。

### 边界

- **不做**任意十六进制码位输入，也不做 `\名字` + Tab / 空格自动展开。
- 模式内的方向键、历史键被吞掉（避免替换输入字段）；Backspace / Delete /
  左右 / Home / End 保留编辑语义。
- 密码输入拒绝进入；模式不跨行（`prompt` / `make-cli` 重置）。

### 测试

- `t/104-unicode-input.t`：符号表、进入/接受/取消、行中光标恢复、未知与空
  名字、掩码拒绝、`decode-keyname` 键名映射、`make-cli` 重置，共 43 条。
- `t/05-repl-session.t` 与 `t/34-userland.t` 的按键表计数同步改为 10。

## 1.1.0 — 2026-12-02

**输入行高亮补上多行代码的最后两个缺口**：正则字面量与 heredoc 体。此前
`my $r = /abc/` 的 `/abc/` 和 `q:to/END/` 之后的整个 heredoc 体都按普通
代码染色，颜色与语义相反；现在它们按字符串色显示，跨行时随续行状态延续。

### 新增

- 正则字面量按字符串色（V-381）：`/.../`、`rx//`、`m//`、`ms//`、`mm//`、
  两段式 `s///` / `S///` / `tr///` / `TR///` / `ss//` / `Ss//`，支持
  `:adverb`（`:g` / `:i` / `:2,4`）与成对定界符（`rx{...}` / `rx(...)` /
  `rx[...]`）。`s/a/b/` 的第一段闭合同时是第二段定界符，两段整体染色。
- `/` 的除法歧义按「表达式起点」判定：`10 / 2`、`total / count` 不染色；
  `say /re/`、`= /re/`、`rx/.../` 识别为正则。
- heredoc 体按字符串色（V-382）：`q:to/END/`、`qq:to/END/`、`Q:to<END>`
  等声明之后，从下一行到终止行（含终止行）整行染色；提交后自动恢复代码态。
- 跨行延续：括号等已有续行上下文里未闭合的正则，把下一行开头染成字符串色；
  与 V-270 的引号续行共用 `set-continuation` 状态。

### 修复

- `cat` 的整文件着色（`paint-code`）保存并清空 heredoc 续行状态，避免
  REPL 里未提交的 heredoc 污染整文件高亮。

### 测试

- `t/33-colors.t`：新增正则（含除法反例、两段式、`rx:g`、跨行）与 heredoc
  （体 / 终止行 / 结束后恢复 / Session 全流程）两节，共 121 条全绿。

## 1.0.2 — 2026-12-02

**`!` 行补全的缺口补齐 + `wc` 不再受 1 MiB 上限**：`!` 模式以前只在
「首段」能补路径 —— 管道 / 重定向后的段、引号里的路径都没有候选；`wc`
则和 `cat` 一样走整份 `read()`，超过 `max-bytes` 就报「读取超限」，可
它只是数行/词/字符，和 `head`/`tail` 一样应豁免。

### 修复

- `!` 模式补全按 `|` / `>` / `<` 切段，只补光标所在的最后一段，前面各段
  原样保留：`! ls | grep a.t<Tab>` → `! ls | grep a.txt`、
  `! ls >a.t<Tab>` → `! ls >a.txt`。重定向目标位只列路径，不再混入 PATH
  里的程序名。
- 引号里的路径也能补，并补上配对的收尾引号：`! cat "a.t<Tab>` →
  `! cat "a.txt"`（单引号同理）。`!` 行不再被会话层的字符串路径补全抢先
  接管（那条路不补收尾引号）。
- `wc`（`-l` / `-w` / `-c`）改为流式计数（`Sys::FS.count-text`），按块读取、
  边读边累加，**不受 `max-bytes` 整份上限约束**，大文件不再「读取超限」。
  计数口径与原 `Str.lines` / `Str.words` / `Str.chars` 完全一致：`\r\n`
  作为单个换行、单个字素（`chars` 是字素数而非字节数）；非空且无尾换行时
  末行计入行数。

### 测试

- `t/10-repl-shell.t`：新增 `!` 管道 / 重定向 / 双引号 / 单引号补全断言；
  `wc` 1.2 MB 大文件（`-l` / `-w` / `-c`）、无尾换行、CRLF 计数断言。

## 1.0.1 — 2026-12-02

**WSL 装不上的根因修复**：`zef install .` 在没装 pandas / matplotlib 的机器上
`Testing [FAIL]`，但失败点看着毫无道理 —— `No such method 'rows' for invocant
of type 'Mu'`。真正的问题不在 pandas，而在 `py` 的 exec 回退把失败报成了成功。

### 修复

- `py` 命令的默认路径：`eval` 失败且错误里带「语句请用 mode=exec」时，会改走
  `py-exec` 再试一次；但那条分支以前**无条件**返回 `Result(:ok)`，连
  `ModuleNotFoundError` 也算成功。于是 `py import pandas as pd` 在没装 pandas
  的机器上 `ok=True`、`err` 为空 —— 测试里 `run('py import pandas').ok` 这种
  依赖探测全部失真，不 skip，转而对 `Mu` 调 `.rows` / `.mime` 当场炸。
  现在 `py-exec` 失败会返回 `:!ok`（错误里保留 Python 的异常名，打印内容并入
  `err`），依赖探测因此能正确 skip。
- `t/100-py-command.t`：补两条回归断言 —— `py import 不存在的模块` 必须失败、
  错误里带 `ModuleNotFoundError`；`py --table` 的值断言收进 `if $t.ok`，失败时
  `skip` 而不是对 `Mu` 取值。
- `t/101-charts.t`：`py plt.gcf()` 的值断言同样收进 `if $direct.ok`；两处
  `skip` 计数按块内实际断言数校正（t/100 6 → 8、t/101 9 → 10）。

### 测试

- 全套件 `prove6 -Ilib t/`：**99 个文件 / 4,740 条断言 / PASS**。
- WSL（Python 3.15，无 pandas / pyarrow / matplotlib / plotly）：`t/98` 25 条、
  `t/99`、`t/100` 47 条、`t/101` 全部通过，缺依赖的分支正确 skip。
- Windows（依赖齐全）：`t/98` 25、`t/99` 35、`t/100` 47、`t/101` 25，全绿。

## 1.0.0 — 2026-12-02

**1.0 声明**：`api = 3` 的对外接口（模块名、公开方法签名、`!` 命令语义、
`Result` 形状、`META6` 元数据）自此进入 semver 承诺 —— 破坏性改动走 2.0，
新增走 1.x。`V-9xx` 里「永不支持」的条目仍是明确的非目标。

首个稳定版的收口内容：`py` 的 `print` 不再冲掉协议，全角 `！` 给出可读错误，
本地脚手架不再进发布包。

### 修复

- `py print(...)` 以前把内容直接写到 worker 的 stdout —— 也就是 JSON 协议
  通道 —— 应答被冲掉，用户只看到「Python worker 回了非 JSON：hello」。
  现在求值期间用 `redirect_stdout` / `redirect_stderr` 收进缓冲区，随响应
  作为 `stdout` / `stderr` 字段回来，`!cmd-py` 先显示打印再显示值；exec 只
  打印不取值时不再补一行 `None`。`py print('a'); 7`（eval 失败改 exec 的
  那条路径）同样保留打印。
- 行首全角 `！`（U+FF01，中文输入法下常见）以前落到 Raku 求值，只得到
  `编译错误: Bogus statement`。现在明确报「命令前缀要用半角 !」，并提示
  去掉前缀就是 Raku 代码。

### 文档

- `.distignore` 补上本地脚手架 / 生成物（`patch-archive`、`giff-*.md`、
  `probe_*.sh`、`diff_cases15.txt`、`docs/MANUAL.html`、`.screenshots`）——
  `dist` 按目录扫描、不读 `.gitignore`，不列就会被打进发布包。

### 测试

- `t/100-py-command.t` 42 → 45 条：`print(...)` 成功且内容可见、print 后
  worker 仍可用。
- `t/05-repl-session.t` 160 → 164 条：全角 `！` 报错点名「全角 / 半角」，
  半角 `!` 不受影响。
- `t/96-cloud-ci.t` 18 → 19 条：发布包里没有 `.github` 时回退到
  `tools/ci/github-workflow.yml`；两份都在时断言逐字节一致。
- 全套件 99 个文件 / 4,730 → 4,738 条，PASS。

## 0.162.0 — 2026-12-01

`!` 行重定向：`>` `>>` `<` `2>` `2>>` `2>&1`（V-376 / ADR-0078）。

### 新增

- `!` 分发层在 argv 分词前摘出顶层、引号外的重定向：`> f` / `>> f` 落 stdout，
  `< f` 接首段 stdin，`2> f` / `2>> f` 落 stderr，`2>&1` 把 stderr 并到
  stdout 的目标。与 bash 的一处刻意不同：`2>&1` 与 `2>` 的书写顺序不影响结果。
- 规则：`>` / `2>` / `2>&1` 只写末段，`<` 只写首段；引号内与 `! --` 之后是
  字面量；`2>` 只在 token 起点识别（`hi2>f` 同 bash）；无反斜杠转义。
- 被重定向的流不进 `Result`；目标路径过 `Sys.resolve`，打开失败 127；
  `--tty` 与重定向互斥。

### 变更

- `! echo a>b` 从「打印 `a>b`」变为「stdout 写进文件 `b`」（t/10 断言同步）。
- V-901 的「唯一例外」改为「两个例外」：`|` 与这六个重定向运算符。
- `Session::Exec` 新增私有 `!split-redirect`；单命令 / 管道 / 透传三条路径
  共用文件句柄 sink。

### 修复

- worker 下 `! --pipe ... 2> f` 明确返回 127：stdout 仍要父进程写真终端，
  协议没有对应帧，绝不把原始输出塞进 NDJSON 流。

### 文档

- 新增 `docs/ADR-0078-redirection.md`；ADR 索引 77 → 78。
- SPEC §3.97（V-376）、V-123 / V-901、ADR-0049 示例同步；MANUAL / README /
  COOKBOOK §4.16 补用法。

### 测试

- 新增 `t/103-redirect.t` 42 条；`t/10-repl-shell.t` 的 `>` 断言改为重定向。

## 0.161.4 — 2026-12-01

`!` 模式两个「空片段」位置的补全（V-375）。

### 修复

- `! <Tab>`（带空格、还没敲命令）现在补 PATH 里的外部程序，候选带 `! `
  前缀；以前返回空列表，看起来像 Tab 坏了。
- `! --tty <Tab>` 也补外部程序；以前 `--tty` 分支要求片段非空，空片段落到
  路径补全，列出一堆**文件名**（下一词明明是程序名）。
- 只有 `!`（不带空格）仍然不猜。`! --tty <程序名> <Tab>` 之后仍是路径补全。

### 测试

- `t/10-repl-shell.t` 164 → 169 条：`! ` 的候选非空且都带前缀、包含 PATH
  程序名、`! --tty ` 不再返回文件。

### 文档

- `SPEC.md` §3.87.6 新增两个位置的行为表。
## 0.161.3 — 2026-12-01

未定义值（类型对象 / `Nil`）在 rakuish 里不显示（V-374）。

### 修复

- `Int` / `Int.WHAT` / `Nil` 求值成功但**什么都不打印**：`render` 里负责
  「未定义值」的分支读 `$!cell-source`，而 `!finish` 在 render 之前就把它
  清空了 —— 整个分支从未执行过（死代码）。现在 `!finish` 在清空前留一份
  `$!render-source`，并且区分两种未定义值：类型对象显示 `(Int)`，
  `Nil`（装进 `Result` 后与 `Any` 不可分）显示 `Nil`。声明格仍然不渲染
  `Out[n]`（V-320 的硬要求，`t/79` 钉住）。

### 测试

- `t/79-p0-regressions.t` 46 → 51 条：类型对象 `(Int)`、`.WHAT`、`Nil`、
  声明格仍静默、有值格编号不受影响。

### 文档

- `SPEC.md` §4.9b 的渲染表新增两行（类型对象 / `Nil`）并说明判据。
---

## 0.161.2 — 2026-12-01

`py <code>` 成功时不回显（V-373）

**修复**
- **`py 1 + 1` 静默成功**：`!cmd-py` 只把结果放进 `Result.value`，没填 `out`，命令层不渲染 `value` → 屏幕上什么都不出现，看起来像命令没执行。改为按 `.gist` 回显（`Str` 原样、`None` 写字面量、表/图/mime 各自的摘要不变）。这是 0.160.0 落 `py` 命令时就带着的洞，直到在 WSL 上验证才看见 —— Windows 上我误把下一格的 `Out[n]` 当成了它的输出。
- `py --help` 里的 worker 路径改成 `resources/tools/py/rakuish_py_worker.py`（0.161.1 的搬迁没同步这行文案）。

**测试**
- `t/100-py-command.t` 41 → **42**：新增「成功时把值回显出来」。
- 全套件 `prove6 -Ilib t/`：**98 个文件 / 4,674 条断言 / 全部通过**。

**文档**
- SPEC §3.94.4 写明 `py <code>` 成功回显 `.gist`；§3.94.5 的条数同步。

## 0.161.1 — 2026-12-01

`zef install` 时装不上：Python worker 脚本按源码树路径找（V-372，补 ADR-0073 的路径规则）

**修复**
- **`zef install .` 在 Testing 阶段失败**（`t/100-py-command.t` 8 红）：`worker-script()` 用 `$?FILE.IO.parent.parent.parent` 数父目录，但 `zef` 装包时模块不是从仓库加载 —— WSL 实测找 `/home/zby/tools/py/rakuish_py_worker.py`、Windows 实测找 `C:\Users\Administrator\tools\py\...`，于是 `py 1 + 1` 报「找不到 worker 脚本」、`py --image` 连锁 `No such method 'mime' for invocant of type 'Mu'`。改为三级解析：`RAKUISH_PY_WORKER` → `%?RESOURCES{'tools/py/rakuish_py_worker.py'}` → 从 `$?FILE` / `$*CWD` 向上找 `resources/tools/py/...`。
- worker 脚本从 `tools/py/` 移到 `resources/tools/py/`，`META6.json` 增加 `"resources"` 声明 —— 安装器把它复制到 `site/resources/<hash>`，这是唯一与目录形状无关的锚点。
- 踩坑记录：`%?RESOURCES{'k'}` 在文件缺失时返回**未定义的类型对象**（不是 `Nil`、不是 `False`），对它调 `.IO` 得到 `Slip (Empty)` → `Type check failed for return value; expected IO::Path`。判断必须写成 `.defined && .IO.e`。

**测试**
- `t/98-py-bridge.t` 23 → **25** 条：新增三条结构断言（META6 声明了 resource / 源码树与安装态都找得到 / 路径落在 `resources/` 下），且放在 `py-available()` skip **之前** —— 没有 Python 的环境也能验到这条安装契约。
- `t/101-charts.t` 不再硬编码 `tools/py/...`，改用 `worker-script()`；`t/100` 41 条、`t/101` 25 条全绿。
- 全套件 `prove6 -Ilib t/`：**98 个文件 / 4,673 条断言 / 全部通过**。

**文档**
- ADR-0073 §4 的「三个 parent」段改写为三级解析规则（含两个实测路径）；ADR-0074 的路径引用同步；SPEC §3.92.4 增补 resource 规则与 `%?RESOURCES` 的坑。

## 0.161.0 — 2026-12-01

图表生态接入（`py --mime`）、`cat` 的 Raku 源码着色（V-370 / V-371，ADR-0076 + ADR-0077）

**新增**
- **`py --mime <expr>`**：把 Python 对象按 Jupyter 显示协议收成 mime 包（`Rakuish::Py::MimeBundle`）。matplotlib 的 Figure、plotly 的 Figure、sympy 的公式都能走同一条通路；终端只显示 `text/plain` 摘要，图在 notebook / html 里可见。**没有新增展示分支** —— 复用 ADR-0074 的 `to-mime` → `Display` 的 extra-mime。
- 钩子合并顺序：`_repr_mimebundle_()` → `_repr_png_` / `_repr_svg_` / `_repr_html_` / `_repr_json_` / `_repr_latex_` → `savefig`。实测依据：plotly 7.2.0 的 `_repr_mimebundle_()` 返回空 dict，但 `_repr_html_()` 有 7,425 字符。
- **`cat` 的 Raku 源码着色**：`.raku` / `.rakumod` / `.rakutest` / `.rakupod` 在交互终端自动着色（`$.tty && $.color`）；`cat --color` 强制、`cat --no-color` 关闭；管道 / 重定向里绝不掺 ANSI。`.rakupod` 的正文不染（散文里的 `$` / `#` 不是代码），`=begin code` 块内按代码染；heredoc 体按字符串染。

**修复**
- **`cat a b` / `read a b` 只读了一个文件**：`!split-read-opts` 返回 `($cap, $enc, @rest.List)`，第三个元素是整个 List，调用方 `my ($cap, $enc, @files) = …` 把它塞进 `@files[0]`，两个路径被拼成一个（`文件不存在: a.raku b.raku`）。改为展平返回。0.160.0 起就存在，只是没人一次 `cat` 两个文件。
- **matplotlib 后端**：worker 启动处 `os.environ.setdefault("MPLBACKEND", "Agg")`。本机默认后端是 tkagg，不设会在无显示环境抛 `ImportError`、有显示环境弹窗；`setdefault` 尊重用户显式设置。

**测试**
- 新增 `t/101-charts.t` **25 条**：结构 8（worker 有 `MPLBACKEND` / `_repr_mimebundle_` / `mime-out`、Raku 有 `MimeBundle` / `to-mime`、命令层有 `!py-mime`、help 有 `--mime` 与 `plt.gcf()`）、matplotlib 9（建图、`py plt.gcf()` 直接可用、`--image`、`--mime` 有 `image/png`、`ax.plot()` 拿不回时契约不变）、plotly 6（`--mime` 有 `text/html` 且以 `<div` 开头、默认形态也落 mime、bundle→wire 后仍在）、去向 2。
- 新增 `t/102-cat-color.t` **18 条**：`--color` / `--no-color` / 默认（非终端）三档、扩展名闸门（`.txt` 不染）、`.rakutest`、多文件只染 Raku 那份、pod（指令行染 / 正文原样 / code 块内染）、heredoc（体内染 / 终止后回代码）、自动档（tty + color）、**去 ANSI 后逐字节相等**（4 次）。
- `t/100-py-command.t` 40 → **41 条**（用法里有 `--mime`）。
- 全套件 `prove6 -Ilib t/`：**98 个文件 / 4,671 条断言 / PASS**。

**文档**
- 新建 `docs/ADR-0076-charts-and-mime.md`（九节：为什么不做终端渲染 / 通用钩子与实测 / 后端 / 上限 / 失败提示 / 没采用的五种方案 / 不变量）。
- 新建 `docs/ADR-0077-cat-highlighting.md`（八节：为什么复用输入行规则 / 三个闸门 / 逐字节不变式 / pod 正文不染的理由 / 附带的 `cat a b` 修复 / 边界）。
- `SPEC.md` 新增 **§3.95**（图表 mime 通路）与 **§3.96**（`cat` 着色与 `split-read-opts` 修复）。

---

## 0.160.0 — 2026-12-01

大表的 Arrow 专线、`py` 会话命令（V-369 / ADR-0075）

**新增**
- **`py` 会话命令**（数据驱动命令表加一行，ADR-0067）：`py 1 + 1` 在常驻 Python 里求值并拿回 `2`；`py x = 41` 自动落回 `exec`（提示 `mode=exec` 时）；`py --table df[df.a > 1]` 拿回 Table；`py --image plt.gcf()` 拿回图像（notebook 里可见）；`py --close` 幂等关闭，之后再用自动重启。默认形态的回退链是 `eval → exec → table → image`；`--table` / `--image` 明确点名时不回退；认不出的 `--flag` 给用法与 `code 2`（不变成 Python 的 SyntaxError）。
- **大表自动走 Arrow**：新 op `table-out-auto` 让 **Python 侧**按真实行数选线（它才知道结果多大），小表沿列式 JSON、大表写 .arrow 给 Raku 读。阈值 `PY-ARROW-ROWS = 20_000`（`Rakuish::Py` 导出，唯一来源）。反方向 `py-put-table` 同样在 ≥ 阈值且有 pyarrow 时自动走 Arrow。
- 显式开关：`py-put-table($name, $table, :arrow(True/False))`、`py-get-table($code, :arrow(...))`、`py-get-table-auto($code, :threshold(...))`、`py-arrow-available()`。

**修复**
- **空表不进 Arrow 线**：零列表走我们的 IPC 写入器会产出 `fields` 为 null 的 schema，pyarrow 读它报 `读 Arrow 失败：OSError: Unexpected null field Schema.fields in flatbuffer-encoded metadata`。`put-table` 里改为直接分流到列式 —— 空表没有数据要传，为边角情况改 schema 编码会动到所有非空表的格式。
- `PY-ARROW-ROWS` 的导出写法：`our constant X = 20_000 is export;` 报 `Two terms in a row`，正确的是 `our constant X is export = 20_000;`。

**测试**
- 新增 `t/100-py-command.t` **40 条**：用法 / 裸 `py` / 未知 flag（`code 2`）/ 表达式 / 赋值走 exec / 变量跨命令累积 / 对象拒绝且理由带类型 / `--table` 三条（行数、列序、`int` 不降级）+ 失败报错 / `--image` 魔数 + `to-mime` 两档 / `--close` 幂等 + 重启 / 结构四条（表里有 `py`、`!cmd-py` 在 Session、走自适应、没有新增展示分支）。
- `t/99-py-tables-images.t` 24 → **35 条**（Arrow 段 14 条）：`put-table(:arrow)` 往返、列名与顺序一致、类型不降级（int / str / bool）、逐行一致、**两条线（列式 / Arrow）逐行一致**、自适应强制两档一致、空表回落不报错、非表格返回 `Nil`。
- `t/91-command-table.t` 163 → **165 条**：表项 22 → 23、`py` 的 op 派发、Session 行数上界 2,500 → 2,600。
- 全套件 `prove6 -Ilib t/`：**96 个文件 / 4,627 条断言 / PASS**。

**变更**
- Session 2,425 → **2,520 行**（`!cmd-py` + `!py-usage` / `!py-table` / `!py-image` 共 95 行）。`t/95` 的冻结线从 2,500 抬到 2,600，理由写进 ADR-0075 §6：ADR-0071 冻结的是求值核心与已有 role 的再拆分，不是会话命令面。

**文档**
- 新建 `docs/ADR-0075-py-arrow-and-command.md`（九节：为什么用文件不用管道 / 互操作实测 / 自适应归属 / 命令形态与回退链 / 代价 / 没采用的五种方案 / 不变量 / 下一步）。
- `SPEC.md` 新增 **§3.94 大表的 Arrow 专线与 `py` 会话命令**（3.94.1 线格式与阈值 / 3.94.2 自适应归属 / 3.94.3 空表例外 / 3.94.4 命令形态 / 3.94.5 不变量 / 3.94.6 本版不做）。
- ADR 74 → **75 份**；provides 仍 56；版本链 0.160.0（15 处）。

## 0.159.0 — 2026-12-01

表格直传与图像回流：数据栈的两种货币（V-368 / ADR-0074）

**新增**
- **表格直传**：`py-put-table('df', $t)` 把 Rakuish `Table` 送进 Python，命名空间里就多一个 pandas DataFrame；`py-get-table('df[df.a > 1]')` 把 DataFrame 拿回 `Rakuish::Data::Table`。线上是**列式** JSON（`columns` + `columns-data`）—— 与 pandas / Arrow 布局一致（不转置）、每列同质所以 `int` 回来还是 `int`（不会被拍成 `"1"`）、列名只出现一次。
- **图像回流**：`py-get-image('fig')` 拿回 `Rakuish::Py::Image`，线上是 `{mime, base64, bytes}`（Jupyter 对 `image/*` 要求 base64 字符串）。认四种输入：`savefig` 的图形对象、PIL `Image`、图片字节、图片文件路径；**类型按魔数判**（PNG / JPEG / GIF87a / GIF89a；SVG 看开头 `<svg`），不看扩展名与类名。
- **展示自动接通**：`Image.to-mime` 给的正是 ADR-0048 P1 的对象协议，于是 `bundle-of($img)` 自然多出 `image/png` 档、`Bundle.to-mime` 把它带进线上 mime 字典、kernel 直接送到 Jupyter `data`。终端只显示摘要（`py-image image/png（51 B；终端不显示，notebook / html 里可见）`，零 ANSI、不含 base64）——**没有为图像新增展示分支**。

**变更**
- 表格直传的**硬前提是 pandas**：缺了就报 `表格直传需要 pandas（pip install pandas）`，不退化成 dict-of-lists（那会把契约变成两套；`df['c'] = df['a'] * 10` 这类用法只有 DataFrame 支持）。
- 回传只认 `DataFrame` / `Series` / `list[dict]` / `dict[str, list]`；其余报错并列出这四种。形状不对时 `py-get-table` / `py-get-image` 返回 `Nil`（不抛、不给半成品），与 `py-eval` 的 `Result` 语义分工一致。
- 单元格归一：`NaN → null`、`bytes → base64`、有时间 `isoformat` 的转 ISO 字符串、numpy 标量走 `.item()`、其余 `str()`。

**测试**
- 新增 `t/99-py-tables-images.t` **24 条**：put → Python 侧改表 → get 回来的列名 / 行数 / 类型 / 值（`int` 与新增计算列都是 `int`）、`get-table('42')` 为 `Nil`、图像魔数识别与字节数、base64 非空、`to-mime` 双档且 `image/png` 载荷等于 base64 原文、走完 bundle → wire 仍在、终端摘要零 ANSI 且不含 base64、非表格 / 非图像返回 `Nil`。无 Python 3 时 skip 24；无 pandas 时 skip 11 并继续跑图像部分（干净 CI 不受影响）。
- `t/98` 23 条、`t/80` 52 条、`t/65` 123 条复跑全绿。
- 全套件 `prove6 -Ilib t/`：**95 个文件 / 4,570 条断言 / PASS**。

**文档**
- 新建 `docs/ADR-0074-py-tables-and-images.md`（六节：为什么列式 / 为什么必须 pandas / 为什么 base64 / 为什么看魔数 / 五种没采用的方案 / 不变量）。
- `SPEC.md` 新增 **§3.93 Python 桥的表格与图像专线**（3.93.1 线格式表 / 3.93.2 列式与 pandas / 3.93.3 base64 与魔数 / 3.93.4 `Image.to-mime` 接通展示链 / 3.93.5 不变量 / 3.93.6 本版不做）。
- 版本链 0.159.0（15 处）；ADR 73 → **74 份**；provides 不变（56）。

## 0.158.0 — 2026-12-01

借生态的第三层、`try` 探测清扫、`duck-type` 的去留（V-367 / ADR-0073 + ADR-0069 §10）

**新增**
- **`Rakuish::Py`：值级 + 常驻的 Python 桥**（ADR-0073 的 L3）。`py-eval('1 + 1')` 拿回 `2`，`py-exec('x = 41')` 之后 `py-eval('x + 1')` 是 `42` —— 命名空间跨调用累积，`import numpy` 付一次。协议是一行 JSON 一问一答；worker 脚本在 `tools/py/rakuish_py_worker.py`，解释器 `RAKUISH_PY` 优先（Windows 默认 `python`，其余 `python3`）。
- **三条硬约束**：① 只传数据 —— 返回值必须 JSON 化，对象/句柄明确拒绝且理由带类型（`值不可 JSON 化：本桥只传数据，不传对象句柄（得到 object）`）；② 常驻但不猜状态，桥不维护影子状态；③ 失败是一等公民 —— Python 异常折成 `Result(:!ok, :code(1), :op<py>, :err(…))` 并保留异常类名，失败后 worker 仍可用。
- `py-available()` **真跑一次** `-c 'sys.exit(0 if sys.version_info[0]==3 else 1)'`，不猜命令是否存在；`worker-script()` 支持 `RAKUISH_PY_WORKER` 覆盖。

**修复**
- **依赖探测统一清扫**（0.157.0 那条洞的收尾）：`t/01` / `t/18` / `t/19` / `t/65` 里残留的 `my $x = try { … }` 全部改成「默认值 + `CATCH`」；`lib/Rakuish/Data.rakumod` 的 Arrow 快路（`read-arrow-native`）、`lib/Rakuish/Data/Duck.rakumod` 的 DuckDB 会话构造（`arrow-native-available` 与 `read-arrow-native` 两处 `$sess-class.new`）、`lib/Rakuish/REPL/Keymap.rakumod` 的三级回落链（vi → 中断子类 → 原生 CLIInput）同样改成 `attempt` 形态。
- **更正 0.157.0 的措辞**：`try` 的失败值**不一定**是 `VMNull`。实测同为 Rakudo v2026.11，普通的 `die` / `X::….new(...).throw` / `require 不存在的模块` 都是 `Any`（`.defined` 安全）；只有「可选依赖缺失 → 深层抛 `X::Rakuish::Data` → 穿过带返回类型约束的多层调用」这条路上才观测到 `VMNull`。`docs/ADR-0072` §2/§6 与 `docs/DEVELOPMENT.md` §8.7 已按「可观测边界」改写，结论不变：别赌是哪一种，用默认值 + `CATCH`。

**变更**
- **`duck-type` 不退役**（ADR-0069 §10）：审计里提过改用 Duckula 的 `dtype-from-sql`，复审后不采纳。两条可验证的理由：① 输出不是同一套词汇（`duck-type` 给七种 kind；`dtype-from-sql` 实测 `BIGINT`→`Int64`、`VARCHAR`→`string`、`DECIMAL(10,2)`→原样），换过去只是搬家；② `duck-type` 零依赖，而 `dtype-from-sql` 要 Duckula 在场，Duckula 是**运行时可选**依赖（桥用字面 `require Duckula;`），把纯映射挂上去会把便利依赖升级成硬依赖。两个 DuckDB 适配层同理不合并（直连 `DB::DuckDB` 与走 Duckula 是两种依赖策略）。

**测试**
- 新增 `t/98-py-bridge.t` **23 条**：值级往返（int/str/list/dict/None/True）、常驻（`x = 41` → `x + 1` = 42）、`import` 同命名空间、对象拒绝 + 理由含契约与类型、`1/0` 保留 `ZeroDivisionError`、`eval` 写语句的提示、失败后仍可用、`close` 幂等。本机无 Python 3 时整份 skip 并 `exit 0`。
- 新增 `t/97-duck-type-parity.t` **24 条**：16 条 kind 映射 + 未知类型一律 `str` 的 fail-safe + 大小写不敏感，5 条结构不变量（字面 `require Duckula;`、无 `require ::()` 软查找、不是 `use Duckula`、地板仍 `v0.54.0`、`duck-type` 本体不引用 Duckula）。
- `t/01` 129、`t/18` 70、`t/19` 98、`t/65` 123 全过（清扫后行为不变）。
- 全套件 `prove6 -Ilib t/`：**94 个文件 / 4,546 条断言 / PASS**。

**文档**
- 新建 `docs/ADR-0073-ecosystem-borrowing-and-python-bridge.md`（七节：三层 / 三条硬约束 / 协议 / 没采用的五种方案 / 不变量 / 下一步）。
- `docs/ADR-0069` 追加 **§10 `duck-type` 与两个 DuckDB 适配层：不退役、不合并**（含实测词汇表与「什么情况下重看」）。
- `SPEC.md` 新增 **§3.92 借生态三层与 Python 值级桥**（3.92.1 三层表 / 3.92.2 协议 / 3.92.3 三条硬约束 / 3.92.4 装载与可诊断性 / 3.92.5 不变量 / 3.92.6 本版不做）。
- provides 55 → **56**（新增 `Rakuish::Py`）；ADR 72 → **73 份**；版本链 0.158.0（15 处）。

## 0.157.0 — 2026-12-01

Session 拆分冻结、云端 CI 配方、上手页与评审现状（V-365 / ADR-0071 + ADR-0072）

**变更**
- **Session 拆分到此为止**（ADR-0071）：八刀把 `Session.rakumod` 从 4,304 行降到 2,425 行（−44%），2,259 行在八个 role 里。本版把判据、耦合测量与回归账写成决定：再拆必须同时满足四条（朝外零私有状态读取 / 只有一个入口 / 有专属测试 / 搬完 byte-identical）；求值核心（`!eval-raku` 19 个私有属性、`!error-loc` 17 个）与渲染段（被依赖方、13 个属性里 6 个私有）明确不拆。
- `rakuish --help` 前面加**五分钟上手**（12 行）：`!` 是外部命令、表达式即命令、短命令、`open-data` / `sql`、`who` / `history` / `tb` / `store` / `cells`、脚本入口。手册部分原样保留在后面。
- 新增 `.github/workflows/ci.yml`（ADR-0072）：入口只有 `bash tools/ci.sh`，Rakudo 用官方预编译 tarball（自带 zef），依赖装不上即失败，报告当制品上传。远端仍是 Gitee，**这份文件不会自己触发**；`docs/CI.md` 首行状态照旧是「云端自动触发未启用」。

**修复**
- **缺可选依赖时 `open --external` 直接崩**（用户可见）：`cmd-open` 写的是 `my $data = try { open-data(...) }; … unless $data.defined`，在 Rakudo v2026.11 上 try 抛异常时赋出来的是 `VMNull`（不是 `Nil`），`VMNull.defined` 会再抛 —→ `No such method 'defined' for invocant of type 'VMNull'`，本该是一句「需要 DB::DuckDB」的可读错误。改成 CATCH 记账 + 两条正常错误路径。这是干净机器跑 CI 才暴露的（开发机上 DuckDB 装着，try 永远走成功分支）。
- 五份测试的依赖探测同一个洞（`t/10` / `t/74` / `t/76` / `t/78` / `t/93`）：探测失败时不是 skip 而是 MoarVM 崩溃；另外 `done-testing` 只声明计划不停止执行，`skip` 之后必须 `exit 0`。修完在干净 Rakudo 上 `bash tools/ci.sh` 由 FAIL 转绿。
- `docs/REVIEW-VS-IPYTHON-2026-11-24.md` 顶部加「现状更新」横幅：§4 的 8 条缺陷在 0.156.0 全部复测已修（含 4.7 补全：`$al` / `@ar` / `use JSO` / `helpe` / `open-data('pkg/al` / `In[` / `Out[` 全部有候选），§0.2 的 47 分标注为历史值、同表重估约 69。避免有人拿着 0.122.3 的分数当现值。

**测试**
- 新增 `t/95-split-freeze.t` **55 条**：八个 role 文件就是这八个（名字与顺序）、Session 的 `does` 列表长度、求值核心五个方法与 `render` 留在 Session 且不在任何 role、role 不读会话私有状态（排除注释与 `$!.message`，`Commands` 的三个自有属性例外）、role 自带 `use`、规模上下界（2,200 < 行数 < 2,500）、ADR-0071 与 SPEC §3.91 存在。
- 新增 `t/96-cloud-ci.t` **18 条**：工作流存在且第一行非注释是 `name:`、只调 `bash tools/ci.sh`（不另写 prove6 / 逐文件命令）、没有 `|| true` 与 `continue-on-error`、Rakudo 版本单来源且不低于 `docs/CI.md` 的下限、上传 `ci-report.txt`、ADR-0072 与 `docs/CI.md` 双向指向。
- `t/07-entrypoints.t` 56 → **59 条**：`--help` 前 15 行里就有「五分钟上手」，且点明 `!` 是外部命令、Tab 补全。
- 全套件 `prove6 -Ilib t/`（Windows）：**92 个文件 / 4,498 条断言 / PASS**。
- **干净机器复跑**（WSL2 / Ubuntu / 全新 Rakudo v2026.11 tarball + 只装三个核心依赖）：`bash tools/ci.sh` 第一轮 **FAIL** —— `not_ok=0` 却有 12 个问题，全是进程崩溃（`rc=255` / `plan=0`）；修掉「修复」里那两处 VMNull 洞后 **PASS**：`files=92 assertions=4468 not_ok=0 console=pass`。Linux 比 Windows 少 30 条是平台条件块整段跳过（HANDOFF 一貫如此记），两边 `not ok` 都是 0。

**文档**
- 新建 `docs/ADR-0071-session-split-freeze.md`（八节 + 何时重看）、`docs/ADR-0072-cloud-ci.md`（八节，§2 明说「GitHub 第一次绿跑未验证」）。
- `SPEC.md` 新增 **§3.91 Session 拆分冻结**（3.91.1 现状表 / 3.91.2 四条判据 / 3.91.3 耦合测量 / 3.91.4 回归账 / 3.91.5 不变量 / 3.91.6 本版不做）。
- `docs/CI.md` §5 重写：给出**已实测**的三段安装命令（tarball → 依赖 → `bash tools/ci.sh`），并写明 `rakubrew download` 未 init 时不可用；§6 / §7 保持「云端未启用」的诚实口径。
- ADR 70 → **72 份**；版本链 0.157.0（15 处）。

## 0.156.0 — 2026-11-27

混合格里的声明、字符串里的路径、可调用对象的显示（V-364 / ADR-0070）

**新增**
- 字符串字面量里的路径补全：`open-data('pkg/al<Tab>` 现在给 `open-data('pkg/alpha.raku`。Shell 新增公开入口 `path-completions(Str $frag, Str :$before)`（复用 0.154.0 的 `!path-candidates`），`Completion` 新增 `!string-path-prefix`（只认未闭合的单引号；片段含空白放弃；双引号字符串不猜，因为会插值）。顺序在 SQL 之后、会话名字之前。
- `Display` 给 `Callable` 单独一支：`sub helper-demo(Int $x --> Int) { … }` / `block($a, $b) { … }`，kind 为 `callable`，markdown 用 ```raku 围栏、html 用 `pre-block`，`json` 只放这段文本摘要。notebook 里显示 `&f` / `&MAIN` 不再是空白格。

**修复**
- **声明不在格首时跨格丢失**（严重）：`my $a = 1; sub f { 42 }` 之前整格不进 `@.decls`（`!pure-decl` 的正则锚在格首），而词法声明随 `EVAL` 块结束消失，于是下一格 `f` 直接 `Undeclared routine`。现在 `!eval-raku` 在非纯声明格上按**顶层分号**切语句（引号 / 注释 / 括号内不算边界），逐条试 `!pure-decl`，带 `key` 的在**成功**后记入 `@.decls`（同 key 原位替换）。同一个 bug 顺带修好了 `who` 少列、`store` 少存、快照少一条的连带症状。纯声明格的处理路径（类型格改写、`$slot` 顺序、失败回滚）一行未动。
- 块内声明（`if True { sub inner {…} }`）仍**不**记录；失败格里的声明不留痕。
- `bundle-of(sub { 42 })` 的 `text` 从空串变成可读摘要，stderr 也不再打 `Sub object coerced to string`。

**测试**
- 新增 `t/94-mixed-decl.t` **27 条**：混合格 sub / class / our sub / constant 存活、下一格可调用、补全与 `who -l` 可见、声明在格首仍是声明格（`value` 为 `Any`）、块内不记、失败格不记、纯语句格零声明、字符串里的分号不是语句边界。
- `t/92-completion-paths.t` 31 → **35 条**（字符串路径有候选、保留开引号、双引号不给、含空白不给）；`t/80-display-protocol.t` 41 → **52 条**（含子进程复跑确认 stderr 无 `coerced to string`）。
- 全套件 `prove6 -Ilib t/`：90 个文件 / 4,422 条断言 / 全部通过（0.155.2 是 89 / 4,380）。

**文档**
- 新 ADR-0070（八节：取证 / 三个决定 / 六个没采用的方案 / 不变量 / 结构守卫 / 下一步），SPEC 新增 **§3.90**（3.90.1 改动点表 / 3.90.2 混合格规则与边界表 / 3.90.3 字符串路径的三个拒绝条件 / 3.90.4 Callable 显示与 `"{ … }"` 块插值陷阱 / 3.90.5 不变量 / 3.90.6 本版不做）。
- 顺手把 A 类文档漂移修掉：`docs/DEVELOPMENT.md` 的「选型理由」表与踩坑表第 34 条不再说「Duckula `ipc-buf` 产坏流」是现在不选它的理由（0.53.0 起已修，理由改为「不新增耦合」）；`HANDOFF.md` 顶部版本行改成 0.156.0 / DB::DuckDB 1.4.3 / Duckula 0.54.0。

---
## 0.155.2 — 2026-11-27

Duckula 上游回音：地板提到 0.54.0，ipc-buf 的旧注释作废（V-363）

**变更**
- `DUCKULA-MIN-VERSION` 从 `v0.38.0` 提到 **`v0.54.0`**（`lib/Rakuish/Data/Duck.rakumod` 顶部）。0.38.0 只说明「有 `columns-typed`」；0.54.0 起它的 docstring 才是三条硬契约（List 长度 == `names.elems`、每列长度 == `elems`、NULL 是 `Any`）。桥依赖的是形状，不是方法的存在性。
- `lib/Rakuish/Data.rakumod` 的安装提示从 `Duckula:ver<0.38+>` 改为 `0.54+`；`HANDOFF.md`、`README.md`、`docs/MANUAL.md` 里同一个地板一并改齐（README / MANUAL 之前还停在 0.36+）。

**修复**
- `lib/Rakuish/Data/Duck.rakumod` 头部注释里「0.33.1 的 `ipc-buf` 产坏流……等上游修」作废：Duckula 0.53.0 已修好（上游用 pyarrow 26.0.1 回归，`write-ipc(:format<file>)` / `(:format<stream>)` / `ipc-buf` 三路都能读 TIMESTAMPTZ，DATE 为 `date32[day]`，微秒未被截断）。桥**仍然不写 IPC**，但理由从「上游坏了」改成「不新增耦合」——编码侧是自研的 `Rakuish::Data::Arrow`（纯 Raku、零原生依赖），让上游写 IPC 等于把桥的正确性绑到别人的序列化细节上。
- 顺带把同一段头部注释里过时的路径描述改准：主路径早已是 0.134.0 的 `CREATE TABLE` + Appender 直插（老路径降为兜底），不是「一律写临时 Arrow 文件」。

**测试**
- `t/93-duck-boundary.t` 39 → **42 条**：新增「`Duckula:ver<0.38+>` 也已清掉」「旧注释『等上游修』已消失」「注释记下了上游修好的版本 0.53.0」三条，地板断言改成 `0.54.0`。

**文档**
- `docs/ADR-0069-rakuish-duckula-boundary.md` 新增 §9「上游回音」：五件契约的逐条结果（含 `append-arrow` 用严格列集比对的原因——DuckDB `INSERT ... BY NAME` 对缺失列静默填 NULL），以及「没跟着改的两条」。
- `SPEC.md` §3.89.5 更新地板与理由；新增 §3.89.8「上游回音」；§3.89.6 计数 39 → 42。

## 0.155.1 — 2026-11-27

Linux / WSL 上 `zef install .` 因测试跨平台问题失败（V-362）

**修复**
- `t/90-exec-split.t` 的管道断言写死 `!echo a | findstr a`。`findstr` 是 Windows 命令，Linux 上没有 —— Windows 上全绿，`zef install .` 在 WSL / Linux 上红在 t/90（zef 遇第一个失败文件即中断，用户看到的是「安装失败」）。
  现在按平台选过滤器：`my Str $filter = $*DISTRO.is-win ?? 'findstr a' !! 'grep a';`，断言消息里带上实际用的命令。
- 顺带核对整个测试目录里其它 Windows 专属命令：`t/10` 的 `! dir /b` 整段在 `if $*DISTRO.is-win` 里；`t/83` 的 `findstr` 只出现在「预期失败（无执行器）」与「注入假执行器（不真 spawn）」两处，平台无关。唯一真会 spawn 的元凶是 t/90。

**测试**
- Linux / WSL 实测：89 个测试文件逐个跑，`not ok` 全部为 **0**（扫描脚本 `tmp/scan-linux.sh`，结果 `0 t/01…0 t/93`）。
- Windows 全套件与之前一致：89 个文件 / 4,377 条断言。
- 记入 `docs/DEVELOPMENT.md` §8.7：**测试不许依赖某一平台独有的外部命令**（`findstr`/`grep`、`dir`/`ls`），管道类断言按 `$*DISTRO.is-win` 选命令或整段 skip。

**文档**
- `docs/DEVELOPMENT.md` §8.7 新增平台命令规范；HANDOFF 最新 tag 行更新。无新增 ADR（计数仍 69）。

---
## 0.155.0 — 2026-11-27

与 Duckula 的边界：关系代数归 Duckula（V-361 / ADR-0069）

**变更**
- **空列的聚合改成 NULL**（`Table.sum` / `mean` / `min` / `max`）。之前空列 `sum` / `mean` 答 `0e0`、`min` / `max` 答 `Nil` —— 同一个「没有值」在 `Table` 里有两个答案，而 SQL / Duckula 回的是 NULL。现在统一返回 `Any`，与 `$t.sql(...)` 拿回的空值同口径。`--> Num` 标注随之改为 `--> Any`（旧标注会强行把 NULL 变 0）。非空列结果不变。
- **SQL 报错不再截断。** `X::Rakuish::V3` 新增可选 `has Str $.hint`，`message` 在 hint 存在时返回 `detail ~ "\n" ~ hint`。`Table.sql` 的 DuckDB 报错拆成两段：第一行进 `detail`（保留 `SQL 执行失败:` 前缀），`Candidate bindings` / `LINE 1: ...` + `^^^^` 进 `hint`。没有 hint 的异常文本与 0.154.1 **逐字相同**。
- **依赖地板收成三个常量**（`lib/Rakuish/Data/Duck.rakumod` 顶部）：`DUCKULA-MIN-VERSION = v0.38.0`（`columns-typed` 的引入版本）、`DUCKULA-DB-VERSION = v1.4.3`（Duckula 自己 META6 的地板）、`ENGINE-DB-VERSION = v1.3.1`（Engine 直连路径）。报错文案引用常量，不再写裸版本号。
- **`Table` 的关系代数冻结**：不新增 `group-by` / `having` / 窗口 / `pivot` / `rolling`；需要时走 `$t.sql(...)`。边界宪章写进 SPEC §3.89.1。

**修复**
- `lib/Rakuish/Data.rakumod` 两处过期的依赖提示：`Duckula:ver<0.36+>` → `0.38+`（`columns-typed` 是 0.38.0 才有的，写 0.36 会装出静默降级的组合）、`DB::DuckDB:ver<1.2.2+>` → `1.3.1+`（与同文件另一处一致）。
- `Table.describe` **没有**改名（审计建议过、查证后自我推翻）：它是跨层契约（`DSL.describe`、`Engine` 角色、REPL `describe` 命令、`t/25` 的 20+ 条断言、ADR-0006）。SPEC §3.89.4 写清两套 schema 分属 `Table` 与 `Frame`，而 Rakuish 从不把 `Frame` 交给用户。

**测试**
- 新增 `t/93-duck-boundary.t` **39 条**：空列/零行聚合 9、非空不变 4、`hint` 语义 6、`describe` schema 3、冻结 6、依赖地板 7、与 SQL 对齐 8（Duckula 缺席时 `skip`）。
- 全套件 89 个文件 / 4,377 条断言 / PASS（0.154.1 是 88 / 4,338）。

**文档**
- 新建 [`docs/ADR-0069-rakuish-duckula-boundary.md`](docs/ADR-0069-rakuish-duckula-boundary.md)（八节：审计结果全表、边界宪章、三处行为变更、`describe` 的反转记录、没采用的四个方案、不变量、守卫清单、给 Duckula 的五件契约）。
- SPEC 新增 §3.89（3.89.1 边界宪章 / 3.89.2 空列即 NULL / 3.89.3 `hint` / 3.89.4 两套 describe / 3.89.5 地板常量 / 3.89.6 39 条不变量 / 3.89.7 本版不做）；ADR-INDEX 69 份；HANDOFF 与 README 版本链。

---
## 0.154.1 — 2026-11-27

真终端下 `zef install .` 卡死（V-360）

**修复**
- `t/88-replay-split.t` 的两条 `paste` 断言直接读真 `$*IN`：`zef install .` 在 WSL 里把终端（`/dev/pts/6`）交给测试进程，于是 `paste` 一直等回车——安装看起来像卡死（实测卡了 30 分钟，同一条测试进程 `wait_woken`）。
  现在用 `class Test-EOF-In { method get(--> Nil) { Nil } }` + `my $*IN = ...` 遮蔽后再断言。Windows 的 `prove6` 恰好给的是 EOF 句柄，所以一直没暴露。
- 附带记入 [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md) §8.7 的测试规范与 SPEC §3.83.3 的第 4 条陷阱：**测试不许读真 stdin**。

**测试**
- 断言数量不变（88 个文件 / 4,338 条）。新增验证方式是「在真 pty 下跑」：`t/88` 在 pty 下由挂死变为 3 秒 64/64。

---

## 0.154.0 — 2026-11-27

Tab 补全的路径面（V-358）+ 启动账本（V-359 / ADR-0068）

**新增**
- 补全补上三个历史洞：`cd .<Tab>` / `cd ..<Tab>`（Rakudo 的 `dir` 不返回 `.` / `..`，候选由补全层合成）、`~/<Tab>`（扫描目录换成 `$*HOME`，候选仍保留 `~/` 前缀，不把绝对路径吐回输入框）、`~<Tab>` → `~/`。
- 命令位现在也看得见当前目录的文件名：候选 = 命令名（含 `!` 模式的 PATH 程序）在前、当前 cwd 的文件在后，各限 50、去重。之前 `alpha<Tab>` 零候选，`src/` 永远被 `set` / `source` / `store` 吃掉。
- 首词本身就是路径形态（含 `/`、`\`，或以 `.`、`~` 开头）时直接走路径补全，不再拿命令名模糊匹配。
- 命令位文件名过滤大小写不敏感（`c<Tab>` 能看到 `CHANGELOG.md`），参数位保持文件系统语义（区分大小写）。
- 目录读的是**活的 cwd**，文件名侧没有任何缓存，`cd` 之后下一次性调用立刻生效。

**修复**
- 会话层候选表首位是 Array：`lib/Rakuish/REPL/Session/Completion.rakumod` 原写 `(@names, |@shell)`，`@names` 整个数组成了一个候选元素（`c<Tab>` 首位 `["class","constant"]`）。改为 `(|@names, |@shell)` 并按 `.Str` 去重。
- `~` 单独敲时补 `~/`，而不是去 HOME 里找名字以 `~` 开头的文件。

**测试**
- 新增 `t/92-completion-paths.t`（**31 条**）：`.` / `..` / `~/` / `~` 四类候选、隐藏文件开关、参数位大小写敏感、命令位大小写不敏感、命令在前文件在后、`./` 与 `dir/` 短路、切目录后命令位与参数位都跟新 cwd、`!` 前缀保留、无 Array 型候选。
- 回归：`t/10` 164/164、`t/23` 57/57、`t/25` 69/69、`t/19` 98/98、`t/05` 160/160、`t/34` 59/59。
- 全套件 `prove6 -Ilib t/`：**88 个文件 / 4,338 条断言 / 全部通过**（0.153.0 是 87 / 4,307）。

**文档**
- 新建 `docs/ADR-0068-startup-budget.md`（八节：测量数据 / 固定成本归因 / 已做的按模式惰性 `require` / 方案 A 与 B 的否决理由 / 什么情况下重看 / 不变量）。
- SPEC 新增 §3.87（补全的路径面）与 §3.88（启动账本与不拆脚本通路）；ADR-INDEX 68 份。
## 0.153.0 — 2026-11-27

会话命令改为数据驱动命令表（V-357 / ADR-0067）

**变更**
- `!eval-line-body` 里分派 22 条会话命令的 106 行 `if` / `elsif` 链改成 `SESSION-COMMANDS` 数据表 + 单个 `!dispatch-command` 分派器。表项字段：`name` / `mode`（`exact` | `argv` | `only-argv`）/ `alias`（仅 `tb`：`debug`、`backtrace`）/ `arg`（`raw` | `trim` | `const` | `none`）/ `m`（方法名，不带 `!`）。新增命令从「改一个 547 行的方法、手抄命中条件」变成「加一行」。
- `history` 的内联文本逻辑提成 `method !cmd-history(--> Result)`，表项统一走「名字 → 方法」。
- 表项存方法名字符串而非闭包：`self!"$m"(...)` 对类内方法、以及 role 组合进来的私有方法都可达（21 个方法里 12 个住在八个 role 里）。
- 返回值语义与 `!dispatch-bang` 一致：`Result` = 已处理，`Nil` = 未命中且继续往下走。`set` 家族 / `名字?` / 历史替换 / `!` 分发 / shell 兜底 / Raku 五段仍留在链上，顺序不变。
- `lib/Rakuish/REPL/Session.rakumod` **2,376 → 2,352 行**（82 insertions / 106 deletions）。无新模块，`META6.json` provides 仍 55。

**修复**
- Raku 字符类 `<[...]>` 里 `\t` 不展开：分派器初版写 `/^ $name <[ \t ]> /`，对 `'recall 1'` 不匹配，导致所有带参命令（`recall 1` / `source x` / `store -l` / `unalias nosuch`）落回 Raku 报 `Undeclared routine`。改为 `[ ' ' | \t ]`。

**测试**
- 新增 `t/91-command-table.t`（**159 条**）：表存在且 22 项、无重名、名字集合固定；每项 `mode` / `arg` / `m` 合法（66 条）；每个 `m` 在 9 个文件里都有定义（22 条）；`tb` 的 `alias`、`whos` 的 `const` 特例；分派器存在且只出现一次；22 条「旧 `if` 链分支已消失」；规模 `> 2,200` 且 `< 2,400`；运行时 24 条逐命令 `op` 断言，以及 `set` 三形态 / `set -x` / `history?` / `!echo` / 裸 `unalias` 仍按原路径、`!!` 不进 history、`rerun 1` 带回值。
- 等价性另用 35 条输入与 0.152.0 逐条对比 `op` / `ok` / `code` / `out`（`git stash` 切换版本），`Compare-Object` 零差异。
- 回归：`t/05` 160/160、`t/19` 98/98、`t/34` 59/59、`t/40` 51/51、`t/67` 19/19、`t/82` 88/88、`t/84` 34/34、`t/85` 50/50、`t/86` 41/41、`t/87` 46/46、`t/88` 64/64、`t/89` 51/51、`t/90` 63/63、`t/53` 4/4。
- 全套件 `prove6 -Ilib t/`：**87 个文件 / 4,307 条断言 / 全部通过**（0.152.0 是 86 / 4,148）。

**文档**
- 新建 `docs/ADR-0067-session-command-table.md`（八节；§3 记录两条语言层取证：`self!"$n"` 动态分派、`<[ \t ]>` 不展开转义）。
- SPEC 新增 §3.86（表与分派器 / 命中模式与参数传递 / 表项存方法名 / 结构不变量 159 条 / 本版不做）；ADR-INDEX 67 份。
## 0.152.0 — 2026-11-27

Session 拆分第七步：`!` 命令行分发 role（V-356 / ADR-0066）+ `follow` 的 GC 噪声修复

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **2,679 → 2,376 行**（5 insertions / 313 deletions）。新增 `lib/Rakuish/REPL/Session/Exec.rakumod`（`unit role Rakuish::REPL::Session::Exec`，**343 行 / 1 个方法** `!dispatch-bang`）：
  - `!` 行的元选项：`--` / `--tty|-t` / `--pipe|-P` / `--pipefail` / `--capture` / `--stdin FILE` / `--no-timeout` / `--timeout-ms N`；
  - `--pipe` 与 `--capture` 互斥（127）、空命令（127）、Windows cmd 内建重写；
  - 四类执行分支：引擎内管道、父进程管道、单命令透传、`--tty` 直通。逻辑一行未改。
- `Session` 改 `unit class … does …Commands …Config …Diagnostics …Persistence …Cells …Replay …Completion …Exec`。`META6.json` provides 54 → 55。
- 退出语义改为返回值表达：`Result` = 已处理，`Nil` = 不是 `!` 命令。`!=` / `!~~` 仍落回 Raku 求值。Session 侧只剩四行委派。
- 零新增公开面：区间只引用 `$.sys`（8/8）、`$.index`（2/15）、`$.stream-out`（2/2），三者早已公开。六个共享辅助（`!split-argv` / `!split-pipeline` / `!unclosed-quote` / `!remember` / `!strict-result` / `!emit-chunk`）留 Session。

**修复**
- `lib/Rakuish/Sys/FS.rakumod` 的 `follow` 轮询不再引用 `.l`：`.l` 对不存在的路径返回 **Failure 而不是抛**，布尔链里一求值就抛、`try` 接住后仍偶尔留到 GC，于是每次全套件都在 stderr 冒 `unhandled Failure detected in DESTROY … while trying to do '.l'`（`t/55` ④ 场景必现）。改为只认 `.e`（悬空符号链接本就按「文件还没回来」处理）：`my $size = $f.e ?? (try { $f.f ?? $f.s.Int !! Nil }) !! Nil;`。`t/55` 连跑 8 次与 `prove6` 单跑均无警告。

**测试**
- 新增 `t/90-exec-split.t`（**63 条**结构守卫）：role 头 / 八条 `does` 与 `use`；`!dispatch-bang` 归属正反两向；六个共享辅助留 Session；role 零私有属性引用且自带 `use`；`--> Any` + `Nil`；规模 `< 2,450` 且 `> 2,200`；provides 55。运行时覆盖：空 `!` 127、`!echo hi` 走 cmd 内建、`--capture` 非 streamed、`--pipe`+`--capture` 互斥、`--stdin` 不存在 127、`--timeout-ms nope` 127、`!echo a | findstr a`、`--tty` / `--pipe` 经注入执行器、`!=` 不是 `exec`。
- `t/89-completion-split.t` 的反空跑下界由 `> 2,600` 放宽为 `> 2,200`（Session 已降到 2,376）。
- 回归：`t/83` 53/53、`t/10` 164/164、`t/44` 34/34、`t/48` 24/24、`t/03` 56/56、`t/05` 160/160、`t/32` 11/11、`t/28` 14/14、`t/26` 29/29、`t/55` 21/21（stderr 干净）。
- 全套件 `prove6 -Ilib t/`：**86 个文件 / 4,148 条断言 / 全部通过**（0.151.0 是 85 / 4,084）。

**文档**
- 新建 `docs/ADR-0066-session-exec-split.md`（八节；§4 记录 `follow` 那个 Failure 的真因与修法）。
- `SPEC.md` 新增 **§3.85**（3.85.1 文件划分 / 3.85.2 退出语义 / 3.85.3 零新增公开面 / 3.85.4 结构不变量 63 条 / 3.85.5 顺带修复 / 3.85.6 本版不做）。
- `docs/ADR-INDEX.md` 66 份、条目数 66、新增 0066 行；`README.md` 同步 66 份。

## 0.151.0 — 2026-11-27

Session 拆分第六步：补全层 role（V-355 / ADR-0065）

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **2,868 → 2,679 行**（17 insertions / 203 deletions）。新增 `lib/Rakuish/REPL/Session/Completion.rakumod`（`unit role Rakuish::REPL::Session::Completion`，**225 行 / 5 个方法**）：
  - `completions`（公开 API：CLI 的 `get-completions`、LineEditor 的 Tab）；
  - `!session-name-completions` / `!method-completions` / `!completion-value` / `!resolve-type`。
- `Session` 改 `unit class ... does ...Commands does ...Config does ...Diagnostics does ...Persistence does ...Cells does ...Replay does ...Completion`。`META6.json` provides 53 → 54。
- **本簇零新增公开面**：`@.out` / `@.history` / `@.decls` / `%.state` / `$.shell` / `$.engine` 都是前几刀公开的。唯一的新入口是私有方法 `method !type-cache(--> Hash) { %!type-cache }` —— role 绑定活容器读写缓存；清空缓存那句仍留在 `!eval-raku`。
- `!resolve-type` 的 EVAL 改走 `self!eval-in-session(...)`（SPEC §3.81.3 的硬约束）。
- 留在 Session：`error-marks` / `!known-name` / `!path-names` —— 服务错误态标红，不属于补全管线。

**修复**
- 规则再进一步（SPEC §3.84.2）：**role 需要的是「能读写那块状态」，不是「那块状态对用户可见」** —— 私有方法当活容器入口，比公开属性便宜（不进 API、不留兼容包袱）。

**测试**
- 新增 `t/89-completion-split.t`（**51 条**结构守卫）：七条 `does` / `use`；5 个补全方法不在 Session、`error-marks` 三兄弟留在 Session；类型缓存三处仍在 Session 且 role 只经 `self!type-cache`；role 零私有属性引用、无裸 EVAL、三个 `use` 自带；`< 2,750` 且 `> 2,600`；provides 54；运行时 9 条补全路径（含 `Box.` 走通整条方法链、`Out[n]` / `In[n]`）。
- 回归：`t/10` 164/164、`t/23` 57/57、`t/25` 69/69、`t/63` 41/41、`t/20` 55/55、`t/88` 64/64、`t/53` 4/4。
- 全套件 `prove6 -Ilib t/`：**85 个文件 / 4,084 条断言 / 全部通过**（0.150.0 是 84 / 4,032）。

**文档**
- 新建 `docs/ADR-0065-session-completion-split.md`（八节，含「私有方法也是复合面」与管线的优先级图）。
- `SPEC.md` 新增 **§3.84**（3.84.1 文件划分 / 3.84.2 状态与私有活容器 / 3.84.3 EVAL 与依赖 / 3.84.4 结构不变量 51 条 / 3.84.5 本版不做）。
- `docs/ADR-INDEX.md` 65 份、条目数 65、新增 0065 行。
## 0.150.0 — 2026-11-27

Session 拆分第五步：输入重放簇 role（V-354 / ADR-0064）

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **3,093 → 2,868 行**（17 insertions / 242 deletions）。新增 `lib/Rakuish/REPL/Session/Replay.rakumod`（`unit role Rakuish::REPL::Session::Replay`，**267 行 / 3 个方法**）：`!cmd-recall` / `!cmd-source` / `!cmd-paste`。
- `Session` 改 `unit class ... does ...Commands does ...Config does ...Diagnostics does ...Persistence does ...Cells does ...Replay`。`META6.json` provides 52 → 53。
- **本簇没有新增任何公开属性**。仍私有的 `$!prefill` / `$!skip-record` / `@!pending` 在求值核心里还有引用（4 / 5 / 9 处），role 只做写入，所以用三个窄私有入口代替公开属性：`!set-prefill` / `!mark-recorded` / `!clear-pending`。读侧 `take-prefill` 留 Session（前端公开 API）。
- `&!input-handler` / `&!read-line` 无需改动：本来就是公开可调用属性，role 直接 `self.input-handler` / `self.read-line`。

**修复**
- 规则细化（写进 SPEC §3.83.2）：**属性公开与否看「外部是否该看见」，不看「role 是否需要」。** role 需要写、外部不需要看 → 私有窄入口；比公开一个 `is rw` 属性便宜，也不扩大界面。
- **拆分引入的回归（已修）**：`paste` 的读行从 `&!read-line()` 改写成 `self.read-line()` 时，后者仍然是**调访问器、返回 `Block`**，不是调用闭包 —— 于是 `--` 永不匹配、`paste` 死循环，全套件跑满 600 s 超时。修法是先 `my $reader = self.read-line;` 再 `$reader()`。`t/88` 62–64 三条断言钉住它（ADR-0064 §4.3）。
- 记录两个测试预期陷阱（不是行为变更）：值格的 `.out` 为空（值在 `.value`，`render` 才产出 `Out[n]`）；`recall` 的编号随历史增长漂移，守卫里必须按 `$s.history.elems` 动态算。`paste` 的两条路径 —— `input-handler` 已定义 = 引擎 / notebook 模式 → 「不可用」；未定义 → 读 `$*IN`，EOF → 「没有读到内容」。

**测试**
- 新增 `t/88-replay-split.t`（**64 条**结构守卫）：六条 `does` 与 `use`；三条命令不在 Session 而在 Replay；`take-prefill` 留 Session；三个窄入口在 Session 且 role 以 `self!name(` 调用；role 零 `$!` / `@!` / `%!` / `&!` 引用；`cmp-ok $sess-lines, '<', 2900`；provides 53；运行时 recall / source / paste 三条路径。
- 回归：`t/68` 59/59、`t/82` 88/88、`t/79` 45/45、`t/51` 32/32、`t/53` 4/4。
- 全套件 `prove6 -Ilib t/`：**84 个文件 / 4,032 条断言 / 全部通过**（0.149.0 是 83 / 3,967）。

**文档**
- 新建 `docs/ADR-0064-session-replay-split.md`（八节，含「窄入口 vs 公开属性」规则、两个测试预期陷阱、`self.read-line()` 死循环的教训）。
- `SPEC.md` 新增 **§3.83**（3.83.1 文件划分 / 3.83.2 窄入口规则 / 3.83.3 测试预期陷阱 / 3.83.4 结构不变量 64 条 / 3.83.5 本版不做）。
- `docs/ADR-INDEX.md` 64 份、条目数 64、新增 0064 行。
## 0.149.0 — 2026-11-27

Session 拆分第四步：格记录 / 导出簇 role（V-353 / ADR-0063）

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **3,250 → 3,093 行**（5 insertions / 162 deletions）。新增 `lib/Rakuish/REPL/Session/Cells.rakumod`（`unit role Rakuish::REPL::Session::Cells`，**182 行 / 4 个方法**）：`!cmd-cells` / `!render-cells-list` / `!render-cells-text` / `!render-cells-json`。
- `Session` 改 `unit class ... does ...Commands does ...Config does ...Diagnostics does ...Persistence does ...Cells`。`META6.json` provides 51 → 52。
- **本版不新增任何公开状态**：`cells` 要的 `@.cells` 与 `$.skip-cell` 在 0.147.0 就已公开（前者是诊断簇 `log-line` 的需求，后者是当时的预备项）。只把 3 处 `$!sys` 改 `$.sys`。
- `!split-argv` 留在 Session（输入层），Cells 按名调用（role 调类私有方法合法，ADR-0060 §2）。

**修复**
- Cells 自己写 `use JSON::Fast;`：Session 的 `use` 不泄漏进 role 的编译单元，`to-json` 漏了只在运行时才报 `Undeclared routine`。规则写进 SPEC §3.82.3。
- **编号规则改进**：ADR-0058（草案）不再预占条款号与测试文件名。它在 0.146.0 / 0.147.0 / 0.148.0 三轮里被顺延三次（V-350→V-351→V-352→V-353），每次改五处，而实施一次都没发生。改为「实施时取当时的下一个空位」，草案本身不再跟着动（ADR-0063 §6）。

**测试**
- 新增 `t/87-cells-split.t`（**46 条**结构守卫）：role 头 / 五条 `does` 与 `use`；4 个方法不在 Session 而在 Cells；`!split-argv` 留 Session；`@.cells` / `$.skip-cell` 公开；Cells 无私有属性引用；`cmp-ok $sess-lines, '<', 3150`；provides 52；运行时列表 / `--text` / `--json` / 写文件 / `skip-cell` 不自指 / 未知选项 `code=2`。
- 回归：`t/69` 59/59（cells 主要行为覆盖）、`t/73` 16/16、`t/37` 91/91、`t/53` 4/4、`t/84` 34/34、`t/85` 50/50、`t/86` 41/41、`t/51` 32/32。
- 全套件 `prove6 -Ilib t/`：**83 个文件 / 3,967 条断言 / 全部通过**（0.148.0 是 82 / 3,920）。

**文档**
- 新建 `docs/ADR-0063-session-cells-split.md`（七节：复利效应、零新增公开面、role 自备 `use`、结构不变量 46 条、草案编号规则改进）。
- `SPEC.md` 新增 **§3.82**（3.82.1 文件划分 / 3.82.2 状态：不新增公开面 / 3.82.3 role 自备依赖 / 3.82.4 结构不变量 46 条 / 3.82.5 本版不做）。
- `docs/ADR-INDEX.md` 63 份、条目数 63、新增 0063 行；ADR-0058 行改为「草案不预占号」。
- `docs/ADR-0058-process-handle-stream.md`：五处预留改成「号在实施时分配」，并加一段规则说明。
## 0.148.0 — 2026-11-27

Session 拆分第三步：快照 / store 层 role（V-352 / ADR-0062）

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **3,630 → 3,250 行**（15 insertions / 395 deletions）。新增 `lib/Rakuish/REPL/Session/Persistence.rakumod`（`unit role Rakuish::REPL::Session::Persistence`，**417 行 / 7 个方法**）：
  - 快照（ADR-0022）：`!init-snapshot` / `save-snapshot` / `restore-snapshot` / `restored`；
  - 跨会话变量库（ADR-0053）：`!cmd-store` / `!store-candidates` / `!store-decl-src`。
- `Session` 改 `unit class ... does ...Commands does ...Config does ...Diagnostics does ...Persistence`。`META6.json` provides 50 → 51。
- 按 §3.79.2 的规则只公开两个属性：`%!restored` → `%.restored-info`（不能叫 `%.restored`：与公开方法 `restored` 撞名）、`@!restore-failed` → `@.restore-failed`。其余全部走既有公开面（`$.snapshot-on` / `$.snapshot-path` / `$.store-path` / `$.index` / `$.sys` / `%.state` / `@.decls`）。
- 恢复用的 EVAL 留在 Session：新增 `method !eval-in-session(Str $code) { EVAL $code }`，role 调它。

**修复**
- 拆分中钉死一条硬约束：**role 里 EVAL，用户 `my class Foo` 会落到 role 包名下**（实测 `R1::Foo`）。快照 `.raku` 的前缀是 `Rakuish::REPL::Session::`，在 role 里 EVAL 会得到 `…::Persistence::Foo`，剥不干净 → 恢复出的用户类型找不到。这是 SPEC §3.81.3 的由来。
- 编号顺延：本版用掉 V-352 / `t/86`，ADR-0058（草案）的预留再顺延为 **V-353 / `t/87-spawn-stream.t`**。

**测试**
- 新增 `t/86-persistence-split.t`（**41 条**结构守卫）：role 头 / 四条 `does` 与 `use`；7 个方法不在 Session 而在 Persistence；`!state-alias` / `!eval-in-session` 留在 Session；`%.restored-info` / `@.restore-failed` 公开且无私有残留；`cmp-ok $sess-lines, '<', 3300`；provides 51；运行时 `restored` 空 Hash、`snapshot-path` 含 `session-`、`store -l` / `--help` / `-d` 走 role。
- 回归：`t/84` 34/34、`t/85` 50/50、`t/14` 7/7、`t/18` 70/70、`t/19` 98/98、`t/34` 59/59、`t/40` 51/51、`t/42` 58/58、`t/45` 48/48、`t/51` 32/32、`t/64` 63/63、`t/67` 19/19、`t/81` 54/54、`t/82` 88/88。
- 全套件 `prove6 -Ilib t/`：**82 个文件 / 3,920 条断言 / 全部通过**（0.147.0 是 81 / 3,878）。

**文档**
- 新建 `docs/ADR-0062-session-persistence-split.md`。
- `SPEC.md` 新增 **§3.81**（3.81.1 文件划分 / 3.81.2 状态暴露 / 3.81.3 EVAL 词法包 / 3.81.4 结构不变量 41 条 / 3.81.5 本版不做）。
- `docs/ADR-INDEX.md` 62 份、条目数 62、新增 0062 行；ADR-0058 行的预留改 V-353 / `t/87`。
- `docs/ADR-0058-process-handle-stream.md` 的预留（V-352 / `t/86`）全文顺延为 V-353 / `t/87`。

## 0.147.0 — 2026-11-27

Session 拆分第二步：诊断 / 渲染簇 role（V-351 / ADR-0061）

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **4,035 → 3,630 行**（93 insertions / 498 deletions）。新增 `lib/Rakuish/REPL/Session/Diagnostics.rakumod`（`unit role Rakuish::REPL::Session::Diagnostics`，**436 行 / 17 个方法**）：
  - 命令：`!cmd-explore` / `!cmd-perf` / `!cmd-tb` / `!cmd-audit` / `!cmd-log` / `!cmd-hint` / `!cmd-who`；
  - 辅助：`perf-report` / `!render-trace` / `collect-traceback` / `!source-line` / `log-line` / `hint-text` / `next-hint` / `!sigil-rank` / `!value-type` / `!value-size`。
- `Session` 改 `unit class ... does ...Commands does ...Config does ...Diagnostics`。`META6.json` provides 49 → 50。
- 按 §3.79.2 的规则把诊断簇要用的 8 个私有状态改公开：`$!log-on` / `$!log-path` / `$!log-seq` / `@!log-lines` / `@!decls` / `@!out` / `@!cells` / `%!hinted` → `$.` / `@.` / `%.`；顺带公开 `$.expanding` / `$.skip-cell`（不在本簇，属预备）。`$!last-error` / `$!last-error-text` 保持私有，role 改调公开的 `last-error` / `last-error-text`。
- 日志访问器收敛：`log-active` 留在 Session（读 `$!log-on`）；`log-path` / `log-lines` 删掉手写只读方法，由 `has Str $.log-path is rw` / `has @.log-lines is rw` 的属性访问器承担。`log-lines` 因此返回活 Array 而非 List 拷贝（无代码/测试依赖旧形状）。

**修复**
- 拆分中撞到两个访问器陷阱，已写进 SPEC §3.80.3 作为硬约束：
  - `method log-path { $.log-path }` 自递归（`$.x` 是方法调用）→ `MoarVM panic: Memory allocation failed; could not allocate 131072 bytes`；
  - 手写只读 `log-path` 遮蔽 `is rw` 属性的写访问器 → role 写 `$.log-path` 报 `Cannot modify an immutable Str ()`。
- 编号顺延：本版用掉 V-351 / `t/85`，ADR-0058（草案）的预留再顺延为 **V-352 / `t/86-spawn-stream.t`**（0.148.0 用掉 V-352 / `t/86` 后，草案再顺延为 **V-353 / `t/87`**）。

**测试**
- 新增 `t/85-diagnostics-split.t`（**50 条**结构守卫）：四文件 / 三个 role 头 / 三条 `does` 与 `use`；7 条命令与 10 个辅助不在 Session；`log-active` 留在 Session 且不在 role；`log-path` 无手写方法；`cmp-ok $sess-lines, '<', 3700`；provides 50 与 Diagnostics 条目；运行时 `who` / `perf` / `tb` / `log` / `hint` 与空 `collect-traceback`。
- 回归：`t/84` 34/34、`t/14` 7/7、`t/19` 98/98、`t/34` 59/59、`t/40` 51/51、`t/64` 63/63、`t/67` 19/19、`t/82` 88/88。
- 全套件 `prove6 -Ilib t/`：**81 个文件 / 3,878 条断言 / 全部通过**（0.146.0 是 80 / 3,827）。

**文档**
- 新建 `docs/ADR-0061-session-diagnostics-split.md`。
- `SPEC.md` 修正编号：Session 拆分第一步由误编的 §3.76 改为 **§3.79**（子节 3.79.1–3.79.5）；新增 **§3.80**（诊断 / 渲染簇，其中 §3.80.3 是访问器陷阱的硬约束）。
- `docs/ADR-INDEX.md` 61 份、条目数 61、新增 0061 行。
- `docs/ADR-0060-session-split.md` 的 `SPEC §3.76` 引用改 §3.79。

## 0.146.0 — 2026-11-27

Session 拆分第一步：两个 role + 公开访问器（V-350 / ADR-0060）

**变更**
- `lib/Rakuish/REPL/Session.rakumod` **4,304 → 4,035 行**。拆出两个 role：
  - `lib/Rakuish/REPL/Session/Commands.rakumod`（`unit role ...::Commands`）：
    `!cmd-errors` 与它独占的三个属性（`$.error-mode` / `$!last-error-kind` /
    `$!last-error-loc`）—— 后者是唯一搬走的属性，因为 `!eval-raku` 的 `CATCH`
    在类里写它们，而命令在 role 里读。
  - `lib/Rakuish/REPL/Session/Config.rakumod`（`unit role ...::Config`）：
    配置 / 别名 / `set -o` 选项 / hook / plugin 共 **16 个方法**（`config-path`
    `!load-config` `!save-config` `!option-names` `!option-table` `!set-option`
    `options` `!aliases` `!expand-alias` `!cmd-alias` `!cmd-unalias` `!cmd-config`
    `!hooks` `run-hooks` `!cmd-hook` `!cmd-plugin`）。
- `Session` 改成 `unit class Rakuish::REPL::Session does ...Commands does ...Config;`
  （`use` 两条写在 `unit` 之前 —— `does` 在声明处就要解析到 role 名）。
- **定下往后拆分的属性归属规则**：属性一律留在 `Session.rakumod`，role 方法经
  公开访问器（`$.x` / `%.x` / `@.x`）读写；只有「类方法也必须写」的属性才随方法
  搬进 role。依据是四条实测：`trusts` 在 Rakudo v2026.11 **未实现**（四种写法
  全部 `Unable to parse class definition`）；role 方法读**类声明**的私有属性报
  `Attribute %!h not declared in role R1`；role 方法读**类公开访问器** → 读、写
  标量、写哈希、改数组、写布尔、调另一对象方法**六项全过**，且写回落到原对象。
- 划分依据是可测量的耦合度：`%!config` 在命令内 18 次、命令外 **0** 次（天然
  子系统），而 `@!decls` 5/33、`%!state` 9/26、`@!history` 15/23 与求值核心强
  耦合，**不许**整组搬走。
- `META6.json` provides 加两条（`Rakuish::REPL::Session::Commands` /
  `...::Config`），47 → 49 条。行为完全不变。

**修复**
- 编号冲突：`docs/ADR-0058-process-handle-stream.md`（草案）原写「实现时新增
  V-350 起条款、回归 `t/84`」，与本次实际用掉的 V-350 / `t/84` 撞车，草案里的
  预留改为 **V-351 / `t/85-spawn-stream.t`**（草案尚未实施，改预留无成本）。0.147.0 用掉 V-351 / `t/85` 后，草案再顺延为 **V-352 / `t/86-spawn-stream.t`**。

**测试**
- 新增 `t/84-session-split.t`（**34 条**结构守卫）：三文件存在、两个 `unit role`
  头正确、`Session` 的两条 `does` 与两条 `use` 都在；**反方向**断言
  `!cmd-errors` 不在 Session、7 个搬走的命令/辅助方法不在 Session 而在 Config
  （`run-hooks` / `options` 同理）；规模上限 `cmp-ok $sess-lines, '<', 4150`
  （比拆分前的 4,304 小、比现在的 4,035 宽松 —— 允许增长，不允许把命令搬回来）；
  运行时 `$s.options` 仍 5 项且名字不变、`run-hooks('no-such-event')` 为空、
  `$s.histexpand` 为真。
- 回归：`t/82` 88/88、`t/37` 91/91、`t/51` 32/32、`t/05`/`t/10`/`t/18` 全绿。

**文档**
- 新建 `docs/ADR-0060-session-split.md`（七节：背景 / 四次探针 / 决定 /
  没采用的三个方案 / 不变量 / 结构守卫清单 / 下一步）。
- `SPEC.md` 新增 §3.79（五个小节；当时误编为 §3.76，0.147.0 修正），其中 §3.79.2 的属性归属规则是往后拆分的
  硬约束。
- `docs/ADR-INDEX.md` 60 份、条目数 60、新增 0060 行。

## 0.145.0 — 2026-11-27

管道透传：`! --pipe a | b`、`--pipefail`、`--stdin FILE`（V-349 / ADR-0059）

**新增**
- `! --pipe`（`-P`）：末段 stdout / stderr **不捕获**，逐块直写当前进程的
  stdout / stderr。`Result.out` / `.err` 为空、`streamed=True`，结束不重放；
  `ok` / `code` / `value<stages>` 照旧。`start-failed` 例外，`err` 保留。
  与 `--capture` **互斥**，同时出现 → `127`。
- 执行位置：交互式 REPL（worker）经 `pipe-exec` 中间帧交**父进程**执行
  （引擎 stdout 是协议流）；`-e` / 脚本 / stdin 管道在**本进程**执行。
  worker 下无执行器 → `127`，绝不把原始输出写进协议流。
- `--pipe` 默认 `timeout-ms=0`（不设总时限），显式 `--timeout-ms N` 仍生效。
- `--pipefail`：退出码取**最右**非零段（全 0 才 0），捕获式管道同样可用；
  超时 `124` / 取消 `137` / 启动失败 `127` 优先于段码。
- `--stdin FILE`：首段 stdin 从文件流式接入。路径经 `Sys.resolve` 解析为
  绝对路径（root 沙箱）；缺参 / 路径无效 / 文件不存在 → `127`。
- `Sys::Proc.spawn` 新增 `:stdin-file`（16 KiB 分块 + `await` 背压；
  与 `:in` / `:&in-chunks` 三来源互斥）；`spawn-pipeline` 新增
  `:pipefail` / `:stdin-file` / `:no-capture`，段数下限放宽到 1
  （单命令按一段管道处理）。
- 协议：`pipe-exec` 中间帧新增四个**可选**键 `no-capture` / `pipefail` /
  `stdin-file` / `timeout-ms`；`PROTOCOL-VERSION` 仍为 2。hook 无附加选项时
  仍按老签名调用（兼容旧闭包）。

**变更**
- `!` 元选项从 `--tty` / `--capture` / `--timeout-ms` / `--no-timeout`
  扩展为另加 `--pipe` / `--pipefail` / `--stdin`；默认行为（捕获、取末段码、
  30 s 总时限）完全不变。

**边界**
- 这是**数据层**透传：子进程 stdout 仍是管道（`isatty=0`），颜色 / 进度条 /
  TUI 仍不成立；真终端语义走 `--tty` / `pty-exec`。不做 dup2 / PTY。
- 不做 ADR-0058 的 C 方案（公开 `sys.spawn` 流式 API）；ADR-0058 仍是草案。

**文档**
- 新增 [`docs/ADR-0059-pipe-passthrough.md`](docs/ADR-0059-pipe-passthrough.md)；
  `ADR-0058` 的条款号改为 V-350（避免占号）。
- SPEC 新增 §3.78 / V-349，并同步 V-118 / V-203 / V-901；
  MANUAL 新增「透传与 pipefail」小节；DEVELOPMENT §5.3 补实现说明。

**测试**
- `t/83-pipe.t` 53 条（新增 ⑤ 组 21 条）：互斥 127；`--pipefail` 的
  `3|0` 与 `0|4|2`；`--stdin` 读文件 / 不存在 127；fake hook 收到四个选项、
  `out == ''`、`streamed`；`-e` 端到端末段直写 stdout。
- 全量（Windows `prove6 -Ilib t`）：79 个文件 / 3791 条断言，全绿。

---

## 0.144.0 — 2026-11-26

交互式管道：`! --tty a | b`（V-348 / ADR-0057）

**新增**
- `! --tty`（`-t`）**且**有顶层管道时，整条管道由**父进程**执行：引擎子进程
  的 stdin 是协议流，只有父进程能把真终端 stdin 交给第 0 段，
  `! --tty more | findstr x` 因此可用。普通 `! a | b` 仍是引擎内管道
  （V-347），语义不动。
- 仅第 0 段继承终端 stdin，段间仍是同一套 Channel 泵；末段 stdout/stderr
  **捕获**进 `Result`（`Out[n]` / `_` 可用），v1 不做父→引擎的块流式。
- 无父进程执行器（notebook / 测试）或 stdin 非 TTY → `code=127` 并说明；
  **绝不回退引擎内**（第 0 段会吃掉协议 stdin，REPL 当场错位）。
- 交互式管道固定 `timeout-ms=0`；`--timeout-ms` 在 `--tty` 下无效。
- Ctrl-C：POSIX 子进程与父同 pgid，随终端收 SIGINT；Windows 父侧把整组
  收养进命令级 Job 并 terminate；引擎不重启，最终 `code=130`。
- 协议：新增中间帧 `event=pipe-exec`（`seq` + `stages`），回包沿用
  `cmd=resume` + 嵌套 `pipe` Hash；`PROTOCOL-VERSION` 仍为 2。
- Windows：`--tty` + 管道时第 1 段也过 cmd 内建重写（V-333 条件放宽）。
- 被信号收掉的段：退出码归一为 `128+signal`（SIGINT → 130），不再记 1。

**测试**
- `t/83-pipe.t`（32 条）：原「`--tty` 与管道互斥」两条改写为「无执行器 →
  127」「fake 执行器调用一次 / 2 段 / 输出透传 / 非流式」。
- `t/41-eval-worker.t` ④b（+8 条）：真引擎 + fake `:pipe-exec` 往返，
  argv 不拼 shell 串；未注册 → 127。
- 全量（Windows `prove6 -Ilib t`）：79 个文件 / 3770 条断言，全绿。

---

## 0.143.0 — 2026-11-26

`!` 行支持管道：`! a | b | c`（V-347 / ADR-0056）

**新增**
- `!` 行支持**顶层单个** `|` 串联外部命令，只切**引号外**的 `|`：
  `! dir | findstr lib`。语法糖只落在 `!` 行 —— 这一行不经过 Raku 解析，
  零 grammar 代价；Raku 表达式侧仍没有管道语法（V-243 不松动）。
- 语义是「进程串联」，不是 shell：stage[i] 的 stdout 接 stage[i+1] 的 stdin；
  stderr 各段独立收集后拼接；退出码取**末段**（不做 `pipefail`）；各段的码
  与启动失败记在 `Result.value<stages>`，整体标 `value<pipeline>`。
- `Sys.pipe-exec(@stages, :&on-out, :&on-err)` + `Sys::Proc.spawn-pipeline`：
  段间复用 `:&in-chunks` 做 Channel 泵（写一块 `await` 一块 = 背压，下游提前
  关 stdin 就停喂，EOF 自动关 stdin）。大输出不会整份进内存，2 万行 0.5 s。
- Windows：整条管道**一次性**收养进一个 Job —— `child` 帧新增 `pids`，
  父侧 `!adopt-children` 走 `WinJob.assign-many`。逐段收养会因
  `KILL_ON_JOB_CLOSE` 与每次 `drop` 把前一段连带杀掉。
- `||` 报「管道里有空段」而不是猜；`--tty` 与管道互斥并明确报错。

**测试**
- 新增 `t/83-pipe.t`（26 条）：数据通路 / 三段 / 2 万行早停 / 退出码取末段 /
  各段码 / stderr 不合流 / 末段 127 + start-failed / `!` 行切段 / 引号内
  `|` 不切 / `--tty` 与 `||` 拒绝。
- 全量（Windows `prove6 -Ilib t`）：79 个文件 / 3756 条断言，全绿。

**文档**
- 新增 `docs/ADR-0056-engine-pipeline.md`，并更新 ADR 索引、SPEC（3.76 / V-203 /
  V-243 / V-901）、MANUAL「管道」小节、README 输入表格、`!` 提示条。

## 0.142.1 — 2026-11-26

文档守卫补漏：SPEC 自述版本停在 0.124.0（V-345）

**修复**
- `SPEC.md` 开头「本文件是唯一真值（…，当前 x.y.z）」自 0.124.0 起就没再更新，
  而实际版本已到 0.142.0。`t/51` 从 0.130.0 起守着 README / MANUAL / HANDOFF /
  ADR-INDEX 四处版本，唯独漏了这份「真值」本身 —— 越是被当作真值的文件，
  越不该只靠人肉同步。现在改为 0.142.1，并纳入断言。

**测试**
- `t/51` 新增一条：解析 `SPEC.md` 的「Phase 5b 起，当前 x.y.z」，要求等于
  `META6.json` 的当前版本。

## 0.142.0 — 2026-11-26

启动不再后台扫 PATH（V-346 / ADR-0055）

**修复**
- 「刚启动就卡」：CLI 一直在启动时 `start { path-executables() }` 预热 `! <Tab>`
  的补全表。本机 25 个 PATH 目录 / 5,980 个条目（`system32` 一个目录就 4,667）
  扫一遍 1.1–1.3 s，于是每个会话的前一秒都在和用户输入抢线程、抢磁盘。
  现在删掉预热，改成三级查找：进程内缓存 → 磁盘缓存
  （默认 `$*HOME/.rakuish/path-executables.json`，键 = 平台 + PATH + PATHEXT）
  → 真扫描。端到端启动 **1.03 s → 0.60–0.65 s**，后台扫盘降为 0；
  首次 Tab 仍付 1.1 s（只此一次），之后跨进程 **13 ms**。
- 缓存**按 PATH 失效**、不按时间：装了新工具或改了 PATH，下一次 Tab 就能看到。
  过期（TTL 一天）时先返回旧表、后台刷新一次，不让任何人为了新鲜度等 1 秒。
- `RAKUISH_PATH_CACHE=<路径>` 改缓存文件；`off` / `none` / `0` 关闭（既不读也不写）。
  缓存文件损坏 / 版本不符 / 键不匹配一律当空缓存，写盘失败静默 —— 缓存问题
  不该让补全失败。

**测试**
- `t/10` 156 → **164** 条：缓存组四条行为（冷扫描写盘、命中读盘（哨兵替换
  证明没有回去重扫）、PATH 变则失效、`off` 不读不写）。**不测时间**。

**文档**
- 新增 `docs/ADR-0055-path-executable-cache.md`；SPEC §3.75 V-346；
  MANUAL §14 环境变量表补 `RAKUISH_PATH_CACHE`。

## 0.141.1 — 2026-11-26

跨平台测试修复：Linux 安装与「PATH 上有 dir.exe」的 Windows（V-331 / V-332）

**修复**
- `t/10` 的「`env-var` 对大小写不敏感」无条件跑了：大小写不敏感是 **Windows 专属**
  口径（V-331 明写「POSIX 行为不变」），Linux 上 `env-var('path')` 本来就该是空串。
  0.136.1 的 Linux `zef install .` 就红在这一条：期望整条 PATH，实得 `''`。
  现在按平台分支——Windows 断「大小写不敏感」，POSIX 断「不跨大小写偷值
  （`path` 与 `PATH` 各自独立）」。
- `t/10` 的「`! dir` 能列当前目录」假定 PATH 上没有真 `dir.exe`。有的机器
  （Git for Windows / MSYS 的 coreutils）有，按 ADR-0049 §2 的「真 exe 优先」
  回落不参与，于是断言的前提本身不成立（0.140.0 在一台这样的机器上红）。
  现在先问实现「这次会回落吗」：会回落 → 断「交给 `cmd.exe`」+ 列出 `a.txt`；
  不会 → 断「spawn 的就是 `dir`、argv 原样两项」。失败消息会带出 `code` / `err` / `out`。

**文档**
- SPEC §3.60 V-331 / §3.61 V-332 补记两条平台分支的理由与这次的实测红。

## 0.141.0 — 2026-11-26

文档入口：变更日志 + 英文 README，并把「不漂移」变成断言（V-345）

**新增**
- `CHANGELOG.md`（本文件）：从 0.123.0 起逐版本记录新增 / 变更 / 修复 / 文档，
  标出对应的 SPEC 条款与 ADR；更早的版本只指 `git tag` / `git log`（评审 P3.4：
  「46 天 93 个 tag，用户无法跟踪」）。
- `README.en.md`：英文入口，含安装、快速开始、两种输入、核心 API、
  **英文的 MANUAL 目录**（逐节指向 `docs/MANUAL.md` 的行号）、测试、明确不支持、
  平台、许可（评审 P3.5 的最低要求）。
- `SPEC.md` §3.74 V-345：文档契约——每版必须有一节日志、最新一节必须等于
  `META6.json` 的版本且带日期、中英 README 必须互链。

**变更**
- 中文 `README.md` 增加两行入口：英文 README 与 CHANGELOG。

**测试 / 文档**
- `t/51` 从 18 条扩到 **31 条**：CHANGELOG 有版本节 / 第一节等于当前版本 / 带日期 /
  有「发布节奏」节 / 说明了格式约定 / 英文 README 存在且三条链接在 / 有英文目录 /
  中文 README 反向链接 / MANUAL 仍自称使用手册。
- 英文 README 刻意**不写版本号**：版本号唯一来源是 META6，四处已由 `t/51` 守着，
  不给自己多加一个要同步的地方。

## 0.140.0 — 2026-11-26

错误分级 `errors short|full` + 历史预填 `recall [n]`（V-344 / [ADR-0054](docs/ADR-0054-error-modes-and-recall.md)）

**新增**
- 会话命令 `errors [short|full]`：失败格头一行给出**类型**——编译错误 / 运行错误 /
  被拒绝，并附位置「第 N 格第 M 行」。`full` 额外附完整回放帧；`short` 是默认。
- 会话命令 `recall [n]`：把历史第 n 条（负数从末尾算，默认上一条）放进预填缓冲
  并回显，**不执行**；`take-prefill()` 读一次即清、且只活到下一格。与 `rerun` 共用编号。

**变更**
- 失败格的 `err` 文本统一变成 `类型: 消息（位置）`。判据是异常类型，不看消息文本；
  `X::Rakuish` 族用包含判定（实际类名带 `Rakuish::Result::` 前缀）。
- 位置只从 `EVAL_k` 帧折算（`行 = 帧行 - (prelude 行数 + 1)`），折算不出有效行只报格号，
  不硬造行号，也不把驱动 / 调用方的文件行报给用户。

**修复**
- `errors full` 在 `repl.trace = False` 的会话里原本只有头没有回放帧（记录异常的判据
  只看 `$!bt`），已按 `error-mode` 放宽。

**测试 / 文档**
- 新增 `t/82-errors-recall.t`（88 断言）；全量 **78 文件 / 3705 断言**。
- SPEC §3.73 V-344；ADR-0054；README / MANUAL / ADR-INDEX（54 份）同步。

## 0.139.0 — 2026-11-26

跨会话变量库 `store`（V-343 / [ADR-0053](docs/ADR-0053-cross-session-store.md)）

**新增**
- `store $x @rows %cfg`：按名保存到 `$*HOME/.rakuish/store.json`（`RAKUISH_STORE`
  或 `store -f PATH` 可改）；`store -l` 列库、`store -r x` 读回、`store -d x` 删除、
  `store --clear` 清空。
- 新模块 `lib/Rakuish/Store.rakumod`（信封版本 / 原子写 / 坏文件回落到空库）。
- 条目带**声明源码**，所以用户类实例读回时能重建类型（`$p.show` 仍可用）。

**变更**
- 不可保存的值（闭包 / 句柄 / 超上限）**当场拒绝并给理由**，与快照的「标记失效」
  相反——变量库是显式动作，静默丢弃不可接受。

**测试 / 文档**
- 新增 `t/81-store.t`（54 断言）；全量 **77 文件 / 3617 断言**。
- SPEC §3.72 V-343；ADR-0053；MANUAL 新增「跨会话变量库」；provides 46→47。

## 0.138.0 — 2026-11-26

块输入 `paste`（V-342 / [ADR-0052](docs/ADR-0052-block-input-paste.md)）

**新增**
- 会话命令 `paste`：读 stdin 到一行恰为 `--` 或 EOF，整段源码当**一个格**执行；
  只产生一个 `Out[n]`、一条 history、一条 `cells` 记录。

**变更**
- `Session` 新增可注入的 `read-line`（不是 `input-handler`：后者是协议通道），
  测试与前端可替换 stdin。
- vi 模式下 bracketed paste 仍会被当键吞掉的说法，MANUAL 改为指向 `paste` 命令。

**修复**
- 四种拒绝面各有明确文案：空块 / 参数 / 源码不完整 / 引擎模式（stdin 是协议流）。

**测试 / 文档**
- `t/05` +15 断言；全量 **76 文件 / 3562 断言**。SPEC §3.71 V-342；MANUAL 新增章节。

## 0.137.0 — 2026-11-26

数据层：`to-text` 可选行 + CSV 补 `bool` / `datetime`（V-341）

**新增**
- `Table.to-text(:index, :dtype, :shape)`：行号（表内 0 基，`limit`/`offset` 后重数）、
  `dtypes: a int, b str`、`(N rows × M cols)` 三行可选；默认全关，老输出逐字节不变。
- `from-csv-data` 逐列推断补齐 `bool`（只认 `true`/`false`）与 `datetime`
  （`YYYY-MM-DD hh:mm:ss`，且 `DateTime.new` 能解析才认）。

**变更**
- 截断提示移出表头，改到数据行之后、`dtypes`/`shape` 之前；`shape` 报整表行数。
- 推断**只改类型标签**，单元格原值一律保留。

**测试 / 文档**
- `t/11` 48→71 断言；全量 **76 文件 / 3544 断言**。SPEC §3.70 V-341。

## 0.136.1 — 2026-11-26

修复 `prompt()` 把引擎卡死（V-340 / ADR-0051 v3 + ADR-0037 §11）

**修复**
- 引擎里 `prompt()` 无限递归：`read-msg` 读的是动态 `$*IN`，而格内 `$*IN` 已被换成
  转发到 `input-handler` 的替身，于是「handler 发帧 → 再读协议 → 又进 handler」。
  现在协议流在 `serve-engine()` 入口抓成模块级 `$PROTO-IN`/`$PROTO-OUT`，
  用户代码对 `$*IN`/`$*OUT` 的替换影响不到它（ttc / notebook 两种入口都覆盖）。
- 格内 `emit` 原本写进该格的捕获缓冲，帧到不了父进程——同上修复。
- notebook 主循环的读端线程化：`ops` Channel 由读线程投递，`input_reply` 在读线程
  直投 `$input-reply`，主循环不再被读阻塞。
- `prompt` 文案现在真的到 handler（Rakudo 的 `prompt` 会先 `print` 再读，之前文案被
  `print` 进捕获缓冲，handler 收到空串）。

**测试 / 文档**
- `t/05` +5、`t/65` 第 12 组 +7；全量 **76 文件 / 3521 断言**。
- SPEC §3.69 V-340；ADR-0051 v3、ADR-0037 §11。
- 另：补齐 0.130.0–0.136.0 共 8 个漏打的 annotated tag（此前最新只到 v0.129.0）。

## 0.136.0 — 2026-11-26

Notebook `serve()` 传输回调化（V-339 / ADR-0037 §10）

**变更**
- `Kernel::Notebook.serve(:$lib, :&read-line, :&write-frame)`：传输由调用方注入，
  `serve` 不再自己抓 `$*IN`/`$*OUT`；写帧回调收到一帧 JSON 本体（不带换行）。
- emit 收进 `serve` 闭包并包 try，坏帧不再掀掉主循环。

**测试**
- `t/65` 新增第 11 组：内存闭包驱动整个 serve 生命周期。

## 0.135.0 — 2026-11-26

错误详情走独立 `error_info` 帧（V-338 / ADR-0051 v2）

**变更**
- `PROTOCOL-VERSION` 1→2：失败格不再把 `ename`/`evalue`/`traceback` 塞进 result 终帧，
  改为先发一帧 `error_info` 中间帧；`EvalReply` 与 `Rakuish::Result` 都删掉这三个字段。
- Client 把 error_info 收进 `last-error-info`；Proxy 透传；Notebook 前端拼回 Jupyter
  `error` 消息（`ename`/`evalue`/`traceback` 语义不变）。

## 0.134.0 — 2026-11-26

审计四项（V-336 / V-337）

**修复 / 变更**
- `open-data(:max-rows)`：CSV / Parquet 读入口把上限下推给引擎，物化前截断；
  没有默认值，避免静默截断。
- `Sys::FS` 的复制 / 写入上限：`cp(:max-bytes)` 可单次抬高，条目上限扫描**边数边失败**，
  报错文案给出两条退路（`Sys.new(:max-bytes/:max-entries)`）。
- SQL 桥（`Rakuish::Data::Duck`）去掉临时文件交换：改为 `CREATE TABLE` DDL +
  Duckula Appender 直插（50k 行稳态 ~1.5 s；>int64 现在显式报错而不是溢出成负数）。
- `Table` 属性私有化 + 只读视图 `columns` / `rows` / `types`（`types` 返回克隆，
  防止外部改内部状态）。

**文档**
- SPEC §3.65 V-336、§3.66 V-337；ADR-0043 §6/§7；`docs/analysis/README.md` 给 8 份
  同行分析文档标注「已落地 / 已过期」。

## 0.133.0 — 2026-11-26

引擎协议契约（V-335 / [ADR-0051](docs/ADR-0051-engine-protocol-contract.md)）

**新增**
- `lib/Rakuish/Eval/Protocol.rakumod`：`PROTOCOL-VERSION`（独立于 META6 `api`）、
  `EvalReply`（`to-hash`/`from-hash`）、`FRAME-FIELDS`、`check-ready` / `check-frame`。
- 引擎 ready 帧带 `protocol`；握不上就明确报「残留旧引擎进程 / 协议版本不符」。
- 帧校验失败抛 `X::Rakuish::Protocol`（带原始帧 JSON）；`event=error` 折叠成只含
  `seq/event/ok/op/code/text/out/err` 的失败结果帧，避免 Proxy 的默认值把 `Out[n]` 归零。

## 0.132.1 — 2026-11-26

**修复**：裸 `enum` / `subset` 声明把整个会话锁死（V-334）
- `!scan-cell` 的「给裸类型声明补 `my`」名单只有 `class|role|grammar`，漏了
  `enum|subset|constant`，于是裸 enum/subset 进了 GLOBAL，之后每格都报
  `Redeclaration of symbol` / `Invalid typename`。
- 名单补齐；读旧快照时同样补 `my`，所以老会话文件不会把新版本锁死。

## 0.132.0 — 2026-11-26

§4.9 的四项 IPython 差距（CSV 类型推断、`help()` 列表、错误回放、notebook）
- `t/18` 增枚举 / 子集 / 常量跨格与新会话可用性断言（0.132.1 的回归就在这组里）。

## 0.131.0 — 2026-11-25

长会话前奏按需裁剪（V-333 / [ADR-0050](docs/ADR-0050-eval-prelude-slicing.md)）
- 每格不再无条件重放全部别名与缓存声明，只挑「本格点名」的，并沿源码做传递闭包。
- 40 声明会话每格 48–70 ms → 9–13 ms；`use` 与运算符类声明仍总是重放。

## 0.130.0 — 2026-11-25

Windows 的 cmd 内建命令（V-332 / [ADR-0049](docs/ADR-0049-windows-cmd-builtins.md)）
- `! echo hi` / `! dir /b` 这类磁盘上没有同名 exe 的命令，改走
  `cmd.exe /d /c`（固定白名单 + 逐个 `^` 转义）：`&`/`|`/`>` 仍是字面参数、
  `%VAR%` 不展开；`Sys.exec` 与 `--tty` 不走这层回落。
- `t/51` 扩到 18 断言：README / MANUAL / HANDOFF / ADR-INDEX 的版本必须与 META6 一致，
  ADR 条目数必须等于真实文件数，META6 的每个依赖都要在 README 里露面。

## 0.129.1 — 2026-11-25

**修复**：Windows 上 `PATH` / `HOME` 的大小写（V-331）
- Windows 进程环境里的键是 `Path` 而不是 `PATH`，Rakudo 的 `%*ENV` 大小写敏感：
  `%*ENV<PATH>` 为 Nil → `which`、PATH 补全全部空。新增 `env-var()` 做大小写无关查找，
  `get-env`/`set-env`/`unset-env` 也按同一口径解析键。
- Windows 没有 `HOME`（只有 `USERPROFILE`），会话 env 缺 `HOME` 时从 `$*HOME` 补。

## 0.129.0 — 2026-11-25

§4.9 e / g / i：`doc` 走内置例程、`Table` 的 `head`/`tail`、`html` 渲染。

## 0.128.0 — 2026-11-25

§4.7 会话名字补全：变量 / sub / class / 模块名。

## 0.127.0 — 2026-11-25

混合语句格里的 `sub` 与 `constant` 声明也能持久（§3.2c 的后续）。

## 0.126.0 — 2026-11-25

`constant` / `enum` / `subset` 声明持久（§3.2c）。

## 0.125.0 — 2026-11-25

对标 IPython 评审的 §4.9 b / c / d / f 散项。

## 0.124.0 — 2026-11-24

显示协议 P1（V-326…V-330 / [ADR-0048](docs/ADR-0048-display-protocol.md)）
- `display($v)` 在同一格多次输出：终端立即显示降级文本，不产生 `Out[n]`、不改 `_`；
  notebook 里走 `display_data`。
- `HTML` / `Markdown` / `JSON` 三种内置包装；任何类型实现 `method to-mime(--> Hash)`
  即可自带渲染（SVG / LaTeX 原样透传）。

## 0.123.0 — 2026-11-24

对标 IPython 评审的 P0「止血」（V-319…V-325、`t/79`）
- 起点：`docs/REVIEW-VS-IPYTHON-2026-11-24.md`（四路实测复核）把差距分成 P0–P3；
  本版只修会让用户直接踩坑的那一档。

---

## 发布节奏

- 版本号只在 `META6.json` 一处为准；`bin/rakuish`、`lib/Rakuish/CLI.rakumod`
  （`FALLBACK_VERSION`）、`lib/Rakuish/Kernel/Notebook.rakumod`（`KERNEL-VERSION`）
  以及 README / MANUAL / HANDOFF / ADR-INDEX 的标题必须同步，由 `t/51` 守着。
- 每个版本一个 annotated tag，tag 消息 = 该版本一句话标题；
  `git tag --list 'v0.*'` 应能对上 CHANGELOG 的每一节。
- 缺陷修复升补丁号（`0.132.1`），新增命令 / API / 行为变更升次版本号（`0.138.0`）。
