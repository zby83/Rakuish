# ADR-0009 · `tty-exec` 期间 Ctrl-C 的归属契约与真 PTY 回归

- **日期**：2026-11-13
- **对象**：`main` @ 0.72.2 → 0.72.3
- **状态**：已接受（决策 + 回归，**不改产品代码**）
- **输入**：《Rakuish 终端层（TTY / PTY）补齐方案》§2「仍未做」/ §5 阶段 3 /
  §5 测试清单末项；《Rakuish 0.72.1 剩余问题与改进任务书》L3；
  [ADR-0007](ADR-0007-tty-passthrough.md) §3.3、[ADR-0008](ADR-0008-input-interrupt-sql-forms.md) §3.1

## 1. 背景

`tty-exec`（0.70 / ADR-0007）把当前 TTY 的三条标准流直接交给子进程，
同步等待、无超时。ADR-0007 §3.3 只做了一件事：等待期间用
`signal(SIGINT).tap(-> $ { })` 临时吞掉**父进程**的 SIGINT，让 Ctrl-C
归前台子进程，`LEAVE` 关闭 tap 恢复默认。0.71 / ADR-0008 解决的是另一个
场景——**输入阶段**把行编辑器的 `abort-input` 收敛成「清行、不退出」。

两篇审计文档都把「`tty-exec` 期间 Ctrl-C 的真 PTY 回归」列为仍未做，
并给出验收标准：

> 真 PTY 下：`! --tty` 期间 Ctrl-C → 子进程退出、REPL 存活且可继续输入、
> 终端回到可输入状态。

0.72.2 交付时复核过：`tty-check.py` 的 Ctrl-C 检查只覆盖 0.71 的输入中断，
`t/26` 的 4 条真 PTY 断言只覆盖首字符不丢 / 正常退出 / 退出码回传。
**契约没有被任何断言钉住**——这正是本版要补的。

## 2. 决策

### D1：维持「不做进程组切换」的否决

不引入 `setpgid` / `tcsetpgrp` / `fg` / `bg`。理由沿用 ADR-0007 §3.3 与
补齐方案 §0：Raku 没有跨平台稳定的 job control，本地单连接 REPL 不需要，
且与现有 `%!jobs`（spawn/wait 句柄表）语义冲突。父子进程留在同一进程组，
真实终端的 Ctrl-C 会同时打到两者；父进程靠临时 tap 存活，子进程按自己的
SIGINT 语义退出。

### D2：回归用「前台进程组收 SIGINT」，不写 `\x03` 字节

这是本 ADR 最关键的一条。Python `pty.openpty()` 的 slave 不是任何进程的
controlling terminal，`tty.setraw(slave)` 又会关掉 `ISIG`。在这套 harness
里：

- 直接写 `\x03` 只是**普通字节**，终端行规程不会把它变成 SIGINT；
- 仅把 `ISIG` 位打开也**不够**——没有前台进程组（`tty->pgrp`），
  `n_tty` 无处投递信号。

两者都会让子进程继续读 stdin，后续测试输入全被它吃掉，测出来的「失败」
是 harness 假象。因此回归驱动给 `rakuish` 设 `start_new_session=True`，
再用 `os.killpg(os.getpgid(proc.pid), signal.SIGINT)` 模拟真实终端把
SIGINT 发给前台进程组。这不是绕过产品逻辑：产品侧被验证的仍是
`signal(SIGINT).tap` + `LEAVE` 这一对行为。

### D3：把验收标准落成 5 条可观测断言，不承诺 termios 字节级快照

「终端回到可输入状态」在本 harness 里只能取**可观测代理**：子进程退出后
宿主重画 prompt、下一格能输入并求值、且之后的普通 Ctrl-C 仍是输入中断
语义。termios 快照恢复（`tcgetattr` / `tcsetattr`）属于补齐方案 §5 另一个
独立项，本版不做、也不假装测过，详见 §5。

## 3. 实测证据（WSL Ubuntu / Rakudo 2026.09，真 PTY）

| 驱动机制 | 子进程退出 | 宿主存活 | 交接摘要 | 下一格求值 | 后续 Ctrl-C |
|---|---|---|---|---|---|
| raw，写 `\x03`（ISIG=0） | ✗ | ✓ | ✗ | ✗（输入被子进程吃掉） | ✗ |
| 开 `ISIG`，写 `\x03` | ✗ | ✓ | ✗ | ✗ | ✗ |
| `start_new_session` + `killpg(SIGINT)` | ✓ `code=130` | ✓ | ✓ `↩ … 已退出` | ✓ `Out[3] = 42` | ✓ `已中断当前输入` |

补充观察（同一驱动，`postsig` 变体）：在 `tty-exec` **结束后**再次
`killpg(SIGINT)`，REPL 按 Rakudo 默认行为退出（`rc=-2`）。这直接证明
`LEAVE` 关闭 tap 后默认 SIGINT 处理器确实恢复了，临时 tap 没有泄漏。
该行为依赖 Rakudo 默认 SIGINT 语义（SPEC V-168 明确「不承诺」），
因此**只作实证记录，不钉成产品断言**。

termios 观测：`ICANON / ECHO / ISIG` 在 prompt、tty-exec 期间、tty-exec
之后三处均为 0——驱动基线就是 raw，行编辑器自己也用 raw，所以「快照是否
恢复」在这里**不可观测**，不据此下结论。

## 4. 契约：SPEC V-173

`! --tty` / `tty-exec(...)` 期间，前台进程组收到 SIGINT（真终端的 Ctrl-C）时：

1. 子进程按自身 SIGINT 语义退出，`tty-exec` 返回并把 `code` / `elapsed`
   写进交接摘要与 `Result.value`；
2. 父进程**存活**，不会被同一个 SIGINT 带走；
3. 宿主重画 prompt，下一格可正常输入并求值；
4. `LEAVE` 关闭临时 tap，之后的普通 Ctrl-C 仍是 V-168 的输入中断；
5. 未中断的普通求值 / `exit` 路径一字未改。

回归落点：`t/30-tty-exec-sigint.t`（Linux/WSL 真 PTY，Windows 整段 skip）
与 `tools/tty-check.py` 的检查项。

## 5. 边界 / 明确不做

- **不做** job control（`setpgid` / `tcsetpgrp` / `fg` / `bg`）：D1。
- **不做** termios 快照恢复：本 harness 不可观测；子进程把终端留在 raw
  mode 的风险仍在，列为后续项，需真终端人工确认（见 `tmp/TTY-CHECK.md`）。
- **不做** SIGINT 归属的精确化：父子同组意味着信号同时到达；若子进程忽略
  SIGINT，`tty-exec` 仍会一直等（ADR-0007 §3.4 的无超时边界不变），由用户
  自行结束。
- **不承诺** kill 孙进程（B / V-905 仍是后续项）、不承诺求值中 SIGINT 的
  Rakudo 默认行为（V-168）。
- Windows 原生无 `pty` 模块，真 PTY 回归只在 Linux/macOS/WSL 跑；
  Windows 侧继续由 `prove6` 的非 TTY 守卫覆盖。
- 本版**没有改动 `Sys::Proc.tty-exec` 的实现**：0.72.2 的代码已满足契约，
  缺的是断言。版本号按 patch 递增（0.72.3）。

## 6. 后续项（不在 0.72.3）

| 项 | 出处 | 为什么没一起做 |
|---|---|---|
| termios 快照 / `LEAVE` 恢复 | 补齐方案 §5 阶段 3 | 需要 NativeCall `tcgetattr`/`tcsetattr` + 真终端人工验收，跨平台成本高 |
| REPL `! --pty` 元选项 | 补齐方案 §2 | 与 V-909 / ADR-0007 §2 的显式入口契约冲突，需独立决策 |
| `tty-exec` 期间 Ctrl-C 的**真实终端模拟器**人工确认 | `tmp/TTY-CHECK.md` §7 | 自动化只能验证信号语义，不能验证 vim/less 这类程序自己的终端恢复 |
| B / V-905 孙进程回收 | 0.72.1 任务书 | 进程组 / Job Object，独立设计 |
