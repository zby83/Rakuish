# ADR-0021 · 求值引擎住子进程

- **日期**：2026-11-16
- **对象**：`main` @ 0.82.0 → 0.83.0
- **状态**：已实施
- **输入**：0.80 的三层探针（rakupp C ABI 常驻求值）被否，用户决定
  「放弃 rakupp live REPL，还是用 rakudo，那就得用 worker 方案」
- **相关**：[ADR-0001](ADR-0001-raku-native.md)（Raku 原生）、
  [ADR-0013](ADR-0013-kernel-frontends.md)（Kernel 是唯一入口）、
  [ADR-0019](ADR-0019-local-full-privilege-shell.md)（全权限本地 shell）、
  [ADR-0020](ADR-0020-policy-slim.md)（只留有执行点的字段）
- **影响条款**：V-212…V-216 新增；V-906 收窄适用域

## 1. 决策

**交互式 REPL 的求值引擎跑在一个 `raku` 子进程里**，父进程保留行编辑、
prompt、渲染输出与审计。

```
父进程 bin/rakuish                         子进程（raku -e 'serve-engine()'）
  REPL::Session 的替身 = Eval::Proxy          REPL::Session（完整的那一个）
  ├─ 行编辑 / 历史 / 补全 UI                  ├─ EVAL / %STATE / @decls / Out[n]
  ├─ prompt / banner / 颜色                   ├─ Sys / Shell / 内建命令 / DSL
  ├─ Kernel.execute（Policy + 审计）           ├─ config / perf / 会话日志
  ├─ `! --tty` 的实际执行（持有终端）          └─ 崩溃 → 死的是它
  └─ 崩溃后重启
```

父侧三个模块：

| 模块 | 职责 |
|---|---|
| `Rakuish::Eval::Server` | 子进程入口：stdin/stdout 各一行一个 JSON 帧 |
| `Rakuish::Eval`（`Client`） | 启停子进程、同步请求/响应、崩溃检测、重启 |
| `Rakuish::Eval::Proxy` | **冒充 `REPL::Session`**，让 `Kernel` 与审计一行都不用改 |

## 2. 为什么必须换进程

同进程 `EVAL` 有三条硬事实，都不是「写得小心一点」能解决的：

| 事实 | 实测 |
|---|---|
| 用户写 `exit; 1` ⇒ 整个 REPL 立即结束 | 0.83 开发中复现；`Session` 只拦**整行** `exit` |
| 段错误（NativeCall 乱指针、深度递归）⇒ 进程被带走 | MoarVM 的常态，无隔离手段 |
| `while 1 { }` ⇒ SIGINT 打不断 | 本版实测：`kill -INT` 后进程继续跑，只能 SIGTERM/SIGKILL |

第三条尤其关键：它让「Ctrl-C 中断求值」在单进程里**根本没有实现路径**，
不是没做，是做不到。换进程之后，中断就有了一个物理落点（kill 引擎）。

## 3. 为什么不用 rakupp（0.80 的结论仍然有效）

0.80 的三层探针证明 rakupp 的 C ABI 常驻跨 eval 在语义上成立（同一格在
两引擎上逐字节一致），但：

- 全套件 27/42，Rakuish 侧自修上限 36/42；
- 卡的恰好是 `:pty` 与 async socket 收尾 —— **一个 shell 最核心的两项宿主能力**；
- 并发 `rk_eval` 稳定 SIGSEGV（一进程一解释器）。

所以「同进程多引擎」这条路在 rakupp 上不可行，在 MoarVM 上也没有稳定
的嵌入 API。剩下唯一跨平台的进程级方案，就是本 ADR。

## 4. 为什么不违反 V-906

V-906 否掉的是**多客户端服务**里的「持久求值器 / 常驻编译单元」：一个
引擎服务 N 个请求，跨请求状态泄漏就是事故。

本 ADR 的对象是**单用户、单会话**的 REPL：跨格状态（`my $x` 活到下一格）
**正是产品要的特性**，不是需要隔离的污染源。两者适用域不重叠，V-906 在
0.83.0 里收窄为「不做服务侧常驻编译单元」。

## 5. 协议

```
→ {"seq":1,"cmd":"eval","line":"1+1","color":false,"config":{...}}
← {"seq":1,"event":"result","ok":true,"op":"eval","code":0,
   "text":"Out[1] = 2","out":"","err":"","index":1,"cwd":"...",
   "config":{...},"elapsed":"0.0001","exit":false,"exit-code":0,
   "hint":"","no-newline":false}
```

- **一行一个 JSON**。`JSON::Fast` 的 `to-json` 默认会 pretty 成多行，
  那样每帧都会被按行切开、解析成残缺 JSON —— 0.83 开发中踩过，所以
  所有帧强制 `:!pretty`，`t/41` 有一条专门断言它。
- **串行**：同一时刻只有一条请求在飞，不做并发。顺序契约优先。
- `text` 是引擎**渲染好的最终文本**（含 `Out[n]` 标签与颜色）。父进程
  不做二次渲染 —— 那要求把任意 Raku 值（DuckDB 连接、自定义对象）
  跨进程传过去，既不可能也不必要。
- 用户代码的 `say` 由 `CapturingOut` 收进 `out` 字段，**不会**混进协议流；
  用户写 `$*ERR` 的内容落在子进程 stderr，父进程原样转发。

## 6. `! --tty` 必须回到父进程

子进程的 stdin/stdout 是协议管道，`Sys.tty-exec` 在里面只会报「无 TTY」。
所以 `Session` 加了一个 `&tty-handler` 注入点：

1. 引擎发现 `! --tty` ⇒ 发 `{"event":"tty","exe":...,"argv":[...]}`；
2. 父进程用**自己的** `Sys`（持真终端、cwd 与引擎同步）执行；
3. 父进程回 `{"cmd":"resume","tty":{...}}`；
4. 引擎把结果包装成 `Result` 继续走原来的 `!remember` / `strict-result` 流程。

argv 仍是数组，不拼 shell 字符串 —— ADR-0001 的约束没有松动。
真 PTY 回归见 `t/30`（WSL，10 断言全绿，含 SIGINT 归属与「REPL 没被带走」）。

## 7. 崩溃与恢复语义

| 情形 | 父进程行为 | 用户看到 |
|---|---|---|
| 引擎 `exit` / 段错误 | 请求抛 `X::Rakuish::Eval::Dead`；`Proxy` 捕获后重启一次 | `op=engine-restart` / `code=500` 的结果，**明确写「会话状态已丢失」** |
| 重启本身失败 | 不重试 | 「请退出后重新启动 rakuish」 |
| 重启成功 | `Out[n]` 归零、`%STATE` / `@decls` 清空 | 后续格正常，编号从 `Out[1]` 重新开始 |

**不假装成功**：崩溃的那一格确实是失败结果，审计也照记一条（`LEAVE` 在
`Kernel.execute` 里，与引擎死活无关）。

## 8. 只在 TTY 生效

`-e` / 脚本 / 管道**不走** worker：它们没有「会话要继续」这回事，崩了就
崩了，多一层进程只是多一处出错点。所以 `bin/rakuish` 按 `$*IN.t` 分流，
非 TTY 仍是原来的进程内 `Session`。

## 9. 不做什么

- ~~不做求值中的硬中断~~ → **0.85.0 已做**（ADR-0023）：`Client` 在等响应时
  接管 SIGINT 并主动 kill 引擎，归因 `op=interrupted` / `code=130`。
- **不做跨进程传值**：`Out[n]` 的值、`_` 都留在引擎里。父进程只拿文本。
- **不做并发请求**：协议是串行的，与 V-182 的顺序契约一致。
- ~~不做引擎状态持久化~~ → **0.84.0 已做一半**（ADR-0022）：声明 + 纯值
  进快照；资源 / 闭包 / 超大值仍然明确标失效，不做对象图镜像。
- **不给引擎写审计**：审计唯一写入点仍是父进程的 `Kernel.execute`。

## 10. 0.87.0 增补：TTY 由入口注入（V-226）

本节记一个**我们自己造成的回归**，以及它暴露的通用规则。

**症状**：用户报「`clear` 不清屏了」。实测：真 PTY 里 `clear` 一个字节
都不输出。

**根因**：`Shell.!cmd-clear` 判的是 `$*OUT.t`。0.83 把求值搬进子进程
之后，引擎的 `$*OUT` 是**协议管道**，`.t` 恒 False。同一处错误判定还让
shell 彩色全灭、多列 `ls` 退化成单列 —— 只是没人立刻注意到。

**通用规则**：跨进程之后，「我这边看到的是什么」不再等于「用户看到的是
什么」。凡是关于**终端**的事实（是不是 TTY、宽高、颜色），都由前端探测
并用协议下发；引擎不许自己看 `$*IN` / `$*OUT` 的 fd 属性。

**实现**：`Session.tty` / `Shell.tty` 是会话属性，`Client.eval(:tty)` 每格
推送（和 `color`、`config` 同一趟），`set-tty` 同时同步 Shell。
之所以每格推而不是只在 ready 时推一次：`RAKUISH_PAGER` 等环境在会话中
可被改动，前端是唯一权威。

**教训**：进程边界会把「探测」变成「猜」。加进程边界时，应该把这类
探测点全部列出来逐一改成注入 —— 我们当时只改了 `tty-exec`（因为它会
明确失败），漏掉了那些**静默降级**的。

## 11. 0.88.0 增补：尺寸与 TTY 同源（V-227）

§10 把「TTY 由入口注入」定成了规则，但当时只改了「是不是终端」这一个
布尔值。紧接着的验证发现同一类错误还有第二处：**尺寸**。

**症状**：40 列的终端里，`ls` 排出 76 字符宽的行 → 终端把每行折成两行，
看起来像输出乱序。

**根因**：`!render-path-list` 读 `%*ENV<COLUMNS>`，缺省 80。而 `COLUMNS`
是 **shell 变量**：bash 只在交互式 shell 里赋值，且默认不导出；导出了
也会在 `resize` 之后变成陈旧值。也就是说它从头到尾都不是终端属性。

**改法**：新增 `Rakuish::Sys::Term::term-size()`，真的去问终端：

| 平台 | 手段 | 实测 |
|---|---|---|
| POSIX | `ioctl(fd, TIOCGWINSZ)`，fd 先 1 后 2 | 40×30 的 PTY → `cols=40` |
| Windows | `GetConsoleScreenBufferInfo(stdout)` | ConPTY 40×30 / 132×43 → 精确一致 |
| 都不是终端 | 返回 0，再由调用方回落 | 管道 / 无控制台 → `cols=0` |

模块只回答**事实**（含 `source` 字段说明数字来源），默认值 80 属于渲染
策略，留在 `Session`。这条分工是为了让「80 是默认还是真值」可分辨 ——
`source=none` 时才知道自己在用默认。

**Windows 实现坑**：`CONSOLE_SCREEN_BUFFER_INFO` 在头文件里是嵌套结构，
而 Raku NativeCall 对嵌套 `CStruct` 字段只给**类型对象**，取 `.window.right`
直接抛「Cannot look up attributes in a type object」。按 C 内存布局展平成
11 个整数字段后正常（嵌套与展平在 2 字节对齐下完全一致）。

**教训复用**：§10 那条规则应该写成「**凡是引擎自己观测不到、却又影响
输出形态的东西，都必须由前端下发**」，而不是只列 TTY 一项。颜色、TTY、
尺寸是同一族；下一个可能踩的是 `TERM`（影响能力探测）。
