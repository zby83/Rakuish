# Rakuish 跨平台架构评审：Windows 支持

- **日期**：2026-11-06
- **评审对象**：Rakuish v0.25.x（`main` @ `286a1a0`）
- **评审范围**：REPL / 引擎进程 / shell 后端 / 安装布局 / 测试与验收
- **评审结论**：**引擎化方向正确，但当前“引擎”被实现成了 POSIX/bash 专属进程。Windows 支持是在这个错误抽象上打补丁，因此 `zef install .` 在 Windows 上失败是架构层面的必然结果，不是单点 bug。**
- **建议**：保留引擎进程，重画“平台边界”；先让 Windows 的 core 可安装、可启动，再决定是否承诺 bash 语义。

---

## 0. 给决策者的五句话

1. **两进程隔离是对的，不要推翻。** REPL 只跑 Raku、shell 语义放引擎，崩溃隔离和语义单一这两个收益在 Windows 上同样成立。
2. **错的是“引擎 = bash 进程 + POSIX 环境协议”这个隐含假设。** Windows 没有 shebang、没有 `/tmp`、没有 `env -0`、没有 `trap`、没有 `kill -0`。
3. **当前 Windows 支持是补丁式的。** 平台差异散落在 `Engine`、`rakuish-sh`、`Platform`、`Exec`、`bin/rakuish` 和测试里，没有收口到一个接口。
4. **安装失败是“测试即门禁”造成的。** `zef install .` 默认跑全部 `t/`，而 `t/` 把 POSIX 语义当成产品契约；Windows 上必然被拦。
5. **先做“平台契约 + 测试分层”，不要先修单个测试。** 否则会一直按下一处、翘起另一处。

---

## 1. 评审方法

本次评审做了三件事：

1. 通读当前架构文档与关键实现：`HANDOFF.md` §5.8、`docs/DESIGN.md`、`docs/ARCHITECTURE.md`、`bin/rakuish`、`bin/rakuish-sh`、`Rakuish::Shell::Engine`、`Rakuish::Shell::Platform`、`Rakuish::Shell::Exec`、`Rakuish::Result`。
2. 在 Windows + Rakudo Star 2026.09 环境实际执行 `zef install .` 与整套 `t/`，记录失败形态。
3. 对照“Linux 全绿”的现状，判断哪些失败是平台假设、哪些是真正的实现缺陷。

> 说明：本文是架构评审，不是 bug 清单。具体失败日志只放在附录，作为证据，不作为结论依据。

---

## 2. 现状架构（As-Is）

### 2.1 进程模型

```
REPL（Raku 进程）
  │  !cmd / `cmd` / 自动回退 / run()
  ▼
引擎进程（bin/rakuish-sh，Raku 脚本）
  ├─ bash 后端：真 bash（默认）
  └─ native 后端：Rakuish::Shell::Lexer/Parser/Expand/Arith/Exec
```

设计目标（`HANDOFF.md` §5.8）是：

- REPL 进程里没有任何 libc 调用；
- shell 语义只在引擎进程里；
- 两个后端可切换；
- native 不支持时**明确报错，不偷偷委托给 sh**。

这套目标本身是合理的。

### 2.2 引擎协议

- REPL → 引擎：临时文件 `--in`，NUL 分隔的命令文本 + heredoc 正文；
- 引擎 → REPL：stdout / stderr / 退出码 + `--env-out` 环境快照；
- 会话变量靠“环境快照求差”跨格存活。

文件传协议、不占 stdin 的选择是对的；问题在**环境快照的实现方式**，见 §4.4。

### 2.3 平台适配现状

目前只有一层很薄的 `Rakuish::Shell::Platform`：

- `default-tmpdir()`
- `default-shell-backend()`
- `shell-binary()`

其余平台差异仍然散落在各处。这不是“分层”，只是“抽了三个函数”。

---

## 3. 哪些设计是合理的（应保留）

| 设计 | 评价 | 理由 |
|---|---|---|
| REPL 与 shell 引擎分进程 | ✅ 保留 | 崩溃隔离；两套语法不互相污染；Windows 同样需要 |
| 协议走临时文件、不占 stdin | ✅ 保留 | 命令必须继承终端 stdin，这个约束跨平台不变 |
| 会话变量用环境快照回传 | ✅ 保留思路 | “引擎跑完把环境带回来”是对的，但格式与采集方式要平台化 |
| native 后端作为无 bash 回退 | ✅ 保留方向 | 但 Windows 上不能实现成“外包给 cmd/bash” |
| `Shell::Heredoc` 纯词法、REPL 不 `use Shell::Exec` | ✅ 保留 | 边界清楚，是引擎化能成立的关键 |
| 后端可切换 | ✅ 保留 | 但“自动探测”要改成“显式选择 + 明确可用性” |

---

## 4. 问题清单（按层）

严重度：**P0 = 阻塞 Windows 安装/启动；P1 = 功能不可用或语义错误；P2 = 可维护性/一致性问题。**

### 4.1 P0：进程启动层假设“脚本可以直接执行”

**现状**

- `bin/rakuish` 与 `bin/rakuish-sh` 都是带 shebang、无扩展名的 Raku 脚本；
- `META6.json` 的 `bin` 直接登记这两个文件（[META6.json](../META6.json#L38-L41)）；
- `engine-path()` 只查找无扩展名的 `rakuish-sh`（[Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L124-L160)）；
- `bin/rakuish` 用 `$?FILE.IO.dirname.IO.parent.add('lib')` 推导模块路径（[bin/rakuish](../bin/rakuish#L21)）。

**Windows 后果**

- `CreateProcess` 不读 shebang，无扩展名脚本不能直接 `run()`；
- zef 在 Windows 上可能生成 `.bat` / `.raku` / `.exe` 包装，实际文件名不保证是 `rakuish-sh`；
- 安装后模块在 `sources/<HASH>`，`<prefix>/lib` 的假设不成立；
- 直接表现是引擎启动失败、`!cmd` 全部 127，或 `run()` 返回 -16/127。

**结论**

引擎启动必须返回“解释器 + 脚本”二元组，而不是“一个可执行文件路径”。安装布局需要 Windows 契约。

---

### 4.2 P0：路径层到处是 POSIX 假设

**现状**

- `bin/rakuish-sh` 的 bash 后端把临时脚本写死到 `/tmp/rakuish-sh-script-...`（[rakuish-sh](../bin/rakuish-sh#L168-L191)）；
- `Engine` 的 `PATH` 用 `split(':')`（[Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L151-L156)）；
- `engine-path()` 用 `prefix ~ '/sources/'` 做字符串比较；
- `engine-interpreter()` 里有一组写死的 Linux 路径（[Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L191-L230)）。

**Windows 后果**

- `C:\...` 不匹配 `/sources/`；
- `PATH` 被按 `:` 切碎（`C:` 本身还会被当成一段）；
- `/tmp` 在 Windows 上是当前盘根目录，且 WSL 的 `/tmp` 又是另一个世界；
- 引擎解释器找不到，回退到 shebang，再次失败。

---

### 4.3 P0：Shell 自动探测不可靠

**现状**

[Platform.rakumod](../lib/Rakuish/Shell/Platform.rakumod#L13-L33) 用 `where bash` 决定默认后端：

```raku
return 'bash' if run('where', 'bash', ...).exitcode == 0;
return 'cmd'  if run('where', 'cmd',  ...).exitcode == 0;
return 'native';
```

**问题**

- `where` 会先搜**当前目录**。仓库根目录被误提交过 `bash`、`true`、`nano` 三个文件，`where bash` 会命中项目根的 `bash`，默认后端直接选错。
- 即使不命中项目根，`C:\Windows\System32\bash.exe` 是 **WSL 启动器**，不是原生 Windows bash。选中它会把路径、进程、信号全部切到 Linux 世界。
- `shell-binary()` 固定返回 `['bash', '-c']` / `['cmd', '/c']`，没有绝对路径，也没有“探测到但不可执行”的降级。

**结论**

“自动探测”要改成“显式后端选择 + 可用性验证”。Windows 上不应默认把 WSL 当 bash。

---

### 4.4 P0/P1：环境回传协议是 POSIX 专属

**现状**

[rakuish-sh](../bin/rakuish-sh#L168-L191) 的 bash 后端靠：

```bash
trap 'env -0 > /tmp/...' EXIT
```

引擎侧再用 NUL 分隔的 `KEY=VALUE` 解析环境。

**Windows 后果**

- `cmd` 没有 `trap`，也没有 `env -0`；
- Windows 环境块大小写不敏感，还有 `=C:` 这类特殊变量；
- PowerShell 的 `$env:` 不是“进程环境快照”的等价物；
- 编码/长度/转义规则都不同。

**结论**

“shell 跑完把环境吐出来”这个契约需要平台化。建议协议改成 JSON，由各后端实现 `dump-env`，不要把 `env -0` 写进引擎主流程。

---

### 4.5 P1：daemon 生命周期默认 POSIX

**现状**

- `nohup ... &` 起 daemon（[Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L314-L318)）；
- `kill -0` 判活、`kill -9` 杀进程（[Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L237-L244)、[Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L339-L357)）；
- PID 文件 + 文件轮询做 IPC。

**Windows 后果**

- 没有 `nohup` / `kill -0` / 后台 `&`；
- PID 复用与权限模型不同；
- 文件轮询在杀毒软件/文件锁下不稳定。

**结论**

Windows 要么明确禁用 daemon（回退单次进程），要么用命名管道 + Job Object 重做。不要试图把 `nohup`/`kill` 翻译成 PowerShell 命令。

---

### 4.6 P1：Windows native 后端违反自己的架构红线

**现状**

[HANDOFF §5.8.7](../HANDOFF.md#L1209-L1230) 明确写了：**native 不支持就明确报错，不许偷偷交给 sh**。  
但 [Exec.rakumod](../lib/Rakuish/Shell/Exec.rakumod#L82-L120) 的 `exec-native-windows` 做的正是“把 pipeline 拼成字符串，外包给 cmd/bash”：

```raku
my $cmd-line = @cmd-strings.join(' | ');
run(@b[0], @b[1], $cmd-line, ...)
```

而 `shell-quote` 是简化版，会丢引号、丢重定向、丢 `&&`/`||` 语义。这和“引擎纯化”的决策直接冲突。

**结论**

Windows 的 native 后端目前不是后端，是转发器。要么真正实现，要么明确不支持，不能保持现在这种“看起来支持、语义悄悄变了”的状态。

---

### 4.7 P0：安装/打包层没有 Windows 契约

**现状**

- `META6.json` 登记两个无扩展名脚本（[META6.json](../META6.json#L38-L41)）；
- `bin/rakuish` 用 `$?FILE` 推 `lib`；
- `engine-path()` 只认无扩展名 `rakuish-sh`；
- 测试阶段默认执行全部 `t/`。

**Windows 后果**

- zef 的 wrapper 生成规则、bin 目录布局、脚本后缀都不在项目控制内；
- 安装后 `rakuish` 可能能启动，但 `!cmd` 找不到引擎；
- 测试阶段被 POSIX 断言拦住，安装直接失败。

---

### 4.8 P0：测试没有平台分层

**现状**

- 53 个 `.t`，绝大多数直接调用 `sh`、`printf`、`grep`、`ls`、`~`、`/bin`、`/home`；
- 没有 `plan skip-all`、没有 `t/posix/` 子目录、没有 Windows CI 矩阵；
- `zef install .` 默认跑全部测试。

**证据**

例如 [t/02-platform.t](../t/02-platform.t#L35)：

```raku
my $r = run-capture('sh', '-c', 'echo OUT; echo ERR >&2; exit 3');
```

这在没有 POSIX `sh` 的 Windows 上必然失败。

**结论**

测试要分成“跨平台 core”和“平台专项”。安装门禁只保证 core。

---

### 4.9 P1：文档与目标冲突

- [README.md](../README.md#L3) 仍写“只支持 Linux”；
- [DESIGN.md](../docs/DESIGN.md#L164-L184) 有“为什么放弃 Windows”的整节结论；
- [ARCHITECTURE.md](../docs/ARCHITECTURE.md#L1-L17) 自己标注“历史文档，已被取代”。

现在的目标是“同时支持 Windows 和 Linux”，但仓库里没有一份文档说明 **Windows 到底承诺哪些语义**。这会导致实现继续漂移。

---

### 4.10 P2：仓库卫生问题会直接影响后端探测

仓库根目录存在被误提交的 `bash`、`true`、`nano` 三个文件：

- `bash` 内容是一段 REPL 输入（`%help` / `exit`）；
- `true` 内容是一段 `%config` 会话；
- 它们会让 `where bash` / `where true` 命中项目根，干扰默认后端探测。

这不是架构问题，但会让“自动探测”在最关键的第一步就出错，建议 P0 一并清理。

---

## 5. 根因分析

### 5.1 根因一：平台边界没有抽象

跨平台至少需要四层抽象：

```
进程启动层：shell 可执行文件怎么找、怎么传 argv、怎么判断存在
路径层    ：tmpdir / PATH 分隔符 / 路径规范化 / WSL 与 Windows 边界
环境层    ：环境快照怎么序列化、怎么回传、大小写/编码规则
语义层    ：bash / cmd / native 各自承诺什么，不支持时怎么报错
```

当前这四层没有收口，平台差异散落在 `Engine`、`rakuish-sh`、`Platform`、`Exec`、`bin/rakuish` 和测试里。每补一个 Windows 分支，都可能破坏 Linux 的隐含假设。

### 5.2 根因二：把 POSIX 语义当成了产品契约

`t/` 里的断言不是“测试”，而是事实上定义了产品语义：`/bin`、`~`、`printf`、`grep`、`sh`、`\n`。  
当这些测试成为 `zef install` 的门禁时，Windows 支持就不是“实现问题”，而是“契约冲突”。

### 5.3 根因三：用“自动探测 + WSL 兜底”代替产品决策

现在没有明确回答：

- Windows 上是否承诺 bash 语义？
- 如果承诺，依赖 Git Bash 还是允许 WSL？
- 如果不承诺，native/cmd 的能力边界是什么？

没有这个决策，代码只能继续“探测到什么用什么”，而探测结果在不同机器上不可重复。

---

## 6. 目标架构（To-Be）

### 6.1 分层

```
Rakuish::Platform             host 层：tmpdir / PATH / spawn / pid / env 编解码
Rakuish::Shell::Backend       接口层：argv-prefix / quote / env-dump / available?
  ├─ PosixBash                Linux：bash -c，env 由 wrapper dump
  ├─ WindowsCmd               Windows：cmd /c，env 用 set 解析或只支持 native
  └─ Native                   纯 Raku shell 层（跨平台，能力子集）
Rakuish::Shell::Engine        协议层：只负责 encode/decode/launch，不写平台分支
```

原则：

- **平台分支只允许出现在 `Platform` 和 `Backend` 实现里。**
- `Engine` 只依赖接口，不依赖 `$*DISTRO`。
- `bin/rakuish-sh` 不直接拼 `/tmp`、不直接 `run('bash', ...)`，全部走 `Backend`。

### 6.2 关键接口（概念签名）

```raku
# Rakuish::Platform
sub tmpdir(--> IO::Path)
sub path-sep(--> Str)                 # ':' or ';'
sub path-dirs(--> List)               # 已按平台切分
sub which(Str $name --> IO::Path)     # 显式扫描 PATH，不依赖 where
sub spawn-capture(@argv, :%env, :$cwd --> ProcResult)
sub env-to-file(%env, IO::Path $path)
sub env-from-file(IO::Path $path --> Hash)

# Rakuish::Shell::Backend
method available(--> Bool)
method argv-prefix(--> List)          # ('bash','-c') / ('cmd','/c') / ()
method quote(Str $s --> Str)
method dump-env-command(IO::Path $path --> Str)
```

### 6.3 引擎协议改为平台中立 JSON

请求：

```json
{
  "cmd": "echo hi",
  "bodies": { "EOF": "..." },
  "env": { "FOO": "bar" },
  "last_status": 0,
  "capture": true
}
```

响应：

```json
{
  "code": 0,
  "stdout": "hi\n",
  "stderr": "",
  "env": { "FOO": "bar" }
}
```

要点：

- 文件和 stdin 分离的原则不变；
- 不再依赖 `env -0` / `trap` / NUL 文本；
- 编码统一 UTF-8；
- 环境快照由各后端自己实现 `dump-env`，解析在 `Platform`。

### 6.4 引擎启动返回“解释器 + 脚本”

```raku
sub engine-command(--> List) {
    # Linux 源码树：('bin/rakuish-sh',)
    # Linux 安装后：('/prefix/bin/rakuish-sh',)
    # Windows：($*EXECUTABLE, 'C:\...\bin\rakuish-sh')
    # Windows zef wrapper：($*EXECUTABLE, 'C:\...\bin\rakuish-sh.raku')
}
```

`engine-path()` 应改名为 `engine-command()`，并支持：

- 无扩展名；
- `.raku`；
- `.bat` / `.cmd`；
- `.exe`。

### 6.5 安装布局契约

- `bin/rakuish` 不再用 `$?FILE` 推 `lib`，改用 `$?DISTRIBUTION` 或显式 `RAKUISH_LIB`；
- `META6.json` 的 `bin` 在 Windows 上允许 `.raku` wrapper；
- 安装后 smoke test 只验证：
  - `rakuish --version`；
  - `rakuish` 能进入 REPL；
  - `1+1` 能求值；
  - 选定的后端能跑一条命令。

---

## 7. Windows 支持策略（需要产品决策）

| 方案 | 承诺 | 优点 | 缺点 | 建议 |
|---|---|---|---|---|
| **A. Windows 只承诺 native/cmd** | 不承诺 bash 语义 | 工作量可控；无外部依赖；测试可分层 | Windows 用户不能直接用 bash 语法 | **推荐作为基线** |
| **B. Windows 依赖 Git Bash** | 承诺 bash 语义 | 与 Linux 行为一致；复用现有测试 | 需要显式安装 Git Bash/MSYS2；路径桥接复杂 | 作为“bash 增强档” |
| **C. 用 WSL 当 Windows bash** | 看起来有 bash | 本机已有 WSL 时能跑 | 路径/进程/信号三套世界；不可移植；CI 难 | **不建议** |
| **D. 放弃 Windows** | 只支持 Linux | 最省事 | 与当前目标冲突 | 不采用 |

**建议**：先落 A，让 Windows 的“核心 REPL + native/cmd”可用；B 作为可选增强，通过显式配置启用，不要自动探测。

---

## 8. 测试分层与安装门禁

### 8.1 目录分层

```
t/core/      跨平台：Incomplete / Platform / Eval / Result / Script / META6 / 安装 smoke
t/posix/     Linux 专项：shell 语义、heredoc、管道、信号、bash 对拍
t/win/       Windows 专项：cmd/native、路径、安装布局
```

### 8.2 迁移策略（不要求一次搬完）

1. 新增 `t/lib/TestPlatform.rakumod`，提供：
   - `skip-posix($reason)`：Windows 上 `plan skip-all`；
   - `skip-windows($reason)`：非 Windows 上 `plan skip-all`；
   - `posix-shell-available()`。
2. 先在现有 `t/` 文件顶部加跳过，不立即移动文件。
3. 新测试直接按 `t/core` / `t/posix` / `t/win` 放。
4. 等稳定后再物理迁移。

### 8.3 安装门禁

- Windows：`t/core` 必须全绿；`t/posix` 允许 `skip-all`；
- Linux：全部必须绿；
- CI 矩阵：
  - Linux（全量）；
  - Windows（core + 安装 smoke）；
  - 可选 Windows + Git Bash（posix 子集）。

### 8.4 跳过不是“遮丑”

`skip-all` 必须满足：

- 有明确原因字符串；
- 在测试输出里能数出跳过了多少文件；
- core 里不允许出现“因为 Windows 所以跳过核心功能”的条目。

---

## 9. 分阶段改造计划

### P0：让 Windows 能装、能启动（1–2 天）

| 任务 | 交付物 | 验收 |
|---|---|---|
| 定义 `Platform` 契约 | `tmpdir` / `path-sep` / `path-dirs` / `which` | 代码里不再出现裸 `/tmp`、`split(':')` |
| 引擎启动改 `(interp, script)` | `engine-command()` | Windows 源码树和安装布局都能启动 |
| 安装布局支持 `.raku` / `.bat` / `.exe` | `engine-command()` 测试 | 安装 smoke 通过 |
| 测试跳过脚手架 | `TestPlatform` + `t/` 顶部跳过 | Windows `zef install .` 退出码 0 |
| 清理仓库根 `bash` / `true` / `nano` | 删除提交 | `where bash` 不再命中项目根 |
| 新增 ADR | `docs/ADR-0002-cross-platform.md` | 明确 Windows 承诺 |

**P0 完成标准**：

```powershell
zef install .          # Windows PowerShell，退出码 0
rakuish --version      # 正常输出
rakuish                # 能进 REPL
1 + 1                  # 能求值
!echo hi               # 选定后端能跑
```

Linux 侧：原有全量测试仍全绿。

### P1：让 Windows 功能可用（2–4 天）

- 环境回传协议 JSON 化；
- Windows daemon 禁用或替换（命名管道 + Job Object）；
- `cmd` 后端实现 `argv-prefix` / `quote` / `env-dump`；
- 路径补全、`~`、`cd` 的 Windows 行为对齐；
- CRLF 与文本模式输出统一。

### P2：补齐后端语义（按产品决策）

- 方案 A：把 native 后端在 Windows 上真正实现，删掉“外包 shell”；
- 方案 B：显式检测 Git Bash，提供 `bash` 后端，失败时给安装指引；
- 增加 Windows CI 矩阵与安装 smoke。

### P3：文档与发布

- 更新 README / DESIGN / ARCHITECTURE；
- 增加“平台支持矩阵”；
- 发布说明里写清楚 Windows 的能力边界。

---

## 10. 验收标准（Definition of Done）

### Windows

- [ ] `zef install .` 在 PowerShell 下退出码 0；
- [ ] `rakuish --version` 正常；
- [ ] `rakuish` 能进入 REPL；
- [ ] `1 + 1` 输出 `2`；
- [ ] 选定后端能执行一条命令（native/cmd 或 Git Bash）；
- [ ] `zef uninstall Rakuish` 能干净卸载；
- [ ] `t/core` 全绿，`t/posix` 全部显式 skip，skip 数量可统计。

### Linux

- [ ] `bash tools/run-all.sh` 全绿；
- [ ] `zef install .` 退出码 0；
- [ ] 安装后 `rakuish --version` / REPL / `!cmd` 正常；
- [ ] 没有因为 Windows 改造引入回归。

### 架构

- [ ] `Engine` 中不再出现 `$*DISTRO` 分支；
- [ ] `bin/rakuish-sh` 中不再出现 `/tmp`、`run('bash', ...)`；
- [ ] 平台差异只出现在 `Platform` 与 `Backend` 实现；
- [ ] 测试目录分层完成，安装门禁只跑 core。

---

## 11. 风险与不做什么

### 风险

1. **Rakudo 2026.09 的 `$?FILE` 行为变化**：模块里的 `$?FILE.Str` 可能带 ` (ModuleName)` 后缀，不能直接当路径用。路径解析必须显式清洗。
2. **`where` 的当前目录优先**：任何自动探测都不能用 `where` 裸查，必须显式扫描 PATH 并排除 cwd。
3. **WSL 路径边界**：一旦允许 WSL bash，所有临时文件、cwd、环境变量都要做路径翻译；不建议。
4. **Windows 文本模式 CRLF**：stdout 比较、临时文件读写都要用二进制或统一换行。
5. **zef 的 site/home 仓库分裂**：依赖装在 home、安装目标选 site 时，staging 仓库可能看不到 home 依赖；这是环境问题，不是 Windows 专属，但会让安装失败看起来像平台问题。

### 不做什么

- 不把 WSL 当 Windows 的默认 bash；
- 不用“自动探测到什么就用什么”代替产品决策；
- 不在 `Engine` 里继续加 `if is-win`；
- 不为了让测试变绿而跳过 core 功能；
- 不继续维护“native 在 Windows 上外包给 shell”的假实现。

---

## 12. 需要开发者回答的问题

1. Windows 上是否承诺 bash 语义？
2. 如果承诺，是否接受“必须安装 Git Bash/MSYS2”这个前置条件？
3. Windows 是否必须支持 daemon，还是可以回退单次进程？
4. Windows 的“核心可用”范围是什么：只 Raku eval + magic，还是也要 shell 管道/重定向/heredoc？
5. 是否接受把现有 53 个 `t/` 分成 core / posix / win 三层？

这五个问题回答后，P0 的实现范围就可以锁定。

---

## 附录 A：本次评审环境的现象记录（仅供参考）

在 Windows + Rakudo Star 2026.09 下：

1. `zef install .` 默认安装目标为 `site`，而 `Commands` / `Prompt` 装在 `home`；zef 的 staging 仓库链看不到 `home`，在 staging 编译阶段报 `Could not find Commands`。
2. 用 `--to=home` 绕过 staging 后，进入测试阶段：约 20 个测试文件、114 条断言失败。
3. 失败集中在：
   - 依赖 `sh` / `printf` / `grep` / `ls` 的测试；
   - `/bin`、`/home`、`~` 等 POSIX 路径；
   - `\n` 与 `\r\n`；
   - `PATH` 分隔符与引擎路径；
   - META6 provides 的路径分隔符（`\` vs `/`）。
4. 模块里的 `$?FILE.Str` 在当前 Rakudo 上带 ` (ModuleName)` 后缀，直接 `.IO` 会得到不存在的路径。

这些现象说明：Windows 失败不是单点，而是“启动层 + 路径层 + 环境层 + 测试层”同时不满足。

---

## 附录 B：关键代码位置索引

| 主题 | 位置 |
|---|---|
| 引擎架构说明 | [HANDOFF.md §5.8](../HANDOFF.md#L1101-L1200) |
| 引擎纯化原则 | [HANDOFF.md §5.8.7](../HANDOFF.md#L1209-L1230) |
| 引擎路径解析 | [Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L124-L160) |
| 引擎解释器选择 | [Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L191-L230) |
| daemon 生命周期 | [Engine.rakumod](../lib/Rakuish/Shell/Engine.rakumod#L314-L357) |
| 后端探测 | [Platform.rakumod](../lib/Rakuish/Shell/Platform.rakumod#L13-L33) |
| bash 临时脚本 | [rakuish-sh](../bin/rakuish-sh#L168-L191) |
| Windows native 外包 | [Exec.rakumod](../lib/Rakuish/Shell/Exec.rakumod#L82-L120) |
| 安装入口 | [rakuish](../bin/rakuish#L21) |
| bin 登记 | [META6.json](../META6.json#L38-L41) |
| POSIX 测试示例 | [t/02-platform.t](../t/02-platform.t#L35) |
| 旧平台结论 | [DESIGN.md](../docs/DESIGN.md#L164-L184) |

---

**评审人结论**：引擎化继续保留；先重画平台边界，再谈 Windows 功能。当前最贵的不是“缺一个 Windows 分支”，而是“没有一份 Windows 语义契约”。把契约定下来，`zef install` 和后续维护都会变得可控。
