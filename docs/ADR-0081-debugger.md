# ADR-0081：单步调试模式（`debug <脚本>`，复用 MoarVM 调试服务器）

- **日期**：2026-12-09
- **对象**：`main` @ 1.16.0
- **状态**：已实施（Plain + Anolis TUI，见 [ADR-0083](ADR-0083-anolis-tui.md)）
- **输入**：为 Rakuish 增加过程内单步调试；硬约束是「不碰主进程、不碰执行引擎」
- **完整设计**：[`DESIGN-DEBUGGER.md`](DESIGN-DEBUGGER.md)（协议抓包、状态机、命令面、风险登记）
- **相关**：[ADR-0021](ADR-0021-engine-process.md)（引擎进程隔离）、
  [ADR-0061](ADR-0061-diagnostics-role.md)（诊断 / 渲染层）、
  [ADR-0067](ADR-0067-session-command-table.md)（会话命令表）、
  [ADR-0083](ADR-0083-anolis-tui.md)（Anolis 分屏 TUI）
- **影响条款**：V-407

## 1. 问题

既有 `debug` 只是 `tb` 的别名：回放**上一格失败**的异常与 backtrace，是
post-mortem。它进不了已经结束的那次求值，因为背后是逐格 `EVAL` —— Raku 的
`EVAL` 不留下可持久化、可单步的帧。

需要的是**过程内**调试：把脚本交给 MoarVM 自带的调试服务器执行，Rakuish
负责编排、断点与界面。

## 2. 决定

**单步调试交给独立的 debuggee 进程，Rakuish 只做客户端编排。**

1. `debug <脚本> [参数…]` 启动
   `raku --debug-port=<port> --debug-suspend <脚本>`，在独立进程里跑脚本；
   主 REPL 与 `Rakuish::Eval::Server` **一行不改**，调试期间引擎只是空闲。
2. `debug` 裸用保持旧行为（等价 `tb`），并在提示里说明「要单步调试请给脚本」。
3. 命令面（独立于 `SESSION-COMMANDS`，由 `Rakuish::Debug::Session` 解释）：
   `s/n/f/c`、`b/d/bl`、`p/l`、`bt`、`ls`、`threads`、`h/q`。
4. 调试会话**阻塞**主输入循环（与 `paste` 一致），不引入第二套事件源；
   引擎子进程里的 REPL 同样可用（1.23.5）：输出走 `chunk-handler`、输入走
   `input-handler`，由持有真终端的父进程代打代读，plain 前端不再要求
   进程 stdout 是终端。
5. 退出调试后回到普通会话，**不占 `Out[n]` / history**（用
   `!mark-recorded` 回滚记账）。

## 3. 模块划分

```text
Rakuish::REPL::Session::Debug   !cmd-debug：判环境、构造、收尾
        └─ Rakuish::Debug::Session      状态机 / 断点表 / 命令解释
              ├─ Rakuish::Debug::Protocol      协议客户端（唯一 socket 读写处）
              └─ Rakuish::Debug::Frontend      role：read-command / render-*
                    └─ Frontend::Plain         stdin/stdout，测试与降级用
```

- 协议层**不自己写 MessagePack**：复用 `MoarVM::Remote`（M0 实测 v0.0.5 已
  实现握手、断点、单步、栈、词法变量与句柄释放）。`Debug::Protocol` 只做三件事：
  把 Promise API 包成**带超时**的同步调用、归一化事件、翻译错误。
- `MoarVM::Remote` 是**可选运行时依赖**（`require` 加载），不进 `META6.json`
  的 `depends`；缺失时 `debug` 报「不可用」并提示 `zef install MoarVM::Remote`。
- `Debug::Session` 不依赖 `Rakuish::REPL::Session`，只接收脚本、参数、cwd、
  read-line 闭包与打印回调；反向适配由 `Session::Debug` 完成。

## 4. 关键边界

- **只连 `::1`**：Windows 实测 `--debug-port` 只绑定 IPv6 回环，
  `127.0.0.1` 探测会误判不可用。
- **每个请求带超时**（R7）：M0 观察到个别请求可能长时间无响应，
  超时归类为协议错误并杀 debuggee，不留孤儿进程。
- **`p` 只读词法变量，不求值表达式**：协议没有表达式求值；
  原生 int/num/str 直接显示值，对象只显示类型 / 句柄（必要时 decontainerize）。
  `p $x + 1` 明确报「只支持变量名」。
- **不注入会话状态**：debuggee 只看到脚本、`@*ARGS` 与 cwd；会话变量、
  `use`、闭包不序列化过去。
- **断点主键**：规范绝对路径 + 行号（`\`→`/`、去 `..`、盘符保留、大小写归一）。

## 5. 不做的事

- 不 attach 到已在运行的进程（只做启动时挂载）。
- 不在调试帧里执行任意 Raku 表达式。
- 不改 `source` 语义（它仍是会话内逐行执行）。
- 不把调试事件塞进 `Eval` 的请求 / 响应通道。
- 1.16.0 只交付 Plain 前端；Anolis 分屏 TUI 由 1.18.0 / ADR-0083 补齐，
  缺失时仍自动降级 Plain，不影响正确性。
- regex / grammar 调试**另案**（子进程 + `Grammar::Debugger`），不复用本内核。

## 6. 验证

- 离线：`t/112-debugger.t` 用假 `Protocol` 回放事件，覆盖命令面、词法变量、
  异常、退出与 `!cmd-debug` 的错误文案；live 冒烟由 `RAKUISH_DEBUG_LIVE=1`
  门控，缺 `MoarVM::Remote` 时 skip。
- 兼容：`debug` 裸用仍等价 `tb`（`t/91` 断言表项与派发）。
- 隔离：全程不向 `Rakuish::Eval::Client` 发请求，不触发其 SIGINT / 重启 /
  Job Object 逻辑。

## 7. 代价

- 调试器是**受限**的：没有 watch、没有表达式求值、没有 attach、没有多线程切换。
  这是协议能力与「不碰引擎」硬约束的直接结果，不是实现偷懒。
- 多一个可选依赖（`MoarVM::Remote`），但不装也能用其它所有命令。
