# ADR-0097：P1.5 手感收尾与 `use` 声明完整性（前缀豁免 / 失败零污染 / 增量快照 / 签名缓存）

- 日期：2026-12-26
- 对象：Rakuish 1.42.0（输入行前缀标红、`use` 声明持久化与导出收集、`symbols` 协议增量、父侧签名缓存）
- 状态：Accepted（1.42.0）
- 输入：ADR-0096 落地后的真 PTY 观察与后续改进清单中的 P1.5（第 1–4 项）
- 相关：ADR-0011（高亮不变式）、ADR-0034 / ADR-0035（错误态标红）、ADR-0050 / ADR-0070（声明持久化与前奏裁剪）、
  ADR-0051（协议契约）、ADR-0095（按键路径零扫描 / 微秒预算）、ADR-0096（符号快照与函数/类型高亮）

## 1. 背景与问题

1.41.0（ADR-0096）把函数补全池和函数/类型着色跑通之后，在真 PTY 里继续观察打字过程，并对第 2 项
「多行 `use` 收集」做源码与运行探针核对，暴露出四个问题（其中两个是**能把整个会话弄废**的存量 bug）：

1. **边敲边红**：声明 `sub my-foo` 后敲 `my-fo`、`use JSON::Fast` 后敲 `from-js`，只要没敲全且
   位于第一词位置，`error-marks` 就按「未知命令」给整词染红，敲全那一瞬才变回亮青。前缀本来就是
   用户在通往已知符号的路上，满屏红字违背 ADR-0034 手感层的初衷。
2. **失败的混合 `use` 格永久污染会话**（存量严重 bug，实测复现）：
   - `Session.!eval-raku` 在 EVAL **之前**把 `Parse.collect-uses` 的结果直接 push 进 `@.decls`
     （本想让当前格 prelude 带上它），而失败回滚只写了 `@.decls = @saved-decls.List if %decl<key>`——
     混合格 `%decl<key>` 为空，**不回滚**。
   - 实测：`use No::Such::ZZZ; say 42` 本格失败后，下一格敲 `1 + 1` 直接编译失败
     （prelude 里反复重放那句不存在的 `use`），后续所有格全部失败。
   - 顺带查明当前格执行根本不需要往 prelude 里预塞这份 `use`：`do { use JSON::Fast; from-json('[7]')[0] }`
     实测直接返回 `7`（分号已由 `scan-cell` 补齐，同一编译单元后续语句可见导入符号）。
3. **多行 / 含分号标签的 `use` 语句被截出残句**（存量严重 bug + 收集盲区）：
   - `Parse.scan-cell` 给 `use` 补分号时只扫到第一个换行且只看 `()[]{}` 深度，于是
     `"use JSON::Fast\n    :DEFAULT;"` 被改写成 `"use JSON::Fast;\n    :DEFAULT;"`——在第一行后强行
     插入分号把一条 `use` 截成两句。
   - `pure-decl` 与 `collect-uses` 都用裸 `$t.index(';')` 截第一条语句：
     `"use Foo :tags<;>;"` 被截成 `"use Foo :tags<;"`（`<` 未闭合的残句）塞进 `@.decls` 与
     `collect-uses`，后续 prelude 重放即炸。
   - `collect-uses` 逐行匹配且要求分号在同一行，多行 `use` 的混合格收集不全；
     `!collect-use-syms` 又直接跳过 `<src>` 含 `\n` 的条目，多行 `use` 导入的 sub 永远进不了补全。
4. **`symbols` 每格全量重传，且父侧把 `sig` 传过来就扔**：
   - 每格回 prompt 前 `sync-symbols` 都把全部 `name/kind/sig` JSON 往返一遍，符号表没变也照传。
   - `Keymap.set-symbol-table` 只存 `%SYM-KINDS`，把快照里现成的 `sig` 丢弃，后续菜单签名标签与
     签名提示要用时还得另查一次。

### 1.1 方案对比（针对「前缀误红」与「`symbols` 增量」两个有取舍的点）

| 问题 | 候选方案 | 评估 | 选择 |
|---|---|---|---|
| 前缀误红 | A. 行尾首词一概不标红，敲空格才标 | 改动力度大，可能改变 ADR-0034 对「敲完一个词停手看提示」的预期，且行尾含未知命令断言面不明 | 否 |
| | B. **仅当行尾词是已知名字的严格前缀时豁免**，敲出空格立即恢复标红 | 精准针对「正在拼一个已知名字的路上」；`nosuchcmd arg` 与行尾纯乱词照常红；默认参数保护纯函数调用方 | **采用** |
| `symbols` 增量 | A. 请求加 `known-gen` 参数，引擎只比 `gen` 数字 | 引擎重启后新进程 `gen` 从 1 重计，父侧若也拿旧 `gen` 比数字会碰巧相等而漏更新 | 否 |
| | B. **Server 进程内记 `$last-sym-gen`**（初始 `-1`），`gen` 未变回 `items: []`，父侧只在 `items` 非空时更新 | 不需要父侧传参或记状态；新引擎新 Server 进程 `$last-sym-gen` 必为 `-1`，第一次必回全量，跨重启数学上无串台 | **采用** |

## 2. 决定

### 2.1 前缀误红豁免（V-442）

- `Highlight.error-marks` 新增可选参数 `:&prefix-of-known`；不传时默认 `sub { False }`，因此
  `t/57`（V-280）等直接调用纯函数的测试与外部调用方行为**逐字节不变**。
- 命令标红分支额外判断：只有当首词**紧贴输入文本末尾**（`$ws0 + $w0.chars == $n`，后面尚未敲空格）
  且 `&prefix-of-known($w0)` 为真时才暂不推入 `kind => 'command'`。调用包在带 `CATCH` 默认 False 的
  块里，回调异常安全退化为原标红行为。
- `Session.error-marks` 传入 `self!prefix-of-known($w)`：只遍历四份**内存**名字池——
  `CORE-SUB-NAMES`（101 个静态常量）、`%!use-sym-sig` keys（已收集 `use` 导出）、`@.decls` 的 `<name>`、
  `$!shell.command-names`——先做首字符相等判断再做 `$n.chars > $w.chars && $n.starts-with($w)` 严格前缀判断。
  **不读 PATH 缓存、不触发内省、`!collect-*` 一律不调**（测试断言前后 `symbol-generation` 不变），
  每次调用微秒级，符合 ADR-0095 按键预算。

### 2.2 `use` 语句完整性与会话零污染（V-443）

- **`Parse` 语句结束定位**：
  - 新增 `use-semi-pos`：跳过引号（含 `"..."` 的 `\` 转义）与 `#` 注释，跟踪 `()[]{}` 及 `<>` 词引用深度，
    只认深度为 0 的第一个 `;`。`pure-decl` 的 `use` 分支与 `collect-uses` 共用它（不再裸 `index(';')`），
    因此 `:tags<;>` 或 `:opt("a;b")` 里的分号不会截断语句。`src` 允许含换行，只要是单条完整 `use` 语句
    （分号后只允许空白或注释）。
  - `collect-uses` 改为遍历 `top-statements($code)` 切出的语句，对 `use` 开头的语句用 `use-semi-pos`
    取完整 `use ...;` 入列，不再逐行要求分号落在首行。
  - `scan-cell` 的 `use` 补分号逻辑：遇到顶层 `;` 原样收下并收尾；遇到换行或 `#` 注释时，通过
    `use-continues-after`（向后跳过空白、空行和注释行，看下一个有效字符是否为 `:` 或 `,`）判断参数是否
    延续到下一行——是则原样保留换行/注释继续扫，不提前插分号。`use` 分支的 `<` `>` 也纳入深度计数，
    避免 `:ver<...>` 跨行时误判深度已归零。
- **失败零污染**：`Session.!eval-raku` 删掉 EVAL 前把 `@uses` push 进 `@.decls` 的循环，改在 `if $ok`
  分支里紧接 `@mixed-decls` 之后、`self!collect-use-syms()` 之前用 `self!put-decl($u)` 写入（同 key 原位
  替换或追加，不重复）。这样：
  - 任何失败的混合格/纯声明格都**不会**把未加载成功的 `use` 留在 `@.decls`；
  - 先前已成功导入的 `use` 也不会被别的失败格影响；
  - 当前格的执行仍由本格 `$cell-code` 自带 `use ...;` 完成（已在 Rakudo 2026.11 实测）；
  - 原有 `$is-type` 提前替换与 `if %decl<key>` 回滚逻辑保持不变。
- **多行 `use` 导出收集**：`!collect-use-syms` 去掉 `$src !~~ /\n/` 限制（`src` 现由 Parse 保证是单条
  完整 `use`），多行与带标签 `use` 导入的 sub 与单行 `use` 一样在成功格收尾内层 `do { <src>; …MY::.keys… }`
  收集一次，进入补全池、`%!use-sym-sig` 与 `!known-name`。`%use-sym-done` 成败各记一次的语义不变。

### 2.3 `symbols` 空 `items` 增量与父侧 `sig` 缓存（V-444、V-445）

- `Session.symbol-snapshot` 公开方法签名与语义**不变**（永远返回完整 `%(gen, items)`），因此 `t/136`
  直接调用它的全部断言不受影响。
- `Eval::Server` 请求主循环外设 `my Int $last-sym-gen = -1`；处理 `symbols` 请求时照常调
  `symbol-snapshot`，若返回的 `gen` 等于 `$last-sym-gen` 则发 `items => ()`（JSON `[]`），否则发全量
  `items` 列表，并更新 `$last-sym-gen`。`gen` 与 `items` 仍是 `FRAME-FIELDS` 的必填字段，`check-frame`
  照常通过，`PROTOCOL-VERSION` 仍为 `2`。
- `CLI.sync-symbols` 只在返回的 `items` **非空**时调 `Keymap::set-symbol-table`，空 `items` 保留父侧
  已有副本不动（同时兼容了 `Proxy` 在未就绪/异常兜底时返回 `gen=0, items=()` 保留旧表的意图）。
- `Keymap::set-symbol-table` 本身「传空表即清空」的契约**不变**（`t/136` 清空断言继续通过）。它新增
  `%SYM-SIGS` 缓存 `name => sig`，与 `%SYM-KINDS` 一起由同一指纹控制重建——指纹包含 `kind` 与 `sig`，
  所以 `sig` 补齐或变化时也会刷新。新增导出只读函数 `symbol-sig(Str $name --> Str)`（未知返回 `''`），
  供后续菜单签名标签与显式签名提示直接零 RPC 查询。
- `t/137` 增加源文件白名单自检：解析 `CORE-SUB-NAMES` 确认恰为 101 个、无重复，且在当前 Rakudo 下
  逐个 `::('&' ~ $n)` 均解析为 `Callable`。

## 3. 不做什么

- 不改 `my-fo arg`（已敲空格）的 `command` 标红，也不豁免行尾完全陌生的乱词（`nosuchcmdzz999` 仍红）；
  PATH 里几千个外部可执行文件的未敲全前缀**不纳入**豁免池（控制候选噪音与遍历量）。
- 不放宽 ADR-0034 对多语句/含元字符输入的既有处理（`$meta` 判定一行未动）。
- 不追求支持 `use` 语句参数 `<...>` 里裸分号同时出现在混合格 `top-statements` 切分边界的极端写法：
  这种写法在混合格里 `collect-uses` 因 `use-semi-pos` 找不到平衡分号会安全跳过（不产残句、不污染会话），
  纯声明格 `pure-decl` 已完整支持。
- 不给 `symbols` 协议加新必填字段、不升 `PROTOCOL-VERSION`；不改 `Session.symbol-snapshot` 返回形状。
- 本 ADR 只做 P1.5；菜单右侧签名标签、普通函数参数补全、显式签名提示键属于后续 P2，本 ADR 只备好
  父侧 `symbol-sig` 缓存，不提前画 UI。

## 4. 验证（Rakudo v2026.11，Linux x86_64 实测）

- `t/137-use-and-prefix-polish.t` **46 条**（新增，平铺断言、`done-testing`）：
  覆盖 V-442（纯函数默认兼容 / 钩子豁免 / 空格后仍红 / 会话声明、CORE、Shell 命令、`use` 导入前缀豁免 /
  陌生乱词仍红 / 前缀判定不改 `symbol-generation`）；V-443（失败混合格 `use` 后下一格 `1+1` 成功、
  失败 `use` 不入 `@.decls`、不弄丢先前已导入的 `JSON::Fast`、重复 `use` 不叠 key、`<;>` 与 `"a;b"` 分号
  定位、`scan-cell` 多行参数延续、默认导出与 `:sp` 标签互不混、多行 `use` 未预热即补出标签函数、
  listop 不误标、跨格返回 22、含签名入快照、混合格多行带注释 `use` 跨格可见）；V-444（独立真实引擎
  `Client` 验证首次全量 → 未变空 `items` → 新声明全量 → `restart` 后首次必回非空全量）；V-445
  （`symbol-sig` 读写/仅 sig 变化刷新/清空/过滤非法 kind，以及 101 个 CORE 白名单解析自检）。
- `t/41-eval-worker.t` **112 条**（在 1.41.0 的 111 条上新增 1 条 `%s3<items>` 空数组断言）；原 12 条
  `symbols` 断言全部保留通过。
- `t/136-symbol-snapshot.t` **62 条**（未改动）继续全绿，证明 `Session.symbol-snapshot` 完整语义与
  `set-symbol-table([])` 清空语义均未破坏。
- 相关回归套件 24 个文件全绿，共 **1873** 条实测 ok（0 失败）：
  `t/05-repl-session`（165）、`t/07-entrypoints`（59）、`t/10-repl-shell`（226）、
  `t/19-repl-experience`（98）、`t/33-colors`（120）、`t/34-userland`（66）、`t/37-command-table`（96）、
  `t/42-snapshot`（226）、`t/51-meta-provides`（32）、`t/52-load-all-modules`（108）、
  `t/57-feel-complete`（58）、`t/58-feel-field`（51）、`t/60-followups`（15）、
  `t/83-pipe`（53）、`t/89-completion-split`（64）、`t/92-completion-paths`（35）、
  `t/94-mixed-decl`（27）、`t/95-split-freeze`（77）、`t/104-unicode-input`（70）、
  `t/105-run-mode`（55）、`t/120-mcp`（52）、`t/131-snapshot-contract`（45）、
  `t/134-dsl-complete`（59）、`t/135-repl-smoothness`（16）。
- 连同上述 `t/136`、`t/137`、`t/41`，本轮共 **27 个 `.t` 文件、2093 条断言**全绿；`t/95` 的
  Session 规模冻结检查同步通过。
- 真 PTY 端到端（POSIX `openpty` + DSR 应答器 + 强制开色，`raku -Ilib bin/rakuish`）**15/15 通过**：
  声明 `sub my-foo { 99 }` 后逐键敲 `my-fo` 无 `\e[31m`，`<Tab>` 补成 `my-foo` 并出现 `\e[1m\e[36m`，
  回车返回 99；`my-fo arg` 与 `zznosuchcmd99` 仍出现 `\e[31m`；`use JSON::Fast;` 后 `from-js` 不红、
  `<Tab>` 补成 `from-json` 亮青；`class My-Type { }` 后 `My-Ty` 不红、`<Tab>` 补成 `My-Type` 出现
  `\e[1m\e[32m`；左右方向键插入求值正常，`exit` 退出码 0。

## 5. 边界与代价

- `!prefix-of-known` 每次按键在引擎侧遍历约 100 多个字符串（含首字符过滤），实测微秒级；但它只在
  `error-marks` 判定首词确属「未知且紧贴行尾」时才被调用，普通已知命令/已敲全的行不会走到这一步。
- 多行 `use` 的 `src` 含换行，作为 key 的一部分（`"use:$src"`）也是含换行字符串；key 仅用于内部
  去重与定位（`!put-decl` 的 `eq` 比较），不参与终端单行输出。
- `symbols` 帧在 `gen` 未变时 `items` 为空数组：任何第三方直接按帧解析的调用方若只判 `items.elems`
  就覆盖本地表，会把表清空——因此该语义明确写进 SPEC V-444 与协议注释，父侧官方入口（`CLI.sync-symbols`）
  已按「非空才更新」实现。`Session.symbol-snapshot` 进程内 API 不受此影响。
- 版本 1.42.0；ADR 总数 96 → 97（新增本文件）。
