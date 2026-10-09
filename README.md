# Rakuish

**双语言交互环境**：能跑 shell 脚本，也能执行 Raku 语句。**只支持 Linux。**

用 Raku 实现的 IPython 式 eval 环境 —— REPL 里默认求值 Raku 表达式（结果按 `Out[n]`
显示），`!` 前缀把整行交给真正的 `sh`，`%` 前缀是 magic 命令（`%run` 跑整个脚本等）。

## 当前状态

设计提案在 [`docs/DESIGN.md`](docs/DESIGN.md)。按顺序推进中：

| 组件 | 状态 |
|---|---|
| 交互层依赖（Prompt / Terminal::LineEditor / Commands） | ✅ 已装，两个实现都能 `use` |
| `Rakuish::Incomplete`（多行输入判定） | ✅ 34 条断言，**MoarVM 与 rakupp 两个实现上都全绿** |
| `Rakuish::Platform`（实现差异隔离层） | ✅ 25 条断言，两个实现全绿 |
| `Rakuish::Eval`（快档求值 + `Out[n]` + 错误渲染） | ✅ 44 条断言，两个实现全绿 |
| `Rakuish::Loop`（交互主循环：分流 / 多行 / magic） | ✅ 22 组，两个实现全绿 |
| `Rakuish::Slow`（慢档：真 sh 跑 shell） | ✅ 17 组，两个实现全绿 |
| `%run` 跑整脚本（带汇总块 + `--numbers` 行号） | ✅ 已完成（t/07-summary.t、t/08-run.t，各 4 组，两实现全绿） |
| TAB 补全（`complete-at`：magic / shell 命令 / store 键 / 文件名） | ✅ 已完成（t/09-complete.t，5 组，两实现全绿） |
| `%time` 计时求值（`%time 表达式` → `Out[n]` + 耗时框） | ✅ 已完成（t/10-time.t，两实现全绿） |
| `%load` 载入文件进 workspace 并保留状态（`%load 文件 [-r A-B] [-s 名称]`） | ✅ 已完成（t/11-load.t，两实现全绿） |
| Ctrl-C 中断（REPL 保活 + `已中断（Ctrl-C）` 提示；`%run` 脚本被真正杀掉） | ✅ 已完成（t/12-ctrlc.t，4 组，两实现全绿 + 真实 SIGINT 冒烟） |
| 会话持久化（`.repl` 重放：启动自动恢复 %STORE；`%repl` 看/关/开/清空） | ✅ 已完成（t/13-repl.t，9 组，两实现全绿 + 真实 run-loop 跨会话冒烟） |

自写的多行判定不是权宜之计：**两个 Raku 实现在这件事上都靠不住**。rakupp 既没有
`<HERE>` 位置标记，也不区分"未写完"与"写错了"（`1 +` 和 `1 +)` 的消息一模一样），
所以只能自己扫。它是纯逻辑，因此在两个实现上行为一致 —— 这正是
[Platform 层隔离](docs/DESIGN.md)思路的第一块试金石。

## 运行 REPL

项目是"教学型"双语言 REPL，直接跑 `bin/rakuish` 即可（需要 tty / 真实尺寸的 pty）：

```bash
# 方式一：显式用 raku 跑（和开发环境一致，最稳）
raku bin/rakuish

# 方式二：加可执行位后直接跑（已加好）
./bin/rakuish
```

模块搜索路径按脚本自身位置推算，所以从任意目录调用都能找到 `lib/`，不依赖当前工作目录。

依赖 `Prompt` 模块（提供 LineEditor 行编辑器 / TAB 补全）。若缺失，启动会给出一句人话提示：

```bash
zef install Prompt
```

在 WSL 里照 `## 开发` 的 `rakuish-dev` 流程用干净 PATH 启动最稳：

```bash
~/bin/rakuish-dev raku bin/rakuish
```

## 安装（作为 Raku 模块）

Rakuish 是一个标准 Raku 发行版（见 `META6.json`）。用 zef 安装后即可获得 `rakuish`
命令与 `Rakuish::*` 模块：

```bash
# 方式一：从源码目录安装（读取 META6.json，自动拉取 Prompt / Commands 依赖）
zef install .

# 方式二：走项目自带脚本（等价于上面，并顺手给 bin/rakuish 加可执行位）
bash tools/install.sh

# 卸载
zef uninstall Rakuish
# 或：bash tools/uninstall.sh
```

安装后依赖 `Prompt`（行编辑器 / TAB 补全）与 `Commands`（magic 分发）会一并装上；
`bin/rakuish` 会被装到 Raku 的 bin 目录，直接进入 PATH。

> 注意：本项目**只支持 Linux**（LineEditor 依赖真实 pty，且 `%run` 走真 `sh`）。

## 核心设计（摘要，详见设计文档）

| | 快档 | 慢档 |
|---|---|---|
| 谁执行 | 自身进程（Raku `EVAL` / shell 内建 / 纯 Raku 函数） | 真 `sh` 子进程 |
| 输入 | 无前缀 | `!cmd`、`%run s.sh` |
| 输出 | Raku 值 → `Out[n]`（**不靠 `$?` 猜**） | 继承 fd1 直通：流式 + 原生 ANSI 颜色原样透传 |
| 状态 | 活在 Workspace，跨 cell 保留 | 脚本自己的进程，跑完即销毁 |

**关键原则：别用 Raku 模拟 shell 跑脚本。** 整个 `.sh` 原样 spawn 出去，
`local` / `$$` / `IFS` / heredoc / 子 shell / 退出码全部由真 `sh` 负责，
一行都不用模拟。

## 与前作的关系

前作 `raku-shell`（Windows 版 POSIX shell，阶段十七、15 套件全绿）已于 2026-10-09
**冻结归档**，在 Windows 侧保留作为参考实现。**不搬它的执行内核，按 Linux 重写** ——
Linux 上 `run(:in)` 可用、参数原样传递、没有文本句柄 CRLF、信号投得出去，
要绕的坑根本不存在。详见设计文档第 0.1 节。

## 开发

项目在 WSL 原生文件系统（`~/Rakuish`）—— Linux-only 项目不该放在 `/mnt/c` 那种
DrvFs 上：行尾、权限、文件锁语义都不对，实测慢 10-15%。

### 先过 `rakuish-dev`

**WSL 默认继承 Windows 的 PATH**，里面混着 `/mnt/c/rakudo/bin` 与
`/mnt/c/rakudo/share/perl6/site`；而且 WSL 裸环境下 `raku` **根本不在 PATH 上**
（Windows 那份 MoarVM 只在 `/mnt/c/rakudo`）。两个后果：

- 直接 `raku` 可能跑到 Windows 那份 Rakudo 上，装的模块落错地方
- 忘了写绝对路径就`command not found`，而 `which -a raku` 是空的 —— 看不出原因

所以所有命令都套一层：

```bash
~/bin/rakuish-dev <命令>          # 重建干净 PATH 后执行
~/bin/rakuish-dev raku t/01-incomplete.t
```

它做三件事：把 `RAKU_ROOT`（rakubrew 2026.09 的 install/bin）放到 PATH 首位、
清空 `RAKULIB`/`PERL5LIB`/`PERL6LIB`、删掉全部 `/mnt/c` 条目。

### 两个 Raku 实现都用来验证

```bash
cd ~/Rakuish
bash tools/run-all.sh     # 全套件 × 两实现，汇总写 tmp/all.log
```

**任何改动都要在两个实现上各跑一遍**，这是 Platform 层隔离的验收标准：
纯逻辑部分两个实现必须逐条断言一致，差异只允许留在 Platform 里。

`run-all.sh` **同时报退出码和 `not ok` 计数** —— 本项目踩过：测试崩在中途
（后面的 subtest 根本没跑）时 `not ok` 计数是 0 但退出码非 0，只看计数会把
"测试崩了"当"全绿"。

实现差异清单见设计文档第 0.1 节，隔离方式见「Platform 层」一节。

### 主循环的结构约定

**「读一行」被做成可注入的 Callable**（`reader-from` 返回一个按顺序给元素、
取完给 Nil 的闭包），主循环本体 `drive(&read-line)` 只依赖这个 Callable。
于是判定 / 分流 / 渲染全都能单元测试（18 组），真读终端那段由
`tools/repl-smoke.raku` 在 pty 里冒烟。

这个拆分不是洁癖：读一行是库的活，而"这一行该续行吗 / 该走哪档 /
Out[n] 是几"才是本项目自己的逻辑 —— 后者才是值得测的部分。

分流规则（显式前缀，**不做自动判别**）：

| 输入 | 走向 |
|---|---|
| `1 + 1` | 快档 Raku 求值 |
| `%time` / `%help` | magic 命令（`Commands` 承载，自带唯一前缀缩写） |
| `!ls -l` | 慢档 shell —— **默认直通**，流式与原生 ANSI 都保住 |
| `! --numbers cmd` | 慢档 + 捕获并给行号 `1 │ …`（加工必然失去流式） |
| 没写完（如 `1 +`） | 续行，提示符变成 `      ....1> ` |
| `%repl` / `%STORE{...}` | `%repl` 看/关/开/清空会话记录；`%STORE{'k'} = v` 是跨 cell 状态主 API（按 Raku 求值，不再误判 magic） |

### 会话持久化（`.repl` 重放）

每次启动会自动把"会改变 workspace 状态的输入"追加进 transcript 文件
（默认 `~/.rakuish/repl.raku`，可用环境变量 `RAKUISH_REPL` 覆盖），下次启动
重放它以恢复 `%STORE` 等跨 cell 状态——典型教学场景："关机后恢复工作台"。

- **记什么**：普通 Raku 行、`%time`、`%load`（都最终走 EVAL，状态会留下）。
- **不记什么**：`%run`（脚本重跑有副作用）、`%quit`/`%exit`/`%help`（无意义）、
  `%repl` 自身（自指的元命令）。失败的 Raku cell 也不记，避免把错误行永久固化。
- **`%repl`**：`%repl`（或 `%repl status`）看当前路径/条数/开关；`%repl off` 关记录
  （本会话）、`%repl on` 开、`%repl clear` 清空文件。
- 重放时打印 `↻ 重放 N 条输入（%repl clear 清空 · %repl off 关闭记录）`。

文件格式就是一行条 REPL 输入；多行 cell 用多行存、回放时按同样规则重新拼。

**慢档为什么这样设计**：两个实现上实测确认 `run()` 不接返回值就**继承 fd1**，
于是输出流式直通、`\033[31m` 这类原生 ANSI 原样保留 —— 这在 Linux 上是
**免费**的。代价是拿不到输出内容，所以要加工（行号/汇总）必须显式要求。
`!` 选项写**前置**（`! --numbers cmd`），与 IPython 的 magic 同一约定：
末尾的 `--numbers` 分不清是选项还是传给程序的参数。

### 交互层依赖已装齐

`Prompt` 0.0.11/ `Terminal::LineEditor` 0.0.23 / `Commands` 0.0.9装在 MoarVM 侧
（经 `zef`，源 `360.zef.pm`），**rakupp 侧三个模块也都能 `use`**。

装的时候踩到两件事，记下来免得重踩：

1. **`zef` 不在 Raku 的 site 目录里**，是 rakubrew 的本地源码仓库
   （`~/.rakubrew/repos/zef`，v1.1.4）。用 wrapper 跑：
   `~/.local/bin/zef` → `raku -I<repo>/lib <repo>/bin/zef`
2. **`Terminal-API` 的测试需要有真实尺寸的 pty**。无 pty 时 `get-config` 直接抛错；
   `script -qec` 造出的 pty 尺寸是 0×0，于是「Terminal size is sane」失败。
   正确做法：`script -q -c "stty rows 40 cols 120; zef install ..." /dev/null`

### `Prompt` 的一个 API 陷阱

`$p.history` 返回的是**你传给 `:history` 的那个 `IO::Path`**，不是历史条目数组：

```raku
my $p = Prompt.new('LineEditor', :history($h));
say $p.history.^name;    # IO::Path
say $p.history;           # /home/zby/.xxx  ← 是路径，不是历史内容
```

于是 `$p.history.elems` 会返回**路径字符串的长度**，看起来像「历史只有 1 条」
（IO::Path 有 1 个分量）。要读历史内容得自己维护数组，别信`.history`。

## 目标平台

Linux（x86_64 / aarch64）。需要 Raku —— CI 与本地都用
[rakudo-star](https://rakudo.org/) 的原生发行版。