# ADR-0096：符号快照补全与函数/类型高亮（不引入独立 LSP）

- 日期：2026-12-26
- 对象：Rakuish 1.41.0（交互式 REPL 的函数补全、符号高亮与按键热路径）
- 状态：Accepted（1.41.0）
- 输入：用户提问「其他 shell / bpython 的函数补全和高亮为什么智能流畅，Rakuish 该不该给 REPL 接 LSP 补全与高亮」与「该怎么继续改进」
- 相关：ADR-0011（高亮宽度与去 ANSI 不变式）、ADR-0034 / ADR-0035（手感层与错误标红优先级）、
  ADR-0051（线协议契约与增量纪律）、ADR-0065（补全 role）、ADR-0071（Session 不再拆分）、
  ADR-0094（DSL 补全）、ADR-0095（交互手感治理：按键路径零扫描）

## 1. 背景与问题

ADR-0095 把 PATH 同步扫描、`--help` 后台抢 CPU 与首次 Tab 冷 `require` 三条假死源拆掉之后，
REPL 的函数补全与函数/类型着色仍有四个结构性缺口：

1. **函数候选池残破**：`Session::Completion` 里只有 13 个手抄 `CORE-SUBS` 名字，
   `map` / `grep` / `join` / `sprintf` 等大量常用 CORE sub 不在裸词候选里；
   `use JSON::Fast;` 导入的 `from-json` 等导出 sub 也不进补全池与 `!known-name`，
   写成 `from-json arg`（无括号 listop）时会被误判成未知 shell 命令标红。
2. **连字符 / `::` 声明名补全截断**：`@.decls` 的 key 形如 `sub:my-foo`，旧代码用固定
   `substr(4)` 或类似切片提取 `<name>`，遇到含连字符/双冒号前缀的名字时提取残缺，
   实测 `sub my-foo` 之后 `my-fo<Tab>` 补不出来。
3. **函数/类型与关键字/普通变量一个颜色**：`highlight-line` 只有关键字、字符串、注释、
   数字与 sigil 着色，函数名与类型名没有视觉区分；用户问的「接 LSP 做补全与高亮」
   真正想要的核心体验就是这两项。
4. **按键重绘仍有两处隐性重复劳动**：
   - 纯光标移动（左右移动、Home/End）每按一次都会重跑 `get-marks`（跨进程 RPC 到引擎）
     与路径 `stat`（Windows 单次约 6 ms）；
   - `path-exists` 回调没有短缓存，同一路径参数在一行内反复被探活。

### 1.1 方案对比

| 方案 | 补全数据新鲜度 | 按键路径开销 | 跨进程/并发风险 | 结论 |
|---|---|---|---|---|
| A. 引入独立 Raku LSP 子进程（`rakudoc` / 外部 LSP server） | 它看到的是磁盘文件 AST，看不到引擎内跨格 `sub`（存在 `@.decls` prelude 重放里、不在磁盘） | JSON-RPC 来回 + 冷启动 + 文档同步；预热不齐就卡 | 多一条进程生命周期要管；会话声明同步等于维护影子状态 | **否决**（与 ADR-0095 §3 同因：会话状态在引擎内存里，复制即第二假死源） |
| B. 按键热路径上直接 `EVAL` / `require` 做内省 | 看似最新 | 每键触发编译与模块加载，几十 ms～秒级抖动 | MoarVM 编译锁与后台线程 EVAL 冲突（ADR-0095 Duckula 教训） | **否决** |
| C. **引擎侧安全点符号快照 + 父进程只读副本 + 本地词法高亮**（本方案） | CORE 静态名单常驻；`use` 成功格收尾立刻收一次；会话声明每格后同步 | 按键只做内存 Hash 查表；marks 纯光标移动命中缓存零 RPC | 无后台线程 EVAL/require；新 RPC 走既有主线程串行协议 | **采用** |

bpython 跟手的本质不是「背后有个语言服务器」，而是**候选与着色元数据已经在内存里、
按键时只查内存**。Rakuish 的双进程架构下，等价物就是：引擎在主线程安全点把「可补的
名字 + 签名摘要 + 种类」收敛成快照，父进程拿一份只读的名字 → kind 映射喂本地纯词法高亮。

## 2. 决定

### 2.1 P0：先止血（V-437、V-438）

- **声明名提取**：`Session::Completion` 从 `@.decls` 的 `sub:` key 取名字一律按第一个
  冒号后子串（`$k.substr($k.index(':') + 1)`），连字符与 `Foo::bar` 不再被截断。
  裸词与 `&` 前缀补全同步修复。
- **连带修掉一个存量持久化 bug**：测签名时发现 `sub my-foo(Int $x, :$pat = '{a, b}') { $x }`
  第一格能跑、**第二格整段 prelude 编译失败**。根因在 `REPL/Parse.rakumod` 的 `pure-decl`：
  它用 `$t.index('{')` 找 sub 体起点，直接撞上了默认值字符串 `'{a, b}'` 里的花括号，
  把残句 `sub my-foo(Int $x, Str :$pat = '{a, b};` 存进 `@.decls`，之后每格 prelude 重放都炸。
  修法：新增 `Parse.find-body-open`，只取引号/注释外、`()`/`[]` 嵌套深度为 0 的第一个 `{`，
  再从真正的体 `{` 配对找 `}`。
- **marks 缓存**：`Keymap` 的 `visible-input-field-string` 按
  `$buf ~ "\x0" ~ Continuation::continuation-source()` 做复合键缓存 marks。
  光标移动、菜单高亮变化等只重绘不改文本的操作直接命中缓存；文本变、续行源码变、
  或 `set-marks-provider` 换闭包（一律走 setter，不再直接给 `&GET-MARKS` 赋值）才重算。
- **`path-exists` 短缓存**：`Session.error-marks` 的 `path-exists` 加 1.5 s TTL（对齐
  ADR-0095 V-436 的 1.5 s 目录缓存口径），key 为 `$*CWD.Str ~ "\x0" ~ $p`（先展开 `~`），
  表满 512 条整表清空；stat 抛异常安全记为不存在。

### 2.2 P1 引擎侧：符号快照（V-439）

全部新缓存属性挂在 `Session` 类上（role 不能加属性槽，ADR-0060 / ADR-0071），补全 role
经私有活容器访问器或窄方法读取（同 `!type-cache` 模式）。

- **三类来源，统一成 `items`（每项 `name` / `kind` / `sig` / `source`）**：
  1. **CORE sub**：文件常量 `CORE-SUB-NAMES`（**101 个**常用 sub 白名单，已在 Rakudo
     v2026.11 逐一验证为 `Callable`）是**唯一真值**。补全直接用它，**零内省零等待**；
     签名摘要由 `!collect-core-syms` 在整个进程内**只做一次**批量内省补齐（带
     `$!sym-core-tried` 守卫，失败不重试）。
  2. **`use` 导入的 sub**：`!collect-use-syms` 在 `!eval-raku` 的 `if $ok` 分支、且
     `%decl` 与 `@mixed-decls` **已经插回 `@.decls` 之后**调用（纯 `use` 格走 `%decl`，
     放插回前会漏掉本次声明——开发中踩过）。只处理单行 `use` 源码串，按
     `%!use-sym-done{$src}` 记账（成败都记，绝不每格重试失败的模块）。每个新 `use`
     单独一次 EVAL：外层先声明签名助手 `__rakuish-sig`，内层 `do { <use src>; ... }`
     枚举 `MY::.keys` 里新增的 `&...` 名——利用 Rakudo 词法作用域事实：`do` 块内
     `MY::.keys` 只含该 `use` 新引入的符号，不会把外层助手与 CORE 符号混进来。
     内省结果写 `%!use-sym-sig`；名字同时进 `!known-name` 与补全池。
  3. **会话声明**：`@.decls` 的 `sub:` → `kind=sub, source=user`；`class|role|grammar|subset|enum:` →
     `kind=type`。用户 sub 的签名**不走 `EVAL` / `&::($name)` 内省**（`@.decls` 里的 sub
     是 prelude 重放进 `do { ... }` 的词法声明，模块作用域 `::('&name')` 根本看不到它，
     与 `inspect-name` 同一事实），改用 `!decl-sub-sig` 从 `<src>` **零 EVAL 词法截取**
     第一个 `(...)` 参数表：跳过引号（含转义）与 `#` 注释、括号配对归零、空白折叠为单空格、
     超过 120 字符截断。因此默认值里的花括号/逗号（`'{a, b}'`）不会截断签名。
- **签名摘要助手 `__rakuish-sig`**：优先读 `.candidates` 的真实签名（proto 的
  `.signature.gist` 是空壳 `($, |)`，如 `map` 要看 candidates 才拿到 `(&code, +values)`），
  滤掉 `($, |)` / `(\x)` / `(|)` 等占位壳；内部全部 `{ CATCH { default { ... } }; ... }`
  包裹（`CATCH` 必须在块内），输出单行、≤120 字符。取不到给空串，不炸主流程。
- **补全接入**：`&` 上下文补 `!core-sub-names`（带 `&`）+ `!use-sub-names`（带 `&`）；
  裸词上下文在原有 builtins 之后并入 `!core-sub-names` 与 `!use-sub-names`。保留既有
  契约：Shell 同名命令过滤（`ls` 仍首推 `ls `）、仅对用户词做子序列模糊回退、
  返回完整替换 `0..光标` 的整段字符串。
- **`!known-name` 只加 `%!use-sym-sig`**：不把全部 CORE 名塞进 `!known-name`，因为
  `!known-name` 参与 shell 形 listop 的 `command` 误标抑制，CORE 全量放进去会让
  `ls`/`dir`/`copy` 等与文件操作同名的 sub 改变 ADR-0034 错误标红语义（ADR-0034 不放宽）。
- **按键路径零 EVAL / 零内省**：`completions` 与 `error-marks` 只读上述内存表。
  `symbol-snapshot` 每次调用会顺手触发 `!collect-core-syms`（一生一次）与
  `!collect-use-syms`（无新 `use` 时立即返回）并计算指纹（`name:kind:sig` 排序拼接）：
  指纹变了才 `$!sym-gen++`，没变原样返回旧 `gen`。
- **预热**：`Eval::Server.prewarm-completion` 里 `try { $session.warm-symbol-cache() }`，
  引擎主线程提前把 CORE 签名摘要内省完（1.58.0 起为 ready 后分片异步预热，见 ADR-0112）。

### 2.3 P1 协议与父侧：增量 `symbols` 帧与本地着色（V-440、V-441）

- **协议增量，版本仍是 2**：新请求 `cmd/op => 'symbols'`（沿用 `Client.request` 的
  `cmd` 字段），终帧 `event => 'symbols'`（必填 `gen`、`items`），登记进
  `Protocol.FRAME-FIELDS`。旧父进程不发 `symbols`、新父进程对新引擎串行一问一答，
  无破坏性变更，`PROTOCOL-VERSION` 保持 `2`。
- **封装链**：`Eval::Server` 加 `when 'symbols'`；`Eval::Client` 加 `symbol-snapshot()`；
  `Eval::Proxy` 加 `symbol-snapshot()`（未 ready 或任何异常 CATCH 兜底返回
  `%(gen => 0, items => ().List)`，绝不让 UI 因符号表抛异常）。
- **父侧同步时机（全部在安全点，不在按键上）**：`CLI` 的 `sync-symbols()` 只在
  `$tty` 为真且引擎 `$ok` 时执行，调 `$sess.symbol-snapshot` 后把 `items` 交给
  `Keymap::set-symbol-table`。三处调用：
  1. `finalize-engine` 置 `$engine-booted = True` 后；
  2. 非乐观启动分支 `finalize-engine() || exit 1` 之后；
  3. 主循环每格结束（非 `op=more`）回到下一次读键之前。
  因此用户敲完 `sub my-foo ...` 回车、下一格 prompt 出现时，`my-foo` 已经在父进程符号表里。
- **父侧本地高亮**：
  - `Keymap` 持有 `%SYM-KINDS`（`name => 'sub'|'type'`）与指纹 `$SYM-SIG`。
    `set-symbol-table` 先过滤非 Hash / 空名 / 非 `sub|type` kind 的项，指纹不变不重建。
  - `highlight-line` 新增可选参数 `Hash :$sym-kinds = %()`：普通标识符词段先判
    `KEYWORDS`（关键字色优先），再按 `$sym-kinds{$w}` 给 `sub` → `b-cyan`（亮青）、
    `type` → `b-green`（亮绿）。符号色直接在渲染分支给词段上色，**不往 `@marks` 塞区间**，
    因此不扰动 marks 排序，也不影响错误标记；当错误 `@marks` 带 `@cover` 时仍由
    `seg-at` 的错误色覆盖函数色（ADR-0011 / ADR-0034 优先级不动）。
  - ADR-0011 不变式保持：`strip-ansi` 后逐字符等于原文；可见宽度等于 `display-width`；
    `:!color` 原样返回；空 `sym-kinds` 与旧版逐字节一致。

## 3. 不做什么（边界）

- **不接独立 LSP 进程，不做跨文件定义跳转 / 悬停文档浮窗**：本 ADR 只解决 REPL 会话内
  函数/类型「补得出来、分得清颜色」。跨文件静态分析若未来需要，仍按 ADR-0095 留给
  `Rakuish::Lsp` 挂载外部语言服务。
- **不做行内实时参数签名浮窗，也不把参数名补全推广到所有普通 sub**：行编辑器目前只有
  `get-completions` / `get-marks` 两个回调（ADR-0094 已记此边界）；`__rakuish-sig` 与
  `decl-sub-sig` 已把签名摘要备在快照 `sig` 字段里，但 P1 不画浮窗。DSL 参数补全仍由
  `DslComplete`（ADR-0094）负责。
- **不在按键路径上 EVAL / `require` / 起后台线程跑 EVAL**：所有内省都在引擎主线程的
  ready 预热、成功格收尾或 `symbols` 请求里。
- **不放宽错误标红语义**：敲 `my-fo`（尚未敲全、且不在 PATH/命令表）在第一词位置仍按
  ADR-0034 被 `command` 红覆盖；敲全成 `my-foo` 或写在参数位置（`say my-foo`）立即显示
  函数色。这是刻意保留的「错误色最高优先级」，不是 bug。
- **不改 `&` sigil 前缀着色规则、不给字符串/注释里的同名文本上色**：函数色只作用于
  词法分析器判出的普通标识符词段。
- **`use` 导出收集限制**：只处理单行 `use ...;`；多行带复杂 `use` 参数或 `EXPORTHOW`
  魔术模块导出失败/异常时记空、不阻塞求值，也不重试刷屏。`use` 失败（模块不存在）
  不会进 `%!use-sym-sig`（对应格 `$ok` 为 False，不进 `@.decls`）。

## 4. 验证（Rakudo v2026.11，Linux x86_64 实测）

- `t/136-symbol-snapshot.t` **62 条**（新增，平铺断言 + `done-testing`）：
  连字符补全、`{` 默认值跨格持久化回归、未预热即有 CORE 候选、按键路径不触发内省
  （`gen` 不变）、`use JSON::Fast` 后未预热即补出 `from-json` 且 listop 不误标 command、
  用户 sub 花括号默认签名完整截取、`gen` 指纹单调与稳定、失败 `use` 不污染、
  `highlight-line` 优先级（关键字 > 符号、错误 `@cover` > 符号）与 `strip-ansi`/宽度
  不变式、Keymap marks 缓存（光标 5 次移动 provider 调用零增长、文本/续行/换 provider
  失效）、父侧符号表着色与清空无残留。
- `t/41-eval-worker.t` **111 条**（新增 12 条 `symbols` 帧往返断言）：真实引擎子进程
  经 JSON 线协议取快照、`map` 在池、`gen` 单调/稳定、新增 `proto-sym-foo(Int $x)` 后
  跨进程可见且签名含 `Int`、`check-frame` 缺 `gen` 抛 `X::Rakuish::Protocol`、合法帧放行。
- 版本与元数据守卫：`t/51-meta-provides.t` **32 条**（META6 / CLI / bin / Notebook
  版本一致、README / MANUAL / HANDOFF / ADR-INDEX / SPEC 版本一致、ADR 份数 96、
  CHANGELOG 首节为 1.41.0）；`t/52-load-all-modules.t` **108 条**（全模块 require
  编译冒烟）；`t/120-mcp.t` **52 条**（MCP `SERVER-VERSION` 与 META6 一致）；
  `t/59-feel-pty.t` **1 条**（PTY 冒烟）。
- 相关回归全绿（本机实测 ok 数）：`t/05` 165、`t/07` 59、`t/33` 120、`t/34` 66、
  `t/42` 226、`t/60` 15、`t/65` 123、`t/89` 64、`t/92` 35、`t/94` 27、`t/95` 77、
  `t/105` 55、`t/134` 59、`t/135` 16。
- **真 PTY 端到端验收**（`pty.openpty` + DSR 状态机驱动 `raku -Ilib bin/rakuish`，
  13/13 通过，`rakuish --version` 输出 `rakuish 1.41.0`）：
  `sub my-foo` 后 `my-fo<Tab>` 补成 `my-foo` 且渲染含 `b-cyan`（`\e[1m\e[36m`）；
  `use JSON::Fast;` 后 `from-js<Tab>` 补成 `from-json` 且含 `b-cyan`；`say my-foo` /
  `say from-json` 非命令位含 `b-cyan`；`class My-Type { }` 后输入 `My-Type` 含
  `b-green`（`\e[1m\e[32m`）；未敲全的 `my-fo` 在命令位仍是错误红（ADR-0034 契约）；
  方向键/Home/End 后进程健康，`exit` 干净退出码 0。

## 5. 边界与代价

- `use` 收集每个新单行 `use` 源码在成功格收尾多一次进程内 EVAL（实测单模块几十 ms，
  发生在回车之后、下一格 prompt 渲染前，不在按键上）；冷 `use` 模块本身的加载成本与原先相同。
- `symbol-snapshot` 每格结束只传一次小 JSON（101 个 CORE + 已收集 use + 用户声明，
  量级几十 KB），且只在 TTY 引擎模式跑；`gen` 不变时父侧只比一次字符串指纹，不重建 Hash。
- `CORE-SUB-NAMES` 是白名单而非全 CORE 419 个函数：刻意控制候选噪音与快照体积，
  常用 101 个覆盖日常脚本绝大多数场景；漏掉的小众 CORE 函数在 Rakudo 里照常能跑，
  只是暂不给专属补全与函数色（后续加名字只需改 `CORE-SUB-NAMES` 一处并核对 `Callable`）。
- `!collect-use-syms` 的「`do` 内 `MY::.keys` 只含新导入符号」行为在 Rakudo v2026.11
  实测成立；若未来 Rakudo 改变词法作用域枚举行为，最坏结果是混入外层可见符号进 `use`
  候选池，不影响求值正确性与按键安全。版本 1.41.0。
