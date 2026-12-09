# ADR-0087：`rak` 搜索（三层引擎 + 备用屏小窗）

- **日期**：2026-12-09
- **对象**：`main` @ 1.22.0
- **状态**：已实施（`Rakuish::Search` / `Rakuish::Search::Panel` / `rak`）
- **相关**：[ADR-0086](ADR-0086-pluggable-features.md)（功能包 `rak` 默认关）、
  [ADR-0081](ADR-0081-debug-command.md)（`debug` 命令入口的 role 形态）、
  [ADR-0083](ADR-0083-debug-tui.md)（同一个调试分屏的交互姿势）、
  [ADR-0071](ADR-0071-session-split-freeze.md)（第十一个 role 的冻结流程）
- **影响条款**：V-412

## 1. 问题

Rakuish 里找东西一直是外部命令的事：`!grep` / `!rg` / `!find`。这带来两个
具体问题：

1. **依赖不确定**：Windows 上常常没有 `grep` / `rg`，装了也不一定在 PATH；
2. **结果不可导航**：命令输出是一段文本，想跳到某一行得自己复制路径。

`App::Rak` 提供了模糊查找与文本搜索，但它不一定安装。用户想要的形态是
「和 `debug` 一样切个小窗，边输边筛」，同时**不要求**先装任何东西。

## 2. 决定

**把「搜索能力」与「搜索界面」分成两个模块，引擎三层兜底，功能包默认关闭。**

1. **三层引擎**（`Rakuish::Search::search`）：
   - `App::Rak` 模块：探测 `WHO<&rak-search>` / `WHO<&search>`，直接调用（自动）；
   - PATH 上的 `rak` 可执行文件：跑一次，按 `path:line:text` 解析
     （**1.23.1 起只在该层被显式指定时使用**，见 §7）；
   - 内置：glob 遍历 + 文本匹配 / 文件名模糊（默认层）。
   外部层返回空结果时回落内置；内置永远可用，因此 `rak` 在裸环境里也能工作。
   模块只在首次探测时 `require`，`Rakuish::Search` 自身不 `use` 可选依赖
   （`t/52` 的裸加载约束不变）。
2. **内置层只做可预期的事**：文本搜索是大小写不敏感的子串（`/.../` 或
   `r:xxx` 走动态正则），文件名搜索是子序列模糊匹配。遍历跳过
   `.git` / `.hg` / `.svn` / `.bzr` / `node_modules` / `.rakuish` / `.venv` /
   `__pycache__` / `.idea` / `.vscode` 与符号链接目录，嗅探前 512 字节的 NUL
   跳过二进制；默认上限 20,000 文件 / 1 MiB / 200 条结果。
3. **界面复用 debug 的姿势，但不依赖 Anolis**：`Rakuish::Search::Panel` 自己
   排版（标题 / 结果 / 提示 / `(rak)`），用备用屏 `\e[?1049h` 逐行重画，
   按显示宽度（CJK 占 2 列）截断。输入是**行式**的：空行重画、数字打开第 N 条、
   `q` / `:q` 退出、其余作为新查询。窗口小于 40×8 或没有真终端时退化为普通
   输出（每行 `path:line:text`），管道与测试都走这条路。
4. **命令是功能包 `rak` 的唯一入口**：默认关闭，`enable rak` /
   `--enable=rak` / 配置 `features.rak` 打开；关闭时由 `!dispatch-command`
   统一拦截（`code=2`、`op<feature>`），不落回 Raku。
5. **role 只做入口**：`Session/Search.rakumod` 解析参数与前缀、选择是否进小窗，
   搜索与渲染都在独立模块里。Session 只增加 `use` / `does` / 命令表一行。

## 3. 动态正则

Raku 没有公开的 `Regex.new`（`Cannot make a Regex object using .new`），因此
`r:xxx` / `/xxx/` 只能把源码交给 `EVAL "rx:i:s/ … /"`：

- 只转义 `/`（它会提前结束定界符），反斜杠原样保留 —— 用户写 `\s+` 是正则的一部分；
- 用 `:s`（sigspace）：搜索里的空格按一个或多个空白解释，同时避免 Rakudo
  对「模式里有空格」打编译期告警；
- 编译失败（`try` 返回 `Any`）按「无结果」处理，不把异常抛给命令层。

## 4. 为什么不让 `rak` 依赖 Anolis

`debug` 的分屏需要源码窗口、断点表、栈帧与变量面板，Anolis 的 Screen / Cell
模型值得。`rak` 只需要「一列结果 + 一行提示符」，逐行重画更小、更快，也避免
在小终端上为了布局去猜宽度。两者共享的是交互姿势（备用屏 + 行式命令），
不是实现。

## 5. 验证

- `t/119-rak-search.t`（51 条）：`fuzzy-score` 命中 / 排序、`walk-files` 跳过
  `.git` 与 `node_modules`、二进制嗅探、`find-text` 行号 / 大小写 / 正则 / limit、
  `find-files`、引擎探测三选一 / PATH 同名 `rak` 不自动采用 / 显式指定才使用、
  Panel 离屏渲染与 `read-line`、Session 非交互
  `rak` 的 op / 输出 / `f:` / `r:` 前缀 / 空查询 `code=2`、功能关闭时被拦截。
- `t/91` 命令表项数 32 → 33；`t/95` role 数 10 → 11、顺序加 `Search`；
  `t/37` / `t/51`（provides 89）/ `t/52` / `t/84` / `t/90` / `t/118` 回归不变。

## 6. 代价

- 外部引擎的输出格式不受我们控制：PATH 上的 `rak` 若不是
  `path:line:text`，只能按「整行是路径」解释。
- 内置层是同步遍历：大仓库会慢，靠文件数 / 字节数 / 结果数三个上限兜住，
  不做索引与缓存。
- 小窗是行式输入，没有按键级过滤与实时高亮；需要那种体验时装 `App::Rak`
  走模块层，界面仍是这一套。

## 7. 补记（1.23.1）：PATH 上的 `rak` 改为显式 opt-in

1.22.0 按「PATH 上存在名为 `rak` 的可执行文件」自动采用外部层。实际使用中
这在开发机上命中了同名的另一款工具：它没有文件数上限，在 `~`（Windows 用户
目录）下递归扫描 `AppData` 等大树，`rak TVB` 长时间无输出，只能 Ctrl-C。
名字相同不代表协议一致，也不代表遍历边界可控。

因此 1.23.1 起：

- 自动探测只认 `App::Rak` 模块；
- PATH 上的 `rak` 仅在 `RAKUISH_RAK_ENGINE=rak` 时使用，`builtin` /
  `App::Rak` 也可强制；
- 其余情况一律走内置层，保留 20,000 文件 / 1 MiB / 200 条上限；
- 搜索范围仍是当前工作目录，在 `~` 下搜大目录应先 `cd` 到项目里。
