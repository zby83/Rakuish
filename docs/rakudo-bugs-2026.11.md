# Rakudo 2026.11 问题记录（为提交 GitHub issue 准备）

> 状态：**待提交**（2026-12-15 记录于 Rakuish 项目，环境 Rakudo Star v2026.11 / MoarVM 2026.11）。
> 用途：供后续到 github.com/rakudo/rakudo 提交 issue 的素材。
> 来源：Rakuish REPL 项目的 Session 重构可行性实验（docs/design-session-composition.md §5）。

---

## Issue 1：RakuAST resolver 在方法体词法变量数量减少后崩溃

### 表现

编译含方法的模块时，RakuAST resolver 崩溃，非语法/类型错误：

```
Use of Nil in string context
  in any walk-scopes at src\Raku\ast\resolver.rakumod line 2381
===SORRY!===
Cannot unbox a type object (Nil) to a str.
```

- 报错无源码位置（不指向出错的行），`at -e:1` 或 `at <file>:1` 只是 use 起点；
- 发生在编译期（`raku -c`、`--target=parse`、`raku -e 'use ...'` 都会触发）；
- **不是语法错误**：删除崩溃触发代码后同一文件编译通过。

### 触发条件（实验确认）

| 操作 | 结果 |
|---|---|
| 方法体内删除大段代码（本案例：!eval-raku 内 105 行，词法变量 -12） | **崩溃** |
| 删段后补回同样数量的词法变量（`my @x;` 等占位） | 通过（**变量数量是关键，行数不是**） |
| 删段后补回同样行数的注释（105 行注释） | 仍崩溃 |
| 删除**整个方法**（1~9 个方法，文件从 2,663 → 2,182 行） | 通过（不影响其他方法体） |
| 删除方法 + 调用点改公开方法调用（2,125 行） | 通过（编译 + 运行） |

结论：崩溃与**单个方法体的词法作用域（声明变量数量）**相关，与文件行数、
方法总数无关。阈值（本案例）：方法体词法变量从 ~30 降到 ~20 触发；
补回 12 个变量（~22+）通过，补 10 个（~20）仍崩。

### 复现环境与最小化尝试

- 环境：Rakudo Star v2026.11（Windows），`raku -c` 编译一个 `unit class` 模块
- 最小复现**失败**：独立小文件（`class Foo { method m { ... } }`）删段不触发；
  需要特定模块组合（本案例 Session 组合了 12 个 role + `use Rakuish::DSL` 等）。
  怀疑与 `use` 的模块（尤其 DSL 内含方法内 `require`，见项目内已知 RakuAST
  require bug）或 role 组合的数量有关，但未能缩小。

### 建议 issue 内容

1. 复现文件：Rakuish 项目 `lib/Rakuish/REPL/Session.rakumod`（2,663 行版）在
   `!eval-raku` 方法内删除 prelude 段（`my @prelude;` 到 `~ $cell-code;` 之间 105 行）即崩；
2. 关键线索：崩溃触发 = 方法体词法变量数量减少（`walk-scopes` 遍历时 Nil）；
3. 期望行为：方法体变量数量不应影响 resolver 稳定性；
4. 附：`my constant` 在方法内、`method!xxx`（无空格）写法在该文件的其它实例。

---

## Issue 2（待确认）：unit class 顶层 sub 无法经 `::` 访问

### 表现

```raku
unit class Foo;
sub bar(--> Str) { 'x' }
```

外部 `Foo::bar()` → `Could not find symbol '&bar' in 'Foo'`（运行时）。

### 待确认

- Raku 语义上包级 sub 应可通过 `Foo::bar` 调用（或需 `&Foo::bar` / `is export`）；
- 若为设计行为（unit class 的 package 与 sub 符号表的边界），则不算 bug，仅记录；
- 若 Rakudo 其它版本可访问而 2026.11 不行，则为回归，值得提 issue。
- 本项目 workaround：改为方法（`method bar`），避开包级 sub。

---

## 附：项目内已知同族问题（供 issue 交叉引用）

- Rakuish::DSL 包内方法 `require` 触发 RakuAST 名字解析污染
  （`::` 根形式 / 裸名 / `::()` 字符串全中招；最小复现测不出，DSL 特有；
  同环境 Session 包内 require 正常）——2026.11 的另一个 resolver 问题。
