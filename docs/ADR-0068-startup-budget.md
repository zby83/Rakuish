# ADR-0068 启动账本与「不拆脚本通路」的决定（V-359）

- 状态：已实施（文档 + 决定；无行为变化）
- 版本：0.154.0
- 条款：`SPEC.md` §3.88
- 相关：[ADR-0055](ADR-0055-path-executable-cache.md)（PATH 表落盘，去掉启动预热）、
  0.106.1 的按模式惰性 `require`（`lib/Rakuish/CLI.rakumod:3-11`、`:28-31`）

## 1. 背景

`rakuish -e '1 + 1'` 在本机要 **630 ms**，跑一个脚本 **601–608 ms**，而裸
`raku -e 1` 只要 137–147 ms。用户问过两件事：

1. 「我记得好像之前做过冷启动的惰性加载了」——**做过**，但做的是「按模式延迟 require
   前端模块」（`lib/Rakuish/CLI.rakumod:28-31`），不是「把 Session 本身拆薄」；
2. 「脚本模式是不是可以按需加载」——这条要拿数字回答，不能凭印象。

于是先把 601 ms 拆开量，再决定要不要动。

## 2. 测量方法与数据

Windows，precomp 预热，3 次取最快。基线 `raku -e 1` = 137–147 ms。

| 命令 | 用时 | 相对基线 |
|---|---|---|
| `raku -e 1` | 137–147 ms | — |
| `raku -Ilib -e 1` | 147 ms | +0 |
| `raku -Ilib -e 'use ZzTiny'`（3 行模块） | **333 ms** | +186 ms |
| `-Itmp/lib1`（仓库里 1 个模块） | 208 ms | +61 ms |
| `-Itmp/lib50`（50 个空模块） | 287 ms | +144 ms |
| `use Rakuish::Result` | 312–371 ms | +175 |
| `use Rakuish::REPL::Session` | 420 ms | +283 |
| `use Rakuish::CLI`（13 个 eager use，含 Session） | **444 ms** | +307 |
| `rakuish --version`（不 require CLI） | 220 ms | +73 |
| `rakuish -e '1 + 1'` | **630 ms** | +493 |
| `rakuish 脚本.rako` | 601–608 ms | +464 |

进程内插桩（`tmp/probe-startup.raku`，wall 630 ms）：

```
require Rakuish::CLI   305 ms
require Session        +3 ms   （已被 CLI 带进来）
其余七个模块           +19 ms
Session.new            17 ms
剩下的 ~286 ms          Rakudo 启动 + 编译 bin/rakuish + 收尾
```

## 3. 归因：哪些是固定成本

1. **Rakudo 进程启动** ≈ 147 ms，不可省；
2. **仓库索引扫描** ≈ 186 ms：只要 `-Ilib` 下用到**任何一个**模块，Rakudo 就要扫
   整个 `lib/.precomp`。规模相关：1 个模块 +61 ms、50 个 +144 ms、本仓 55 个
   `.rakumod` 约 +186 ms。这是**源码检出的本地开发成本**（`lib/.precomp` 在
   `.gitignore:3`，不随仓库分发）。对照 site 仓库（`raku -e 'use Test'` 181 ms、
   `use JSON::Fast` 179 ms，基线 138 ms）：**装机态加载一个模块只 +40 ms 左右**。
   也就是说用户 `zef install` 之后跑脚本约 **450 ms**，不是 601 ms。
3. **编译 `bin/rakuish`** ≈ 73 ms（`rakuish --version` 220 − 147）；
4. **Session 模块加载** ≈ 108 ms（444 − 312）。

1–3 合计约 **406 ms**，占脚本模式 601 ms 的 **68%**，与「惰性加载」无关。

另外：**预编译必须保留**。`RAKUDO_NO_PRECOMPILATION=1` 时 `use Rakuish::Result`
要 **2,189 ms**、`use Rakuish::CLI` 超过 9 秒——任何「去掉预编译换更快启动」的想法
都是反的。

## 4. 已做的惰性加载（回答「之前是不是做过」）

`bin/rakuish` 只 `require` `Rakuish::CLI` 并调 `run()`（`lib/Rakuish/CLI.rakumod:3-11`，
0.106.1）；`CLI.rakumod:28-31` 写明「补全、分页、引擎客户端全部装进来时
`rakuish --version` 也要 1.2 s…现在只有交互式 REPL 才 require 前端模块」。
分支内 `require ::("Rakuish")::REPL::Session` 分别在 REPL（`:329-331`）、脚本
（`:381-383`）、交互前端（`:416-421`）。

所以「按模式延迟」这一层已经吃到上限；再往下只有拆模块依赖图这一条路。

## 5. 两个备选方案与否决理由

### A. 把 CLI 的 13 个 eager `use` 改成按模式 require

理论上限 **24 ms**（`use CLI` 444 − `use Session` 420）。脚本路径本来就需要
Session / Chrome / Term / Factory / Kernel / Audit / Result / Console，真正能跳过的
只有 Shell / Keymap / Eval / Proxy / Pager 五个，合计 10–19 ms。

**否决**：用 13 处 `::("Rakuish")::X` 条件 require + `Renderer`/`Audit` 的
`JSON::Fast` 惰性化，换 2% 启动时间。而且 `Renderer` 的 text 模式也会调
`json-text` 选格式，惰性化点必须放到第一次真正序列化处——收益太小、风险不对等。

### B. 给脚本路径一条不经过完整 Session 的求值通路

新模块（只依赖 Kernel / Factory / Result / Term / Data::Table），能省 Session 的
**108 ms**，脚本启动 601 → 约 493 ms（−18%）。REPL 一分不省。

**否决（产品理由，不是技术理由）**：脚本模式存在的意义就是「脚本跑在同一条
Session 上」——`who`、`store`、快照、`audit`、历史、hook、`set -o` 都来自它。
绕开 Session 等于把脚本降级成裸 Raku，Rakuish 的存在理由随之消失。要保证
`sys` / `repl` / `registry` 注入、start hooks、audit、`$*PROGRAM`、`&MAIN`、
`kind<script>` 一次性语义、DSL 可见性都不变，也要付出等量复杂度。

## 6. 决定

1. **不动 Session 的模块边界**，脚本与 REPL 共用一条会话；
2. **不做方案 A**（13 处条件 require）；
3. 启动开销按 §2 的账本接受：本机 601 ms 里 68% 是 Rakudo 固定成本，装机态约 450 ms；
4. 真要再快，方向是「减少 Session 的**传递依赖**」而不是「绕开 Session」——
   例如把某个重依赖（DuckDB / 前端）改成首次使用时 require。这条留作将来的候选，
   需要单独测量，不在本版做。

## 7. 什么情况下该重新看这件事

- 用户抱怨冷了：先量**装机态**（`zef install` 后）而不是检出目录；
- Session 的传递依赖图发生变化（新增重型模块）时，重新量 §2 的 108 ms 那一段；
- Rakudo 改进 `-Ilib` 仓库索引（把 186 ms 降下来）时，本账本的前三项都要重测。

### 7.1 1.56.0 复测：`-Ilib` 仓库索引的根因与「不值得改」的结论

1.56.0 启动瘦身（ADR-0110）后复测源码路径 `echo exit | raku bin/rakuish`
热态 ~1050 ms，其中「仓库索引」一项实测 **~340 ms**（ADR 原文记 186 ms，
本机 2026-12 .precomp 有 411 文件时涨到 ~340 ms）。拆解与尝试：

- **根因**：`CompUnit::Repository::FileSystem.id`（rakudo `src/core.c/CompUnit/Repository/FileSystem.pm6`）
  会把 prefix 下**所有文件**逐个 `slurp` + `nqp::sha1` 串联
  （`$!id = nqp::sha1($!id ~ nqp::sha1($file.slurp(:enc<latin1>)))`，见
  [RT#129776](https://rt-archive.perl.org/perl6/Ticket/Display.html?id=129776#1)
  与 [rakudo@5ec81ca](https://github.com/rakudo/rakudo/commit/5ec81cad3543e8ba221ef706abf6b2721e6a4e57)）。
  本仓 `lib` 下 114 个 `.rakumod`（1.9 MB）+ `lib/.precomp` 的 ~400 个文件 →
  `.id` 一次 **~300 ms**（同进程实测 `lib` 336–351 ms、去掉 `.precomp` 的
  `lib/Rakuish` 164–226 ms），且 `.precomp` 里的 `.repo-id`/`.lock` 每次运行
  都重写 → id 每次运行都不同（`lib/Rakuish` 无 `.precomp` 时 id 跨进程稳定）。
- **试过但不可行**：
  1. `CompUnit::Repository::FileSystem.new(:extensions<rakumod>)` 限定扩展名：无效果（仍 197–216 ms）；
  2. 给 `new()` 传 `:precomp-store` 指向外部：被忽略（`precomp-store` 仍 `lib/.precomp`）；
  3. junction/symlink 建「不含 .precomp 的影子仓库」：加载报
     `Type check failed in binding to parameter '$address'`；
  4. **预填 `$!id` 属性缓存**（`RAKUISH_REPO_ID_CACHE`）：`require Rakuish::Entry`
     从 351–403 ms 降到 169–201 ms（省 ~150–200 ms），但指纹校验（遍历 114 个
     `.rakumod` 的 size/mtime）花 ~95 ms，且 `bin/rakuish` 变大后每次启动编译
     成本 +~90 ms → 墙钟 A/B `--version` 628–730 vs 658–842 ms，净收益落在噪声内。
   **不采用**（且预填核心类私有属性属脆弱 monkey-patch，收益不对等）。
- **结论**：这是 Rakudo FileSystem 仓库的固有成本，Rakuish 侧没有安全杠杆；
  源码检出路径 ~340 ms 接受（装机态 store 路径不受影响，~300–450 ms）。
  若将来 Rakudo 把 `id` 改为增量/缓存（或允许禁用），再重测 §2。

### 7.2 1.57.0 评估：dev Installation 仓库（lib/.rakuish-site）原型

结论：**方向可行，但被 `$?FILE` 路径推导卡住，暂不落地**。

- **原型**：把 `lib` 的 114 个 `.rakumod` 按 Rakuish 一个 dist 写成 Installation
  仓库（`lib/.rakuish-site`：`dist/<dist-id>` JSON + `short/<sha1(module)>/<dist-id>`
  + `sources/<file-id>` + 保留 `precomp/`），`bin/rakuish` 用 manifest 的
  （114 文件 + 目录 size/mtime + META6 sha1）做 7ms 快速校验，命中就直接注册
  `CompUnit::Repository::Installation` 仓库；不符就调
  `tools/rakuish-devsite.raku` 重建（保留 precomp，只重编改动模块）。
- **实测**（源码路径热态）：
  - `--version`：FileSystem 751–872 ms → Installation **513–560 ms**（-300 ms）
  - `echo exit | raku bin/rakuish`：FileSystem 1216–1478 ms → Installation **758–866 ms**（-400~500 ms）
  - 首次构建 site ~1.5 s（一次性）；改 1 个模块后首启 ~2.0–2.4 s（重建 + 重编该模块）
  - 1.57.0 已按本节「下一步」① 落地：`Rakuish::Roots` 收敛 `$?FILE` 推导，
    dev Installation site 随 1.57.0 启用（见 ADR-0111）
- **卡住点**：Installation 仓库加载模块时 `$?FILE` = `<site>/sources/<file-id>`
  （不是 `lib/Rakuish/...`），而库里有 10 处 `$?FILE.IO.parent.parent(.parent)`
  推导路径（`Search::Native::Bindings` / `PathNative::Bindings` 的 native 库路径、
  `Entry/CLI` 的 `project-root`、`Script::lib-dir`、`Shell` 的 META6 路径、
  `Py` / `Doc` / `Backend` / `GrammarDebug`）：在 devsite 下全部错位 →
  - `Search::Native` 的 native 库找不到 → **native 加速静默降级**（搜索/补全变慢）；
  - `Script::lib-dir` 指向 `.rakuish-site` → 脚本模式子进程找不到
    `Rakuish::DSL::Script`（t/07、t/105 各挂 4/19 条）。
- **下一步（将来要做的话）**：
  1. 把 `$?FILE` 路径推导收敛到一个 helper（例如 `Rakuish::Roots::lib-dir($?FILE)`
     / `:project-root($?FILE)`，能识别 `<site>/sources/<id>` 布局并映射回真实根）；
  2. 或直接把 devsite 的 `sources/<file-id>` 做成指向真实 `lib/Rakuish/...`
     的相对路径（原型试过：`$loader` = `site/sources/../../../lib/Rakuish/...`，
     但 precomp 依赖的 `short-name` 解析报
     `Missing or wrong version of dependency`，需要先解决 precomp 依赖路径）。
  3. 两条路都要先让 10 处 `$?FILE` 推导在 Installation 布局下可用，
     再谈 `bin/rakuish` 接 devsite；否则宁可接受现有 ~340 ms。

## 8. 不变量

- `rakuish --version` 不 require Session / 前端模块（`t/07-entrypoints.t` 钉 `--version`，`t/52-load-all-modules.t` 钉每个模块可 require）；
- 预编译保持开启，不引入 `RAKUDO_NO_PRECOMPILATION` 一类的运行前提；
- 脚本模式与 REPL 共用 `Rakuish::REPL::Session`，`kind<script>` 与 `kind<repl>` 只在
  会话配置上分叉。
