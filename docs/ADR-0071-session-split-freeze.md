# ADR-0071：Session 拆分到此为止（V-365）

- **状态**：已采纳（0.157.0）
- **日期**：2026-12-01
- **相关**：ADR-0060（第一步，规则起点）、ADR-0061 / 0062 / 0063 / 0064 / 0065 / 0066（第二至七步）、ADR-0067（命令表）、ADR-0070（混合格）
- **测试**：`t/95-split-freeze.t`（21 条，新）；既有的 `t/84`–`t/94` 结构守卫全部保留

## 1. 背景

0.146.0 到 0.152.0 之间做了八次拆分，`lib/Rakuish/REPL/Session.rakumod`
从 **4,304 行降到 2,425 行**，2,259 行搬进八个 role：
Commands 49 / Cells 182 / Completion 263 / Config 295 / Exec 343 /
Replay 273 / Persistence 417 / Diagnostics 437。

到 0.157.0，用户问了一个正确的问题：**还有必要继续拆吗，我担心会带来更多逻辑错误。**

这个问题不能靠"感觉还好"回答，所以本文先把账算清，再给判据。

## 2. 已经发生的账：四次回归，全部在接缝上

| 回归 | 出自哪一刀 | 性质 | 是否流出到发布版 |
|---|---|---|---|
| `method log-path { $.log-path }` 自递归 → MoarVM panic | Diagnostics（0.147.0） | 接缝：访问器与属性同名 | 否，当轮被 `t/34` 抓住 |
| 手写只读方法覆盖了 `is rw` 属性 → `Cannot modify an immutable Str` | 同上 | 接缝 | 否，同上 |
| `self.read-line()` 当成 `&!read-line()` 用 → paste 死循环 | Replay（0.150.0） | 接缝：**可调用属性**不是访问器 | 否，全套件 600 s 超时抓住 |
| `t/88` 读真 `$*IN`、`t/90` 写死 `findstr` | Replay / Exec 两刀的**测试** | 环境假设（不是逻辑） | **是**：0.154.0 / 0.155.0 上用户 `zef install` 撞到 |

**没有一次是"搬过去的那段逻辑算错了"。** 这不奇怪：搬迁时函数体是逐字节照抄的，
`!cmd-perf` 搬进 `Diagnostics` 之后仍然是同一个 `!cmd-perf`。会出错的是
**它在新家里怎么找到旧邻居**：属性可见性、方法同名、role 自己的 `use`、测试跑在什么 stdin 上。

这条规律决定了后面两次真 bug 与拆分无关：0.156.0 的混合格声明丢失和
`bundle-of(Sub)` 空白格都是功能实现里的缺陷，被补全排查捎带挖出来的。

## 3. 判决据：什么样的簇才允许再拆

四条**同时**满足才动：

1. **朝外零私有状态读取**——它需要的状态已经通过公开属性/方法可得，或者只需要
   `self!` 调用（ADR-0065 的窄入口算这一类）。
2. **只有一个入口**——外面通过一个方法进来，不是被十几个地方各调一点。
3. **有专属测试**——能把"搬没搬对"钉住，而不是靠全套件兜底。
4. **搬完 byte-identical**——纯搬移，顺带改逻辑的一律不算拆分，另开版本。

前八刀里，Replay / Exec / Cells / Completion 都满足；Persistence 差一点（EVAL 要留在 Session，
靠 `!eval-in-session` 补），Diagnostics 差在入口多。

## 4. 剩下 2,425 行的耦合测量（反对继续拆的硬数据）

按方法体区间统计"它读了多少种私有属性"（`@!x` / `$!x` / `%!x` / `&!x` 去重计数）：

| 方法 | 行数 | 私有属性 | 公开属性 | `self!` 调用 |
|---|---:|---:|---:|---:|
| `!eval-raku` | 285 | **19** | 63 | 11 |
| `!error-loc` | 131 | **17** | 13 | 2 |
| `!eval-line-body` | 139 | 10 | 20 | 13 |
| `render` | 103 | 3 | 16 | 10 |
| `!scan-cell` | 222 | 0 | 37 | 2 |
| `!pure-decl` | 226 | 0 | 24 | 6 |

前两行就是求值核心：`!eval-raku` 一手管着 `@.decls`、`%.state`、`@.out`、`@.cells`、
`$!index`、`$!last-error*`、`$!skip-record`、`$!prefill`。把它搬进 role，等于让 role
反向拥有整个会话状态——ADR-0060 当初就是因为这个没搬 `@!decls` / `%!state` / `@!history`。
**这不是拆法没设计好，是这个簇没有边界。**

渲染段（`render` + `!render-*` 辅助，约 350 行）更差：13 个属性里 6 个仍私有，
朝外 8 个辅助，而且被所有命令反向调用——它是"被依赖方"，搬走只会把依赖倒过来。

## 5. 唯一机械上干净的候选，以及为什么仍然不做

`!scan-cell`（222 行）+ `!pure-decl`（226 行）+ 三个 `find-*` 辅助，
**零私有属性读取**，朝外只有 `!decls-in-cell` 一个入口，互相调 6 次。
按 §3 的四条判据，它算是合格的。

不做的理由不是风险，是**收益**：它是声明解析状态机，946 行区间里绝大部分是解释
"这里为什么这么切"的注释，改它的频率极低（0.156.0 才第一次动），调用方只有两处。
拿一次新的接缝去换"文件少 450 行"，按前八刀的真实收益率算不划算——文件长度已经
不再是这个仓库的瓶颈（79 个方法、最大方法 285 行、结构由 SPEC 与测试钉住）。

## 6. 没采用的方案

- **继续拆求值核心**（`!eval-raku` / `!pure-decl` / `!scan-cell` / `!error-loc`）：
  要么公开十几个私有属性（等于把"内部状态"改成"对外契约"），要么留下反向依赖。两者都比现状差。
- **拆渲染段**：它是被依赖方，且 6 个私有属性意味着要么公开、要么继续用窄入口堆到 8 个以上。
- **按行数硬拆**（比如"超过 300 行的方法一律切开"）：行数是症状不是问题；
  `!eval-raku` 的 285 行是一个有注释分段的单一状态机，切开只会把状态变成参数传递。
- **再拆一刀就收手，然后再拆一刀**：这正是本文要终止的模式。

## 7. 结构守卫的含义（`t/84`–`t/95`）

这些测试**不是**防"文件变大"，是防"接缝退化"：

- 方法归属正反两向（在这个文件里、不在那个文件里）；
- role 零私有状态引用（`/<[$@%&]>\!/` 不许出现在 role 源码里）；
- role 自带 `use`（ADR-0063：Session 的 `use` 不泄漏进 role 编译单元）；
- 规模上下界（同时防"命令表偷偷长回 if 链"和"空壳化"）。

`t/95-split-freeze.t` 在此基础上加一条：**role 文件就是这几个**，
新增 role 文件必须同时改 SPEC §3.91 与本文，否则测试红。

1.16.0（ADR-0081）的 `Session/Debug.rakumod` 是这条规则的第一次援引：
它不是 Session 拆分（Session 一行没搬走），而是 `debug` 命令的入口；
ADR-0081 + SPEC §3.114 + `t/112` 同时落地，`t/95` 的名单随之扩到九个。

## 8. 不变量

1. `Session.rakumod` 是唯一的状态所有者；role 只通过公开面或窄入口读写状态。
2. 求值核心（`!eval-raku` / `!pure-decl` / `!scan-cell` / `!error-loc` / `!eval-line-body`）
   与渲染段留在 Session。
3. 新增 role 文件需要一条 ADR + SPEC 章节 + 一条结构守卫，三者同时落地
   （先例：ADR-0081 的 `Session/Debug.rakumod`，非拆分型入口角色）。
4. 搬迁类改动必须是 byte-identical，行为变更另开版本。
5. 接缝类回归（访问器同名、可调用属性、role 依赖、测试环境）出现一次，
   就把判据补进 `docs/DEVELOPMENT.md`，不只修当下的 bug。

## 9. 什么时候重看

- 出现 **> 400 行**的方法，且它自己构成一个子系统（不是状态机的一支）。
- 出现新的簇，同时满足 §3 的四条，并且**有独立的失败模式**（不是"会话的一部分"）。
- 或者 Session 重新长回 3,000 行以上——那说明这次冻结判断错了，按判据重来。

## 10. 0.2xx.0 修订：组合式重构（Parse / Render 拆独立模块）

- **日期**：2026-12-15
- **相关**：`docs/design-session-composition.md`（设计与实施记录）
- **测试**：`t/90` / `t/91` / `t/95` 同步更新

### 10.1 裁决修订

0.157.0 冻结的"求值核心五方法 + 渲染段留 Session"在 0.2xx.0 被**部分修订**：

| 簇 | 0.157.0 裁决 | 0.2xx.0 结果 |
|---|---|---|
| 解析层（`!pure-decl` / `!scan-cell` / `!error-loc` + split-* / find-* 等） | 留 Session | **拆**：`Rakuish::REPL::Parse`（640 行 / 16 方法，纯函数） |
| 渲染段（`render` + `!render-*` + 值渲染辅助） | 留 Session | **拆**：`Rakuish::REPL::Render`（506 行 / 23 方法，注入 `$.session`） |
| 求值核心（`!eval-raku` / `!eval-line-body`） | 留 Session | **留**（C1：EVAL 词法包约束） |
| 命令分流（命令表 / `!dispatch-command`） | 留 Session | **留**（`self!"$m"` 动态派发机制约束） |

### 10.2 为什么这次能拆（与 role 拆分的关键区别）

0.146-0.152 的 role 拆分是"逻辑搬走、状态留 Session"——role 反向读 Session 状态，
所以 ADR-0071 冻结它。0.2xx.0 换了一种拆法：**状态随逻辑一起下沉到独立模块**。

- Parse：零状态（纯输入输出），无接缝；
- Render：把自己的状态（want-display / displays / render-source）带走，
  其余（color/tty/width/index/shell/prompt）经注入的 `$.session` 读**公开访问器**，
  不碰私有状态——依赖方向是"组件 → 门面公开面"，不反转。

### 10.3 不变量的修订（§8 第 2 条）

- 旧：求值核心（五方法）与渲染段留在 Session。
- 新：求值核心（`!eval-raku` / `!eval-line-body`）留在 Session；解析层在 Parse、
  渲染层在 Render；门面保留公开 API（委托方法）与公开访问器（转发组件）。

### 10.4 实施要点（供后续步骤参考）

- Session 拆方法族（整方法搬走）**不触发** Rakudo 2026.11 的 resolver bug；
  方法体内删段才触发（`docs/rakudo-bugs-2026.11.md` Issue 1）。
- 单行方法（`{ ... }` 整行）的 span 定位需单独处理；
- `&!prompt()` 迁组件后须写 `$!session.prompt.()`（方法调用 vs Callable 调用）；
- unit class 顶层 sub 无法经 `::` 访问（Issue 2），一律做成方法。

## 11. 1.34.0 追加裁决：role 运行期按需组合（不拆 role、不改 12 个文件）

- **日期**：2026-12-16
- **动因**：M6 Tier 1 减重——Session 编译期 `does` 12 个 role 使 `-e` 启动
  被迫加载全部 role 模块。
- **裁决**：不新增/不删除 role 文件（仍为 12 个，§8 第 3 条不变）；Session 仅静态
  `does` 带属性的 Commands / Config（`$.error-mode` / `$!last-error-kind` /
  `$!last-error-loc` / `%.features`；Rakudo 不支持实例创建后补属性槽），其余 10 个
  无属性 role 改运行期组合：`FALLBACK` 查 `METHOD-ROLE` 表 → `!compose-lazy-role`
  静态字面量 `require` + `Rakuish::REPL::Session.^add_role(...)` + `^compose`。
  非 minimal 会话在 TWEAK 一次性组合全部 10 个（与旧 `does` 语义等价）；`:minimal`
  的 `-e` 只按实际调到的方法加载。
- **实现约束**：metamodel（`^add_role`/`^compose`）必须对类类型对象调用，不能对
  实例 `self.^add_role`（会让既有实例与类身份分裂，typed 参数绑定失败）。跨 role /
  命令表动态派发的私有方法改公开名（`cmd-*` / `dispatch-bang` / `resolve-type` /
  `render-trace` / `value-size` / `value-type` / `init-snapshot`），命令表分流改
  `self."$m"()`。
- **守卫**：`t/84`–`t/90` / `t/91` / `t/95` 同步为「2 静态 does + 10 懒组合 require」；
  `t/95` 的 12 role 文件清单与行数区间不变。

## 12. 1.35.0 追加裁决：M6 Tier 1 快路径 `Rakuish::Tier1`

- **日期**：2026-12-17
- **动因**：M6 验收线 Tier 1 模块数 ≤12。`-e '1+1'` 实际加载 22 个本地模块
  （CLI/Session/Parse/Render/Shell/角色等），Reku 全闭包 95。
- **裁决**：不拆 Session（冻结不变），新增 `Rakuish::Tier1`：`bin/rakuish` 在
  `require CLI` 前先试 `run-e`，只处理非交互、单行、无分号、非声明/`use` 开头的
  简单表达式，只加载 `Tier1` + `Audit` + `Startup` 3 个本地模块；编译错误（无副作用）
  与复杂输入返回 Nil 落回完整 CLI/Session，行为与错误格式原样；输出渲染 / 审计 /
  启动探针复刻旧路径规则。
- **守卫**：`t/125-tier1.t`（静态闭包 ≤12 + 行为 + 回退）；`precache.json` 的 reach
  入口改为 `lib/Rakuish/Tier1.rakumod`（Reku 3 可达 / confidence=certain）。
