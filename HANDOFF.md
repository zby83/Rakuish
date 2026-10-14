# Rakuish 项目交接文档

> 面向接手的新开发者 / 新 AI Agent。写于 2026-10-15。
> 上一个 AI 的积分耗尽，本文档是它留下的唯一上下文来源。

---

## 0. 三十秒速览

**Rakuish** = 双语言交互式 REPL。在同一个提示符下混合执行 shell 命令与 Raku 语句。

仓库有两份实现，**正在做技术选型**：

| 实现 | 位置 | 状态 | 测试 |
|---|---|---|---|
| Raku 版 v0.1 | `lib/` + `bin/rakuish` | 功能完整，可日常使用 | 30 个 `.t` |
| V 版 v0.2 | `v/` | shell 层重写中，管道/重定向已完成 | selftest 24/24、pty 16/16 |

**⚠️ 当前最大的未决问题**：是否放弃 V 版、改用 Raku 重写。
详见 §5，这是接手方第一个要做的决策。

---

## 1. 仓库与环境

### 1.1 Rakuish

```
位置：WSL  ~/Rakuish          （= /home/zby/Rakuish）
分支：main（无 remote，纯本地仓库，未推送任何远端）
```

无 remote 意味着**只有这台机器上有完整历史**。如果你要换机器，先 `git bundle` 备份。

### 1.2 raku-pm（关联项目，非本仓库）

```
位置：Win   C:/Users/Admin/WorkBuddy/2026-09-02-16-15-36/raku-pm
远端：git@gitee.com:skyter10086/raku-pm.git  （master）
版本：RakuPM 1.1.3
测试：99 个 t/ + xt/
```

Rakuish 依赖 raku-pm 安装到 `~/.raku/bin/raku-pm.raku`。
`/home/zby/Rakuish/raku-pm.lock` 是它的产物，可以删。

### 1.3 工具链（路径务必照抄，都不在 PATH 里）

| 工具 | 路径 | 版本 |
|---|---|---|
| rakupp（Raku++） | `/home/zby/.rakupp/bin/rakupp` | 5.3.0 |
| MoarVM raku | `/home/zby/.rakubrew/versions/moar-2026.09/install/bin/raku` | 2026.09 |
| V | `/home/zby/v/v` | 0.5.2 `8471a2a` |

**⚠️ `v` 命令不在 PATH 里**，直接写 `v` 会报 `command not found`。

### 1.4 一次跑通自检

```bash
# V 版
cd ~/Rakuish/v && /home/zby/v/v -o rakuish . && ./rakuish --selftest

# Raku 版
cd ~/Rakuish && for t in t/*.t; do
  echo "--- $t"; timeout 90 /home/zby/.rakupp/bin/rakupp "$t" 2>&1 | tail -2
done
```

预期：V 版 `24 通过 / 0 失败`；Raku 版各 `.t` 正常结束。

---

## 2. Rakuish v0.1（Raku 版）的架构

### 2.1 模块划分

```
bin/rakuish                 入口
lib/Rakuish/
  Loop.rakumod              REPL 主循环
  Eval.rakumod              Raku 求值 + 报错美化
  Slow.rakumod              shell 慢路径（外部命令）
  Platform.rakumod          平台分支（NativeCall chdir）
  Incomplete.rakumod        未闭合引号/块的续行检测
docs/DESIGN.md              设计白皮书（315 行，务必先读）
docs/ARCHITECTURE.md        架构说明（118 行）
```

### 2.2 输入分类（kind-of）—— 理解本项目的关键

同一个提示符下，`%` 前缀决定输入去哪：

| 输入 | 去向 |
|---|---|
| `%help` `%time` `%load` `%run` `%quit` `%repl` | magic 命令（**只有这 6 个**，其余当 Raku） |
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

## 3. Rakuish v0.2（V 版）的架构

```
v/main.v            入口（--selftest / --demo / REPL）
v/shell_lexer.v     词法：引号保留在 token.text 里
v/shell_parser.v    语法：Pipeline / Command / Redirect
v/shell_expand.v    展开：变量、引号剥离、glob
v/shell_repl.v      REPL 循环
v/raku_engine.v     常驻 pty 引擎（forkpty + 逐行发送 + ANSI 剥离）
v/rakuish.v         执行层：fast path + run_pipeline（fork/pipe/dup2）
v/selftest.v        24 项回归，`./rakuish --selftest` 驱动
```

**已完成**：lexer / parser / expand / glob / 内建（cd/export/set）/
交互式 REPL 循环 / 管道 / 重定向（`>` `>>` `<` `2>` `2>&1` `&>` `|` `;`）。

**未完成**：行编辑（raw mode + 历史 + Ctrl-R）、命令替换 `$(...)`、
后台 `&`、Agent Mode。

---

## 4. 已踩过的坑（跨项目通用，务必读）

### 4.1 V 0.5 的坑（`v/` 目录）

按踩坑顺序，最费时的排前面：

1. **`dup2` 参数顺序**：`dup2(oldfd, newfd)` 里 **oldfd 是源**。
   `2>&1` = `dup2(1, 2)`。写反成 `dup2(2, 1)` 症状极具误导性 ——
   dup2 返回成功、`2> file` 正常落盘、只有 `2>&1` 静默失效。
   排查时误判成「dup2 到 fd1 在 fork 子进程里失效」，白绕了很久。
   **教训：fd 层异常先核对参数顺序与语义方向，别急着怀疑平台。**

2. **`for x in <跨模块结构体数组>` 只迭代一次**。`ls x > f 2>&1`
   的第二条重定向从不执行（索引恒为 0）。同模块数组不受影响，更隐蔽。
   必须写 `for i < arr.len { x := arr[i] }`。

3. **`argv[1..]` 在 len==1 时 panic**（`array.get index out of range`）。
   单参数命令（`cat`/`wc`/`true`）极常见，会直接崩掉整个 REPL。

4. **同名 C 函数、不同签名会被 V 合并**：`raku_engine.v` 已声明 64 位
   `C.read/C.write/C.close`，本模块再声明 32 位版本会得到不可预测的调用约定。
   **fd 操作一律用官方 API**：`os.pipe / os.fd_dup / os.fd_dup2 /
   os.fd_close / os.fd_write / os.read_bytes`。

5. **execvp 的 argv 形参必须写 `voidptr`**：写 `&[&char]` 会让 V 生成
   `typedef void Array_fixed_void_ptrchar[ptrchar]` 废 C 代码，编译失败。
   另外 `[64]&char{}` 的元素初值是**垃圾指针**，必须逐个置 nil。

6. **`os.execvp` 自带一个 argv[0]**：再传整个 argv 就成了
   `tr a-z A-Z A-Z`（extra operand）。要传 `argv[1..]`。

7. **V 的 `eprintln` 走 C stderr 流，dup2 后仍写旧 fd**。重定向生效的
   子进程里报错必须用 `os.fd_write(2, msg)`，否则错误会绕过所有重定向。

8. `os.remove` → `os.rm`；无 `os.read_file` → `os.read_bytes`。

9. **`string.contains` / `string.index` 只接 `string`**，传 char 编译失败。
   按字符找用 `contains_any("'\"")` 或 `contains_u8(u8)`；
   反引号字符串里**不能同时放 `'` 和 `"`**。

10. 捕获子进程输出用**临时文件而非 pipe**：父进程先 waitpid 再读文件，
    彻底避免「管道缓冲区写满 → 子进程阻塞 → 父进程等 waitpid」的死锁。

11. 反引号字符串不支持 `$`；单引号字符串**支持** `${}` 与 `$NAME` 插值
    —— 消息文本含 `$` 必须用双引号 + `\$`。

12. `v test .` 不走工程模块解析（`_test.v` 当独立文件编译）。
    测试写成普通模块 + main 里 `--selftest` 分支。
    `v -o /tmp/x .` 的产物会被 /tmp 清理 —— 输出到工程目录。

### 4.2 Raku 侧的坑（两个引擎都适用）

13. **`$*ENV<KEY> = 'value'` 的 KEY 不能加单引号**。`%*ENV<'KEY'>`
    **静默失效**，不报错。

14. **`use Env` 在两个引擎上都不可用**（标准库没装齐，见 §6）。
    环境变量镜像只能靠 `os.setenv` + 求值前前缀注入。

15. `$*CWD = $path` 在 rakupp 上**只改 Raku 变量、不 chdir 进程**；
    MoarVM 上则会顺带 chdir。真正切换要 `NativeCall` 的 `chdir`。

16. **NativeCall 写法**：`is native(:symbol<chdir>)` 会把 symbol 误当库名，
    必须写两个独立 trait `is native is symbol<chdir>`。

### 4.3 WSL 环境坑

17. **`//wsl$/` UNC 路径下 Edit/Write 工具会失败** → 走
    「Windows 临时区写文件 → `cp` 进 /tmp → `wsl -d Ubuntu -- python3`」。
    改 Raku/V 源文件用 `python3` 读改写或 `wsl -d Ubuntu <<'WSLEOF'` heredoc。

18. **Windows Git Bash 会提前展开 `$var` / `\n`**。在
    `wsl -d Ubuntu -- bash -c '...'` 里写含 `$` 的 Raku 片段，
    必须改用「写成 `.sh` 文件再 `bash 文件`」或 heredoc。

19. ** rakupp 字符串内用 `q[...]`**，避免 `$` 在 shell heredoc 被插值。

20. 改了 `lib/` 不生效时，删 `~/Rakuish/lib/.precomp` 与 `~/.raku/precomp`。

---

## 5. ⚠️ 待决策：V 版 vs Raku 版（最重要）

上个 AI 的最后结论（2026-10-14 实测）：

### 5.1 换 Raku 写的收益（已实测确认）

- **没有「两套语言 + 边界桥」**。V 版最重的部分 —— pty 常驻驱动、
  ANSI 剥离、提示符边界识别、`%*ENV` 字符串桥、逐次前缀注入 ——
  在 Raku 里全部消失，因为 `EVAL` 就在同一进程内。
- **lexer 在 Raku 里一次写对**，引号语义天然正确。
  （V 版为此改了两轮：必须 `expand_arg()` 一步完成「引号感知展开 + 剥引号」，
  否则 `echo 'a $B'` 会被错误展开。）

### 5.2 换 rakupp 的硬伤（实测，不可绕过）

rakupp 自带打包能力（`--bundle` 1.5 秒出 21MB 单文件，不需要 C++ 编译器），
但它的 **NativeCall 有硬缺陷**：

| 能力 | 状态 |
|---|---|
| `fork` / `dup2` / `open` / `chdir` / `getpid` 单值返回 | ✅ |
| `dup2` + VM `print` 做 `> file` | ✅ |
| `qx{...}` | ✅ |
| **`pipe()` 双 fd 传出** | ❌ 只写第 1 个 int |
| **`write(fd, Buf, n)` 传缓冲** | ❌ 写进去变成内存地址 |
| **`waitpid` 取退出码** | ❌ 子进程退 42 读到 0 |
| Raku 内置 `Proc` | ❌ `:out` 空、无 `.exit` |

字节级证据：`n-pipe(Buf.new(16, :rw))` 之后前 8 字节 =
`0x06 0x00 0x00 0x00 0x00 0x00 0x00 0x00`。
**rakupp 的 NativeCall 只可靠支持「单标量传入/返回」。**
⇒ `cmd1 | cmd2` 拿不到管道写端，**管道在 rakupp 上做不了**。

另外 rakupp 的 NativeCall 头号坑：
**每个 `is native is symbol<>` 必须写 `returns <type>`**，
否则 VMP 不装箱、返回值全是 undef（上个 AI 在此绕了 4 轮）。

### 5.3 三条路

1. **MoarVM + Raku**（推荐）。管道/重定向/退出码都正常。
   打包那一步后续再说（开发期直接用 rakubrew 的 `raku` 跑脚本即可）。
2. **V 版维持**。功能已全通，只是维护成本高。
3. **rakupp 做外壳但放弃管道**。等于半个 shell。

### 5.4 建议的第一步

**半天内验证路线 1**：用 MoarVM 把 `v/shell_lexer.v` / `shell_parser.v` /
`shell_expand.v` 的逻辑移植成 Raku（逻辑与语言无关，主要改语法），
跑通 24 项 selftest 的等价物。拿到结论再决定要不要动 V 版。

风险最低：两天内能有明确答案，且不影响现有可用的 v0.1。

---

## 6. 环境缺陷（非代码问题，需修）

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
补齐后 §4.2 的坑 13/14 可能自动消失。

---

## 7. 提交历史（最近 8 条）

```
b26a9b0 Rakuish(v0.2)：管道与重定向执行层        ← 最新
a308349 Rakuish(v0.2)：交互式 REPL 循环 + 修三个真 bug
97f158f Rakuish(v0.2)：实现白皮书 §4 的字符串桥（shell 变量 → %*ENV 镜像）
a154f89 Rakuish(v0.2)：shell 层 + pty 引擎整合（集成测试 11/11 通过）
8f49c2a Rakuish(v0.2)：V 工程骨架 + shell 层 + pty 常驻引擎
8adf4e8 Rakuish(v0.1)：%hist 历史反查（Ctrl-R 的插件层替代方案）
f987a92 Rakuish：含空格路径的 Tab 补全、历史去重、classify-error 修复
a00af1f Rakuish：Raku 求值失败时自动转交 shell
```

v0.1 之前还有完整历史，涉及「`%hist` 历史反查」「TAB 补全」「彩色 ls/ll」
「报错美化」等特性，需要时用 `git log` 查。

---

## 8. 接手方 checklist

- [ ] 读完 `docs/DESIGN.md`（315 行设计白皮书）与本文档
- [ ] 跑 §1.4 的自检，确认环境可复现
- [ ] 决定 §5 的技术路线（这是阻塞项）
- [ ] 补齐 §6 的标准库
- [ ] 改动前先读 §4 的坑，能避的坑直接避开
- [ ] **改代码必须加回归测试**：`v/selftest.v` 或 `t/*.t`
- [ ] 新增能力后跑双后端（Raku 版）/ `v test` 与 `--selftest`（V 版）
- [ ] **版本号随改动递增** `META6.json`（用户明确要求）

---

## 9. 明确的用户偏好

- 中文沟通，技术偏好简洁结构化
- 大量通过追问深挖到源码层面，输出偏好**表格 / 矩阵**
- 关注 V / Nim / Zig / Raku 等语言实现的横向对比（尤其实现质量）
- **每次改动都要递增 `META6.json` 版本号**，遵循 semver
  （patch=修 bug / minor=新能力 / major=不兼容变更）
- 文档双语（Rakuish 暂未双语；raku-pm 有 `README.md` + `README.en.md`，
  改一份要检查另一份）
