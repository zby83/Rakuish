# Rakuish Manual

适用版本：**1.58.1**（API v3）

本文是使用手册；按场景查具体写法见 [`COOKBOOK.md`](COOKBOOK.md)（每个配方都是
「场景 → 代码 → 关键点 / 坑」），规格真值见 [`SPEC.md`](../SPEC.md)，架构与接手说明见
[`HANDOFF.md`](../HANDOFF.md)，完整开发文档（架构、原理、选型理由、坑、逐功能实现与开发规范）见
[`DEVELOPMENT.md`](DEVELOPMENT.md)。Rakuish 不是 bash 兼容层：**命令是 Raku，
外部命令只接 argv，Shell 薄层只负责日常文件操作的观感**。

0.83 起交互式 REPL 是**两个进程**（前端 + 求值引擎），0.84 起带会话快照，
0.85 起求值中可按 Ctrl-C 中断，0.90 起 `!` 在终端里边跑边出、并支持
`~/.rakuish/rc.raku` / 可编程 prompt / `set -o`。手册里凡涉及「崩溃 / 重启 /
恢复 / 中断 / 启动」的条款都以当前实现为准。见 §3「进程架构」。

---

## 目录

1. [安装与依赖](#1-安装与依赖)
2. [入口模式](#2-入口模式)
3. [REPL 基本模型](#3-repl-基本模型)
4. [Shell 薄层命令](#4-shell-薄层命令)
5. [Raku 表达式与外部命令](#5-raku-表达式与外部命令)
6. [脚本与 DSL](#6-脚本与-dsl)
7. [结构化数据](#7-结构化数据)
8. [数据引擎：DuckDB / SQLite](#8-数据引擎duckdb--sqlite)
9. [文件与进程 API](#9-文件与进程-api)
10. [配置、alias、hook](#10-配置aliashook)
11. [审计、展示包与运行限制](#11-审计展示包与运行限制)
12. [错误、限制与安全边界](#12-错误限制与安全边界)
13. [故障排查](#13-故障排查)
14. [API 速查](#14-api-速查)
15. [DSL API 完整参考](#15-dsl-api-完整参考)

---

## 1. 安装与依赖

```bash
zef install .
rakuish --version
```

要求：

- Rakudo / MoarVM（实测 2026.09 系列）
- `zef`
- 核心依赖：`JSON::Fast`、`Terminal::LineEditor`、`Terminal::API`、`Arrow::IPC`（硬依赖，`zef install .` 自动安装）
- 可选：`DB::DuckDB:ver<1.2.2+>`（分析引擎，依赖 `Alien::Libduckdb:ver<1.2.1+>`）、`DB::SQLite`（事务型小库）

无 TTY 的构建机 / 容器：`Terminal::API` 的上游测试会失败并中断 `zef install .`，
先按 `CI.md` §2.1 用 `--force-test --force-install` 装依赖，再装本包。

源码运行：

```bash
raku -Ilib bin/rakuish
```

Windows 上若 `rakuish.exe` / precomp 文件被残留 `raku` 进程占用，先结束残留进程再安装。

---

## 2. 入口模式

| 命令 | 行为 |
|---|---|
| `rakuish` | 交互 REPL；TTY 有提示符，管道下逐行求值 |
| `rakuish -e '1 + 1'` | 求值一段 Raku，打印结果后退出 |
| `rakuish run script.raku a b` | **run 模式**：独立 `raku` 子进程执行脚本；参数进 `@*ARGS` |
| `rakuish -r script.raku a b` | 同上（`-r` 是 `run` 的别名） |
| `rakuish script.raku a b` | 等价简写（裸脚本也走 run 模式） |
| `rakuish --help` | 启动参数帮助 |
| `rakuish --version` | 版本 |
| `rakuish mcp` | **MCP stdio 服务器**（1.30.0；1.49.0 工具面收敛 + 看门狗）：本地 MCP（Model Context Protocol）接入口，供本机 MCP 客户端（Claude Desktop / 其它 Agent）以 JSON-RPC 2.0 驱动 Rakuish 会话；与 REPL / `-e` 同一信任域（全权限，无沙箱），审计 origin 记 `x-mcp`。工具面为 `eval` + `session(what=info\|history\|inspect\|capabilities)`（ADR-0104）；`rakuish mcp --timeout=SECS` 设置执行段看门狗（默认 120s，0 = 关） |
| `rakuish-notebook` | notebook 前端的协议入口（一行一 JSON，0.109） |

notebook 协议（0.109 / ADR-0037）：`rakuish-notebook` 不接 ZMQ，只做「一行一条
JSON」的请求/响应，传输层由外部桥负责。手动试：

```
echo '{"op":"execute","code":"1+1"}' | rakuish-notebook
# {"display":{"content":"2",...},"ok":true,"execution_count":1,...}
```

支持的 op：`kernel_info` / `execute` / `complete` / `is_complete` / `inspect` /
`shutdown`；启动先输出一帧 `{"event":"ready",...}`。`execute` 回两份内容：
`out`/`err`（用户看到的标准流）与 `display`（MIME 分档，零 ANSI、不带 `Out[n]`
标签）。`display.formats` 列出可用的抽象格式，`display.mime` 是直接的
MIME 表（`text/plain` / `text/markdown` / `text/html` / `application/json`）——
前端按自己会渲染的类型挑一个即可。`! --tty`、后台作业、`input()` 在 notebook
里不可用（没有终端），错误会如实返回。

**主动推送**（0.113 / V-305）：协议不再严格一问一答。帧靠字段区分 —— 带 `op`
的是**响应**，带 `event` 的是**推送**：

| 帧 | 时机 | 字段 |
|---|---|---|
| `busy` | 每格 `execute` 开始 | `op` `id?` |
| `idle` | 该格响应**之后** | `op` `id?` `ms`（耗时毫秒） |
| `engine` | 引擎死亡 / 自动重启 / 快照恢复 | `kind`(dead/restart/interrupted/restart-failed) `ok` `reason` `restarts` `index` `restored` `rc` |

请求带 `id` 就原样回显到响应与推送帧，前端按 id 认领；不带 id 的旧客户端
也还能用，只是要多跳过几行。`engine: dead` 是**空闲期**死亡：引擎死在没人
跑格子的时候，主循环还阻塞在读输入上，靠一条 250ms 的看门狗线程发现并推送
——否则用户要到下一次执行才知道（那时它已经自动重启，看起来像「刚跑就失败」）。

### Jupyter kernel（0.111 / V-302）

`tools/jupyter/` 是一个 **ipykernel wrapper**：继承 `ipykernel.kernelbase.Kernel`，
ZMQ 五通道、HMAC 签名与 heartbeat 全由基类负责；wrapper 只把 Jupyter 的消息
翻译成 `rakuish-notebook` 的一行一 JSON，再把 `display.mime` 原样交给 Jupyter。

```bash
python -m pip install ipykernel jupyter_client
python tools/jupyter/install_kernel.py
python tools/jupyter/smoke.py     # BlockingKernelClient 端到端自检
jupyter lab
```

安装脚本把 wrapper 包和 `kernel.json` 放到 Jupyter 用户目录，因此不用改全局
PYTHONPATH。源码树开发时可用
`install_kernel.py --bridge "raku -Ilib bin/rakuish-notebook"` 指向未安装的桥。

| 事项 | 实现 |
|---|---|
| MIME | 直接转发 `display.mime` 四档；`application/json` 从字符串解成对象 |
| 格号 | 用桥返回的 `execution_count`，失败格不占号；不让 ipykernel 自己递增 |
| 通道 | execute/complete/inspect/is_complete 走 shell；shutdown 走 control |
| 输出 | stdout/stderr → iopub `stream`；值 → `execute_result` |
| 能力 | 清空 `supported_features`（不虚报 debugger / subshells） |
| 推送 | `busy`/`idle` 只记录不转播（ipykernel 自己发 status）；`engine: dead` 转成 iopub stderr 一行 |

边界：没有流式输出（cell 结束才一次性回 `out`），`input()` 与 `! --tty` 不可用；
中断等于杀引擎重启、**会丢会话状态**，所以 kernelspec 用
`interrupt_mode: "message"`。没有自带前端——JupyterLab / Notebook 由用户安装。

**启动参数必须在 shell 里传给 `rakuish`**；REPL 内敲 `--help` 是 Raku 的 `--`
运算符，不是启动参数。

启动成本（0.106.1）：`bin/rakuish` 是极薄启动器，入口逻辑在 `Rakuish::CLI`
模块里走预编译缓存；`--version` 直读 `META6.json`，`-e` / 脚本只加载求值
必需模块。实测 `-e '1+1'` 约 1.35s → 0.69s，`--version` 约 1.2s → 0.3s；
冷启动剩下的主要是 Rakudo 自身与 Session 加载。

`use` 的行为和脚本一致（0.106.2）：`use Foo::Bar` 之后，**后续格**可以直接写
`Foo::Bar.new`；`use` 不写分号、后面跟行内注释都行。混着别的语句的格
（`use X; say 1`）不算纯声明格，但其中的顶层 `use` 仍会被记住 —— 只有 `use`
享受这个待遇，其它语句依旧不重放。

进程模型（0.83 / ADR-0021）：只有**交互式** REPL 把求值放进引擎子进程；
`-e`、脚本、管道都在当前进程里求值 —— 它们没有「会话要继续」这回事，
崩了就崩了，多一层进程只是多一处出错点。详见 §3「进程架构」。

> 0.81.0 / ADR-0019：`--agent` 不再是启动参数，`rakuish-agent` 入口已删除。

脚本模式：

- 预加载 `Rakuish::DSL`、`sys`、`repl`、`registry`
- 不打印 `Out[n]`；输出直接写 stdout（脚本里 `exit` 也不会丢已经打印的内容）
- 有 `sub MAIN` 时做**完整命令行分派**（0.118）：位置 / 命名参数、类型强转、
  `multi MAIN` 候选、`--help`、`sub USAGE`、退出码都与 `raku 文件 参数` 一致；
  顶层语句仍先执行，MAIN 也能看到脚本顶层的 `my` 变量。没给参数时若 MAIN
  需要参数，会打用法并 `exit 2`
- 相对路径跟随调用者 cwd
- **不支持 `=finish` / `$=finish`**：源码在 `do { }` 里编译，数据段没有编译单元
  可挂；需要就用 `raku 文件` 或普通文件 IO
- root 默认是文件系统根（Windows 为当前盘根 + all-drives）；
  给 `Sys.new(:root(...))` 时才有目录边界，那是**防误操作**不是安全隔离

---

## 3. REPL 基本模型

### 进程架构（0.83–0.90）

交互式 REPL 有**两个进程**，边界只有一条：**求值在引擎里，其余都在前端**。

```text
父进程 bin/rakuish                      子进程 raku -e 'serve-engine()'
  Eval::Proxy（冒充 Session）  ← JSON →   Eval::Server + 真正的 Session
  ├─ 行编辑 / 历史 / Tab 补全              ├─ EVAL / %STATE / @decls / Out[n]
  ├─ prompt / banner / 颜色 / 计时         ├─ 输入分类（! / Shell 薄层 / Raku）
  ├─ Kernel.execute（Policy + 审计）       ├─ 内置命令 / DSL / 数据引擎
  ├─ `! --tty` 的真实执行（持终端）        ├─ config / perf / 会话日志
  └─ 崩溃后重启 + 从快照恢复               └─ 崩了只带走它自己
```

| 形态 | 求值位置 | 说明 |
|---|---|---|
| 交互 REPL（stdin 是 TTY） | 引擎子进程 | 崩了自动重启；`Out[n]` / `_` 在引擎里 |
| `-e` / 脚本 / 管道 | 当前进程 | 不重启、不快照、不接管 SIGINT |

四条协议事实：

- **一行一个 JSON 帧**，请求/响应**串行**（同一时刻只有一条在飞）。
- 父进程只拿**渲染好的文本**，不拿 Raku 值 —— 把 DuckDB 连接、自定义
  对象跨进程传过去既不可能也不必要。`_` / `Out[n]` 留在引擎里。
- 用户代码的 `say` 被收进结果的 `out` 字段，不会混进协议流；`$*ERR`
  走子进程 stderr，父进程原样转发。
- `!` 的流式输出走 **`chunk` 帧**（0.90）：父进程收到就写终端，终帧用
  `streamed` 标记，避免结束时重放（§5）。

**终端事实由前端下发**（0.87 / 0.88 / 0.89）：引擎的 `$*IN` / `$*OUT` 是
协议管道，自己探测只会得到 False / 0。所以「是不是 TTY」「多少列多少行」
「颜色开关」每格由父进程探测后随请求推下去。这条规则来自三次静默退化：
`clear` 不清屏、彩色全灭、40 列终端按 80 列排版 —— 进程边界会把
「探测」变成「猜」。

同族的还有 `live-out`：它问的是「本进程 stdout 就是那个终端吗」，答案是
`$*OUT.t`，不需要下发，也**不能**用 `tty` 代替。分页与逐行流式必须判
`live-out`，否则引擎会把表格文本写进 JSON 流（0.89 修掉的事故）。

`! --tty` 是唯一反向的通道：引擎没有终端，它在执行前发 `tty` 事件，
由**父进程**用自己的 `Sys` 执行，再把结果回传（ADR-0021 §6）。

### 输入分类

REPL 每行只有两类输入：

| 输入 | 处理 |
|---|---|
| `! git status` | 去 `!`，只做 argv 分词，调用 `sys.exec`；`$`、`*`、`&&` 原样作为参数 |
| `! a \| b` | 顶层、引号外的 `\|` 切成多段，前段 stdout 喂后段 stdin（0.143） |
| `! cmd > f` | 顶层、引号外的重定向：`>` `>>` `<` `2>` `2>>` `2>&1`（0.162）；只写末段，`2>&1` 不讲究顺序 |
| `! -- cmd > f` | `--` 之后全部字面量：`>` 和路径原样交给程序 |
| `! --tty raku` | 显式 TTY 直通，跑嵌套 REPL / 编辑器（0.70 / V-167） |
| `!!raku` | 同上，更短的写法（1.5.2 / V-395；`!!` 必须在行首） |
| 其它（含 `%`） | Raku 表达式；失败就是失败，不回退 shell |

另外有**日常命令薄层**：`cd`、`ls`、`cat` 等，只把常见 shell 输入翻译成
`Sys` 调用；它不是第三套语言，也不支持管道/重定向/子 shell（这两样只属于
`!` 行的分发层）。

```text
rakuish> 1 + 1
Out[1] = 2
rakuish> %h = a => 7; %h<a>     # % 是哈希
Out[2] = 7
rakuish> ! git status --short    # 外部命令，argv-only
rakuish> help ls                 # 命令帮助
```

**路径参数要加引号**：非 `!` 行按 Raku 表达式解析，裸写的斜杠路径会被拆成
表达式（`save-data(tmp/a.csv, $t)` 报 `Undeclared routine: tmp`）；写成
`save-data("tmp/a.csv", $t)` 即可。脚本模式同理——DSL 函数的路径参数一律是
字符串。

### `_` / `In[n]` / `Out[n]`

- `_`：上一成功格的值
- `Out[1]`：第一个成功结果；`Out[2]` 第二个……
- `In[1]`：本会话第一条输入；`In[2]` 第二条……（0.123.0 / V-322）
  —— 与 `Out` 分开编号：失败格和会话命令都进 `In`，但不进 `Out`
- 纯声明格（整格一个 `sub` / `use` / `class` / …）**不占** `Out` 编号、
  不改变 `_`（0.123.0 / V-320）；IPython 的 `def` 同义
- 失败格不增加 `Out` 编号
- 值可以是 `Table`、`List[IO::Path]`、`Str`、`Stat`、`Junction` 等；
  junction（`1|2`）显示为 `any(1, 2)`，`_` 与 `Out[n]` 保留原 junction，
  不会被折叠成单个分支（0.101.1 起 / 0.101.2 补齐 display，V-287）
- `Buf` / `Blob` 只显示摘要：`Buf[uint8] 978 字节 · Arrow IPC 文件  0x<41 52 …>`
  —— 字节数 + 前 16 字节，不再打印完整元素列表；值本身不变（0.118.2 / V-312）

```raku
ls --json .
_.where({ .<type> eq 'file' }).select('name').to-text
Out[1]
In[1]                              # 上一条输入（字符串）
```

### `display()` 与富输出（0.124 / ADR-0048）

`display($v)` 是「额外输出」：同一格可以调用多次。终端立即显示降级文本，
notebook 里走 `display_data`；**不产生 `Out[n]`、不改 `_`**（它不是结果）。

```raku
display(HTML.new('<b>重要</b>'))
display(Markdown.new("# 标题\n正文"))
display(JSON-Wrap.new({ a => 1 }))
```

任何类型都可以自己声明怎么显示（鸭子类型）：

```raku
class Chart {
    method to-mime(--> Hash) {
        %( 'image/svg+xml' => '<svg>…</svg>', 'text/plain' => '[chart]' )
    }
}
Chart.new
```

规则：

- `to-mime` 优先于内置识别；它抛异常 = 没有富表示，降级到 `.Str`，**不会崩**。
- 除 text/markdown/html/json 外的 MIME（svg / latex / png …）原样透传给前端；
  P1 只保证 `text/plain` 的终端降级，各档降级与大小上限见 P2。
- `HTML` 的终端降级是去标签文本；`JSON-Wrap` 的终端降级是展开后的 JSON；
  `Markdown` 终端就是原文。
- 一次执行的多条 `display()` 在 notebook 里发多条 `display_data`；
  cell 末尾的值仍是 `execute_result`。

### 多行输入与声明持久

括号 / 引号未闭合时进入续行；空行提交。

**纯声明格跨格持久**（0.65）：整格只写一个 `sub` / `use` / `class` / `role` /
`grammar` 声明时，它会被缓存并在后续每格前置，下一格可直接使用：

```raku
class Box { has $.n; method twice { $!n * 2 } }
Box.new(n => 21).twice            # 42
role Tag { method tag { "T" } }
class Tagged is Box does Tag { }
Tagged.new(n => 5).twice          # 10
grammar Digits { token TOP { \d+ } }
Digits.parse('123').Bool          # True
```

机制是**只重放纯声明**，不重放任何执行语句；顶层类型声明统一改写成
`my class` / `my role` / `my grammar`，避免装进 `GLOBAL` 后重放冲突。
前奏里 `%STATE` 别名排在声明之前 —— 所以声明体可以引用会话变量
（`my $n = 10` 之后 `sub f { $n }`，0.123.0 / V-319 修掉了旧顺序导致的
「第二格起整段前奏编译失败」）。
边界：混有其它语句的格、含 `BEGIN` / `INIT` 等 phaser 的格不缓存；
持久的是**名字可见性，不是类型对象身份**（每格重放生成新 type object），
`.^name` 会带外层包名。详见 SPEC V-124 / V-153。

### 行编辑

TTY 下使用 `Terminal::LineEditor`：

- Up / Down 历史
- Ctrl-R 循环历史检索（0.100）：首按以**当前缓冲区内容**为查询串，替换为
  「最近一条包含查询串」的历史记录；连按走向更旧的匹配（到头回绕）；
  其它任何编辑动作复位查询态。鱼式模态增量搜索是明确边界（ADR-0034 §3）
- Ctrl-X 符号输入（1.2.0 / ADR-0079）：当前行暂存并换成 `\`，输入名字后
  Enter 把对应字符插到**原光标位置**并恢复原行；Esc / Ctrl-C / 再按
  Ctrl-X 取消。名字精确匹配优先，找不到再按小写试；未知名字原样插入
  `\名字`。符号模式下 Tab 走两段式（唯一前缀直接插入，多命中开菜单），
  ShiftTab 打开「名字 + 字符」菜单（↑↓/Tab 选择、Enter 插入、Esc 关闭）。
  常用：`in` ∈、`notin` ∉、`subset` ⊂、`subseteq` ⊆、`union` ∪、
  `intersect` ∩、`forall` ∀、`exists` ∃、`rarr` →、`implies` ⇒、`alpha` α、
  `Gamma` Γ、`smile` 😄、`heart` ❤️、`rocket` 🚀、`check` ✅。完整码表见下节
  「Unicode 符号输入」
- Ctrl-A / Ctrl-E 行首 / 行尾
- `→` / Ctrl-F 接受灰字建议（0.100）：见下「交互手感」
- ShiftTab 打开补全候选菜单（1.4.0；↑↓/Tab 选择、Enter 插入、Esc 取消；
  1.43.0 起已知函数名候选右侧带灰色签名列）：
  见下「交互手感」
- Ctrl-G / Alt-? 显式签名提示（1.43.0 / ADR-0098 / V-448）：在输入行上方画一行
  光标处函数签名（`函数名 (参数表 --> 返回类型)`），光标位置不变；同位置再按一次
  收起，敲任意其它编辑键先收回提示再执行原动作，与候选菜单互斥；密码掩码输入与
  符号输入模式（`\`）下不响应。不自动弹浮窗，避免打断逐键行账本。不绑 `Alt-/`：
  上游 `Terminal::ANSIParser` 把 `/`（`0x2F`）当 ESC 中间字节，`ESC+/` 不会立即
  产出按键事件，会与后续按键粘连（详见 ADR-0098）。
- **Ctrl-C 中断当前输入 / 清空续行缓冲（0.71 起不退出会话）**：丢弃半行、
  重画 prompt，不产生一格输出；退出仍用 Ctrl-D 或 `exit`
- Ctrl-D 退出
- Tab 补全命令、路径、`help <cmd>`；1.43.0 起 `foo(` 还补普通函数的位置参数占位与
  具名参数（见下「交互手感」）
- `!` 模式下同样补：`! ls tmp/<Tab>`、`! raku script/<Tab>` 都补路径；
  首词可以是外部程序（`raku` / `python`），不要求是内置命令（0.102.0）
- 0.105.0 起首词本身也补：`! git<Tab>` 会给 PATH 里的外部程序（Windows 下
  去掉 `.exe` 后缀）；`! --tty <Tab>` / `!!<Tab>` 的第二词同样补程序名。第一次会后台
  预热 PATH 扫描，之后按 Tab 即时
- 1.58.1 起 `!` / `!!` 的第一参数位按参数结构表补子命令：`!!raku-pm <Tab>`
  列出 `publish` / `install` / `help` …，`! --tty raku-pm <Tab>` 同口径；
  `!!raku-pm publish --<Tab>` 补该子命令的选项（支持 `help <子命令>` 的工具
  优先走它，其次 `-h` / `--help`）。表未命中时按需探测一次并写回缓存，会话内
  不重复探测；Windows 的 `.bat`/`.cmd` 包装走 `Sys::Proc` 同款解析，补全探测
  不会把引擎带走
- 0.98.0 起新登记的 Raku API 名字（`bg-exec` / `bg-jobs` / `fg` / `bg` /
  `open-db` / `tty-exec` / `pty-exec` / `peach` / `recent`）也进 Tab 补全与
  `help` 索引——此前它们只在 DSL 里导出，`help` 查不到、Tab 补不出
- 0.68 起在 `$db.query('...')` / `$db.cursor('...')` 的 SQL 字符串里，
  Tab 还会补关键字 / 表名 / 列名（见下「SQL 上下文补全」）
- 0.69 起支持表别名前缀（`s.am` → `s.amount`）与关键字大小写跟随
  （`SEL` → `SELECT`）；仍不解析 SQL AST
- 0.71 起 SQL 补全还认 `q[...]` 与 `sql =>` / `:sql(` 具名形态
- 历史文件 `~/.rakuish-history`

### Unicode 符号输入（Ctrl-X，1.2.0 / ADR-0079）

`Ctrl-X` 进入独立的名字输入模式：当前行与光标位置暂存，缓冲区换成 `\`。
输入名字后 `Enter` 接受，字符插入**原光标位置**并恢复原行；
`Esc` / `Ctrl-C` / 再按 `Ctrl-X` 取消。

- 补全（1.5.0）：`Tab` 先按前缀匹配 —— 精确名或唯一命中直接插入，多个
  命中打开竖排菜单（名字 + 字符预览）；`ShiftTab` 直接打开菜单，空查询
  列出整张符号表。菜单内 `↑`/`↓`/`Tab`/`ShiftTab` 选择、`Enter` 插入、
  `Esc` 只关菜单（仍在符号输入模式）；继续敲字或退格会就地收窄菜单。

- 匹配：先精确、再按小写回退（`Gamma` → Γ，`gamma` / `GAMMA` → γ）；
  名字允许带前导 `\` 与首尾空白。
- 未知名字不报错：恢复原行后原样插入 `\名字`；空名字等同取消。
- 模式内 `Backspace` / `Delete` / 左右 / `Home` / `End` 保持编辑语义；
  历史、`Ctrl-R` 等键被吞掉；掩码输入（密码）拒绝进入；模式不跨行。
- 范围是产品决策：只覆盖下面的符号，不做任意十六进制码位输入，也不做
  `\名字` + Tab 自动展开。
- REPL 里可直接 `help unicode` 按分类查看模式说明与全部码表（表从 `%SYMBOLS`
  实时生成，与源码同步）；`help unicode <名字>` 查单个符号（支持小写回退），
  `help unicode <Tab>` 补名字，`help --find 符号` 也能搜到。
- 程序里使用时先 `use`（模块不在求值空间的默认导入里）：

```raku
use Rakuish::REPL::UnicodeInput;
say symbol-char('subset');   # ⊂
say symbol-char('GAMMA');    # γ（小写回退）
say symbol-names.elems;      # 128
```

码表共 128 条，唯一事实源是 `lib/Rakuish/REPL/UnicodeInput.rakumod` 的 `%SYMBOLS`。

#### 集合 / 逻辑（25）

| 名字 | 字符 | 名字 | 字符 | 名字 | 字符 |
|---|---|---|---|---|---|
| in | ∈ | notin | ∉ | ni | ∋ |
| notni | ∌ | subset | ⊂ | supset | ⊃ |
| subseteq | ⊆ | supseteq | ⊇ | nsubset | ⊄ |
| nsupset | ⊅ | union | ∪ | cup | ∪ |
| intersect | ∩ | cap | ∩ | setminus | ∖ |
| empty | ∅ | emptyset | ∅ | forall | ∀ |
| exists | ∃ | nexists | ∄ | and | ∧ |
| or | ∨ | not | ¬ | xor | ⊕ |
| oplus | ⊕ | | | | |

#### 数学（22）

| 名字 | 字符 | 名字 | 字符 | 名字 | 字符 |
|---|---|---|---|---|---|
| sum | ∑ | prod | ∏ | sqrt | √ |
| inf | ∞ | infinity | ∞ | partial | ∂ |
| nabla | ∇ | integral | ∫ | approx | ≈ |
| ne | ≠ | neq | ≠ | le | ≤ |
| leq | ≤ | ge | ≥ | geq | ≥ |
| equiv | ≡ | pm | ± | mp | ∓ |
| times | × | div | ÷ | cdot | ⋅ |
| degree | ° | | | | |

#### 箭头（13）

| 名字 | 字符 | 名字 | 字符 | 名字 | 字符 |
|---|---|---|---|---|---|
| larr | ← | leftarrow | ← | rarr | → |
| rightarrow | → | uarr | ↑ | uparrow | ↑ |
| darr | ↓ | downarrow | ↓ | harr | ↔ |
| leftrightarrow | ↔ | implies | ⇒ | iff | ⇔ |
| mapsto | ↦ | | | | |

#### 希腊字母（小写 24）

| 名字 | 字符 | 名字 | 字符 | 名字 | 字符 | 名字 | 字符 |
|---|---|---|---|---|---|---|---|
| alpha | α | beta | β | gamma | γ | delta | δ |
| epsilon | ε | zeta | ζ | eta | η | theta | θ |
| iota | ι | kappa | κ | lambda | λ | mu | μ |
| nu | ν | xi | ξ | omicron | ο | pi | π |
| rho | ρ | sigma | σ | tau | τ | upsilon | υ |
| phi | φ | chi | χ | psi | ψ | omega | ω |

#### 希腊字母（大写 10）

| 名字 | 字符 | 名字 | 字符 | 名字 | 字符 |
|---|---|---|---|---|---|
| Gamma | Γ | Delta | Δ | Theta | Θ |
| Lambda | Λ | Xi | Ξ | Pi | Π |
| Sigma | Σ | Phi | Φ | Psi | Ψ |
| Omega | Ω | | | | |

#### Emoji / 表情（34）

| 名字 | 字符 | 名字 | 字符 | 名字 | 字符 |
|---|---|---|---|---|---|
| smile | 😄 | heart | ❤️ | thumbsup | 👍 |
| clap | 👏 | wave | 👋 | eyes | 👀 |
| thinking | 🤔 | cool | 😎 | tada | 🎉 |
| party | 🎉 | rocket | 🚀 | fire | 🔥 |
| star | ⭐ | sparkles | ✨ | check | ✅ |
| cross | ❌ | x | ❌ | warning | ⚠️ |
| bug | 🐛 | coffee | ☕ | cat | 🐱 |
| dog | 🐶 | rainbow | 🌈 | zap | ⚡ |
| bulb | 💡 | lock | 🔒 | key | 🔑 |
| gift | 🎁 | music | 🎵 | book | 📚 |
| trophy | 🏆 | 100 | 💯 | robot | 🤖 |
| computer | 💻 | | | | |

### 交互手感（0.100 / ADR-0034）

- **灰字建议**：输入停在行尾时，行尾右侧出现灰色建议后缀。来源：先是
  历史（最近一条以当前行为前缀的记录），历史无命中时退到补全候选
  （含路径，0.101 / V-284）；补全结果按 `(行,光标)` 缓存，不会每键扫盘。
  接受方式：`→` 或 Ctrl-F 整句接受；**Alt-→ 逐词接受**（0.101 / V-283，
  每次吞掉下一个词，连按逐词推进）。不在行尾或无建议时，这两个键退化
  为普通的右移 / 右移一词。空行不给建议；密码输入（掩码）不给建议。
- **In/Out 引用补全**（0.101 / V-285）：输入 `Out[` / `In[` 后按 Tab，
  补出已有的结果编号（`Out[1]` … `Out[N]`；`In[2` 只补以 2 开头的），
  直接给出完整替换行。编号来自成功格历史，不存在的编号补不出。
- **方法名补全**（0.107 / V-298）：`$db.<Tab>`、`@rows.<Tab>`、`Out[2].<Tab>`、
  `_.<Tab>`、`DB::DuckDB.<Tab>` 都补方法名，候选是完整替换行；打了半截
  （`$db.co<Tab>`）就只留匹配的。来源是 `^methods` 加几个 `^can` 补的常用名
  （`new` 这类 submethod 不在 `^methods` 里），`!` 开头的私有方法不出现。
  还没赋值的变量、未知类型、`1.5` 这种小数都不补。边界：**链式调用不补**
  （`$x.foo.` 要在补全路径上真求值一次，代价和风险都不值）。
- **DSL 函数补全**（1.39.0 / ADR-0094）：与 `doc dsl` 同源（`Rakuish::Doc` 的 DSL
  目录，零 EVAL）。名字：`bind-ses<Tab>` → `bind-session`（50 个 DSL sub 名进
  会话名字补全；与 Shell 命令同名的仍在命令位保持 `ls `，写函数时敲 `(`）。
  参数：`ls(` → `$p` / `:all` / `:recursive` …，`ls(:re<Tab>` 按前缀过滤，
  已写的具名参数不再重复，第二段起不给位置占位。值：`:type<l` →
  `:type<line>`、`:type('l` → `:type('line')`、`type => 'li` → `type => 'line'`、
  `:type(` 自动补单引号（`chart` 的 `type`/`to`/`backend`、`open-db` / `seek`
  的 `engine`、`stream` 的 `format`）。表名：`describe('sa<Tab>` 用会话 Engine
  的表名。字符串 / 嵌套结构 / `$变量` 片段 / `!` 行 / 非 DSL 调用不接管，
  SQL / 路径 / 会话名字照旧。
- **候选菜单**（1.4.0 / V-279）：ShiftTab 在输入行位置打开竖排菜单，
  `❯` 标出当前项，底部显示 `n/total`；最多 8 个候选，超出时随高亮滚动。
  `↑`/`↓`/`Tab`/`ShiftTab` 移动高亮（循环），Enter 插入高亮项并关闭，
  Esc / Ctrl-C 关闭且不改输入；敲其它字符会关闭菜单并正常输入。
  Tab 走两段式：单候选直接插入，多候选先补最长公共前缀，仍无进展才
  打开菜单。命令 / 文件候选带尾随空格，目录保留 `/`，方法 / 变量名不加
  空格。
- **错误态高亮**：输入行里三类「确定错」的东西标红——shell 形命令行的
  未知命令（不在命令表 / 注册表 / PATH，Raku 关键字除外）、不存在的
  路径参数（`./` `~/` `dir/x` 这类；引号内的不标）、括号失配 / 落单
  闭合。行尾未闭合的开括号是**续行常态**，不标。含 `$ @ % & ( ) [ ] { }
  ; | < >` 等未引号元字符的行按 Raku 表达式对待，只做括号检查。
  跨格声明/变量（上一格 `sub foo` / `my $bar`）已作为已知名字排除，
  不再误标无括号 listop 形调用（0.101 / V-286，引擎侧判定）。
- **模糊补全**（1.46.0 调优 / ADR-0101）：命令名 / SQL 表列名的 Tab 补全在
  前缀零命中时做子序列回退（`opdt` → `open-data`）；选项与路径保持前缀匹配。
  子序列代价分（越小越靠前）五信号：每字符基础 `8`、词首/分隔符 `- _ : / .`/
  空白后/驼峰小写→大写边界减 `4`、大小写完全一致再减 `1`、相邻无缺口不罚而
  有缺口罚 `4 + 2×缺口长`、最后加 `3×首命中下标`（如 `fb` 把词首边界更优的
  `foo-bar` 排在 `foobar-cfg` 前）。裸标识符前缀零命中时除用户声明名外也回退
  内置名单（`sbtr` → `substr`、裸 `json` → `JSON::Fast`），但内置名单已剔除
  与 Shell `command-names` 同名的项（`ls`/`open`/`cd`/`run` 等仍只补带尾随空格
  的 Shell 命令形态）；行首命令位上只要 Shell 命令名本身有命中就让位给 Shell
  （`cd` 不会被 `chdir` 抢走首位、`ru` 仍首出 `run `），非命令位表达式不受影响；
  前缀命中分支仍大小写敏感、按字典序且不变。
- **主题色板（`theme`，1.46.0 / ADR-0101）**：`config set theme <名字>` 当格生效
  并持久化到 `~/.rakuish-config.json`（名字大小写不敏感；未识别名字回退 `default`，
  不抛异常）。色板统一驱动 prompt / banner、输入行语法高亮与函数/类型色、灰字建议、
  补全菜单、符号输入提示、`Ctrl-G` 提示条（含当前参数高亮），以及引擎侧 `Render`
  标签/错误/耗时色和 `ls` 路径色：

  | 主题 | 适用终端与配色要点 |
  |---|---|
  | `default` | 默认深底配色，与 1.45.0 及更早的全部输出逐字节一致 |
  | `light` | 浅/白底终端：深琥珀黄（256 色 `130`）、深青（`30` / `24`）替代白底难辨的亮黄浅青 |
  | `bright` | 深底高对比：`91`–`97` 亮色系，灰字也提为亮白 `97` |
  | `mono` | 无彩色单色系：只用粗体/暗/下划线/反色属性，不含任何 SGR 颜色码 |

  `color` 开关与 `NO_COLOR` 仍优先：`color off`、`NO_COLOR=1` 或非 TTY 输出一律
  纯文本；任意主题下 `strip-ansi` 后的纯文本与 `default` 完全相同。
- **按键路径零扫描**（1.40.0 / ADR-0095）：补全 / 错误标红 / 灰字建议不再
  被后台工作拖住——PATH 程序表冷时由后台扫一轮、本次先给空结果（命令标红
  在表到位后自动停止误标）；`--help` 参数表扫描降到 2 路并发、且只在敲键
  空档（≥0.8 s 无补全请求）推进；引擎在 **ready 之后**以**分片异步**方式预热
  补全模块、重模块（Data/Search/Chart/Highlight）与 `Sys::Proc`（1.58.0 /
  ADR-0112：22 片，协议读线程投递 Channel、主循环每片前先 poll，请求优先，
  轻/中/重片空闲门槛 0.20/0.40/0.80 s），CLI 仍保留 ready 前的乐观 prompt，
  因此提示符不会被预热拖慢（warm 0.81–1.14 s、冷 precomp 0.87–0.92 s）。
  实测逐键 complete+marks ≤ 50 ms（改前 `git <Tab>` 首词最长卡 1.7 s，冷
  `.precomp` 的第一次 Tab 可达十几秒；首次 `!` 现场编译可达 ~3.9 s）；
  预热完成后首次 `!` ~144–147 ms、停 4 s 后冷 precomp 首条 `!` 133.7 ms
  （单片 require 在主线程不可中断，冷编译进行中输入仍等当前片）。
  `RAKUISH_NO_COMPLETE_PREWARM=1` / `RAKUISH_NO_HEAVY_PREWARM=1` 可关预热。
- **函数补全与函数/类型着色**（1.41.0 / ADR-0096）：内置 101 个常用 CORE 函数
  （`map`/`grep`/`join`/`sprintf` 等）进裸词与 `&` 前缀补全；`use` 导入的导出
  sub 在格执行成功后立即进补全，且不再把无括号 listop（如 `from-json arg`）
  误标成未知命令。已知函数名在输入行染亮青色、已知类型名（`class`/`role` 等）
  染亮绿色（关键字与错误标红优先，含未敲全的未知首词仍按错误态标红）。连字符
  函数/类型名（`my-foo`）与含 `{` 默认值的 `sub` 跨格调用均已修复；纯移动光标
  不重复请求错误标记。
- **前缀打字不再误红与 `use` 健壮性**（1.42.0 / ADR-0097）：敲到一半但属于已知
  函数或命令严格前缀的行尾首词（如 `my-fo`、`from-js`、`spr`）不再先标红；一旦
  敲出空格还没拼对（`my-fo arg`）仍按错误态标红。多行或带导出标签的 `use`（如
  `use Foo\n  :tag;`）导入的函数同样立即进补全与已知名字；失败的 `use`（含混在
  其它语句里的失败 `use`）不会残留进会话声明，不会导致后续每一格都编译失败。
- **普通函数参数补全**（1.43.0 / ADR-0098 / V-446）：会话里 `sub` 声明的函数、
  `use` 导入的 sub 与 101 个 CORE 函数（`map`、`substr`、`join` 等）在 `foo(` 后按
  Tab 给参数候选——当前位置参数占位（如 `$name`，`@` / `%` / `&` 保留 sigil，
  gist 里的 `\what` 给 `$what`）+ 尚未写过的具名参数（如 `:loud`；`:%opts` 给
  `:opts`，`:&cb` 保留 `:&cb`）；输入 `:l` 或 `:!` 前缀时只过滤具名参数（含
  `:!loud` 否定形态）。位置序号只数前面非具名参数（`:opt(1), ` 后仍从第 1 个位置
  参数起算），写过的具名参数不再出现；`*@rest`、`**%kw`、`|c`、`+values`、`*:%opts`
  等吞参/capture 不产占位。本模块词法声明的同名 `sub` 覆盖 `use` 与 CORE 同名签名。
  **边界**：`DslComplete` 目录函数（如 `ls`）仍优先走原 DSL 目录补全（含枚举值）；
  当前参数段已进入字符串、数组/块/嵌套括号或已输入 `$var`、数字、裸词值时不接管，
  照旧交给路径 / SQL / 变量 / 名字补全；位置参数补出的是**占位文本**（如 `$name`），
  需自行替换成实际表达式；CORE 参数补全只读引擎已预热/已收集的内存签名缓存
  （ready 后主线程分片异步自动预热；设 `RAKUISH_NO_COMPLETE_PREWARM=1` 时最迟在首轮 `symbols`
  快照收集后可用），缓存未填时不瞎猜也不触发 EVAL。**多重载参数补全（1.44.0 / ADR-0099 / V-449…V-450）**：
  对 `use` 导入与 CORE 的多重载函数，引擎内存里另存全部非 `proto` 空壳候选的签名列表
  （每条折叠空白、上限 120 字符、去重）；位置占位取**第一个拥有当前位置参数的候选签名**
  的该位参数（例如 `substr("abc", ` 跳过首候选 `(str $s)` 给出第二位 `$f`，`open(` 跳过
  `("-", |c)` 给出 `$path`），具名参数按各候选签名首次出现顺序合并去重再排除已写项。
  会话词法声明的同名 `sub` 仍只按它自己的单签名补全（不伪造 overload）。
- **菜单签名列与显式签名提示**（1.43.0 / ADR-0098 / V-447…V-448）：菜单候选若本身是
  已知 `sub` 名字（不带尾随空格、非 `:opt`/`$var`/`x.m`/`foo(...` 参数或方法形态），
  在候选右侧灰字显示其签名列，每行宽度恒不超终端宽；**插入缓冲的仍只是候选名本身**。
  按 `Ctrl-G` 或 `Alt-?` 时，取光标所在最内层调用（或光标处标识符）的函数名，从父进程
  已同步的 `%SYM-SIGS` 只读表查签名，在输入行上方画单行灰色提示条（格式
  `名字 (参数表…)`），全程零 RPC、零 EVAL、不触发补全扫描；提示条与菜单互斥，不跨行，
  提示开着按 Enter 提交命令时提示条留在上方历史区，不影响后续输入与 `Out[n]`。
  父侧签名表来自引擎 `symbols` 快照，因此用户重定义同名 `sub` 遮蔽 CORE 时菜单与
  提示条同样展示用户签名。**多重载展示、当前参数高亮与参数详情（1.45.0 / ADR-0100 / V-451…V-454）**：
  `symbol-snapshot` items 在保留首候选 `sig` 的同时新增 `sigs` 候选签名列表（协议仍 v2、无新 RPC op），
  父侧据此提供三处增强——① **B 当前参数高亮**：`Ctrl-G`/`Alt-?` 提示条把光标所在位置的参数（按非具名
  位置序号或已输入的 `:name` / `:!name` 段定位）以黄色高亮「类型+参数名」（不含默认值，先截断纯文本再拼
  色码，行宽账本不变）；② **C 重载计数与循环**：多重载函数在菜单签名列前缀标 `(+N)`（N 为额外重载数），
  在 `msub(` 内连续按 `Ctrl-G` 依次显示各候选签名并在末尾标 `(i/N)`、到最后一条后循环回第 1 条，单签名
  函数保持「同位置再按一次收起」的开关语义，敲字/移动光标后下次从 `(1/N)` 重新开始；③ **D 参数类型/默认值**：
  参数补全候选（如 `p2cfg(:tls`、`p2cfg($port`）在菜单右侧灰色详情列显示 `Bool = False`、`Int = 8080`
  等类型与默认值（默认值超 32 字符截断、详情总长 ≤40 字符），**插入串仍只是纯 `$x` / `:name`**，不拼详情。
  不按已输入实参类型自动筛选重载，也不展开 `*@rest` 等吞参。

Ctrl-C 分两个阶段，归属不同（0.85 / ADR-0023）：

| 阶段 | 谁接管 | 结果 |
|---|---|---|
| 输入中（行编辑器在等键） | 行编辑器 | 丢弃半行、重画 prompt，不产生格，不退出 |
| 求值中 · `!` 外部命令（Windows） | 父进程的命令级 job | 只终止命令与它的孙进程，**引擎不重启、会话变量与 `Out[n]` 保留**；`code=130`（0.119 / V-314） |
| 求值中 · Raku 代码（`sleep` / `loop {}`） | 引擎客户端 | 杀掉并重启引擎，从快照恢复；`op=interrupted` / `code=130` |

求值中的 SIGINT **不能**交给引擎自己处理：实测 MoarVM 在 `while 1 { }`
这类纯表达式循环里不检查信号，`kill -INT` 打完仍在跑。唯一可靠的落点是
父进程 `kill(SIGKILL)` 子进程 —— 这正是有两个进程之后才有的物理落点。

`!` 命令能被单独收掉，是因为引擎 spawn 后会把 pid 发给前端，前端把这条命令
收进独立 Job Object（Windows 8+ 的嵌套 job）；否则子进程与引擎不在同一个
「前台」概念里，Ctrl-C 到不了它。没有 job（非 Windows / 建 job 失败）时退回
上一行的行为。

归因刻意分开：按 Ctrl-C 是「已中断当前求值」（用户意图），引擎自己死才是
「引擎进程已退出」（故障）。两者都要重启，但把用户的中断说成故障，会让人
以为出了事、下次不敢按。

设计见 [ADR-0008](ADR-0008-input-interrupt-sql-forms.md) §3.1、
[ADR-0023](ADR-0023-interrupt.md) / SPEC V-168、V-221…V-225。

### 引擎崩溃、快照与恢复（0.83 / 0.84）

**为什么换进程**：同进程 `EVAL` 有三条硬事实 —— 用户写 `exit` 会结束整个
REPL；NativeCall 乱指针 / 深递归的段错误会带走进程；`while 1 { }` 用 SIGINT
打不断。三条都不是「写得小心一点」能解决的。

引擎崩了会看到这样一段（不是栈回溯，也不是静默重置）：

```text
引擎进程已退出（连接已断开）
  · 已自动重启：REPL 本身没有退出，可以继续输入
  · 已从快照恢复：5 条声明、3 个变量（2026-11-16T17:00:00）
  · 无法恢复：$db（连接 / 闭包 / 超大值，已置为 Any；重新赋值即可）
  · 输入历史与配置仍在（它们在父进程侧）
```

注意「整行 `exit`」仍映射为**会话退出**（不算崩溃）；写在表达式里的
`exit`（如 `(exit; 1)`）才会真的结束引擎，然后走上表的恢复流程。

崩溃的那一格是**失败格**，`Out[n]` 不加号；重启后 `Out[n]` 从 `Out[1]`
重新开始，`_` 变回 `Any`（它们和值一起在引擎里）。

**快照存什么**（`Rakuish::Snapshot`，ADR-0022）：

| 类别 | 处理 |
|---|---|
| 纯值（Bool / Int / Num / Rat / Str / DateTime / Date / IO::Path / Version / Array / List / Hash） | 存自描述数据，恢复时按白名单构造（**不 EVAL**，ADR-0022 §12） |
| 顶层 `class` / `role` / `grammar` / `sub` / `use` | 随声明缓存一起存，恢复时先重放声明 |
| 资源（数据库连接 / 文件句柄 / 进程 / 锁 / Channel） | **标失效**，置 `Any`（注册了 freeze/thaw 的类型除外，见下） |
| 白名单外的类型（用户类实例 / `Set` / `Range` / `Pair` …） | 标失效；要跨会话请注册 freeze/thaw（见下） |
| 闭包 / Code | 标失效 |
| 超过单值上限的值 | 标失效，并在恢复摘要里列出名字 |

- **语句格不重放**：`write` / `rm` 这类副作用不会因为恢复再执行一次。
  只重放「纯声明」，与上一节「多行输入与声明持久」是同一套边界。
- 每格**成功**后写一次；失败格不写，免得冲掉上一份好快照。
- **按 key 增量写**（ADR-0022 §10）：一格只把本格点名变量的新记录
  追加到 `session-….json.jsonl`，底稿不重写；没有变量变化的格不写盘。
  累计 `RAKUISH_SNAPSHOT_COMPACT_EVERY`（默认 64）条或优雅退出时折叠成
  一份完整底稿（原子替换）并删掉增量日志。崩溃时最多丢失最近
  **间接**改动（闭包里改了没点名的变量）—— 下一格点名它就会重新记录。
- 落盘路径：`RAKUISH_SNAPSHOT` → `$*HOME/.rakuish/session-<cwd指纹>.json`。
  按 cwd 分文件，不同项目的会话互不覆盖；POSIX 上权限收紧到 `600`
  （快照里有变量的**值**，可能含凭据）。
- `RAKUISH_NO_SNAPSHOT=1` 关闭，**同时停读停写** —— 关掉快照的会话不该去
  翻磁盘上上一轮留下的文件，那会把「关闭」变成「只关一半」。
- `RAKUISH_SNAPSHOT_MAX=N` 设单值字符上限，默认 `1000000`；
  `RAKUISH_SNAPSHOT_TOTAL_MAX=N` 设整份快照总量上限，默认 `4000000`；
  两者接受 `0` / `off` / `none` / `unlimited` 表示不限制。
  `RAKUISH_SNAPSHOT_COMPACT_EVERY=N` 设增量日志折叠间隔，默认 `64`（必须为正数）。
  非法值回落到默认，不会变成「关掉保护」——「写错了」不该让保护消失。
- 值**不再以 `.raku` 文本保存、恢复时也不 `EVAL`**：快照文件只按白名单
  构造值（ADR-0022 §12），写文件的人无法借快照在你进程里执行代码。
- 旧版（v1）底稿仍能读：恢复成功后立刻升级为 v2 底稿，之后照常追加增量。
  但旧版里的 `kind=value`（`.raku` 文本）记录**不会被执行**，对应变量
  置 `Any` 并列入「无法恢复」。
- **契约与检查点（1.37）**：schema 标识 `rakuish-snapshot/3`
  （`Rakuish::Snapshot::schema-id` / `contract()`）；底稿带 `schema` 字段；
  `restore-snapshot` 回执新增 `lost-reasons`（每个失败变量的原因，`thaw-pending`
  救回后移除）；`snapshot` 命令显示 schema / 白名单 / 不恢复项。
  会话命令 `checkpoint [--script <文件>] [--json]` 立即把声明与纯值折叠写入
  快照，并可选导出可重放脚本（复用 `cells --text`；只重放输入，不重放副作用格）。

**常驻后端引擎池（1.37，opt-in，ADR-0093）**：`rakuish backend serve
[--pool=2] [--session-ttl=300] [--max-sticky=16] [--token=...] [--runtime=...]`
启动 loopback TCP broker，预热 N 个 headless `Eval::Server`（`serve-engine(:pool)`）。
`rakuish --backend` / `RAKUISH_BACKEND=1`（或 `--no-backend` / `RAKUISH_BACKEND=0`
关闭）后，交互 REPL 与 notebook 的 `Eval::Client` 走后端租约池；首次自动拉起
脱离进程的 daemon（Windows 隐藏窗口 + quiet；POSIX 日志在 `$*HOME/.rakuish/backend.log`），
运行期发现文件默认 `$*HOME/.rakuish/backend.json`（`RAKUISH_BACKEND_RUNTIME` 可覆盖）。

- **租约模型**：新租约 = 全新 worker + `lease-start(cwd)` + hook + ready；结束/崩溃
  销毁并补货，绝不 reset 复用旧会话状态，所以并发会话天然隔离。
- **传输**：客户端 ⇄ broker 用两条 loopback TCP 连接（上行只写、下行只读）；
  broker ⇄ worker 沿用 stdin/stdout JSON 行协议；broker 只按行转发，不解析 eval。
- **粘性会话**：ready 帧携带 `backend-session`；客户端断开后 worker 在 TTL 内保留
  （空闲上限 `--max-sticky`），带 `RAKUISH_BACKEND_SESSION=<id>`（或
  `Client.new(:backend-session)`）重连直接接回原引擎，零重放。`Eval::Client.detach`
  做粘性断开；`shutdown` 发送 `release` 显式释放。
- **有界**：预热点池 `--pool`；池空时按客户端现起 worker（不阻塞已有租约）并
  异步补热池；过期/死亡租约由 reaper 回收。后端不可用或未开启时回退本地引擎。
- **边界**：MCP 目前仍是进程内 Session，不走此池；默认无 daemon 的语义不变。

**自定义 freeze / thaw**（ADR-0022 §11）：资源类默认标失效，但你可以告诉
快照「怎么把它的身份写成数据、怎么从数据重建」—— 对应 Storable 的
`STORABLE_freeze` / `STORABLE_thaw`：

```raku
Rakuish::Snapshot.register('DB::SQLite',
    freeze => -> $db { %( file => $db.filename ) },
    thaw   => -> %d { DB::SQLite.new(filename => %d<file>) },
);
```

- 键是 `$v.WHAT.^name` **精确匹配**；freeze 的返回值必须能 `to-json`。
- 注册后该类型的实例存成 `frozen` 记录（JSON 数据），恢复时用 thaw 重建。
- 注册**写在 `~/.rakuish/rc.raku` 里**（或由 `use` 的模块自己注册）。恢复发生
  在 rc 之前，所以第一次拿不到 thaw 的变量先占位 `Any`、记入待解冻；rc 每执行
  完一格、以及之后每个成功格收尾都会重试，注册生效后立即重建，恢复摘要随之
  更正。若你已经给它赋了新值，pending 会让位给你的值，不会解冻覆盖。
- freeze 抛异常或数据超出上限 → 该变量标失效（原因写进恢复摘要）。

恢复不回来的东西**如实列出来**，不假装变量还在：数据库连接重建出来的是一个
空库连接，比崩溃更难查。恢复后要重新 `open-db(...)`，或者注册 thaw。

已知边界：崩溃时增量日志与底稿之间最多差一个折叠周期；**间接改动**
（闭包里改了本格没点名的变量）要等下一次点名该变量的格才重新记录；
重启期间不能提交新格（协议串行）；恢复摘要里的数字是「声明 + 变量」，
不是历史格数。

### 启动文件、prompt 与选项（0.90 / ADR-0025）

交互式 REPL 启动时会执行一个启动文件，位置：

| 优先级 | 路径 |
|---|---|
| 1 | `RAKUISH_RC=<path>` |
| 2 | `$*HOME/.rakuish/rc.raku` |
| — | `RAKUISH_NO_RC=1` 关闭（任意非空值） |

> **不是 `~/.rakuishrc`**：那是 v2 的 `KEY=VALUE` 配置（`color=true` 之类），
> v3 不读它 —— 同一路径当 Raku 执行只会在每个会话开头刷「Undeclared routine」。
> 迁移时把 Raku 写进 `~/.rakuish/rc.raku`，或显式 `RAKUISH_RC` 指过去。

`-e` / 脚本 / 管道**不执行** rc —— 它们必须可重复，不受 HOME 影响。

rc 是**逐行**执行的普通会话输入：Raku 与薄层命令都能写。

```raku
# ~/.rakuish/rc.raku
my $project = 'demo';
alias ll=ls -alh
set -o noglob

repl.prompt = -> {
    my $r = try { sys.exec('git', 'rev-parse', '--abbrev-ref', 'HEAD') };
    my $branch = $r.defined && $r.ok ?? $r.out.trim !! '';
    "{sys.cwd.basename}{$branch.chars ?? " [$branch]" !! ''} ❯ "
};
```

- rc 的输出照常显示；但 rc 的格**不占** `Out[n]` / `history` / `perf` ——
  打开 REPL 第一个成功格仍是 `Out[1]`。
- 一行失败不会中断后面的行；错误按 `路径:行号:` 报出来。
- 崩溃重启后 rc **重新执行**（prompt / 选项 / alias 是策略，不是数据）。
- 续行结构（`class {` … `}`）受支持；文件结束时仍有未闭合结构会明确报错。

**可编程 prompt**：`repl.prompt` 接受一个无参 Callable，返回值就是完整
prompt（含箭头）。每次取提示符都会重新调用，所以时间 / git 分支是当下的。
函数里 `say` 的内容会被吞掉；异常时回退默认样式（坏 prompt 不会卡住 REPL）。
续行期间仍显示默认的 `···`，不会用你的 prompt（免得看不出还在输入半个块）。
提示符里的目录请用 `sys.cwd` —— `cd` 只改会话目录，不改引擎进程的 `$*CWD`。

**`set -o`**（0.90 起；`set` 或 `set -o` 列出现状）：

| 选项 | 默认 | 作用 |
|---|---|---|
| `errexit` | off | 失败格请求退出；`set -e` / `set +e` 是别名 |
| `histexpand` | on | 是否认整行 `!-1` / `!$` / `!n` |
| `noglob` | off | Shell 薄层不展开 `* ?`（`glob` 命令不受影响） |
| `noexpand` | off | Shell 薄层不展开 `$NAME` / `~` |
| `xtrace` | off | 求值前把 `+ <源码>` 写到 stderr |

```text
set -o                 # 列出全部
set -o noglob          # 打开
set +o noglob          # 关闭
set -o nonsense        # 明确报错并列出可用项
```

选项只在会话内有效；要跨会话写进 rc。`xtrace` 走 stderr，不进
`Result.out` / `Out[n]`；rc 里打开后，后续 rc 行也会被 trace。

### 编辑模式与 hints（0.66 / ADR-0003）

默认 `emacs` 键位，完全不改 `Terminal::LineEditor` 的原生行为。想用 Vi/Helix：

```text
config set edit-mode vi|helix|emacs
config set vi-start insert|normal     # 每行起始模式
config set hints on|off               # 上下文提示（默认 on）
config set plugins on|off             # 本地 Raku 插件（默认 off）
```

`edit-mode` 当格生效（重建行编辑器并迁移历史）。非 emacs 时 prompt 显示
`VI·NORMAL` / `HELIX·INSERT` 之类的模式徽标，banner 也列出编辑模式。

| 键 | 动作 |
|---|---|
| `Esc` | 进 normal |
| `i` / `a` / `A` / `I` / `o` / `O` | 进 insert（各自带光标定位） |
| `h` / `l` / `0` / `$` | 左 / 右 / 行首 / 行尾 |
| `w` / `b` / `e` | 词移动 |
| `x` / `D` / `dd` | 删字符 / 删到行尾 / 清空整行 |
| `u` / `p` | 撤销 / 粘贴 |
| `j` / `k` | 历史下 / 上一格（单行 REPL 的映射） |

`repl.vi` 是同一套语义的纯逻辑对象（缓冲 / 光标 / 模式 / 撤销），可脚本化；
`repl.vi-keys` 是键位表。构造行编辑器失败会自动回退到原生 `CLIInput` 的
`Alt-*` 预设（`Alt-h/j/k/l` 移动、`Alt-w/b` 词移动、`Alt-x` 删除等）。

**hints** 是「上一格给下一格的提示」：命令用法首行、registry 参数摘要、
`!` 的 argv 说明、失败格的下一步建议。同一首词只提示一次，`hint <输入行>`
可手动查询。TTY 下在 prompt 前显示一行暗灰文字；管道 / 非 TTY 完全不输出。

边界：`tools/tty-check.py`（0.74.0 起 25 项）已在 WSL 真 PTY 下自动验证
banner / 彩色 prompt / Vi 徽标 / Tab 补全 / SQL 补全 / Ctrl-C 中断 /
describe / 嵌套 REPL / `tty-exec` 期间 SIGINT 归属；但**真实终端模拟器**
（Windows Terminal、Konsole、tmux 等）的光标手感仍需人工确认。normal 模式下
bracketed paste 的字符会被当 vi 键吞掉，粘贴前先按 `i`，或改用会话命令
`paste`（见后文「块输入：paste」）—— 它读 stdin 到 `--`，整段源码当一个格执行；
行编辑里仍不做多行 buffer / 可视块 / `.` 重复。

### 界面与计时（0.62）

TTY 下的 banner 是**极简字标**（`  Rakuish` + 细分割线，不用字符拼字），
第二行给出版本、Raku / VM、启动时间、cwd 与行编辑状态。prompt 单行显示：

```text
12:37:06  ~/rakuish  git:main  [3]  1.2ms  ❯
```

依次是时间、会话 cwd（长路径折叠）、git 分支、格号、上格耗时、箭头；
失败格额外显示 `[exit=N]`，多行续行的提示符是 `···`。
**管道 / 脚本下不打印 banner 与 prompt，也不输出任何 ANSI**（SPEC V-116）。

计时能力全部是 Raku 原生的值，不是文本魔法命令：

| 写法 | 结果 |
|---|---|
| `timed { ... }` | `Result`，`value` 是返回值，`elapsed` 是耗时；`:repeat(N)` 连跑 N 次 |
| `bench({ ... }, :repeat(5))` | `Result`，`value<min/mean/max/total/repeat>` 可组合，`out` 是人读摘要 |
| `perf [N]` | 最近 N 格耗时 + 平均 / 最慢（默认 10，上限 200） |
| `repl.perf-hist` | 会话级原始记录 `[格号, 毫秒, 源码, 是否成功]` |

`%time` 这类魔法命令**没有恢复**：`%` 始终是 Raku 哈希（SPEC V-122），
耗时改由每格自动记录 + prompt 显示，覆盖所有输入类型。

界面配置（`config set KEY VALUE`，当格即生效）：

| 键 | 值 | 默认 |
|---|---|---|
| `color` | `auto` / `on` / `off` | `auto`（TTY 即开） |
| `clock` / `timing` / `git` / `banner` | `on` / `off` | `on` |
| `prompt-style` | `full` / `compact` / `plain` | `full` |

`NO_COLOR`（任意值）强制关色，`FORCE_COLOR=1` 强制开；`compact` 只留路径，
`plain` 去掉 ANSI 与 `❯`。git 分支只读 `.git/HEAD`，经 `Sys`，不启动进程。

### 颜色与高亮（0.74 / ADR-0011）

`config set color off`（或 `NO_COLOR`、管道）会让**所有**着色同时失效；
开关是同一个，不区分「结果」和「输入」。

结果侧的着色点：

| 内容 | 样式 |
|---|---|
| `ls` / `glob` 的路径列表、`ls -l` 的名字列 | 目录粗蓝 · 可执行粗绿 · 符号链接青 |
| `Out[n] =` 标签 | dim |
| `错误:` 整行 | 红 |
| `help()` | 命令名粗青 · 摘要 dim |
| `env()` | `KEY` 青，`=` 与值保持默认 |
| `stat` | 字段名 dim |
| 写入结果 | `wrote` 绿 · `[non-atomic]` 黄 |

输入行（`emacs` / `vi` / `helix` 一致）：字符串绿、注释灰、数字黄、
变量青（含 `$*CWD` / `$!attr` 这类 twigil）、关键字粗蓝。

两条边界要知道：

- **列宽永远按纯文本算**。着色只插入零宽转义，`strip-ansi` 后与不染色时
  逐字符相同 —— 否则多列 `ls` 会错位、输入区光标会漂。
- 词法覆盖单行的字符串 / 注释 / 数字 / 变量 / 关键字；0.97 起**多行引号会
  延续**：第一行 `"..."` / `q[...]` 没闭合时，续行的下一行开头会整段染成
  字符串色，遇到闭合记号后恢复正常着色。Session 把已提交的续行源码传给
  高亮器实现这一点，纯文本等价不变式仍成立。
- 1.1.0 起**正则字面量与 heredoc 体也染色**：`/.../`、`rx//`、`m//`、
  `s///`、`tr///` 等整个字面量按字符串色（`10 / 2` 这类除法不误判）；
  `q:to/END/` 之后直到终止行（含终止行）整行按字符串色。跨行正则随续行
  状态延续到下一行。
- 仍**不染**：pod / 插值块 `{$x}` 里的代码 / `q[...]` 嵌套内的语法分析 ——
  需要真正的 Raku 词法器，刻意为之（半截输入染错色比不染更烦人）。
- `Result` 的 `render-result(format => 'text')` 与 Table 表格**不掺 ANSI**：
  那是给脚本消费的数据格式。
- 行编辑器子类构造失败回退到原生 `CLIInput` 时**没有高亮**，与 Ctrl-C 的
  回退路径同理。

### strict

```text
set -e     # 下一个失败请求退出（等价 set -o errexit）
set +e     # 关闭
```

适用于 shell、`!` 外部命令、Raku 求值失败。完整选项见 §3「启动文件、
prompt 与选项」。

### 历史替换

```text
!-1       重跑上一条（倒数第一条）
!3        重跑第 3 条
!-2       重跑倒数第二条
!$        重跑上一条最后一个词
```

只有整行 `!-1` / `!$` / `!n` / `!-n` 做替换；`!cmd` 仍是外部命令。
`!!命令` 自 1.5.2 起是 `! --tty 命令` 的简写（V-395），不再重跑历史。
替换后立即求值，结果再入历史；`expanding` 标志防递归。

编号的口径（0.77 起明确）：**`history` 里的序号就是 `!n` 的 n**，两者同源。
要重跑某一条，用 `rerun n`（0.108）：它走真实求值，会生成新的 `Out[n]`，
但 `rerun n` 这一行本身不进历史，和 `!-1` 一样。

- 你提交的**每一行**都进历史：Raku 表达式、shell 命令、`!` 外部命令、
  以及 `config` / `alias` / `log` / `hint` 这类会话级命令；
- 求值**失败**的格也进（`history` 能看到自己敲过什么，哪怕是错的）；
- 多行格记的是**完整源码**（不是最后一行）；空行和还没敲完的续行不记；
- `!-1` 记的是它展开后的那条真实命令，不会多出一条 `!-1`。

`Out[n]` 用的是另一个计数——**格号**，只有成功的求值/执行格才占号。
所以 `Out[3]` 的意思是「第 3 个成功格」，不是「第 3 个有输出的格」。
会话级命令不占格号，失败格也不占（这条从 0.34 起就是契约）。

---

## 4. Shell 薄层命令

这些命令由 `Rakuish::REPL::Shell` 处理，参数是字面路径/简单 flag；带 Raku
表达式、变量或复杂引号时会交回 Raku。每个命令支持 `--help` 或 `help <cmd>`。

命令名只在 `Shell` 的 `COMMAND-GROUPS` 里声明一处（0.77 / ADR-0015），
补全候选、`help` 索引、`help <cmd>` 的用法都从它派生——所以不会出现
「能跑但 Tab 补不出来」的半截状态。

### 文件与目录

| 命令 | 说明 |
|---|---|
| `pwd [-L|-P]` | 当前会话目录 |
| `cd [dir|-]` | 切换会话 cwd；不 `chdir` 进程 |
| `ls [-a -A -l -h -F -p -R -t -S -r -d -1 --json] [paths]` | 目录列表；`-l` 长格式，`--json` 返回 `Table` |
| `cat [--max-bytes=N] [--enc=编码] 文件...` | 原样输出；`--enc=gbk` 读 GBK/GB2312；`文件:行号` / `文件:起-止` / `文件:行:列` 显示定位片段（1.29.0 支持列） |
| `read [--max-bytes=N] [--enc=编码] 文件...` | 与 `cat` 同源；`文件:行号` 同样定位片段；二进制用 `sys.read(..., :bin)`；Raku 链式 `ls(...) ==> read()` 读路径列表（1.28.0，逐文件拼接，`== path ==` 分隔）；DSL `read('a.txt:5:3')` 直接定位（1.29.0，与命令层同一语法）；`write(path, data, :line, :col, :before)` 单点定位插入（1.29.0） |
| `head [-n N]` / `tail [-n N] [-f\|--follow]` | 前/后 N 行（0.97 流式读，大文件也能用）；`tail -f` 轮询跟随新增（0.99） |
| `mkdir [-p]` | 建目录 |
| `touch` | 建空文件 |
| `cp [-r]` | 复制；目录需要 `-r` |
| `mv` | 移动/重命名 |
| `rm [-r] [-f] [-n]` | 删除；`-n` 是 dry-run |
| `stat 路径` | 元数据 |
| `glob 模式 [目录]` | 返回 `List[IO::Path]` |
| `grep [-inv] [-F|-E] 模式 文件...` | 行匹配 |
| `wc [-lwc] 文件...` | 行/词/字符数 |
| `which 命令` | Shell 内置或 PATH 外部命令 |
| `version` | 当前 Rakuish 版本（同 `rakuish --version`） |
| `chart [选项] 文件` | 表格 → 自包含 HTML 图表并弹浏览器，或 `--text` 直接在终端出 ASCII 图（1.7.0 / V-400；内存值 `chart($t)` 1.8.0 / V-401；文本图 1.9.0 / V-402；后端选路 1.10.0 / V-403） |
| `pushd 目录` / `popd` / `dirs` | 目录栈（`pushd` 压的是切换**前**的目录） |
| `bookmark add NAME [DIR]` / `list` / `go NAME` / `del NAME` | 会话内目录书签，不落盘 |

`ls` 的 `-h` 需要配合 `-l`；`-F` 给目录加 `/`；`-R` 在 TTY 下按目录流式输出
（找到一层显示一层，带 `目录:` 头），非 TTY 仍返回完整分组文本。

**大文件（0.97）**：`read` 整份读有 1 MiB 上限（`max-bytes`），防止 slurp 吃爆
内存；超限会明确报错并给出路。`head -n` / `tail -n` 只读 N 行，与文件总大小
无关，**不受这个上限**——它们走流式按行读（`sys.read-lines(:head/:tail)`），
几十 MB 的日志也能 `head -n 5` / `tail -n 20`。`wc`（按块计数）和 `grep`
（逐行匹配）读多少也只与统计 / 匹配有关，同样不受上限，大日志可直接
`wc -l` / `grep ERROR`。要按记录处理整份大文件用 `stream('路径'.IO)`
（惰性记录流）；确实要整份读就 `read(...)` 显式传 `:max-bytes(N)`，自己承担内存。
`cat` / `read` 的输出就是全文本身，仍是整份读取 + `--max-bytes`。

**tail -f（0.99）**：`tail -f 文件`（或 `--follow` / `-5f` / `-f5`）先打末
N 行（默认 10，`-n 0` 只看新增），然后 0.2s 轮询跟随新增内容，**Ctrl-C
停止跟随**——只是停跟随，不中断会话、不重启引擎（my / our 原样保留）。
只显示完整行（半行等补齐再显示）；文件被截断 / 轮转替换后从新内容继续，
文件消失会等它回来。跟随的行实时显示，格子结果只有一行停止摘要。
`head -f` 不支持（指路 `tail -f`）。跟随循环跑在持有真终端的父进程里，
Windows 同样可用。

### 其他日常命令

| 命令 | 说明 |
|---|---|
| `clear` | 清屏；非 TTY 无控制码 |
| `history` | 本会话命令行 |
| `export KEY=VALUE...` | 写会话 env |
| `unset KEY...` | 删会话 env |
| `help [cmd]` / `help --find TEXT` | 帮助 / 搜索 usage |
| `doc <名字>` / `doc dsl [过滤]` / `doc cmd <命令>` | DSL 函数/类用法（签名/参数/返回/示例）→ Shell 命令 usage → 类型/例程内省（`WHY` / 签名 / 方法）；零 EVAL |
| `log [start [路径]\|stop\|show]` | 会话日志：逐格记录输入与结果，纯文本 |
| `jobs` | 后台任务表 |
| `open [--raw] [--external] 文件` | JSON/CSV/Arrow → Table；Parquet 需 `--external` |
| `explore [路径]` | 结构化浏览；无参数看上一格（引擎侧不分页，见 §7） |
| `describe [表名]` | 列摘要 Table；无参数摘要上一格 Table，表名需 `open-db(...)` |
| `hint [输入行]` | 上下文提示；不带参数查上一格 |
| `paste` | 块输入：读 stdin 到一行为 `--`，整段源码当一个格（0.138） |
| `store [-r|-d|-l]` | 跨会话变量库：点名保存 / 读回 / 删除 / 列出（0.139） |
| `errors [short|full]` | 错误显示分级：默认一行给类型与位置，full 附回放帧（0.140） |
| `recall [n]` | 把历史第 n 条放回预填缓冲（只回显不执行；要重跑用 `rerun n`，0.140） |
| `plugin list\|load PATH\|unload NAME\|info NAME` | 本地 Raku 插件（默认关闭，见下文） |
| `set [-e\|+e]` / `set [-o\|+o] NAME` | strict / 选项（见 §3） |
| `alias` / `unalias` / `config` / `hook` | 见 §10 |

### 路径与展开

- 参数里的 `$NAME` 按会话 env 展开
- `~` 展开到 `$*HOME`
- **Windows**：默认允许访问所有盘符（`D:/`、`F:/`）；
  显式给 `Sys.new(:root(...))` 时只允许该 root 内，跨盘报 `X::Rakuish::Bound`
- glob 由命令自己展开；不经过 shell

### Windows 下中文输入 / 乱码（0.76.1 / ADR-0014）

中文环境的 Windows 控制台默认用 **936（GBK）** 码页，而 Rakudo 的控制台 I/O
按 UTF-8 解析。两者不一致时的表现很具体：

- 敲中文**没有回显**，回车也不生效（行编辑器在等一个永远凑不齐的 UTF-8 序列）；
- 输出里的中文变成 `鍘熺敓` 这类乱码。

`rakuish` 进入交互前会自动把**本控制台**的输入/输出码页切到 65001，退出时还原。
判断依据是「stdin 是终端」——所以管道和脚本不会去改你的终端设置。

排障：若仍然异常，先看一眼当前码页（在 cmd 或终端里敲 `chcp`）；正常应是
`65001`。若被别的工具改回去了，可先手动 `chcp 65001` 再启动。
真控制台的自动化自检：`python tools/tty-cjk-win.py`（Windows，4 项）。

### 格记录与导出：`cells`（0.115 / V-307）

```
cells                        # 列出本会话的格记录（编号 / 状态 / 耗时 / 输入）
cells --text sess.raku       # 导出可重放脚本：直接 rakuish 或 source 它
cells --json -               # 导出结构化记录到 stdout（给别的工具吃）
```

- 与 `history`（只有输入）、`log`（人读抄本，受 log 开关影响）不同，
  `cells` 是**记录**：输入 + 渲染文本 + 成败 + 耗时，上限 500 条。
- `--text` 每格补语句结束符、开头加 `no worries;` —— 补分号是因为 REPL 里
  一格是一次独立 EVAL（`1+1` 不用分号），拼成整份脚本就会「两个项连写」；
  `no worries` 是压掉脚本模式下裸表达式的 sink 警告。
- 两种重放都成立：`rakuish 导出文件`（脚本模式）与 `source 导出文件`（会话模式）。
- 列表的编号是**记录序号**，不是 `Out[n]`：失败的格不占 Out 号，两者会错开。

### 内省、目录栈与日志（0.75 / ADR-0012）

`doc` 是「看一眼」的命令，不是求值：

```
doc ls                  # 内置命令 → 直接给 usage()
doc Str                 # Raku 类型 → 类型名 / WHY / 方法列表
doc &say                # 例程 → 签名 / WHY
doc 1+1                 # 拒绝：不是标识符
```

它用 `::($name)` 查全局符号表，**不做 EVAL**，所以看不到跨格的 `my` / `our`
（那些在会话的 `LexState` 里）。这是刻意的能力边界：内省不该有执行副作用。

会话状态与重跑（0.108 / V-299）：

```
who                     # 变量名：$x  @rows  %cfg
who -l / whos           # 再加类型 / 大小，以及 sub / class / use 一览
$x?                     # 变量：类型 + 一行值摘要
@rows?                  # 容器：类型 + 项数
Box?                    # 本会话声明的 class：方法列表
ls?                     # 命令：等价 doc ls
rerun                   # 重跑上一条
rerun 3 / rerun -2      # 重跑 history 第 3 条 / 倒数第 2 条
forget $x               # 删除跨格变量（带不带 sigil 都行）
forget @rows %cfg       # 一次删多个
forget --all            # 清空全部变量（不动声明 / Out / 历史）
```

`forget` 只删变量本身：声明（`@.decls`）、`Out`、历史、环境变量都不动。
如果被删变量还被 `sub` / `class` 源码引用，命令会提示「后续重放可能报未声明」；
需要时先 `repl.decls = ()`。删除后会强制折叠快照（`save-snapshot(:force)`），
重启会话不会把已删变量复活。

它们只读 `%STATE` / 声明缓存 / 历史，**不 EVAL、不占 `Out[n]`**（`Box?` 是
例外：为了拿到类型对象会把声明重放一次）。`rerun` 走真实求值，会产生新的
`Out[n]`，但 `rerun 3` 这一行本身不进历史 —— 和 `!-1` 一致。

`名字?` 的边界与 `doc` 相同：跨格 `use` 的模块、跨格声明的 sub 看不到内部
符号，会明确说明；`class` / `role` / `grammar` 例外，能列方法。

### 在会话里跑脚本：`source`（0.114 / V-306）

`source 文件 [参数...]` 把脚本喂给**当前会话**，不是新进程（`rakuish 文件`
才是一次性进程，跑完什么都不留）：

```
source lib.raku            # 装库：文件里的 sub / class / use / 顶层 my 留在会话里
source tool.raku 世界       # 带参数跑；文件有 sub MAIN 时按位置参数调用它
```

- **双向共享**：脚本能看到会话里已有的变量与声明；脚本声明的东西跑完也在。
- **参数**：进 `@*ARGS`，`$*PROGRAM` / `$*PROGRAM-NAME` 指向该文件；跑完还原。
  不给参数就只加载，**不调用 MAIN** —— `source lib.raku` 是「装库」不是「跑程序」。
- **记账**：脚本内部的行不占 `Out[n]` / `history` / `perf`（`source` 这一行自身
  记一条历史）。
- **错误**：按 `文件:行` 报出，某一行失败**不中止**后续行（与 shell 的 `source`
  一致）；文件结束时仍处于续行态会报「未闭合结构」。
- **`exit`**：脚本里的 `exit` / `exit 3` / `exit;` 就是退出会话（之前的输出照常
  返回），不会把引擎杀掉重来。
- **边界**：`source` 里的 `sub MAIN` 只按**位置参数**调用；会话里不做完整的
  RUN-MAIN 分派，因为 Rakudo 的用法错误分支会直接 `exit 2` —— 那会把引擎
  带走。需要命名参数 / 类型转换 / 多候选分派时，用 `rakuish run 文件 参数`
  （1.3.0 起脚本由独立 `raku` 子进程执行，有完整 MAIN 分派），或在会话里手动 `MAIN(...)`。

### 在会话里跑脚本：`run`（1.3.0）

`run 文件 [参数...]` 与 CLI 的 `rakuish run 文件` 同义：把脚本交给**独立
`raku` 子进程**执行，`use v6`、`=finish`、`$*PROGRAM`、`MAIN`、`exit` / 退出码
都由 Rakudo 原样处理，不污染当前会话的变量与格状态。输出以 `Rakuish::Result`
回显（批量收完再显示，交互式脚本的实时提示不会即时出现）。

```
run tool.raku 世界          # 一次性执行；sub MAIN 按完整语义分派
run('tool.raku', '世界')    # 函数形态；第一个参数是存在的脚本时才走 run 模式
```

`run(...)` 其余情形仍委派内建 `run`（`run 'ls', '-l'` 照旧返回 `Proc`）。

### 块输入：`paste`（0.138 / V-342）

粘一段带空行和缩进块的源码（`class` / `multi sub` / heredoc）时，逐行喂会话
会被续行状态机切碎，而且每行各占一条历史。`paste` 换一条路径：读 **stdin**
（不是行编辑器）直到某一行的内容恰为 `--`，把累积的整段文本当成**一个格**
交给 `eval-line`：

```
paste
class P {
    has $.x;
    method hi { "hi {$!x}" }
}

--
P.new(:x(9)).hi        # hi 9
```

- **一个格**：整段只产生一个 `Out[n]`、一条历史（内容是整段源码），`cells`
  里也是一条；同一格里的 `class` 声明照常留下，跨格可用。
- **结束**：`--` 独占一行（前后空白忽略）；管道里直接 EOF 也行（Ctrl-D）。
- **`--` 之后**：后面的行不吃掉，照常按命令 / 表达式解释 —— 可以 `--` 之后
  紧接着写要跑的代码（上面例子里那行就是这样）。
- **四种拒绝**：带参数（「不接受参数」）、空块（没读到任何内容）、源码不完整
  （`is-incomplete` 命中：括号 / quote / heredoc 没闭合）、引擎 / notebook 模式
  （stdin 是协议流不是键盘，明确报不可用）。
- **不改行编辑**：行编辑器仍按 ADR-0036 独占输入循环；`paste` 只在它交还
  输入权之后读 stdin，所以 TTY 与管道同语义。

### 跨会话变量库：`store`（0.139 / V-343）

会话快照（每格自动、按 cwd 分文件）管的是「崩溃后还能接着干」；`store` 管的是
「我只要这一个值，下个项目里也要用」。它把点名的变量写进
`$*HOME/.rakuish/store.json` 一份**跨目录共享**的库里：

```
my $x = 41
my @rows = 1..3
store $x @rows           # 保存；名字不带 sigil 时按 $ @ % & 找唯一匹配

store -l                 # 库里有什么（名字 / 类型 / 长度 / 保存时间）
store -r x               # 换个会话读回，读回的是真·会话变量
store -d $x              # 从库里删掉
store --clear            # 清空库
store -f other.json $x   # 换一个库文件（测试 / 分项目各一份）
```

- **存不下的会说明理由**：闭包、连接句柄 / 进程 / 锁、超过
  `RAKUISH_SNAPSHOT_MAX`（默认 1e6 字符）的超大值一律**拒绝并原文报出**
  原因。这一点与快照相反 —— 快照每格自动跑，只能标记失效；`store` 是你
  点了名，静默跳过等于下次 `store -r` 拿到个空值还以为是自己存的。
- **用户类实例也能跨会话**：值的 `.raku` 形如
  `Rakuish::REPL::Session::Pt.new(...)`，条目里因此连「重放它需要的声明」
  一起存；读回时先拼 prelude（本会话声明 + 条目声明）再求值，所以
  `my class Pt { … }` 只在旧会话里写过也能还原。
- **不是安全边界**：库里有值（可能有凭据），POSIX 上文件权限 600；
  它不加密，也不在用户间隔离。
- 后写覆盖先写；`-f` 只是换文件，不做迁移；不存语句格、`Out[n]`、`_`。

### 错误显示分级：`errors`（0.140 / V-344）

失败格的错误头一行现在说清是哪一层，默认不刷 backtrace：

```
say foo                  # 编译错误: Undeclared routine:
                         #     foo used at line 2
                         # （第 5 格）
say 1 / 0                # 运行错误: Attempt to divide 1 by zero …（第 4 格第 1 行）
sys.read('nope.txt')     # 被拒绝: 文件不存在: …（第 1 格第 1 行）

errors                   # 看当前分级（默认 short）
errors short             # 一行「类型: 消息（位置）」
errors full              # 同一行头 + 完整回放帧（等价 repl.trace = True）
```

- 三种类型的判据是异常类型，不是消息文本：`X::Comp` 族（含
  `X::Comp::AdHoc` / `X::Undeclared::Symbols` 之类的类名前缀兜底）= 编译错误；
  名字含 `X::Rakuish`（实际是 `Rakuish::Result::X::Rakuish::…`）= 被拒绝；
  其余 = 运行错误。
- **位置是「第 N 格第 M 行」**，不是文件名：格内代码经 `EVAL` 编译，
  帧名是 `EVAL_k`，行号按整段拼接源码算（wrapper + prelude + 本格），
  这里已经折算回你那一格的行号。折算到不了有效行（比如编译错误）时只报格号，
  不硬造行号。
- `full` 只是多给帧，不改任何协议字段：Notebook / 引擎前端看到的错误文本照旧。

### 单步调试：`debug`（1.16.0 / ADR-0081）

`tb` / `debug` 回放的是**已经结束**的那一格，进不去帧内。要逐行看脚本执行，
用带路径的 `debug`：

```
debug app.raku            # 在停点进入调试会话（MoarVM 调试服务器）
```

进入后是一个阻塞式提示 `(dbg)`，可用命令：

```
s / n / f / c             # 单步进入 / 跳过 / 返回 / 继续
b <行> / d <编号> / bl     # 设断点 / 删断点 / 列出断点
p <变量> / l              # 只看当前帧的词法变量（p 不求值表达式）
bt / ls / threads         # 调用栈 / 源码窗口 / 线程
h / q                     # 帮助 / 退出
```

- 空行重复上一条命令，EOF（Ctrl-D）等价 `q`。
- debuggee 是**独立进程**：主 REPL 与求值引擎不参与，脚本只看到
  `@*ARGS` 与 cwd，看不到会话里的变量、`use` 或闭包。
- `p` 只按名字读词法变量；`p $x + 1` 会明确报「只支持变量名」。
- 需要可选依赖 `MoarVM::Remote`（`zef install MoarVM::Remote`）；缺失时
  `debug <脚本>` 报不可用，不影响其它命令。
- 调试期间视为一条命令，结束不占 `Out[n]` / history；引擎 / notebook 模式
  没有可交互终端，直接拒绝。裸写 `debug` 仍等价 `tb`。

### grammar / regex 调试：`gprof` / `gdebug` / `rxdebug`（1.17.0 / ADR-0082）

单步调试看的是**普通代码**的执行；要看 regex / grammar 的匹配轨迹与规则开销，
用这三个命令。它们都在**独立子进程**里跑，不进主 REPL、也不复用单步调试内核：

```
gprof app.raku            # 跑脚本，结束时按 grammar / rule 打印 calls + 累计耗时 + 占比
gdebug app.raku           # 用 Grammar::Debugger 逐规则单步（回车单步，q 退出）
rxdebug '\d+' 'a1b2'      # 用 Grammar::Tracer 看一条正则的匹配轨迹，最后给 MATCH / NO MATCH
```

- `gprof` 同时预载 `Grammar::Profiler::Simple` 与报告模块；记的是**累计耗时**，
  嵌套规则的耗时会被重复计入，看相对占比而不是绝对和。
- `gdebug` 里父进程只把你的输入行转发给子进程：回车单步，`q` / `quit` 或
  Ctrl-D 结束；子进程退出后自动回到会话。
- `rxdebug` 把正则包成 `token TOP { <你的正则> }` 做整段匹配，临时脚本放
  `$*TMPDIR`，跑完即删。它匹配的是整段文本，不是搜索子串。
- 子进程的 cwd 跟随会话 `cd`；脚本仍只看到 `@*ARGS` 与会话 cwd，看不到会话变量。
- 需要可选依赖：`gprof` → `Grammar::Profiler::Simple`，`gdebug` →
  `Grammar::Debugger`，`rxdebug` → `Grammar::Tracer`（如 `zef install Grammar::Tracer`）。
  缺哪个只影响那一个命令，并会提示安装。
- 与 `debug` 一样，命令结束不占 `Out[n]` / history；引擎 / notebook 模式
  没有可交互终端，直接拒绝。

### 分屏调试界面（1.18.0 / ADR-0083）

装了 [`Anolis`](https://raku.land/zef:japhb/Anolis) 并在真终端里运行时，
`debug <脚本>` 会自动切到分屏界面：

```
┌ debug · app.raku:12 · 线程 1 · 命中 breakpoint #1 ─────────────┐
│   9  my $total = 0;                    │ 断点                    │
│  10  for @items -> $x {                │ 1. app.raku:12          │
│  11      $total += $x;                 │                         │
│> 12      say $total;                   │ 调用栈                  │
│  13  }                                 │ #0 main app.raku:12     │
│                                        │                         │
│                                        │ 变量                    │
│                                        │ $total = 6              │
├────────────────────────────────────────┴─────────────────────────┤
│ 输出: 6                                                          │
│ s/n/f/c 单步 · b 断点 · p/l 变量 · bt 栈 · h 帮助 · q 退出        │
│ (dbg) _                                                          │
└──────────────────────────────────────────────────────────────────┘
```

- 左栏源码、右栏断点 / 调用栈 / 变量、底部程序输出与提示符；当前行用 `>`
  标记并反显。命令与 Plain 完全一致，`l` 之后变量区才有内容。
- `Anolis` 是**可选依赖**：`zef install Anolis` 启用分屏；不装就自动用文本
  调试，并提示安装方式。终端小于 60×14 或输出被重定向时也退回文本界面。
- 退出调试（`q` / EOF / 脚本结束）会恢复原终端内容与光标；调试中途出错也
  一样。若分屏显示有残留，检查终端是否支持 alt-screen，或卸载 `Anolis`。

### 把历史放回输入行：`recall`（0.140 / V-344）

```
recall                   # 上一条
recall 3                 # 第 3 条（编号同 history）
recall -1                # 最后一条
```

`recall` 与 `rerun` 编号相同但语义相反：它**不执行**，只把原文放进预填缓冲
（前端用 `take-prefill` 取走，取一次就清、且只活到下一格）并回显。要直接重跑用
`rerun n`。本机自带行编辑器没有预填 API，所以非交互模式会如实告诉你退路，
不会假装把代码塞进了输入行。

目录栈：

```
pushd src               # 压当前目录，切到 src
dirs                    # 0: /之前/目录 1: /当前/目录  (当前)
popd                    # 弹栈并切回
bookmark add proj       # 把当前目录存成书签 proj
bookmark go proj        # 跳过去（同样更新 cd - 的上一目录）
bookmark list / del proj
```

书签只活在本次会话；`cd -` 与目录栈共用同一个 `prev-cwd`，不会互相覆盖。

会话日志：

```
log start               # 默认写 ~/.rakuish-session.log
log start ./debug.log   # 指定路径
log show                # 看本次会话已记录的内容（不依赖文件）
log stop
```

日志**恒为纯文本**：TTY 下渲染结果带颜色，写文件前会剥掉 SGR；落盘经 `Sys`，
所以会话的 root 边界同样约束它。
- **不支持**：子 shell、heredoc、`&&` 的 shell 语义。
  管道 `|` 与重定向 `>` / `>>` / `<` / `2>` / `2>>` / `2>&1` 只属于 `!` 行
  （0.143 / 0.162），Shell 薄层本身不认识它们。

#### glob 模式语法（0.65）

`Sys.glob` / Raku `glob('...')` / `glob` 命令支持：

| 写法 | 含义 |
|---|---|
| `*` / `?` | 不跨 `/` 的通配；`?` 只匹配一个非分隔符字符 |
| `**/`、`foo/**/bar`、`foo/**` | 任意深度 |
| `[abc]` / `[a-z]` / `[!x]` | 字符集（范围与取反） |
| `{a,b}` / `{a,{b,c}}` | brace 展开，支持嵌套 |
| `\` + `* ? [ ] { } , \` | 按字面匹配，不当元字符 |
| 裸 `\` | 归一化为 `/`（Windows 路径兼容） |

```raku
glob('*.{txt,md}')        # txt / md 两类文件
glob('{a,{b,c}}.txt')     # a.txt / b.txt / c.txt
glob('\{a,b\}.txt')       # 名字就叫 {a,b}.txt 的文件
```

Shell 薄层（`ls` / `cat` / `rm` 等）的文件名参数**只展开 `* ?`**：含
`{ } [ ]` 的参数会交回 Raku 求值（`glob` 命令除外），且 `!split` 会把 `\`
当转义前缀吃掉。要用转义或嵌套 brace，请写 Raku `glob('...')`。

#### 本地 Raku 插件（0.66 / ADR-0003）

插件就是一个本地 Raku 文件，最后一个表达式求值为 `Command` 对象（或
`List[Command]`）。**加载即执行本地 Raku 代码**，等同 `use` 一个本地模块，
所以默认关闭、只加载你信任的文件。

```text
config set plugins on
plugin load ./mytools.rakumod
plugin list
plugin info mytools.rakumod
plugin unload mytools.rakumod
```

```raku
# mytools.rakumod —— 注意 Result / BuiltinCommand 是模块导出的短名
use Rakuish::Command;
use Rakuish::Result;
BuiltinCommand.new(
    :cmd-name<hello>, :summary('示例插件'),
    :handler(-> $sys, |args { Result.new(:ok, :out('hello')) })
)
```

- 路径先经 `Sys.resolve` 做 root 校验，源码经 `Sys.read`，扩展名限
  `.rakumod` / `.raku`；不自动扫描目录、不联网、不持久化、不开机加载。
- 注册进会话 `CommandRegistry`：`registry.names` / `help()` /
  `cmd('hello', ...)` 可见；**不进** Shell 薄层的文本命令表。
- 与内建或其它插件重名返回 409；`unload` 只移除自己注册的命令。
- 插件的 `run($sys, ...)` 拿到会话 `Sys`，必须经它做文件 / 进程操作。
- 插件只在本机加载（0.81.0 起没有 Agent 线）。

---

## 5. Raku 表达式与外部命令

### 外部命令

```raku
sys.exec('git', 'status', '--short');
```

或 REPL 便捷写法：

```text
! git status --short
```

argv-only：

- 参数原样传入，不解释 `$()`、反引号、`>`、`*`、`&&`；`|` 只在**顶层、
  引号外**作为管道分隔符（0.143 / V-347，见下节「管道」）
- 启动失败 `127`、超时 `124`、取消 `137`
- `Result` 永不抛，失败看 `ok/code/err`
- **不做 shell 查找，也不认内置命令别名**：`! cat a.txt` 要求 PATH 里真有
  `cat.exe`（Windows 默认没有，只有 Git Bash 的 `usr/bin` 才带）——缺了就是
  `127`。日常文件操作不用 `!`：`echo hi`、`cat a.txt`、`ls` 这些**不带 `!`**
  的写法走 Shell 薄层，是 Rakuish 自己实现的内置命令，不依赖系统里有没有
  同名 exe。
- **Windows 的 cmd 内建例外（0.130 / ADR-0049 / V-332）**：`echo` / `dir` /
  `type` / `set` 等是 cmd.exe 内建，磁盘上没有同名 exe。`!` 会按**固定白名单**
  回落到 `cmd.exe /d /c`，参数逐个 `^` 转义——`&` / `>` 仍是字面参数、
  `%VAR%` 不展开（`|` 在顶层已按管道切段）。不在白名单里的名字仍按原生规则失败（`127`）；
  `Sys.exec` / 脚本里的 `exec` 不加这层；`! --tty` 单命令也不经过它
  （`! --tty a | b` 的每段要经过，0.144）。

### 管道（0.143 / V-347 / ADR-0056；交互式 0.144 / V-348；透传 0.145 / V-349）

`!` 行支持**顶层单个** `|`，把前一条的 stdout 接到后一条的 stdin：

```text
! dir | findstr lib
! echo hi | findstr h | findstr h
```

- 只切**引号外**的 `|`；`! echo "a|b"` 是一个参数。
- stderr **不改道**：各段自己收，结束后按段序拼接进 `Result.err`，
  不混进 stdout。
- 退出码取**末段**（不做 `pipefail`）；每段的码在
  `Result.value<stages>`，整体标 `value<pipeline> = True`。
- 只是进程串联，**不是 shell**：`||`、`>`、`&&`、`;`、`$()`、glob、
  变量展开都不支持（V-901）；`||` 会报「管道里有空段」而不是猜。
- 与 `--tty` 的关系（0.144）：**单命令** `--tty` 仍是 TTY 直通（输出不捕获、
  无超时）；`--tty` **加管道**改走父进程执行（见下）。
- 段间是引擎内的流式泵（写一块读一块，有背压），大输出不会整份进内存；
  下游提前关 stdin（`head` 那类）时上游立刻停喂，不会挂死。
- 普通（无 `--tty`）管道的 stdin 是引擎协议流，**不能**边打字边过滤：
  `! cat | wc -l` 这种要显式写 `! --tty cat | wc -l`。

**交互式管道（0.144 / V-348）**：`! --tty a | b` 把整条管道交给**父进程**执行
—— 只有父进程的 stdin 是真终端，首段才能边读键盘边往管道里写。

```text
! --tty more | findstr hello
```

- 仅第 0 段继承终端 stdin；段间仍是同一套 Channel 泵。
- 末段输出照常**捕获**进 `Result`（`Out[n]` / `_` 可用），不是直通；v1 不做
  父→引擎的块流式。
- 交互式管道固定**无超时**（`--timeout-ms` 在 `--tty` 下无效）。
- stdin 不是 TTY、或没有父进程执行器（如 notebook）→ `code=127`，**绝不**
  回退引擎内（第 0 段会吃掉协议 stdin）。
- Ctrl-C：POSIX 下整组子进程与父同 pgid，由终端直接收信号；Windows 下父侧
  收养整组 Job 并 terminate。引擎不重启，最终 `code=130`。

**透传与 `--pipefail` / `--stdin`（0.145 / V-349 / ADR-0059）**：`--pipe`
（`-P`）让末段输出**不捕获**、逐块直写终端，解决捕获模型的三个硬限制
（1 MiB 截断、`raw-out` 无条件累积、30 s 误杀长任务）。

```text
! --pipe make                        # 输出直接漏到终端，不截断不累积
! -P git log --oneline | head -n 20  # 末段直写；head 退出后上游即停
! --pipefail a | b | c               # 退出码取最右非零段
! --stdin input.txt wc -l            # 首段 stdin 从文件流式接入
```

- `--pipe` 下 `Result.out` / `.err` 为空串、`streamed=True`（结束不重放）；
  `ok` / `code` / `value<stages>` 照旧。启动失败是例外，`err` 保留。
- 与 `--capture` **互斥**：同时写直接 `127`（透传就是不捕获）。
- 默认**不设总超时**；显式 `--timeout-ms N` 仍生效（`0` 也是不超时）。
- `--pipefail` 取**最右**非零段，捕获式管道同样可用；超时 `124` / 取消 `137` /
  启动失败 `127` 优先于段码。
- `--stdin FILE` 的路径按会话 root 解析成绝对路径，16 KiB 分块 + 背压读取；
  缺参 / 路径无效 / 文件不存在 → `127`。
- 交互式 REPL 里这条路径由**父进程**执行（引擎 stdout 是协议流）；`-e`、
  脚本、stdin 管道在本进程执行。
- **边界**：这是数据层透传，子进程 stdout 仍是管道（`isatty=0`），颜色 / 进度条 /
  TUI 仍不成立；要真终端语义请用 `! --tty`（两者目的不同）。

### 输出流式与超时（0.90 / ADR-0024）

交互式 REPL 里 `!` 是**边跑边出**：引擎把 stdout / stderr 分块经协议
送回，父进程立刻写终端。管道 / 脚本 / `-e` 仍保持「收完再显示」，
`Result.out` 契约不变。

```text
! --capture make             # 强制收完再显示
! --timeout-ms 300000 make   # 本次 5 分钟；0 = 不超时
! --no-timeout make          # 等价于 --timeout-ms 0
! -- make --version          # -- 之后全部是字面 argv
```

- 元选项与 `--tty` 同层，只解析开头的 token；子进程仍只收到 argv 数组。
- 非数字 / 负数 / 缺参数明确报 `code=127`，不静默回落到默认。
- 流式完成时 `Result.streamed=True`，输出不会在结束时重放；
  启动失败（没有任何块）仍保留 `err` 文本。
- 子进程 stdout 仍是**管道**，不是终端：`git` 不会自动上色、进度条可能
  退化成整块输出；需要 TTY 语义请用 `! --tty`。
- 捕获上限仍是 1 MiB（`max-bytes`）；流式不放大它，也不承诺无限内存。

### 交互式子进程（0.70 / ADR-0007）

默认 `!` 会捕获输出并在 30s 后超时（终端里同时流式显示）；跑 `raku` /
`python` / 编辑器这类「自己不结束」的程序仍会被杀成 `code=124`。
显式请求 TTY 直通：

```text
! --tty raku                  # 也可写 ! -t raku
! -- --tty foo                  # -- 之后 --tty 只是普通 argv
```

```raku
tty-exec('raku');             # Raku 原生入口，表达式里可用
```

- stdin / stdout / stderr 直接绑定当前 TTY，子进程输出**实时可见**；
- **没有超时**，由子进程的 `exit` / Ctrl-C 决定何时回来。0.73.0 起在 POSIX
  上做**进程组交接**：子进程自成一组并成为终端前台，Ctrl-C 由终端驱动直接
  投给它，父进程根本收不到（V-175 / [ADR-0010](ADR-0010-job-control-feasibility.md)）。
  之前的「父进程临时吞 SIGINT」只保留在 spawn 与切前台之间的微秒级窗口，
  Windows 与降级路径仍走那套。0.72.3 用真 PTY 回归钉住的契约不变：
  子进程退出、宿主存活、下一格仍可输入求值、之后 Ctrl-C 仍是输入中断
  （V-173 / [ADR-0009](ADR-0009-tty-exec-sigint-contract.md)）；
- **Windows / 降级路径（0.101.4 / V-289）**：没有进程组交接时，Ctrl-C 会
  同时到达前台子进程、宿主与引擎。归属现在是明确的：子进程退出、宿主重画
  prompt、**引擎保持存活**。早期版本会把引擎当「中断求值」直接 SIGKILL，
  随后打印「引擎进程已退出 → 重启」，并可能留下光标错位 / 回车无响应的
  终端（只能关窗口）。现在直通期间 Ctrl-C 一律归属前台子进程；
- 进程组交接带来的实际差别：子进程执行 `kill(0, SIGTERM)`（对自己所在
  进程组发信号，现实中清理进程组的工具会这么做）**不再打死宿主 REPL**；
  `Result.value<job-control>` / `<fg-restored>` / `<pgid>` 可查。
  `cwd` 与当前目录不同时依赖 `posix_spawn_file_actions_addchdir_np`
  （glibc ≥ 2.29 / macOS 10.15+），缺失则降级回同组语义并标
  `job-control=False` + `job-control-reason`；
- 0.72.4 起，交接前保存宿主 termios，子进程退出（含非零 / 被信号打断）后
  自动恢复，子进程留下的 raw mode 不会固化到下一轮 prompt；
  `Result.value<termios-restored>` 标记成败（V-174 / ADR-0009 §0）；
  Windows 用 `GetConsoleMode` / `SetConsoleMode`，0.72.5 已在真 ConPTY 与
  conhost 下实测（`503 → 1008 → 503`），见 `tools/tty-termios-win.py`；
- 结束后给一行交接摘要（`↩ exe 已退出 · code=N · 耗时`），然后回到 Rakuish；
- 子进程输出**不进** `_` / `Out[n]`，`Result.value` 只有退出码 / 耗时 / exe / argv；
- `cwd` 仍过 `Sys.resolve` root 校验，`env` 仍是会话属性；
- 非 TTY（管道 / 脚本）明确报错 `code=127`，提示改用 `exec(...)`；
- 普通 `!` 超时（`code=124`）时 hints 会提示改用 `tty-exec(...)`。

### Windows 的孤儿进程：Job Object（0.117 / V-309）

Windows 没有 POSIX 进程组，也没有「父进程死了孩子跟着死」。引擎被 Ctrl-C 杀掉
或崩溃重启时，它启动的命令行进程原本会变成孤儿，谁都不收。

现在引擎一起床就被放进一个 **Job Object**（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`）：

- 引擎 spawn 的前台命令、命令再 spawn 的孙进程**自动继承** job 归属；
- Ctrl-C 中断 / `restart` / `shutdown` 都走 `TerminateJobObject`，整棵子树一起收；
- Rakuish 自己退出时句柄自动关闭，job 里的进程跟着结束——不留孤儿。

这跟 fg/bg 无关（那是另一条 POSIX-only 的线），纯粹是回收。非 Windows、
32 位 Rakudo 或建 job 失败时自动降级成旧行为（只 kill 引擎进程），不影响启动。
`Eval::Client.job-active` 可以看当前是否启用了 job。

顺带更正一条旧结论：ADR-0010 原来写「Windows 上 Ctrl 事件不能投递给进程组」，
实测只有 `CTRL_C_EVENT` 成立——`CTRL_BREAK_EVENT` 定向投递是**可以**的，
语义接近 SIGQUIT（默认终止、装 handler 可拦截）。但它换不来前台组与挂起，
所以 job control 依然只在 POSIX 上成立。窗口大小变化仍按格轮询，不做
`WINDOW_BUFFER_SIZE_EVENT` 常驻监听（会和 Ctrl-C 抢 console 输入队列）。

不做自动探测：只有你显式写了 `--tty` / `tty-exec` 才走直通。
边界见 §12 与 [ADR-0007](ADR-0007-tty-passthrough.md)。

### PTY 捕获（0.72 / 0.72.2，SPEC V-170 / V-172）

`tty-exec` 是“把当前终端借给子进程”，不捕获输出。需要“子进程看到 TTY，
但父进程拿回输出、超时、取消”时用 PTY：

```raku
my $r = pty-exec('python', '-c', 'print("hello")',
                 :timeout-ms(5_000), :cols(100), :rows(30));
$r.out;       # 捕获的 stdout（stderr 已按 PTY 语义合流）
$r.code;      # 124 = 超时；0 = 正常
$r.value<pty>; # True
```

```text
pty-exec('cmd', '/c', 'echo hi')   # DSL / 表达式里可用
```

- 分配 `Proc::Async` 的 `:pty(:cols,:rows)`；**需要 Rakudo ≥ 2025.12**。
  0.72.2 起先用版本 + isatty 探针双检，不支持时直接返回 `code=127`
  （`value<pty>/<tty>` 为 `False`），不会静默把普通管道当 PTY 用；
- 默认剥离 ANSI / OSC / 非换行控制字符，保留文本与换行；
  `max-bytes` 限制的是**剥离后文本**的字节数（0.72.2 起先剥离再截断，
  控制序列不占配额、不会留半截 `ESC[` 残片）；
- `timeout-ms` 到点 kill，`code=124`；
- `Result.value` 带 `pty-capable` / `stderr-merged` / `stdin-unavailable` /
  `strip-ansi`：PTY 下 stderr 与 stdout 合流，`err` 恒为空不是遗漏；
- **当前不提供 stdin 写入**：Rakudo 的 `Proc::Async :pty` 没有可靠 stdin
  通道；拿它跑 `raku` 这类需要键盘的 REPL 会一直等到超时（`code=124`），
  那种场景请用 `tty-exec` / `! --tty`；
- **Windows ConPTY 大输出可能丢尾部 chunk**（驱动层行为，Linux 未复现）；
  需要逐字节完整输出时让子进程写文件再读，见
  [AUDIT-FIXES-0.72.2](AUDIT-FIXES-0.72.2.md) §3；
- 需要**交互**而非捕获时用 `tty-exec`（§5.2），别用 `pty-exec` 硬撑。

### 方法链

```raku
my $t = ls-table('.');
$t.where({ .<type> eq 'file' })
  .select('name', 'size')
  .sort-by('size', :reverse)
  .first(10)
  .to-text;
```

### `cmd` 桥

只在 REPL / 绑定 Session 的上下文可用：

```raku
my $t = cmd('ls --json .');
$t.where({ .<type> eq 'file' }).elems;
```

`cmd` 失败抛 `X::Rakuish::CommandFailed`；`cmd-result` 返回完整 `Result`。

### `==>` 的边界

`==>` 是 Raku feed 操作符，只接**例程调用**，左值作为最后一个参数；
它不能写 `.where(...)`。多参数 Table 操作继续用方法链。

```raku
sub files($t) { $t.where({ .<type> eq 'file' }) }
cmd('ls --json .') ==> files();
```

流也一样：`sub only-raku($s) { $s.where({ .<line> ~~ /\.raku$/ }) }`，
`stream($r) ==> only-raku()` 合法；`... ==> .table` **不合法**（右边必须是例程调用），
所以 feed 之后仍要回到方法链。

1.48.0 起，`A ==> B ==> sort.say` 这类「右端是例程名 + 方法调用」的形态会被 Rakuish
在求值前改写为 `(A ==> B ==> sort).say` —— 整条链括起来、方法挂到链的结果上
（意图是「喂进 sort 后再对结果调 `.say`」）。只改写**最后一个顶层 `==>` 右端是
裸例程名 + `.方法`** 的安全形态；`==> .table`（右端就是方法）、`==> @x.push`
（变量方法）、赋值前缀、顶层分号、`<==`、heredoc 内文本仍保持原编译错误，
未改写且命中该错误的形态会附一条括法提示。

---

## 6. 脚本与 DSL

```raku
#!/usr/bin/env rakuish
use Rakuish::DSL;

for ls('.', :recursive).grep(*.extension eq 'rakumod') -> $f {
    my $text = read($f);
    write($f, $text.subst(/TODO/, 'DONE'), :atomic);
}
```

### DSL 导出

`Rakuish::DSL` 共导出 **57** 个名字（50 个 sub + 7 个显示包装类）。
完整签名、参数、返回与示例见 §15「DSL API 完整参考」；命令行也可查同一份目录：

```bash
rakuish doc dsl        # 按分类列出全部导出
rakuish doc seek       # 单个函数/类的完整说明
rakuish doc cmd read   # 同名 Shell 命令用法
```

分类速览：会话与内省（4）、文件与目录（15）、进程与作业（9）、
会话状态与工具（10）、数据、SQL 与图表（8）、并行、计时与显示（11）。

### 事务 / 并行

```raku
my $db = open-db(':memory:', :!read-only);
$db.begin;
$db.execute('insert into t values (?)', 1);
$db.commit;

my @sizes = peach(ls('docs'), { .s }, :degree(4));
```

---

## 7. 结构化数据

### Table

```raku
my $t = ls-table('.');          # name/type/size/modified/path
$t.where({ .<type> eq 'file' });
$t.get('name');
$t.select('name', 'size');
$t.sort-by('size', :reverse);
$t.first(10);
$t.limit(10).offset(5);
$t.distinct('type');
$t.join($other, :on<name>);
$t.count;
$t.sum('size');
$t.mean('size');
$t.to-text;
$t.to-json;
$t.to-markdown;
```

**从内存数据建表**：DSL 只导出 `ls-table`（列目录）和 `open-data`（读文件），
**没有 `table()` 函数**；手写数据要先 `use Rakuish::Data::Table`，用
`from-rows` 把 Hash / Pair 列表归一化成行：

```raku
use Rakuish::Data::Table;
my $t = Rakuish::Data::Table.from-rows(
    [{ name => 'a', size => 1 }, { name => 'b', size => 2 }]);
$t.elems;    # 2
```

注意 `Table.new(:rows(...))` 直接收的是**已归一化**的行，传位置列表
（`:rows((1, 'x'), (2, 'y'))`）会得到 0 行且无报错——手写数据一律走
`from-rows`。

类型：

`int / num / str / bool / datetime / list / map / any`

```raku
$t.column-type('size');   # int
$t.schema.to-text;        # name/type/nullable
```

### `chart` 命令（1.7.0 / V-400；内存值 1.8.0 / V-401；终端文本图 1.9.0 / V-402；后端选路 1.10.0 / V-403）

`chart` 把表格文件渲染成自包含 HTML（内联 SVG），并用系统默认浏览器打开。
它属于 Shell 薄层，登记在 `COMMAND-GROUPS<shell>`，`help chart` 可查。

```raku
chart sales.csv
chart --type line   --x month --y amount sales.csv
chart --type scatter --x height --y weight people.csv
chart --type hist   --y amount --bins 20 sales.csv
chart --type bar --x region --y amount --title "各地区销售额" --out out/sales.html sales.csv
chart --no-open sales.csv                  # 只生成文件（测试 / 无头 / CI）
chart --text sales.csv                     # 终端 ASCII 图，不落盘、不开浏览器
chart --format text --type hist --y amount sales.csv
chart --to svg sales.csv                   # 独立 SVG（native，零依赖）
chart --to png --backend py sales.csv      # matplotlib（可选依赖）
chart --to dumb sales.csv                  # 终端图：quickcharts → terminal → gnuplot → plotext
chart --to dumb --backend plotext sales.csv  # Python plotext（可选依赖）
```

| 选项 | 说明 |
|---|---|
| `--type` | `bar`（默认）/ `line` / `scatter` / `hist` |
| `--x` / `--y` | 列名；省略时 `y` 取第一个 `int` / `num` 列，`x` 取第一个非数值列（没有就用行号） |
| `--title` | 标题（默认取 `y` 列名） |
| `--out` | 输出路径（默认 `.rakuish-charts/chart-<时间戳>-<pid>-<token>.html`；text 模式忽略） |
| `--no-open` | 只生成文件，不拉起浏览器 |
| `--bins` | 直方图分箱数（默认 10；text 模式的 hist 由 Text::Plot 自动分箱，不接此选项） |
| `--limit` | 只读前 N 行 |
| `--text` | 等价 `--format text`：在终端打印 ASCII 图，不落盘、不开浏览器 |
| `--format` / `--to` | `text` / `html`（默认）/ `svg` / `png` / `dumb`；`--format` 是 `--to` 的别名 |
| `--backend` | `auto`（默认）/ `native` / `gnuplot` / `py` / `terminal` / `plotext` / `quickcharts`；显式不可用或格式不支持时直接报错 |

**1.14.0**：`chart` / `chart-run` / `chart-text-run` 也接受 `Duckula::Frame`。
x / y 按 dtype 选，只把需要的列和 `LIMIT` 下推给 DuckDB（显式 `:limit` 优先，
否则默认上限 50,000 行）；没有数值 dtype 时取前 5,000 行按值探测。

规则：

- 只接受 `.csv` / 表格 `.json`；非 `Table` 结果直接报错。`--limit` 在加载时
  截断（CSV / Parquet 与 `open` 同一条路）。
- 非数值单元格逐行跳过；成功输出里会给出数据点数、跳过数与截断提示。
- 输出经 `Sys.write` 走会话 cwd 的 root 沙箱，默认落在 `.rakuish-charts/`
  且自动建目录。
- 浏览器启动失败**不会**让命令失败：文件已经写好，路径照常返回。
- 渲染层是 [`Rakuish::Chart`](../lib/Rakuish/Chart.rakumod) 的纯函数
  `chart-html` / `chart-svg`；**HTML 路径**不新增 `JavaScript::D3`、
  `Text::Plot` 或 Python 依赖，离线环境同样可用。需要嵌入 notebook 时可直接
  `display(HTML.new(chart-svg(...)))`。只有 `--text` 才按需加载 `Text::Plot`
  （可选依赖，缺失时报 `zef install Text::Plot`）。
- 后端选路（1.10.0 / V-403，1.11.0 / V-404，1.13.0 / V-405）：`native` 支持
  html / svg；`gnuplot` 支持 png / svg / dumb；`py`（matplotlib）支持 png / svg；
  `terminal`（纯 Raku，Text::Plot）与 `plotext`（Python plotext）都只出 dumb；
  `quickcharts`（Terminal::QuickCharts）只做 bar / hist 的 dumb 真柱状图。
  gnuplot / matplotlib / Text::Plot / plotext / Terminal::QuickCharts 都是
  **运行期探测**，不写进 `META6.json` 的 `depends`；显式 `--backend` 不可用或
  格式不支持时直接报错，**绝不静默换后端**。`dumb` 直接打印终端图，不落盘、
  不开浏览器；auto 的优先顺序是 `quickcharts`（85）→ `terminal`（80）→
  `gnuplot`（50）→ `plotext`（45）。

#### 内存值：`chart($data)`（1.8.0 / V-401）

表达式形态与 Shell 命令共用 `Rakuish::Chart::chart-run`，列选择、归一化与
错误文案不会各写一套。`x` / `y` 都可省略：

```raku
my $t = open-data('sales.csv');
chart($t);                                        # Table：自动选列
chart([{name => 'a', n => 3}, {name => 'b', n => 5}]);  # 行数组
chart({ month => [1, 2, 3], amount => [10, 20, 30] });  # 列式 Hash（等长）
chart({ apple => 3, pear => 5 });                 # 单层 Hash：键当分类
chart([3, 5, 4]);                                 # 数值数组：x = 行号
chart($t, :type<line>, :x<month>, :y<amount>, :no-open);
```

| 输入 | 规则 |
|---|---|
| `Table` | 列 = `columns()`，行 = `rows()` |
| 行数组 `[{...}, ...]` | 列取所有 Hash 键的并集（排序），缺键行按空值处理 |
| 列式 Hash `{ a => [...] }` | 各列必须等长；空列报错；转成行后同 Table |
| 单层 Hash `{ 键 => 数值 }` | 键当分类标签，值必须可转数值，否则报错并列出键 |
| 纯数值数组 | `x` = 行号，非数值项跳过并计数；Hash / 标量混排报错 |

自动推断：`y` 取第一个严格数值列，没有则取第一个「含数值」列；`x` 取第一个
非数值列，没有就用行号；`scatter` 省略 `x` 时优先取第二个数值列。

选项与 Shell 一一对应：`:$type`、`:$x`、`:$y`、`:$title`、`:$out`、
`:no-open`、`:$bins`、`:$limit`。返回 HTML 的路径字符串；失败抛
`X::Rakuish::Data`，浏览器启动失败只 `warn` 不影响文件。

> `chart $t`（无括号）在 REPL 里会被 Shell 当成文件名；内存值请写
> `chart($t)`。`chart` 命令只认 `$NAME` 环境变量展开，不会拿到会话变量。

#### 终端文本图：`--text` / `chart($t, :text)`（1.9.0 / V-402）

`--text`（或 `--format text`）复用同一套归一化与列推断，只是把渲染换成
`Text::Plot`，直接在终端打印 ASCII 图；**不落盘、不开浏览器**。

```raku
chart --text sales.csv
chart --format text --type line --x month --y amount sales.csv
chart($t, :text);                                   # DSL：返回 ASCII 字符串
chart([3, 5, 4], :text, :type<hist>);               # 直方图（自动分箱）
```

- `hist` 用 `text-histogram`（自动分箱，不接 `--bins`）；`bar` / `line` /
  `scatter` 统一用 `text-list-plot`（点图），非数值 x 轴退化为行号 1..n，
  仍标注原 x 列名。
- `Text::Plot` 是**运行期可选依赖**，只在 text 模式动态加载；缺失时返回
  `需要 Text::Plot 模块：zef install Text::Plot`，不影响 HTML 路径与安装。
- DSL 形态 `chart($data, :text)` 返回 `Str`，不写文件；其余选项语义与 HTML 路径一致。

### 结构化管道（0.91 / ADR-0026）

`Table` 是急值，`Cursor` 只从数据库来；两者都不接「`!` 的输出」。`stream` 是
缺的那一节：**惰性记录流**。它不引入新语法，就是方法链。

```raku
# 文本 → 记录 → 过滤 → 表格
stream(cmd-result('! find . -name "*.raku"'))
    .where({ .<line> ~~ /Result/ })
    .limit(5)
    .table;

# CSV → 分组计数
stream('region,amount' ~ "\n" ~ 'east,10' ~ "\n" ~ 'west,20', :format<csv>)
    .count-by('region');
```

入口：

| 传什么 | 得到什么 |
|---|---|
| `Str` / `IO::Path` | 按 `:format<lines\|csv\|tsv\|json\|jsonl\|pattern>` 解析；默认 `lines` |
| `Result`（`!` 的产物） | 按行；**失败的 Result 直接抛**，不会被当成空数据 |
| `Table` / `Cursor` | 逐行；Cursor 是真惰性，但只能读一次 |
| `Duckula::Frame` | 按 `LIMIT/OFFSET` 分批查询（默认 10,000 行 / 批），内存只与单批相关 |
| `List` / `Hash` | 直接展开 |

```text
! find . -name '*.raku'    → 文本
stream(cmd-result('! ...')) → 记录（n / line 两列）
```

**性能与排错（0.106.0）**：

- 列名写错时（例如 `.<2>` 而实际列叫 `val`），`where` 谓词原本会为每行
  打一条 `Use of uninitialized value` 到 stderr——20 万行就是 20 万条，
  实测把 5 秒的过滤拖成 77 秒。现在只给一次提示并抑制后续同类警告；
  提示会给出 `.columns` 核对列名的出路。**你自己写的 `warn` 不受影响**。
- 来源已知行数时（文本 / CSV / Table / List），`count` 直接返回，
  `limit` / `skip` 也能推算；派生阶段（如 `where` 之后）仍按真实消费计数。
- CSV 无引号行走行级切分，含引号（可跨行）的行仍走原状态机；BOM、
  CRLF、双写引号、字段内逗号/换行与行尾空字段语义不变。

阶段与惰性：

| 阶段 | 惰性 | 说明 |
|---|---|---|
| `.where({...})` | 是 | `$_` 是行 Hash |
| `.select('a','b')` / `.drop('c')` | 是 | 列裁剪 |
| `.map({...})` / `.add-column('x', {...})` | 是 | 返回非 Hash 时包成 `value` 列 |
| `.limit(n)` / `.skip(n)` | 是 | 上游只被拉需要的行数（`t/46` 用计数器守） |
| `.sort-by('col', ...)` | **否** | 多列时从左到右主 → 次；排序要看完 |
| `.unique` / `.count-by('col')` / `.group-by('col')` | **否** | 去重 / 分组要看完 |

出口：

```raku
$s.table;  $s.text;  $s.json;  $s.csv;
$s.lines;            # 默认 line 列；没有就取第一列
$s.count;  $s.sum('amount');  $s.mean('amount');  $s.min('amount');  $s.max('amount');
$s.each({ .say });   # 返回处理行数
```

**把记录喂回子进程**（shell 管道的另一半，`!` 单独做不到）：

```raku
stream('a,b' ~ "\n" ~ '1,2', :format<csv>)
    .exec('wc', '-l', :format<csv>);     # 走会话 Sys，不是另起一套进程

stream(cmd-result('! find . -name "*.rakumod"'))   # 20 万行也不怕
    .exec('head', '-1');                           # 子进程只读一行就停
```

`.exec` 的 `:format` 是写给子进程的格式（`lines` / `csv` / `tsv` / `json`，
别的值明确报错）；返回 `Result`，可以再 `stream(...)` 接着用。

**stdin 是流式写的**（0.93 / ADR-0028）：上游惰性，下游也惰性 —— 子进程读多快，
生成器就出多快，不会先把整份数据拼成字符串。`head -1` / `grep -q` 提前退出时
上游**立刻停**（`Result.value<in-early>`），不是白算完整条流。

两条必须知道的差别：

- `:format<json>` 是**紧凑**数组（`[{...},{...}]`），键序由 Hash 决定、不作承诺；
  `.json` 那个是缩进版。要字节完全一致就别走 json。
- 只流式**喂** stdin；子进程的输出仍然收完再给（要实时看输出用 `!`）。

**两条流对着看**（0.94 / ADR-0029）：

```raku
$logs.zip($marks);                       # 按位置配对，取较短的一条
$logs.zip($marks, :longest);             # 补齐到长的那个
$logs.join($names, :on<user_id>);        # 默认 left；右表是「字典」
$logs.join($names, :on<user_id>, :how<inner>);   # inner / left / right / outer
$stream.tee('out.csv');                  # 边流边写一份 CSV，行照常往下走
```

三条代价必须知道：

- `join` 把**右表**建成哈希索引（右表必须物化），左表保持惰性。大表放左边、
  小表放右边；写反了会吃内存。
- 列名冲突时右列加 `_right` 后缀（`:suffix` 可改）；右表没有列元数据时，
  右列**统一**加后缀 —— 判断不了冲突，宁可多改也不让右值覆盖左值。
- `tee` 写多少取决于下游读多少。要「只写前 N 行」就把 `limit` 放在**上游**：
  `stream(...).limit(N).tee('x.csv')`，它会正常收尾并关文件；
  `tee(...).limit(N)` 会留下半截、尚未关闭的文件。

`tee` 不是 fan-out（不把一条流同时给两个消费者）：真要分流就先 `.table` 再各处理。

**按顺序收拢两条流**（0.95 / ADR-0030）：

```raku
$a.interleave($b);            # a1,b1,a2,b2…：默认吐完长侧，不丢记录
$a.interleave($b, :shortest); # 任一侧耗尽即停（对齐 zip 的默认取短）
$a.append($b);                # a 全部 + b 全部（Unix cat 对同构流）
```

两条都是**每行保持原样、不改列名**——它们不像 `zip` 那样把两行合成一行，
不存在「同一行里两列撞名」。所以：

- `interleave` 的列取两侧并集、保序、同名列**不改名**；任一侧列未知就留空
  让 `.table` 从实际行推断。
- `append` 的列**取左侧**（同构是契约），左侧未知才取右侧；故意不取并集——
  接错异构流时，并集会让结果看着有全部列、好像没事，沿用左列则让右侧多出的
  列显成缺值，一眼可见。
- `append` 完全惰性，左流读完之前**不碰**右流：`stream(...).append($b).limit(2)`
  不会消费 `$b` 的任何记录（一次性来源也不会因此被毁）。

四条边界：

- **一次性来源只能读一次**。Cursor / 子进程通道的流第二次取会报错（不是空流）；
  `Out[n]` 里存的流在展示时已被消费，要重读就重新取源。
- **数字字符串能算**：CSV 里的 `"10"` 参与 `sum` / `mean`，口径是纯字面量数字。
- **regex 里的空格在 Raku 中不生效**：`/(\w+) (\d+)/` 等价 `(\w+)(\d+)`，
  写 `:pattern` 要用 `\s+`（这不是 Rakuish 的规则，是 Raku 的）。

`help stream` / `doc stream` 能查到同一条摘要。

### 后台作业（0.96 / ADR-0031，POSIX-only）

普通 Raku 函数，**不是 shell 语法**（不碰 V-901）：

```raku
my $r = bg-exec('/usr/bin/slow-job');   # 起后台作业，立即返回 Result
bg-jobs();                               # Table：id / state / exe / pid …
fg($r.value<job>);                       # 带回前台并等待
bg($r.value<job>);                       # 挂起的作业后台继续
```

- `bg-exec` 不起前台交接：子进程自成进程组、继承终端 fd 直接写，前台仍是宿主。
- `fg` 切前台 + `SIGCONT` + 等待；**Ctrl-Z 停住时归还前台并返回 `state=stopped`**，
  不会像 0.73 那样把 REPL 卡在那儿。可以再 `fg(id)` 或 `bg(id)`。
- `fg` 的 `ok` 表示「带回成功」，子进程退出码看 `code` / `value<exit>`——
  作业 exit 7 时 fg 依然成功。
- 作业表在**父进程**：引擎崩溃重启后作业不丢。DSL 函数经协议帧转过去。
- 与 `spawn()` / `jobs()`（捕获输出、`wait()` 收 Result）是**两套语义**：
  那套给「要拿回输出」的后台任务，这套给「占用真终端」的作业。
- Windows 没有前台进程组：四个方法返回 `code=127` + 明确原因，不假装能用。

### JSON / CSV

```raku
my $json = open-data('data.json');
my $csv  = open-data('data.csv');
save-data('out.json', $json);
save-data('out.csv', $csv);
```

REPL：

```text
open data.json
open --raw README.md
open --net https://example.com/sales.csv   # 下载后按扩展名解析
ls --json .
```

### 网络输入（1.15.0 / V-406）

`http(s)://` 可以当数据源：`open-data` / `stream` 自动识别，`open` 要显式
`--net`。默认全拒，必须同时满足两道闸：

1. 逐次开关：API 传 `:allow-network`，Shell 用 `--net`；
2. 配置文件（`~/.rakuish-config.json` 或 `RAKUISH_CONFIG`）的 `net` 段：

```json
{
  "net": {
    "hosts": ["example.com", "*.cdn.example.com"],
    "schemes": ["https"],
    "allow-private": false,
    "max-bytes": 67108864,
    "timeout-ms": 30000,
    "redirects": 3,
    "tmp-dir": ".rakuish-tmp"
  }
}
```

`hosts` 为空 = 全拒；`allow-private` 默认 false，只拦字面私有 / 回环 IP 与
`localhost` 等内部主机名（DNS rebinding 是已知限制）。下载落到
`sys.root/.rakuish-tmp/`，交给现有 CSV / JSON / Arrow / Parquet 加载器，
读完即删。超限抛 `X::Rakuish::Limit`，其它网络失败抛 `X::Rakuish::Net`
（`kind` 见 SPEC V-406）。`HTTP::Tiny` 是运行时可选依赖。

### explore

```text
explore data.csv
explore docs/
ls --json .
explore
```

分页在**父进程**做（0.92 / ADR-0027）：引擎把整份文本作为 `Result.out` 交回来，
父进程按终端高度切页，用真 stdin 等一个回车。按 `Enter` 下一页，`q` 退出（剩余
行不打印）；读键期间 Ctrl-C 等于停下来。

```text
RAKUISH_PAGER=auto      # 默认：只给 explore 分页
RAKUISH_PAGER=always    # 任何超过一页的结果都分页（cat / ls -R 也算）
RAKUISH_PAGER=never     # 一律不分页
```

默认只给 `explore`：`cat` 大文件、`ls -R` 的契约是「给全」，分页该是显式请求。
非 TTY（管道 / `-e` / 脚本 / 重定向）永不分页。

### Parquet 与大结果（0.64）

```raku
my $t = open-data('sales.parquet', :allow-external);   # → Table
save-data('out.parquet', $t, :allow-external);
my $small = $db.query('select * from big', :max-rows(100));
$t.batches(:size(1000)).map({ .to-text });             # 惰性分批 Seq
$t.to-text(:max-rows(20));                             # 展示上限
```

| 项 | 规则 |
|---|---|
| 扩展名 | `.parquet` / `.pq` → `Table` |
| 开关 | 必须显式 `:allow-external`；Shell 命令是 `open --external` |
| 路径 | 先经 `Sys.resolve` 做工作目录校验；越界抛 `X::Rakuish::Bound` |
| 引擎 | 默认 `enable_external_access=false`，必须显式开关才放开 |
| 空值 | 导出时按列类型写成 0 / 0.0 / False / 空串（不写 NULL） |

`:max-rows` 在 DuckDB / SQLite 里都把 `LIMIT` 下推进 SQL，物化前截断；
`Table.batches` 是惰性分批 `Seq`，`to-text` / `to-markdown` / `to-html` / `to-json(:$max-rows)`
是展示上限（`to-json` 只截行，保持合法 JSON）。**`Table` 本身仍是物化值**；
0.67 起真正的惰性查询由 `Engine.cursor()` 提供（见 §8「流式 Cursor」）。

### Arrow IPC（0.116 / V-308；读侧 0.120.1 起按类型分流）

```raku
my $t = open-data('events.arrow');        # → Table，不需要任何开关
save-data('out.feather', $t);             # 反向往回写
open events.arrow                         # Shell 里一样
```

| 项 | 规则 |
|---|---|
| 扩展名 | `.arrow` / `.feather` / `.ipc` → `Table` |
| 开关 | **不需要** `:allow-external` |
| 读（快路） | 标量列（`int`/`float`/`bool`/`utf8`/`date`/无时区 `timestamp`/`decimal`）且文件 ≥ 1 MB 时，交给 DuckDB（Duckula `read_arrow`）；装了 DuckDB 才有，没有就静默回落（0.122 / V-318） |
| 读（原路） | 其余情况走**自研读入器**（边界检查齐全）；只有嵌套 / 字典这类「自研没实现」的类型才回退 `Arrow::IPC`（0.120.1 / V-316） |
| 坏文件 | 截断 / 越界元数据 → `X::Rakuish::Arrow` 干净报错，**不会**把它们交给会段错误的解析器 |
| 写 | 仍由 `Rakuish::Data::Arrow`：`int64` / `double` / `bool` / `utf8` / `timestamp[ms]` |
| 写多批 | `save-data('x.arrow', $t, :batch-size(N))` 或 `write-ipc($t, :batch-size(N))`：每个 RecordBatch N 行（0.121 / V-317） |
| 流式写 | `write-ipc-stream(行迭代器, $path, :batch-size(N))`：边拉边写，内存只留一批；返回总行数 |
| 读取类型 | `int`(8/16/32/64，有/无符号) / `float` / `bool` / `utf8` / `binary` / `date` / `time` / `timestamp` / `decimal` / `duration` / **`list` / `struct` / `map` / 字典** |
| 压缩 | 标量列能读（DuckDB 解压）；含嵌套 / 带时区列时报 `X::Rakuish::Unsupported` 并给出安装或先用 duckdb 解压的出路 |
| `--raw` | 二进制没有文本形态，明确报错 |

两条读路径的语义逐项对齐（t/74 断言列类型与首行值一致）。
类型落到 `Table` 的口径：`int→int`、`float/decimal/time/duration→num`、
`date/timestamp→datetime`、`utf8/binary→str`、`bool→bool`、`list→list`、
`struct/map→map`（值是 `Hash`，`to-text` 用 JSON 展示，`where` 能继续用）。
`Arrow::IPC` 把时刻解码成字符串，适配层会还原成 `DateTime`（空格换 `T` 再解析）、
`time` 换算成当天秒数、`decimal` 给 `Rat`；**还原不了就保留字符串**并把列标成
`str` —— 不让一次解析失败变成一列假日期。

```raku
# 直接拿字节（不进 Table 体系时）
use Rakuish::Data::Arrow;
my $t = read-ipc-file('a.arrow');
my Buf $b = write-ipc($t, :format<stream>);   # 流模式没有头尾 magic

# 大表：分多批写（每个 RecordBatch 5 万行）
save-data('big.arrow', $t, :batch-size(50_000));
# 或者根本不建 Table：边算边写，内存只留一批
write-ipc-stream((^1_000_000).map({ %(n => $_, s => "u{$_}") }),
                 'big.arrow', :batch-size(50_000));
ipc-batch-count(slurp('big.arrow', :bin));     # → 20，不用装 pyarrow 就能验批数
```

流式写的 schema 由**第一批**决定（列与类型），之后不能改：中途出现别的类型会
抛 `X::Rakuish::Arrow`（`"abc".Int` 在 Raku 里是 0，不核就静默写脏数据）。
落盘先写 `.part` 再改名，失败不会留半截文件。

夹具是 pyarrow 生成的真实文件（`t/fixtures/arrow/`，随仓库提交，测试不依赖
pyarrow）；写出的文件也用 pyarrow `open_file` / `open_stream` 读回核对过。
快路依赖 `DB::DuckDB:ver<1.3.1+>` + `Duckula:ver<0.54+>` + DuckDB 的 `nanoarrow`
扩展（`INSTALL nanoarrow FROM community`）；缺任何一个就自动走原路，不报错。

两条读路径**必须逐值一致**（t/78 用同一份文件跑两遍比对列名 / 类型 / 每一行）：
白名单是按这条契约验证出来的，`time` / `duration` / 带时区 `timestamp` /
`binary` / 嵌套都因此留在原路。快路实测：5 万行 2.6 s → 1.2 s，
50 万行 23.4 s → 13.1 s；剩下的开销几乎全在把列物化成 Raku 的 `Hash`，
DuckDB 真正读文件只花几十毫秒。

已知边界：读侧仍整份文件进内存（快路也是先落成表再转 `Table`）；写侧可以
多批 / 流式（0.121 / V-317），但嵌套列仍不能写（`list` / `map` 明确报错）。
排查读路径时可以用 `RAKUISH_ARROW_NATIVE=1`（强制快路）或
`RAKUISH_ARROW_RAKU=1`（强制原路）。

### Table 上跑 SQL（0.120 / V-315）

`Table` 自带 `where` / `select` / `join`，但聚合、窗口、多源 join 交给 DuckDB
更合适。装了 Duckula 就能直接跑：

```raku
my $t = open-data('events.arrow');        # Arrow::IPC 解码
$t.sql('select kind, count(*) c from t group by 1 order by c desc');

# 多张表（名字就是 SQL 里的表名）
sql({ a => $t1, b => $t2 }, 'select * from a join b using (k)');
# 模块层入口：use Rakuish::Data::Duck; query({...}, '...')
```

| 项 | 规则 |
|---|---|
| 表名 | 单表默认 `t`（`:name` 可改）；只允许字母/数字/下划线 |
| 只读 | `DROP` / `INSERT` 等被拒，错误原文 `statement is not read-only` |
| 类型 | TIMESTAMP/DATE → `DateTime`；整数 → `int`；DECIMAL/DOUBLE → `num`；`xxx[]` → `list`；STRUCT/MAP → `map` |
| NULL | 回到 `Table` 是 `undef`；不替换成 0 / 空串 |
| 嵌套列 | 进 SQL 前转 JSON 文本（可 `like`、可 `from-json` 解回）；SQL 里不能取 struct 字段 |
| 依赖 | Duckula 可选；没装时 `.sql` 抛 `X::Rakuish::Unsupported` 并给安装提示 |

写侧（`save-data`）**不支持**嵌套列：`list` / `map` 列会明确抛
`X::Rakuish::Arrow`（0.120 之前是静默写成 `.Str` 噪声）。要存就先
`select` 掉，或 `to-json` 成字符串列。

---

## 8. 数据引擎：DuckDB / SQLite

DuckDB 是可选分析引擎；SQLite 是可选事务/小数据引擎。核心不强制安装。

### DuckDB

```raku
my $db = open-db(':memory:', :!read-only);
$db.execute('create table t (x int)');
$db.execute('insert into t values (?)', 1);
$db.query('select * from t').to-text;
$db.close;
```

### SQLite

```raku
my $db = open-db(':memory:', :engine<sqlite>, :!read-only);
$db.execute('create table t (x int)');
$db.execute('insert into t values (?)', 1);
$db.query('select * from t').to-text;
$db.close;
```

### 流式 Cursor（0.67）

```raku
my $c = $db.cursor('select * from big_table', :batch-size(500), :max-rows(5000));
for $c.batches -> $batch { say $batch.elems }   # 惰性 Seq of Table
$c.rows.head(3);            # 惰性逐行 Hash
$c.take(10).to-text;        # 只取前 10 行并立即释放
$c.close;                   # 幂等；拉完 / 达到上限自动 close
```

- DuckDB 用 `:stream` + 惰性 `chunks`，SQLite 用逐行 `hash`；**不预先物化整表**。
- 消费到哪一批，查询就走到哪一批；提前退出时请显式 `close`（`DESTROY` 只兜底）。
- 一次性、单连接；不提供可恢复游标、事务一致性快照或并发修改下的稳定视图。
- 不支持的引擎抛 `X::Rakuish::Unsupported`，不静默退化成 `query()`；
  `query()` 与 `Table.batches` 行为不变。
- `query(:max-rows)` 会在物化前下推 `LIMIT`，与 Cursor 是两条路。
- 设计取舍见 [ADR-0004](ADR-0004-cursor-worker.md) §3 / SPEC V-158。

### CSV 受控外部读写（0.68）

```raku
my $t = open-data('sales.csv', :allow-external);   # DuckDB 推断 int / num
save-data('out.csv', $t, :allow-external);          # COPY ... FORMAT CSV, HEADER
```

- 不加 `:allow-external` 时 `.csv` 仍走 `Sys.read` / `Sys.write`，
  列值都是 `Str`；加了开关才由 DuckDB 做类型推断与写出。
- 路径经 `Sys.resolve` 校验；与 Parquet 共用同一套显式授权（V-152 / V-160）。
- `Engine.read-csv(:max-rows)` 会下推 `LIMIT`；驱动错误统一为
  `X::Rakuish::Data`。不做分区写出或按 schema 强制类型。
- 设计取舍见 [ADR-0005](ADR-0005-data-workbench.md) §2。

### CSV 方言参数（0.69 / ADR-0006 §2）

```raku
my $t = open-data('semi.csv', :allow-external,
                  :csv-options({ delimiter => ';', header => False,
                                 skip => 1, 'all-varchar' => True }));
save-data('out.csv', $t, :allow-external,
          :csv-options({ delimiter => ';', header => False }));
```

| 选项 | 读 | 写 | 说明 |
|---|---|---|---|
| `delimiter` | ✅ | ✅ | 单字符，如 `';'`；分号合法 |
| `quote` / `escape` | ✅ | ✅ | 单字符 |
| `nullstr` | ✅ | ✅ | ≤64 字符，写出时映射为 `NULL '...'` |
| `header` | ✅ | ✅ | Bool；`False` 写出时无表头 |
| `skip` | ✅ | ❌ | 0..100000，写出时明确拒绝 |
| `all-varchar` | ✅ | ❌ | Bool，写出时明确拒绝 |

- 未知键明确报错（拼错 `delimeter` 会被发现），不静默忽略。
- 读路径选项全部 `?` 参数绑定，值不进 SQL；写路径是 `COPY` 字面量，
  先过字符校验（不接受单引号 / 反斜杠 / 换行 / NUL）。
- **方言只在 Raku 层**：Shell `open --external` 不做第二套参数语法；
  必须 `.csv` + `:allow-external`，否则明确拒绝。默认文本路径不变。
- 空选项生成的 SQL 与 0.68 完全一致；路径仍经 `Sys.resolve`。

### describe 值 API（0.69 / ADR-0006 §3）

```raku
my $t = open-data('sales.csv', :allow-external);
describe($t).where({ .<nullable> })       # 摘要本身也是 Table
describe('sales')                         # 需先 open-db(...)
describe                                  # 会话命令：无参数摘要上一格 Table
```

- 返回结构化 Table，列固定为
  `name / type / nullable / non_null / distinct / total / sample`；不是文本报告，
  可继续 `.where` / `.sort-by` / `.to-json`。`:sample(N)` 控制样例值个数（0..20）。
- `Engine.describe` 是角色默认实现，只调用 `schema()` / `query()`，DuckDB 与
  SQLite 都可用；聚合失败时该列统计留空，不编造数字。
- 表名只允许字母 / 数字 / 下划线且不以数字开头（防注入）；未注册 Engine 时
  表名形态明确报错并提示 `open-db(...)`。
- 不承诺大表 `count(distinct ...)` 的性能，可用既有查询超时限制。
- **1.14.0**：也接受 `Duckula::Frame`，计数 / 去重直接用 SQL 聚合
  （`frame-describe`），输出仍是同一组列；不要求先 `table-from-frame`。


### SQL 上下文补全（0.68 / 0.71）

`open-db` 会把新建引擎注册为当前会话 Engine（`repl.engine` 可读）。在
`$db.query('select * from sa` 里按 Tab，`Session.completions` 会先识别 SQL
字符串上下文，从 `tables()` / `schema()` 取元数据补表名 / 列名 / 关键字。

- 识别 `'...'` / `"..."` 字符串，以及 0.71 起的不插值 `q[...]` / `q{...}` /
  `q(...)` / `q<...>`；调用名是 `query/cursor/execute/sql(...)` 等白名单，
  也接受 `query(sql => '...')` / `query(:sql('...'))` 具名形态
  （不解析 `qq` / `Q` / heredoc / 嵌套 `q[...]` 或 SQL AST）。
- 0.69：`from sales s` / `join users as u` 建立别名映射，`s.am` 只补该表的列；
  关键字按片段大小写输出（`SEL` → `SELECT`、`Sel` → `Select`）。
- `q[...]` 适合 SQL 里含字符串字面量的场景：`$db.query(q[select * from sales
  where region = 'east' and am` 里按 Tab 仍能补 `amount`。
- **SQL AST 级补全明确不做**（ADR-0006 §4）：不引解析器依赖、两引擎方言不同、
  Tab 热路径不划算。
- 纯函数、只读元数据；驱动缺失 / 库被锁时安静退化，不让 Tab 崩 REPL。
- 原 Shell 补全（命令名 / 路径 / help 参数）完全不变；非 TTY 不触发。
- 见 [ADR-0005](ADR-0005-data-workbench.md) §3 / [ADR-0008](ADR-0008-input-interrupt-sql-forms.md) §3.2 /
  SPEC V-161 / V-169。

### 只读与安全

- 默认只读；`execute` / DDL / 事务会拒绝
- DuckDB 默认 `enable_external_access=false`
- SQL 不能借引擎文件函数绕过 `Sys` root

### 事务

```raku
$db.begin;
$db.execute('insert into t values (?)', 1);
$db.rollback;    # 或 $db.commit
```

### 查询超时

```raku
my $db = Rakuish::Data::Engine::DuckDB.new(
    :max-execution-time-ms(1000),
);
```

SQLite 同样支持 `max-execution-time-ms`（通过 `sqlite3_interrupt`）。

**错误模型（0.64）**：SQL 驱动抛出的异常统一包装成 `X::Rakuish::Data`，
不把驱动堆栈直接暴露给用户；只读拒绝、越界、查询超时仍分别是
`X::Rakuish::Unsupported` / `X::Rakuish::Bound` / `X::Rakuish::Limit`。

---

## 9. 文件与进程 API

### Sys

```raku
my $sys = Rakuish::Sys.new(:root('/work'), :cwd('/work'));
my $text = $sys.read('README.md');
$sys.write('README.md', $text, :atomic);
my @md = $sys.ls('docs', :recursive);
my $r = $sys.exec('git', 'status', '--short');
```

| 方法 | 说明 |
|---|---|
| `read / write / append` | 文本或 `:bin`；`write` 默认原子 |
| `ls / glob / stat` | `IO::Path` |
| `rm / cp / mv / mkdir` | 返回 `Result` |
| `exec / spawn / wait / cancel` | argv-only |
| `tty-exec` | 交互式子进程：TTY 直通、无超时、不捕获输出（0.70 / V-167） |
| `cd / get-env / set-env / env` | 会话级 |
| `resolve` | canonical + root 校验 |
| `jobs / job` | 后台任务 |
| `try-op` | 异常收敛为 Result |

### 文件语义的几个反直觉点（0.101.3 补记）

默认值会咬人，先把四条写清楚：

| 行为 | 实际 | 怎么办 |
|---|---|---|
| 读写大小 | 默认上限 **1 MiB**（`max-bytes`） | `cat` / `read` 加 `--max-bytes=64M`（K/M/G）；API 用 `write(..., :max-bytes(N))` / `read(..., :max-bytes(N))` 单次抬，或 `Sys.new(:max-bytes(...))` |
| 换行 | **写保真、读归一化**：写 `"a\r\nb"` 落盘仍是 CRLF，`read` 文本返回 `"a\nb"` | 要字节精确用 `:bin` |
| `cp` / `mv` | 目标已存在时**默认拒绝**（`X::Rakuish::Exists`），与 POSIX 的默认覆盖相反 | API 传 `:overwrite`；shell 层 `cp` / `mv` **没有 `-f`**（只有 `rm` 有） |
| `glob` | 大小写**敏感**（Windows 上 `*.TXT` 与 `*.txt` 结果不同） | 没有大小写开关；按真实大小写写模式，或自己用 Raku `glob(...)` 过滤 |

**编码**：默认 UTF-8；Rakudo 内建还认识 `utf-16` / `latin-1` / `gb18030` /
`gb2312` 等。**GBK / GB2312 / CP936 直接可用**——0.105.0 起别名自动映射到
`gb18030`（GB18030 向下兼容），API 用 `read(路径, :enc<gbk>)`，shell 用
`cat --enc=gbk 文件` / `read --enc gbk 文件`；写同理 `write(路径, $s, :enc<gbk>)`。
`read-lines(路径, :enc<gbk>)` 也能按行解码（保持 head 惰性）。
**big5 / shift-jis** Rakudo 确实不支持，只能 `:bin` 读字节后自行转码——
拿文本接口读这类文件或二进制会抛 `X::Rakuish::Encoding`，消息给出
`:bin` / 换 `:enc` / `read-lines` 三条路。

### 文件锁（0.105.0）

多进程写同一文件时用 `with-lock` 协调（Raku 内建 `IO::Handle.lock`，
跨平台，无需装模块）：

```raku
with-lock('data.json', {
    my %d = open-data('data.json') // {};
    %d<count>++;
    save-data('data.json', %d);
});
```

- 锁的是独立 `data.json.lock` 伴生文件（**不锁数据文件本身**——`write`
  是原子 rename 换 inode，锁数据文件会让锁失效）；锁文件保留不删。
- 回调正常返回或抛异常，锁都会自动释放；返回值原样透传。
- `:shared` 共享读锁（默认独占写锁）；`:non-blocking` 拿不到锁抛
  `X::Rakuish::LockConflict`（默认会阻塞等待）。
- 这是**劝告锁**：只有同样调用 `with-lock` 的进程互相等待；绕过锁直接读写
  文件的进程不受拦。无强制锁 / 记录锁 / 死锁检测 / 超时参数。
- 典型用途：计数器、配置更新、多脚本协同的日志汇总——"读-改-写"序列
  放进回调里就避免丢失更新。

### 错误模型

- 读/写/列目录/stat：抛异常
- `rm/cp/mv/mkdir`：返回 `Result`
- `exec`：永不抛；看 `ok/code`
- DSL / 命令层：`try-op` 收敛

### Result 渲染

```raku
$r.render('text');
$r.render('json', :pretty);
$r.render('markdown');
$r.to-json;
```

---

## 10. 配置、alias、hook

配置文件默认 `~/.rakuish-config.json`，`RAKUISH_CONFIG` 可覆盖。
`config` 是扁平 KV 存取，**不是**「配置即特性」：只有入口真正读取的键才生效
（`color` / `clock` / `timing` / `git` / `prompt-style` / `banner` / `hints` /
`plugins` / `edit-mode` / `vi-start` / `net` / `theme`），其它键只是存下来，不会凭空产生行为。
其中 `theme` 自 1.46.0 起真生效（0.75.0–1.45.0 期间它确实无人读取；当时文档已把示例
换成 `color`，1.46.0 起接入完整主题色板），可选 `default` / `light` / `bright` / `mono`
（详见上文「主题色板」），未知值回退 `default` 并持久化在配置文件中。

```text
alias ll=ls -alh
alias
unalias ll

config set color off
config get color
config unset color
config set theme bright
config set theme default
config

hook add start echo "hello"
hook
hook run start
hook clear start
```

- alias 只展开 Shell 命令行第一个词，最多 10 层
- `start` hook 在 `-e` / 脚本 / 交互求值前运行
- hook 是**本地可信配置**，不要放不可信内容

---

## 11. 审计、展示包与运行限制

> **0.81.0 / ADR-0019**：Agent 结构化服务（JSONL / TCP / 常驻多客户端 /
> 连接级 worker / `stream` / `cancel` / 默认安全开关）已**整体删除**。
> 本节只保留与本机相关的部分：展示包、统一审计、持续集成、超时。
> 历史用法见 `v0.80.4` tag 与 [`ADR-0002`](ADR-0002-agent-serve.md)（已撤销）。

### 展示包（0.78 / ADR-0016）

`Result` 除了 `ok` / `code` / `value` / `out`，还能通过 `Kernel.bundle`
拿到**同一份内容的多种格式**，按需取用（本机渲染与 `-e` 输出都在用）：

```raku
my $b = $kernel.bundle($result);
say $b.render('markdown');     # 实际给到什么格式，$b.render 会如实降级
say $b.available;              # 这个内容支持哪些格式
```

- `text` **永远存在**；`markdown` / `html` / `json` 视内容而定。
- **降级必须如实**：内容不支持 markdown 时给 `text`，并把 `format` 写成
  `text` —— 不会把纯文本标成 markdown。
- 表格类内容（`Table`、记录集、`sql_query` 的行）原生支持 markdown，
  可以直接贴进文档。
- `html`（0.110）：table / records 给 `<table>`（带最小内联样式），
  paths / rows 给 `<ul>`，标量与错误给 `<pre>`；用户内容先转义，
  贴进 notebook 或网页不会变成标签。空内容不提供 html。
- `to-mime` 一次给齐 `text/plain` / `text/markdown` / `text/html` /
  `application/json`（只含可用项）—— notebook 的 `display.mime` 就是它。
- 失败结果（坏语法 / 越界 / 超时）也有 bundle，`kind` 为 `error`。

> 0.81.0：Agent 的 `display` 字段与 `format` 请求参数随协议删除；
> `Display::Bundle` 本身保留。

### 统一审计（0.80 / ADR-0018）

**按来源分账**（0.112 / V-303）：`audit` 看各来源计数，`audit notebook` 或
`audit --origin human` 看明细。查的是结构化审计记录（含其它进程写下的
JSONL），不是 `log` 那份给人看的会话抄本。`Request.origin` 只接受
`human / agent / notebook / script`，自定义来源用 `x-` 前缀（如 `x-web-ui`）；
拼错的值在构造请求时就拒绝，不会悄悄进账本。

**每次操作一条结构化记录**。默认开启、默认落盘
`$*HOME/.rakuish/audit.jsonl`（10k 条 / 10MB 轮转）：

```json
{"seq":1,"ts":"2026-11-16T...","origin":"human","kind":"source",
 "action":"source","session":"local",
 "ok":true,"code":0,"source-hash":"9f2c…","source-bytes":5}
```

- 覆盖：REPL 每一格、`-e`、脚本模式、失败格、被策略拒绝的请求。
  0.81.0 起 Agent 删除，写入点只剩 `Kernel.execute` 的 `LEAVE` 一处，
  **不存在「没记上」的成功路径**。
- 源码只记 FNV-1a 指纹 + 字节数；token、文件内容、SQL 全文、源码文本
  （含编译错误消息里的源码片段）都进不来 —— 靠字段白名单，不靠自觉。
- `RAKUISH_AUDIT=PATH` 改路径，`RAKUISH_NO_AUDIT=1` 关闭。
- `log` 命令是人类可读的**会话抄本**（含渲染文本），与这份审计互不影响。

**不承诺**：日志是事后可查、不是事前阻止；本地 REPL 是同用户环境，
日志文件同用户可写，本版**不防篡改**。

### 持续集成（0.80.1）

`bash tools/ci.sh` 是平台无关的最小 CI 入口：Linux/WSL 跑 `tools/run-all.sh`、
Windows 跑 `prove6 -Ilib t`，产出 `tmp/ci-report.txt`（版本 / 平台 / 文件数 /
断言数 / 结果）并以退出码判定。三条独立失败判据：runner 非零退出、出现
`not ok`、防空跑（文件数或断言数为 0）——只看其中一条都会漏判。

**云端自动触发未启用**：远端是 Gitee，Gitee Go 需网页端开通且构建机要预装
Rakudo；本版不放一个永不触发的 YAML 冒充已接 CI。完整状态与启用配方见
[`CI.md`](CI.md)。真 PTY / ConPTY 与 `zef install` 仍按 HANDOFF 验收清单手工跑。

### 超时

| 对象 | 默认 | 怎么改 |
|---|---|---|
| `!` / `exec` | 30s（超时 `code=124`） | `exec(..., :timeout-ms(N))`；`Sys.new(:default-timeout-ms(...))` |
| SQL 查询 | 不设限 | 直接构造 `Engine::DuckDB.new(:max-execution-time-ms(N))` / `Engine::SQLite.new(...)`（`open-db` 不转这个参数） |
| `pty-exec` | 不设限 | `:timeout-ms(N)` |
| `tty-exec` | **没有超时** | 由子进程 `exit` / Ctrl-C 决定 |
| 求值 | 不设限 | Ctrl-C 中断（0.85，见 §3） |

0.81.0 删除 Agent 之后，`--idle-timeout-ms` / `--sql-timeout-ms` /
`--request-timeout-ms` 这些启动参数与 504 响应一并消失：本机 REPL 没有
请求 deadline，只有**具体操作**自己的超时。旧文档里「dispatch 独立任务 +
超时不等待底层操作」描述的是一条已不存在的服务路径。

`exec` 超时会真的终止直接子进程；纯文件 I/O 这类不可取消操作仍会跑完
（不宣称 OS 级隔离）。需要硬取消整个求值就是 Ctrl-C 杀引擎。

## 12. 错误、限制与安全边界

- root 是同用户文件策略，不是 OS 级隔离
- symlink 逐段 `readlink` + canonical 双重校验（0.67 / V-157）；Windows 创建 symlink 需权限
- `ls` 递归默认 `max-entries=100000`；`cp -r` 预检条目数
- 读写默认 1 MiB；`exec` 输出上限 1 MiB
- `serve-once` / `--serve` 随 Agent 线在 0.81.0 删除：现在没有任何监听端口
- 只有整行 `exit` / `exit N` 映射为会话退出；写在表达式里的 `exit`
  会真的结束引擎进程，父进程重启并从快照恢复（§3）
- 类型声明跨格只覆盖**纯声明格**：混合格、含 phaser 的格不缓存；
  类型对象身份不跨格，`.^name` 带外层包名（SPEC V-153）
- glob 完整语法在 `Sys.glob` / Raku `glob()` 层；Shell 薄层文件名参数只展开 `* ?`
- Vi/Helix 模态依赖 `Terminal::LineEditor` 0.0.23 内部结构；构造失败自动回退
  `emacs`；`tools/tty-check.py` 已自动验到第一个 prompt 之后的交互，真实终端
  光标手感仍需人工确认；normal 模式下粘贴前先按 `i`
- 本地 Raku 插件**加载即执行本地代码**，默认 `off`，只加载你自己的文件；
  0.81.0 起没有 Agent 线，不再有「op 白名单要不要暴露 plugin」这个问题
- Table 类型按值推断；混合列可能降为 `any`
- Parquet 读写是显式授权的外部访问例外（`:allow-external`）
- `query()` 仍返回物化 `Table`；惰性查询用 `Engine.cursor()`（0.67 / V-158），
  游标一次性、单连接，无事务一致性快照
- SQL 驱动错误统一为 `X::Rakuish::Data`；只读 / 越界 / 超时异常原样抛
- Parquet / CSV 的 `:allow-external` 是 V-129 的两个显式例外；
  0.69 的 CSV 方言只是给这两个例外加选项，不新增第三个例外
- CSV 方言选项只在 Raku 层；Shell 薄层不解析方言；写路径不支持 `skip` /
  `all-varchar`，不承诺编码 / 多行字段精细控制
- `describe` 返回结构化 Table，无 Engine 时表名形态报错；大表统计不承诺性能
- SQL 补全不解析 AST（V-908），不识别 `qq` / `Q` / heredoc / 嵌套 `q[...]`；
  别名是词法启发式（0.71 起支持单层 `q[...]`）
- REPL 的 `open-data` / `save-data` 解析到 DSL 版本（V-165 修复）；脚本里
  显式调 `Rakuish::Data::open-data($sys, ...)` 仍可用
- SQL 补全只识别引号字符串 + 元数据启发式；不做 SQL AST 级补全或方言参数
- Ctrl-C 的归属分两个阶段：输入中是输入中断；求值中是杀掉并重启引擎 +
  快照恢复（`op=interrupted` / `code=130`，V-221…V-225）。行编辑器子类
  构造失败回退到原生 `CLIInput` 时没有 `take-interrupt`，输入中断退回
  0.70 的「abort == EOF」行为
- 引擎崩溃后重启**不保证状态完整**：资源 / 闭包 / 超大值明确置 `Any`，
  `Out[n]` 从 `Out[1]` 重新开始、`_` 变回 `Any`，语句不重放（ADR-0022 / §3）
- 引擎里的 `Sys` / `Shell` 不持终端：需要 TTY 的 `! --tty`（单命令与
  `--tty` 管道，0.144）都绕回父进程执行；分页因此不在引擎侧生效（§7）
- 协议串行：引擎重启 / 中断期间不能提交新格
- 快照有单值上限（`RAKUISH_SNAPSHOT_MAX`，默认 1e6 字符）与整份总量上限
  （`RAKUISH_SNAPSHOT_TOTAL_MAX`，默认 4e6 字符），都可用 `0` / `off` 关掉；
  `RAKUISH_NO_SNAPSHOT=1` 同时停读停写
- `!` 的流式只在**父进程 stdout 是终端**时开启；子进程 stdout 仍是管道，
  不是 TTY（要终端语义用 `--tty`）。块边界是读到的字节块，不保证整行
- 流式不改变捕获上限（`max-bytes` 仍为 1 MiB），也不承诺输出无限内存
- rc **只对交互式 REPL** 生效，逐行执行；不支持 bash 语法、登录 shell
  分层、per-directory rc。rc 里的 `exit` 会被复位，不会关掉会话
- `repl.prompt` 是同步调用：里面跑外部命令会拖慢每一次提示符；续行期间
  不调用它（固定用 `···`）
- `set -o` 只有五个选项；未知名字明确报错，不做静默接受
- `tty-exec` / `! --tty`（单命令）的输出不可捕获、不进 `_` / `Out[n]`；
  没有超时保护，必须自己结束子进程；不自动探测交互式程序（V-167 / ADR-0007）。
  0.144 起 `! --tty a | b` **例外**：整条管道在父进程执行但末段输出照常
  捕获进 `Out[n]`（V-348）
- `tty-exec` 期间 Ctrl-C 的归属契约见 V-173 / ADR-0009：0.73.0 起 POSIX 上
  已做进程组交接（V-175），不再依赖「父进程吞 SIGINT」；终止符仍是窗口内
  的 tap 与 Windows 老路径。**不做** `&` / `jobs` / `fg` / `bg` / Ctrl-Z
  作业管理 —— Ctrl-Z 会把子进程停住而 REPL 等在那儿，这是明确划出范围外的；
  termios 快照 0.72.4 起已实现（V-174），canonical 基线的位图回归见 `t/31`，
  Windows 控制台模式在 ConPTY / conhost 下由 `tools/tty-termios-win.py` 自查
  （0.72.5，`503 → 1008 → 503`）；
  真终端模拟器里的手感仍建议人工确认（`tmp/TTY-CHECK.md` §7.1）；
  子进程忽略 SIGINT 时仍会一直等
- TTY 直通期间行编辑器的 `start-parser` 理论上仍有一次挂起读；PTY 集成测试
  验证首字符不丢，若某平台确实吞键，退路是 `config set edit-mode emacs`
- `! --tty` 在管道 / 脚本里返回 `code=127`，不会退化成 30s 捕获式执行

---

## 13. 故障排查

### `!` 里的程序 30 秒后被杀（code=124）

这通常是想跑交互式程序（REPL / 编辑器 / 分页器）。默认 `!` 会捕获输出并设
30s 超时；改用 `! --tty <exe>` 或 `tty-exec('<exe>')`，输出会实时出现且不再
超时，退出后回到 Rakuish。非 TTY 环境两者都会明确拒绝（V-167）。

长任务别用 `--tty`：它会拿走终端、也拿不回输出。用
`! --timeout-ms 600000 make`（或 `--no-timeout`），输出仍然会流式显示。

### 命令没有实时输出

流式只在**交互式 REPL**（父进程 stdout 是终端）开启。以下情况是有意的
「收完再出」：

- `rakuish -e '! cmd'`、`rakuish script.raku`、`echo ... | rakuish`；
- 显式 `! --capture cmd`；
- 输出被重定向到文件 / 管道（此时本来就是流给下游，不需要终端实时性）。

### rc 没生效 / prompt 没变

- rc **只对交互式 REPL** 生效；`-e` / 脚本 / 管道不读它。
- 检查 `RAKUISH_NO_RC` 是否被设过；`RAKUISH_RC` 只接受一个路径。
- rc 的失败会带 `路径:行号:` 打印出来，但不会中断后续行 —— 先看有没有
  这一行。
- `repl.prompt` 抛异常会**静默回退**默认样式（不让坏 prompt 卡住输入）；
  先在 REPL 里手动调用一次 `repl.prompt()` 看错误。
- 崩溃重启会重新执行 rc；如果重启后 prompt 还在，说明 rc 路径没变。

### `zef install .` 报 precomp / exe locked

先结束残留 `rakuish` / `rakudo` 进程，再：

```bash
zef install . --force-install
```

### `read docs/ADR-0001.md` 被当 Raku 表达式

0.52.1 起 `read` 是 Shell 命令，按字面路径读取；确认版本 >= 0.52.1。

### `explore` 没有分页（`-- more --` 看不到）

0.92 起分页在父进程做，出现不了通常是这几种情况：

- **输出没超过一页**：rows − 2 行以内不分页，这是正常的；
- **不是 `explore`**：默认 `auto` 只给 `explore` 分页，`cat` / `ls -R` 永远给全；
  想要「什么都分页」用 `RAKUISH_PAGER=always`；
- **非 TTY**：管道、`-e`、脚本、重定向一律不分页；
- 显式关掉了：`RAKUISH_PAGER=never`（`off` / `0` / `no` 同义）。

翻页没反应（回车被吞）说明终端模式没交还 —— 那是要修的问题，先确认
`rakuish` 不是跑在 `winpty` / 非交互封装里。

### 引擎反复重启 / 启动失败

先确认同一个 `raku` 能被直接执行（引擎用 `$*EXECUTABLE` 启动）：

```bash
raku -e 'say $*RAKU-VERSION'
```

再看 `RAKUISH_SNAPSHOT` 指向的目录是否可写。启动失败时前端会照实说
「重启也失败」，不会假装还活着 —— 此时只能退出重开。引擎启动阶段的
stderr 会原样转发到终端，不会吞掉。

### 崩溃后变量 / 数据库连接没了

这是快照的边界，不是丢数据：连接 / 句柄 / 进程 / 锁 / 闭包 / 白名单外的
类型（用户类实例、`Set`、`Range` 等）/ 超大值**明确不恢复**，置为 `Any`
并在结果里列出名字；恢复摘要会告诉你恢复了多少。重新 `open-db(...)` /
重新赋值即可，或给类型注册 freeze/thaw（MANUAL §3）。若连纯值都没回来：

- 检查 `RAKUISH_NO_SNAPSHOT` 是否被设过（它同时停读停写）；
- 检查 `$*HOME/.rakuish/session-*.json` 的 `saved-at` 是不是本次会话；
- 快照按 **cwd 指纹**分文件，换了目录就是另一个会话文件；
- 值超过 `RAKUISH_SNAPSHOT_MAX`（默认 1e6 字符）会被判失效，可调大或设
  `0` 关闭上限。

### Windows 时间戳异常

`IO::Path.modified` 可能不可信；`Stat` 如实返回，`recent` 降级，不编造时间。

### 越界与只读（`X::Rakuish::Bound` / `X::Rakuish::Unsupported`）

- 路径越出会话 root（仅在显式 `:root(...)` 时可能发生）
- 删除文件系统根 / 会话 root
- 只读引擎上执行写操作
- Parquet / CSV 外部读写没给 `:allow-external`

---

## 14. API 速查

本节按子系统列常用入口；**DSL 全部 57 个导出名的完整签名见 §15**，
或命令行 `rakuish doc dsl` / `rakuish doc <名字>`。

```raku
# Sys
$sys.read / write / append / ls / stat / rm / cp / mv / mkdir / glob
$sys.exec / tty-exec / spawn / wait / cancel / jobs / job
$sys.cd / get-env / set-env / env / resolve / try-op

# Data
ls-table / open-data / save-data
Table: where/get/select/sort-by/first/last/limit/offset/each/count/
       sum/mean/min/max/distinct/join/schema/describe/column-type/
       to-text/to-json/to-markdown/to-html

# Engine
open-db(:engine<duckdb|sqlite>)
query/execute/tables/schema/begin/commit/rollback/close

# REPL
_ / Out[n] / cmd / cmd-result / explore
alias / unalias / config / hook / which / version / help --find
chart [--type bar|line|scatter|hist] [--x COL] [--y COL] FILE
chart [--text|--format text] [--type ...] [--x COL] [--y COL] FILE
chart($t) / chart([{...}]) / chart({x=>[..]}) / chart({a=>1,b=>2}) / chart([1,2,3])
chart($t, :text)                                   # 终端 ASCII 图，返回字符串
perf [N] / timed { ... } / bench({ ... }) / repl.perf-hist
peach(@items, &code, :degree(4)) / recent(N, 'ext', :path('.'))
tty-exec('raku') / ! --tty raku

# 引擎 / 快照（0.83–0.85）
Ctrl-C 求值中 → op=interrupted / code=130（自动重启 + 快照恢复）
RAKUISH_SNAPSHOT / RAKUISH_NO_SNAPSHOT / RAKUISH_SNAPSHOT_MAX

# 分页（0.92）
RAKUISH_PAGER=auto|always|never      # explore 默认分页；always 覆盖所有超一页输出

# 补全表缓存（0.142；按键路径零扫描口径见 1.40 / ADR-0095）
RAKUISH_PATH_CACHE=<路径>            # `! <Tab>` 的 PATH 可执行表缓存（默认 ~/.rakuish/path-executables.json）
RAKUISH_PATH_CACHE=off|none|0        # 关闭缓存：既不读也不写，每次真扫（本机 ~1.2 s）
RAKUISH_OPT_CACHE=<路径>|off         # `--help` 参数结构表（后台低优先扫描，只在敲键空档推进）
RAKUISH_NO_COMPLETE_PREWARM=1        # 关闭引擎启动时的补全模块预热（1.40）
RAKUISH_NO_HEAVY_PREWARM=1           # 关闭重模块预热（Data/Search/Chart/Highlight/Sys::Proc，1.49/1.58）

# 流式与启动层（0.90）
! --capture cmd / ! --timeout-ms N cmd / ! --no-timeout cmd
! --pipe cmd / ! -P a | b              # 透传：末段直写、不捕获、默认无总超时（0.145）
! --pipefail a | b / ! --stdin FILE cmd # 最右非零退出码 / 首段 stdin 从文件（0.145）
~/.rakuish/rc.raku · RAKUISH_RC / RAKUISH_NO_RC
repl.prompt = -> { ... } / repl.options
set -o NAME / set +o NAME / set -o

# 结构化管道（0.91）
stream($text|$path.IO|$result|$table|$cursor|$frame, :format<lines|csv|tsv|json|jsonl|pattern>)
Stream: where/select/drop/map/add-column/limit/skip（惰性）
        sort-by/unique/count-by/group-by（物化）
        table/text/json/csv/lines/count/sum/mean/min/max/each
        exec(程序, 参数, :format<lines|csv|tsv|json>)   # 边算边写子进程 stdin
        zip(另一条流, :longest) / join(另一条流, :on<列>, :how<inner>)
        tee('out.csv')                                  # 边流边写（写多少看下游）
        interleave(另一条流, :shortest) / append(另一条流)  # 交替 / 首尾接（不改列名）

# 后台作业（0.96，POSIX-only）
bg-exec(程序, 参数) → Result.value<job> / bg-jobs() → Table
fg(job id) / bg(job id)   # 带回前台 / 后台继续（Ctrl-Z 停住时 fg 归还前台）
```

<!-- DSL-API:BEGIN -->
## 15. DSL API 完整参考

本节与 `lib/Rakuish/Doc.rakumod` 的文档目录同源，覆盖 `Rakuish::DSL` 的**全部 57 个导出名**（50 个 sub + 7 个显示包装类）。命令行也可以查同一份目录：

```bash
rakuish doc dsl            # 全部导出按分类列总览
rakuish doc dsl 文件       # 按分类/名字子串过滤总览
rakuish doc seek           # 单个函数/类的签名、参数、返回、示例
rakuish doc cmd read       # 同名 Shell 命令的用法
```

### 15.1 分类索引

| 分类 | 导出 |
|---|---|
| 会话与内省 | `bind-session`、`session`、`commands`、`help` |
| 文件与目录 | `ls`、`ls-table`、`read`、`cat`、`write`、`append`、`with-lock`、`stat`、`rm`、`cp`、`mv`、`mkdir`、`glob`、`seek`、`recent` |
| 进程与作业 | `exec`、`tty-exec`、`pty-exec`、`bg-exec`、`fg`、`bg`、`bg-jobs`、`cmd-result`、`cmd` |
| 会话状态与工具 | `cd`、`pwd`、`cwd`、`resolve`、`env`、`get-env`、`set-env`、`unset-env`、`try-op`、`echo` |
| 数据、SQL 与图表 | `open-data`、`save-data`、`to-table`、`stream`、`sql`、`describe`、`chart`、`open-db` |
| 并行、计时与显示 | `peach`、`timed`、`bench`、`display`、`HTML`、`Markdown`、`JSON-Wrap`、`SVG`、`PNG`、`Latex`、`JS` |

### 会话与内省

#### `bind-session`

```raku
bind-session(Rakuish::Sys $s --> Rakuish::Sys)
```

绑定模块级后备会话 Sys；返回传入的 $s。

**参数 / 选项**

- $s — 要绑定的 Rakuish::Sys 实例。

**返回**

- Rakuish::Sys（原样返回传入的会话对象）。

**说明 / 边界**

- REPL 求值时优先使用动态变量 $*RAKUISH-SYS，会盖过这里的绑定；bind-session 主要给裸脚本 / 嵌入式宿主兜底。
- 脚本未显式绑定时，首次调用 session() 会自动建一个以当前目录为 cwd/root 的默认 Sys。

**示例**

```raku
bind-session(Rakuish::Sys.new(:root('/work'), :cwd('/work')));
```

相关：`session`

#### `session`

```raku
session(--> Rakuish::Sys)
```

取当前 DSL 会话绑定的 Rakuish::Sys。

**返回**

- Rakuish::Sys：优先 $*RAKUISH-SYS，其次 bind-session 设置的对象，最后懒建一个默认会话。

**说明 / 边界**

- 所有 DSL 文件 / 进程短命令都通过它委托给会话级 Sys，root 校验与审计不会绕开。

**示例**

```raku
session().cwd;
```

相关：`bind-session`

#### `commands`

```raku
commands(--> CommandRegistry)
```

取当前会话的命令注册表（含插件注册的命令）。

**返回**

- Rakuish::Command::CommandRegistry：优先 $*RAKUISH-COMMANDS；脚本里回退到模块级默认注册表。

**说明 / 边界**

- 可用 ->names、->get($name).spec 等查看已注册命令。

**示例**

```raku
commands().names;
```

相关：`help`

#### `help`

```raku
help(Bool :$api = False --> List)
```

返回内置命令的 CommandSpec 列表（与 REPL 的 help 共用同一张命令表）。

**参数 / 选项**

- :api — 为 True 时只返回「仅 Raku API」分组（write / open-data / stream / sql / peach…）；默认返回 shell + session + api 三组。

**返回**

- List of CommandSpec；每项至少带 name，注册过的命令带完整 spec。

**说明 / 边界**

- 这是函数形态；逐条文本用法用 `rakuish doc cmd <命令名>` 或 REPL 的 `help <命令>`。

**示例**

```raku
help().map(*.name).grep(*.contains('data'));
```

相关：`commands`

### 文件与目录

#### `ls`

```raku
ls($p = '.', Bool :$all = False, Bool :$recursive = False, Int :$max-depth, Bool :$follow-symlinks = False --> List)
```

列出目录条目，返回 IO::Path 列表。

**参数 / 选项**

- $p — 路径，默认 '.'；相对路径按会话 cwd 解析并过 root 校验。
- :$all — 包含点开头的隐藏项，默认 False。
- :$recursive — 递归，默认 False。
- :$max-depth — 最大深度（默认递归时无限、非递归 1）。
- :$follow-symlinks — 递归时是否跟随符号链接，默认 False。

**返回**

- List of IO::Path；路径是文件时返回只含该文件的单元素列表；不存在抛 X::Rakuish::NotFound。

**说明 / 边界**

- 条目数受 Sys 的 max-entries 上限约束，超限抛 X::Rakuish::Limit。

**示例**

```raku
ls('docs', :recursive).grep(*.extension eq 'md');
```

相关：`ls-table`、`glob`

#### `ls-table`

```raku
ls-table($p = '.', Bool :$all = False, Bool :$recursive = False, Int :$max-depth, Bool :$follow-symlinks = False --> Table)
```

结构化列目录，返回 Rakuish::Data::Table。

**参数 / 选项**

- 参数与 ls 相同（路径 / 隐藏项 / 递归 / 深度 / 符号链接）。

**返回**

- Table，固定列：name / type / size / modified / path；type 为 file / dir / symlink。

**说明 / 边界**

- modified 在时间源不可信时留空串，不编造时间。
- path 统一用 / 分隔。

**示例**

```raku
ls-table('.').where({ .<type> eq 'file' }).sort-by('size', :reverse);
```

相关：`ls`

#### `read`

```raku
read(Str $s, *@rest, *%opts)
read(Rakuish::Result::Result $r, Int :$context = 5, Str :$enc = 'utf-8' --> Str)
read(@paths --> Str)
```

读文件文本（支持 path:line 定位片段）、展开 seek 结果、或拼接路径列表内容。

**参数 / 选项**

- read(Str) — 普通路径读全文；选项 :enc<'utf-8'>、:bin(False)、:max-bytes(默认 1 MiB)、:offset、:limit。
- read(Str) 定位语法 — path:line、path:from-to、path:line:col、path:line:col1-col2；左侧必须是真实普通文件，命中时返回带行号的上下文片段（:context 默认 5，:enc 可指定），否则回退整份读。
- read(Result) — 参数是 seek(...) 返回的 Result，把命中行展开成上下文片段（:context 默认 5）；配合 `seek(...) ==> read()`。
- read(@paths) — 读路径列表（IO::Path / Str），逐文件拼接，文件之间用 `== 相对路径 ==` 分隔。

**返回**

- Str；带 :bin 的普通读返回 Blob。

**说明 / 边界**

- 定位片段按行号惰性读，不受 read() 的整文件 1 MiB 上限影响。
- 文本读会把 CRLF 归一成 LF；要字节精确用 cat($p, :bin)。
- 文件超限抛 X::Rakuish::Limit，解码失败抛 X::Rakuish::Encoding；报错会提示 :bin、换 :enc、read-lines 等出路。

**示例**

```raku
my $text = read('README.md');
my $snip = read('lib/Rakuish/DSL.rakumod:163-180');
seek('.', %(text => 'Rakuish', e => 'md', limit => 5)) ==> read();
```

相关：`cat`、`seek`

#### `cat`

```raku
cat($p, Str :$enc = 'utf-8', Bool :$bin = False, Int :$max-bytes, Int :$offset, Int :$limit)
```

整份读文件（与 read(Str) 的普通路径读同源，但不解析 path:line 定位语法）。

**参数 / 选项**

- $p — 文件路径；相对会话 cwd 并过 root 校验。
- :enc — 文本编码，默认 'utf-8'；gbk / gb2312 / cp936 自动映射到 gb18030。
- :$bin — 返回原始 Blob，默认 False。
- :$max-bytes — 本次读取上限；默认继承 Sys 的 1 MiB。
- :$offset / :$limit — 字符或字节（:bin）切片起点与长度。

**返回**

- Str；:bin 时返回 Blob。

**说明 / 边界**

- 超过上限抛 X::Rakuish::Limit，不静默截断；大文件按行处理用 read(:offset/:limit) 或 stream。

**示例**

```raku
cat('a.txt'); cat('bin.dat', :bin);
```

相关：`read`

#### `write`

```raku
write($p, $data, Bool :$append = False, Bool :$atomic = True, Bool :$mkdir = False, Bool :$backup = False, Bool :$bin = False, Str :$enc = 'utf-8', Int :$max-bytes, Int :$line = 0, Int :$col = 0, Bool :$before = False --> WriteResult)
```

写文件，默认原子替换；支持追加、备份、自动建父目录和单点定位插入。

**参数 / 选项**

- $data — Str 或 Blob（:bin）。
- :$append — 追加写；与 :line 定位插入互斥，且追加不宣称原子。
- :$atomic — 默认 True：同目录临时文件 + rename；Windows 无法覆盖时降级并如实标 atomic=False。
- :$mkdir — 父目录不存在时自动创建，默认 False。
- :$backup — 覆盖前备份为 `<path>.bak`（受 :max-bytes 限制）。
- :$bin / :$enc — 字节写入或文本编码（gbk 自动归一 gb18030）。
- :$max-bytes — 本次写入上限，默认继承 Sys 的 1 MiB。
- :$line / :$col / :$before — 单点定位插入：行号/列号 1-based，:col(0) 为整行级插入；:before 为 False 时插到点位后，True 插到点位前。

**返回**

- Rakuish::Result::WriteResult：.path / .bytes / .atomic / .backup。

**说明 / 边界**

- 相对路径按会话 cwd 解析；路径越过 root 抛 X::Rakuish::Bound，超限抛 X::Rakuish::Limit。

**示例**

```raku
write('out.txt', "hello\n");
write('out.txt', "line\n", :line(2), :before(True));
write('conf.txt', "x=1\n", :backup);
```

相关：`append`、`with-lock`

#### `append`

```raku
append($p, $data, Bool :$mkdir = False, Str :$enc = 'utf-8', Int :$max-bytes --> WriteResult)
```

追加写入文件（等价 write(..., :append)）。

**参数 / 选项**

- $data — 要追加的文本或二进制。
- :$mkdir — 父目录不存在时自动创建。
- :$enc / :$max-bytes — 同 write。

**返回**

- WriteResult（atomic=False）。

**说明 / 边界**

- 追加与原子替换互斥；多进程并发「读-改-写」请用 with-lock 串行化。

**示例**

```raku
append('log.txt', "one line\n");
```

相关：`write`、`with-lock`

#### `with-lock`

```raku
with-lock($p, &block, Bool :$shared = False, Bool :$non-blocking = False)
```

对独立伴生锁文件 `<path>.lock` 加劝告锁，执行回调后自动释放。

**参数 / 选项**

- $p — 被保护的数据路径（锁文件是 $p ~ ".lock"，不锁数据文件本身）。
- &block — 持锁期间执行的零参回调；返回值原样返回。
- :$shared — True 用共享读锁，默认独占写锁。
- :$non-blocking — 拿不到锁立即抛 X::Rakuish::LockConflict，默认阻塞等待。

**返回**

- block() 的返回值；异常也会在 LEAVE 中释放锁并继续抛出。

**说明 / 边界**

- 锁文件故意不删除，避免两个进程各锁不同 inode。
- 这只是劝告锁：绕过 with-lock 直接读写文件的进程不受拦；无强制锁、超时参数或死锁检测。

**示例**

```raku
with-lock('data.json', {
    my %d = open-data('data.json') // {};
    %d<count>++;
    save-data('data.json', %d);
});
```

相关：`write`、`append`

#### `stat`

```raku
stat($p --> Stat)
```

读取文件/目录元信息，返回 Stat 对象。

**参数 / 选项**

- $p — 路径；相对会话 cwd 并过 root 校验。

**返回**

- Rakuish::Result::Stat：path / size / is-file / is-dir / is-symlink / readable / writable / executable / mode / modified；另有 .type（file/dir/symlink/other）与 .to-hash。

**说明 / 边界**

- 不存在抛 X::Rakuish::NotFound；modified 取不到时保持未定义，不编造 1970 时间。

**示例**

```raku
my $st = stat('README.md');
$st.size;
$st.modified;
```

相关：`ls`、`ls-table`

#### `rm`

```raku
rm($p, Bool :$recursive = False, Bool :$force = False, Bool :$dry-run = False --> Result)
```

删除文件或目录，返回 Result；不跟随符号链接。

**参数 / 选项**

- :$recursive — 删除目录必需；符号链接只删链接本身。
- :$force — 目标不存在也返回 ok（no-op）。
- :$dry-run — 只返回将要删除的项目列表，不实际删除。

**返回**

- Result：op=rm；.value 是删除项数（dry-run 时是计划路径列表）。

**说明 / 边界**

- 拒绝删除文件系统根与会话 root（X::Rakuish::Bound）。
- 不存在且未给 :force 抛 X::Rakuish::NotFound；目录未给 :recursive 抛 X::Rakuish::Path。

**示例**

```raku
rm('tmp/old.log');
rm('tmp/cache', :recursive, :dry-run);
```

相关：`cp`、`mv`

#### `cp`

```raku
cp($from, $to, Bool :$recursive = False, Int :$max-bytes, Bool :$overwrite = False --> Result)
```

复制文件或目录，目标存在时默认拒绝覆盖。

**参数 / 选项**

- :$recursive — 复制目录树；目录未给会抛 X::Rakuish::Path。
- :$max-bytes — 单文件大小上限（默认继承 Sys 的 1 MiB）。
- :$overwrite — 目标已存在时允许覆盖，默认 False。

**返回**

- Result：op=cp；.value 是复制的文件数。

**说明 / 边界**

- 不复制符号链接（抛 X::Rakuish::Unsupported）。
- 目标是目录且已存在时默认抛 X::Rakuish::Exists。

**示例**

```raku
cp('a.txt', 'b.txt');
cp('src', 'dst', :recursive, :overwrite);
```

相关：`mv`、`rm`

#### `mv`

```raku
mv($from, $to, Bool :$overwrite = False --> Result)
```

移动或重命名文件/目录，返回 Result。

**参数 / 选项**

- :$overwrite — 目标文件已存在时允许覆盖（不能覆盖目录）。

**返回**

- Result：op=mv；.value 是目标路径字符串。

**说明 / 边界**

- 跨设备 rename 失败时回退为 cp + rm；复制成功但删源失败会明确返回失败。

**示例**

```raku
mv('old.txt', 'new.txt');
```

相关：`cp`、`rm`

#### `mkdir`

```raku
mkdir($p, Bool :$parents = True --> Result)
```

创建目录（默认递归创建父目录）。

**参数 / 选项**

- :$parents — 自动创建缺失的父目录，默认 True。

**返回**

- Result：op=mkdir；目录已存在也返回 ok（out="已存在"）；.value 是目录路径。

**示例**

```raku
mkdir('tmp/a/b');
```

相关：`rm`

#### `glob`

```raku
glob(Str $pattern, $root = '.', Bool :$all = False --> List)
```

按 glob 模式在会话目录内查找路径，返回 IO::Path 列表。

**参数 / 选项**

- $pattern — 支持 *（不跨目录）、?、**/（任意深度）、[a-z]、{a,{b,c}} 嵌套 brace 与反斜杠转义。
- $root — 起始目录，默认 '.'。
- :$all — 包含点开头的隐藏项，默认 False。

**返回**

- List of IO::Path；大小写敏感（Windows 上也按真实大小写匹配）。

**说明 / 边界**

- Shell 薄层会把反斜杠当转义吃掉，需要字面反斜杠时用 Raku 的 glob(...)。

**示例**

```raku
glob('lib/**/*.rakumod');
glob('docs/*.md');
```

相关：`ls`、`find`

#### `seek`

```raku
seek(IO::Path(Str) $root, %spec, Str :$engine = '' --> Result)
```

按过滤器组合搜索文件内容/文件名/路径/扩展名，返回 Result；内容模式每行命中带 path:line:text。

**参数 / 选项**

- $root — 搜索根（目录或单个文件）；相对会话 cwd 并过 root 校验；单文件会自动转为其父目录 + name 过滤，并把 max-bytes 抬到文件大小。
- %spec — 过滤器 Hash（见下方「%spec 键」）；未知键忽略，内容与文件名等过滤器按 AND 组合。
- :$engine — 覆盖 %spec<engine>：空串（默认）/ auto / rg / rak / builtin；auto 自动探测，后端不可用或失败时回落到内置引擎。

**返回**

- Result（ok=True，op=seek）：.value 是 List of Hash，每项固定含 path / line / text / engine / score。
- 有内容过滤时 .out 每行是 `path:line:text`；只有文件名/路径等过滤时 line=0，.out 每行是 path。

**说明 / 边界**

- **%spec 键**：text（内容字面；写成 /正则/ 自动按正则）、text-regex（Bool）、name（文件名）、name-regex（Bool）、path（路径）、path-regex（Bool）、glob（路径 glob）、exts（扩展名列表，自动去点并小写）、fuzzy（路径模糊匹配，不能与 text 同时用）、ignore-case（Bool，默认 True）、word（整词，Bool）、hidden（含隐藏文件，Bool）、limit（默认 200）、max-files（默认 20000）、max-bytes（每文件字节上限，默认 1 MiB）、engine（auto/rg/rak/builtin）。
- 单文件 root 且没给 name/glob 时会自动按文件名过滤；结果 path 相对会话 cwd。
- `seek(...) ==> read()` 或 `read(seek(...))` 可把命中行展开为带行号的上下文片段（默认前后各 5 行）。
- 只做固定目录/二进制/超大文件跳过；不做全文索引、不保证 rg 存在时的字节级顺序一致。

**示例**

```raku
my $r = seek('lib', %(text => 'Rakuish', e => 'rakumod', limit => 20));
$r.value.map(*.<path>).unique;
seek('docs', %(name => '*.md', ignore-case => True)) ==> read();
```

相关：`read`、`glob`

#### `recent`

```raku
recent(Int $days = 7, Str $ext = 'md', :$path = '.', --> List)
```

列出指定目录下最近 N 天内修改过的指定扩展名文件。

**参数 / 选项**

- $days — 天数窗口，默认 7。
- $ext — 扩展名（不带点），默认 md。
- $path — 扫描起点，默认 '.'；递归列出。

**返回**

- List of IO::Path。

**说明 / 边界**

- 修改时间源不可信（例如 Windows 上 IO::Path.modified 返回 1970 年附近）时降级返回全部匹配文件，不编造时间。

**示例**

```raku
recent(7, 'md', :path('docs'));
```

相关：`ls`、`seek`

### 进程与作业

#### `exec`

```raku
exec(Str $exe, *@args, :&on-out, :&on-err, *%opts --> Result)
```

argv-only 同步执行外部程序，永不经过 shell，返回 Result。

**参数 / 选项**

- $exe, *@args — 程序与参数数组；$、|、>、*、&&、heredoc 都按字面参数传，不做 shell 解析。
- :&on-out / :&on-err — 进程运行中逐块接收 stdout / stderr 字符串的回调。
- :%opts — 透传 Sys::Proc：:cwd(IO::Path，过 root 校验)、:%env、:in(整份 stdin)、:&in-chunks(生成器式 stdin，带背压)、:stdin-file(从文件流式喂 stdin)、:timeout-ms(默认 30000，0=不限)、:max-bytes(默认 1 MiB)。

**返回**

- Result：ok / code / out / err / value / elapsed；启动失败 code=127，超时 124，取消 137。永不抛启动异常。

**说明 / 边界**

- 子进程 cwd / env 用会话值，但只传给子进程，不改宿主 $*CWD / %*ENV。
- :in / :&in-chunks / :stdin-file 三者互斥，同时给多个会抛 X::Rakuish::Unsupported。

**示例**

```raku
my $r = exec('git', 'status', '--short');
$r.ok ?? $r.out !! $r.err;
exec('find', '.', '-name', '*.raku', :on-out(-> $chunk { print $chunk }));
```

相关：`tty-exec`、`pty-exec`、`cmd`

#### `tty-exec`

```raku
tty-exec(Str $exe, *@args, IO::Path :$cwd, :%env --> Result)
```

把当前 TTY 的三条标准流直通给交互式子进程（嵌套 REPL / 编辑器），无捕获、无超时。

**参数 / 选项**

- $exe, *@args — 程序与 argv。
- :$cwd — 子进程 cwd（过 root 校验）；默认会话 cwd。
- :%env — 子进程环境；默认会话 env。

**返回**

- Result：退出码 / 耗时 / exe / argv；POSIX 上还带 job-control / fg-restored / pgid 等字段。

**说明 / 边界**

- 要求 stdin 与 stdout 都是真实 TTY；管道 / 脚本里调用返回 code=127（或抛 Unsupported，按入口），请改用 exec。
- 子进程输出直接进终端，不进 _ / Out[n]。POSIX 做前台进程组交接；Windows / 降级路径的 Ctrl-C 归属前台子进程且引擎保持存活。
- 退出时恢复宿主 termios（Result.value<termios-restored>）。

**示例**

```raku
tty-exec('raku');
```

相关：`exec`、`pty-exec`

#### `pty-exec`

```raku
pty-exec(Str $exe, *@args, IO::Path :$cwd, :%env, Int :$timeout-ms = 30_000, Int :$max-bytes = 1_048_576, Int :$cols = 80, Int :$rows = 24, Bool :$strip-ansi = True --> Result)
```

在伪终端（PTY）里跑子进程并捕获输出，适合需要 TTY 行为的程序。

**参数 / 选项**

- $exe, *@args — 程序与 argv。
- :$cwd / :%env — 同 exec（cwd 过 root 校验）。
- :$timeout-ms — 默认 30000；到点 kill 并返回 code=124。
- :$max-bytes — 捕获输出上限（剥离控制序列后的文本），默认 1 MiB。
- :$cols / :$rows — PTY 尺寸，默认 80×24。
- :$strip-ansi — 默认 True，剥离 CSI/OSC/非换行控制字符并保留文本与换行。

**返回**

- Result：.out 捕获输出（stderr 已按 PTY 语义合流）；.value 带 pty / tty / pty-capable / stderr-merged / stdin-unavailable 等标记。

**说明 / 边界**

- 需要 Rakudo ≥ 2025.12 且 Proc::Async 的 :pty 可用；不支持时返回 code=127（不静默退化成普通管道）。

**示例**

```raku
my $r = pty-exec('python', '-c', 'print("hello")',
                 :timeout-ms(5_000), :cols(100), :rows(30));
$r.out; $r.code;
```

相关：`tty-exec`、`exec`

#### `bg-exec`

```raku
bg-exec(Str $exe, *@args, :$cwd, :%env --> Result)
```

POSIX-only：在真终端后台启动作业（shell `cmd &` 语义），立即返回 job id。

**参数 / 选项**

- $exe, *@args — 程序与 argv。
- :$cwd / :%env — 子进程 cwd（过 root 校验）与环境。

**返回**

- Result：.value<job> 是作业 id，另有 pid / pgid / cmd / state=running；Windows 返回 code=127。

**说明 / 边界**

- 作业表在持有终端的父进程 / Session；与捕获式后台 spawn()/jobs() 是两条线。
- 子进程继承 fd 0/1/2，输出直接进终端，不进捕获。

**示例**

```raku
my $r = bg-exec('tail', '-f', 'app.log');
my $id = $r.value<job>;
fg($id);
```

相关：`fg`、`bg`、`bg-jobs`

#### `fg`

```raku
fg(Int $id, *%opts --> Result)
```

POSIX-only：把后台作业带回前台并等待；Ctrl-Z 停住时归还前台返回 state=stopped。

**参数 / 选项**

- $id — bg-exec 返回的作业 id（Result.value<job>）。

**返回**

- Result；作业不存在 / 已结束 / 非 POSIX 返回 !ok（code=127）。

**说明 / 边界**

- Windows 返回 code=127。

**示例**

```raku
my $r = bg-exec('vim', 'notes.md');
fg($r.value<job>);
```

相关：`bg`、`bg-exec`、`bg-jobs`

#### `bg`

```raku
bg(Int $id, *%opts --> Result)
```

POSIX-only：让已挂起（stopped）的后台作业在后台继续（SIGCONT），不切前台。

**参数 / 选项**

- $id — 作业 id。

**返回**

- Result；作业不存在 / 已结束 / 非 POSIX 返回 !ok（code=127）。

**示例**

```raku
bg($id);
```

相关：`fg`、`bg-exec`、`bg-jobs`

#### `bg-jobs`

```raku
bg-jobs(--> Table)
```

列出当前真终端后台作业，返回 Table（会先收割已退出的作业）。

**返回**

- Table，列：id / state / exe / cmd / pid / pgid / exit / since。

**说明 / 边界**

- 与文本命令 jobs（sys.spawn 捕获式后台）不是同一个作业表；Windows 上 shell 作业表为空。

**示例**

```raku
bg-jobs().to-text;
```

相关：`bg-exec`、`fg`、`bg`

#### `cmd-result`

```raku
cmd-result(Str $line --> Result)
```

把一行 Shell/REPL 输入交给绑定会话求值，返回完整 Result（不抛命令失败）。

**参数 / 选项**

- $line — 一行输入，例如 `ls --json .`、`! git status`。

**返回**

- Result（原样返回该行的求值结果）。

**说明 / 边界**

- 需要绑定 REPL Session（$*RAKUISH-SESSION）；纯脚本 / 独立进程里调用抛 X::Rakuish::Unsupported。

**示例**

```raku
my $r = cmd-result('ls --json .');
$r.ok; $r.value;
```

相关：`cmd`

#### `cmd`

```raku
cmd(Str $line)
```

把一行 Shell/REPL 输入交给绑定会话求值并返回其 value；失败抛异常。

**参数 / 选项**

- $line — 一行输入。

**返回**

- 该行结果的 .value（例如 Table / List / Str）。

**说明 / 边界**

- 失败抛 X::Rakuish::CommandFailed（带 :result）；需要不抛的完整 Result 用 cmd-result。
- 同样只在绑定 REPL Session 的上下文可用（REPL / source 的会话脚本），纯脚本模式不可用。

**示例**

```raku
my $t = cmd('ls --json .');
$t.where({ .<type> eq 'file' }).elems;
```

相关：`cmd-result`

### 会话状态与工具

#### `cd`

```raku
cd($p --> IO::Path)
```

切换会话工作目录（只改会话 Sys 的 cwd，不调用进程 chdir）。

**参数 / 选项**

- $p — 目标目录；经 resolve 解析与会话 root 校验，不存在或不是目录抛异常。

**返回**

- IO::Path（新会话 cwd）。

**说明 / 边界**

- ~ / ~/x 会展开家目录；进程真实 cwd 不变，子进程 cwd 跟随会话值。

**示例**

```raku
cd('docs');
cd('..');
```

相关：`pwd`、`cwd`、`resolve`

#### `pwd`

```raku
pwd(--> Str)
```

返回当前会话目录的字符串形式（统一用 / 分隔）。

**返回**

- Str。

**示例**

```raku
pwd();
```

相关：`cwd`、`cd`

#### `cwd`

```raku
cwd(--> IO::Path)
```

返回当前会话目录的 IO::Path 对象。

**返回**

- IO::Path。

**示例**

```raku
cwd().add('docs');
```

相关：`pwd`、`cd`

#### `resolve`

```raku
resolve($p --> IO::Path)
```

按会话 cwd 解析路径、规范化并做 root / 符号链接校验，返回绝对路径。

**参数 / 选项**

- $p — 相对或绝对路径；~ / ~/x 会展开家目录。

**返回**

- IO::Path（规范化后的路径；越界抛 X::Rakuish::Bound）。

**说明 / 边界**

- 校验包含每一级中间符号链接，不只是字符串前缀比较。

**示例**

```raku
resolve('docs/MANUAL.md');
```

相关：`cd`、`stat`

#### `env`

```raku
env(--> Hash)
```

返回会话环境变量表的副本（Hash）。

**返回**

- Hash（键值均为字符串；修改返回值不会改会话 env）。

**说明 / 边界**

- Windows 上变量名大小写不敏感，读写用同一口径。

**示例**

```raku
env()<PATH>;
```

相关：`get-env`、`set-env`、`unset-env`

#### `get-env`

```raku
get-env($k)
```

读取会话环境变量。

**参数 / 选项**

- $k — 变量名；Windows 下大小写不敏感。

**返回**

- 变量值（Str）；不存在时返回未定义值（Any/Nil）。

**示例**

```raku
get-env('HOME');
```

相关：`set-env`、`unset-env`、`env`

#### `set-env`

```raku
set-env($k, $v)
```

设置会话环境变量（只影响会话 env 与子进程，不改 %*ENV）。

**参数 / 选项**

- $k — 变量名。
- $v — 值（按字符串使用）。

**返回**

- $v。

**示例**

```raku
set-env('RAKUISH_DEBUG', '1');
```

相关：`get-env`、`unset-env`、`env`

#### `unset-env`

```raku
unset-env($k)
```

删除会话环境变量。

**参数 / 选项**

- $k — 变量名。

**返回**

- 被删除的值（不存在时为未定义值）。

**示例**

```raku
unset-env('RAKUISH_DEBUG');
```

相关：`get-env`、`set-env`、`env`

#### `try-op`

```raku
try-op(Str $op, &body --> Result)
```

把可能抛异常的操作收敛成 Result（不向外抛）。

**参数 / 选项**

- $op — 结果里的操作名（Result.op）。
- &body — 零参回调。

**返回**

- Result：成功 ok=True、value=回调返回值、code=0；失败 ok=False、code=1、err=异常消息；带 elapsed。

**示例**

```raku
my $r = try-op('parse', { open-data('maybe-bad.json') });
$r.ok ?? $r.value !! $r.err;
```

相关：`open-data`

#### `echo`

```raku
echo(*@args --> Str)
```

把参数用单空格拼成一个字符串并返回（不打印、不展开 $NAME）。

**参数 / 选项**

- *@args — 任意数量的值，各自 .Str 后以空格连接。

**返回**

- Str。

**说明 / 边界**

- 与 Shell 命令 echo 不同：这里是纯函数，不做会话 env 展开，也不写 stdout。

**示例**

```raku
my $s = echo('hello', 'world');
```

### 数据、SQL 与图表

#### `open-data`

```raku
open-data($path, Bool :$raw = False, Bool :$allow-external = False, Bool :$allow-network = False, Int :$max-bytes, Int :$timeout-ms, :%headers = {}, Str :$net-tmp, :%csv-options = {})
```

按扩展名读取本地文件或 http(s) URL，返回 Str / Hash / Table。

**参数 / 选项**

- $path — 本地路径或 http(s) URL；路径经会话 resolve，URL 需 :allow-network 且主机在 ~/.rakuish-config.json 的 net.hosts 白名单。
- :raw — 强制按文本返回，默认 False（.arrow 不支持 :raw）。
- :allow-external — 允许受控 DuckDB 外部读写：.parquet/.pq 必需；.csv 加此开关才做 DuckDB 类型推断并支持 :csv-options。
- :allow-network — 允许 URL 输入，默认 False。
- :max-bytes / :timeout-ms — URL 下载或读取上限 / 超时。
- :%headers — URL 请求头 Hash；Str :$net-tmp — URL 临时文件目录。
- :%csv-options — CSV 方言（仅 .csv + :allow-external）：delimiter / quote / escape / nullstr / header / skip / all-varchar。

**返回**

- .json：对象数组 → Table，单对象 → Hash；.csv → Table（默认全 Str）；.arrow/.feather/.ipc → Table；.parquet/.pq → Table（需 :allow-external）；其它扩展名 → Str。

**说明 / 边界**

- 不加 :allow-external 时 .csv 走纯 Raku 解析器、不依赖 DuckDB。
- DSL 版本未暴露 :max-rows（Shell 的 `open --limit N` 或 Rakuish::Data::open-data 可用）。
- TSV 用 stream($path, :format<tsv>)。

**示例**

```raku
my $t = open-data('sales.csv');
my $typed = open-data('sales.csv', :allow-external);
my $semi = open-data('semi.csv', :allow-external,
                     :csv-options({ delimiter => ';', header => False }));
open-data('run.parquet', :allow-external);
```

相关：`save-data`、`to-table`、`stream`

#### `save-data`

```raku
save-data($path, $value, Bool :$pretty = True, Bool :$allow-external = False, Int :$batch-size, :%csv-options = {})
```

按扩展名把值写成 JSON / CSV / Parquet / Arrow 或纯文本。

**参数 / 选项**

- $path — 目标路径；经会话 resolve 与 root 校验。
- $value — Table / Hash / 行列表 / Duckula::Frame / 标量。
- :$pretty — JSON 缩进，默认 True。
- :allow-external — .parquet/.pq 必需；.csv 加此开关才走 DuckDB COPY 并支持 :csv-options。
- :$batch-size — .arrow/.feather/.ipc 每个 RecordBatch 的行数（多批写）。
- :%csv-options — CSV 写出方言（仅 .csv + :allow-external）：delimiter / quote / escape / header / nullstr。

**返回**

- 常规文本路径返回 WriteResult；:allow-external 的 CSV/Parquet 与 Arrow 写出返回 True。

**说明 / 边界**

- Duckula::Frame 会先物化成 Table 再写盘。
- 写 CSV 方言时 skip / all-varchar 会被明确拒绝。

**示例**

```raku
save-data('out.json', $t);
save-data('out.csv', $t);
save-data('out.parquet', $t, :allow-external);
save-data('big.arrow', $t, :batch-size(50_000));
```

相关：`open-data`、`to-table`

#### `to-table`

```raku
to-table($x --> Rakuish::Data::Table)
```

把消费值统一转成 Table：Table 原样返回、Duckula::Frame 物化、其余按行构造。

**参数 / 选项**

- $x — Table / Duckula::Frame / Hash / 行列表（Positional of Hash/Pair/Associative）。

**返回**

- Rakuish::Data::Table。

**说明 / 边界**

- 需要手工从任意 Hash 列表造表时等价于 Rakuish::Data::Table.from-rows($x)。

**示例**

```raku
my $t = to-table([{ a => 1 }, { a => 2 }]);
my $df = to-table($frame);
```

相关：`open-data`、`sql`、`describe`

#### `stream`

```raku
stream($x, Str :$format = '', Regex :$pattern, :@names, Bool :$allow-network = False, Int :$max-bytes, Int :$timeout-ms, :%headers = {}, :%csv-options = {} --> Stream)
```

结构化管道入口：把文本 / 文件 / Result / Table / Cursor / Hash / Frame 变成惰性记录流。

**参数 / 选项**

- $x — URL / Str / IO::Path（文本解析）、Result（需 ok，默认按行）、Table / Cursor / Frame / Hash / Positional。
- :format — lines（默认）/ csv / tsv / json / jsonl / pattern；只对文本来源有意义。
- :pattern / :@names / :%csv-options — pattern 正则与命名捕获列、CSV 方言。
- URL 相关：:allow-network / :max-bytes / :timeout-ms / :%headers。

**返回**

- Rakuish::Data::Stream（惰性记录序列，每条记录是 Hash）。

**说明 / 边界**

- 惰性阶段：where / select / drop / map / add-column / limit / skip；物化阶段：sort-by / unique / count-by / group-by。
- 出口：table / text / json / csv / lines / rows / column / count / sum / mean / min / max / each / first-row。
- 组合：exec(程序, 参数, :format<lines|csv|tsv|json>) 边算边喂 stdin；zip / join / interleave / append / tee。
- 一次性来源（Cursor / 子进程通道）二次消费会抛错，不静默给空。

**示例**

```raku
stream('a,b' ~ "\n" ~ '1,2', :format<csv>).where({ .<a> eq '1' }).table;
stream(cmd-result('! find . -name "*.raku"')).count;
stream(ls-table('.')).where({ .<type> eq 'file' }).sort-by('size').table;
```

相关：`open-data`、`cmd-result`

#### `sql`

```raku
sql($source, Str $query, Str :$name = 't')
```

用 DuckDB 对内存 Table 执行 SQL，返回 Table。

**参数 / 选项**

- $source — 单个 Table，或「表名 => Table」的 Hash（键即 SQL 里的表名）。
- $query — SQL 查询字符串。
- :name — 单个 Table 时在 SQL 里注册的表名，默认 't'。

**返回**

- Rakuish::Data::Table。

**说明 / 边界**

- 需要可选依赖 DB::DuckDB + Duckula；底层走 Table → 临时 Arrow IPC → Duckula → Table。
- $source 既不是 Table 也不是 Associative 时抛 X::Rakuish::Data。

**示例**

```raku
sql($t, 'select kind, count(*) c from t group by 1');
sql({ a => $t1, b => $t2 }, 'select * from a join b using (k)');
```

相关：`open-db`、`describe`

#### `describe`

```raku
describe($value, Int :$sample = 3 --> Table)
```

返回值的列摘要 Table（Table 走值摘要，Duckula::Frame 走 SQL 聚合，字符串表名走会话 Engine）。

**参数 / 选项**

- $value — Rakuish::Data::Table / Duckula::Frame / 已在会话 Engine 注册的表名（Str）。
- :$sample — 样例值个数，默认 3（范围 0..20）。

**返回**

- Table，固定列：name / type / nullable / non_null / distinct / total / sample。

**说明 / 边界**

- 字符串表名需要先在 REPL 里 open-db(...) 注册 Engine，否则抛 X::Rakuish::Unsupported。
- 聚合失败时对应列统计留空，不编造数字。

**示例**

```raku
describe($t).where({ .<nullable> });
describe('sales');   # 需先 open-db(...)
```

相关：`open-db`、`sql`

#### `chart`

```raku
chart($data, Str :$type = 'bar', Str :$x = '', Str :$y = '', Str :$title = '', Str :$out = '', Bool :$no-open = False, Int :$bins = 0, Int :$limit = 0, Bool :$text = False, Str :$to = 'auto', Str :$backend = 'auto' --> Str)
```

把内存中的数据画成图表：默认生成自包含 HTML 并打开浏览器；:text 返回终端 ASCII 图字符串。

**参数 / 选项**

- $data — Table / 行数组 [{...}] / 列式 Hash { x => [..] } / 单层分类 Hash { a=>1 } / 纯数值数组；Duckula::Frame 也接受。
- :type — bar（默认）/ line / scatter / hist。
- :$x / :$y — 列名；省略时自动推断（y 取第一个数值列，x 取第一个非数值列或行号）。
- :$title / :$out — 标题与输出路径。
- :$no-open — 只生成文件，不拉起浏览器。
- :$bins / :$limit — 直方图分箱数（0=默认）/ 读取行数上限。
- :$text — True 时返回 ASCII 图 Str，不落盘、不开浏览器。
- :to — 输出形态：auto（默认）/ html / svg / png / dumb / text。
- :backend — auto / native / gnuplot / py / terminal / plotext / quickcharts；显式不可用或格式不支持时直接报错，不静默换后端。

**返回**

- Str：默认是生成的 HTML/图片文件路径；:text（或文本后端 / :to<text>）返回图文本本身。

**说明 / 边界**

- REPL 里内存值必须写 chart($t)；`chart $t` 无括号会被 Shell 当成文件名。
- 失败抛 X::Rakuish::Data；浏览器启动失败只 warn，文件路径照常返回。
- Text::Plot / gnuplot / matplotlib / plotext / Terminal::QuickCharts 都是运行期可选依赖。

**示例**

```raku
chart($t);
chart($t, :type<line>, :x<month>, :y<amount>, :no-open);
chart($t, :text);
chart([3, 5, 4], :text, :type<hist>);
```

相关：`describe`

#### `open-db`

```raku
open-db($path = ':memory:', Str :$engine = 'duckdb', Bool :$read-only = True, Bool :$safe = True)
```

打开 DuckDB 或 SQLite 数据引擎，并注册为当前会话 Engine（供 describe / SQL 补全使用）。

**参数 / 选项**

- $path — 数据库路径，默认 ':memory:'；普通路径经会话 resolve 与 root 校验。
- :engine — 'duckdb'（默认）或 'sqlite'；未知值抛 X::Rakuish::Unsupported。
- :$read-only — 默认 True（只读）。
- :$safe — 默认 True（受控引擎，禁外部文件）。

**返回**

- 引擎对象：支持 query / execute / cursor / cursor 分批 / tables / schema / describe / begin / commit / rollback / close 等。

**说明 / 边界**

- duckdb 需 zef install DB::DuckDB；sqlite 需 DB::SQLite。
- 脚本 / 非 REPL 上下文没有 $*RAKUISH-SESSION，注册步骤安静跳过，但引擎对象仍正常返回。
- 快照不保存连接；崩溃恢复后需重新 open-db(...)。

**示例**

```raku
my $db = open-db(':memory:', :!read-only);
$db.execute('create table t (x int)');
$db.execute('insert into t values (?)', 1);
$db.query('select * from t').to-text;
$db.close;
```

相关：`sql`、`describe`

### 并行、计时与显示

#### `peach`

```raku
peach(@items, &code, Int :$degree = 4 --> List)
```

并行 map：按 degree 并发处理列表，保持输入顺序返回结果。

**参数 / 选项**

- @items — 输入列表。
- &code — 对每个元素调用的回调。
- :$degree — 并发度，默认 4（下限 1）。

**返回**

- List：按输入顺序排列的映射结果。

**说明 / 边界**

- 底层用 @items.hyper(:degree, :batch(1)).map(&code).List；回调抛异常会传给调用方。

**示例**

```raku
my @sizes = peach(ls('docs'), { .s }, :degree(4));
```

相关：`timed`、`bench`

#### `timed`

```raku
timed(&body, Int :$repeat = 1 --> Result)
```

计时执行回调（可重复 N 次），返回带 elapsed / value 的 Result。

**参数 / 选项**

- &body — 零参回调。
- :$repeat — 重复次数，默认 1（下限 1）；只保留最后一次的返回值。

**返回**

- Result：ok=True、op=timed、value=最后一次返回值、elapsed=总耗时 Duration。

**说明 / 边界**

- 普通 sub 不是 magic；回调里的异常不会被吞，会照常抛出。

**示例**

```raku
my $r = timed { ls('docs', :recursive) };
$r.elapsed; $r.value.elems;
```

相关：`bench`

#### `bench`

```raku
bench(&body, Int :$repeat = 5 --> Result)
```

重复计时取 min / mean / max / total，返回结构化 Result。

**参数 / 选项**

- &body — 零参回调。
- :$repeat — 重复次数，默认 5（下限 1）。

**返回**

- Result：op=bench；.value 是 Hash（repeat / min / max / mean / total / value），.out 是格式化摘要，.elapsed 是总耗时。

**示例**

```raku
my $r = bench({ open-data('big.csv') }, :repeat(3));
$r.value<mean>;
```

相关：`timed`

#### `display`

```raku
display($value, Str :$id = '')
```

在格内立即显示一个值（可多次调用）；不产生 Out[n]、不改 _。

**参数 / 选项**

- $value — 任意值；实现 to-mime(--> Hash) 的值按 MIME 渲染，否则走内置分派。
- :$id — 为 update_display_data 预留，当前忽略。

**返回**

- Rakuish::Display::Shown 哨兵（Session 忽略它，不占结果编号）。

**说明 / 边界**

- notebook 会话里收集成 display_data 帧；TTY / 管道直接写 stdout 降级文本。
- 配套包装类：HTML / Markdown / JSON-Wrap / SVG / PNG / Latex / JS。

**示例**

```raku
display(HTML.new('<b>重要</b>'));
display(Markdown.new("# 标题\n正文"));
display(JSON-Wrap.new({ a => 1 }));
```

相关：`HTML`、`Markdown`、`JSON-Wrap`、`SVG`、`PNG`、`Latex`、`JS`

#### `HTML`

```raku
HTML.new(Str $text)
```

富文本 HTML 包装类；给 display() / notebook 输出 text/html，终端降级为去标签文本。

**参数 / 选项**

- $text — HTML 源文本。

**返回**

- HTML 实例：.text 原文；.Str / .gist 去标签、解实体、压空白的纯文本；.to-mime 给 text/html + text/plain。

**示例**

```raku
display(HTML.new('<h1>Hi</h1>'));
```

相关：`display`、`Markdown`

#### `Markdown`

```raku
Markdown.new(Str $text)
```

Markdown 包装类；给 notebook 输出 text/markdown，终端按原文显示。

**参数 / 选项**

- $text — Markdown 源文本。

**返回**

- Markdown 实例：.text / .Str 原文；.to-mime 给 text/markdown + text/plain。

**示例**

```raku
display(Markdown.new("## 标题\n正文"));
```

相关：`display`、`HTML`

#### `JSON-Wrap`

```raku
JSON-Wrap.new($value)
```

JSON 包装类；把任意可 JSON 化的值作为 application/json 显示。

**参数 / 选项**

- $value — 要序列化的值（Hash / List / 标量等）。

**返回**

- JSON-Wrap 实例：.value 原值；.Str 是 pretty JSON 文本；.to-mime 给 application/json（紧凑）+ text/plain（pretty）。

**示例**

```raku
display(JSON-Wrap.new({ ok => True, n => 3 }));
```

相关：`display`、`HTML`

#### `SVG`

```raku
SVG.new(Str $text)
```

SVG 薄包装类；给 notebook 输出 image/svg+xml，终端只显示摘要。

**参数 / 选项**

- $text — 完整 SVG 源文本。

**返回**

- SVG 实例：.text 原文；.Str 原文；.gist 摘要；.to-mime 给 image/svg+xml + text/plain。

**说明 / 边界**

- 可直接嵌入图表：display(HTML.new(chart-svg(...))) 或 SVG 包装。

**示例**

```raku
display(SVG.new('<svg>…</svg>'));
```

相关：`display`、`PNG`、`HTML`

#### `PNG`

```raku
PNG.new(Str $base64)
```

PNG 薄包装类；接收已编码的 base64 字符串，给 notebook 输出 image/png。

**参数 / 选项**

- $base64 — 已编码的 PNG base64 字符串（本类不引 Base64 依赖，需自行编码）。

**返回**

- PNG 实例：.base64 原文；.Str 摘要；.to-mime 给 image/png + text/plain。

**示例**

```raku
display(PNG.new($base64));
```

相关：`display`、`SVG`、`HTML`

#### `Latex`

```raku
Latex.new(Str $text)
```

LaTeX 薄包装类；给 notebook 输出 text/latex，终端显示原文。

**参数 / 选项**

- $text — LaTeX 源文本。

**返回**

- Latex 实例：.text / .Str 原文；.to-mime 给 text/latex + text/plain。

**示例**

```raku
display(Latex.new('\frac{a}{b}'));
```

相关：`display`、`Markdown`

#### `JS`

```raku
JS.new(Str $text)
```

JavaScript 薄包装类；给 notebook 输出 application/javascript，终端只显示摘要。

**参数 / 选项**

- $text — JavaScript 代码文本。

**返回**

- JS 实例：.text 原文；.Str / .gist 摘要；.to-mime 给 application/javascript + text/plain。

**示例**

```raku
display(JS.new('console.log(1);'));
```

相关：`display`、`HTML`

<!-- DSL-API:END -->

---

更完整的条款和测试对应关系见 [`SPEC.md`](../SPEC.md) 与 [`HANDOFF.md`](../HANDOFF.md)。
