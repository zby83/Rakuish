# ADR-0079：Ctrl-X 符号输入模式

- 状态：已实施（1.2.0 / V-383）
- 相关：ADR-0003（Vi/Helix 键位）、ADR-0034（补全手感与 provider）、
  ADR-0008（Ctrl-C 输入中断）
- 影响文件：`lib/Rakuish/REPL/UnicodeInput.rakumod`（新建）、
  `lib/Rakuish/REPL/Keymap.rakumod`、`lib/Rakuish/REPL/Session.rakumod`、
  `META6.json`、`t/104-unicode-input.t`、`t/05-repl-session.t`、`t/34-userland.t`

## 1. 背景

Raku 里写 `∈` / `∉` / `⊆` / `😄` 这些字符，输入法要么不存在（符号），
要么要切输入法来回找（emoji）。用户要的是一个**不离开键盘**的快捷入口，
并且范围明确：集合/逻辑运算符、数学/箭头/希腊字母、Emoji/表情。

三条候选路径：

1. `\名字` + Tab 展开 —— 与「输入反斜杠」冲突，且 Tab 在行编辑器里是
   `complete`，要额外抢键；
2. Ctrl-K digraph（Vim 风格）—— 只覆盖双字符组合，`notin` 这种名字表达不了；
3. 独立输入模式 —— 进入后整行变成「名字输入」，接受后回到原位置。

选 3。它是唯一能同时容纳「短名 `in`」与「长名 `notin`」、又不污染正常
输入的形态。

## 2. 交互契约

- `Ctrl-X`：暂存当前行与光标 → 缓冲区换成 `\` → 进入模式（提示行说明玩法）。
- 名字：可打印字符照常插入；Backspace / Delete / 左右 / Home / End 可用。
- `Enter` / `Tab`：接受。精确名优先，找不到再按小写试；未知名字**不报错**，
  恢复原行后原样插入 `\名字`。空名字等同取消。
- `Esc` / `Ctrl-C` / 再按 `Ctrl-X`：取消，原行原样恢复。
- 掩码输入（密码）拒绝进入。
- 模式不跨行：`prompt` 与 `make-cli` 开头都重置状态。

## 3. 为什么不能照直觉实现

三个坑都在依赖的 `Terminal::LineEditor` 里：

1. **Enter / Tab 是 special action**：`read-input` 直接处理 `complete` /
   `finish`，根本不经过 `do-edit`。所以「接受」不能靠 `do-edit` 拦截，
   必须在 `decode-keyname` 里把键名改写成我们自己绑定的动作名。
2. **缓冲区替换会把光标扔到行尾**：`buffer.replace(0, len, saved)` 之后
   光标在末尾。原光标位置必须在替换**之前**保存，恢复后用
   `insert-cursor.move-to($pos)` 放回去。
3. **模式内不能放行方向键/历史键**：它们会触发 `replace-input-field`，
   把模式字段整个换掉，状态与画面立刻不一致。`decode-keyname` 对这类
   已定义键返回未绑定的 `'ignore'`，`read-input` 会静默丢弃。

另外，`edit-*` 动作只能返回 `Bool`，装不下提示行与重画，所以进入模式像
候选菜单一样在 `do-edit` 层拦截，返回整段输出。

## 4. 符号表

独立模块 `Rakuish::REPL::UnicodeInput`，导出：

- `%SYMBOLS`：名字 → 单字符（128 条）；
- `symbol-char($name)`：`trim`、去前导 `\`、精确匹配、小写回退、未知空串；
- `symbol-names()`：排序后的名字清单（文档/菜单/测试共用一份）。

范围是产品决策：**不做**任意十六进制码位输入，也不做 `\名字` + Tab。
后者若需要，应另立入口，而不是把两种语法塞进同一个模式。

## 5. 键位与回退

- 新增绑定三项：`Ctrl-X → unicode-input`、`unicode-accept`、
  `unicode-cancel`；后两者只由 `decode-keyname` 改写产生，用户直接敲不到。
- 绑定前用 `input-class.^can('edit-unicode-input')` 判断：行编辑器子类构造
  失败、回退到原生 `CLIInput` 时这些 `edit-*` 不存在，`bind-key` 会被
  `ensure-valid-keymap-action` 拒掉，所以静默跳过。
- Vi/Helix 子类的 `decode-keyname` 在模式内先 `callsame()`，不让模态逻辑
  抢走按键。

## 6. 测试

`t/104-unicode-input.t`：符号表（精确/小写回退/前导反斜杠/未知）、进入与
接受（行尾、行中光标恢复）、未知名字字面量、空名字、取消、掩码拒绝、
`decode-keyname` 的 Enter/Tab/Esc/Ctrl-C/Ctrl-X/Backspace/可打印字符映射、
`make-cli` 重置。`t/05` 与 `t/34` 的按键表计数 9 → 10。
