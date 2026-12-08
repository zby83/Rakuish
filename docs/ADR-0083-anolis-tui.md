# ADR-0083：debug 的 Anolis 分屏 TUI（Screen / Cell 网格 + 自绘布局）

- **日期**：2026-12-09
- **对象**：`main` @ 1.18.0
- **状态**：已实施
- **输入**：兑现 ADR-0081 / `DESIGN-DEBUGGER.md` M4 的 Anolis 前端；硬约束是「只换渲染、不改调试语义」
- **完整设计**：[`DESIGN-DEBUGGER.md`](DESIGN-DEBUGGER.md) §4.3（前端抽象）与 §8（里程碑 M4）
- **相关**：[ADR-0081](ADR-0081-debugger.md)（单步调试）、
  [ADR-0067](ADR-0067-session-command-table.md)（会话命令表）、
  [ADR-0071](ADR-0071-session-split-freeze.md)（拆分冻结）
- **影响条款**：V-409

## 1. 问题

ADR-0081 交付了 Plain 前端：`(dbg)` 提示符 + 逐条打印的源码窗口、断点、栈与
词法变量。正确性有保障，但每执行一条命令就整屏滚动一次，源码与变量无法同时
看见。设计稿预留了 M4：用 Anolis 做左源码 / 右状态 / 底部输出的分屏界面。

落笔前实测 Anolis 1.1.0 的真实形态与设计假设有偏差：

- Anolis 提供的是**终端模拟器**能力：`Anolis::Screen`（`has @.grid is rw`）与
  `Anolis::Cell`（`char` / `sgr`），即一块可寻址的字符网格；
- **没有 widget / 布局 / 输入框层**，也没有 `anolis` 可执行入口。

于是「用 Anolis 的现成组件搭布局」不可行，必须自己排版与绘制。

## 2. 决定

**用 Anolis 的 `Screen` / `Cell` 作为网格与单元格模型，布局与 ANSI 绘制由
`Frontend::Tui` 自己完成；Plain 仍是参考实现与降级路径。**

1. **只换渲染**：`Tui` 实现同一个 `Rakuish::Debug::Frontend` role
   （`read-command` / `render-stop` / `render-output` / `note`），
   `Debug::Session` 的状态机、断点表、命令解释一行不改。
2. **视图模型由 Session 提供**：`render-stop` 的 `%view` 在原有字段外增加
   `script` / `breakpoints` / `frames` / `locals` / `locals-loaded`。
   Plain 忽略这些键；Tui 直接消费。`locals` 只在 `$!lex-loaded` 时生成，
   **不额外发协议请求**。
3. **布局自绘**：行 0 头部（`debug · file:line · 线程 N · 命中原因`），
   左栏源码（当前行 `>` + 反显），右栏断点 / 调用栈 / 变量，底部程序输出、
   状态提示与 `(dbg)` 输入行；分隔线用 `─` / `│`。
4. **Anolis 可选**：构造 `Tui` 不 `use Anolis`，只在 `available` 时
   `require`；从 `require` 返回值取包（`$mod.WHO<Cell>`），因为块级
   `require` 只做词法加载，`::('Anolis::Cell')` 在模块方法里解析不到。
5. **降级是正常路径**：缺 Anolis、非控制台或终端小于 60×14 时，
   `Session::Debug` 选 `Frontend::Plain`，并 `note` 一句原因与
   `zef install Anolis`。降级不影响任何调试命令。
6. **输入仍是逐行**：`read-command` 复用注入的 `reader`（REPL 的
   `read-line`），不接管按键、不引入第二事件源；`(dbg)` 行只负责重定位光标。
7. **收尾**：首次绘制进 alt-screen 并隐藏光标，`teardown` 恢复；两者都在
   `Session::Debug` 的 `LEAVE` 里兜底。

## 3. 模块划分

```text
Rakuish::Debug::Frontend          role：read-command / render-stop / render-output / note
      ├─ Frontend::Plain          stdin/stdout，参考实现与降级路径
      └─ Frontend::Tui            Anolis Screen / Cell 网格 + 自绘布局 + ANSI 绘制
```

- `Tui` 只依赖 `Rakuish::Debug::Frontend` 与 `Rakuish::Sys::Term`；
  终端尺寸与「是否控制台」来自 `term-size` / `stdout-is-console`。
- 双宽字符按 2 格占位、组合符按 0 格跳过；右栏与整行补齐按显示宽度算，
  避免中文把边框挤歪。
- `screen-text` 返回纯文本网格，供离线测试断言布局，不做 ANSI 快照。

## 4. 关键边界

- **不碰主进程与引擎**：与 ADR-0081 相同，debuggee 是独立进程；TUI 只是父
  进程里的一块终端画布。
- **不改协议**：`locals` 的展开仍走既有的 `lexicals` / `decontainerize`，
  且只在用户按 `l` 之后才请求。
- **不写 `Out[n]` / history / cell**：整条 `debug` 命令仍由
  `!mark-recorded` 回滚记账。
- **不以 ANSI 快照做回归**：测试断言 `screen-text` 的文本内容（头部、
  当前行标记、断点、栈、变量、输出、提示、`(dbg)`），渲染差异由真实终端
  人工验收。
- **终端过小不硬画**：低于 60×14 直接走 Plain，避免半屏残画。

## 5. 不做的事

- 不实现 Anolis 的 widget / 布局层（上游没有，本版也不自建通用组件库）。
- 不做按键级交互（方向键滚动源码、鼠标、面板焦点）；输入仍是一行一条命令。
- 不做 ANSI 快照测试或截图回归。
- 不改 Plain 的输出格式；Plain 的文本断言仍是调试语义的第一道防线。
- 不在 TUI 里做程序 stdin 复用（与 ADR-0081 §6 的边界一致）。

## 6. 验证

- 离线：`t/112-debugger.t` 场景 4 用 `:rows(16) :cols(80) :paint(False)`
  断言 Tui 的可用性、头部、源码与当前行、断点 / 栈 / 变量区、`(dbg)`、
  程序输出、状态提示与 `read-command`；缺 Anolis 时整段 skip。
- 兼容：场景 1–3 仍全部驱动 `Frontend::Plain`，证明调试语义没有跟着 TUI 走。
- 降级：`Session::Debug` 先问 `Tui.usable`，不可用即构造 Plain 并输出原因。
- 结构：`META6.json` provides 登记 `Rakuish::Debug::Frontend::Tui`；`t/51`
  的 provides / 版本文档守卫全绿。

## 7. 代价

- `Anolis` 是**可选运行时依赖**，不进 `META6.json` 的 `depends`；不装就只有
  Plain，功能不缺。
- 布局代码是本项目自有的（约 340 行），后续若要复用需先抽出网格工具；
  本版不为假想需求提前抽象。
- 终端差异（Windows 控制台、字体宽度）仍可能让分屏不好看；这是显示层问题，
  不影响调试正确性，必要时卸载 Anolis 即回到 Plain。
