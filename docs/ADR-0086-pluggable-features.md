# ADR-0086：可插拔功能层（注册表 + 三入口 + 懒加载）

- **日期**：2026-12-09
- **对象**：`main` @ 1.21.0
- **状态**：已实施（`Rakuish::Feature` + `features` / `enable` / `disable`）
- **相关**：[ADR-0015](ADR-0015-command-table-and-cell-record.md)（命令名单一数据源）、
  [ADR-0060](ADR-0060-session-split.md)（会话命令拆 role）、
  [ADR-0067](ADR-0067-session-command-table.md)（`SESSION-COMMANDS` 数据分派）、
  [ADR-0082](ADR-0082-grammar-debug.md)（grammar 调试的三个命令与可选依赖）
- **影响条款**：V-411

## 1. 问题

模块与命令持续增长：核心命令之外，chart（`Text::Plot` / `Duckula`）、
debug TUI（`Anolis`）、grammar 调试（三个 `Grammar::*`）、同步（`DB::SQLite`）、
以及即将接入的 `App::Rak`，每一个都带较重或不可控的依赖。当前它们的模块都在
会话内按需 `require`，但**命令与入口已经固定编进表里**，无法表达「这套功能我
不要，别为它做任何准备」。需要三件事同时成立：

1. 启动只加载核心，重功能默认不碰；
2. 用户能在配置、环境变量、命令行、REPL 四处开关；
3. 关闭时必须明确告知，而不是把 `gprof` 当 Raku 代码求值。

## 2. 决定

**把功能做成注册表里的数据，而不是散落的 if。** 一个功能包 = 名字 +
命令清单 + 可选模块 + 可选依赖 + 默认值 + 摘要；状态只有一个合并函数，
四个入口都写到同一份状态上。命令始终留在命令表里，由表项的可选 `feature`
字段在派发时拦截。

1. **注册表是纯数据**：`Rakuish::Feature::FEATURES` 只声明元数据，模块加载
   注册表本身不 `require` 任何可选依赖（`t/52` 的裸加载约束不变）。
2. **默认策略：增强默认开、重功能默认关。**
   - 开：`chart` / `debug-tui` / `grammar-debug`（缺依赖时已有各自的降级或报错路径）；
   - 关：`sync` / `rak`（要建库、要装外部模块，且不是每次会话都用得到）。
3. **优先级只有一条链**：内置 default < 配置 `features` 段 < 环境变量
   `RAKUISH_FEATURES`。CLI 的 `--enable=` / `--disable=` 折叠成环境变量后
   再走同一条链，因此命令行最高；不为 CLI 另写一套合并逻辑。
4. **REPL 是唯一会改写配置的入口**：`enable` 先 `require` 模块（失败则回滚、
   不写状态），成功后才写 `~/.rakuish-config.json`；`disable` 只改状态与配置，
   **不卸载**已加载模块（Rakudo 没有可靠的卸载语义）。
5. **关闭即拒绝**：会话命令表项带 `feature` 时，功能关闭返回
   `Result(:!ok, :code(2), :op<feature>)`，`err` 形如
   `功能 grammar-debug 未启用: gprof（用 enable grammar-debug 打开）`；
   Shell 侧用同样的 `SHELL-FEATURES` 表。**不落回 Raku / 不静默**。
6. **本地插件不并入**：`config set plugins on` 仍是 `PluginManager` 的语义
   （加载即执行本地代码，无沙箱），与功能包不是一类东西。

## 3. 注册表（1.21.0 的快照）

| 名字 | 命令 | 模块 | 可选依赖 | 默认 |
|---|---|---|---|---|
| `chart` | `chart` | — | `Text::Plot` / `Duckula` | on |
| `debug-tui` | — | `Rakuish::Debug::Frontend::Tui` | `Anolis` | on |
| `grammar-debug` | `gprof` / `gdebug` / `rxdebug` | — | `Grammar::Profiler::Simple` / `Grammar::Debugger` / `Grammar::Tracer` | on |
| `sync` | `sync` | — | `DB::SQLite` | off |
| `rak` | `rak` | — | `App::Rak` | off |

`commands` 里有名字但 `module` 为空，表示「命令自身在首次执行时懒加载」；
`module` 非空表示 `enable` 时就要把模块拉起来（debug TUI 属于这种）。
依赖清单只用于展示与将来的预检，不在注册表加载时探测。

## 4. 入口

```text
~/.rakuish-config.json   { "features": { "sync": true, "chart": false } }
RAKUISH_FEATURES         "sync,-chart"          （+name 开 / -name 关）
rakuish --enable=sync,rak --disable=chart
rakuish --features                              只打印状态后退出
features / enable NAME[,NAME...] / disable NAME[,NAME...]   （REPL）
```

配置值接受布尔与字符串 `on` / `off`（手改 JSON 时两种写法都常见）。

## 5. 验证

- `t/118-features.t`（43 条）：注册表与默认值；优先级（配置字符串 `off`、
  环境变量覆盖、`+sync` 反向覆盖）；CLI flag 解析与折叠；`feature-report`；
  会话内关闭后 `gprof` 被拦截（`code=2`、`err` 含「未启用」）；`features`
  输出；`enable` 写回配置；`disable chart` 后 `chart` 被拦截；未知功能与
  裸 `enable` 的用法错误；`RAKUISH_FEATURES=-chart` 生效。
- `t/91` 命令表项数 29 → 32，新增 `features` / `enable` / `disable`；
  `t/37` / `t/52` / `t/84` / `t/90` / `t/95` 回归不变。

## 6. 代价

- 功能关闭时的报错路径多了一条：所有带 `feature` 的表项都必须能被同一处
  拦截，不能各自判断。
- `enable` 会写配置文件；测试与新入口必须用 `RAKUISH_CONFIG` 指向临时文件，
  否则会污染真实配置。
- 注册表只是元数据：新增功能仍要在命令表 / Shell 表里登记命令，注册表不
  自动生成命令。
