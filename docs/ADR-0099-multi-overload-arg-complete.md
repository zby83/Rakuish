# ADR-0099：多重载函数的参数补全候选签名池（P2 边界打磨只做 A）

- 日期：2026-12-27
- 版本：Rakuish 1.44.0
- 状态：Accepted（1.44.0）
- 关联：SPEC §3.139（V-449、V-450）；只演进 ADR-0098 中「参数补全只取首个 candidate 签名」一处取舍，不改写 ADR-0094 / ADR-0096 / ADR-0097 / ADR-0098 原文，也不改 SPEC §3.138 的 V-446…V-448 文本。

## 1. 背景与范围（用户明确只选 A）

1.43.0（ADR-0098）交付了普通函数参数补全（P2 第 5 项）、菜单签名列（第 6 项）与 `Ctrl-G`/`Alt-?` 显式签名提示（第 7 项），当时为了控制实现面，规定多重重载函数只取第一个非 `proto` 空壳 candidate 的 `.signature.gist`（`__rakuish-sig`）。这在真实 CORE 函数上暴露了两个手感断点：

- `substr` 的首候选是 `(str $s)`，只有 1 个位置参数：用户敲完 `substr("abc", ` 想补第二个参数时，参数位没有 `$f` 占位（实测 6 个候选里第 2、3 候选才有 `int $f` / `int $c`）。
- `open` 的首候选是 `("-", |c)`（位置参数被字符串字面量 `"-"` 占位，解析后位置参数表为空）：`open(` 在第 1 位置拿不到 `$path`。

本轮提出四项可选边界打磨，用户明确**只做 A**：

- **A（做）**：多重载函数的参数补全使用多候选签名池。
- **B（不做）**：`Ctrl-G` 提示条按光标位置高亮当前参数。
- **C（不做）**：`symbol-snapshot` item 增加 `sigs`、菜单名称后加 `(+N)` 重载计数、`Ctrl-G` 循环切换重载。
- **D（不做）**：参数候选上附带类型/默认值展示，也不按已输入实参类型推断重载。

因此本轮**不新增模块、不改 `META6.json` `provides`、不改协议（仍 v2、零新增 RPC op）、不改 `symbol-snapshot` 的 item 结构与 `sig` 值**，`Keymap.rakumod` 完全不动。

## 2. 设计

### 2.1 采集层：候选签名列表与首签名解耦但同源

`Session.rakumod` 的 `SYM-SIG-HELPER`（内层 EVAL 词法助手）拆成两个函数：

- `__rakuish-sig-list($o --> List)`：沿用原过滤规则（`candidates` 的 `.signature.gist.Str` 滤掉空串与 `'($, |)'`/`'(\x)'`/`'(|)'`，空则 CATCH 回退 `$o.signature.gist.Str`），再对每条做 `\s+` → 单空格、超 120 字符截断到 120、去空并 `.unique`，返回 `.List`。
- `__rakuish-sig($o --> Str)`：取 `__rakuish-sig-list` 的首元素（空表返回 `''`）。

因为 `.unique` 保持首次出现顺序，列表首元素与 1.43.0 的 `$t` 计算逐字节一致，所以 `%!sym-core-sig` / `%!use-sym-sig` 的值不变，`symbol-snapshot` 的 `sig`、菜单签名列和 `Ctrl-G` 提示条自动保持原样。

`!collect-core-syms` 与 `!collect-use-syms` 仍只在既有安全点（`warm-symbol-cache` / `symbol-snapshot` / `use` 成功收尾）执行，内层每行输出改为三列：

```
name \t sig \t sig0\x1esig1\x1e...
```

签名已经折叠过所有空白，内部不含 `\t` 与 `\n`；`\x1e`（记录分隔符 ASCII RS）不会出现在签名 gist 中。外层改 `split("\t", 3)`、`@p.elems >= 2 && @p[0].chars` 判有效，照旧写 `sig` 单串表，并按 `\x1e` 拆第 3 列写新增的私有属性 `%!sym-core-sigs` 与 `%!use-sym-sigs`（若遇到无第 3 列的行则回退为单签名列表）。`!collect-use-syms` 的 `$added` 计数口径不变。

### 2.2 引擎查找 `!sub-sigs-for`：与 `!sub-sig-for` 同序、只读内存

新增 `Session.!sub-sigs-for(Str $name --> List)`（私有方法，只读内存，零 EVAL、零内省、零 IO，不调用 `!collect-*`、不修改 `$!sym-gen`），遮蔽与穿透顺序与 `!sub-sig-for` 完全一致：

1. 倒序扫 `@.decls`，首个 `sub:` 冒号后等于 `$name` 的声明：用 `!decl-sub-sig($d<src>)` 词法截取签名，非空返回 `($sg,)`，空串返回 `().List`——**不穿透到 `use` 或 CORE**。
   - 为什么只给单签名列表：会话 `@.decls` 以 `sub:<name>` 为键做原位覆盖（`!put-decl`），prelude 也只重放 `@.decls` 里存的那一条；因此会话里跨格写两个 `multi sub f(...)` 本来就只有最后一条在后续格生效。若这里从源码之外拼凑多条 overload 给补全，反而会补出运行时并不存在的候选。会话补全如实对应最后一条声明，不伪造 overload。
2. 否则若 `%!use-sym-sig{$name}:exists` 且值非空：返回 `%!use-sym-sigs{$name}`（滤空），为空则回退 `($us,)`；若 `%!use-sym-sig{$name}` 为 `''`，与 `!sub-sig-for` 一样穿透到 CORE。
3. 否则若 `%!sym-core-sig{$name}:exists`：非空返回 `%!sym-core-sigs{$name}`（回退单签名），`''` 返回 `().List`。
4. 未命中返回 `().List`。

`!sub-sig-for` 与 `symbol-snapshot` 本身一行未改。

### 2.3 纯函数 `arg-completions`：位置取首个覆盖候选，具名取并集

`arg-completions` 签名变为 `(Str $line, Int $pos, &sig-of, :&sigs-of --> List)`（`parse-sig-params` / `call-context` / `sig-target-name` 不动）：

- **签名池来源**：传入 `:sigs-of` 时调一次 `(&sigs-of($callee))`（`try` 捕获异常，未定义结果按空表处理），滤掉非字符串/空串/不含 `(` 的项后 `.unique`；结果为空则回退原 `&sig-of($callee)` 单签名。`sigs-of` 有有效列表时不调 `&sig-of`。
- **位置占位只给一个**：第 `$idx` 个位置（`arg-index`，仍只数非具名段）的占位取 `@parsed` 中**第一个** `@pos.elems > $idx` 的候选签名的 `@pos[$idx]`。
  - 为什么不把所有 overload 的第 N 个位置参数名都塞进菜单：位置占位只是待用户覆盖的示意文本（`$s` / `$f`），同位置列多个不同重载的名字会产生一堆互相冲突的占位候选；确定性地取「第一个能覆盖该位的候选」既给出最贴近该位语义的参数名，又保持 Tab 行为干净（常常只有 1 个候选直接插入）。真正表达不同重载差异的**具名参数**才做并集。
- **具名取跨签名并集**：按 `@sigs` 顺序遍历各候选的 `named`，按参数名首次出现顺序合并去重（保留首次出现的 `cand` 形态），再排除 `%used` 中已写的具名。空参数位里位置占位在前、具名并集在后（`.unique.head(60)`）；`:` / `:!` 分支沿用 `.unique.sort`。
- **回退与等价性**：不传 `:sigs-of`、`sigs-of` 返回空表/垃圾/异常，或只返回 1 条签名时，输出与 1.43.0 逐字节一致。

### 2.4 接线

`Session::Completion.completions` 在原位置（`DslComplete` 之后、SQL/路径/名字之前）调用：

```raku
Rakuish::REPL::ArgComplete::arg-completions(
    $line, $pos, -> Str $n { self!sub-sig-for($n) },
    :sigs-of(-> Str $n { self!sub-sigs-for($n) }));
```

通过方法调用读取私有内存表（不触碰 `t/95` 禁止的 role 直读私有属性规则），`Session.rakumod` 总行数仍远低于 `< 2680` 冻结线。

## 3. 实测样本（Rakudo 2026.11）

- `substr` 过滤后共 6 条候选签名：
  `(str $s)`、`(str $s, int $f)`、`(str $s, int $f, int $c)`、`(\what --> Str:D)`、`(\what, \from --> Str:D)`、`(\what, \from, \chars --> Str:D)`。
  - `substr(` → `substr($s`
  - `substr("abc", ` → `substr("abc", $f`（首候选无第 2 位，跳到第 2 候选的 `int $f`）
  - `substr("abc", 1, ` → `substr("abc", 1, $c`（跳到第 3 候选的 `int $c`）
  - `symbol-snapshot` 里 `substr` 的 `sig` 仍为 `'(str $s)'`。
- `open` 候选为 `("-", |c)`、`($path, |c)`：`open(` 跳过前者空位置表，命中后者给 `open($path`。
- `map` 1 条候选 `(&code, +values)`：`map(` 仍给 `map(&code`；`from-json(` 仍给 `$text`、`:immutable`、`:allow-jsonc`。

## 4. 不做什么（边界汇总）

- 不做 B（提示条当前参数高亮）、C（`sigs` 入 snapshot item / 菜单 `(+N)` / `Ctrl-G` 循环重载）、D（候选显示类型/默认值或按实参类型筛选重载）。
- 不按已输入实参类型做重载分派推断（例如 `substr(123, ` 不会因为第一个实参是数字而过滤掉字符串候选）。
- 不展开 `*@rest` / `**%kw` / `|c` / `+vals` / `*:%opts` 吞参占位（沿用 ADR-0098）。
- 不改会话 `@.decls` 对 `sub:<name>` 的覆盖存储与跨格重放语义；不为跨格会话 `multi sub` 伪造 overload。
- 不新增 RPC op、不改协议版本（仍 v2）、不暴露多签名列表到 `symbols` 帧或父进程。

## 5. 验收

- 新增 `t/139-multi-sig-arg-complete.t`（平铺断言，无 `subtest`，`done-testing`）：
  - 纯函数：跨签名具名首现顺序合并与去重、已写 `:name` / `name=>` 排除且不占位置序号、位置跳过短签名取第一个覆盖候选、超位只给具名、`:` 与 `:!` 排序过滤、`sigs-of` 去重滤垃圾、空表/垃圾/Nil/抛异常回退 `&sig-of`、不传 `sigs-of` 旧三参调用兼容、单元素 `sigs-of` 与不传 `sigs-of` 在多组输入下逐字节一致、不接管边界（`!` 行/引号/`$var`/嵌套括号/已闭合括号）与 `List` 返回类型；
  - 引擎 CORE：冷实例未预热不瞎补且 `gen=0`、预热后 `substr` 三个位置与 `open(` / `map(` / `join(` 精确结果、`completions` 前后 `symbol-generation` 不变、`symbol-snapshot` item 键集合与 `substr` 首候选 `sig` 不变、会话 `sub substr` 遮蔽 CORE 多签名只给会话参数、跨格 `multi sub` 如实对应最后一条声明；
  - 引擎 `use`：运行时写临时模块（不进仓库 `lib`）含两个 `multi sub` 候选 `pick-item` 与同名 `join`，`use` 后立即多签名补全、`symbol-snapshot` 仍为单 `sig` 且 `source` 为 `use`、合法 Raku 语义下 `use` 导入的 `join` 遮蔽 CORE `join` 补全，`JSON::Fast` `from-json` 不回归（同词法域「会话 sub 与 use 导入同名」在 Raku 中恒为 `Redeclaration of symbol` 编译错误，故不把它当作可运行场景伪造测试）。
- 实测结果：`t/139` **67 条全绿**；35 个既有基线回归文件 **2450 条断言全绿**（与 ADR-0098 基线逐文件一致），含 `t/139` 共 36 文件 **2517 条全绿**（`rc` 均 0）；`t/51` 32 条守卫 `1.44.0` / 99 份 ADR 全绿；`Session.rakumod` **2397 行**（`< 2680`）；真 PTY 端到端 **15/15 场景全过、`exit` 码 0**（明细见 `CHANGELOG.md` `1.44.0`）。
