# ADR-0090：搜索后端角色化（Backend role + `rak` 模块后端）

- **日期**：2026-12-10
- **对象**：`main` @ 1.25.0
- **状态**：已实施（`Rakuish::Search::Backend` / `Search::Builtin` / `Search::Ripgrep` / `Search::Rak`）
- **相关**：[ADR-0089](ADR-0089-seek-search.md)（本 ADR 取代其「后端写死在 `search()`」一节）、
  [ADR-0087](ADR-0087-rak-search.md)（历史：早期 `rak` 搜索）、
  [ADR-0086](ADR-0086-pluggable-features.md)（功能包注册表）
- **影响条款**：V-423

## 1. 问题

1.24.0 的 `seek` 只有两个后端，且选择逻辑写死在 `search()` 里：

- `auto` 只会在 `rg` 与内置之间二选一，`detect-engine()` 只有两个返回值；
- 想加第三个后端只能继续在 `search()` 里堆 `if`；
- 用户明确要求接入 zef:lizmat 的 `rak` 模块（`App::Rak` 的搜索内核，纯 Raku，
  与内置引擎的结果形状最接近），并希望后端可以是「任何实现这套 API 的程序」。

## 2. 决定

### 2.1 后端接口：`role Rakuish::Search::Backend`

四个方法，语义固定：

| 方法 | 含义 |
|---|---|
| `name` | 引擎名（`builtin` / `rg` / `rak`），用于 `--engine` 与面板标签 |
| `available` | 当前机器能不能用（可选依赖 / 可执行文件） |
| `supports(%spec)` | 能不能表达这组过滤条件 |
| `search($root, %spec)` | 返回 `List of Hash`（`path` / `line` / `text`）；`Any` = 失败或放弃 |

`Rakuish::Search` 仍是门面（查询模型 + `%spec` 归一化 + 后端选择），后端模块
一律**运行时 `require`**，门面不 `use` 它们 —— 装没装 ripgrep / rak 都不影响
`Rakuish::Search` 被加载（`t/52` 的裸加载约束）。

### 2.2 三个实现

- `Search::Builtin`：包一层现有的 `find-text` / `find-files`，行为零变化；
- `Search::Ripgrep`：`available` 看 PATH / `RAKUISH_SEEK_RG`，`supports` 只认
  内容搜索（纯文件名查询回落内置），实际调用仍是 `rg-find`；
- `Search::Rak`：`rak` 模块后端，见 2.3。

### 2.3 `rak` 模块后端

`rak` 是模块不是可执行文件（`App::Rak` / `App::Rak::Complete` 才是 CLI）。
它提供 `rak(&pattern, *%args) -> Rak`，`.result` 是「源 → 行号 => 文本」的
惰性 `Seq`，与 `seek` 的行记录模型几乎一一对应。

- **载入**：`Rakuish::Search::Rak` 不得在编译期 `use rak` —— 那会让 `rak` 变成
  安装期的硬依赖（zef 预编译所有模块）。改为一次性
  `EVAL 'use rak; sub (&pattern, *%args) { rak(&pattern, |%args) }'`，结果缓存；
  `available` 就是「这次 EVAL 成不成功」。
- **过滤**：`rak` 的 `:accept` 拿到 `IO::Path`，这里复用内置引擎 `file-match`
  的同一套规则（扩展名 OR、文件名 字面 / glob / 正则、路径子串 / 正则 / glob、
  模糊子序列），外加隐藏项、`SKIP-DIRS`、单文件大小与文件数上限。
- **内容模式**：字面量先 `regex-escape`，`-s` 时走 `compile-regex`；`-w` 用
  `«»` 词边界包住模式。
- **选项**：`:is-text`（跳过二进制）、`:encoding<utf-8>`、
  `:max-matches-per-source($limit)`。
- **结果**：只取有命中的源；`PairMatched.key` 是行号、`.value` 是命中行文本，
  路径转成相对 `root` 的 `/` 分隔形式，文本经 `clip`。
- **能力边界**：只承担内容搜索（`supports` 对纯文件名 / 扩展名 / 路径查询返回
  False）。原因与 rg 相同：`rak` 要模式；用空模式扫全文只为了列文件名是浪费。
- **已知限制**：`rak` 没有超时参数，惰性 `Seq` 也无法可靠中断；默认 hyper 下
  结果顺序不保证（与 rg 在超限时的行为同类）。`t/119` 的断言因此按集合比较。

### 2.4 选择与回落

```
auto   → rg（可用）> rak（可用）> builtin
显式   → 指定后端；不可用 / 不支持 / 失败 → 静默回落 builtin
```

与 1.24.x 的 rg 口径一致：回落不报错，`--engine` 只影响「优先尝试谁」。
`RAKUISH_SEEK_ENGINE` 的白名单扩为 `builtin | rg | rak`，其余值仍归一成 `auto`。

## 3. 备选方案与取舍

| 方案 | 否决理由 |
|---|---|
| 继续在 `search()` 里堆 `if` | 第三个后端就要再改门面；`supports` 这类能力声明没有落点 |
| 以外部 `rak` 可执行文件为后端 | 与 ADR-0089 §1 的撞名问题同源；`App::Rak` 的 CLI 参数 / 输出并不稳定 |
| 把 `App::Rak` 加成必装依赖 | 用户要的是「不装东西也能搜」；`rak` 只是可选加速，rg 仍优先 |
| 编译期 `use rak` 再用 `try` 兜 | 预编译会先失败，`zef install Rakuish` 在没装 rak 的机器上直接挂 |
| `rak` 也接管纯文件名搜索 | 需要空模式扫全文；收益低于把内置的文件列表路径留给它 |

## 4. 后果

- **正面**：后端有统一接口与注册点；`rak` 作为可选加速接入，`auto` 链变成
  「rg > rak > 内置」；`Rakuish::Search` 依旧不依赖任何可选模块。
- **负面**：modules provides 90 → 94；`t/119` 165 → 203 条；`Rak` 后端的结果
  顺序与总体耗时不受超时约束，属于「用户显式选择 / 有 rak 时的加速」的代价。
- **不变**：`seek` 命令名、过滤器语法、小窗交互、`path:line:text` 退化输出、
  显式引擎失败静默回落的口径。

## 5. 验证

- `t/119` §9：三个后端都 `does Rakuish::Search::Backend`；rg 的能力边界；
  `engine` 白名单（`rak` 合法、未知值归一 `auto`）；`RAKUISH_SEEK_ENGINE=rak`
  可强制。
- `t/119` §10：`rak` 夹具（多行、隐藏、`node_modules`、二进制、特殊字符、
  `needles` / `needle` 整词、子目录），未安装 `rak` 时整段 `skip-rest`。
- `t/52`：94 个模块全部裸加载成功（`rak` 缺失也不影响）。
- `t/91` / `t/95` / `t/118`：命令表、role 数、功能包不变。
