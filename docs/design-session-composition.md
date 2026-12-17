# Session 组合式重构设计（草案）

> 状态：**已实施第一、二步（Parse / Render 拆独立模块）**，草案 v3（2026-12-15）。
> 关联：本设计将修订 ADR-0071（Session 拆分冻结）与 SPEC §3.91。
> 背景动因：`lib/Rakuish/REPL/Session.rakumod` 2,657 行，一个对象同时承担
> 会话状态 / 求值 / 输入解析 / 命令分流 / 渲染五个角色，属"长臂管辖"。
> 用户方向：总体抽象层 + 具体实现组合（Raku 落地为门面 + 组合，has-a）。

---

## 1. 问题诊断

Session 2,657 行，五个角色共享同一批状态（`@.decls` / `%.state` / `@.out` /
`$!index`），所以拆不散：

| 角色 | 对应代码 | 行数 |
|---|---|---|
| 会话状态容器 | 属性声明 | ~140 |
| 求值器 | `!eval-raku` + prelude + 声明记账 | ~950 |
| 输入解析器 | `!scan-cell` / `!pure-decl` / `!split-*` / `!error-loc` | ~700 |
| 命令分发器 | `!eval-line-body` / 命令表 / set / 历史替换 | ~260 |
| 渲染器 | `render` + 辅助 + prompt | ~200 |

现状：已拆 12 个 role（3,013 行在外），剩余核心被 ADR-0071 冻结
（"求值核心五方法 + render 留 Session"）。冻结的前提是"状态留 Session、
逻辑搬走会反转依赖"——**组合式重构（状态随逻辑下沉）正好破解该前提**。

## 2. 硬约束（实测确认，设计必须满足）

| # | 约束 | 依据 |
|---|---|---|
| C1 | **EVAL 必须留在 `Rakuish::REPL::Session` 类方法里**——词法包决定 `my class Foo` 落哪个命名空间，快照 `.raku` 前缀剥离认本类名；独立类/role 里 EVAL 会污染成 `…::Eval::Foo` | Persistence/Completion 注释 + ADR 实测 |
| C2 | **公开访问器名是冻结契约**——`$.index/$.config/$.sys/$.history/$.snapshot-path/$.cells/%.state/@.decls/@.out` 等被 CLI/Server/MCP/t/ 直接读写，名字不能变 | 66 个测试 1437 处调用 |
| C3 | `Eval::Proxy` 是门面 API 的现成清单（逐条镜像前端消费的接口） | Proxy.rakumod 16-302 |
| C4 | 6 个 role（Exec/Debug/GrammarDebug/Search/Sync）调 Session 私有 `!split-argv/!split-pipeline/!unclosed-quote/!emit-chunk/!remember/!strict-result` | role 调研 |
| C5 | **RakuAST 2026.11 resolver bug**：方法体内删大段代码（词法变量减少）→ 编译崩溃 `Cannot unbox Nil to str`；**删整个方法不触发**（实验 Z1-Z5 证明） | 本实验 §5 |
| C6 | unit class 的顶层 sub 无法经 `Foo::bar` 访问（`Could not find symbol`） | 本实验 §5 |

C1 否决"求值核心拆成独立 Eval 类"；C5 否决"方法体内重组拆分"（!build-prelude
拆分失败即此），但**不否决"整个方法搬走"**——这是本次设计能成立的关键。

## 3. 目标架构

```
Rakuish::REPL::Session（门面 + 求值核心，2,657 → 目标 ~1,550-1,800 行）
├── has Rakuish::REPL::Parse      $parse      # 新建：纯函数解析层（~566 行）
├── has Rakuish::REPL::Render     $render     # 新建：渲染层（~230 行，状态独立）
├── has Rakuish::REPL::Shell      $shell      # 已有（组合先例）
├── has Rakuish::CommandRegistry  $commands   # 已有（组合先例）
├── has Rakuish::Sys              $sys        # 已有
├── 求值核心：!eval-raku 族 + 会话状态         # 留 Session（C1 硬约束）
└── 命令分流：命令表 / !dispatch-command      # 留 Session（可选后续拆）
```

组件接口用 role 声明（抽象契约）+ 类实现（具体实现），对应"抽象层 + 具体实现"：

```raku
role Rakuish::REPL::Parse::API { ... }        # 抽象契约
class Rakuish::REPL::Parse does Rakuish::REPL::Parse::API { ... }
```

## 4. 组件规格

### 4.1 `Rakuish::REPL::Parse`（第一步；纯函数，零状态，风险最低）

已实验验证可拆（§5）。方法清单（全部从 Session 逐字节搬移 + `!` 公开化）：

| 方法 | 行数 | 备注 |
|---|---|---|
| `scan-cell(Str --> Hash)` | 222 | 格扫描（名字/代码） |
| `pure-decl(Str --> Hash)` | 226 | 纯声明格判定 |
| `find-top-level-semi` / `find-top-level-gt` / `find-block-close` | ~90 | pure-decl 内部辅助（`method!xxx` 无空格写法） |
| `split-argv` / `split-pipeline` / `unclosed-quote` | 75 | 命令分词（**role 依赖**，见 §7） |
| `take-name` / `terminate-decl-stmt` | 24 | |
| `top-statements` / `decls-in-cell` / `collect-uses` | 70 | 混合格声明 |
| `error-kind` / `error-loc` | 36 | 错误分类/位置 |
| `prelude-tokens`（方法，非顶层 sub） | 3 | **C6**：unit class 顶层 sub 无法经 `::` 访问，须做成方法 |
| 常量：`DECL-STMT-START` / `COMPILE-ERROR-NAME` / `DENIED-NAME` | | 随方法族搬入 |

依赖：无（纯输入输出）。`!state-alias`（读 %.state）**留在 Session**。

### 4.2 `Rakuish::REPL::Render`（第二步；状态独立下沉）

持有状态：`$.color $.tty $.width $.height $.live-out $.want-display @!displays $!render-source`。
搬入：`render`、`render-prompt`、`!render-command-help/env-hash/stat/write`、`!color-on`、
`set-color/set-tty/set-stream-out/set-display`、`add-display/take-displays`、
`pager-page-size/set-size` ≈ 230 行。
依赖：`$!shell`（尺寸同步）、渲染辅助 `!fmt/!render-table-value/!render-path-list`（在
Diagnostics role，须随迁或注入）。`!emit-chunk` **留 Session**（t/90 钉住，直连引擎协议）。

### 4.3 求值核心（留 Session，不拆）

`!eval-raku`（342）+ `!eval-in-session` + `!state-alias` + `!remember` + `!strict-result` +
`!finish` + `eval-line/eval-script/run-script/run-rc` + 全部会话状态 ≈ 1,100 行。C1 硬约束。
内部**不重组**（C5：方法体内删段触发 RakuAST bug）。

### 4.4 命令分流（留 Session，可选后续拆）

命令表 / `!dispatch-command` / `!eval-line-body`。t/91 钉"表与分流器留 Session 仅一处"；
拆成独立对象需注入 `$session` 做动态派发，收益/风险比一般，**留 Session**。

## 5. 可行性实验（2026-12-15 实测，本设计的依据）

### 5.1 RakuAST bug 触发边界

| 实验 | 操作 | 结果 |
|---|---|---|
| （2026-11 系列） | 删 `!eval-raku` 方法体内 prelude 段（105 行，词法变量 -12） | **FAIL**（resolver 崩溃） |
| W1 | 删段 + 补 12 个词法变量 | COMPILE-OK（变量数量是关键，非行数） |
| Z1/Z3/Z4 | **删整个方法**（1/7/9 个，Session 2,663 → 2,182 行） | **COMPILE-OK** |
| Z5 | 端到端：Parse 模块 + Session 变体（2,125 行，调用改公开） | 编译 + **运行验证通过** |

**结论**：RakuAST bug 只与"单个方法体的词法变量结构"有关；"删除整个方法"
不影响其他方法体 → 拆分方法族安全。

### 5.2 端到端验证（Z5）

- `lib/Rakuish/REPL/Parse.rakumod`（566 行，11 方法 + 3 常量）独立编译 OK；
- Session 变体：删 11 方法 + prelude-tokens + `use Rakuish::REPL::Parse;` + 调用点改
  `Rakuish::REPL::Parse.new.xxx(...)` → 编译 OK、运行 OK
  （跨格变量 `my $a=10; sub f{$a+1}; f()+2 → 13`；声明重放 `class Foo → Foo.new.x → 7`）。

### 5.3 实验暴露的实施要点

1. Session 必须 `use Rakuish::REPL::Parse;`（运行时符号解析需要）；
2. 方法族依赖整组搬：`pure-decl → find-top-level-semi/gt/find-block-close`；
3. `method!xxx`（无空格）写法也要按 `method !xxx` 匹配定位；
4. unit class 顶层 sub 不能经 `::` 访问（C6）→ 一律做成方法；
5. 调用点改公开：`self!scan-cell` → `$!parse.scan-cell`（实施时用 `has $.parse` 单例，
   不用实验里的每次 `Parse.new`）。

## 6. 分步实施路线

| 步 | 内容 | Session 行数 | 验证 |
|---|---|---|---|
| 1 | Parse 拆独立模块（§4.1） | 2,657 → ~2,100 | 编译 + t/05（扫描/声明 168 处断言）+ t/52 |
| 2 | Render 拆独立模块（§4.2） | → ~1,900 | t/10/t/33（颜色/尺寸） |
| 3 | 评估点：全量套件 + 行数 | ~1,900 | 若仍嫌大，进入步 4 |
| 4 | （可选）Dispatch 拆独立模块 | → ~1,550 | t/91 重写 |
| 5 | 收尾：SPEC §3.91 重写、ADR-0071 追加、守卫测试更新 | | 全量回归 |

每步保持：**行为 byte-identical**（纯搬移）、**公开访问器名不变**（C2）、
**求值核心不拆**（C1）、**不做方法体内重组**（C5）。

## 6.1 实施记录

### 第一步（2026-12-15）：Parse 拆独立模块 ✅

- 新文件 `lib/Rakuish/REPL/Parse.rakumod`（16 方法 + 3 常量，640 行）：`prelude-tokens`
  与 15 个解析方法（scan-cell / pure-decl / find-top-level-semi|gt / find-block-close /
  split-argv / split-pipeline / unclosed-quote / take-name / terminate-decl-stmt /
  top-statements / decls-in-cell / collect-uses / error-kind / error-loc）；
- Session：2,663 → 2,010 行（-653）。删除方法族 + `prelude-tokens` + 三个文件级常量；
  调用点全部改 `$!parse.xxx(...)`；新增 `use Rakuish::REPL::Parse;` 与
  `has Rakuish::REPL::Parse $.parse = Rakuish::REPL::Parse.new;`；
- role 迁移（7 个文件 13 处）：Exec / Debug / GrammarDebug / Search / Sync / Cells /
  Replay 的 `self!split-argv` 等 → `$.parse.split-argv` 等；
- 守卫测试：t/90（分词断言改 Parse）、t/95（核心清单改 `!eval-raku/!eval-line-body`，
  解析层断言在 Parse）、t/87（Cells 的 split-argv 断言）、t/89/91（行数下界 2,200 → 1,900）；
  META6 provides 登记 Parse；
- 验证：t/05/10/19/34/42/48/52/64/82/87/88/90/91/92/94/95/100/105/112/113/118/119/120
  等 60+ 套件全绿；运行验证（跨格求值 / 声明重放 / set / 历史替换 / `!` 命令）通过；
- 待办（后续步骤做）：SPEC §3.91 表格与冻结章节更新、ADR-0071 追加裁决记录、
  新增 Parse 模块自身的大小守卫（§9 未决问题 3）。

### 第二步（2026-12-15）：Render 拆独立模块 ✅

- 新文件 `lib/Rakuish/REPL/Render.rakumod`（23 方法 + 5 常量，505 行）：渲染主方法
  （render / render-prompt / 4 个 !render-* / !color-on / 各 setter）从 Session 搬入；
  值渲染辅助（fmt / render-table-value / render-path-list / render-bytes / table-text /
  render-wide-table / fits-width / col-cap / fit-cap）从 Diagnostics 搬入；
- Session：2,010 → 1,806 行（-204）。删除渲染方法族与 want-display/@!displays/
  $!render-source 状态；`use Rakuish::REPL::Render` + `has $.render`（注入 session）；
  10 个委托方法保留公开 API（C2）；`!finish` 写 `$!render.render-source`；
  set-stream-out / set-code-stream / !emit-chunk 留 Session；
- Diagnostics：813 → 545 行（-268）。渲染辅助与常量（FRAME-*/MIN-COL-WIDTH/
  MIN-READABLE-CAP/MAX-RENDER-CHARS/BUF-PREVIEW）迁出；剩余 1 处 `self!color-on`
  改 `$.render.color-on`（其余调用随方法迁走）；
- 守卫测试：t/95（render 断言改"在 Render 模块 + Session 委托"）、t/90/91/89
  （行数下界 1,900 → 1,700）；META6 provides 登记 Render；
- 验证：t/05/08/09/10/18/19/33/34/37/42/45/51/52/64/73/80/82/85/87/88/89/90/91/
  92/94/95/100/112/113/119/120 等 30+ 套件全绿；运行验证（render/set-color/
  set-tty/set-size/prompt/display/who 命令链）通过；
- 经验：单行方法（`{ ... }` 整行）的 span 定位要单独处理；`&!prompt()` 迁组件后
  必须写成 `$!session.prompt.()`（方法调用 vs Callable 调用语义不同）；
  Diagnostics 常量分散（MAX-RENDER-CHARS 在 706 行、BUF-PREVIEW 在 735 行），
  分段提取避免吞入方法；
- 待办：SPEC §3.91 / ADR-0071 更新、Render 模块守卫（§9 未决问题 3）。

### 6.2 第三步（2026-12-16，M6 角色优化）：role 运行期按需组合 ✅

- 背景：Session 编译期 `does` 12 个 role，`-e` 被迫加载全部 role 模块
  （M6 Tier 1 减重的外在依赖）。
- 方案：保留 12 个 role 文件；Session 仅静态 `does` 带属性的 Commands / Config
  （两个 role 把 `$.error-mode` / `$!last-error-kind` / `$!last-error-loc` /
  `%.features` 并进 Session 布局，Rakudo 实例创建后不能补属性槽）。其余 10 个
  无属性 role 改运行期组合：
  - `METHOD-ROLE` 表（方法名 → role 短名）、`LAZY-ROLE-ORDER`；
  - `FALLBACK` 首次调用未知方法时找表 → `!compose-lazy-role`：静态字面量
    `require Rakuish::REPL::Session::X;` + `Rakuish::REPL::Session.^add_role(::(...))`
    + `^compose`；
  - 非 minimal 会话在 TWEAK 一次性组合全部 10 个（`^can` / 方法可用性与旧
    `does` 一致）；`:minimal(True)` 的 `-e` 只按实际调用的方法加载。
- 跨边界私有方法改公开名（懒 role 的私有方法不在类方法表里，无法从
  Session / 命令表派发）：`cmd-*`、`dispatch-bang`、`resolve-type`、
  `render-trace`、`value-size`、`value-type`、`init-snapshot`；命令表分流由
  `self!"$m"()` 改 `self."$m"()`。
- 实测经验：metamodel 调用必须针对类类型对象（`Rakuish::REPL::Session.^add_role`），
  对实例 `self.^add_role` 会使实例类型与类身份分离，typed 参数绑定报
  `expected Rakuish::REPL::Session but got ...`。
- 其他：`!eval-raku` 的快照收尾加 `if $.snapshot-on` 守卫（minimal 下不再为
  no-op `save-snapshot` 懒加载 Persistence）；Config / Search 两处动态
  `require ::($mod)` 改静态字面量分支，Reku 可达集清零 unresolved → `certain`。
- 效果：静态 eager `use`/`need` 图 29 → 19 模块（累计 78 → 19）；`-e '1+1'`
  实际加载 lib 模块 23 → 22 个；守卫 `t/84`–`t/91` / `t/95` / `t/100` 同步。
- 文档：SPEC §3.91 追加 1.34.0 记录；ADR-0071 §11 追加裁决。

### 6.3 第四步（2026-12-17，M6 Tier 1）：`-e` 快路径 `Rakuish::Tier1` ✅

- 目标：M6 验收线「Tier 1 模块数 ≤12」。此前 `-e '1+1'` 实际加载 22 个本地模块
  （CLI + Session + Parse/Render/Shell/角色等），Reku 全闭包 95。
- 方案：新增 `lib/Rakuish/Tier1.rakumod`，`bin/rakuish` 在 `require CLI` 前先试
  `Rakuish::Tier1::run-e`：
  - 仅当 stdout 非 tty、单行、无分号、非声明/`use` 开头的简单表达式；
  - 只加载 `Tier1` + `Audit`（审计记录）+ `Startup`（启动探针）3 个本地模块；
  - 输出渲染复刻 Render 的常规值规则（`Out[1] = 值`、Hash `k=v`、Str 原样、
    Bool::True 只吐输出、Nil/类型对象、运行错误文案），审计与启动探针字段一致；
  - 编译错误（无副作用）与其余复杂输入返回 Nil 落回完整 CLI/Session，行为保持
    原样：`ls` / `!` / `set` / 会话命令 / 声明格 / 错误格式都走旧路径。
- 守卫：`t/125-tier1.t`（静态闭包 3 ≤12、行为 smoke、回退语义）。
- 指标：实际加载本地模块 22 → **3**；Reku 可达集（`precache.json` 入口
  `lib/Rakuish/Tier1.rakumod`）**3 可达 / 0 unresolved / confidence=certain**；
  Precache 预加载 3 模块，warm 端到端 ~0.44–0.58 s（daemon 内 ~7 ms）。

## 7. 守卫测试与文档改造（每步同步）

| 文件 | 现状 | 改造 |
|---|---|---|
| t/90-exec-split.t | 钉 `!split-argv` 等留 Session | 断言改为"在 Parse.rakumod 且 Session 无重复" |
| t/95-split-freeze.t | 钉 `!pure-decl/!scan-cell/!error-loc/render` 留 Session + 12 role 冻结 | 核心方法清单改为"求值核心留 Session"；新增 Parse/Render 模块守卫 |
| t/91-command-table.t | 钉命令表/`!dispatch-command` 留 Session | 步 4 才动 |
| SPEC §3.91 | 冻结章节 | 重写为新架构章节 |
| ADR-0071 | 拆分冻结裁决 | 追加"组合式重构"裁决记录 |
| META6.json | provides | 登记 `Rakuish::REPL::Parse` / `Render` |

role 迁移（步 1 影响 6 个）：Exec/Debug/GrammarDebug/Search/Sync 的
`!split-argv/!split-pipeline/!unclosed-quote` 调用改为 `$.parse.split-argv` 等。

## 8. 风险与缓解

| 风险 | 缓解 |
|---|---|
| EVAL 命名空间污染（最高） | 求值核心不拆（C1），组件无 EVAL 逻辑 |
| 公开访问器名变更 | 门面转发保留全部名字（C2） |
| role 私有调用断链 | 6 个 role 调用点逐处改公开组件引用 + 新守卫断言 |
| RakuAST 2026.11 bug | 只做"整方法搬移"（已验证安全）；不做方法体内重组 |
| 快照/补全依赖 | 求值状态不动，Persistence/Completion 零迁移 |
| 组件间循环依赖 | Parse/Render 单向依赖 Session 公开访问器，Session 注入组件 |

## 9. 未决问题

1. Render 组件的渲染辅助（`!fmt` 等在 Diagnostics role）随迁还是注入——实施时定；
2. Dispatch 是否拆（步 4）——步 3 评估点决定；
3. 组件文件是否也挂行数/方法数守卫（防新模块长回去）——建议加，实施时定。

---

*本文档为优化依据与参考。实施时每步更新本档（版本递增），保持"设计 → 实验 → 实施 → 验证"闭环。*
