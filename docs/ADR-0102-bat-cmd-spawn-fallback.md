# ADR-0102：Windows `.bat`/`.cmd` spawn 兜底（`cmd.exe /d /c` 改写）

- 日期：2026-12-28
- 版本：Rakuish 1.47.0
- 状态：Accepted（1.47.0）
- 关联：SPEC §3.142（V-459）；补足 ADR-0049（Windows cmd 内建重写：`echo`/`dir`/`type` 等 PATH 上**什么文件都没有**的内建），本文管 PATH 上**只有 `.bat`/`.cmd` 没有 `.exe`** 的脚本包装；不改写 ADR-0049 及其它历史 ADR 原文。

## 1. 背景

用户现场（Windows，`bin/rakuish` REPL）：

```text
❯ !! raku-pm
Unhandled exception in code scheduled on thread 4
Failed to spawn process raku-pm: no such file or directory (error code -4058)
```

`where.exe raku-pm` 明明能找到 `C:\rakudo\share\perl6\site\bin\raku-pm` 与 `raku-pm.bat`——为什么 Rakuish 说找不到？

根因是**平台可执行文件语义**而非 raku-pm 安装残缺：

- Windows 的 `CreateProcess` 只执行 `.exe`：命令名没有扩展名时只补 `.exe`；显式给 `.bat`/`.cmd` 路径也会因不是 PE 镜像而失败（`ERROR_BAD_EXE_FORMAT`）。批处理脚本必须交给 `cmd.exe /c` 解释。
- zef 安装的 CLI 工具（`raku-pm` / `zef` / `rakuish` …）在 Windows 上只有 `.bat` 包装 + 无扩展名脚本，没有 `.exe`。PowerShell / cmd / Git Bash 能跑是因为它们自己做 PATHEXT / shebang 解析；Raku 的 `Proc::Async` / `Proc` 直接 `CreateProcess`，于是报 `-4058 (ENOENT)`（`ERROR_FILE_NOT_FOUND`）。
- ADR-0049 已有的 `win-cmd-builtin-argv` 只覆盖「PATH 上没有任何同名文件」的 cmd 内建（`echo` / `dir` / `type` …），且只在引擎侧 `!` 非 TTY 分发层生效；对 `.bat` 包装不覆盖，`!!`（TTY 直通，父进程 `tty-exec`）也不经过那层。

实测（1.46.0）：

- `! raku-pm`（非 TTY，引擎侧 `spawn`）：干净报 `错误: Failed to spawn process raku-pm: no such file or directory (error code -4058)`，不崩；
- `!! raku-pm`（TTY 直通，父进程 `Sys::Proc.tty-exec`）：同一 spawn 失败在异步调度线程上冒成 `Unhandled exception in code scheduled on thread 4`，随后引擎退出并自动重启（快照恢复，会话状态丢失连接/闭包类变量）——触发条件就是「spawn 失败 + TTY 直通」这一组合；
- 临时绕过：`! cmd /d /c raku-pm help` 可用（已验证），但不是正常用法。

## 2. 决策

在 **`Sys::Proc` 层**（不是 Shell 分发层）加 Windows `.bat`/`.cmd` 兜底，统一覆盖 `!`、`!!`、管道各段、DSL `exec` / `tty-exec` 与 `Sys.exec` 门面：

### 2.1 改写规则 `win-bat-fallback-argv($exe, @args --> List)`

非 Windows 直接返回空 List；Windows 上：

1. **显式路径**（含 `/` 或 `\`）：文件必须存在且扩展名是 `.bat` 或 `.cmd` 才改写；其它路径原样交给 spawn（该失败就失败）。
2. **裸命令名**：按 CreateProcess 的目录顺序（`$*CWD` → `PATH` 逐项）查找：
   - 任一目录存在 `<name>.exe` → **不改写**（CreateProcess 会优先跑它，轮不到 cmd）；
   - 否则存在 `<name>.bat` 或 `<name>.cmd`（或裸名本身带 `.bat`/`.cmd` 且存在）→ 改写；
   - 都没有 → 返回空 List，照旧让 spawn 报 `-4058`，不假装成功。
   - `PATH` 读取必须**大小写不敏感**：Windows 注册表键是 `Path`，Rakudo 的 `%*ENV<PATH>` 会取到 Nil（`Sys.rakumod` 的 `env-var` 已记过同一坑）——新增 `win-env-path()` 做大小写不敏感查找。
3. **转义口径**：与 ADR-0049 的 `Shell::cmd-line-escape` 一致——元字符 `& | < > ^ ( ) %` 逐个前置 `^` 拼成一行；`"`、`\r`、`\n`、NUL 参数**拒绝改写**（cmd 对这些没有可靠转义口径，宁可退回原样 spawn 失败，也不静默改变语义）；行尾是 `\` 时补一个空格（cmd 会吃掉收尾引号，ADR-0049 实测）。
4. 返回 `('cmd.exe', '/d', '/c', <整行>)`。

### 2.2 接入点

- `Sys::Proc.spawn()`：在 `Proc::Async.new` 之前改写 `$real-exe` / `@real-argv`；Handle 仍记录**原始** `exe`/`argv`（对用户诚实），并新增 `win-cmd-fallback` 字段写进 `Result.value<win-cmd-fallback>`（空串 = 未改写）。
- `Sys::Proc.tty-exec()` 的 Windows `Proc::Async` 分支：同款改写后照常 `bind-stdin/stdout/stderr` 直通。
- `spawn-pipeline()` 逐段调 `self.spawn`，管道自动被覆盖，无需另改。
- 与 ADR-0049 的分工不变：引擎侧 `win-cmd-builtin-argv` 管内建（`! echo hi` 等）；本兜底在 `Sys::Proc` 层管 `.bat`/`.cmd` 文件。两者互不依赖、不会双重改写（`cmd.exe` 有 `.exe`，兜底对它是空操作）。

### 2.3 明确不做

- 不引入 shell 语法：不改 `!` 的 argv-only 契约（V-901），不改 V-123 的转义原则；分隔仍是空格，不是 `cmd /c` 的 `&` 链。
- 不解析 / 执行无扩展名的脚本文件（`raku-pm` 本体那种）：CreateProcess 和 cmd 都跑不了它们，改写只会假成功。用户要跑它们应调 `.bat` 包装或显式 `raku <脚本>`。
- 不改 `:env(...)` 传入的自定义 PATH（兜底只看宿主 `PATH` + 当前目录）；属边缘场景，文档如实标注。
- 不给 `.bat` 之外的可执行脚本类型（`.js`/`.py` 等）做关联，不做 PATHEXT 全量解析。

## 3. 验收

- 新增 `t/144-win-bat-spawn.t`（平铺断言、`done-testing`）：Windows 20 条全绿，覆盖裸名 `.bat` / `.cmd`、显式 `.bat` 路径、同名 `.exe` 优先不改写、真不存在仍干净失败、含引号参数拒绝改写、`&` 元字符转义字面传递、`Sys.exec` 端到端；POSIX 整段 skip（`skip ..., 20` 后 `done-testing`）。
- 端到端（Windows 本机实测）：临时 `PATH` 放 `myprog.bat`，`echo '! myprog hi there' | raku -Ilib bin/rakuish` 输出 `E2E-BAT-OK hi there`；`echo '! raku-pm help' | raku -Ilib bin/rakuish` 输出 raku-pm 帮助（不再 `-4058`）。
- 反向验证（本机实测）：不存在的命令仍 `ok=False code=127` 且 `value` 无 `win-cmd-fallback` 标记；`cmd.exe` 等已有 `.exe` 的命令不改写、`value` 无标记。
- 版本与文档守卫：`t/51-meta-provides.t` 全绿（版本 `1.47.0`、ADR 共 **102** 份全部一致）；`t/52` 不变（109 条，未新增模块）。
- 未改模块清单：仅改 `lib/Rakuish/Sys/Proc.rakumod`、版本常量 + 文档/守卫；`lib/` `.rakumod` 文件数与 `META6.json provides` 条目不变（108 个模块）。

## 4. 1.58.1 补记：补全探测侧同样不能裸 spawn

现场（1.58.0，Windows）：在 `!!raku-pm` / `!!raku-pm -` 处按 Tab 触发
`Unhandled exception in code scheduled on thread 4` + `Failed to spawn process
raku-pm: ... -4058`，随后引擎退出并由快照重启。根因是 `Shell.!probe-options`
的旧 `!probe-live` 用 `Proc::Async.new($cmd, $flag)` 直接 spawn **裸命令名**
（不是 `Sys::Proc` 的调用点，绕过了本文 §2 的兜底；`.bat` 包装只有显式交给
`cmd.exe /d /c` 或 `run` 的包装解析才可执行）。

修复（1.58.1）：`Shell` 补全探测统一改走 `OptTable::resolve-executable` 定位
真实 `.bat/.cmd` 路径 + `probe-args` 的 `run` 线程 + `try` 读取输出；删除
`Shell` 内的 `Proc::Async` 裸 spawn 方法。同时 `probe-args` 容忍非零退出并把
latin1 高位字节压成非 ASCII 占位符（避免 NEL 拆行），`extract-subcommands` 支持
本地化分组帮助；`!` / `!!` 第一参数位补子命令，`help <sub>` 优先提取子命令
选项。详见 SPEC §3.145、CHANGELOG 1.58.1、`t/151` 与 `t/144`。
