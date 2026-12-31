# ADR-0112：补全与输入手感打磨（同进程 Keymap 分层、历史优先排序、灰字重绘与候选封顶）

- 日期：2026-12-31
- 版本：Rakuish 1.58.0
- 状态：Accepted（1.58.0）
- 关联：延续 ADR-0105 / 0106（交互手感）、ADR-0109（模糊补全 native 化）、
  ADR-0110（REPL 启动瘦身）、ADR-0111（dev Installation site）。

## 1. 背景

1.57.x 把启动、补全打分、目录枚举和同步 RPC 都压下去之后，真 PTY 实测仍暴露出
一组手感与稳定性问题：

1. **逐键重绘的固定开销**：`suggest-suffix` 每按一键都被 `HlField` 调一次，
   旧实现 `@history.reverse` 复制整张历史并逐条 `.lines[0]`。本机 2000 条
   历史实测 **~6 ms/次**（约 712 条也有 ~2 ms），叠加 `highlight-line`
   让每次击键出现肉眼可见的延迟。
2. **灰字建议实际不出现**：1.50.5 把 live popup 改成 no-op 后，只有
   `HlField.visible-input-field-string` 渲染时读 `LIVE-CACHE`；而
   `LiveComplete` 算完候选后没有触发重绘（`live-menu-show` 是空函数，
   且 `repaint` 还要等下一个 50ms 轮询 tick）。用户停手后输入线程阻塞在
   `read()`，没有下一帧 —— 灰字建议几乎只有「再按一个键」才短暂可见。
3. **候选规模失控**：`! ` 会返回整张 PATH 表（本机 1678 条）、
   `open-data('tmp/` 会返回目录里全部文件（本机 1740 条）。引擎 JSON 编码、
   父进程跨管道解析、菜单归一化都在为几千条候选买单，而菜单只显示 8 行。
4. **候选顺序粗糙**：`Session.!session-name-completions` 的前缀候选最后
   `.sort`，把来源优先级（常用例程在前）冲成字母序：`s` 补成
   `samecase | samemark | say`，`p` 补成 `pairs | pick | pop | print`。
   Shell 命令位同样被 `fuzzy-words` 的前缀分支按字母序排掉 `COMMANDS`
   的声明顺序；历史里反复用过的命令也没有优先权。
5. **`!` 补全混入 Raku 内置名**：真 PTY 输入 `! r` 时，`r` 被当成 Raku
   标识符，候选混入 `! return` / `! repeat`；`! <Tab>` 的命令位又混入
   `COMMANDS` 里不可执行的 Rakuish 内置名，与 `! r` 口径不一致。
6. **后台线程稳定性**（WSL Rakudo 2026.12 真 PTY 复现）：
   - `LiveComplete` 后台线程取历史提示或整行重绘时，直接或经
     `HlField.visible-input-field-string` 读取 `Terminal::LineEditor.history`，
     与主线程并发访问触发 MoarVM `Did not find expected unwind target frame`
     panic（先 `say 6*7` 进历史，再输入命中历史的 `s` 即复现）。
   - `LiveComplete` 的 `complete` 与 `LiveMarks` 的 `error-marks` 同时被
     防抖触发时，二者都把对方的 `in-request` 当成「前台风控」而返回空；
     实测表现为灰字建议时有时无。
   - `live-complete-refresh` 里 `my Bool $hist-hit = suggest-suffix(...).chars`
     把 `Int` 赋给 `Bool` 抛类型错误，被 LiveComplete 的 `try` 吞掉 →
     灰字后处理整行重绘静默失效。
7. **Keymap 耦合**：模式路由、键位表、菜单/提示覆盖层状态、候选渲染与
   provider/渲染锁全堆在 `Keymap.rakumod`，补全/按键/PTY 问题难以分层定位。
8. **裸 Esc 与 PATH 扫描**：单独按 Esc 要等 ANSI 组合键超时才产生动作；
   WSL 下 `path-executables()` 每次重扫 PATH，冷 `! ` 补全要 ~1.1s。
9. **首次 `!` 冷编译与预热时机**：`Rakuish::Sys::Proc` 由 `Sys.proc` 懒加载
   （1.33.3 的启动瘦身）；冷 precomp 下首次 `!` 现场编译一次实测约 **3.9s**，
   且这 3.9s 发生在用户已经敲完命令之后。只把 `Sys::Proc` 加进 ready 后的
   `prewarm-heavy` 还不够：旧实现把整段预热同步跑在 ready 之后，引擎主循环
   仍被一次占满 0.5s（warm）到 4s（冷 precomp），立即敲的首条命令要排队等预热
   完（warm 立即 `!` 770ms、冷 3.5s）。把整段预热挪到 ready 之前能让提示符
   后首条命令不等预热，但会破坏原有「先发 ready / 画乐观 prompt」的启动设计，
   并让提示符本身延迟到 1.75–4.33s。需要的不是挪时机，而是**把预热切成小片、
   在 ready 之后与协议请求协作调度**。

## 2. 决策

1. **`Complete.suggest-suffix` 倒扫 + 早判**：从历史尾部按下标倒扫，
   先做长度与原始串 `starts-with` 判定，命中后才切首行；不再复制
   `@history.reverse`、不再为每条历史构造 `.lines`。
   2000 条历史实测 6 ms → **<0.5 ms/次**；语义（近者优先、单行、历史优先
   于补全候选）逐字节不变。
2. **灰字建议真正主动补画一帧**：新增
   `Keymap::live-complete-refresh($line, $pos, @cands)`（与
   `live-marks-refresh` 同款纪律：渲染锁 + 行/光标 stale 复核 +
   `$cli.output.print/flush`），只在候选确实能产生可见后缀且光标在行尾时
   重画；候选菜单 / 签名提示条 / 符号输入态打开时一律不画。历史已经给出
   灰字建议时（如 `s` 命中 `say ...`）不再冗余整行重画。`LiveComplete`
   算完候选**当轮立即** repaint；轮询 50ms → 25ms，默认防抖 120ms → 100ms。
3. **补全候选在 RPC 边界封顶 200**：`Session::Completion` 定义
   `COMPLETE-LIMIT = 200`，在**完整候选集上算完公共前缀之后**保序截断；
   字符串字面量路径分支同样先算公共前缀再截断。不在 Shell 内部提前截断
   （否则 1740 个文件按序取前 200 可能把公共前缀算得过长，Tab 会插入错误
   前缀）。`@sql` / `@tbl` 等旁路也封顶。
4. **常用名优先 + 历史优先排序**：`Session.!session-name-completions`
   前缀收集去掉 `.sort`，保留 `@user` → 精选内置名 → CORE 常用名单顺序；
   Shell 命令位在「全部前缀命中」时按 `COMMANDS` 声明顺序重排（模糊回退
   仍按 rank）。主线程把最近 64 条历史（旧→新、去重）经
   `CLI → Eval::Proxy → Eval::Server → Session::Completion` 的
   `:history-hint` 传入，在 200 截断**之前**排序：精确整行 > 最近命令词 >
   频次 > 原来源优先级。`!` 行不再进入会话名字补全；`!` 命令位只给 PATH
   可执行文件（`! ` 与 `! r` 口径一致）。
5. **后台 RPC 只让路给前台 eval**：`Eval::Client` 保留前台代际 `$!fg-gen`；
   `complete` / `error-marks` 走 `!request-bg`，只在 `$!eval-pending` 时
   直接返回空。后台请求之间不再因对方 `in-request` 而互相丢弃，改为在
   `io-lock` 上排队；拿锁后仍重查代际与 `eval-pending`，过时请求丢弃。
6. **Keymap 同进程低耦合分层**（不拆进程）：
   - `Keymap::Bindings`：纯键位表（vi/Alt 预设、交互键、符号输入键）与
     duck-typed 绑定适配；
   - `Keymap::Modes`：synthetic-escape、`route-key`（符号/菜单/普通）、
     `route-vi-input` 与 `vi-delegate()` 哨兵；
   - `Keymap::Overlay`：菜单/签名提示/符号输入/历史检索/prompt/suggest
     等覆盖层 UI 状态及迁移方法；
   - `Keymap::View`：fit/pad 宽度、候选归一化、滚动窗口与竖排菜单行纯函数；
   - `Keymap::Services`：provider 槽位、marks 缓存、符号快照、渲染锁、
     当前编辑器、主线程历史快照/hint。
   `Keymap.rakumod` 只保留 `ViState`、`HlField`、`InterruptCLIInput` /
   `ViCLIInput` 这些 TTY / LineEditor 适配，旧公开函数全部转发。五个模块
   为同进程普通模块并登记进 `META6.json` provides，**不引入跨进程按键 IPC**
   （模式切换若拆进程，每键都要 IPC，延迟与生命周期复杂度都高于收益）。
7. **历史跨线程安全**：`Services.history()` 只在主线程读真实 provider，并
   更新 `history-snapshot` / `history-hint`；新增后台只读
   `history-snapshot()`、`history-hint()` 与按所属线程选择的
   `render-history()`。`HlField.visible-input-field-string` 改用
   `render-history()`，`LiveComplete` 只读快照，不再跨线程摸行编辑器。
   锁内工作全程不写 `return`（含辅助子例程），只嵌套 if / 末尾落出。
8. **Esc / PATH / 启动细节**：裸 Esc 用 35ms 单键超时注入合成字节 `0x80`，
   上游前由 `Modes.synthetic-escape` 映射成 `Escape`（Alt 组合键仍正常）；
   `path-executables` native 扫描失败只判一次（`state $native-ok`），避免
   WSL 每次重扫；`bin/rakuish` 与 `tools/rakuish-devsite.raku` 的 manifest
   读取兼容 `PLAT` 缺失；`t/59` 首格等待改为匹配输出行而非回显子串。
9. **首次 `!` 预热改成分片异步调度（保留原启动设计）**：
   `Eval::Server.prewarm-heavy()` 增加 `try { require Rakuish::Sys::Proc; }`，
   但仍保留「ready 先发 → 引擎再预热 → 主循环」与 CLI 的乐观 prompt /
   首格 `finalize-engine` 契约。改动只在引擎内部调度：
   - 预热拆成 22 片：补全子图按模块各一片（Complete / SqlComplete / Doc /
     DslComplete / Methods / Highlight / Session::Completion），首次 native
     `list-dir` 单独一片（避免与首次 `completions` 叠成长阻塞），Shell 首词
     补全、`completions('s')`、`completions('$x.')`、`error-marks`、
     `warm-symbol-cache`、`path-executables-cached` 各一片；重模块 Data /
     Search / Search::Builtin / Chart / Highlight / PosixSpawn / Terminal::API /
     Sys::Proc 各一片。
   - 协议输入改由单独读线程只做 `$PROTO-IN.get` 并投入 Channel；引擎主循环在
     每片之前先 `Channel.poll`，**请求优先**；空闲等待用「请求到达即兑现的
     Promise + 短定时器」，不让 Windows 的 ~16ms 定时器粒度拖慢输入。
   - 空闲门槛：轻片 0.20 s、首次 native/补全热路径 0.40 s、重模块 0.80 s；
     每次请求前后重置活动时间，用户连续敲键 / Tab / eval 时预热自动让路。
     全部跑完后回到纯阻塞 `receive`，不再轮询空转。
   - 预热仍在**引擎主线程**执行（后台线程 require 与主线程 EVAL 抢编译锁会
     出现 NQPMu 崩溃，见 1.49.0 注释）；`RAKUISH_NO_COMPLETE_PREWARM=1` /
     `RAKUISH_NO_HEAVY_PREWARM=1` 仍可分别关闭。
   实测（WSL 真 PTY）：warm 提示符 **0.81–1.14 s**（与原乐观 prompt 一致，
   不再为预热多等）；ready 后引擎空闲约 1.0–1.4 s 预热完成；停 ≥1.2 s 再敲
   首条 `!`：**143.6–147.3 ms**（第二条 37–59 ms），首格 `say` 153.6 ms。
   立刻敲（0.3 s）时预热分片尚未启动（startup marks 里没有任何
   `engine.prewarm.*`），首格 331–427 ms 来自引擎就绪与首次符号缓存收集，
   不是预热阻塞。冷 precomp（删 `Sys::Proc` / `PosixSpawn` 缓存）：提示符
   仍 **0.87–0.92 s**；`posix` 冷片 0.83 s、`proc` 冷片 1.68 s；停 4 s 后
   首条 `!` **133.7 ms**（此前冷启动 3.9 s 编译落在输入之后）。**取舍**：
   单片 `require` 在主线程不可中断，若恰在冷编译片进行中输入，首条命令仍要
   等该片结束（停 1.5 s 时实测 2.4 s，与按需懒加载同量级）；热缓存与足够
   空闲的常见路径不再等预热。

## 3. 不做

- 不按编辑模式 / keymap 拆进程：同一进程内低耦合接口已经解耦，跨进程会让
  每个按键都付 IPC 往返，且进程生命周期与终端所有权更复杂。
- 不把重模块预热挪到后台线程：后台线程 require 与主线程 EVAL 抢编译锁，
  实测 NQPMu 崩溃（见 1.49.0 注释）。也不把预热挪到 ready 之前 / 取消乐观
  prompt：那会破坏原有启动设计，让提示符为预热买单。采用「ready 后分片、
  请求优先、空闲门槛」在主线程协作调度；接受冷 precomp 下不可中断的单个
  `require` 片在用户恰好此时输入时仍会阻塞（与懒加载同量级）。
- 不恢复多行 live popup（1.50.5 的 Enter 劫持教训仍在）；补全交互仍是
  「灰字建议 + Tab 开正式菜单」。
- 不改 `fuzzy-words` 的前缀分支排序（t/57 / t/141 / t/148 的口径与 native
  降级一致性保持）；重排只在 Shell 命令位调用点做。
- 不改公共前缀 / `in-out-completions` / 方法补全等现有上限口径。
- 协议仍 v2、无新 RPC op、无跨进程 IPC；新增的是同进程内部模块（已登记
  `META6.json` provides），不改变外部插件 API。

## 4. 验收

- 本地回归：`t/149-completion-feel.t`（30 条，含 `Sys::Proc` 预热、分片异步
  调度、请求优先 poll、乐观 prompt 恢复与开关守卫）与新增
  `t/150-keymap-layers.t`（136 条）全绿；`t/10`、`t/19`、`t/23`、`t/25`、
  `t/41`、`t/51`、`t/57`、`t/58`、`t/60`、`t/63`、`t/64`、`t/89`、`t/92`、
  `t/104`、`t/134`–`t/143`、`t/146`–`t/150` 全绿。
- WSL（FedoraLinux-45 / Rakudo 2026.12）真 PTY 全量测量：
  - 提示符（乐观 prompt）：warm **0.81–1.14s**；冷 precomp **0.87–0.92s**
    （ready 后引擎空闲 1.0–1.4s 预热完成）；
  - 停 ≥1.2s 后首次 `!`：**143.6–147.3ms**（第二条 37–59ms），首格 `say`
    **153.6ms**；立刻敲（0.3s）时预热尚未启动，首格 331–427ms 为引擎就绪 /
    首次符号缓存收集，不是预热阻塞；
  - 冷 precomp（删 `Sys::Proc` / `PosixSpawn` precomp）：`posix` 冷片
    0.83s、`proc` 冷片 1.68s；停 4s 后首条 `!` **133.7ms**；冷编译进行中
    （停 1.5s）输入仍等当前片结束（2.4s，与懒加载同量级）；
  - 连续 10 条命令首格 `say` **483ms**（预热尚未完成即输入），后续求值
    **31–137ms**（`use JSON::Fast` 137ms）；
  - 逐键输入 150 字符：首字节 p50 **1.44ms**、p95 **7.61ms**、max **9.35ms**，
    0 丢字；
  - 补全：`s` 菜单 39.1ms（`say` 首项、历史灰字）；`op` live 124.6ms / 菜单
    4.4ms（`open`/`open-data`/`open-db`）；`ls ` live 135.5ms / 菜单 6.1ms；
    `p` 菜单 18.6ms（历史 `put` 排在 `print` 前）；`! ` 菜单 117.5ms（历史
    `! echo` 排字母序前）；`open-data('t/` 35.2ms；`$lat` + Tab 17.6ms 补成
    `$latencyVar`；
  - 此前同口径回归：2000 条历史建议无匹配 p50 2.98ms / 尾部匹配 1.45ms；
    突发 38 字符整行 31.36ms；冷 ShiftTab `! ` ~1.1s → 106ms；
  - 菜单 Esc 关闭后继续输入、Alt-b、Ctrl-C 保留输入行的行为回归通过。
- WSL 真 PTY `t/59-feel-pty.t` 7/7 通过。
