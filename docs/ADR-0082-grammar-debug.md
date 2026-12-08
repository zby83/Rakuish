# ADR-0082：grammar / regex 调试（`gprof` / `gdebug` / `rxdebug`，独立子进程）

- **日期**：2026-12-09
- **对象**：`main` @ 1.17.0
- **状态**：已实施
- **输入**：在 debug 模式之外补上 regex / grammar 调试；硬约束是「不碰主进程、不碰执行引擎」
- **完整设计**：[`DESIGN-DEBUGGER.md`](DESIGN-DEBUGGER.md) §11（Phase 2）
- **相关**：[ADR-0081](ADR-0081-debugger.md)（单步调试）、
  [ADR-0021](ADR-0021-engine-process.md)（引擎进程隔离）、
  [ADR-0067](ADR-0067-command-table.md)（会话命令表）、
  [ADR-0071](ADR-0071-session-split-freeze.md)（拆分冻结）
- **影响条款**：V-408

## 1. 问题

单步调试（ADR-0081）解决的是**过程内**断点 / 单步，对象是普通代码。regex / grammar
的调试是另一种活：要看的是**规则向量的回溯轨迹**（Grammar::Tracer）与**每条规则
花了多少时间 / 被调用多少次**（Grammar::Profiler::Simple），以及**逐规则单步**
（Grammar::Debugger）。这些能力都在 Raku 生态里现成，不需要、也不应该自己实现。

问题只在于怎么把它们接进会话，同时不把 `Grammar::Debugger` 这类会改写 `EXPORTHOW`
的模块加载进 REPL 进程，也不让用户脚本的求值混进主进程。

## 2. 决定

**三个顶层命令，全部在独立子进程里跑，父进程只做参数处理与输出中继。**

| 命令 | 子进程模块 | 交互 |
|---|---|---|
| `gprof <脚本> [参数…]` | `Grammar::Profiler::Simple` + 报告模块 | 跑完打印规则耗时表 |
| `gdebug <脚本> [参数…]` | `Grammar::Debugger` | 父进程逐行转发 stdin |
| `rxdebug <正则> <文本>` | `Grammar::Tracer` | 生成临时脚本，整段 `parse` |

1. **不复用 ADR-0081 的内核**：单步调试的状态机、断点表、协议客户端都建立在
   MoarVM 远程调试协议上；grammar 调试是纯 stdout 文本，硬套只会多一层翻译。
   两者共享的只有「独立子进程 + 收尾」这一点，已经由 `Debug::Grammar::Runner`
   承担。
2. **父进程零加载**：模块存在性用 `$*REPO.resolve` 判断，不在父进程 `use`。
   `Grammar::Profiler::Simple` 会安装 `EXPORTHOW`，进了 REPL 进程会污染后续编译。
3. **cwd 用环境变量传递**：Rakudo 2026.11 / Windows 实测 `Proc::Async` 的 `:cwd`
   与 `:env` 都被忽略。父进程临时把 `RAKUISH_DEBUG_CWD` 写进 `%*ENV`，spawn
   后立即删除；子进程用 `-M Rakuish::Debug::Grammar::Chdir` 在脚本 mainline 里
   `chdir`（`BEGIN` 在预编译后不重放，不可用）。
4. **交互只转发行**：`gdebug` 不解释 `Grammar::Debugger` 的输出，也不解析它的
   提示符；父进程只从 `read-line` 读一行写进 stdin，`q` / `quit` / EOF 结束。
5. **记账**：整条命令在 `LEAVE` 里 `!mark-recorded`，不占 `Out[n]` / history /
   cell；引擎 / notebook 模式（`input-handler` 已注入）直接拒绝。

## 3. 模块划分

```text
Rakuish::REPL::Session::GrammarDebug   !cmd-gprof / !cmd-gdebug / !cmd-rxdebug
        └─ Rakuish::Debug::Grammar::Runner        子进程执行器（spawn / 写 stdin / 超时 / kill）
Rakuish::Debug::Grammar::ProfilerReport            END 里打印规则耗时表
Rakuish::Debug::Grammar::Chdir                     mainline 里读环境变量切目录
```

- `Runner` 只做进程编排：spawn、stdout / stderr 中继、写 stdin、超时、kill。
  它不解释任何调试语义；三个命令各自决定怎么用它。
- `ProfilerReport` 的 `END` 与脚本的 `END` 是 LIFO：脚本先结束，报告后打印。
  必须两个 `-M` 同时给（只给报告模块时 `get-timing()` 为空）。
- `rxdebug` 的临时脚本写在 `$*TMPDIR`，用单引号行拼接生成（双引号里的 `{` 会被
  当成块插值）；`LEAVE` 里先 `stop` 再 `unlink`。

## 4. 关键边界

- **输出的归属**：子进程输出逐块直写当前 `$*OUT`，不经过 `Rakuish::Display`，
  也不进 `Out[n]`。gdebug 的大段 trace 在 `Runner` 里有 4 MiB 上限。
- **子进程收尾**：父进程用 `LEAVE` 调 `stop`；`gdebug` 的等待上限 10 秒，超时即
  kill。不留孤儿。
- **超时只对非交互路径**：`gprof` / `rxdebug` 由脚本自然结束；`gdebug` 由用户
  的 `q` 结束，二者都不设自动超时（与单步调试「用户控制节奏」一致）。
- **不注入会话状态**：子进程只看到脚本、`@*ARGS` 与会话 cwd；会话变量 / `use`
  / 闭包不传过去。
- **不改 `source` / `run` 语义**：脚本仍是子进程里的完整程序，不是逐格喂
  `eval-line`。

## 5. 不做的事

- 不做 grammar / regex 的图形化 trace 界面（Anolis 留给后续，与单步调试同）。
- 不解析 `Grammar::Debugger` 的输出做结构化断言；那是用户与子进程之间的事。
- 不在父进程里 `use` 任何 `Grammar::*` 模块。
- 不在 `gdebug` 里代答 `Grammar::Debugger` 的交互问题（只转发行）。
- 不把 grammar 调试挂到 ADR-0081 的 `debug` 命令下：两者内核不同、依赖不同、
  失败模式不同，合成一个入口只会让用法模糊。

## 6. 验证

- 离线：`t/113-grammar-debug.t` 覆盖命令表派发（op）、用法文案、参数校验、
  脚本不存在、引擎 / notebook 拒绝，以及用法路径不写 history。
- live：同一测试由 `RAKUISH_GRAMMAR_LIVE=1` 门控，分别验证 `gprof` 的规则表与
  会话 cwd（Chdir 生效）、`rxdebug` 的 `MATCH` 输出、`gdebug` 的 `q` 退出；缺
  对应模块时逐项 skip。
- 结构：`t/91` 命令表 26 → 29 项、`t/95` 第十个 role 与行数上界 2,650。

## 7. 代价

- `Grammar::Profiler::Simple` / `Grammar::Debugger` / `Grammar::Tracer` 是
  **可选运行时依赖**，不进 `META6.json` 的 `depends`；缺哪个就只有那一个命令
  不可用，并明确提示 `zef install`。
- 调试输出是纯文本，不做分页 / 高亮 / 折叠；终端看大段 trace 仍靠自己滚屏。
- 子进程的 cwd 依赖一个预载模块与一个环境变量（Rakudo 2026.11 的 `Proc::Async`
  限制），比直接 `:cwd` 多一步，但换来了跨平台一致。
