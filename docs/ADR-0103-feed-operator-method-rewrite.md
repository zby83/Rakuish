# ADR-0103：feed 链末尾 `routine.method` 改写（`==>` 右端例程调用约束）

- 日期：2026-12-28
- 版本：Rakuish 1.48.0
- 状态：Accepted（1.48.0）
- 关联：SPEC §3.143（V-460）；演进 ADR-0026（结构化管道 §2.1 已写明「`==>` 右端必须是例程调用，feed 之后仍要回到方法链」）——本文不改那条边界本身（`==> .table` 仍不合法），只把「右端是例程名 + 方法调用」这一**用户几乎总是想表达**的形态接住。

## 1. 背景

用户现场（REPL）：

```text
❯ ls('.') ==> grep(*.extension eq 'raku') ==> sort.say
错误: 编译错误: Only routine calls or variables that can '.append' may appear
on either side of feed operators.（第 1 格）
```

用户的意图是「喂进 `sort` 后再对结果调 `.say`」，写成了 `... ==> sort.say`。
Raku 的 feed 运算符 `==>` 右端只接受**例程调用**（`sort()` / `sort`）或**可 `.append`
的变量**（`@a`），而 `sort.say` 是对 `sort` 例程对象调 `.say` —— 不是例程调用，
编译直接拒绝。ADR-0026 已记录这条边界，但当时只要求「feed 之后回到方法链」，
没有处理「feed 的最后一个右端就是 `routine.method`」这个高频误写。

实测确认（Rakudo 2026.11）：

- `(3,1,2) ==> sort.say` → 编译错误（同上）；
- `(3,1,2) ==> sort` → 合法（裸例程名是例程调用）；
- `((3,1,2) ==> sort).say` → 合法，输出 `(1 2 3)`；
- `(1,3,2) ==> sort().say` → 编译错误；`((1,3,2) ==> sort()).say` → 合法。

## 2. 决策

在 **`Parse.rewrite-feed-method($src)`**（纯函数，无状态）里做一次源码级改写，
接入 `Session.!eval-raku` 的 EVAL 前：

- 形态：最后一个顶层 `==>` 的右端是 `裸例程名 + .方法`（`sort.say` / `sort(...).say` /
  `grep(...).say` / `foo.bar.baz`），且前面没有顶层分号或裸 `=`。
- 改写：`A ==> B ==> routine.method` → `(A ==> B ==> routine).method`
  （整条链括起来、方法挂到链的结果上；feed 链左到右传递，括号包裹不改变语义）。
- 不动：右端是变量方法（`@x.push`）、右端就是例程调用（`sort()`，本就合法）、
  `<==`（反向 feed）、`==> .table`（右端就是方法本身，保持文档边界）、
  顶层分号 / 赋值前缀（整格括起来会改变语句结构）、heredoc 内容、字符串注释内的 `==>`。

### 2.1 为什么只改「最后一个顶层 `==>`」

feed 链 `A ==> B ==> C` 里只有最后一个右端能是「裸例程名 + 方法」这种想被调用的
形态；中间右端（`grep(...)`）是完整例程调用，本就合法。改写只瞄准最后一个。

### 2.2 为什么保留 `==> .table` 不合法

ADR-0026 §2.1 与 MANUAL 明确写「`... ==> .table` 不合法（右边必须是例程调用）」。
`==> .table` 的右端是**方法本身**（隐式调用者），不是「例程名 + 方法」，语义模糊
（是把流喂给 `.table` 还是对结果调 `.table`？），保持原边界、不改 ADR-0026 原文。

### 2.3 错误提示

改写没接住的形态（`==> @x.push`、赋值前缀、`==> .table`）仍会报同一句英文编译错误，
Session 在错误文本里附一条可操作提示（指向 `(ls('.') ==> ... ==> sort()).say` 的括法）。

## 3. 验收

- 新增 `t/145-feed-operator.t`（平铺断言、`done-testing`）28 条：
  现场形态（含真实 `ls/grep/sort` 串联、排序断言）、带参数例程调用、已有括号的 `sort()`、
  多方法链（`sort.join(',')`）、不改写形态（赋值前缀 / 变量方法 / 顶层分号 /
  右端本就是例程调用）、`==> .table` 保持文档边界、字符串与 heredoc 内的 `==>` 不受改写、
  错误提示。
- 回归：`t/05-repl-session.t`（165 条）、`t/82-errors-recall.t`（88 条）、
  `t/51-meta-provides.t` 全绿（版本 `1.48.0`、ADR 共 **103** 份全部一致）；
  `t/52-load-all-modules.t` 不变（109 条，未新增模块）。
- 未改模块清单：仅改 `lib/Rakuish/REPL/Parse.rakumod`、`lib/Rakuish/REPL/Session.rakumod`、
  版本常量 + 文档/守卫；`lib/` `.rakumod` 文件数与 `META6.json provides` 条目不变（108 个模块）。
