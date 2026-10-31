# Rakuish 项目交接文档

> 面向接手的新开发者 / 新 AI Agent。
> **2026-10-30 重写**：上一版的选型阻塞项已定案，三个缺陷已修，本文按当前实测状态重写。
> **2026-10-31 更新**：V 版 shell 层已移植进 Raku 实现（原生管道 / 重定向），
> 途中踩到 5 个「Raku 语义级」的坑，记在 §4.5 / §4.6 —— **接手的先读那两节**。
> **2026-11-01 更新**：原生层再进一步 —— ① `&&`/`||` 顺序语义原生实现；
> ② **会话变量**（`export`/`unset`/`FOO=bar`）跨格存活（新增 `Rakuish::Shell::Session`）。
> 途中发现一个**跨后端语义分叉**（`%*ENV` 与进程真实环境的关系两后端不同），
> 记在 §4.7 —— **这条直接影响你写的任何 native 代码**。
> **2026-11-02 更新**：原生层第三步 —— ③ **命令替换** `$(...)` 与反引号原生支持；
> ④ **展开顺序**改成 bash 语义（展开 → 分词 → glob）。
> 这一轮把 Expand 层**重写**成「片段模型」，途中又踩到 6 个 Raku 语义坑，
> 记在 §4.8 —— **写任何容器/形参代码前先看那节**。
> **2026-11-03 更新**：原生层第四步 —— ⑤ **heredoc**（`<<EOF` / `<<'EOF'` / `<<-EOF`）
> 原生支持（**含交互层替用户读正文行**）；⑥ **`~user` 家目录展开**。详见 §5.5。
> **2026-11-04 更新**：原生层第五步 —— ⑦ **特殊参数 `$?` / `$$`**；
> ⑧ **brace 展开 `{a,b}`**（含区间 / 补零 / 步长 / 笛卡尔积）。
> 顺带修掉两个真 bug：`${VAR}` 被误判成「花括号」而整行交 sh；
> fd 前缀 `2>` 没做「紧邻」判断（`echo 2 > f` 里的 2 被当成 fd）。
> 这一轮又踩到一个 Raku 语义坑（`@a = $list` **不摊平**），记在 §4.8 坑 26。详见 §5.6。

---

## 0. 三十秒速览

**Rakuish** = 双语言交互式 REPL。在同一个提示符下混合执行 shell 命令与 Raku 语句。

**主线只有一条：Raku 实现**（`lib/` + `bin/rakuish`）。

| 实现 | 位置 | 状态 |
|---|---|---|
| **Raku 版（主线）** | `lib/` + `bin/rakuish` | ✅ 功能完整，可日常使用。39 个 `.t` / 1366 条断言，**两后端全绿** |
| V 版（已弃用） | `v/` | ⛔ **停止维护**，仅作 shell 层移植素材。编译干净、selftest 24/24、pty 5/5 |

**上一版的阻塞问题（选 V 还是 Raku）已定案**：**用 Raku**。依据见 §5。

**2026-10-31 追加**：§5.2 说的「把 V 的 shell 层移植进 Raku 实现」**已完成** ——
新增 `Rakuish::Shell::{Lexer,Parser,Expand,Exec}` 四个模块，
`!cmd` 与反引号捕获不再整段丢给 `sh -c`，而是**自己解析 + 自己执行**
（`posix_spawn` + `pipe(2)` + `dup2`）。详见 §5.2。

**2026-11-01 追加**：原生层又推进了两步 —— `&&`/`||` 顺序语义原生实现，
以及**会话变量**跨格存活（`Rakuish::Shell::Session`）。
详见 §5.3。

**2026-11-02 追加**：原生层第三步 —— **命令替换**（`$(...)` 与反引号）原生支持，
并把展开顺序改成 bash 语义（**展开 → 分词 → glob**，而不是「按原始词判断要不要 glob」）。
Expand 层为此**重写**成「片段模型」（每个片段记住自己来自哪种上下文）。
详见 §5.4。

**2026-11-03 追加**：原生层第四步 —— **heredoc**（`<<EOF` / `<<'EOF'` / `<<-EOF`）
与 **`~user` 家目录展开**。heredoc 特殊在它**跨两层**：执行层收正文，
交互层（REPL）替用户把正文行读出来。详见 §5.5。

**2026-11-04 追加**：原生层第五步 —— **特殊参数 `$?` / `$$`** 与
**brace 展开 `{a,b}`**（区间 / 补零 / 步长 / 笛卡尔积都实现了）。
`$?` 的关键是「**每条 pipeline** 执行完就更新会话里的退出码」，
这样 `false && echo $?`（短路，echo 不执行）与 `false; echo $?` 才对得上 bash。
brace 展开住在**词法层**（切词之后、变量展开之前 —— 这正是 bash 的顺序）。
详见 §5.6。

---

## 1. 仓库与环境

### 1.1 仓库

```
位置：WSL  ~/Rakuish          （= /home/zby/Rakuish）
分支：main
远端：https://gitee.com/skyter10086/rakuish.git   （2026-10-30 加；此前 52 次提交只在本机）
```

### 1.2 工具链（路径务必照抄，都不在 PATH 里）

| 工具 | 路径 | 版本 |
|---|---|---|
| rakupp（Raku++） | `/home/zby/.rakupp/bin/rakupp` | **5.5.0**（2026-10-22；旧版 5.3.0） |
| MoarVM raku | `/home/zby/.rakubrew/versions/moar-2026.09/install/bin/raku` | 2026.09 |
| V | `/home/zby/v/v` | 0.5.2 `cdfaf29`（旧版 `8471a2a`） |

**⚠️ `v` 命令不在 PATH 里**，直接写 `v` 会报 `command not found`。

### 1.3 一次跑通自检

```bash
# Raku 版（主线）：38 个 .t × 2 后端
cd ~/Rakuish && bash tools/run-all.sh

# V 版（已弃用，但应保持能编译能跑）
cd ~/Rakuish/v && /home/zby/v/v -o rakuish . && ./rakuish --selftest && ./rakuish --ptytest
```

预期：Raku 版「问题总数」= 0；V 版 `24 通过 / 0 失败`、`5 通过 / 0 失败`。

**跑 `tools/run-all.sh` 而不是单跑 `.t`**：它同时报退出码和 `not ok` 计数 ——
测试崩在中途时 `not ok` 计数是 0 但退出码非 0，只看计数会把"测试崩了"当"全绿"。

---

## 2. Raku 实现（主线）架构

### 2.1 模块划分

```
bin/rakuish                 入口
lib/Rakuish/
  Loop.rakumod              REPL 主循环（2199 行）
  Eval.rakumod              Raku 求值 + 报错美化（580 行）
  Slow.rakumod              shell 慢路径（外部命令）（310 行）
  Platform.rakumod          平台分支（NativeCall chdir）（203 行）
  Incomplete.rakumod        未闭合引号/块的续行检测（214 行）
  Shell/
    Lexer.rakumod           原生 shell 层 · 词法（引号边界）
    Parser.rakumod          原生 shell 层 · 语法（管道/命令/重定向/&&/||）
    Expand.rakumod          原生 shell 层 · 展开（变量/引号/glob）
    Exec.rakumod            原生 shell 层 · 执行（posix_spawn/pipe/dup2）
    Session.rakumod         原生 shell 层 · 会话状态（跨格存活的变量表）
docs/DESIGN.md              设计白皮书（实现依据）
docs/ARCHITECTURE.md        架构说明
```

### 2.2 输入分类（kind-of）—— 理解本项目的关键

同一个提示符下，`%` 前缀决定输入去哪：

| 输入 | 去向 |
|---|---|
| `%help` `%time` `%load` `%run` `%quit` `%exit` `%repl` `%cd` `%hist` | magic 命令（**9 个**，其余当 Raku） |
| `!cmd` | shell 直通，流式输出到终端 |
| `` `cmd` `` | **shellq**：执行后捕获 stdout 存进 `%STORE<_>`，显示于 `Out[n]` |
| `eval "..."` / `raku { }` | 逃逸层 → Raku |
| 其它裸词 | 判别式：像 Raku 就走 Raku，否则走 shell |

### 2.3 my 跨行持久

用 `LexState` 累积源码整份重新 `EVAL`（不是 NQP ctx——两后端 API 不一致）。
历史 stdout 靠 `CapturingOut` sink 算 delta 去重。
**sink 的 print/say/put 必须返回 `True`**，否则 MoarVM 会崩。

### 2.4 双后端差异（必须两个都测）

| 后端 | 路径 | 备注 |
|---|---|---|
| MoarVM | `/home/zby/.rakubrew/.../raku` | |
| rakupp | `/home/zby/.rakupp/bin/rakupp` | 没有 `use Env` |

两者异常类型名与措辞不同，但**消息关键词一致** —— 所以 `classify-error`
按关键词分类，不按异常类型名。

---

## 3. V 实现（已弃用）的现状

见 [`v/README.md`](v/README.md) —— 那里有完整的文件清单、移植价值评级、
以及 **V 0.5 的 14 条坑**（移植时务必避开）。

一句话：`v/` 里只有 **shell 层（lexer / parser / expand，537 行纯逻辑）**值得移植；
pty 引擎那一路（`raku_engine.v`）在 Raku 里**整套不需要**。

当前可跑状态（2026-10-30 修完三个缺陷后）：

```
cd v && /home/zby/v/v -o rakuish .   # 编译干净
./rakuish --selftest                 # 24 通过 / 0 失败
./rakuish --ptytest                  # 5 通过 / 0 失败
./rakuish --demo                     # 端到端演示
```

---

## 4. 已踩过的坑（跨项目通用，务必读）

### 4.1 ⭐ Raku 跨后端语义差异（最贵的一类，2026-10-30 新增）

**两个 Raku 实现在正则上的语义并不一致**，而且差异**不报错、静默给出不同结果**。
2026-10-30 的 `%load -s` 失效就是三条差异叠加的结果：

| # | 差异 | MoarVM | rakupp | 后果 |
|---|---|---|---|---|
| A | **多行正则字面量**里的换行 | 当无意义空白**忽略** | 当**显著**字符 | 模式在 MoarVM 上能匹配、在 rakupp 上永远匹配不上 |
| B | `<[ ... ]>` 字符类（**空格分隔** item）在「正则存进变量」路径 | 正常 | **被拆坏** | 同上 |
| C | `$var<[...]>`（插值变量紧跟 `<`） | 警告 "Apparent subscript will be treated as regex" 后**当正则** | 解析成**下标** | 同上 |

**写跨后端正则的三条硬规矩**（已写进 `Loop.rakumod` 的注释里）：

1. **正则写成一行**（不要跨行）。
2. **别用 `<[ ... ]>` 字符类**；改用**带引号的括号式交替**
   `(\s | ' ' | '(' | ':' | '{' | '[' | '.' | ',' | ';' )` ——
   两个后端上匹配集合**逐字符一致**。
3. **`$name` 与后面的分隔符组之间留空格**（`$name (` 而不是 `$name(`）。

另外一条独立的坑：

> **插值进正则的字符串是原子的**。`my $alt = 'sub|my'; /[$alt]/` **不做交替** ——
> 它匹配字面量 `"sub|my"` 这个字符串。两个后端都如此，但很容易误判成「后端有 bug」。
> 要交替就把分支**写死在正则源码里**，别拼字符串。

**验收判据**：`t/11-load.t` 在**两个后端**上必须全绿。只测一个等于没测。

### 4.2 Raku 语法坑

14. **`{'a': 1}` 不是合法 Raku**！冒号对只接受**标识符**键（`a: 1`）；
    字符串键必须用胖箭头：`{'a' => 1}`。两个后端都会报
    "Confused" / "Malformed radix number"（措辞不同，行为一致）。
15. **`%h{...}` 在语句位置是变量赋值不是字面量** —— 要当值用得写
    `%( ... )` 或先 `my %x = {...}`。
16. **`$*ENV<KEY> = 'value'` 的 KEY 不能加单引号**。`%*ENV<'KEY'>`
    **静默失效**，不报错。
17. **`use Env` 在两个引擎上都不可用**（标准库没装齐，见 §6）。
    环境变量镜像只能靠 `os.setenv` + 求值前前缀注入。
18. `$*CWD = $path` 在 rakupp 上**只改 Raku 变量、不 chdir 进程**；
    MoarVM 上则会顺带 chdir。真正切换要 `NativeCall` 的 `chdir`。
19. **NativeCall 写法**：`is native(:symbol<chdir>)` 会把 symbol 误当库名，
    必须写两个独立 trait `is native is symbol<chdir>`。

### 4.3 V 0.5 的坑

完整 14 条见 [`v/README.md`](v/README.md)。最容易再踩的三条：

20. **形参别写 `mut x &T`**（可变引用形参）—— 新版 V 直接拒：
    `parameter 'x' is 'mut x &T' ... pass 'mut' of a '&T' variable`。
    改成 `x &T` 再在体内 `mut xx := unsafe { x }`（与 `eval_line` 一致）。
21. **文件名不能以 `_test.v` 结尾** —— V 把它当**独立测试文件**编译，
    不进工程模块图，`import` 会报
    `cannot import module "..." (not found)`。用 `*_selftest.v`。
22. **`dup2` 参数顺序**：`dup2(oldfd, newfd)` 里 **oldfd 是源**。
    `2>&1` = `dup2(1, 2)`。写反的症状极具误导性 —— dup2 返回成功、
    `2> file` 正常落盘、只有 `2>&1` 静默失效。

### 4.4 WSL 环境坑

23. **`//wsl$/` UNC 路径下 Edit/Write 工具会失败** → 走
    「Windows 临时区写文件 → `cp` 进 /tmp → `wsl -d Ubuntu -- python3`」。
    改 Raku/V 源文件用 `python3` 读改写或 `wsl -d Ubuntu <<'WSLEOF'` heredoc。
24. **Windows Git Bash 会提前展开 `$var` / `\n`**。在
    `wsl -d Ubuntu -- bash -c '...'` 里写含 `$` 的 Raku 片段，
    必须改用「写成 `.sh` 文件再 `bash 文件`」或 heredoc。
25. **rakupp 字符串内用 `q[...]`**，避免 `$` 在 shell heredoc 被插值。
26. 改了 `lib/` 不生效时，删 `~/Rakuish/lib/.precomp` 与 `~/.raku/precomp`。

### 4.5 ⭐⭐ MoarVM：**不要用 fork + 在子进程里 exec**（2026-10-31，最贵的一条）

**症状**：管道执行**随机卡死**（实测约 1/20 概率）。父进程停在 `waitpid`，
子进程停在 `futex_wait`（`/proc/<pid>/wchan` 可见）。同样的代码有时跑通、
有时卡死 —— 看起来像「管道没接好」，极易误判成 fd 布局问题。

**根因**：MoarVM 是**多线程**运行时（GC 线程、异步调度器线程…）。
`fork()` 只复制调用线程 —— 其它线程在 fork 那一刻正持有的锁，
在子进程里**永远解不开**。子进程里只要触发一次 GC 或调度器，就永久卡死。

**实测结论**（越往下越安全）：

| 子进程里做什么 | 结果 |
|---|---|
| 调 Raku 的 `run()`（要分配、要等子进程） | ❌ 约 1/20 概率卡死 |
| 调 `try` / `catch`（异常状态不一致） | ❌ 同上 |
| 只调 libc 原生函数（`dup2` / `execvp`） | ⚠️ **仍不安全**：NativeCall 的调度器自己会分配内存，分配可能触发 GC → 一样卡死（实测 480 次里卡死 1 次，约 0.2%） |
| **完全不用 fork**（让 libc 自己创建进程） | ✅ 一直正常 |

**因此 `Rakuish::Shell::Exec` 的最终方案是 `posix_spawn(3)`**：

- 进程创建由 **libc** 负责（内部 `clone(CLONE_VM|CLONE_VFORK)`），
  **我们的运行时完全不参与** ⇒ 没有锁继承问题 ✅
- 管道/重定向靠 **`posix_spawn_file_actions_adddup2`** 描述 ——
  **不需要子进程**去执行 dup2 ✅（也就没有「子进程里跑 Raku 代码」的风险）
- argv 数组用 `strdup` + `CArray[Pointer]` 造，NULL 终止符用
  `getenv` 取一个**必然不存在**的变量名（返回 NULL 指针）
- **所有管道 fd 必须打 `FD_CLOEXEC`**：posix_spawn 的子进程会继承父进程
  所有没有 CLOEXEC 的 fd —— 管道两端若不继承，读端就永远等不到 EOF。
  （dup2 出来的 fd 0/1/2 会自动清掉标记 ✅，POSIX 规定。）

两个后端实测 `posix_spawnp` + file actions 都能正确跑管道 ✅。
压力测试：**2400 次原生执行，零失败，12 秒**（MoarVM 与 rakupp 同）。

V 版是「fork + 子进程里 dup2 + execvp」—— V 的运行时是单线程的，
所以它没这个问题；Raku 这边必须换成 posix_spawn。

**踩过的副产物**（写 native 胶水时会遇到）：

- `NativeCall::Allocator` 与 `NativeCall.cast` **两个后端都不可用**
  → argv 数组只能靠 libc `strdup` + `CArray[Pointer]` 造。
- **`CArray` 没有 `.push`**（两后端都报
  `Cannot resolve caller push(CArray[Pointer])`）—— 只能用下标赋值
  （赋值会自动扩容）。
- **`CArray[int32].new(2)` 只建 1 个槽位**（实测 `.elems = 1`），
  native 写不进第二个元素（`pipe()` 的 fds 会变成 `[3,0]`）。
- `posix_spawn_file_actions_t` 是**不透明结构体**，大小随平台变 ——
  这里直接 `malloc(512)`（实测两个后端都够用）。

### 4.6 ⭐ Raku 的几个「后期绑定」陷阱（2026-10-31，两个后端行为一致）

这三个坑**症状都是「数据莫名其妙全变成最后一份」**，极难定位：

| # | 陷阱 | 实测 | 正确写法 |
|---|---|---|---|
| A | **命名实参里的数组是后期绑定的**：`:args(@args)` 保存的是**变量**而不是当时的值 | 10 条 Command 最后都看到同一份（最后一份）参数 | 先拷贝：`my @snap = @args;` 再 `:args(@snap)` |
| B | **`for $list -> $x` 只迭代一次**（拿到 List 本身） | `for @($list) -> $x` 迭代 3 次 | 一律写 `for @($list) -> $x` |
| C | **`my @x = <表达式>` 会把数组包成单个元素** | `my @d = %h<k>` → `@d.elems = 1` 且 `[0]` 是 Array | 用 `@(...)` 或 `.List` 强制摊平 |

补充两条同源的语义（不是 bug，但会咬人）：

- **Raku 的 `&` `|` `^` 是 Junction 运算符，不是位运算**。位运算要用
  `+&` `+|` `+^`。写成 `&` 会得到一个 Junction，赋给 Int 属性时直接报
  `expected Int but got Junction`。
- **`CArray[int32].new(2)` 只建 1 个槽位**（实测 `.elems = 1`），
  native 写不进第二个元素（`pipe()` 的 fds 会变成 `[3,0]`）。
  要先 `CArray[int32].new` 再**赋值**下标（赋值自动扩容）。
- **`IO::Path` 没有 `.name` 方法**（两后端都没有）—— basename 用字符串切。

---

## 4.7 ⭐⭐ `%*ENV` 与「进程真实环境」的关系，两后端**不一样**（2026-11-01）

**这是本项目目前发现的最隐蔽的一条跨后端分叉** —— 不报错，
但**同一段代码在两个后端上行为不同**。

| 操作 | MoarVM | rakupp |
|---|---|---|
| `%*ENV<X> = 'v'` → `%*ENV<X>` 读回 | ✅ | ✅ |
| `%*ENV<X> = 'v'` → **子进程**（`run`）能看到 | ✅ | ✅ |
| `%*ENV<X> = 'v'` → **子进程**（`posix_spawnp`，envp=NULL）能看到 | ❌ | ❌ |
| libc `setenv` → `%*ENV` 读得到 | ❌ | ❌ |
| libc `setenv` → 子进程能看到 | ✅ | ✅ |
| `run(:env(%hash))` | ✅（**替换**整个环境） | ✅ |

**症状**：用 `posix_spawnp` 传 `envp = NULL`（= 继承父进程环境）时，
REPL 里新写的 `%*ENV` 变量**进不到子进程** —— 而走 `run` 的路径能进。
于是「同一行命令，捕获模式看不到变量、直通模式看得到」这种
**只在某些路径上出现**的诡异差异。

**本项目的做法**（`Exec.rakumod` 的 `make-envp`）：
**永远显式构造 envp**，内容 = `%*ENV` 全量 + 会话变量覆盖，
再传给 `posix_spawnp`。这样：

- 两个后端行为**一致**（不依赖 `%*ENV` 与真实环境的对应关系）；
- 会话变量**确定**能进到子进程；
- `run()` 那条路径靠 `%*ENV` 镜像（`set-var` 同时写 `%*ENV`）。

**教训**：`%*ENV` 在两个实现上**不是**「进程环境的同义词」。
凡是「我要把变量传给子进程」的场景，**别靠继承环境，显式传 envp**。

---

## 4.8 ⭐⭐ 2026-11-02 重写 Expand 层时踩到的 6 个 Raku 语义坑

这一轮把 Expand 层从「产出一个字符串」重写成「产出一串**片段**」。
途中踩到的坑**两个后端行为一致**（所以不会分叉，但一样会咬人）。

| # | 坑 | 实测症状 | 正确写法 |
|---|---|---|---|
| 20 | **`@a = ()` 是「清空原数组」而不是「换一个新数组」** | `push` 存进去的是**数组本身**；后面一句 `@a = ()` 把**已经存好的东西**也清空了 → 症状是「所有词都变成最后一个词的内容」 | push 之前**先拷贝**：`my @snap = @cur; @words.push: @snap;` |
| 21 | **形参在 Raku 里是**不可变**的** | `$pi++` 报 `Cannot resolve caller postfix:<++>(Int:D)`（要求可变实参） | 形参先拷到局部变量再改：`my $pi = $pi0;` |
| 22 | **`sub(...)` 少一个空格会被当成「调用名叫 sub 的东西」** | MoarVM 报 `Unable to parse expression in argument list`；rakupp 接受 | 一律写 `sub (...)`（**带空格**） |
| 23 | **返回类型 `--> T` 必须写在签名括号**里面** | 写成 `(...) --> T` 会报 **`Missing block`**（错误信息完全指不到地方，极难查） | `sub f($a, $b --> T) { ... }` |
| 24 | **`List @x` 形参 = `Positional[List]`**，传 Array 进不去 | `expected Positional[List] but got Array`（两后端都报） | 形参写 `@x`（不标类型）或 `$x`（标 `List`，走强转） |
| 25 | **`index` / `rindex` 找不到时返回 `Nil`（不是 -1）** | `Nil >= 0` → `Use of uninitialized value $idx of type Any in numeric context` | 一律 `// -1` 兜住 |
| 26 | **`@a = $someList` 不摊平**（2026-11-04 实测，**两后端一致**） | 数组里只有**一个**元素（那个 List 本身）；而 `@a = f()`（**调用**结果）**会**摊平 | 要摊平就**直接赋值调用结果**；中间存进变量再赋值就变成「一个元素」（症状：区间 `{1..3}` 展开成 `x1 2 3y` 这种把整个列表拼进一个词的样子） |

另有一条**不是坑但同样会咬人**：

- **Raku 的双引号串会插值 `$(...)`** —— 在 Raku 源码里写 shell 的 `$(date)`
  会被当成**代码插值**去编译，报 `Stub code executed`（MoarVM）。
  测试名、提示语里要出现 `$(` 时，用 `chr(36)` 拼或改成单引号串。
- **Raku 的双引号串里 `{` 是哈希下标** —— `"{a,b}"` 会被当成 `%(a,b)` 去编译，
  报 `Calling VAR() will never work with declared signature` 之类的怪错。
  测试名 / 提示语里要出现 `{` 时，一律用**单引号**串。

---

## 5. ✅ 选型已定案：主线用 Raku（2026-10-30）

上一版把「V 版 vs Raku 版」列为阻塞项。2026-10-30 实测给出了答案：

### 5.1 决定性依据

| 维度 | Raku 路线 | V 路线 |
|---|---|---|
| 依赖漂移时的表现 | rakupp 5.3.0→5.5.0：**1 个测试回归**，根因已定位、修复已验证 | V 编译器升级：**构建直接失败**，整个 REPL 跑不起来 |
| 现有功能 | 30 个 `.t` / 785 条断言，双后端全绿 | selftest 24 项，**且丢光了 Raku 版已有的全部交互打磨** |
| 架构复杂度 | `EVAL` 在同一进程内，pty/ANSI 剥离/边界识别/ENV 桥**全都不需要** | 需要 pty 常驻 + ANSI 剥离 + 提示符边界识别 + `%*ENV` 字符串桥 |
| 移植成本 | — | shell 层 537 行纯逻辑，**值得移植** |

**V 路线最致命的一点**：重写时为了拿更好的 shell 层，把 Raku 版已有的 TAB 补全、
历史、magic 命令、`Out[n]` 值渲染、报错美化、会话回放、`~/.rakuishrc`、Ctrl-C 保活
**全部丢了**。到 2026-10-30 为止，V 版 REPL 仍只是个裸的读-求值-打印循环。

### 5.2 ✅ 移植已完成（2026-10-31）：V 的 shell 层进了 Raku 实现

**目标**：拿到原生管道 / 重定向语义，同时保住现有打磨。

**成果**：新增四个模块（`lib/Rakuish/Shell/`）：

| 模块 | 对应 V 文件 | 行数 | 职责 |
|---|---|---|---|
| `Rakuish::Shell::Lexer` | `v/shell_lexer.v` | ~330 | 逐字符状态机切词；引号边界、转义、`&>`/`>>`/`&&` 合并 |
| `Rakuish::Shell::Parser` | `v/shell_parser.v` | ~200 | Pipeline / Command / Redirect 三层结构；fd 前缀识别 |
| `Rakuish::Shell::Expand` | `v/shell_expand.v` | ~290 | 引号感知展开（一步完成「展开 + 剥引号」）、变量、glob |
| `Rakuish::Shell::Exec` | `v/rakuish.v` 的 `run_pipeline` | ~430 | `posix_spawn` + `pipe(2)` + `dup2` 执行层 |

`!cmd`、自动 shell 回退、反引号捕获三条路径**全部**改走新层（`Loop.rakumod`
里的 `run-shell` → `run-shell-line`）。`Rakuish::Slow` 保留为**回退实现**：
遇到我们不原生支持的语法（`$(...)` `{...}` 子 shell、shell 内建等）
就**把原始那一行原样交给 sh** —— 不重拼、不改语义。

**与 V 版的三处刻意差异**（都写在新模块的注释里）：

1. **进程创建改用 `posix_spawn(3)`**，而不是 V 版的「fork + 子进程里 execvp」。
   原因见 §4.5：MoarVM 多线程运行时 fork 后跑任何东西都可能随机卡死
   （V 的运行时是单线程的，所以它没这个问题）。
   管道/重定向用 `posix_spawn_file_actions_adddup2` 描述，不需要子进程。
2. **argv 数组用 libc `strdup` + `CArray[Pointer]` 造**，
   而不是像 V 那样自己拼 C 字符串数组 —— 见 §4.5 末尾。
3. **修掉 V 版的两个真 bug**：
   - V 的词法在双引号里把反斜杠丢了 → `\"` 变成裸 `"` → **提前结束引号段**
   - V 的 `run_line` 覆盖式赋值 → `a ; b` 只剩 b 的输出（本版改成累加）

**验收**：`t/31`~`t/34` 四个新套件，**V 版 `v/selftest.v` 的 24 项基线逐条搬过来**
（不适用于 Raku 的两条逃逸层用例除外），另加本实现特有的用例。
两后端全绿；全量 34 个 `.t` × 2 后端**问题总数 = 0**。

---

## 5.3 ✅ 原生层第二步（2026-11-01）：顺序语义 + 会话变量

上一节列的「下一步可以做什么」有两条路（扩语法 / 接会话状态），
这次**两条都走了** —— 因为它们共用同一套基础设施。

### 5.3.1 `&&` / `||` 顺序语义（原生）

bash 规则：`&&` 是前一条**成功**才跑后一条，`||` 是**失败**才跑；
两者**同优先级、左结合**（`a && b || c` = `(a && b) || c`）。

实现要点：

- **连接符属于它后面那条 pipeline**（`a && b` 里 `&&` 是 b 的前缀）。
  写反的症状是「`false && echo NOPE` 照样打印 NOPE」—— 实现时踩过。
- 语法层只**记录**连接符（`Pipeline.op`），**不判断**要不要跑 ——
  语法层不知道上一条的退出码。
- 执行层从左往右扫，拿上一条的实际退出码决定。
- **跳过的流水线不改退出码**（`false && echo NO` 的退出码是 1，不是 0）。

### 5.3.2 会话变量（跨格存活）

新增 `Rakuish::Shell::Session`（移植自 V 版的 `Session.vars`）：

| 形态 | 语义 |
|---|---|
| `!export FOO=bar` | 设变量，**跨格存活** |
| `!export FOO` | 导出已有变量（值从 `%*ENV` 继承的也能取到） |
| `!export` | 列出全部会话变量 |
| `!unset FOO` | 删变量 |
| `!FOO=bar` | 纯赋值（不进会话表之外的地方，但会话表里有了） |

**三边可见**（这是「字符串桥」在 Raku 版的落地）：

1. **shell 展开**：`!echo $FOO` → `bar`
2. **子进程**：`!printenv FOO` → `bar`（靠**显式 envp**，见 §4.7）
3. **Raku 侧**：`%*ENV<FOO>` → `bar`（靠镜像，`set-var` 同时写 `%*ENV`）

**同一条命令里也有效**：`!export FOO=1 && !echo $FOO` → `1`
（bash 里 `export` 在当前 shell 执行，不是子 shell）。

**但管道里不生效**：`!export FOO=1 | cat` 之后 `!echo $FOO` 是空的 ——
bash 里 export 跑在管道子进程里，不影响当前 shell。这条**对拍过真 sh**。

### 5.3.3 两遍扫描（预扫描 + 执行）

`run-shell-line` 改成两遍：

- **第一遍（预扫描）**：判断这一行能不能**整行**原生跑。
  只要有任何一条 pipeline 要交 sh，**整行**原样交 sh ——
  半原生半 sh 的混合执行语义不可预测。
  预扫描带一个**影子表** `%shadow`：它要展开参数（看命令名、看 glob），
  而展开结果取决于同一条命令里更早的 `export` 设了什么
  （`export CMD=ls && $CMD` → `$CMD` 要展开成 `ls`）。
  影子表只模拟、不碰真表（否则 export 会跑两次）。
- **第二遍（执行）**：按 pipeline 顺序逐条执行，连接符决定跑不跑。

**验收**：`t/35-shell-session.t`（22 项）+ `t/36-shell-andor.t`（14 项），
其中 `&&`/`||` 的期望值是**真 `sh -c` 实测**出来的，不是推想的。
全量 36 个 `.t` × 2 后端**问题总数 = 0**。

**下一步可以做什么**：原生层目前只覆盖「够用」的语法子集。要再往前推，
要么扩语法覆盖（`$(...)` 命令替换、heredoc、字符类 glob），
要么把 `cd` 也接进会话状态（`cd` 目前是 Loop 层的内建，改进程目录）。

---

## 5.4 ✅ 原生层第三步（2026-11-02）：命令替换 + bash 的展开顺序

### 5.4.1 命令替换 `$(...)` 与反引号

| 形态 | 语义（bash） |
|---|---|
| `$(cmd)` | 执行 `cmd`，用它的 **stdout** 替换这段文本 |
| `` `cmd` `` | 同上（bash 的老式写法；转义规则按 bash 还原） |
| 尾部换行 | 命令替换的结果**去掉所有尾随换行** |
| stderr | **不属于**结果 —— 直接透传到终端（bash 语义） |

**三条实现要点**（都是实测踩出来的）：

1. **词法阶段必须把 `$(...)` 整块吞掉** —— 里面的空格**不能**切词
   （bash：命令替换是**一个词**，空格只在替换**之后**才参与分词）。
   配对扫描要**认引号**（`$(echo ")")` 里的 `)` 不算配对）、
   **认嵌套**（`$(echo $(echo x))`）。
   → Lexer 新增 `find-cmdsub-end` / `find-backtick-end`，
   `lex($src, :$cmdsub)` 开关控制（**默认关**，保持旧行为不变）。

2. **内层命令交给 `sh -c` 跑，不走我们的原生路径** ——
   bash 的命令替换是在**子 shell** 里跑的，所以内层的 `export`
   **不该**影响当前会话。
   而且**不能**先把内层文本展开再执行：展开会剥掉引号，
   `printf 'a\n\n'` 就变成 `printf a\n\n` → `\n` 被当成转义 → 输出 `ann`。
   → 交给 sh 自己解析引号，我们只负责**显式 envp**（会话变量要看得见）。

3. **同一行里每个命令替换只跑一次** —— 这一行会被扫两遍
   （预扫描 + 执行遍），不缓存就会跑两次（bash 只跑一次）。
   缓存键 = **原始**内层文本。

### 5.4.2 展开顺序改成 bash 语义（Expand 层重写）

旧模型：展开成一个字符串，然后「按**原始词**里有没有裸位置的 `*`」决定要不要 glob。
问题：`echo $VAR`（`VAR='*.txt'`）**不 glob**，而 bash 会。

新模型（**片段模型**）：展开的产物是一串**片段**，每个片段记住自己来自哪种上下文：

| 片段来源 | 分词 | glob |
|---|---|---|
| 裸位置的字面文本 | 不分词 | **生效** |
| 裸位置的变量 / 命令替换 | **分词**（空白是分词点） | **生效** |
| 双引号 / 单引号内 | 不分词 | **不生效** |
| 被反斜杠转义的字符 | 不分词 | **不生效** |

于是展开顺序变成 bash 的 **展开 → 分词 → glob**：

- `echo $(echo a b)` → **两个**参数（bash 同）
- `echo "$(echo a b)"` → **一个**参数
- `echo $(echo)` → 整个词被**删除**（bash：`set -- $(echo)` → 0 个参数）
- `echo "$(echo)"` → 保留一个**空**参数
- `echo x$(echo a b)y` → 两个词 `xa` 与 `by`（bash 同）

**顺带修好的**：字符类 glob（`[abc]` / `[a-z]` / `[!abc]`）现在原生支持；
引号内的 `*` 不再被 glob（模式里转义成 `\*`）。

### 5.4.3 验收

`t/37-shell-cmdsub.t`（20 项），**期望值全部来自真 bash 实测**（不是推想的）。
对拍方法：对每条用例跑 `sh -c <cmd>`，与本实现逐条比对；
会话语义相关的用例另在 `t/35` 里对拍（同一个会话里跑）。

全量 **37 个 `.t` × 2 后端 = 问题总数 0**。

**已知限制**：一行里既有命令替换、又因别的原因（内建 / 不可处理的 glob）
要整行交 sh 时，命令替换会被**执行两次**（一次在我们这边、一次在 sh 里）。
预扫描只对**命令名**里的命令替换求值，其余的求值推迟到执行遍 —— 把这个
窗口压到最小，但没能完全消除。

**下一步可以做什么**：heredoc（需要 REPL 层配合读多行）；
`~user` 家目录展开；`$?` `$$` 等特殊参数；brace expansion `{a,b}`。

---

## 5.5 ✅ 原生层第四步（2026-11-03）：heredoc + `~user` 家目录展开

### 5.5.1 heredoc

```
!cat <<EOF
正文第一行
正文第二行
EOF
```

bash 语义（全部实测过）：

| 形态 | 语义 |
|---|---|
| `<<EOF` | 正文**做展开**（变量 / 命令替换）；分隔符行**不属于**正文 |
| `<<'EOF'` | 正文**不展开**（原样） |
| `<<-EOF` | 去掉正文每行开头的**制表符**（结束行也允许缩进） |
| `<<<EOF` | herestring —— **不实现**，交 sh |

**三条实现要点**：

1. **heredoc 跨两层**：
   - **执行层**（`Exec`）：正文 → 临时文件 → 当 **stdin** 重定向喂给命令；
   - **交互层**（`Loop`）：正文**不在命令行里**，它是**后续的输入行** ——
     所以 REPL 必须替用户把那些行读出来（用续行提示符 `....1> `）。
   - 两层之间用「分隔符 → 正文」的 Hash 传递。

2. **`sh -c` 读不到 heredoc 正文**（实测 dash 与 bash 都一样）：
   ```
   printf 'body\nEOF\n' | sh -c 'cat <<EOF'   →  输出是**空的**
   ```
   —— `sh -c` 里写的 heredoc，sh 会去读**它自己的 stdin**，
   而我们的 stdin 是 REPL 的终端（会把用户的下一行吃掉）。
   → 交 sh 时把正文**内联进脚本文本**，让 sh 从 **stdin** 读整个脚本：
   ```
   printf 'cat <<EOF\nbody\nEOF\n' | sh   →  输出 body ✅
   ```
   另外凡是「这一行有 `<<` 却解析不出 heredoc」的情况，
   都要给 sh 一个 **/dev/null 当 stdin**（安全网，防抢 REPL 的输入）。

3. **结束行要先判断再收** —— 先 push 再判断的话，结束行会进正文
   （症状：输出里多一行 `EOF`）。

### 5.5.2 `~user` 家目录展开

- `~` → `$HOME`；`~/` → `$HOME/`（原本就有）；
- `~user` → 查 **`/etc/passwd`** 的第 6 段（结果**缓存**起来）；
- 用户不存在 → **原样保留**（bash 会报错，我们不报错）；
- 只在**词首裸位置**展开（引号里的 `~` 是字面量，bash 语义）。

### 5.5.3 验收

`t/38-shell-heredoc.t`（10 项）+ `t/33` / `t/34` 里的 `~user` 用例，
**期望值全部来自真 bash 实测**。全量 **38 个 `.t` × 2 后端 = 问题总数 0**。

**已知限制**：

- 反引号整行捕获（`` `cmd` ``）里的 heredoc 是**内层**的，正文在同一个输入流里，
  我们收集不到 → 内层给 `/dev/null` 当 stdin（不会挂，但正文是空的）。
- 命令替换里的 heredoc（`$(cat <<EOF)`）同理：正文收不到 → 空 stdin。
- heredoc 的正文**不进会话记录**（与 Raku 多行块的既有行为一致：只记首行）。

**下一步可以做什么**：`$?` `$$` 等特殊参数；brace expansion `{a,b}`；
`~user` 的补全；把 heredoc 正文也写进会话记录。

---

## 5.6 ✅ 原生层第五步（2026-11-04）：特殊参数 `$?` / `$$` + brace 展开

### 5.6.1 `$?` —— 上一条命令的退出码

bash 语义里 `$?` 是「**最近执行过的那条命令**」的退出状态。注意是
**每一条 pipeline**，不是每一行：

| 输入 | bash 的结果 | 原因 |
|---|---|---|
| `false; echo $?` | `1` | 同一行内也按 pipeline 更新 |
| `false && echo $?` | **无输出** | `&&` 短路 ⇒ echo 根本不执行 |
| `false \|\| echo $?` | `1` | echo 执行了，但此刻 `$?` 还是 false 的 1 |
| `false \| true; echo $?` | `0` | 管道的退出码取**最后一条**命令的 |
| `false && true; echo $?` | `1` | true 没执行 ⇒ 退出码仍是 false 的 |

**实现要点**：

1. 退出码存在**会话**里（`Rakuish::Shell::Session` 的 `$LAST-STATUS`），
   跨格存活 —— bash 的 `$?` 就是跨命令存活的。
2. 更新时机是「**每条 pipeline 执行完**」，不是「一行结束时」。
   `Exec::run-shell-line` 的执行遍里，每个 pipeline 跑完就
   `set-last-status($code)`；**被短路跳过的** pipeline 不改它。
3. **整行交 sh 时**（`cd` / `source` / 子 shell 等），sh 启动时 `$?` 是 0，
   而我们要的是**会话里的值** ⇒ 交给 sh 之前给脚本加一个
   `(exit N); ` 前缀（`N` = 会话里的退出码）。
   用前缀而不是把 `$?` 换成字面量，是因为 `$?` 在行内是**动态**的
   （`false; echo $?` 在 bash 里是 1）。前缀只影响**行首**那一刻的值。

### 5.6.2 `$$` —— shell 的 PID

bash 的 `$$` 是**那个 shell 进程**的 PID。对 Rakuish 来说，
「shell 进程」就是 Rakuish 自己 ⇒ `$$` = Rakuish 进程的 PID
（`Session::shell-pid()`，会话内**恒定**）。

⚠ **一致性问题**：整行交 sh 时，sh 会把 `$$` 展开成 **sh 子进程**的 PID
（每次都变）。不处理的话，同一个 `$$` 在两条路径上是**两个不同的值**。
→ 交给 sh 之前，把行里未被引号保护的 `$$` 换成 **PID 字面量**
（`Expand::rewrite-pid-in-word`；单引号里的 `$$` 是字面量，不换）。

### 5.6.3 brace 展开 `{a,b}`

bash 的展开顺序是「**切词** → brace 展开 → 变量展开 → 分词 → glob」。
所以 brace 展开是**词级**的，且必须在**变量展开之前**：

| 输入 | bash 的结果 | 说明 |
|---|---|---|
| `echo {a,b}` | `a b` | 一个词展开成多个词 |
| `echo pre{a,b}post` | `preapost prebpost` | 前后缀保留 |
| `echo {1..5}` | `1 2 3 4 5` | 数值区间 |
| `echo {01..03}` | `01 02 03` | **前导零决定补零宽度** |
| `echo {a..e}` | `a b c d e` | 字符区间（两端都是单字符） |
| `echo {5..1}` | `5 4 3 2 1` | 降序 |
| `echo {1..10..2}` | `1 3 5 7 9` | 步长 |
| `echo {a,{b,c}}` | `a b c` | 嵌套 |
| `echo {a,b}{c,d}` | `ac ad bc bd` | 同一词内 ⇒ **笛卡尔积**（左边的变化最慢） |
| `echo {a,b} {c,d}` | `a b c d` | 不同词 ⇒ **拼接**（不是笛卡尔积！） |
| `echo {a}` | `{a}` | 没有逗号也没有 `..` ⇒ **不展开** |
| `echo "{a,b}"` | `{a,b}` | 引号里不展开 |
| `echo {a, b}` | `{a, b}` | bash **先切词** ⇒ 组里有空白就断了 |
| `echo {1..3,x}` | `1..3 x` | 有逗号时区间不再展开 |
| `echo ${VAR}` | `${VAR}` | `${VAR}` 是**变量**，不是 brace 组 |

**实现要点**：

1. **住在词法层**（`Lexer::brace-expand-text`）—— 因为它必须夹在
   「切词」与「变量展开」之间，而「切词」正是词法做的事。
   （`Expand` 模块 `use Lexer`、不反向依赖，所以也不能放那边。）
2. **语法层调用它**（`Parser`）：参数词与重定向目标都展开
   （`> {a,b}` 在 bash 里是**两个**重定向，后者生效）。
3. **`{` 的两种身份**要分清：bash 里 `{` 只有在「**独立成词**且后面跟空白」
   时才是**保留字**（复合命令 `{ cmd; }`）—— 那种仍交 sh；
   否则它就是普通字符（brace 展开的候选）。
4. **整行交 sh 时也要展开** —— `/bin/sh` 是 **dash，不支持 brace 展开**
   （实测 dash 的 `echo {a,b}` 原样输出 `{a,b}`）。
   → `Exec::prepare-for-sh` 在交给 sh 之前按**词**展开。
5. **改写必须按原文位置替换**（用 token 的区间），不能重拼整行 ——
   重拼会毁掉 `2>&1`（数字紧贴操作符）：重拼成 `2 >& 1` 是语法错误。
   ⇒ 这一轮给 `Token` 加了 `start` / `end` 两个字段。

### 5.6.4 顺带修掉的两个真 bug

| bug | 症状 | 根因 | 修法 |
|---|---|---|---|
| **`${VAR}` 被误判成「花括号」** | `!echo ${HOME}` 整行交 sh（不是原生） | 词法层看到 `{` 就标「复合命令」 | `${...}` 当**变量**处理；`{` 只有「独立成词 + 后面跟空白」才是保留字 |
| **fd 前缀没做「紧邻」判断** | `!echo 2 > f` 里的 `2` 被当成 fd（文件是空的） | 只要最后一个参数是数字就算 fd 前缀 | bash 规则：fd 前缀必须**紧邻**操作符 ⇒ 用 token 区间判断（前一个词的 `end` == 操作符的 `start`） |

### 5.6.5 验收

`t/39-shell-special-params.t`（**期望值全部来自真 bash 5.3.9 实测**，
逐条对拍过）+ `t/31` / `t/34` 里改了断言（那两处断言的是**旧行为**）。
全量 **39 个 `.t` × 2 后端 = 问题总数 0**。

**已知限制**：

- `$!` `$#` `$@` `$*` `$-` 仍然交 sh（还没实现）；
- `$0` 走「普通变量」那条路（展开成空串，bash 里是 shell 名）；
- `$1`…`$9` 走「普通变量」那条路（展开成空串 —— bash 里也是空的，
  因为我们没有位置参数）；
- 命令替换里的 `$?`：内层是**子 shell**，`$?` 取的是子 shell 的值
  （bash 里也是子 shell 继承父的值，行为基本一致）；
- heredoc **正文不做 brace 展开** —— 这与 bash 一致（实测 bash 的
  `cat <<EOF` 里 `{a,b}` 原样输出）。

**下一步可以做什么**：`$!`（后台作业 PID）/ `$#`（参数个数）/ `$@`；
`~user` 的补全；把 heredoc 正文也写进会话记录；把 `$?` 暴露成 Raku 侧的
只读变量（`$*LAST-STATUS` 之类）。

---

## 6. 环境缺陷（非代码问题）

**两个引擎的标准库都不完整**（2026-11-01 实测）：

```
MISSING: Env / Terminal::Print / IO::Prompt / Getopt::Long / JSON::Tiny / Pod::Simple
可用：    Terminal::ANSIColor / File::Temp / JSON::Fast / NativeCall / OO::Monitors
```

两个引擎一视同仁 ⇒ 是 **zef 装了但发行版没装完整标准库**，不是 rakupp 残缺。

影响：
- `use Env` 不可用 → 只能 `os.setenv` + 前缀注入
- `IO::Prompt` 不可用 → REPL 自己读行
- `Terminal::Print` 不可用 → 自己管颜色

**⚠ 2026-11-01 实测：`zef install` 补不齐。**
试过 `zef install Env IO::Prompt Terminal::Print JSON::Tiny Pod::Simple`：

- `Terminal::Print` **编译失败** —— 缺 `OO::Monitors`（它是 `Terminal::Print::Grid`
  的依赖）。单独装上 `OO::Monitors` 后 `Terminal::Print` 本体仍没装上。
- 其余四个**装完仍然找不到** —— zef 把 dist 放进 `~/.zef/store/`，
  但两个引擎的 `@INC` **不包含那个目录**（MoarVM 看 `~/.raku-pm/site`，
  rakupp 看 `lib rakulib` + `inst#/home/zby/.raku-pm/site`）。
  zef store 与 site 目录之间那层链接没建起来。

**结论**：这条**不是当前项目的阻塞项** —— 代码里已经把这几处都绕开了
（自己读行、自己管颜色、用 `%*ENV` 而不是 `use Env`）。
要真装上，得手工把 `~/.zef/store/<dist>/<hash>/lib` 加进 `RAKULIB`，
或者改用 `zef install --lib` 指定目录。**除非要用 `use Env`，否则可以先放着。**

---

## 7. 2026-10-30 修掉的三个缺陷

| # | 缺陷 | 位置 | 状态 |
|---|---|---|---|
| 1 | `%load -s` 在 rakupp 上**静默失效**（正则跨后端语义，§4.1） | `lib/Rakuish/Loop.rakumod` | ✅ 已修 + 新增回归测试 |
| 2 | V 版在当前 V 编译器下**编译失败**（`mut e &Engine`） | `v/raku_engine.v` | ✅ 已修 |
| 3 | V 版 `--demo`「哈希排序」步骤报错（`{'a':1}` 非法 Raku） | `v/main.v` | ✅ 已修 |

附带：

- 新增 `v/pty_selftest.v`（**pty 引擎此前没有任何入库的测试** —— 引擎坏掉没人会发现）。
- 文档同步：`README.md` 状态表、`docs/DESIGN.md` 头部、`v/README.md`、本文。

## 7.1 2026-10-31 移植 shell 层时修掉的缺陷

| # | 缺陷 | 位置 | 状态 |
|---|---|---|---|
| 4 | **管道执行随机卡死**（约 1/20；fork+exec 方案下约 0.2%）—— MoarVM 多线程运行时 fork 后锁永远解不开 | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（改用 `posix_spawn`，§4.5） |
| 5 | **`a ; b` 只剩 b 的输出**（捕获模式下前一条被覆盖）—— V 版同款 bug | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（改成累加） |
| 6 | **双引号内的 `\"` 提前结束引号段**（V 版权法在词法层丢了反斜杠） | `lib/Rakuish/Shell/Lexer.rakumod` | ✅ 已修（反斜杠成对保留，交给展开层按 bash 规则处理） |

附带：

- 新增 `t/31-shell-lexer.t` / `t/32-shell-parser.t` / `t/33-shell-expand.t` /
  `t/34-shell-exec.t`（**V 版 `v/selftest.v` 的 24 项基线逐条搬过来** + 新增用例）。
- `META6.json` 版本号 0.1.1 → **0.2.0**（新增能力 = minor，按 semver）。

## 7.2 2026-11-01 推进原生层时修掉的缺陷

| # | 缺陷 | 位置 | 状态 |
|---|---|---|---|
| 7 | **会话变量传不进子进程**：原生路径用 `posix_spawnp` 且 envp=NULL ⇒ REPL 里新写的 `%*ENV` 进不到子进程（而 `run` 那条路径能进）—— 跨后端语义分叉（§4.7） | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（改为**显式构造 envp**） |
| 8 | **`export` 与 `&&` 同一条时报 "command not found"** —— 内建判定要求「整行只有一条 command」，于是 `export X=1 && echo $X` 里的 export 漏网 | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（改成**按 pipeline 逐条判定**） |
| 9 | **连接符挂错流水线** —— `&&` 被记在它**前面**那条上，导致 `false && echo NOPE` 照样打印 NOPE | `lib/Rakuish/Shell/Parser.rakumod` | ✅ 已修（连接符属于**后面**那条） |
| 10 | **`export NAME`（不带值）把继承来的变量清空** —— 查表只查会话表，不查 `%*ENV` | `lib/Rakuish/Shell/Session.rakumod` | ✅ 已修（`get-var` 回退 `%*ENV`） |
| 11 | **显式设成空串时错误地回退到 `%*ENV` 的旧值** —— 判据是「值非空」而不是「在不在表里」 | `lib/Rakuish/Shell/Session.rakumod` | ✅ 已修（改用 `EXISTS-KEY`） |

附带：

- 新增 `lib/Rakuish/Shell/Session.rakumod`（会话变量表 + `%*ENV` 镜像）。
- 新增 `t/35-shell-session.t`（22 项）/ `t/36-shell-andor.t`（14 项）。
- `META6.json` 版本号 0.2.0 → **0.3.0**（新增能力 = minor，按 semver）。

---

## 7.3 2026-11-02 推进命令替换时修掉的缺陷

| # | 缺陷 | 位置 | 状态 |
|---|---|---|---|
| 12 | **展开顺序不是 bash 的** —— 按「原始词里有没有裸位置的 `*`」决定要不要 glob，于是 `echo $VAR`（`VAR='*.txt'`）不 glob（bash 会） | `lib/Rakuish/Shell/Expand.rakumod` | ✅ 已修（改成片段模型：展开 → 分词 → glob） |
| 13 | **命令替换被提前展开** —— 内层文本先过一遍我们的展开层（引号被剥掉），`printf 'a\n'` 变成 `printf a\n` → 输出 `ann` 而不是换行 | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（内层交给 `sh -c` 跑，引号由 sh 解析） |
| 14 | **命令替换会跑两次** —— 预扫描与执行遍各求值一次（bash 只跑一次），`$(rm -f x)` 这类有副作用的命令会被执行两次 | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（每行一个缓存，键 = 原始内层文本） |
| 15 | **`rindex` 找不到返回 `Nil`** —— `glob-expand` / `glob-supportable` 里 `Nil >= 0` 触发 `Use of uninitialized value`（相对路径的 glob 全废） | `lib/Rakuish/Shell/Expand.rakumod` | ✅ 已修（`// -1` 兜住） |
| 16 | **glob 模式里的转义没被解释** —— 引号内的 `*` 需要表达成「字面量 `*`」，旧匹配器不认识 `\*` | `lib/Rakuish/Shell/Expand.rakumod` | ✅ 已修（匹配器支持 `\x` 转义） |
| 17 | **字符类不支持** —— `[abc]` / `[a-z]` 一律交 sh | `lib/Rakuish/Shell/Expand.rakumod` | ✅ 已修（匹配器支持字符类 + 区间 + 取反） |
| 18 | **交 sh 的那一段看不到会话变量** —— 回退路径用 `run('sh','-c',…)`（继承进程环境），而两后端对「`%*ENV` 进不进子进程」的语义不同（§4.7） | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（改用**显式 envp** 的 `run-shell-native`） |

附带：

- `Expand.rakumod` **整体重写**为片段模型（旧函数 `expand-arg` / `expand-args`
  保留为兼容入口，语义变为「不分词、不 glob」）。
- 新增 `t/37-shell-cmdsub.t`（20 项）。
- `META6.json` 版本号 0.3.0 → **0.4.0**（新增能力 = minor，按 semver）。

---

## 7.4 2026-11-03 推进 heredoc 时修掉的缺陷

| # | 缺陷 | 位置 | 状态 |
|---|---|---|---|
| 19 | **`sh -c` 读不到 heredoc 正文** —— 正文会被 sh 从**我们的 stdin** 去读 ⇒ 把 REPL 的终端输入吃掉（挂起） | `lib/Rakuish/Shell/Exec.rakumod` | ✅ 已修（正文内联进脚本文本，sh 从 stdin 读脚本；另有 /dev/null 安全网） |
| 20 | **heredoc 结束行进了正文** —— 先 push 再判断结束行 → 输出里多一行 `EOF` | `lib/Rakuish/Loop.rakumod` | ✅ 已修（先判断再收） |
| 21 | **`~user` 完全不支持** —— 整行交 sh | `lib/Rakuish/Shell/Lexer.rakumod`、`Expand.rakumod` | ✅ 已修（查 `/etc/passwd`，结果缓存） |
| 22 | **相对路径的 glob 全废** —— `rindex` 找不到返回 `Nil`（不是 -1） | `lib/Rakuish/Shell/Expand.rakumod` | ✅ 已修（`// -1` 兜住） |

附带：

- 新增 `t/38-shell-heredoc.t`（10 项）。
- `META6.json` 版本号 0.4.0 → **0.5.0**（新增能力 = minor，按 semver）。

---

## 7.5 2026-11-04 推进特殊参数与 brace 展开时修掉的缺陷

- **`${VAR}` 被误判成「花括号」** —— 词法层一见 `{` 就标「复合命令」，
  于是 `!echo ${HOME}`、`!echo ${FOO}` 这类**整行交 sh**（不是原生）。
  根因：词法层没有把 `${...}` 当成**变量**这个整体。
  修法：`{` 只有「**独立成词**且后面跟空白」时才是 bash 的保留字；
  `${...}` 当变量处理（`Expand::expand-var-at` 本来就支持它）。
- **fd 前缀没做「紧邻」判断** —— 只要最后一个参数是数字就算 fd 前缀，
  于是 `!echo 2 > f` 里的 `2` 被当成了 fd（文件是空的，bash 里文件里是 `2`）。
  修法：bash 规则是 fd 前缀必须**紧邻**操作符 ⇒ 用 token 的区间判断。
- **dash 不支持 brace 展开** —— 整行交 sh 的路径上，`{a,b}` 会原样输出。
  修法：交给 sh 之前自己按词展开（`Exec::prepare-for-sh`）。

## 8. 接手方 checklist

- [ ] 读完 `docs/DESIGN.md`（设计白皮书）与本文档
- [ ] 跑 §1.3 的自检，确认环境可复现
- [ ] 读 §4 的坑，能避的坑直接避开（尤其 §4.1 的三条正则硬规矩、**§4.5 的 fork 铁律**、**§4.6 的三个后期绑定陷阱**、**§4.7 的 envp 铁律**）
- [ ] 改动前先读 §4 的坑，能避的坑直接避开
- [ ] **改代码必须加回归测试**：`t/*.t`（Raku 版）/ `v/selftest.v`、`v/pty_selftest.v`（V 版）
- [ ] 新增能力后跑**双后端**（Raku 版）/ `--selftest` 与 `--ptytest`（V 版）
- [ ] **版本号随改动递增** `META6.json`（用户明确要求，semver）
- [ ] 写 fork / 管道相关代码前，**先读 §4.5**（子进程里不许跑 Raku 代码）
- [ ] 写「把变量传给子进程」的代码前，**先读 §4.7**（别靠继承环境，显式传 envp）
- [ ] 写容器 / 形参代码前，**先读 §4.8**（`@a = ()` 是清空、形参不可变、
      `sub (...)` 要带空格、`--> T` 要在括号里、`List @x` 传不进 Array）
- [ ] 改 Expand / Exec 的展开逻辑前，**先读 §5.4**（片段模型 + bash 的展开顺序）
- [ ] 改 heredoc / 多行输入前，**先读 §5.5**（heredoc 跨执行层与交互层两层）

---

## 9. 明确的用户偏好

- 中文沟通，技术偏好简洁结构化
- 大量通过追问深挖到源码层面，输出偏好**表格 / 矩阵**
- 关注 V / Nim / Zig / Raku 等语言实现的横向对比（尤其实现质量）
- **每次改动都要递增 `META6.json` 版本号**，遵循 semver
  （patch=修 bug / minor=新能力 / major=不兼容变更）
- 文档双语（Rakuish 暂未双语；raku-pm 有 `README.md` + `README.en.md`，
  改一份要检查另一份）
