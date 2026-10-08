# raku-eval

**双语言交互环境**：能跑 shell 脚本，也能执行 Raku 语句。**只支持 Linux。**

用 Raku 实现的 IPython 式 eval 环境 —— REPL 里默认求值 Raku 表达式（结果按 `Out[n]`
显示），`!` 前缀把整行交给真正的 `sh`，`%` 前缀是 magic 命令（`%run` 跑整个脚本等）。

## 当前状态：**尚无功能代码**

设计提案在 [`../raku-shell/DESIGN-eval-env.md`](../raku-shell/DESIGN-eval-env.md)。
本仓库目前只有骨架，**故意不放功能代码** —— 因为还没有能跑 Linux 测试的环境，
写了也无法验证。放行 WSL 之后按设计文档第 7 节的顺序推进。

## 核心设计（摘要，详见设计文档）

| | 快档 | 慢档 |
|---|---|---|
| 谁执行 | rsh 进程内（Raku `EVAL` / shell 内建 / 纯 Raku 函数） | 真 `sh` 子进程 |
| 输入 | 无前缀 | `!cmd`、`%run s.sh` |
| 输出 | Raku 值 → `Out[n]`（**不靠 `$?` 猜**） | 继承 fd1 直通：流式 + 原生ANSI 颜色原样透传 |
| 状态 | 活在 Workspace，跨 cell 保留 | 脚本自己的进程，跑完即销毁 |

**关键原则：别用 Raku 模拟 shell 跑脚本。** 整个 `.sh` 原样 spawn 出去，
`local` / `$$` / `IFS` / heredoc / 子 shell / 退出码全部由真 `sh` 负责，
一行都不用模拟。

## 与前作的关系

[`../raku-shell`](../raku-shell)（Windows 版POSIX shell，阶段十七、15 套件全绿）
已于 2026-10-09 **冻结归档**。**不搬它的执行内核，按 Linux 重写** ——
Linux 上 `run(:in)` 可用、参数原样传递、没有文本句柄 CRLF、信号投得出去，
要绕的坑根本不存在。详见设计文档第 0.1 节。

## 目标平台

Linux（x86_64 / aarch64）。需要 Raku —— CI 与本地都用
[rakudo-star](https://rakudo.org/) 的原生发行版。