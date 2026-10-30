# Rakuish 项目交接文档

> 面向接手的新开发者 / 新 AI Agent。
> **2026-10-30 重写**：上一版的选型阻塞项已定案，三个缺陷已修，本文按当前实测状态重写。

---

## 0. 三十秒速览

**Rakuish** = 双语言交互式 REPL。在同一个提示符下混合执行 shell 命令与 Raku 语句。

**主线只有一条：Raku 实现**（`lib/` + `bin/rakuish`）。

| 实现 | 位置 | 状态 |
|---|---|---|
| **Raku 版（主线）** | `lib/` + `bin/rakuish` | ✅ 功能完整，可日常使用。30 个 `.t` / 785 条断言，**两后端全绿** |
| V 版（已弃用） | `v/` | ⛔ **停止维护**，仅作 shell 层移植素材。编译干净、selftest 24/24、pty 5/5 |

**上一版的阻塞问题（选 V 还是 Raku）已定案**：**用 Raku**。依据见 §5。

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
# Raku 版（主线）：30 个 .t × 2 后端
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

### 5.2 下一步该做什么

**把 V 的 shell 层移植进 Raku 实现**，拿到原生管道 / 重定向语义，同时保住现有打磨。

移植目标（按价值排序）：

1. `v/shell_lexer.v` —— 引号语义必须**一步到位**地处理
   （引号感知展开 + 剥引号不能拆成两步，否则 `echo 'a $B'` 会错误展开）。
2. `v/shell_parser.v` —— Pipeline / Command / Redirect 结构。
3. `v/shell_expand.v` —— 变量、引号剥离、glob。
4. `v/rakuish.v` 的 `run_pipeline` —— fork/pipe/dup2 的管道与重定向语义。

**不要**移植：`v/raku_engine.v`（pty 引擎）与 `v/shell_repl.v`（交互循环）。

移植后建议新增 `t/31-*.t` 一组，参照 `v/selftest.v` 的 24 项作验收基线。

---

## 6. 环境缺陷（非代码问题）

**两个引擎的标准库都不完整**：

```
MISSING: Env / Terminal::Print / IO::Prompt / Getopt::Long / JSON::Tiny / Pod::Simple
可用：    Terminal::ANSIColor / File::Temp / JSON::Fast / NativeCall
```

两个引擎一视同仁 ⇒ 是 **zef 装了但发行版没装完整标准库**，不是 rakupp 残缺。

影响：
- `use Env` 不可用 → 只能 `os.setenv` + 前缀注入
- `IO::Prompt` 不可用 → REPL 自己读行
- `Terminal::Print` 不可用 → 自己管颜色

**建议接手后第一件事：把标准库补齐**（`zef install` 对应的 dist）。
补齐后 §4.2 的坑 16/17 可能自动消失。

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

---

## 8. 接手方 checklist

- [ ] 读完 `docs/DESIGN.md`（设计白皮书）与本文档
- [ ] 跑 §1.3 的自检，确认环境可复现
- [ ] 读 §4 的坑，能避的坑直接避开（尤其 §4.1 的三条正则硬规矩）
- [ ] 改动前先读 §4 的坑，能避的坑直接避开
- [ ] **改代码必须加回归测试**：`t/*.t`（Raku 版）/ `v/selftest.v`、`v/pty_selftest.v`（V 版）
- [ ] 新增能力后跑**双后端**（Raku 版）/ `--selftest` 与 `--ptytest`（V 版）
- [ ] **版本号随改动递增** `META6.json`（用户明确要求，semver）
- [ ] 下一步：按 §5.2 把 V 的 shell 层移植进 Raku 实现

---

## 9. 明确的用户偏好

- 中文沟通，技术偏好简洁结构化
- 大量通过追问深挖到源码层面，输出偏好**表格 / 矩阵**
- 关注 V / Nim / Zig / Raku 等语言实现的横向对比（尤其实现质量）
- **每次改动都要递增 `META6.json` 版本号**，遵循 semver
  （patch=修 bug / minor=新能力 / major=不兼容变更）
- 文档双语（Rakuish 暂未双语；raku-pm 有 `README.md` + `README.en.md`，
  改一份要检查另一份）
