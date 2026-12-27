# ADR-0101：模糊补全调优、主题色板与 POSIX 首次 Ctrl-D 根因修复（P3）

- 日期：2026-12-27
- 版本：Rakuish 1.46.0
- 状态：Accepted（1.46.0）
- 关联：SPEC §3.141（V-455…V-458）；演进 ADR-0034（V-282 子序列回退初版打分与裸标识符只回退用户名的取舍）、ADR-0011（色表与 `color`/`NO_COLOR` 开关不变）、ADR-0008（输入中断/退出语义）与 ADR-0098 §3 留下的「P3（模糊补全调优、着色/主题项等）与存量 `t/133` Ctrl-D 基线问题」延期项；不改写 ADR-0034 / ADR-0011 / ADR-0098 / ADR-0100 等历史 ADR 原文。

## 1. 背景与范围

1.45.0（ADR-0100）已把 P2 的 A/B/C/D 全部做完。按仓库路线（ADR-0098 §3 与 P2 计划），剩余 P3 包含三项：

1. **模糊补全调优**：1.3.1 / V-282 的子序列回退（`subsequence-rank`）打分只是「匹配跨度 + 缺口数」，且裸标识符零前缀命中时只在用户自己的名字里回退，内置函数/类型/模块完全不参与。
2. **`theme` 主题色板真生效**：`theme` 键此前全库无人读取，`MANUAL` 配置章与 `t/05` 注释只能把它当作「能存 = 生效」的反例；颜色散落在编译期常量（`Highlight` 的 `my constant S-*`、`Chrome` 的 `BOLD-CYAN` 等）与 `%CLR` 硬编码引用里，运行期无法切换配色。
3. **存量 `t/133` 首次 Ctrl-D 基线问题**：多核热缓存下偶发、单核绑核（`taskset -c 0`）下原版稳定复现「`1+1` 能求值、prompt `[1] >` 已打印，但第一次 Ctrl-D 不退出」；`tools/session-driver.raku` 一直用「5 s 未退出就再发第二个 `\x04` 再等 10 s」掩盖首次失败。

本轮用户指令为「开始做 P3」，对子集选择弹窗未做缩减（跳过），故按完整方案把三项一次收进 `1.46.0`，版本 `1.46.0`，新增本 ADR（ADR 总数 100 → 101）。

硬约束不变：

- 协议版本仍为 **v2**，不新增 RPC op（`symbols` / `eval` 等既有帧格式与字段契约不变）；
- **不新增模块文件**（`lib/` 下 `.rakumod` 仍为 108 个，`META6.json` `provides` 条目不变，`t/52` 断言仍为 109 条）：主题色板集中在 `Chrome`，POSIX 输入句柄类放 `Keymap`；
- 按键热路径不新增 EVAL、内省、文件扫描或 RPC；主题色板是进程内不可变 `Map` 引用读取，模糊打分是纯字符串内存计算；
- `Session.rakumod` 不增行（本次未改 `Session.rakumod`）。

## 2. 存量 `t/133` 首次 Ctrl-D 根因（证据链）

### 2.1 取证过程排除的错误假设

先用插桩驱动 + `stty` + `gdb` 原生栈 + `strace -f` 逐级排查，排除了三个常见猜测：

- **键位绑定或解码错误**：三种 `edit-mode`（emacs / vi / helix）下 `make-cli` 的 `Ctrl-D` 都绑在 `abort-or-delete`，`decode chr(4)` 都得 `'Ctrl-D'`，正常。
- **`Supplier::Preserving` 丢弃早到按键**：实测无人订阅窗口期 emit 的值会缓存并在下一次 `tap` 时补投，不丢键。
- **主线程只是「还没准备好」**：失败现场用 `gdb` 抓原生 C 栈，主线程（Thread 1）栈顶是 `pthread_mutex_lock` → `uv_mutex_lock` → `MVM_io_is_tty`（即 `IO::Handle.t`），锁的 `__owner` 指向另一个卡在内核 `read(fd=0, …, count=0x100000)` 里的 `GeneralWorker` 线程（`MVM_io_read_bytes`）。

### 2.2 `strace` 完整时间线与三段根因

在单核绑核现场抓到的 `strace` 给出了决定性证据（`t/133` 驱动序列）：

1. **Rakudo `IO::Handle.read(1)` 实际是「1MB 阻塞预读 + 全程持锁」**：
   上游 `Terminal::LineEditor::RawTerminalIO::start-parser`（上游源码 389–402 行）用
   `start { LOOP: until ⚛$!done { repeat { my $b = $.input.read(1) or last LOOP; $buf.push($b) } until ⚛$!done || try my $c = $buf.decode; $!parse($c.ord) unless ⚛$!done } }`
   在池线程里读 `$*IN`。而 Rakudo 2026.11 `IO::Handle.read`（`src/core.c/IO/Handle.rakumod:526`）在 `$!decoder` 字符模式下走 `!read-slow-path`，调用 `self.READ($bytes max 0x100000)`；MoarVM `MVM_io_read_bytes`（`src/io/io.c:104`）在 `acquire_mutex` 之后调 `syncfile.c read_bytes` 的阻塞 `read(0, buf, 1048576)`，**整个系统调用期间一直持有 `$*IN` 的 `MVMOSHandle` 互斥锁**，并把最多 1MB 字节存进 `$!decoder`（所以 `.read(1)` 才会在 syscall 里出现 `count=1048576`）。
2. **`leave-raw-mode` 不打断也不等待已阻塞在 `read` 里的 parser 线程**：
   上游 `leave-raw-mode`（348–361 行）只做 `$!done ⚛= 1` 与 `restore-config(..., :when(DRAIN))`（`tcsetattr` `TCSETSW` / `TCSADRAIN` 恢复 `ICANON`），既不唤醒内核里的 `read`，也不 `await` parser 的 `Promise`（`start-parser` 返回的 Promise 上游根本没保存）。`TCSETSW` 不清输入队列，也不打断已在内核睡眠的 `read`。
3. **跨线程事件转发让 parser 线程总是抢在 `$!done` 置位前再进一次 `read`**：
   Enter 的 `finish` 事件要经过 `$!parse` → `$!raw-supplier.emit` → `start-decoder` 的 `start react` 线程 → `$!dec-supplier` → `read-input` 主线程的 `react whenever $.decoded` 才执行 `self.set-done; done`。`strace` 里 parser 线程 `T0` 在 `39.379` 的一次 `read` 就把 `"\e[1;20R1+1\r"`（11 字节）合并读进了 `$!decoder`；它在 `39.40` 左右就把 `\r` 喂给了 `$!parse`，随后迅速消费完 `$!decoder` 余下字节，于 **`39.520` 进入下一轮阻塞 `read(0)`**；主线程直到 **`39.618`（晚 98 ms）**才跑到 `leave-raw-mode` 的 `TCSETSW` 把 termios 恢复成 `ICANON`。

三者叠加的必然后果：

- 旧 parser 线程攥着 `$*IN` 的 `MVMOSHandle` 锁，睡在已恢复为**规范模式（`ICANON`）**的 `read(0)` 里；
- 求值完成后 prompt 经 `$.output` 正常打印（所以驱动看到了 `[1]  > `），但紧接着进入 `read-input` 第 755 行 `unless $.input.t` 时，`MVM_io_is_tty`（`src/io/io.c:43`）也要 `acquire_mutex` 抢**同一把锁**，主线程永久卡死在 `enter-raw-mode` 和 `\e[6n` 之前；
- 此后发往 PTY master 的 `0x04` 被规范模式行规程当作 VEOF 控制符处理，根本不进入普通字节流（`strace` 实测第一次 `\x04` 和后来的 `zz` 都没能唤醒它，直到第二个 `\x04` 把已缓冲的 `"zz"` 冲刷出来才返回 `"zz"`）。这就是「`1+1` 能跑、prompt 已出、但 Ctrl-D 不退出，补发/敲普通字符后偶发又退」的全部原因。

## 3. 设计决策与取舍

### 3.1 P3-① 模糊打分与裸标识符范围（V-455、V-456）

- **`subsequence-rank` 打分升级（V-455）**：命中条件仍是 `$needle` 字符按序在 `$hay` 中出现（大小写不敏感），不命中或空 needle 仍返回 `Nil`。返回类型明确为**非负 `Int` 代价分**（越小越好）：
  - 定位仍用左→右贪心扫描（O(hay) 近线性、失败立即早退，几千个 PATH 候选也不做 O(needle×hay) 动态规划），但落点代价由五类信号组成：
    1. 每字符基础代价 `8`；
    2. **词首/边界奖励**：落在串首（下标 0）、紧跟分隔符 `- _ : / .` 或空白之后、或驼峰小写→大写交界，减 `4`；
    3. **大小写精确微奖励**：命中字符与原词大小写完全一致再减 `1`（单字符最低 `8 - 4 - 1 = 3`，保证总分恒非负）；
    4. **连续奖励 / 缺口罚分**：相邻字符（缺口长 `0`）不加缺口罚分；有缺口（长 `g > 0`）罚 `4 + 2*g`；
    5. **起点偏移罚分**：循环结束后加 `3 * 首命中下标`。
  - 效果示例：敲 `fb` 补 `foo-bar`（`b` 在 `-` 后词首）代价 `16`，优于跨度更紧但无边界奖励的 `foobar-cfg`（代价 `18`）——旧「跨度+缺口」公式会把 `foobar-cfg` 排在前面。
  - `fuzzy-words` 前缀分支（`.lc.starts-with` 命中只给前缀候选、按字典序排序）**逐字节不变**，空 frag 给全部排序、去重逻辑不变；零前缀命中的模糊分支按新 `(rank, 词)` 升序取 `$limit`。
- **裸标识符模糊回退扩到内置名单（V-456）**：`Session::Completion` 上下文 3 在大小写敏感前缀零命中时，`fuzzy-words` 候选从仅 `@user` 改为 `(|@user, |@builtin)`。安全性由两层保证：
  1. 既有的 `$cmd-set` 过滤——`@builtin` 在进入此处前已用 `$.shell.command-names` 剔除同名项（`run`/`open`/`cd`/`ls`/`cat` 等都不在 `@builtin` 里），不会产出裸 `'ls'` / `'open'`；
  2. **行首命令位 Shell 让位守卫**（全量回归 `t/92` / `t/105` 实测抓到并钉死）：仅剔除同名项不足以防止「近似内置名」截胡——`chdir` 是 `cd` 的子序列、`round`/`reduce`/`require` 匹配 `ru`，而合并顺序 `@names` 在 `@shell` 前，若不拦截会把 `'cd '` / `'run '` 挤下首位。故在模糊回退分支开头判断：若处于行首命令位（`$head.trim` 为空）且 `fuzzy-words($frag, $.shell.command-names.List)` 非空（与 Shell 同一打分函数口径），上下文 3 返回 `()`，由 Shell 候选完整接管（`cd` → `'cd '`、`ru` → `'run '` 居首、`ls` → `'ls '` 居首）。Shell 命令零命中的片段（`sbtr` → `substr`、`json` → `JSON::Fast`）与非命令位表达式（`1 + sbtr` → `1 + substr`）不受影响。`cd` 的前缀分支仍保持大小写敏感，不会被 `Cwd` 抢走。

### 3.2 P3-② `theme` 主题色板（V-457）

- **固定 11 角色键**：每张色板与 `%CLR` 拥有完全相同的 11 个键（`reset`、`dim`、`gray`、`red`、`green`、`yellow`、`blue`、`cyan`、`b-cyan`、`b-blue`、`b-green`）。所有渲染层只按角色查当前色板，不自己拼颜色码。
- **4 套内置主题**（`theme-names` 返回 `<default light bright mono>`）：
  - `default`：色板直接取自 `%CLR`（`%( %CLR )`），未设置 `theme` 时 prompt、banner、输入行语法高亮、函数/类型着色、菜单、提示条、路径色、`Out[n]` 标签/错误色全部与 1.45.0 **逐字节一致**；
  - `light`：浅/白底终端用色——深琥珀（`38;5;130m`）代替白底难辨的黄色、深青（`38;5;30m` / `1;38;5;24m`）代替白底浅青；
  - `bright`：深底高对比——`91`–`97` 亮色系，灰字也提为亮白（`97`）；
  - `mono`：无彩色单色系——只用粗体（`1`）、暗（`2`）、下划线（`4`）、反色（`7`）属性，整张色板不含任何 SGR 颜色码。
- **运行时切换而非编译期常量**：
  - `Chrome` 维护当前不可变色板引用 `$ACTIVE`（类型 `Map`）与 `$ACTIVE-NAME`，导出 `theme-names()`、`apply-theme(Str $name --> Bool)`、`current-theme()`、`active-clr()`。`apply-theme` 大小写不敏感、去首尾空白；未识别名字回退 `default` 并返回 `False`（不抛异常，也不会残留半套颜色）。`active-clr()` 直接返回当前不可变 `Map` 引用（O(1)，不逐格拷贝哈希）。
  - `Highlight` 删除编译期 `my constant S-*`，改为每次 `highlight-line` / `highlight-source` 开头取 `my $pal = active-clr()`（`seg` 直接用 `active-clr()<reset>`）；`Highlight` 顶部 `use Rakuish::REPL::Chrome` 直接调用导入的 `active-clr()`，所有颜色查找都按当前色板执行。
  - 接入面完整覆盖：`Chrome`（`path-color`、`banner-text`、`prompt-text`）、`Highlight`（单行与 `highlight-source`）、`Render`（`render-command-help`、`render-env-hash`、`render-stat`、`render-write`、`render` 的 `Out[n]`/错误/耗时行）、`Keymap`（灰字建议、菜单选中项/详情/底栏、`!hint-draw-line` 灰字与当前参数高亮、符号输入提示）、`CLI`（格间 `hints` 行灰字）。
  - **双进程两侧都生效**：父侧 `CLI` 在启动 banner 前及主循环每格执行 `apply-theme(conf('theme', 'default'))`（`$sess.config` 经 `Kernel`/`Eval::Proxy` 在每格响应里与引擎同步最新 `%.config`，因此 `config set theme light` 当格即生效，并由引擎 `!save-config` 落盘在下次启动加载）；引擎侧 `Eval::Server` 在收到 `eval` 帧同步 `$session.config` 时同步 `apply-theme(($session.config<theme> // 'default').Str)`，保证引擎进程内 `Render`（`Out[n]`、`错误:`、耗时）和 `Shell`（`ls` 路径色 `path-color`）使用同一主题。
  - `theme` 仍走通用 KV `config set theme <name>`（不在 `cmd-config` 加特殊白名单分支），未知值由 `apply-theme` 兜底回退 `default`；`--help`、`help config`、`MANUAL` 同步列出主题名。
- **契约演进（`t/34` / `t/05`）**：`t/34` 中 0.75.0「P0 A2：`theme` 这个 inert 键不再出现在文档示例里」的两条 `nok`（README / MANUAL 不含 `config set theme`）随 `theme` 真生效演进为 `ok`（要求文档给出真生效示例，`t/34` 断言总数仍 66 不变，第三条「MANUAL 明确写出 config 的生效边界」原样保留）；`t/05` 保留中性键 `probe-key` 专测纯 KV 持久化，仅更新过时注释（`theme` 的主题行为由 `t/142` 与真 PTY 验收覆盖）。不改任何历史 ADR 原文，也不改写 `docs/FEATURE-GAP-2026-11-13.md` 等带日期的历史审计快照。

### 3.3 P3-③ POSIX `RawInputHandle` 与 parser 生命周期（V-458）

- **核心思路：换掉底层字节来源 + 退出 raw 前确保旧 parser 线程已退出**，而不是在规范模式下给卡死的 `read` 打补丁。
- **`RawInputHandle`（`Keymap` 内 `IO::Handle` 子类）**：
  - 持有内层真实句柄 `$.inner`（即 `$*IN`）与缓存的 fd；`t` / `opened` / `get` / `native-descriptor` 委托给 `$.inner`（已逐一核对上游源码：`$.input` 在上游仅出现于 `enter-raw-mode` 的 `.t`、`.native-descriptor`，`start-parser` 的 `.read(1)`，`read-input` 非 TTY 分支的 `.t`/`.get` 四处）。
  - 自带原子停止位 `$!stop`（`begin-reader` 清零停止位，`stop-reader` 置 1）与对象级字节队列 `@!q`。**`@!q` 跨行保留、不在 `begin-reader` 清空**：核对上游源码确认 `read-input` 每行 `LEAVE leave-raw-mode`、下轮 `enter-raw-mode` 重新调 `start-parser`（上游 758–759、343 行），而 `read(64)` 会把紧跟 `\r` 之后的字节（如多行粘贴的下一行）预先读进 `@!q`（已离开内核 tty 队列）；若重进 raw 时清空 `@!q` 就会丢掉已读出的后续行并打乱跨行持久的上游 `$!parse` 状态机。`read` 先检查队列余量再查 `$!stop`，故余字节立即交出、不空等 50ms；主线程的 `stop-reader` / `begin-reader` 只写原子位 `$!stop`，完全不触碰 `@!q`（`@!q` 只由 parser 线程读写），无跨线程数组竞争。
  - 覆写 `read`：队列够 `$want` 字节就直接弹 `$want` 字节组成 `Buf` 返回；不够且未停止时，用 NativeCall `poll(2)`（`POLLIN`，超时 `50 ms`）等待 fd 可读，醒来后若 `$!stop` 已置位立即返回空 `Buf`（falsy），否则用原生 `read(2)` 最多读 `64` 字节进 `@!q` 再循环弹出。
    - POSIX raw 模式（`make-raw` 设置 `ICANON` 关、`VMIN=1`、`VTIME=0`）下，`poll` 报 `POLLIN` 后的 `read` 拿到至少 1 个可用字节即返回，不会为凑满 64 字节而阻塞；
    - **完全不碰 `$!PIO`、`$!decoder` 或 `MVMOSHandle` 互斥锁**：无论 parser 线程此刻在 `poll` 还是 `read`，主线程 `$.input.t`（`MVM_io_is_tty`）都永不因 parser 持锁而阻塞；自己的队列挂在长生命周期句柄对象上，多字节 UTF-8 序列与「预读但尚未消费的字节」既不丢也不会漏进别人隐藏缓冲；
    - `poll` 返回 `0`（50ms 超时）时回到循环顶部重新检查 `$!stop`，所以空闲输入上 `stop-reader` 最多 50ms 内必被响应。
- **`InterruptCLIInput` 覆写 `start-parser` 与 `leave-raw-mode`**（`ViCLIInput` 继承它，自动覆盖三种 edit-mode）：
  - `start-parser`：若为 `RawInputHandle` 先 `begin-reader`，然后 `$!parser-promise = callsame()`——**复用上游 `start-parser` 本体**，因此 `$!parse` ANSI 状态机与 `$!raw-supplier` 仍由 role 自己的方法处理，不碰任何父类私有属性（子类引用父 role `$!` 私有属性在 Raku 编译期即报错，本方案零内省绕过），`start-parser` 返回 Promise 的行为也不变。
  - `leave-raw-mode`：先 `$.input.stop-reader` 并调用上游公开方法 `self.set-done`（置上游 `$!done = 1`），若 `$!parser-promise` 为 `Promise` 则 `try { await Promise.anyof($p, Promise.in(2)) }` 限时等待其退出（正常 ≤50ms 完成；2s 仅作极端兜底，`try` 兜底吸收 parser 异常导致的 Broken Promise），**然后才 `callsame()`** 执行上游恢复 `termios` 与换行。
  - 这样旧 parser 线程**在终端回到 `ICANON` 规范模式之前就已经彻底退出 `read` 循环**，既不会残留锁句柄，也不会在规范模式偷读后续按键；`suspend`（Ctrl-Z）先 `leave-raw-mode` 后 `enter-raw-mode` 的路径也自然复用同一安全顺序。
- **平台边界**：POSIX `poll` 不适用于 Windows 控制台输入句柄，`$*DISTRO.is-win` 下 `make-cli` 不注入 `RawInputHandle`（保持默认 `$*IN` 与原 `start-parser` 行为）；`leave-raw-mode` 对非 `RawInputHandle` 直接 `callsame()`，Windows 逐字节不变。
- **驱动契约去掩盖**：`tools/session-driver.raku` 删除「5s 后补发第二次 `\x04` 再等 10s」分支，只发送**一次** `\x04` 并 `await-exit($started, 5)`，保留 `'Ctrl-D 退出码 0'` 并新增 `'Ctrl-D 首次发送即退出（未补发）'` 检查项；`docs/SESSION-DRIVER-CONTRACT.md` 同步更新「Ctrl-D 只发一次」契约。`t/133-driver-pty.t` 既有 6 条断言无需改动即全部校验（含新增的第 8 条驱动内部检查）。

### 3.4 方案取舍对比

| 备选方案 | 结论 | 理由 |
|---|---|---|
| 模糊打分用完整 fzy/编辑距离动态规划 | 否决 | PATH/命令候选可达数千，热路径要保 O(hay) 近线性早退；贪心落点 + 词首/连续/缺口/起点/大小写五项代价已覆盖主要排序诉求，且完全确定性可单测 |
| 裸标识符模糊不加 `$cmd-set` 过滤直接拼全部 CORE 名 | 否决 | `cd` / `run` / `open` 等会与 Shell 命令位争抢；沿用已剔除 Shell 同名的 `@builtin` 零冲突 |
| `Ctrl-D` 只在驱动层多等/重发或用户侧手动 `stty` | 否决 | 只是绕过症状；真实用户在提示符切换瞬间按 Ctrl-D 同样会丢键或卡死 |
| 在 `leave-raw-mode` 里 `close($*IN)` 或向 parser 线程发 `SIGINT` 打断 `read` | 否决 | 关闭 fd 0 破坏宿主 stdin 及后续外部命令继承；信号可能打断 MoarVM 主线程其它系统调用或干扰引擎协议循环 |
| 子类里用 `EVAL`/内省直接调上游 `$!parse` / `$!raw-supplier` 重写 `start-parser` | 否决 | role 私有属性属编译期词法作用域，强取私有容器脆弱且违反项目约束；上游 `start-parser` 只依赖 `$.input.read(1)`，在 `IO::Handle` 输入端替换字节来源即可零复制接管 |
| 主题直接改 `%CLR` 常量或新增 `Theme.rakumod` 模块 | 否决 | 改 `%CLR` 会破坏 `t/33`/`t/136` 对默认色的直接引用；新增模块会牵动 `META6 provides` 与 `t/52` 计数，放 `Chrome` 零注册成本 |

## 4. 不做什么（边界汇总）

- 不做模糊编辑距离 / 拼音首字母 / 中文分词匹配；`suggest-suffix` 灰字建议仍只接真前缀后缀（不改成模糊后缀，否则拼出来的行是错的）；`Search` 模块自己的 `fuzzy-score` 不动。
- 不做自定义主题文件（TOML/JSON 色值配置）加载、不做按终端背景色 OSC 查询自动选主题（要查背景色就得在提示符路径再发 DSR/OSC 查询，噪音与兼容成本不值）；`color` 键只控制「开/关颜色」语义不变。
- 不改语法高亮的词法规则与关键字/类型/函数词表，只换颜色值；`strip-ansi(highlight-line($s)) eq $s` 与 `strip-ansi(highlight-source($s)) eq $s` 在全部 4 套主题下恒成立。
- 不新增 RPC op、不改协议版本（仍 v2）、不新增 `.rakumod` 模块、不改 `Session.rakumod` 行数；按键高亮路径零 EVAL/零 RPC/零扫描 IO。

## 5. 可观察验收与实测记录

> 以下数字均为发布前真实运行产出（与 CHANGELOG `1.46.0`「验收」节同源，非估算值）。

- `t/141-fuzzy-tuning.t`：覆盖 `subsequence-rank` 返回非负 Int、`Nil` 边界、连续/词首分隔符/驼峰边界/起点偏移/大小写精确五项打分因子独立可观察（含控制变量对照）、`fuzzy-words` 新排序（`fb` 把 `foo-bar` 排在 `foobar-cfg` 前）与前缀分支不变、模糊分支 `:limit` 截断；`Session` 裸标识符 `sbtr → substr`、`json → JSON::Fast`、`alce → alice`，以及 `open`/`ls` 只出带空格的 Shell 命令形态不出裸内置名、命令位 `cd`/`ru`/`ls` 首项不被 `chdir`/`round` 等模糊名截胡、非命令位 `1 + sbtr` 仍补 `1 + substr`。
- `t/142-theme-palette.t`：覆盖 4 主题键集合与 `%CLR` 相同、`default` 与 `%CLR` 及旧输出逐字节一致、各非默认主题下 `highlight-line`/`highlight-source` 纯文本不变式与色板生效、`prompt-text`/`banner-text` 去 ANSI 纯文本等价、`mono` 无 SGR 颜色码、`NO_COLOR`/`color off`/非 TTY 关色优先级、`Render`/`path-color`/`Keymap` 菜单与提示条当前参数高亮随主题切换、未知主题回退 `default` 与测试结束恢复 `default`。
- `t/143-tty-input-handle.t`（实测 **22 条全绿**）：覆盖 POSIX 下 `make-cli`（emacs/vi/helix）注入 `RawInputHandle`、`RawInputHandle` 逐字节读多字节 UTF-8 无丢字无错序、`read(5)` 精确 5 字节、**空闲管道上阻塞中的 `read` 在 `stop-reader` 后 0.5s 内（实测毫秒级）返回空 Buf 不卡死**、`leave-raw-mode` 未进 raw 时幂等立即返回、驱动源码只含 1 处 Ctrl-D 发送且无二次补发分支；Windows 分支保持 `$*IN` 并跳过 POSIX 专属断言。
- 真 PTY 压测：`t/133-driver-pty.t` 在收紧后的单次 Ctrl-D 驱动下，于 `taskset -c 0` 单核绑核与默认多核下反复运行验收。


### 5.1 实测汇总（1.46.0 / 2026-12-27）

- 单元与基线回归：`t/141` **35 条**、`t/142` **102 条**、`t/143` **22 条**、`t/34`（契约演进后）**66 条**、`t/05` **165 条** 全部 `rc=0` 零 `not ok`；40 个目标 `.t` 文件（35 基线 + `t/139`/`t/140` + `t/141`/`t/142`/`t/143`）共 **2788 条断言全绿**（`fail_files=0`）；`t/51` **32 条全绿**（版本 `1.46.0`、ADR **101** 份一致）、`t/52` **109 条全绿**；`Session.rakumod` 保持 **2408 行**。
- 驱动契约实测：`tools/session-driver.raku pty` 直接运行 `ok=true`（`rc=0`），首次 Ctrl-D 退出耗时 **847 ms**，内部检查含 `'Ctrl-D 首次发送即退出（未补发）'`。`t/133-driver-pty.t` 在收紧后的单次发送驱动下 `taskset -c 0` 单核绑核 **10/10** 通过（11.0–11.5 s/次）、默认多核 **10/10** 通过（9.2–9.5 s/次），合计 **20/20** 通过；代码修改前另有过单核/多核各轮 15/15 预验证（修复前原版在单核 `taskset -c 0` 下能稳定复现首次 Ctrl-D 失效）。
- 真 PTY 双进程验收（Python `pty.openpty` + `pyte`，按实时光标逐位置应答 DSR `\e[6n`，隔离 `HOME`）：
  - **主题 18/18 全过**：覆盖 default 逐字节配色、`config set theme bright` 当格同步切换父侧提示符箭头、输入高亮字符串色、提示条当前参数色与引擎侧 `ls` 目录色、`theme` 落盘与重启免配置自动生效、`light`/`mono`（无 SGR 颜色码）切换、未知主题回退 `default`、`color off`/`color on` 优先级高于主题、单次 Ctrl-D 退出码均为 `0`。
  - **模糊交互 6/6 全过**（在最终跨轮保留 `@!q` 的代码上干净 `HOME` 单独复跑）：`fb` ShiftTab 菜单同时含 `foo-bar` 与 `foobar-cfg`，模糊候选中 `foo-bar` 排在 `foobar-cfg` 之前（菜单第 0 行的 `foo` 为 V-278 既有最长公共前缀项，`Ctrl-N` 移动后高亮选中 `foo-bar`），裸标识符 `sbtr` 菜单含 `substr`，交互后单次 Ctrl-D 退出码 `0`。
  - **首次 Ctrl-D 8 场景矩阵 16/16 全过**：全新提示符、`1+1` 后、半行清空后、菜单取消后、续行 `Ctrl-C` 取消后、提示条展开清空后、`echo` 短命令后、符号输入取消后，在普通多核与绑核 CPU 0（`sched_setaffinity`）下各 8 个完整会话，全部单次 Ctrl-D 退出码 `0`，退出耗时 **0.054–0.104 s**。
- 补丁完整性：三路还原（`1.40.0` 基树 + `rakuish-1.46.0-full.patch`；`1.45.0` 基树 + `rakuish-1.45.0-to-1.46.0-incremental.patch`；`1.40.0` 基树 + 1.43 full + 1.44/1.45/1.46 增量链）与提交树 `git archive` 逐文件 SHA256 完全一致；在无 `.precomp` 干净 full 还原树上复跑 `t/51、t/52、t/95、t/34、t/138、t/139、t/140、t/141、t/142、t/143` 全绿。
