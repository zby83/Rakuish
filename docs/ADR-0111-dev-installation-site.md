# ADR-0111：dev Installation site + 布局感知的 `$?FILE` 路径（Rakuish::Roots）

- 日期：2026-12-30
- 版本：Rakuish 1.57.0
- 状态：Accepted（1.57.0）
- 关联：接 ADR-0068 §7.1/§7.2（`-Ilib` 仓库索引 ~300ms 的根因与评估）、
  ADR-0110（启动瘦身）。

## 1. 背景

源码检出路径的 REPL 启动里有一笔 ~300ms 的固定成本：
`CompUnit::Repository::FileSystem.id` 每次进程都把 prefix 下**所有文件**逐个
`slurp` + `sha1`（RT#129776），本仓 114 个 `.rakumod` 1.9MB 要 ~300ms。
Rakudo 没有开关（`:extensions`、`:precomp-store` 被忽略；junction 报错；
预填 `$!id` 缓存被指纹+脚本编译成本抵消——见 ADR-0068 §7.1）。

唯一不受这个成本影响的是 **`CompUnit::Repository::Installation`** 仓库：
`id` 由 dist 元数据算、`candidates` 只读 `short/` 查找表（~17ms）。
ADR-0068 §7.2 做过原型：`--version` 省 ~300ms、REPL 省 ~400–500ms，但被
`$?FILE` 路径推导卡住（库里 10 处 `$?FILE.IO.parent.parent…` 在 Installation
布局下错位：native 库路径静默降级、`Script::lib-dir` 把脚本模式搞坏）。

## 2. 决策

### 2.1 `Rakuish::Roots`：布局感知的「我在哪」

- 新增 `lib/Rakuish/Roots.rakumod`（`lib-dir($file, :$fallback-depth)` /
  `project-root($file, :$fallback-depth)`）：**不数层数**，沿父目录往上找锚点——
  - 遇到 `.rakuish-site`（dev Installation site）→ lib = 它的父目录；
  - 遇到 `lib`（且含 `Rakuish/`）→ lib = 它本身；
  - 找不到（如 `~/.raku` 的 Installation 仓库）→ 退回 `$file` 上数 `$fallback-depth`，
    保持原有行为。
- 10 处 `$?FILE.IO.parent…` 全部改为调用 `Rakuish::Roots`（`Entry` / `CLI` /
  `Script` / `Backend`×2 / `Doc` / `Py` / `Shell` / `GrammarDebug` /
  `Search::Native::Bindings` / `PathNative::Bindings`——后两个在 `constant`
  里调用，编译期求值，已验证可用）。
- 顺带修正：`zef install` / raku-pm 装机态这些推导本来就依赖 fallback，
  现在变成真正按布局定位。

### 2.2 dev Installation site（`lib/.rakuish-site`）

- `tools/rakuish-devsite.raku`：把 `lib` 的 `.rakumod` 按 Rakuish 一个 dist
  写成 Installation 仓库布局（`dist/<dist-id>` JSON + `short/<sha1(module)>/<dist-id>`
  + `sources/<file-id>`；**保留 `precomp/`**，重建只清 dist/short/sources，
  源码改动后只有 checksum 变了的模块会被 Rakudo 重编）。同时写 `manifest.txt`：
  所有 `.rakumod` 与目录的 size/mtime + `META6.json` 的 sha1。
- `bin/rakuish`（源码路径）：`manifest` 校验（`nqp::stat` 比对，~7ms）通过 → 直接
  注册 `CompUnit::Repository::Installation.new(:prefix(<lib>/.rakuish-site))`；
  不符/不存在 → 调 `tools/rakuish-devsite.raku` 重建后重新校验；仍不行则回落
  `FileSystem` 仓库。`RAKUISH_DEV_SITE=0` 强制走 FileSystem（对照/调试）。
- `.gitignore` 加 `lib/.rakuish-site/`。

## 3. 不做

- 不改装机态 store 的 launcher（仍走 `RAKULIB=inst#`，本来就快）；
- 不把构建逻辑内联进 `bin/rakuish`（脚本每次启动都要编译，重建走独立进程的 tool）；
- 不动 `CompUnit::Repository::FileSystem` 内部属性（前面的预填 id 方案已否决）。

## 4. 验收

- 实测（源码路径热态，本机 Windows）：
  | 命令 | FileSystem | dev Installation | 省 |
  |---|---|---|---|
  | `--version` | 632–640 ms | **367–394 ms** | ~250 ms |
  | `echo exit \| raku bin/rakuish` | 1207–1357 ms | **708–832 ms** | ~500 ms |
  首次构建 site ~1.5–2.0s（一次性）；改一个模块后首启 ~2.0s（重建 + 只重编该模块）。
- 功能：脚本模式（`rakuish run x.raku` / `rakuish x.raku`）正常；`-e` 正常；
  native 加速在 devsite 下仍生效（`Search::Native::Bindings::walk-files` 走 C）；
  `Script::lib-dir` 返回真实 `lib`。
- 回归：全量 **149 个测试文件全绿**；WSL 真 PTY `t/59-feel-pty.t` 7/7 全绿。
