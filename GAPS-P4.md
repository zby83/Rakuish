# GAPS-P4.md — 0.14.0 真实脚本压测与 bash 语法缺口清单

- 压测对象：Rakuish 0.14.0（commit c5d8196，t/ 48 个 .t / 2552 断言全绿）
- 压测日期：2026-11-03
- 复现工具：`tools/stress.sh`（v2）、`tools/bash-parity.sh`
- 复现命令：
  ```bash
  export PATH=/home/zby/.rakubrew/versions/moar-2026.09/install/bin:$PATH
  bash tools/stress.sh          # 10 个真实脚本
  bash tools/bash-parity.sh     # 20 条 bash 构造对拍
  ```

---

## 0. 结论摘要

1. **10 个真实脚本 0 个全绿**，且根因高度收敛：**10 个脚本全栽在同一个 bug 上——多行块内出现花括号**
   （字符串插值 `{...}`、哈希下标 `%h{...}`）。
2. 该 bug 有三种表现，最危险的是**静默终止**：`rc=0`、stdout 空、stderr 空，看起来像"成功"。
3. bash 兼容层（`!` 前缀）的**单行能力 20/20 与真 bash 对拍一致**，缺口不在"支持哪些语法"，而在**跨行结构**（if/then/fi、for/do/done、函数体、heredoc）。
4. 因此 P4 第一优先级**不是扩 bash 语法**，而是：**修 cell 切分器 + 禁止静默失败**（P4-1 / P4-2）。

---

## 1. 压测结果（tools/stress.sh v2）

v2 相对原 runner 增加两道"假通过"防线：`MINLINES`（行数下限）+ `REQUIRED`（终态标记）。

| 脚本 | rc | 行数 | 字节 | 判定 | 根因 |
|---|---|---|---|---|---|
| 01-disk-report | 0 | 23 | 1427 | 部分成功 | 尾部 `if @hot.elems { say "告警…{+@hot}…" }` 块被吞（无『告警/全部』行） |
| 02-log-cleanup | 0 | 0 | 0 | **静默终止** | 块内 `"line {$_}\n"` |
| 03-csv-summary | 1 | 1 | 28 | Missing block | 块内 `%by{@c[0]}` |
| 04-json-report | 1 | 3 | 85 | Missing block | 块内 `%per-svc{%b<svc>}` |
| 05-batch-rename | 0 | 2 | 62 | **静默终止** | 块内 `"{$i}.txt"` |
| 06-backup-rotate | 0 | 0 | 0 | **静默终止** | 块内插值 |
| 07-grep-replace | 0 | 0 | 0 | **静默终止** | 块内插值 |
| 08-port-audit | 1 | 0 | 0 | Missing block | `for $r.lines -> $l {` 体内花括号 |
| 09-env-guard | 0 | 7 | 241 | 退出码不符（期望 3） | `if @errors { ... }` 块后半段崩 |
| 10-pipeline-glue | 0 | 0 | 0 | **静默终止** | 块内插值 |

统计：真跑通 0 / 部分成功 1（01 尾部块被吞）/ 输出不全 1（09）/ 静默终止 5 / Missing block 3。

> 说明：这 10 个脚本刻意保持"真人会写的写法"（块内插值、哈希下标），**不为 bug 让路**。修完 P4-1 后用同一批脚本复测，才是有意义的回归基线。

---

## 2. 引擎缺口清单（按严重度）

### G1【P0】块内花括号破坏 cell —— 真实脚本 10/10 命中

最小复现：

```raku
# z1：块内字符串插值 → 静默终止（rc=0，无任何输出，连块后的 say 也不执行）
for 1..2 -> $i {
    say "v={$i}";
}
say 'Z1';

# z2：块内哈希下标 → 运行时错误
my %h;
for 1..2 -> $i {
    %h{$i} = $i * 10;
}
say 'Z2';

# z6：块内插值 + for 变量 → 静默终止
my @a = <x y>;
for @a -> $e {
    say "e={$e}";
}
```

对照组（全部正常）：

| 写法 | 结果 |
|---|---|
| 块内 `say "v=" ~ $i`（拼接，无花括号） | 正常 |
| 顶层 `my $s = "a-{1+1}"`（块外插值） | 正常 |
| `if %h.elems > 0 { ... }`（块内无花括号） | 正常 |
| `do for @a -> $e { "x-" ~ $e }`（单行块） | 正常 |
| `@rows.map({ $_.sum })`（顶层闭包） | 正常 |

成因推断：cell 完整性/切分按**花括号计数**判断，未区分「代码块 `{`」「字符串内插值 `{}`」「哈希下标 `%h{}`」，块内一出现花括号，cell 边界就判错——结局取决于切在哪儿：切坏了 → `Missing block`；切成空 cell → 静默跳过。

规避写法（当前可写脚本用）：

| 场景 | 不要写 | 改写成 |
|---|---|---|
| 块内拼字符串 | `"a-{$i}.log"` | `"a-" ~ $i ~ ".log"` |
| 块内写哈希 | `%h{$i} = $v` | `%h.push: $i => $v` |
| 块内读哈希 | `%h{$k}` | 块外先 `my $v = %h{$k}` 再进块 |
| 遍历哈希键 | `for %h.keys -> $k { ... }` | `my @k = %h.keys.sort; for @k -> $k { ... }` |

修复建议：
1. 判定 cell 完整性改用 `raku -c` 试编译（或至少做「字符串/注释/正则」状态机，跳过引号内、`#` 后的花括号）；
2. 补 3 条 .t 回归，直接落 z1 / z2 / z6 三个最小样例；
3. 修好后用 stress 10 个脚本原样复测。

### G2【P0】静默终止零诊断

`rc=0` + stdout 空 + stderr 空 = 用户完全无法感知脚本被吞掉。5 个脚本踩中，且 runner 若不查行数会全部误判为通过。
要求：解析不出可执行语句、或 cell 被判定不完整时，**必须报错并给行号**，禁止静默跳过。

### G3【P1】句级求值语义

`END` / `LEAVE` 在每个 cell 结束就触发（scripts 里已改成显式收尾）。建议脚本模式支持"整文件一次求值"，或提供 Rakuish 自己的 `on-exit` 钩子替代 `END`。

### G4【P1】跨 cell 声明

- 多行 `class` 定义跨 cell 失败（需单行写完）
- `use v6.d` 出现在非首句失败
- `MAIN` 未触发（脚本参数无法自动分发）
- `die` 输出带 REPL 装饰（`错误 · 运行时错误` 前缀、`提示: 错误只影响这一个 cell…`），脚本模式下应退回纯 stderr + 退出码

### G5【P1】shebang 未参与后端选择

`bin/rakuish x.sh`（`#!/bin/bash`）仍走 Raku 求值 → `Undeclared routines: echo`。
`Slow.rakumod` 里已有 shebang→后端 的规则，但 `bin/rakuish <file>` 路径没接上。
期望：`#!/bin/bash` 的 .sh 直接交给 bash 执行，`#!/usr/bin/env -S rakuish` 走脚本模式。

---

## 3. bash 兼容层对拍（tools/bash-parity.sh）

### 3.1 单行构造：20/20 与真 bash 一致

变量赋值与 `${x:-默认}`、`$( )` 命令替换、管道（sort/uniq/head）、重定向 `>` `>>` `<`、`for ... do ... done`（单行）、`while read ... done < f`（单行）、`[ ]` / `[[ ]]`、`case esac`（单行）、函数定义（单行）、`$(( ))` 算术、数组 `${arr[@]}`、花括号展开 `{a,b}.txt`、子 shell `( cd x && pwd )`、`xargs`、`export`（跨进程可见）、`set -e`、`local`、`$?`、`&&` / `||`。

### 3.2 跨行结构：4/4 失败（这是真正的 bash 缺口）

| 构造 | 跨行写法结果 | 现象 |
|---|---|---|
| `if ... then ... fi` | 失败 | 三行各自独立丢给 bash，`then` 行 exit 2，`fi` 行 exit 2，条件体被当独立命令执行 |
| `for ... do ... done` | 失败 | 循环变量在后续行丢失（`f=` 空） |
| 函数体 `f() { ... }` | 失败 | `{` 行 exit 2，调用行 exit 127 |
| heredoc `<<EOT ... EOT` | 失败 | 整段静默吞掉，无输出无报错 |

每条 `!` 行当前都是**独立一次 bash 调用**，所以跨行结构天然拼不起来。
建议 P4-3：`!` 行以 `then` / `do` / `{` / `<<X` 结尾时进入"收集模式"，直到匹配的 `fi` / `done` / `}` / `X`——交互式那边已有 heredoc 收集逻辑（`Loop.rakumod`），脚本模式复用即可。

### 3.3 顺带确认

- `!` 行内多条语句（`;` 串联）正常，所以**单行 bash 足以覆盖大部分日常脚本**，跨行属于体验缺口而非能力缺口。
- `!` 命令失败会 `exit N` 并打印〔…〕摘要，脚本整体 rc 跟随，语义正确。

---

## 4. P4 任务建议（按序，附验收）

| 序号 | 任务 | 验收标准 |
|---|---|---|
| P4-1 | 修 G1：cell 切分/完整性不受块内花括号影响 | z1/z2/z6 三个最小样例各 1 条 .t；stress 10 脚本原样复测 ≥ 8 全绿 |
| P4-2 | 修 G2：静默终止一律报错带行号 | 构造空 cell / 残块用例，断言 rc≠0 且含行号 |
| P4-3 | `!` 跨行块收集（if/for/while/函数/heredoc） | bash-parity 补 4 条跨行用例，一致数从 20 升到 24 |
| P4-4 | shebang 后端调度（`#!/bin/bash` → bash） | `bin/rakuish x.sh` 与直接 `bash x.sh` 输出一致 |
| P4-5 | 文档：脚本模式三条硬约束 + 本文档链接 | README「脚本模式」节补约束表；PLAN-C §9 记 P4 |

**判断依据**：P4-1/P4-2 是"能不不能用"的问题（影响 9/10 真实脚本），P4-3/P4-4 是"顺不顺手"的问题。先修正确性，再谈兼容面。

---

## 5. 本次新增/变更的工程件

- `tools/stress.sh` → v2：新增 `MINLINES` / `REQUIRED`，堵住"静默终止冒充通过"；每个脚本独立沙箱 `TMPDIR=$OUTDIR/sand/<脚本名>`（v2 初版里一句 `rm -rf /tmp/rk-stress-*` 会连自己的 OUTDIR 一起删掉，导致 10 个脚本全部"rc=1 + 0 行"的假失败，已修，别在循环里清通配目录）
- `tools/bash-parity.sh` → 新增：20 条 bash 构造（单行 + 片段）逐条与真 bash 对拍 rc + stdout
- `stress/*.rakuish` → 10 个真实脚本保持原写法，作为 P4-1 的复测基线（不改造成"能跑"的样子）
