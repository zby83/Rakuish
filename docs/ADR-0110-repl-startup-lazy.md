# ADR-0110：REPL 启动瘦身（Search::Native 与 Audit 改懒加载）

- 日期：2026-12-30
- 版本：Rakuish 1.56.0
- 状态：Accepted（1.56.0）
- 关联：延续 ADR-0105 / 0106（交互手感）、ADR-0107（native 搜索）、
  ADR-0108 / 0109（补全 native 化）。

## 1. 背景

1.52.0 把交互热路径基本清干净后，启动成为下一个可观测热点（源码路径
`echo exit | raku bin/rakuish` 热态 ~1450ms，已安装 store 路径 ~450-600ms）。
启动打点 `RAKUISH_STARTUP_PROFILE=1` 显示 `startup.session.flags` ≈ 543ms、
`repl.kernel` ≈ 38ms，其余阶段都在 1-10ms 以内 —— 大头是 Session 编译期
`use` 的依赖图加载，而不是 `Session.new` 构造（构造热态仅 59ms）。

进一步拆解发现两处**本不该在启动期加载**的依赖：

1. 1.54/1.55 为补全加速给 `Shell` / `Complete` 加了编译期
   `use Rakuish::Search::Native`，它链 `NativeCall`（动态库绑定 ~120ms 增量），
   让 1.55.0 的 Shell 加载从 594ms 涨到 687ms。而这两个模块里 native 都只在
   单一调用点出现（`Shell.!completion-entries` 的 `list-dir`、
   `Complete.fuzzy-words` 的 `fuzzy-words`）。
2. `Session` 编译期 `use Rakuish::Audit`，只为 `has $.audit is rw =
   Rakuish::Audit.new` 属性默认值（构造期求值，即每次 new Session 都会触发）
   与 `rebase-cwd` 里一次 `Audit::fingerprint`。

## 2. 决策

- `Shell.rakumod` / `Complete.rakumod`：删掉编译期 `use Rakuish::Search::Native`，
  在调用点改为 `require Rakuish::Search::Native;` + `::('Rakuish::Search::Native::list-dir')`
  （或 `::('...fuzzy-words')`）同块动态查（同 `Session.!compose-lazy-role`
  模式；注意 require 后不能写全限定名，会解析成包内桩）。
- `Session.rakumod`：删掉编译期 `use Rakuish::Audit`；`has $.audit is rw =
  Rakuish::Audit.new` 改为 `has $!audit` + `method audit is rw`（首次读时
  require + `::('Rakuish::Audit').new`，写入仍由 `is rw` 左值落回 `$!audit`，
  Kernel 注入共享实例的 `$sess.audit = $obj` 不受影响）；`rebase-cwd` 里
  `Audit::fingerprint` 改为 try 内 require + `::()`。
- `Rakuish::Result` 保持编译期 `use`：Session 里有 80+ 处 `Result.new(...)` /
  `--> Result` 引用，删 `use` 会整体编译失败（实测 `Cannot unbox a type object
  (Nil) to a str`），不值得为 ~30ms 动它。

## 3. 不做

- 不动 `Session` 里 `Shell` / `Render` / `Parse` / `Data::Table` / `DSL` /
  `Command` / `Sys` / `Continuation` 等结构性必须的顶层 `use`（构造期或守卫内
  使用，等值懒加载收益小、风险大）。
- 不碰 `bin/rakuish` 的动态 `FileSystem` 仓库扫描（~340ms）——见 ADR-0068 §7.1
  复测：根因是 Rakudo `FileSystem.id` 全文哈希，Rakuish 侧无安全杠杆，接受。

## 4. 验收

- 实测（Windows 源码路径，`echo exit | raku bin/rakuish`）：
  `startup.session.flags` 543ms → **367ms**；整机 ~1450ms → **~1050ms**
  （-350~400ms）。
- 功能验证：`Shell.path-completions` 仍走 native（37 候选）、
  `fuzzy-words` native 与纯 Raku 降级结果一致；`Session.audit` 懒构造 /
  同一实例缓存 / Kernel 注入 `$sess.audit = $obj` 正常；`rebase-cwd` 快照
  指纹路径正常生成 `session-<hash>.json`。
- 回归：`t/10`、`t/40`、`t/42`、`t/51`、`t/52`、`t/58`、`t/67`、`t/92`、
  `t/119`、`t/135`-`t/138`、`t/141`、`t/146`、`t/147`、`t/148` 共 19 个文件全绿。
