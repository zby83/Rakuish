# ADR-0100：提示条当前参数高亮、多重载展示/循环与参数类型默认值（P2 B/C/D）

- 日期：2026-12-27
- 版本：Rakuish 1.45.0
- 状态：Accepted（1.45.0）
- 关联：SPEC §3.140（V-451…V-454）；补齐 ADR-0099 中用户当时未选做的 B/C/D，不改写 ADR-0098 / ADR-0099 原文，也不改 SPEC §3.138 / §3.139 的既有条款文本（仅在本节及 ADR-0100 中演进其适用范围）。

## 1. 背景与范围

1.44.0（ADR-0099）交付了 P2 边界打磨的 A（多重载参数补全），当时把候选签名列表只保存在引擎内存里（`%!sym-core-sigs` / `%!use-sym-sigs`），`symbol-snapshot` 只暴露首候选 `sig`，因此菜单签名列、`Ctrl-G` 提示条仍只显示首候选，且提示条不做当前参数定位与重载循环、参数候选也不显示类型/默认值。

用户在本轮明确选择「先补 P2 剩余 B/C/D」：

- **B（做）**：`Ctrl-G` / `Alt-?` 提示条高亮光标所在的当前参数（按位置序号或已输入 `:name` 段定位）。
- **C（做）**：`symbol-snapshot` items 增加 `sigs` 候选签名列表；菜单签名列对多重载函数标 `(+N)`；多重载函数连续按 `Ctrl-G` 循环切换重载（单签名保持开关语义）。
- **D（做）**：参数补全候选在菜单右侧详情列显示类型/默认值，插入串保持纯 `$x` / `:name` 不变。

仍然**不做**的事：

- 不按已输入实参的类型自动筛选/分派重载（例如 `substr(123, ` 不会因此隐藏字符串候选）；
- 不展开 `*@rest` / `**%kw` / `|c` / `+vals` / `*:%opts` 吞参占位；
- 不新增模块（`META6.json` `provides` 不变）、不新增 RPC op、协议版本仍为 `v2`、按键热路径零 EVAL/内省/IO/RPC；
- 不改动会话 `@.decls` 对 `sub:<name>` 的覆盖与跨格重放语义（会话 `sub` 不伪造 overload）。

## 2. 设计

### 2.1 C 协议面最小增量：`symbol-snapshot` items 新增 `sigs`

`Session.symbol-snapshot` 返回的每个 item 键集合由 `kind,name,sig,source` 扩展为 `kind,name,sig,sigs,source`（排序后字符串）：

- `sig`：保持 1.43.0 / 1.44.0 原值（首个有效候选签名 gist），逐字节不变；
- `sigs`：字符串 `List`（JSON 编码为数组）——
  - CORE：`%!sym-core-sigs{$n}` 滤空后的列表，空且 `sig` 非空时回退 `($sig,)`；
  - `use`：`%!use-sym-sigs{$n}` 同样处理回退；
  - 会话 `sub`：`($sg,)` 或 `().List`（单签名，不伪造 overload）；
  - `type`：`().List`；
- `$!sym-fp` 指纹追加各 item 的 `sigs.join("\x1e")`，使候选列表变化也驱动 `$!sym-gen` 递增；`gen` 未变时 `Server` 回空 `items` 的增量语义（V-444）不变。

因为 `Server` 直接把 `items` 交给 `JSON::Fast` 编码，`Eval::Client.request` 解码后经 `Proxy.symbol-snapshot` 原样透传，`CLI.sync-symbols` 传给 `Keymap.set-symbol-table`，`sigs` 数组可无损走既有 `symbols` 帧 JSON 往返，**协议仍为 v2、无新 op**。

父侧 `Keymap` 新增 `%SYM-SIGS-LIST` 与导出纯函数 `symbol-sigs(Str $name --> List)`：

- `set-symbol-table` 对每个有效 item 读取 `<sigs>`（滤空非字符串项）；若缺失或为空且 `<sig>` 非空，回退单元素列表 `($sig,)`——`t/138` 等直接构造不带 `sigs` 键的 Hash 的旧测试零改动通过；
- 缓存替换指纹加入 `sigs.join("\x1e")`，即使 `<sig>` 不变、仅 `<sigs>` 变化也会重建父侧三张表（`%SYM-KINDS`、`%SYM-SIGS`、`%SYM-SIGS-LIST`）。

### 2.2 ArgComplete 参数元数据与定位纯函数（V-451）

新增三个导出纯函数（零 EVAL、零内省、零 IO、零 RPC），不改 `arg-completions` / `parse-sig-params` / `parse-segment`：

1. `param-segments-info(Str $sig --> List)`：
   - 先用 `$sig.subst(/\s+/, ' ', :g).subst(:g, /<:Cc>/, '').trim` 归一化签名串（与 `Keymap` 画提示条用的归一化表达式完全相同，保证高亮偏移与屏幕文本逐字符对齐）；
   - 截取首个 `(` 到配对 `)` 的内部文本（跳过引号转义、跟踪 `()` 深度），再在顶层逗号切分前按顶层 `-->` 截去返回类型（默认值括号/引号里的 `-->` 不算）；
   - 对每个顶层逗号段（跳过 `,` 在引号或 `()[]{}` 深度内的情况）调用既有 `parse-segment` 判定，跳过无法识别的段与 `slurpy` 吞参段，使输出顺序与 `parse-sig-params` 的位置/具名序号一致；
   - 每项返回 `%(start, end, named, bare, cand, type, default, detail)`：
     - `start` / `end`：`「类型 + 参数名」`在归一化签名串里的半开区间（`start` 为段首非空白绝对偏移，`end` 为参数 token 末尾，不含 `= 默认值`）；
     - `type`：参数标记前段首类型串（如 `Int`、`Bool`，无类型为 `''`）；
     - `default`：参数 token 之后顶层 `=`（排除 `==` / `=>` / `:=` / `!=` / `<=` / `>=` / `=~` 等）右侧表达式，截断到 ≤32 字符（超长尾部 `...`）；
     - `detail`：类型+默认值 → `"$type = $default"`；仅类型 → `$type`；仅默认值 → `"= $default"`；都无 → `''`；总长限 ≤40 字符。
2. `active-param-span(Str $sig, Int $arg-index, Str $seg --> List)`：
   - 若 `$seg` 以 `:` 开头：剥掉前导 `:` 与可选 `!` 取名字部分（正则用与仓库一致的交替写法 `^ ':' '!'? ([ \w | '-' ]*)`，注意 Raku 的 `[...]` 是非捕获分组而非字符类），在具名参数里先精确匹配 `bare eq $nm`、再前缀匹配 `bare.starts-with($nm)`；`: `空名或找不到具名参数时返回 `().List`（**不**回退高亮位置参数，避免误导）；
   - 否则按非具名位置序号 `$arg-index` 取位置参数列表的第 `idx` 个（`0 <= idx < elems`），越界返回 `().List`；
   - 命中返回 `(start, end).List`。
3. `param-candidate-detail(Str $raw, :&sigs-of --> Str)`：
   - 排除空串、尾随空白、`!` 开头、不含 `(` 或未注入 `&sigs-of` 的候选；
   - 用 `call-context` 定位被调函数与当前 `seg`，仅当 `seg` 严格匹配具名占位 `^ ':' '!'? [ \w | '-' ]+ $` 或位置占位 `^ [ '$' | '@' | '%' | '&' ] [ \w | '-' ]+ $` 时继续；
   - `try { &sigs-of($callee) }` 取签名列表（异常/未定义按空处理），对每个签名用 `param-segments-info` 按 `bare`（具名，剥 `:!`）或 `cand`（位置）匹配，返回首个非空 `detail`，都没有则返回 `''`。

### 2.3 Keymap 显示层：`( +N )`、当前参数黄色高亮与 `Ctrl-G` 循环（V-452、V-453、V-454）

- **`candidate-sig`（C 菜单角标）**：原返回的归一化签名前，若 `symbol-sigs($w).elems > 1` 拼前缀 `'(+' ~ (elems - 1) ~ ') '`（N = 额外重载数），否则原样返回。放前缀是因为菜单签名右列上限约几十列宽、尾部 `(+N)` 会被 `fit-width` 截掉；放最前同时避开 `t/138` 单签名断言（`elems == 1` 时输出与 1.43.0 逐字节一致）。
- **`signature-hint-detail` / `signature-hint`**：
  - `signature-hint-detail(Str $line, Int $pos, Int :$overload = 0, :&sigs-of, :&sig-of --> Hash)` 返回 `%(text, start, end, index, count)`（无签名时 `text=''`、`start=end=-1`、`index=0`、`count=0`）：
    - 签名来源：传 `:&sigs-of` 用 `try &sigs-of($name)`；只传 `:&sig-of` 时只用该单签名（保持旧注入测试与 `signature-hint` 语义）；都没传读 `symbol-sigs($name)`。结果按 `clean` 归一化滤非空并 `.unique`；仍为空时回退 `&sig-of`（若传）或 `symbol-sig`；
    - `count = @sigs.elems`，`index = ($overload % $count + $count) % $count`（非负模），`text = "$name $clean"`，`count > 1` 时末尾附 `' (' ~ (index + 1) ~ '/' ~ count ~ ')'`；
    - 当 `call-context($line.substr(0, $pos))` 的 `callee` 等于 `$name` 时，调 `active-param-span($clean, arg-index, seg)`，把区间平移 `$name.chars + 1` 映射到 `text` 坐标，否则 `-1/-1`。
  - `signature-hint($line, $pos, :&sig-of)` 薄包装为 `signature-hint-detail($line, $pos, :&sig-of)<text>`，单签名纯文本与 1.43.0 一致。
- **`candidate-param-detail` 与 `!menu-lines`（D）**：`candidate-param-detail($raw)` 委托 `ArgComplete.param-candidate-detail`，其 `:sigs-of` 仅在 `(%SYM-KINDS{$n} // '') eq 'sub'` 时返回 `symbol-sigs($n)`（排除 `type`、命令等）。`!menu-lines` 在 `$two-col` 且 `candidate-sig` 为空时回退取 `candidate-param-detail` 画右侧灰列；`@items`（插入串）完全不变，所有行仍 `fit-width` 保证行宽 `<= $term`。
- **提示条高亮与循环状态机（`!sig-help-string` / `!hint-draw-line` / `!hint-clear-cursor`）**：
  - 新增模块级 `$SIG-HINT-KEY`（`$line ~ "\x0" ~ $pos`）与 `$SIG-HINT-OVERLOAD`（当前重载下标），在 `!hint-clear-cursor`、空提示绘制与 `make-cli` 时一并重置为 `''` / `0`；
  - `!sig-help-string` 在调 `!hint-clear-cursor` 之前先把 `$was-open`、`$old-key`、`$old-idx` 存入局部变量（若菜单开着则 `$was-open` 视为 False）。先取 `overload(0)` 探测结果：
    - 无签名 → 画空提示（收起）；
    - `$was-open && $old-key eq $key`（同位置连续按）：`count <= 1` 画空提示收起（单签名开关语义同 1.43.0）；`count > 1` 取 `($old-idx + 1) % $count` 画下一重载；
    - 否则（首次按或位置/内容已变）画第 1 条重载；
    - 非空画出后再写入 `$SIG-HINT-KEY` 与 `$SIG-HINT-OVERLOAD`（覆盖 `!hint-clear-cursor` 的清空）。
  - `!hint-draw-line(Str $hint, Int $s = -1, Int $e = -1)`：**先对纯文本 `$h = self!fit-width($hint, ...)` 截断**，再在 `$s >= 0 && $e > $s && $s < $h.chars` 时把 `$h` 拆成灰 / 黄（`%CLR<yellow>`）/ 灰三段拼 `%CLR<reset>`，后接原 `"\r\n" ~ $PROMPT ~ self.refresh-string(True)`。因为色码只在截断后拼接，显示宽度与行数账本完全不受 ANSI 影响，`strip-ansi` 后与纯文本提示一致；其他按键仍在 `do-edit` 入口先走 `!hint-clear-cursor` 收掉提示条（重置循环游标）再执行原动作。

## 3. 兼容性与契约演进

- `t/138`（91 条）与 `t/139`（68 条，除键集合断言更新外原断言不动）在 1.45.0 下原样全绿。
- `t/139` 第 131–132 行断言在 1.44.0 写的是「item 键恰为 `kind,name,sig,source`、不新增 `sigs` 键」，这是 ADR-0099「只做 A」的范围约束；1.45.0 按用户选择实现 C 项，把该断言更新为 `kind,name,sig,sigs,source` 并补充 `sigs` 列表断言，历史 ADR-0099 与 CHANGELOG 1.44.0 原文不改。
- ADR-0099「不暴露多签名列表到 `symbols` 帧」在 1.45.0 演进为「`symbols` 帧 items 增加可选消费语义的 `sigs` 列表字段」：新增字段不破坏只读 `name/kind/sig/source` 的旧消费方（`check-frame` 对 `symbols` 只校验必填 `gen`/`items`，不限制 item 内部额外键），协议号仍为 `2`。

## 4. 验收

- 新增 `t/140-param-hint-overload-detail.t`（平铺断言、无 `subtest`、`done-testing`）覆盖：参数元数据与偏移（含多空白归一化、引号默认逗号、`-->` 截断、吞参跳过、长默认截断）、`active-param-span` 位置/具名精确/前缀/`!` 边界、 `param-candidate-detail` 候选过滤与异常兜底、`symbol-snapshot` `sigs` 契约与跨进程序列化与零按键内省、父侧 `symbol-sigs` 回退与指纹、`candidate-sig` `(+N)` 前缀与菜单绘制不污染插入串、参数候选详情列绘制与插入纯候选、`signature-hint-detail` 区间与 `Ctrl-G` 多重载 `(1/3)`→`(2/3)`→`(3/3)`→`(1/3)` 循环、换行/敲字重置循环、具名 `:b` 随重载匹配高亮、单签名开关语义、菜单互斥行数账本。
- 实测数字与真 PTY 结果见 `CHANGELOG.md` `1.45.0` 一节。
