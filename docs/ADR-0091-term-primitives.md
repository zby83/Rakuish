# ADR-0091：两个终端小窗共用基元（`Rakuish::Term::Width` / `Rakuish::Term::Screen`）

- **日期**：2026-12-10
- **对象**：`main` @ 1.25.1
- **状态**：已实施（`Rakuish::Term::Width` / `Rakuish::Term::Screen`）
- **相关**：[ADR-0089](ADR-0089-seek-search.md)（`seek` 小窗 `Search::Panel`）、
  [ADR-0083](ADR-0083-anolis-tui.md)（Debug TUI `Debug::Frontend::Tui`）、
  [ADR-0081](ADR-0081-debugger.md)（调试前端 role）
- **影响条款**：V-424

## 1. 问题

`seek` 小窗（`Rakuish::Search::Panel`）与 Debug TUI（`Rakuish::Debug::Frontend::Tui`）
是两次独立实现，但有一批**逐字相同**的终端基元：

- `WIDE-RANGES` / `ZERO-RANGES` / `char-width`：两份完全一样的区间表与函数；
- `rows` / `cols` / `paint` / `out` / `reader` 属性与 TWEAK 里的 `term-size` 探测；
- 备用屏进出序列（`\e[?1049h` / `\e[?25l` / `\e[2J` 与
  `\e[0m\e[?25h\e[?1049l`）；
- 读一行 + EOF 归 `q` 的兜底。

`char-width` 在 `Data::Table` 与 `REPL::Keymap` 里还有各自的私有版本，同一套
Unicode 区间散落在四处。改一处区间（例如补一个宽字符 block）要记得改四遍。

## 2. 决定

### 2.1 抽出两个纯基元模块

**`Rakuish::Term::Width`**（纯函数，无 NativeCall、无 IO）：

| 导出 | 语义 |
|---|---|
| `char-width($g)` | 单字素簇列数：0 = 组合符 / 零宽，2 = 东亚宽字符，1 = 其余 |
| `clip-width($s, $w)` | 按显示列宽截断，不切开宽字符 |

**`Rakuish::Term::Screen`**（只返回 ANSI 字符串或读一行，不持有句柄、不探测终端）：

| 导出 | 语义 |
|---|---|
| `screen-enter` / `screen-leave` | 备用屏 + 光标显隐 + 清屏 / 复位 |
| `at($row, $col)` | 1 起的光标定位 |
| `erase-line` / `erase-down` | 擦到行尾 / 擦到屏末 |
| `read-line(:$reader, :$eof)` | 优先注入读行器，EOF 返回 `:$eof`（默认 `q`） |

两个模块都不 `use` `Rakuish::Sys::Term`：需要终端尺寸的调用方（两个窗口）本来
就自己 `use` 了；把 NativeCall 拖进「只要宽度」的场景没有收益。

### 2.2 只共享基元，不合并窗口类

两个窗口保留各自的类、排版与降级逻辑：

- **依赖不同**：Tui 用 Anolis 的 `Screen` / `Cell`（可选依赖，缺失回落
  `Frontend::Plain`）；Panel 的核心卖点是零依赖。
- **布局不同**：Tui 是四栏网格 + SGR 反显；Panel 是单列表按列宽截断。
- **状态模型不同**：Tui 消费 `%view`（`render-stop` / `render-output` / `note`）；
  Panel 消费 `query` / `mode` / `results`。

强行合并只会得到一堆 `if $mode` 分支，并让「零依赖小窗」被迫背 Anolis。

### 2.3 `Data::Table` / `REPL::Keymap` 保持不动

它们也有 `char-width`，但一个是表格对齐的私有方法、一个是行编辑器的字符推进，
改动面覆盖全部表格与补全测试，与本 ADR 的目标（两个小窗统一）不同。留待以后
单独评估；本次不扩大范围。

## 3. 备选方案与取舍

| 方案 | 否决理由 |
|---|---|
| 合成一个 `Rakuish::Tui` 窗口类 | Anolis 可选 vs 必须零依赖；四栏网格 vs 单列表；`%view` vs 查询，三处模型都不同 |
| 把基元塞进 `Rakuish::Sys::Term` | 该模块是平台探测（NativeCall），纯宽度函数塞进去会让「只要宽度」也拖 NativeCall |
| 让 Tui 也改成无 Anolis 的纯 ANSI | 等于重写四栏布局，且丢掉 Anolis 的网格能力，与 ADR-0083 冲突 |
| 把 `Data::Table` / `Keymap` 一并收编 | 影响面覆盖表格对齐与行编辑，属于另一个议题 |

## 4. 后果

- **正面**：约 80 行重复归零；宽字符区间与备用屏序列只有一个真值；新增
  `t/121` 25 条基元断言，两个消费者由原有 `t/119` / `t/112` 继续守住。
- **负面**：modules provides 94 → 96；两个新模块进入 `t/52` 裸加载清单。
- **不变**：窗口尺寸下限（Panel 40×8 / Tui 60×14）、降级行为、渲染文本、
  读行语义（EOF 均归 `q`）。

## 5. 验证

- `t/121`：宽度（ASCII / CJK / 组合符 / 零宽 / 截断边界）、备用屏序列、
  `at` / `erase-*`、读行（注入 reader、EOF 默认与自定义、非 Str 结果）。
- `t/119`：Panel 的离屏渲染、可用性判定、可调用输出、读行器，203 条不变。
- `t/112`：Tui 的视图模型与 `screen-text` 断言，37 条不变。
- `t/52`：96 个模块全部裸加载成功。
