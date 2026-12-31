# ADR-0098：普通函数参数补全、菜单签名标签与显式签名提示

- 日期：2026-12-26
- 版本：Rakuish 1.43.0
- 状态：Accepted（1.43.0）
- 关联：SPEC §3.138（V-446…V-448）；演进 ADR-0094（§2.6「实时签名提示不做」与 DSL 参数补全边界）、ADR-0096（符号快照与父侧 `%SYM-KINDS`）、ADR-0097（父侧 `%SYM-SIGS` / `symbol-sig` 与 `symbols` 增量）；不改写上述历史 ADR 原文。

## 1. 背景与目标

1.41.0（ADR-0096）把 CORE / `use` 导出 / 会话声明的符号与签名摘要同步到了父进程，1.42.0（ADR-0097）
又补齐了父侧 `sig` 只读缓存（`%SYM-SIGS`）与 `symbols` 空 `items` 增量。当时刻意只做到「名字补全 +
函数/类型着色 + 父侧签名缓存」，普通函数的参数补全、菜单里的签名展示与调用时的签名查看留作 P2。

本 ADR 落地改进清单 P2 的第 5–7 项（仅此三项，不含 P3 模糊补全调优 / 配色重做）：

1. **普通函数参数补全**：非 DSL 的普通 `sub`（会话声明、`use` 导入、CORE 白名单函数）在 `foo(` 里
   按 Tab 能给出下一个位置参数占位与未写过的具名参数（`:name`）。
2. **菜单签名标签**：自绘补全菜单里给函数名候选加一列灰色签名，但插入串仍只是候选名本身。
3. **显式签名提示键**：用户按显式按键查看光标所在函数调用的签名，而不是边打字边自动弹浮窗。

约束不变：不接独立 LSP 进程；按键热路径零 EVAL、零内省、零扫描 IO；父侧显示路径零新增 RPC
（不新增协议 op，协议版本仍为 2）；DSL 目录函数（ADR-0094 的 50 个函数及枚举/目录候选）继续优先。

## 2. 关键取舍

### 2.1 普通函数参数补全放在引擎侧，复用 Tab 已有的补全链路

TTY 下 `Tab`（`smart-complete`）本来就要经 `Eval::Proxy.completions` 向引擎发 `complete` RPC
（该链路 0.100 起已存在，不是新增 RPC）。参数补全放在引擎 `Session.completions` 里，直接读引擎
内存中的签名源，不必把全量参数表再镜像一份到父进程：

- 新增纯函数模块 `Rakuish::REPL::ArgComplete`（登记进 `META6.json` `provides`；零依赖、零 EVAL、
  零内省、零 IO、零 RPC，签名文本经 `&sig-of` 注入）：
  - `parse-sig-params($sig)`：从 `.signature.gist` 或源码截取的单行 `(...)` 里解析位置/具名参数。
    跳过 `-->` 返回类型（引号与括号深度感知）；`*@rest` / `**%kw` / `+vals` / `|c` 等吞参/capture 不猜；
    `:%opts` 归一 `:opts`，`&` sigil 具名参数保留 `:&cb`；gist 里的 `\what` 参数标记归一为可输入
    占位 `$what`。解析结果按 `$sig` 字符串记忆化（>256 条清缓存），同一签名不重复解析。
  - `call-context($pre)`：从光标前文本维护括号栈（忽略引号内括号与 `#` 注释），只认紧贴合法标识符的
    `(`，跳过 `:` 开头的具名值括号 `:param(` 与控制流关键字括号（`if (`、`for (` 等）；找到最内层
    真实被调调用即停止，**内层未知调用不被外层函数参数表穿透**。`arg-index` 只数非具名段（具名参数
    不占位置序号），`used` 收集前面段 `:name` / `:!name` / `name =>` 已写的具名名字（先剥字符串字面量）。
  - `arg-completions($line, $pos, &sig-of)`：只在空参数位或 `:`（含 `:!`）前缀位接管，返回遵循
    「完整替换 `0..光标`」契约的候选；`$seg` 里已有引号、括号/数组/块定界符或非 `:` 开头的内容
    （`$var`、数字、裸词值）一律返回 `()` 让给变量、路径、SQL、名字补全，不抢用户正在写的值。
- 签名来源 `Session.!sub-sig-for($name)` 只读内存，遮蔽顺序与 Raku 词法遮蔽一致：
  ① 会话后声明的 `sub`（倒序扫 `@.decls` 的 `sub:` 键，签名用既有 `!decl-sub-sig` 从 `<src>` 词法截取，
  零 EVAL）→ ② `%!use-sym-sig{$name}`（`use` 成功安全点收集的内省签名）→ ③ `%!sym-core-sig{$name}`
  （`warm-symbol-cache` / `symbol-snapshot` 已收集的 CORE 签名）。**补全调用绝不主动触发符号收集或
  预热**：缓存未填时宁可返回空交给后续补全器，也不产生内省 EVAL 或改变 `symbol-generation`。
  会话里重定义 `sub map(...)` 后，`map(` 补出的是用户参数表而不是 CORE 的 `&code`。
- 顺序：`DslComplete` → **`ArgComplete`** → `SqlComplete` → 字符串路径 → 会话名字 / Shell 合并。
  这样 DSL 的枚举值白名单（`chart :type`）与目录参数不受普通函数补全影响。

已知取舍（如实记录）：

- 位置参数候选是**待覆盖的占位文本**（如 `$name`），不是求值后的表达式；用户接受后需把 `$name`
  改成实参（也可借行编辑器的选区/删除动作）。这和 ADR-0094 的 DSL 参数占位做法一致。
- CORE / `use` 的签名来自 `__rakuish-sig`：只取第一个非 `proto` 空壳 candidate 的 `.signature.gist`
  （折叠空白、上限 120 字符）。多重重载函数（如 `map` 有多组候选签名）只展示第一个具体 candidate，
  不尝试穷举重载集合并集。
- CORE 参数补全依赖 `%!sym-core-sig` 已由安全点填充。引擎服务端在主线程预热
  （`prewarm-completion` → `warm-symbol-cache`；1.58.0 起为 ready 后分片异步预热，见 ADR-0112）与父进程启动/每格后的 `symbols` 快照收集都会填它；
  因此在交互会话开始后极短时间内即可用。在 `:minimal(True)` 单测实例里若尚未预热/取过快照，
  CORE 参数位返回空（会话 `sub` 与 `use` 签名不受影响）；`RAKUISH_NO_COMPLETE_PREWARM=1` 只关掉
  ready 后的主动预热，首个 `symbols` 快照收集后 CORE 签名同样就位。

### 2.2 菜单签名列只进显示层，不进插入列表

在 `Keymap` 侧实现（父进程本地查表，Tab 菜单本来就已在父侧有候选列表，无需为它多发 RPC）：

- 纯函数 `candidate-sig($raw)` 严格限定「插入的就是 sub 名本身」的候选才挂签名：
  - 尾随空白候选（`ls `、`map `）排除——Shell 命令行里的 `map ` 是外部命令，不能挂同名 Raku 函数签名；
  - 含 `/`、引号、`(` 的候选排除（路径、字符串、参数补全候选 `foo(:al` / `foo($x` 不重复挂外层签名）；
  - 末尾词前是 `:` / `&` / `.` / `$` / `@` / `%` 的候选排除（`:opt` 参数、`&code`、`x.m` 方法、`$var`
    变量均不挂裸 sub 签名）；
  - 还要求 `%SYM-KINDS{$w} eq 'sub'` 且 `symbol-sig($w)` 非空。
- 两列布局：`$w = $term - 2 >= 24` 时启用；名称列宽 `$col-w = (($w * 2 div 5) min 28) max 8`（上限 28
  列），右侧用 `%CLR<gray>` 画截断到剩余宽度的签名（选中行名称列仍 `b-cyan`、签名列仍灰）。无签名行、
  窄终端行保持原单列格式；底部计数/按键提示行不变。每行都经 `fit-width`/`pad-width` 约束，显示宽度
  恒 `<= $term`，**绝不折行**，保证菜单的屏幕行数账本（`$MENU-DRAWN`）永远准确。
- 插入隔离：`$MENU-ITEMS` 与 `$MENU-LABELS` 结构不变，签名只在 `!menu-lines` 拼显示串时即时查出，
  `!menu-accept-string` 插入的仍是纯候选名。

### 2.3 显式按键触发单行提示条，不自动弹浮窗；不绑 `Alt-/`

#### 为什么不做「打字时自动弹出的下方浮窗」

ADR-0094 §2.6 当时以「`Terminal::LineEditor` 只给 `get-completions` / `get-marks` 两个回调，要改上游
回调面」为由不做实时签名提示。本轮复查上游 0.0.23 源码后确认：字段层的 `do-edit` 可拦截（我们已在
`HlField.do-edit` 拦截了菜单），真正的硬约束是 **`read-input` 的行数账本假设输入只占单行**——
`ScrollingSingleLineInput::ANSI` 只跟踪水平虚拟光标 `$.pos`（`field-start`、`refresh-string` 全是
`\e[<n>C/D` 水平移动），上游自己从不往输入行下方自动画浮窗。我们自绘菜单已经通过「菜单画在原输入行
R，输入行下移、收回时按 `$MENU-DRAWN` 上移清屏回 R」解决了多行账本问题。

既然如此，P2 选择**显式按键触发的单行提示条**（复用同一套已验证账本，改动最小、零上游 fork）：
- 打字时不自动弹出，不跟用户抢视线，也不会在快速连打时频繁多行重画；
- 提示条画在原输入行 R 上方（提示条占 R，输入行连同 `$PROMPT` 画在 R+1），光标回到输入行原列；
- 收回时输出 `\e[1A\r\e[J` 上移回 R 清掉下方，再画 `$PROMPT` + `refresh-string(True)`；
  画之前先 `force-pos-to-start` 把字段虚拟 `$.pos` 归位到 `field-start`，否则 `$PROMPT` 的水平定位会算错。

数据源 `signature-hint($line, $pos)` 用 `ArgComplete::sig-target-name` 定位函数名（优先光标所在最
内层未闭合调用的被调名，否则取光标处/左邻标识符），只读父侧 `%SYM-SIGS`（`symbol-sig`）。**零 RPC、
零 EVAL、零补全 provider 调用**（单测用计数器断言 `GET-COMPLETIONS` 调用次数为 0）。注意 `use`
导入 sub 或会话 `sub` 声明格成功后，父侧签名随格间 `symbols` 同步到位；光标定位优先取调用被调名，
所以在 `foo(bar(1), |` 外层位置显示的是 `foo` 的签名而非内层 `bar`。

#### 按键为什么是 `Ctrl-G` 与 `Alt-?`，而不是最初设想的 `Alt-/`

P2 规划时暂定 `Ctrl-G` + `Alt-/` 双键，单元测试阶段曾以 Pair `'Alt-/' => "\e/"` 验证通过，但**真 PTY
逐字节测试暴露了上游解析器的硬限制**：

- `/` 的字节值是 `0x2F`，属于 ECMA-48 规定的 ESC 序列**中间字节区间 `0x20..0x2F`**。
- 上游 `Terminal::ANSIParser` 0.0.4 状态机在 `Escape` 状态收到 `0x20..0x2F` 时进入
  `Escape_Intermediate` 继续等待，**只有收到后续最终字节（`>= 0x30`）才结束序列**。
- 单独按 `Alt-/`（发送 `ESC /`）时，解析器不产出任何按键事件；等用户接着敲左移键 `\e[D` 时，
  `ESC /` 被 `flush-to-state` 当成 `Incomplete` 吐出，后续字节再单独解析——导致既不触发 `sig-help`，
  又把后续按键流切碎。而 `Ctrl-G` 是单字节 C0 控制码 `\x07`（`0x07`），在 `Ground` 态立即发出，
  `decode-keyname` 直接映射为 `'Ctrl-G'`，实测完全正常。
- 若改成 `'Alt-?'`：`?` 是 `0x3F`（不在 `0x20..0x2F` 内），`ESC ?` **在按下瞬间就产出
  `SimpleEscape`**（`"?"` 长 2），由上游 `start-decoder` 包装为 Pair `'Alt-?' => …` 后
  `decode-keyname` 得到 `'Alt-?'`；且在 LineEditor 默认键表与本仓库 vi/helix/emacs 预设中
  `Alt-?` 均空闲（`?` 本身也有「帮助」助记性）。因此定案 `Ctrl-G` / `Alt-?`，并在 SPEC V-448
  写明不绑 `Alt-/` 的解析器原因。

#### 提示条状态与行账本细则

- 模块级 `$SIG-HINT` / `$SIG-HINT-DRAWN`：与菜单状态一样是模块单例，因此上游
  `replace-input-field`（历史翻页 `history-prev` 等会新建 `HlField` 实例）之后，新字段第一次
  `do-edit` 仍能凭 `$SIG-HINT-DRAWN` 发出 `\e[1A\r\e[J` 把提示条收回原锚点行 R。单测覆盖「换字段对象
  后插入」，真 PTY 额外覆盖「提示开着按 `Ctrl-P`（上游 `history-prev` 路径）后无残影、行数连续」。
- 开关与互斥：同一提示内容再按一次 `Ctrl-G` / `Alt-?` 收起；菜单开着按 `Ctrl-G` 先按菜单行数上移
  清掉菜单再画提示（菜单 → 提示条切换），提示开着触发菜单先清提示条（提示条 → 菜单切换）。
- 掩码输入（密码）与符号输入模式（`\`）返回 `''` 不劫持按键；提示开着进入符号输入时单行重画，
  不留「符号输入说明行」孤儿行。`prompt` 与 `make-cli` 都重置提示状态，提示不跨行、不跨新编辑器。
- 上游 `read-input` 直接处理、不经过 `do-edit` 的按键：
  - `Enter`（`finish`）/ `Ctrl-C`（`abort-input`）：`leave-raw-mode` 在输入行（R+1）下方换行，提示条
    留在 R 行作为提交命令上方的历史痕迹，光标在其下方——不叠影、不错位，后续新 prompt 正常。
  - `history-prev` 等：旧字段 `clear-string` 用空格抹掉 R+1 输入行，随后 `self.do-edit('insert-string',
    $content)` 在新字段触发我们的 `$hpre` 清理，从 R+1 上移到 R 并 `\r\e[J` 清掉提示条、重画 prompt 与
    历史内容到 R，屏幕无孤儿空行（真 PTY `Ctrl-P` 实测确认光标回到 R 且上方无空行断层）。

### 2.4 备选方案对比

| 方案 | 结论 | 理由 |
|---|---|---|
| 在父进程 `Keymap` 里做普通函数参数补全 | 否决 | 参数候选属于 `completions` 结果，父侧拦截要与 `Completion` 合并逻辑争优先级，且引擎侧签名更新还要额外同步；放引擎侧只读现有 `%!sym-core-sig` / `%!use-sym-sig` / `@.decls` 最干净，复用 Tab 既有 RPC |
| 边打字边自动弹签名浮窗 | 否决 | 需要挂钩每次击键/光标移动（或改上游回调面），逐键多次多行重画成本高、噪音大；显式按键已能满足「卡壳时看一眼签名」的核心诉求 |
| 用 `Hints`（格间提示）或 `doc` 查签名 | 保留但不替代 | `doc` / `Hints` 是事后或格后信息，不能回答「写到第几个参数了」；显式提示条当场给签名 |
| `Alt-/` 作为第二键位 | **实测后否决** | `0x2F` 是 `ANSIParser` 的 ESC 中间字节，`ESC+/` 不立即出事件、粘连后续按键；改用同样助记且立即终止的 `Alt-?` |

## 3. 不做什么（边界汇总）

- 不做自动实时签名弹窗、不做参数类型推断式候选（不根据已输入实参推断重载候选）。
- 不展开 `*@rest` / `**%kw` / `|c` / `+vals` / `*:%opts` 吞参与 capture 参数；多重重载只取首个非 `proto`
  candidate 签名摘要（`<= 120` 字符）。
- 不给带尾随空白的 Shell 命令候选挂同名函数签名；不给方法（`$x.foo`）、变量、具名参数片段候选重复
  挂外层签名。
- 不新增 RPC op、不改协议版本（仍为 v2）；按键路径不引入新的 EVAL 或文件扫描。
- P3（模糊补全调优、着色/主题项等）与存量 `t/133` Ctrl-D 基线问题不在本 ADR 范围。

## 4. 可观察验收与实测记录

- `t/138-arg-complete-and-sig-help.t`：**91 条**平铺断言（无 `subtest`，`done-testing` 收尾），覆盖：
  - `parse-sig-params` 位置/具名归一、默认值含逗号分号与花括号不切错、吞参跳过、`\what` 归一；
  - `call-context` 具名值括号跳过、字符串括号/逗号忽略、控制流括号排除、内层未知调用不穿透、
    位置序号只数非具名段、已写具名去重；
  - `arg-completions` / `sig-target-name` 纯函数与注入 `&sig-of`；
  - 引擎 `Session` 参数补全：冷实例未预热 CORE 不瞎补且 `symbol-generation` 不变、会话 sub、预热后
    CORE `substr`/`map`、具名 `:!`、变量 `$n` 仍走变量补全、`use JSON::Fast` 的 `from-json` 具名参数、
    会话 `sub map` 遮蔽 CORE、DSL `ls(` 仍由 `DslComplete` 优先接管；
  - 菜单签名列 `candidate-sig` 与两列渲染（行宽 ≤ 终端宽）、插入纯候选名隔离、清空符号表回单列；
  - `Ctrl-G` / `Alt-?` 键表绑定、`make-ansi-parser` 真实字节 `ESC+?` 立即产出 `SimpleEscape` 并经
    `decode-keyname` 得 `'Alt-?'`、提示条画出/敲字收回/开关收起/菜单互斥/左移键清理/跨字段对象清理/
    掩码与符号输入拒显/零 `GET-COMPLETIONS` 调用。
- 版本与协议：版本号升至 `1.43.0`（META6 / CLI `FALLBACK_VERSION` / `Entry` / `Notebook` `KERNEL-VERSION` /
  `MCP` `SERVER-VERSION` / `bin` / README / MANUAL / SPEC / HANDOFF / ADR-INDEX 同步，`t/51` 32 条守卫全绿）；
  ADR 总数 97 → 98；SPEC 新增 §3.138（V-446…V-448），旧 §3.137 与历史 ADR 原文未改；新增模块 1 个
  （`ArgComplete`）登记 `META6.json` `provides`，`t/52-load-all-modules.t` 动态 plan 由 108 变 **109**。
  未新增 RPC op，`docs/DEVELOPMENT.md` 协议表无需变更（`symbols` 帧定义不变）。
- 相关回归套件：**35 个 `.t` 文件、共 2450 条断言全绿**（0 失败，进程 `rc` 均为 0）：`t/05`（165）、
  `t/07`（59）、`t/10`（226）、`t/15`（52）、`t/19`（98）、`t/23`（57）、`t/25`（69）、`t/27`（15）、
  `t/33`（120）、`t/34`（66）、`t/37`（96）、`t/41`（112）、`t/42`（226）、`t/51`（32）、`t/52`（109）、
  `t/57`（58）、`t/58`（51）、`t/60`（15）、`t/62`（25）、`t/63`（45）、`t/72`（42）、`t/83`（53）、
  `t/89`（64）、`t/92`（35）、`t/94`（27）、`t/95`（77）、`t/104`（70）、`t/105`（55）、
  `t/120-hook-return-guard`（12）、`t/131`（45）、`t/134`（59）、`t/135`（16）、`t/136`（62）、
  `t/137`（46）、`t/138`（91）。
- 真 PTY 端到端（Python `pty.fork` 拉起双进程 `bin/rakuish` 引擎模式，内置 VT100 屏幕网格（严格 deferred
  wrap 处理第 120 列）与 DSR `\e[6n` 光标查询应答器；`FORCE_COLOR=1`、`color: on`、`prompt-style: plain`、
  隔离 `HOME` 与 `RAKUISH_CONFIG`）**16/16 场景全过**：
  ① 首 prompt 与首格求值正常；② 三个测试 `sub` 声明零报错；
  ③ `p2add(` 单候选 Tab 直接插入 `p2add($left`；④ `p2num(:al` Tab 补成 `p2num(:alpha` 后执行得
  `Out = 105`（Raku 中 `:alpha` 为 `:alpha(True)`，`True` 按 Int 为 1，`1*100+5=105`，默认 $alpha=4 则
  是 405，可明确区分显式具名生效）；⑤ `pgreet(` 多候选开菜单并插入 `pgreet(:loud`，菜单干净关闭；
  ⑥ 菜单里 `pgreet` 行同时显示名称与 `(Str $name, Bool :$loud = False --> Str)`；⑦ 菜单接受后输入为
  纯 `pgreet`、签名列消失且光标回到原锚点行；⑧ `Ctrl-G` 提示条画在原锚点行 R、输入行在 R+1 且光标列
  精确不变；⑨ 提示开着敲字后提示消失、输入回到 R 且光标列精确到预期值；⑩ 发 `\x1b?`（`Alt-?`）立即
  画出提示条、左移键干净收回且光标左移 1 列；⑪ 同位置两次 `Ctrl-G` 开关收起后非空行集合与提示前逐项
  相等；⑫ 提示开着按 `Ctrl-P`（上游 `history-prev`）后无提示残留、历史行回到 R、上方无空行断层；
  ⑬ 菜单开着按 `Ctrl-G` 干净互斥（前缀无签名只关菜单；完整函数名菜单换成提示条、再按收回后非空行集合
  复原）；⑭ 提示开着按 Enter 提交 `pgreet("p2ok")` 输出正常，紧接着 `6 * 7` 得 `Out = 42`，后续行账本
  完全正常；⑮ `exit` 退出码 **0**。真 PTY 同时验证了「不能绑 `Alt-/`」的上游解析器限制。
