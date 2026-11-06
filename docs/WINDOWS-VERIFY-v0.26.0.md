# Windows 验证报告 · v0.26.0

> 验证对象：`C:\Users\Admin\Rakuish`（提交 `a9ff8f6`，基于 tag v0.26.0 `c137a1f`）
> 环境：Windows 11 Build 26300 · Rakudo Star 2026.09（`C:\rakudo\bin`）· PowerShell 5.1
> 验证方式：脚本化 REPL 冒烟 + `t/` 全套 53 个测试文件逐个跑

## 一、结论

**Windows 能跑。** 双语言 REPL 主干（启动、Raku 解析/求值/渲染、内建命令、外部命令调用、补全、配色、多行、帮助）全部可用；
不可用的是**依赖 bash 的那一层**（管道、heredoc、命令替换、`run :in` 引擎链路）—— 与交接文档的承诺边界一致（Windows 只承诺 native 后端）。

`t/` 全套：**53 个文件 · 21 通过 · 32 失败**。失败几乎全部集中在两类：
① 测试本身写死了 POSIX 路径与语义（`/tmp`、`/home`、`~root`、`/dev/null`、`ls`/`true` 必在 PATH、x 位）；
② 需要 bash 外包才能实现的 shell 语法。

## 二、本轮修复（3 个提交）

`3a948d9` REPL 在 Windows 上可用

| # | 问题 | 修法 |
|---|------|------|
| 1 | 引擎路径经 Str 往返丢盘符（`C:` 被当成相对路径） | `Platform.abs-io` + `Engine.engine-path` 改走 `$module.parent` 链 |
| 2 | Windows 上 `engine-interpreter` 找不到 rakupp/moar 候选链 | Windows 直接用 `$*EXECUTABLE` |
| 3 | PATH 用 `:` 分割（Windows 是 `;`） | 两处 `split(':')` 改 `split(path-sep())` |
| 4 | `run-shell-line` 因 capture 退化成慢路径导致输出丢失 | `exec-fast` 增加 `:$capture`，快路径支持捕获 stdout/stderr |
| 5 | REPL 注入的 `--color=always` 被内建 `ls` 当成目录名 | `builtin-ls` 过滤选项，只取首个非选项参数 |
| 6 | 每行刷 `daemon failed to start` | `daemon-supported` 判定，Windows 静默退化并清理文件 |
| 7 | 退出码显示 `4294967280` | `norm-exitcode` 归一为 signed |

`a9ff8f6` PATH 探测按平台分隔符/扩展名展开

| # | 问题 | 修法 |
|---|------|------|
| 8 | `IO::Path.x` 在 Windows 上抛 `rindex search target requires a concrete string, but got null`，把 `ls -l` 整个拖死 | `Platform.is-exec`：Windows 按 `exe/bat/cmd/com/ps1` 扩展名判定，POSIX 仍走 `.x` |
| 9 | `executable-in-path` 用 `:` 分割 PATH、命令不带 `.exe` 就查不到 | 改用 `path-sep()` + 扩展名候选展开 + `is-exec` |

修复效果对照：

| 测试 | 修复前 | 修复后 |
|------|--------|--------|
| `t/22-ls-color.t` | 0 / 29（`.x` 抛异常直接 255 退出） | 28 / 29 |
| `t/14-bin.t` | 1 / 4（同上） | 4 / 4 |
| `t/29-autoshell.t` | 依赖 PATH 的项失败 | 26 / 27 |
| REPL `!nosuchcmd` | `exit 4294967280` | `exit -16` |

`f56101d` 入库 Windows 架构评审 + 清理误提交的 REPL 日志

- `docs/ARCH-REVIEW-WINDOWS.md` 一直未跟踪，现入库；
- 根目录 `bash` / `true` / `nano` 是脚本化测试把 cwd 当输出目标产生的垃圾（内容就是 `%help`、`exit` 之类 REPL 输入），
  但因与真实命令同名，Windows 的 `where` 与 PATH 探测**优先命中 cwd** ⇒ 假的 `bash` 会让 `shell-binary` 误判本机有 bash。
  已删除并加入 `.gitignore`（含 `08-tmp/`）。

## 三、剩余失败的归因

### A. 测试侧 POSIX 假设（不是产品缺陷）

| 测试 | 症状 |
|------|------|
| `t/19-cd.t`、`t/20-path-complete.t` | `/tmp`、`/home`、`/ho → /home` 补全断言 |
| `t/33-shell-expand.t` | `~root` 展开 |
| `t/45-builtins.t` | 把 `/dev/null` 写成 `C:\dev\null` |
| `t/50-p5-script.t` | 临时目录假设 |
| `t/52-script-shebang.t` | 跑 `#!/bin/bash` 脚本 |
| `t/29-autoshell.t` | 「`ls` 必在 PATH」，Windows 没有 `ls.exe` |
| `t/04-loop.t`、`t/07-summary.t`、`t/08-run.t`、`t/09-complete.t`、`t/27-rc.t`、`t/30-path-quote.t`、`t/47-run-display.t`、`t/48-complete-p3.t` | 绑在 `ls`/`echo`/家目录形态上的断言 |

### B. 需要 bash 外包（Windows 无 bash 后端，属承诺外）

`t/06-slow-run.t`、`t/18-backtick.t`、`t/34-shell-exec.t`、`t/35-shell-session.t`、`t/36-shell-andor.t`（管道）、
`t/37-shell-cmdsub.t`（命令替换）、`t/38-shell-heredoc.t`（heredoc）、`t/39-shell-special-params.t`、`t/41-shell-param.t`、
`t/42-shell-engine.t`、`t/43-script.t`、`t/44-result.t`、`t/46-rdsl-sugar.t`（`:in` 引擎链路）、`t/53-native-parity.t`

REPL 里的表现：`!echo hi | cat` → `exit 127`（native 后端提示「需要 shell 外包」写进了 stderr，但显示层只用 stdout，用户看不到这句话）。

### C. 真正的待办

1. `t/51-meta-provides.t`：META6 provides 里的路径是 `lib/Rakuish/...`，测试比对时用的却是 `lib\Rakuish\...`（Windows 反斜杠），
   导致 21 条全部「未登记」。21 = 21 说明条目数没错，只是分隔符没归一。
2. `t/22-ls-color.t` 第 28 项：`! --numbers ls` 上色注入没生效（`--numbers` 剥掉后没有补 `--color=always`）。
3. `t/02-platform.t`：`run-capture` 在 Windows 上收不到 stdout/stderr（同样影响 `t/07`、`t/08` 的 summary 断言）。
4. `t/45-builtins.t`：`read-into` 遇到 `/dev/null` 应识别为「丢弃输出」而不是当路径打开。

## 四、下一步建议

1. **测试平台分层**（交接文档里本来就标了 P0）：给 `t/` 加 `plan skip-all` / `SKIP` 网关，
   把 B 类整体标成「需 bash 后端」，A 类改成 `default-tmpdir()` / `default-home()` 之类的平台抽象，C 类才是要修的真 bug。
2. **native 后端的管道**：要么实现最小管道（`|` 分段 + `Proc` 串联），要么在 REPL 层把 127 的 stderr 亮出来，别让用户面对一个光秃秃的退出码。
3. **Windows 的外部命令**：`exec-executable` 现在只认带扩展名的完整路径，
   建议统一走 `executable-in-path`（已支持 `.exe` 展开），让 `!python`、`!git` 这类裸命令直接可用。
