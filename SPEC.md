# Rakuish 语法 SPEC（v0.2 / API v2 · **LEGACY**）

> ⚠ **自 0.33.0（Phase 5a）起，本文件只描述 v2 兼容入口 `bin/rakuish-v2` 的语法。**
> 默认入口 `bin/rakuish` 已是 V3（Raku 原生，无 bash 子集 / 无 `%magic`），
> 它的唯一真值是 [`docs/SPEC-v3.md`](docs/SPEC-v3.md)；两者语义互不复用。
> v2 栈计划在 Phase 5b 整体下线（**待产品试用后确认**），届时本文件应删除或改写。
> 见 [`docs/ADR-0001-raku-native.md`](docs/ADR-0001-raku-native.md) §2.4。

> **在 v2 范围内，本文件仍是唯一真值。** 测试用例的 `expected` 必须能在这里找到对应条款（编号 `S-xx`）；
> SPEC 里没有的构造，测试直接断言 `X::Rakuish::Unsupported`。
> 与 bash/POSIX 的差异不是"还没做"，而是**明确的设计决定**——见 §9 不支持的构造。

适用范围：`!` 前缀之后的内容（命令模式）与 `.rakush` 脚本里的命令格。

---

## 1. 词法（S-10x）

| 条款 | 元素 | 规则 |
|---|---|---|
| S-101 | 分隔符 | 空格、Tab、换行；引号内不分割 |
| S-102 | 单引号 `'...'` | 完全字面，无插值、无转义（`\'` 也不行） |
| S-103 | 双引号 `"..."` | 支持 `$name` / `$ENV{K}` 插值；只支持 `\"` `\$` `\\` 三种转义，其余反斜杠原样保留 |
| S-104 | 反斜杠 | 仅在双引号内与 `\ `（转义空格）有意义；其它场景原样保留 |
| S-105 | 注释 | `#` 到行尾；引号内的 `#` 不算注释 |
| S-106 | 续行 | 行尾单独 `\` 表示续行（下一行拼接，插入一个空格） |
| S-107 | 位置信息 | 每个 Token 与 AST 节点都带 `line`/`col`（1-based），报错与高亮都依赖它 |
| S-108 | 纯函数 | 解析不读环境、不展开变量、不做 glob、不做部分执行 |

最长匹配顺序（**必须先长后短**，否则 `&>` 会被拆成 `&` + `>`）：

```
&&   ||   2>>   2>   >>   &>   >   <   |   ;
```

对应 Token 类型：`and` `or` `redir-err-append` `redir-err` `redir-append` `redir-both`
`redir-out` `redir-in` `pipe` `semi`，另有 `word` 与 `eof`。

---

## 2. 变量（S-20x）

| 条款 | 构造 | 语义 |
|---|---|---|
| S-201 | `$name` | 读当前 REPL 会话中的 Raku 变量 |
| S-202 | `$ENV{KEY}` | 读环境变量，与 `%*ENV` 打通；键名在 Windows 上大小写不敏感 |
| S-203 | 未定义变量·双引号内 | 展开为空串（`tolerant`） |
| S-204 | 未定义变量·裸词位置 | 报错，**退出码 2**，不做 bash 式静默为空 |
| S-205 | 变量空间 | **不存在**独立的 shell 变量空间；没有 `FOO=bar cmd` 前缀赋值，设环境变量请用内建 `export` |
| S-206 | `$?` | 上一条命令的退出码（Int）。会话首条命令前为 `0`；`&&`/`\|\|`/`;` 之间逐条更新 |
| S-207 | `$$` | 当前 shell 进程 pid（宿主进程本身，不随命令变化） |
| S-208 | `$0` | shell 名，固定 `rakuish` |

| S-210 | `$name` 回退环境变量 | 会话变量命中优先；未命中再查环境变量（`export A=1` 之后 `$A` 可读）。两处都没有才算未定义 |
| S-209 | `~` | 裸词行首的 `~` / `~/x` 展开成 home；引号内不展开；`~user` 不支持（原样保留） |

`$?`/`$$`/`$0` 在**引号内也可插值**；`$1`..`$9` 不是位置参数（命令模式没有位置参数概念），
按字面量处理。三者都不占用 `$name` 命名空间，`export ?=1` 之类的写法不会与它们冲突。

---

## 3. Glob（S-30x）

| 条款 | 规则 |
|---|---|
| S-301 | **默认不自动展开**（`%config<auto-glob> = False`）。`! echo *.md` 原样传 `*.md` |
| S-302 | 显式展开用 Raku 的 `glob()`，或对象管道：`! ls \| where name =~ '.md'`（`ls` 默认就产对象，无需 `--obj` 开关；`where` 只认 `<字段> <运算符> <值>`，**不认闭包 `{ ... }`**，写错直接退出码 2） |
| S-303 | 开启方式：`%config<auto-glob> = True`，或运行时 `RAKUISH_AUTO_GLOB=1/true/yes/on` |
| S-304 | 开启后**只对裸词**生效：整段字面量、无插值、不处于引号上下文 |
| S-305 | 通配符只认 `*` 与 `?`；`[` 不参与 glob（它是内建 `test` 的别名） |
| S-306 | 无匹配时**保留字面量**（等价 nullglob 关闭），绝不静默丢参数 |
| S-307 | 展开只列举**目录首层文件**，不返回目录、不递归（`**` 另议）；结果按名字排序 |

理由：自动 glob 与"参数里真的想传 `*` 字面"冲突，且 Windows 大小写规则与 POSIX 不同，
这是所有 shell 最深的坑之一。

---

## 4. 管道（S-40x）

判定由执行引擎负责，用户不写模式开关：

| 条款 | 左端产出 | 右端类型 | 行为 |
|---|---|---|---|
| S-401 | 字节流 | 外部程序 | 匿名管道直连（Win32 后端降级为临时文件中转） |
| S-402 | Raku 对象 | 内建命令 | 进程内传递（全内存，不落盘） |
| S-403 | Raku 对象 | 外部程序 | 序列化（`Str` 化，一行一条）后进管道 |
| S-404 | 字节流 | 内建命令 | 内建按行流式消费 |
| S-405 | 空管道 | — | 语法错误，退出码 2（`! ls \| \| cat`） |

---

## 5. 重定向（S-50x）

| 条款 | 语法 | 含义 |
|---|---|---|
| S-501 | `> f` | stdout 覆盖写 |
| S-502 | `>> f` | stdout 追加 |
| S-503 | `< f` | stdin 从文件读 |
| S-504 | `2> f` | stderr 覆盖写 |
| S-505 | `2>> f` | stderr 追加 |
| S-506 | `&> f` | stdout + stderr **共用同一文件** |
| S-507 | 目标为变量 | 合法：`> $ENV{OUT}`；未定义或空串 ⇒ 退出码 2 |
| S-508 | 缺失目标 | `> ` 后无词 ⇒ 语法错误，退出码 2 |

**不支持**：`2>&1`、`>&2`、`<<<` here-string、`<<` heredoc（S-509，明确不做）。

---

## 6. 控制流（S-60x）

| 条款 | 语法 | 语义 |
|---|---|---|
| S-601 | `a && b` | a 退出码 0 才执行 b |
| S-602 | `a \|\| b` | a 退出码非 0 才执行 b |
| S-603 | `;` | 顺序分隔，无论成败都继续 |
| S-604 | 求值顺序 | 严格从左到右，短路语义与 Raku 的 `&&`/`||` 一致 |

---

## 7. 退出码（S-70x）

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 1 | 命令执行失败（外部程序非 0 退出码、内建判定为假） |
| 2 | 语法错误 / 不支持构造 / 未定义变量（裸词位置） |
| 126 | 找到但不可执行 |
| 127 | 命令未找到（对齐 POSIX 惯例，成本最低的通用约定） |
| N | 外部程序的真实退出码原样透传（`norm-code` 负责把 Windows 的 32 位码归一） |

---

## 8. 报错格式（S-80x）

所有语法错误统一一行前缀 + 一行源码 + 一行插入符定位：

```
rakuish: syntax error at line 1, col 12: unterminated double quote
  ! echo "hello
           ^
rakuish: unsupported construct at line 1, col 6: subshell '( )' is not supported
  ! (cd /tmp && ls)
        ^
```

- S-801：`syntax error` 用 `X::Rakuish::Syntax`，退出码 2
- S-802：`unsupported construct` 用 `X::Rakuish::Unsupported`，退出码 2
- S-803：插入符位置必须指向出错字符，不是行首
- S-804：**禁止 fallback 到系统 sh**，禁止"尽力解析"

---

## 9. 明确不支持的构造（S-90x，遇到必须报错退出码 2）

`( )` 子 shell、`{ ... }` 复合命令、`$( )` 命令替换、`$(( ))` 算术、
`${var:-default}` 参数扩展、`[[ ]]`、bash 数组、进程替换、here-doc / here-string、
`!` 取反（`!` 已被命令前缀占用）、后台 `&`、`&` 未转义字面。

> v0.1 的最大教训：解析器"尽力而为" + fallback 到 `sh`，导致行为不可预测。

---

## 10. 内建命令（S-10xx）

统一签名：`call(Hash $ctx, @args --> List)` 返回 `(out-value, ExitStatus)`。
打印由宿主层负责——内建只产出值，保证"脚本不自动打印、REPL 打印"两套行为一致。

| 命令 | 输入 | 输出 | 说明 |
|---|---|---|---|
| `cd` | Path | Nil + status | 只调 `plat.set-cwd`，不做路径解析（归一化在 Platform） |
| `pwd` | — | Path | `plat.get-cwd` |
| `export K=V` / `export -u K` | — | Nil | 只调 `plat.set-env` / `plat.unset-env` |
| `env` | — | Map | `plat.env` |
| `echo` | varargs | Str | 对象输入时逐条 `Str` |
| `test` / `[` | 表达式 | Bool + status | `[` 与 `test` 语义完全相同，尾部 `]` 被吃掉 |
| `read` | — | Str | 先取 `$ctx<input>`，否则 `plat.read-line` |
| `which` | name | Path? | `plat.lookup-executable` |
| `ls` | Path? | List[Path] / Str | 选项只有 `-l` / `--text` / `--`（**不外挂别人的 flag**）。默认返回 Path 对象列表，**列全部条目含隐藏项**——隐藏是「名字以 `.` 开头」这一约定，取舍交给管道：`ls \| where name !^= '.'`。REPL 显示 basename，要全路径用 `.Str`。`-l` 长格式（大小给精确字节）、`--text` 纯名字文本。其余选项 ⇒ stderr `unsupported option` + 退出码 2（**flag 一律不当路径、也不静默忽略**） |
| `mkdir` `rm` `mv` `cp` | ... | status | 全部走 Platform 文件接口（`rm -r` 递归经 `plat.list-dir`） |
| `alias` | name=cmd | — | 存会话配置，不持久化 |
| `source` | Path | — | 解析 + 执行脚本（同 Engine，不新建进程） |
| `exit` | Int? | — | 抛 `X::Rakuish::Control::Exit`，由宿主捕获 |
| `where` `select` `sort` | 表达式 / 字段 / key? | List | 对象管道内建，全内存。`where` 的谓词形式固定为 `<字段> <运算符> <值>`（字段可带前导 `.`）：数值 `>` `<` `>=` `<=` `==` `!=`；文本 `=` `!=` `=~` `!~`（包含/不包含）`^=` `!^=`（开头/不以开头）`$=` `!$=`（结尾/不以结尾），**全部按字面量比较，不是正则**。裸字段 = 真值过滤。Raku 的闭包 `{ ... }` 与 `~~` **不支持**，直接 stderr + 退出码 2（不静默放行） |

`test` 的判定项：

| 项 | 语义 |
|---|---|
| `-e` / `-f` / `-d` | 存在 / 是文件 / 是目录 |
| `-s` / `-z` / `-n` | 非空文件 / 空或不存在 / 存在且非空 |
| `-r` / `-w` | 可读 / 可写 |
| `-x` | **可执行**（POSIX：权限位；Win32：扩展名 ∈ PATHEXT） |
| `-L` / `-h` | 符号链接（取不到即 False） |
| `-u <id> <path>` / `-g <id> <path>` | 所有者比较；`uid`/`gid` 未定义 ⇒ **False，不崩** |
| `A = B` / `A != B` | 字符串比较 |

`Nil` 字段统一规则（S-1001）：`Stat` 里任何可能为 `Nil` 的字段（`uid` `gid` `mtime` `atime`），
内建必须判空后按 `False` 处理，**禁止在业务代码里写 `$*DISTRO.is-win` 分支**。

内建边界（S-1002）：内建**不得**直接读 `%*ENV` / `chdir` / `spawn` / `$*IN.get` / `$dir.IO.dir`，
一律经 `$ctx<plat>`；**可以**用 Raku 数据结构做纯计算，可以抛 `X::Rakuish::Control::*`。

---

## 11. Platform 契约（S-11xx）

Platform 是唯一的系统出口。Posix 与 Win32 两个后端实现同一组方法；上层禁止出现平台分支。

| 组 | 方法 |
|---|---|
| 进程 | `spawn(Path $exe, @args, Path $cwd, %env, $in, $out, $err)`、`wait`、`norm-code`、`pid-of`、`terminate-pid`、`create-job`、`add-to-job`、`interrupt-job`、`release-job`、`supports-native-pipe` |
| 路径 | `path-sep`、`list-sep`、`split-path`、`join-path`、`basename`、`dirname`、`is-absolute`、`absolute`、`normalize`、`expand-tilde`、`walk`、`lookup-executable` |
| 文件 | `read-file`、`write-file`、`append-file`、`exists`、`is-dir`、`stat`、`list-dir`、`is-executable`、`mkdir`、`remove-file`、`remove-dir`、`rename`、`copy`、`chmod` |
| 环境 | `env`、`get-env`、`set-env`、`unset-env`、`env-path`、`get-cwd`、`set-cwd`、`home-dir`、`temp-dir` |
| 终端 | `isatty-out`、`term-width`、`term-size`、`enable-vt`、`read-line` |
| 其它 | `hostname`、`user`、`os-name`、`is-windows`、`is-case-insensitive`、`exec-extensions` |

三条提前定死的策略：

- **S-1101（盘符 CWD）**：Windows 上 `cd C:` 等价 `cd C:\`；**不维护** per-drive CWD 缓存。
  该策略只存在于 `Platform::Win32.set-cwd` 内部，`cd` 内建完全不知情。
- **S-1102（中断语义）**：对外只暴露 `interrupt-job(JobGroupHandle)`，不暴露信号编号；
  `ExitStatus.interrupted` 为 True 即"因中断而终止"，不论底层是 SIGINT 还是 TerminateJobObject。
  实现路径固定为 `interrupt-job → pid-of → terminate-pid`（POSIX 后端 `kill -TERM`，Win32 后端
  `taskkill /T /F`）——MoarVM 的 `Proc` **没有** `kill` 方法，任何直接用 `$proc.kill` 的写法都是死的。
  中断后 `wait` 返回的 `exit-code` 按 shell 惯例归一为 `130`（128+SIGINT），上层读 `interrupted` 即可。
- **S-1103（命令行转义）**：POSIX 传 argv 数组；Windows 传整条命令行字符串。
  转义**只能**发生在 `Platform::Win32.spawn` 内部，上层永远只传 `@args`。
- **S-1105（文本解码与默认宽度）**：`read-file` 一律按 UTF-8 解码，遇非法字节**不得抛异常**，
  替换为 U+FFFD（必要时回落 gb18030 / latin-1）——外部命令输出常见 GBK 字节流；
  `term-width` 的兜底值必须**等于** `default-term-width`，同一平台不允许存在两个"默认宽度"。

**与设计稿的字面差异（已定案）**：`spawn` 采用 `(exe, args, cwd, env, in, out, err)` 七参形态，
而非设计稿的 `%io` 哈希——Raku 里显式 `IoSpec` 三参已覆盖 `inherit/pipe/from-pipe/read/write/append/closed`
全部语义，且类型更强。`pipe()` 与 `try-wait()` **不实现**：Raku 核心没有"创建匿名管道句柄"
与"非阻塞轮询子进程"的原语，硬造只会得到假接口；管道直连由 Executor 的临时文件中转等价实现，
中断走 `interrupt-job`。

---

## 12. 宿主层与打印（S-12xx）

| 条款 | 场景 | 行为 |
|---|---|---|
| S-1201 | 分发规则 | **只有两个分支**：行首 `!` → 命令模式；其余 → Raku EVAL。唯一例外是 `!` 后紧跟 `=` 或 `~`（`!=` `!==` `!~~`）按 Raku 处理。不做"猜这行是不是 shell"的启发式 |
| S-1202 | REPL + 裸 Raku 表达式 | 打印 `Out[n]` + 结果值 |
| S-1203 | REPL + `!` 命令 | 外部程序直通 fd（保留流式与颜色）；内建打印 gist |
| S-1204 | REPL + `!` 命令 + `--quiet` | 不打印 |
| S-1205 | 脚本模式 | **一律不自动打印**，除非显式 `say` |
| S-1206 | 捕获 vs 流式 | 互斥。进入 `$x = ! ls` 捕获模式后不可能保留流式，不做自动判断 |

---

## 13. 会话状态（S-13xx）

| 状态 | 归属 |
|---|---|
| 当前工作目录 | Platform（宿主进程本身），只有一份 |
| 环境变量 | Platform（宿主进程本身），`%*ENV` 自动同步 |
| Raku 变量 | REPL 的 EVAL 上下文，天然跨 cell 持久 |
| 别名 | REPL 内存 Hash，v0.2 不持久化 |
| 历史 | `~/.rakuish/history`，一行一条（多行用 `\` 展平） |

S-1301：v0.2 **不需要**"子进程执行完同步 env diff 回宿主"的机制——内建在宿主进程内执行，
外部程序作为子进程天然继承环境。

---

## 14. 测试真值（S-14xx）

| 层 | 目录 | 要求 |
|---|---|---|
| L1 解析器 | `t/parser/` | 纯字符串进 AST 出，不碰文件系统；覆盖每种 Token 边界（`&>` vs `&&`、`2>` vs `2>>`、引号嵌套、续行） |
| L2 引擎 + 内建 | `t/engine/` | 用 `MockPlatform`（内存文件树 + 伪 spawn）断言 `@args` 与 `IoSpec` 翻译 |
| L3 平台后端 | `t/platform/` | 同一套 `.t` 在 Windows / POSIX 各跑一遍，差异用例用 `skip-on-win` / `skip-on-posix` |
| L4 E2E | `t/e2e/` | 真实起进程，只测"能跑通" |

S-1401：**不做**与 bash 对拍；**不做**为兼容 POSIX 构造的边界用例（空参数、`""` 消失、`IFS`）。
