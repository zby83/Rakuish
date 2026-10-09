# Rakuish

**双语言交互环境**：能跑 shell 脚本，也能执行 Raku 语句。**只支持 Linux。**

用 Raku 实现的 IPython 式 eval 环境 —— REPL 里默认求值 Raku 表达式（结果按 `Out[n]`
显示），`!` 前缀把整行交给真正的 `sh`，`%` 前缀是 magic 命令（`%run` 跑整个脚本等）。

## 当前状态

设计提案在 [`docs/DESIGN.md`](docs/DESIGN.md)。按顺序推进中：

| 组件 | 状态 |
|---|---|
| `Rakuish::Incomplete`（多行输入判定） | ✅ 34 条断言，**MoarVM 与 rakupp 两个实现上都全绿** |
| `Rakuish::Platform`（实现差异隔离层） | ✅ 25 条断言，两个实现全绿 |
| `Rakuish::Eval`（快档求值 + `Out[n]` + 错误渲染） | ✅ 44 条断言，两个实现全绿 |
| 慢档直通（`!` / `%run`）、`%magic`、交互主循环 | ⬜ 未开始 |

自写的多行判定不是权宜之计：**两个 Raku 实现在这件事上都靠不住**。rakupp 既没有
`<HERE>` 位置标记，也不区分"未写完"与"写错了"（`1 +` 和 `1 +)` 的消息一模一样），
所以只能自己扫。它是纯逻辑，因此在两个实现上行为一致 —— 这正是
[Platform 层隔离](docs/DESIGN.md)思路的第一块试金石。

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

两个 Raku 实现都用来验证：

```bash
# MoarVM（rakubrew 2026.09）—— 生态完整
~/.rakubrew/versions/moar-2026.09/install/bin/raku t/01-incomplete.t
# rakupp（C++ 实现）—— 目标载体，生态缺失
~/.rakupp/bin/rakupp t/01-incomplete.t
```

实现差异清单见设计文档第 0.1 节（11 项），隔离方式见「Platform 层」一节。

## 目标平台

Linux（x86_64 / aarch64）。需要 Raku —— CI 与本地都用
[rakudo-star](https://rakudo.org/) 的原生发行版。