# 设计稿：单步调试模式（Debugger）

状态：**设计稿（M0 已实测通过，待评审）**
目标版本：1.16.0
M0 实测：2026-12-09，Rakudo Star v2026.11 / MoarVM 2026.11（Windows）
相关：ADR-0021（引擎进程隔离）、ADR-0061（Diagnostics role）、
ADR-0067（会话命令表）、1.15.0 网络输入源（沿用「边界表 + 决策记录」写法）

---

## 1. 问题与目标

现在 `debug` 只是 `tb` 的别名：它回放**上一格失败**的异常与 backtrace，
是 post-mortem（`lib/Rakuish/REPL/Session/Diagnostics.rakumod` 的 `!cmd-tb`）。
它进不了已经结束的那次求值，因为它背后是逐格 `EVAL` —— Raku 的 `EVAL`
不留下可持久化、可单步的帧。

本设计补的是**过程内**调试：把脚本交给 MoarVM 自带的调试服务器执行，
Rakuish 负责编排、断点与界面。

目标：

- `debug <脚本> [参数...]` 进入调试模式，在**独立进程**里跑脚本。
- 支持断点、单步（into / over / out）、继续、调用栈、当前帧词法变量、
  源码视图。
- 主 REPL 进程与 `Rakuish::Eval::Server` 执行引擎**一行不改**；
  调试期间引擎只是空闲，不参与任何调试请求。
- 无 TTY / Anolis 缺失时自动降级为纯文本调试提示符，测试可直接驱动。
- 退出调试后回到普通会话，`Out[n]` / history / perf 不受污染。
- Phase 2 预留 regex / grammar 调试入口，但**不复用**单步调试器内核。

非目标（本版明确不做）：

- attach 到已在运行的进程（只做「启动时挂载」）。
- 在调试帧里执行任意 Raku 表达式（协议只暴露词法变量读取，见 §5.3）。
- 图形化调试器、远程调试、多用户并发调试。
- 把会话已有的变量 / 声明注入 debuggee（见 §6.1）。
- 修改 `source` 的语义 —— 它仍然是「在当前会话里逐行执行」。

---

## 2. 用户形态

### 2.1 进入与退出

```text
rakuish> debug script.raku --flag x
[debug] 已挂起 script.raku（pid 12345，端口 47123）
[debug] 断点：无。用 b <行号> 设置，c 继续。
(dbg) b 12
[debug] 断点 1：script.raku:12
(dbg) c
[debug] 停在 script.raku:12（main）
  10  my $total = 0;
  11  for @rows -> $r {
  12      $total += $r<amount>;
  13  }
(dbg) p $r
{ amount => 42, id => 7 }
(dbg) n
[debug] 停在 script.raku:13（main）
(dbg) q
[debug] 已结束调试，debuggee 已退出。
rakuish>
```

- `debug` 不带参数：保持旧行为（等价 `tb` 回放上一格失败），只是提示
  「要单步调试请给脚本路径」。
- 调试会话是**阻塞**的：与 `paste` 一样占住当前输入循环，直到 `q` 或
  debuggee 结束。这样不需要给主循环引入第二套事件源。
- 引擎模式 / notebook 模式下 stdin 是协议流，`debug` 直接拒绝（与 `paste`
  同一判据：`self.input-handler.defined`）。

### 2.2 调试命令面

调试模式有独立命令集，由 `Rakuish::Debug::Session` 解释，**不进**
Session 的 `SESSION-COMMANDS` 表：

| 命令 | 别名 | 作用 |
|---|---|---|
| `step` | `s` | 单步进入（进入被调用者） |
| `next` | `n` | 单步跳过（不进入被调用者） |
| `finish` | `f` | 跑到当前帧返回 |
| `continue` | `c` | 继续运行到下一个断点 / 结束 |
| `break <file>:<line>` | `b` | 设断点；只给行号时用当前文件 |
| `delete <n>` | `d` | 删除第 n 个断点 |
| `breakpoints` | `bl` | 列出断点 |
| `print <var>` | `p` | 读取当前帧的词法变量（**不求值表达式**） |
| `locals` | `l` | 列出当前帧全部词法变量 |
| `backtrace` | `bt` | 调用栈（帧号 + 文件:行 + 例程名） |
| `list [n]` | `ls` | 源码窗口（当前行前后各 n 行，默认 5） |
| `threads` | | 列出 MoarVM 线程（Phase 1 只读展示） |
| `help` | `h` / `?` | 命令帮助 |
| `quit` | `q` | 结束调试，杀掉 debuggee |

`p` 只做「按名字取词法变量」：MoarVM 调试协议没有表达式求值能力，
`p $x + 1` 会明确报「只支持变量名」。

### 2.3 与现有 `tb` / `debug` 的关系

- `tb` 主名不变，别名保留 `backtrace`，**移除** `debug` 这个别名
  （`lib/Rakuish/REPL/Session.rakumod` 的 `SESSION-COMMANDS` 表）。
- 新增独立表项 `debug`，`mode => 'argv'`，由 `!cmd-debug` 处理：
  - 空参数 → 转调 `!cmd-tb('debug')`，保留旧的「回放」行为；
  - 有参数 → 进入 §2.1 的调试会话。
- 这是命令别名层面唯一的行为变化，写进 CHANGELOG 的「变更」而非「破坏」：
  `debug` 单独使用仍得到原输出。

---

## 3. 进程与边界

### 3.1 三方进程

```text
┌──────────────────────────────┐
│ rakuish 主进程（REPL / 前端） │
│  · 输入循环、Out[n]、history  │
│  · Rakuish::Debug::Session    │
│  · 引擎客户端（空闲，不发请求）│
└───────────┬──────────────────┘
            │ ① MoarVM Debug Server Protocol（TCP，::1）
            │ ② Proc::Async 的 stdout / stderr
            ▼
┌──────────────────────────────┐
│ debuggee：raku --debug-port  │
│   --debug-suspend script     │
│  · 脚本自己的全局、线程、I/O  │
└──────────────────────────────┘

┌──────────────────────────────┐
│ Rakuish::Eval::Server         │  ← 本设计完全不碰
│  （逐格 EVAL 引擎，空闲）     │
└──────────────────────────────┘
```

单步调试**必须**由 MoarVM 调试服务器执行脚本：断点、帧、词法变量都只存在于
那个进程里。因此「不碰主进程、不碰执行引擎」不是妥协，而是这个方案的
出发点。

### 3.2 允许的改动点

| 位置 | 改动 | 说明 |
|---|---|---|
| `lib/Rakuish/REPL/Session.rakumod` | `SESSION-COMMANDS` 加一行 `debug`；`tb` 的 alias 去掉 `debug` | 纯命令路由，不进求值路径 |
| `lib/Rakuish/REPL/Shell.rakumod` | `debug` 的用法文本 | 文档性文案 |
| 新增 `lib/Rakuish/REPL/Session/Debug.rakumod` | `!cmd-debug` + 调试会话启动 | 新 role，Session 组合 |
| 新增 `lib/Rakuish/Debug/*` | 协议客户端、编排、前端 | 全新目录 |
| `META6.json` | provides 增项、`version` → 1.16.0 | 无新增硬依赖（Anolis 运行时 `require`） |

### 3.3 禁止触碰

- `lib/Rakuish/Eval/Server.rakumod`：协议的逐格 `EVAL` 循环、`emit`、
  会话状态一律不改。
- `lib/Rakuish/Eval.rakumod`：请求 / 响应通道、Ctrl-C 归属、重启逻辑不改；
  调试期间它只是不被调用。
- `Rakuish::REPL::Session` 的 `!eval-line` / `!eval-raku` / 声明缓存。
- `!cmd-source`：`source` 仍是会话内逐行执行，debug 不借用它。

---

## 4. 架构

### 4.1 模块划分

```text
Rakuish::REPL::Session::Debug   !cmd-debug：判环境、选前端、跑会话、收尾
        │
        ▼
Rakuish::Debug::Session         编排层：状态机、断点表、命令解释
        │  ├─ Rakuish::Debug::Protocol   协议客户端（唯一的 socket 读写处；薄适配 MoarVM::Remote）
        │  └─ Rakuish::Debug::Frontend   前端 role：read-command / render-*
        │        ├─ Frontend::Plain      stdin/stdout，测试与降级用
        │        └─ Frontend::Tui        Anolis 分屏（运行时 require）
        ▼
     debuggee 进程（Proc::Async 持有，stdout/stderr 独立 tap）
```

设计约束：

- **协议客户端只被 `Debug::Session` 调用**；前端不碰 socket，只消费
  视图模型（源码窗口、断点列表、栈、词法变量、程序输出）。
- **Plain 是参考实现**：所有语义先在 Plain 上跑通并写测试，Tui 只换渲染。
  这样 Anolis 的终端差异不会阻塞正确性。
- `Debug::Session` 不依赖 `Rakuish::REPL::Session`；它只接收
  「脚本路径、参数、cwd、read-line 闭包、可打印回调」。反向依赖由
  `Session::Debug` 这一层做适配，避免调试器与主会话互相耦合。

协议实现不自己造轮子：M0 实测确认 `MoarVM::Remote`（v0.0.5）已经实现了
完整的 MessagePack 编解码、握手、断点、单步、栈、词法变量与句柄释放。
`Rakuish::Debug::Protocol` 只做三件事：把它的 Promise API 包成**带超时**的
同步调用、把事件归一化、把错误翻译成 `X::Rakuish::Debug`。

它是**可选运行时依赖**（运行时 `require`）：缺失时 `debug` 报
`kind=unsupported` 并给出 `zef install MoarVM::Remote`，不影响其它命令，
也不进 `META6.json` 的 `depends`。

### 4.2 状态机

```text
starting ──(debug server 接受连接)──> suspended(入口)
   │                                      │
   │ 超时 / 进程退出                       │ 用户 b / c / s / n
   ▼                                      ▼
 failed <──────────────────────────── running
                                          │
                        命中断点 / 单步完成 / 异常 / 程序结束
                                          ▼
                                       suspended(位置)
                                          │
                                        q / EOF / 进程退出
                                          ▼
                                        stopped
```

- 只有 `suspended` 时接受调试命令；`running` 时只接受 Ctrl-C（暂停）和
  EOF。其余输入提示「程序正在运行」。
- 每次进入 `suspended` 渲染一次：位置、源码窗口、命中断点编号。
- `stopped` 之后 `Debug::Session` 返回，`!cmd-debug` 产生一条 `Result`，
  **不**占 `Out[n]`（由外层标记，与 `!cmd-source` 的记账回滚同一手法）。

### 4.3 前端抽象

```raku
role Rakuish::Debug::Frontend {
    method read-command(--> Str) { ... }        # 一条调试命令
    method render-stop(%view) { ... }           # 停下时的固定视图
    method render-output(Str $chunk) { ... }    # debuggee 的 stdout/stderr
    method note(Str $text) { ... }              # 状态 / 错误提示
}
```

- `Frontend::Plain`：`read-command` 用注入的 read-line 闭包（与 `paste`
  一致），提示符 `(dbg) `；`render-stop` 直接打印文本。
- `Frontend::Tui`：`use Anolis`（运行时 `require`，缺失则回落到 Plain 并提示
  `zef install Anolis`）。布局：左源码（当前行高亮）、右上断点、右中栈、
  右下词法变量、底部程序输出与输入行。
- Anolis 无 bin，本设计不依赖任何外部 `anolis` 可执行文件；入口就是
  `Rakuish::Debug::Frontend::Tui` 自己。

### 4.4 源码与断点映射

- 断点主键统一为 `规范绝对路径 + 行号`：Windows 下把 `\` 归一成 `/`、
  去掉 `..` 与大小写差异（盘符保留），避免 VM 帧里的路径与用户输入对不上。
- debuggee 的 `cwd` 与主会话一致；相对路径按 debuggee `cwd` 解析。
- 只接受普通文件内的行号；越界在**设断点时**报错，而不是等运行到再说。
- 脚本内 `use lib` / `require` 进来的其它文件同样可以下断点：第一版按
  协议返回的帧路径原样匹配，不做模块名到路径的推导。

---

## 5. 协议层

### 5.1 连接与端口

- 启动命令固定为：
  `raku --debug-port=<port> --debug-suspend <script> [args...]`。
- 本机实测（Rakudo Star v2026.11 / MoarVM 2026.11，Windows）：
  `--debug-port` 只绑定 **IPv6 回环 `::1`**，`Get-NetTCPConnection` 显示
  `State Listen, LocalAddress ::1`。用 IPv4 `127.0.0.1` 探测会误判为不可用。
  因此客户端连接必须使用 `::1` / `localhost`，并在设计里把这条写成硬约束。
- 端口选择：在 47000–47999 内随机尝试，先做一次本地监听探测，失败换下一个；
  全部失败则报「找不到可用调试端口」，不启动 debuggee。
- 连接超时（默认 5 s）与「等待首次暂停」超时（默认 10 s）分开；
  超时一律 `Kill` debuggee，绝不留孤儿进程。
- 客户端实现优先 `IO::Socket::Async.connect('::1', $port)`；若当前 Rakudo
  的 IPv6 客户端能力不可用，这是 M0 的阻塞项（见 §13 R1），不允许用
  「假装连上」的降级掩盖。

### 5.2 帧与事件

M0 抓包确认（Rakudo Star v2026.11 / MoarVM 2026.11，Windows）：

- 传输：TCP，连接 `::1:<port>`；
- 握手：服务端先发 `"MOARVM-REMOTE-DEBUG\0"` + uint16 BE 主版本 +
  uint16 BE 次版本，本机为 **1.5**；客户端回 `"MOARVM-REMOTE-CLIENT-OK\0"`；
- 之后每条消息是一个 **MessagePack** 编码的 Hash，带 `id` / `type`，
  请求与响应按 `id` 配对；事件没有请求 id，随时到达；
- 实测可用操作：线程列表、断点（设置 / 清除）、`resume`、`step`
  （into / over / out）、栈（`dump`）、`context-handle`、`lexicals`、
  `decontainerize`、`object-metadata`、`object-positionals` /
  `object-associatives`、`find-method`、`invoke`、`release-handles`。

`Rakuish::Debug::Protocol` 的职责因此收敛为：

- 用 `MoarVM::Remote` 完成连接与帧编解码（不自己实现 MessagePack）；
- **给每个请求加超时**：M0 中观察到个别请求可能长时间无响应，
  直接 `await` 会把调试界面钉死；
- 事件归一化：`stopped(reason, thread, file, line)`、`breakpoint-hit`、
  `exited(code)`、`error(detail)`；
- 线程选择：`--debug-suspend` 下只有主线程处于 suspended，
  `app_lifetime=true` 的 VM 内部线程不参与调试；命中事件里的 thread 字段
  决定当前帧属于哪个线程，不能硬编码主线程。

线程：MoarVM 会在事件里带 thread id / name。Phase 1 只展示「当前停在哪个
线程」，`threads` 列表只读；切换线程留到后续。

### 5.3 能力边界

MoarVM 调试协议暴露的是**帧、词法变量、断点、单步**，没有任意表达式
求值。因此：

- `p $x` 合法，但输出分两种：原生类型（int / num / str）直接带值
  （M0 实测 `my int $n = 42` 的 lexicals 条目就是
  `{kind => "int", value => 42}`）；对象类型（Scalar / Array / Hash /
  用户类）只给句柄与类型，需要按需 `decontainerize` + `object-metadata`
  展示「容器 → 值类型」，元素级内容只做句柄 / 类型展示。参考实现
  `App::MoarVM::Debug` 同样只显示 handle + type，不是本设计偷懒。
- `p $x + 1`、`p some-sub()`、`p $obj.method` 不合法，明确报边界；
- 需要算东西时，退出调试，回到普通会话里算。

这是本设计与「在 REPL 里下断点」最大的预期差，必须写进 `debug --help`
和 MANUAL，避免用户以为它是全功能 pdb。

---

## 6. 语义边界

### 6.1 会话状态不注入 debuggee

debuggee 是全新进程，看不到当前会话的变量、声明、`use`。Phase 1 明确：

- 只调试脚本自身；`@*ARGS` 按命令行传入，`$*PROGRAM` / cwd 正确；
- 不生成 prelude 快照，不把会话声明序列化过去；
- 帮助文本写清楚：「调试器里的脚本看不到会话变量；需要共享代码请写进
  脚本或 `use` 模块」。

理由：会话声明可能包含无法序列化的值（DB 句柄、DuckDB 连接、闭包），
伪造注入会在「看起来能用」和「莫名其妙报错」之间摇摆，不如不给。

### 6.2 输入输出

- debuggee 的 stdout / stderr 由 `Proc::Async` 独立 tap，转给前端
  `render-output`，**不写进主会话的 Out[n]**。
- debuggee 读 `$*IN`：只有 `running` 状态允许把用户输入透传给 debuggee；
  `suspended` 状态下输入属于调试命令。Phase 1 先在帮助里说明「程序读标准
  输入时请先 `c` 到它需要输入的位置」，不做复杂的输入复用。
- 调试器的输出不经 `Rakuish::Display`，是纯文本 / TUI 视图。

### 6.3 退出与中断

- `q`：先发 `kill`，等最多 2 s，再 `Proc::Async.kill`，最后确认进程退出。
- debuggee 自行结束：打印退出码，回到主会话；调试器不因此报错。
- Ctrl-C：
  - `suspended` 时：等同 `q` 的确认（第一次提示，第二次退出），避免误杀；
  - `running` 时：优先发协议 `pause`；协议不支持或 1 s 内无响应才 kill。
- 调试全程**不向 `Rakuish::Eval::Client` 发任何请求**，因此不会触发它的
  SIGINT 归属、重启或 Job Object 逻辑。

---

## 7. 错误模型与降级

新增 `X::Rakuish::Debug is X::Rakuish::V3`，字段 `kind`
（`spawn` / `connect` / `timeout` / `protocol` / `unsupported` / `io`）、
`detail`。文案必须可操作：

| 情况 | 行为 |
|---|---|
| 脚本不存在 / 不是文件 | 直接报错，不启动进程（沿用 `source` 的路径检查） |
| 无可用端口 | `kind=spawn`，提示关闭占用端口的程序 |
| 进程起不来 / 立刻退出 | `kind=spawn`，附 debuggee stderr 前 10 行 |
| 连接超时 | `kind=timeout`，杀进程，提示「调试服务器未在 ::1 监听」 |
| 协议版本不匹配 | `kind=protocol`，打印实际版本与期望版本，杀进程 |
| 引擎 / notebook 模式 | `kind=unsupported`，说明 stdin 是协议流 |
| 没有 TTY 且 Anolis 缺失 | **不是错误**：降级 Plain，提示一次安装命令 |
| debuggee 运行中出现原生崩溃 | 报退出码与 stderr，回到主会话（不影响引擎） |

---

## 8. 测试策略

1. **协议客户端单测**（离线）：用 `IO::Socket::Async.listen('::1', 0)`
   起一个假调试服务器，按脚本发送事件 / 响应；断言状态机、断点表、
   超时、坏帧、提前 EOF。不依赖真实 Rakudo 调试服务器。
2. **命令解释单测**：用 `Frontend::Plain` 注入脚本化的 read-line，
   覆盖 `b / d / s / n / c / p / locals / bt / q` 与全部错误文案。
3. **live 冒烟**（可跳过）：真起 `raku --debug-port --debug-suspend` 跑
   一个 5 行脚本，设断点、单步、读一个词法变量、继续到结束。默认在
   `RAKUISH_DEBUG_LIVE=1` 时启用；缺少 `MoarVM::Remote` 或运行环境不满足
   条件时 skip 并说明原因。
4. **回归**：
   - `debug` 空参数仍等价 `tb`；
   - `source` 行为不变；
   - 调试前后 `index` / `@.out` / `@.history` / `@.perf-hist` 不变；
   - 引擎进程在调试期间保持 `alive`。
5. **UI**：Tui 只做「能否构建视图模型」的测试，不做 ANSI 快照；渲染差异
   由 Plain 的正确性兜底。

---

## 9. 备选方案与取舍

| 方案 | 结论 | 理由 |
|---|---|---|
| 在 `EVAL` 上自己实现单步 | 不采纳 | 没有可持久化帧；改 `Eval::Server` 违背硬约束 |
| 直接把 `source` 改成调试执行 | 不采纳 | `source` 的会话语义（声明留在会话）与 debuggee 独立进程冲突 |
| 包一层 `App::MoarVM::Debug` 的 CLI | 暂不采纳 | 它是交互式 CLI，难以嵌进 Rakuish 的会话与 UI；但作为协议参考实现 |
| 只用 Anolis 现成组件 | 不采纳 | 没有 debugger 组件，也没有 bin；只能自己写编排与视图 |
| 调试也走 `Eval` 的请求/响应通道 | 不采纳 | 会把调试事件塞进逐格求值协议，污染引擎边界 |
| Phase 1 支持 attach | 不采纳 | 需要处理「已在跑」的竞态与信号归属，收益低于成本 |
| 会话状态注入 debuggee | 不采纳 | 不可序列化值太多，承诺不起 |

---

## 10. 实施拆分

| 阶段 | 内容 | 验收 |
|---|---|---|
| M0（spike） | **已完成（2026-12-09）**：实连 `::1`，抓协议帧，验证 `MoarVM::Remote` | 已通过：version=1.5；断点 `target.raku:4` 命中；栈 10 帧；词法变量可读 |
| M1 | `Debug::Protocol` + `Debug::Session` 状态机 + `Frontend::Plain` | 离线单测全绿；live 冒烟可跑 |
| M2 | `Session::Debug`（`debug` 命令、拒绝非 TTY 引擎模式、记账回滚） | `debug` 空参数兼容 `tb`；Out/history 不变 |
| M3 | 断点 / 单步 / 栈 / 词法变量 / 源码窗口 | 命令面全部可用 |
| M4 | `Frontend::Tui`（Anolis，运行时 require + 降级） | 有 TTY 与无 TTY 两条路径都能用 |
| M5 | 文档、`META6.json` provides、SPEC / MANUAL / CHANGELOG | 版本 1.16.0 发布纪律走完 |

发布：按 semver 进 **1.16.0**；无新增硬依赖；显式 `git add` 新文件与改动文件，
commit / annotated tag / 双远端推送。

---

## 11. Phase 2：regex / grammar 调试

与单步调试器**分开**，因为要回答的问题不同：单步是「执行到哪了」，
grammar 调试是「哪条规则吃了哪些字符、为什么失败、哪里慢」。

本机已安装：

- `Grammar::Debugger:ver<1.0.3>`：交互式 trace；
- `Grammar::Profiler::Simple:ver<0.05>`：匹配耗时统计；
- `Grammar::Tracer` 需要时显式 `zef install`（本机已装；1.17.0 起 `rxdebug` 用它）。

拟议命令（Phase 2 设计另行细化）：

| 命令 | 作用 |
|---|---|
| `gprof <脚本>` | 跑脚本并输出规则级耗时报告（先做，输出稳定、易测试） |
| `gdebug <脚本>` | 交互式 grammar / regex trace（`Grammar::Debugger`） |
| `rxdebug <regex> <文本>` | 单条正则的匹配过程（后续再评估能力边界） |

实现约束：

- 两者都在**独立子进程**里跑（`raku -e` 或临时脚本），不把调试钩子装进
  当前会话，避免污染用户已经 `use` 的 grammar。
- 报告进调试器的输出通道，不占主会话 `Out[n]`。
- 缺失模块时按 `X::Rakuish::Debug kind=unsupported` 报安装命令。

**落地（1.17.0 / V-408 / [ADR-0082](ADR-0082-grammar-debug.md)）**：

- 三个命令全部实现，统一由 `Rakuish::Debug::Grammar::Runner` 起子进程；
  父进程用 `$*REPO.resolve` 零副作用探测模块，拒绝加载会改写 `EXPORTHOW`
  的 `Grammar::Profiler::Simple`。
- `gprof` 同时 `-M Grammar::Profiler::Simple` 与
  `-M Rakuish::Debug::Grammar::ProfilerReport`（只给后者时 `get-timing()` 为空）。
- `gdebug` 的父进程只逐行转发 stdin（回车单步，`q` / EOF 退出），不解析
  `Grammar::Debugger` 的输出。
- `rxdebug` 在 `$*TMPDIR` 生成临时脚本（`token TOP { <pattern> }`），
  `LEAVE` 里删除；整段匹配后给 `MATCH` / `NO MATCH`。
- Rakudo 2026.11 / Windows 的 `Proc::Async` 忽略 `:cwd` / `:env`，cwd 改由
  `RAKUISH_DEBUG_CWD` + `-M Rakuish::Debug::Grammar::Chdir` 在脚本 mainline 切。
- 本机 `Grammar::Tracer` 已安装（live 冒烟实测通过）；三份模块都是可选运行时
  依赖，不进 `depends`。

---

## 12. 决策记录（原未决问题）

1. **命令名**：`debug` 让给单步调试；`tb` 保留 `backtrace` 别名，去掉
   `debug` 别名。`debug` 裸用仍是旧回放行为。
2. **不做 attach**：Phase 1 只支持启动时挂载，先设断点再 `c`。
3. **不注入会话状态**：debuggee 只看到脚本、`@*ARGS` 与 cwd。
4. **`p` 只读变量，且对象只显示句柄 / 类型**：协议无表达式求值，
   原生类型才有 `value`；不假装支持。
5. **调试会话阻塞主输入循环**：与 `paste` 一致，不引入第二事件源。
6. **Anolis 是可选增强**：运行时 `require`，缺失降级 Plain；不进 `depends`。
7. **只连 `::1`**：Windows 实测绑定在 IPv6 回环，客户端不尝试 IPv4。
8. **不新增 `Out[n]`**：调试全程视为一条命令，结束回滚记账。
9. **regex / grammar 走子进程**：不复用单步调试器内核，也不污染会话。
10. **协议层复用 `MoarVM::Remote`**：不自己写 MessagePack；它是可选运行时
    依赖，缺失时 debug 不可用但不影响其它命令。

---

## 13. 风险登记

| 编号 | 风险 | 影响 | 应对 |
|---|---|---|---|
| R1 | ~~Raku 层 IPv6 客户端能力不确定~~ **已解除** | — | M0 实测 `MoarVM::Remote` 经 `localhost` 连上 `::1`，version=1.5 |
| R2 | MoarVM 调试协议非正式稳定 API | 版本升级后字段变化 | 协议层集中解析；版本不匹配时明确报错并可回退到「普通执行」 |
| R3 | Anolis 依赖真终端，Windows 控制台行为差异 | TUI 花屏 / 按键丢失 | Plain 为参考实现；TUI 失败自动回落并提示 |
| R4 | 断点路径大小写 / 分隔符不一致 | 断点不命中 | §4.4 的规范化主键；单测覆盖 Windows 路径 |
| R5 | debuggee 读 stdin 与调试命令抢输入 | 会话卡住 | Phase 1 明确边界与提示；后续再做输入复用 |
| R6 | 孤儿 debuggee 进程 | 端口占用 / 资源泄漏 | 所有失败路径统一走 `Kill` + 等待退出；Job Object 复用现有 `Rakuish::Sys::WinJob`（只用来收 debuggee，不动引擎） |
| R7 | 个别调试请求可能长时间无响应（M0 观察到） | 调试界面卡死 | 每个请求独立超时（默认 3 s）；超时归类为 `protocol` 错误并提示，不阻塞后续操作 |
