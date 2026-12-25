# ADR-0094：DSL 函数补全（名字 / 参数 / 枚举值 / 表名）

- 状态：Accepted（1.39.0）
- 相关：ADR-0065（补全层 role 拆分）、ADR-0062（Session role / 零 EVAL 边界）、
  1.38.8 的 `doc` 接入 DSL 目录（同源元数据）

## 1. 背景

1.38.8 之后，查 DSL 用法已统一到 `Rakuish::Doc` 的 DSL 目录（REPL `doc dsl`、
  函数签名/参数/返回/示例；同名先 DSL 再 Shell usage）。但「查得到」不等于
  「写得顺」：写 DSL 代码时 Tab 什么也给不出来，实测三类断档：

1. **名字**：`Rakuish::DSL` 在 REPL 里是 `use` 进来的，DSL sub 名不在
   `@.decls` 也不在内置名单 → `bind-ses<Tab>` 零候选；50 个 DSL sub 里有
   36 个与 Shell 命令同名，剩下 14 个完全补不出来。
2. **参数**：`ls(` / `seek(` / `chart(` 后零候选。DSL 有 29/50 个 sub 带
   具名参数，去重 60 个名字。
3. **值**：少量参数只接受有限字符串枚举（`chart :type`、`open-db :engine`、
   `seek :engine`、`stream :format` 等），`describe('表名` 需要会话 Engine
   的表名。

## 2. 决策

### 2.1 新模块 `Rakuish::REPL::DslComplete`（纯函数、按需加载）

- **同源**：参数表从 `Rakuish::Doc::dsl-catalog()` 的 `signature` 解析，不在
  这里另写一份签名；`doc dsl` 改了签名，补全跟着变。**零 EVAL**。
- 解析结果（`%PARAMS`：`name → { :pos([占位]), :named([{ :name, :bare, :cand, :type, :slurpy }]) }`）
  进程内缓存一次；多签名（`read` 3 行）取并集；`*@args` / `*%opts` 这类
  slurpy 不补；`:@names` / `:%headers` 归一成 `:names` / `:headers`（Raku 写法），
  `:&on-out` 原样保留。
- **按需加载**：`Session::Completion` 只在用到时才 `require` 本模块（首次
  拉入 `Rakuish::Doc`，进程内一次；不做顶层 `use`，不给 `-e` / 普通 REPL 增加启动成本）。
- **导出 API**：`dsl-sub-names`（50 个 sub 名，包装类不进名字补全）、
  `dsl-params($name)`（测试用参数表）、`dsl-completions($line, $pos)`、
  `dsl-table-completions($line, $pos, :$engine)`。

### 2.2 名字补全：进会话名字上下文，不抢命令位

- `dsl-sub-names` 并入 `!session-name-completions` 上下文 3 的 `@builtin`，
  排用户声明之后；与 Shell 命令同名的仍走既有的命令过滤 —— 命令位补的是
  带空格的 `ls `，写函数调用时用户会敲 `(`，那时由参数补全接管。
- `bind-ses` → `bind-session`；`ls` 仍首推 `ls `、`ls-table `。

### 2.3 参数补全：只在未闭合的 DSL 调用括号里接管

- 从头扫到光标：跳过引号，维护 `(` 栈；`:type(` / `:type('x` 这种**具名参数
  值的括号**不算调用括号（沿栈上弹到真正的调用括号），因此被调名是 `chart`
  而不是 `type`。
- 顶层逗号切参数段（引号与嵌套 `()[]{}` 内的逗号不算）；当前段：
  - 空 / 只空白：位置槽给下一个位置参数占位（`$p`；第二段起不给），再列
    具名参数 `:all` `:recursive` …；
  - `:` 前缀（`:re`、`:!`）：只列具名参数，按前缀过滤；
  - 已写过的具名参数（前面段里的 `:name`）从候选里排除；
  - 值形态（见 2.4）。
- 段含引号 / 嵌套括号、或段是非冒号标识符/变量（`$d`）时**返回空**，让 SQL、
  路径、会话名字补全照常工作；`!` 行不接管；非 DSL 函数（`if (`、`foo(`）不接管。

### 2.4 枚举值：白名单（curated），三种写法

- 值表放模块内 `%ENUM`，只收**真正有限**的字符串枚举（其余默认值多是
  Bool 的 True/False，补了是噪音）：
  `chart`（`type` → bar line scatter hist；`to` → auto html svg png dumb text；
  `backend` → auto native gnuplot py plotext quickcharts）、
  `open-db`（`engine` → duckdb sqlite）、
  `seek`（`engine` → auto rg rak builtin）、
  `stream`（`format` → lines csv tsv json jsonl pattern）。
- 三种输入形态都补：`:type<l` → `:type<line>`；`:type('l` → `:type('line')`；
  `type => 'li` → `type => 'line'`；`:type(` 自动补单引号（裸词在 Raku 里是
  子程序调用，不是字符串值）。
- 值模式必须排在「段含引号就退出」的检查之前（这几种形态本身就带引号/括号）。

### 2.5 `describe('表名` → 会话 Engine 表名

- `SqlComplete::table-names` 提升为 `our`；`dsl-table-completions` 认
  `describe('frag`（未闭合单引号 + 调用名 `describe`），取 `$.engine` 的表名，
  候选含闭合引号前的前缀。排在**字符串路径补全之前**（否则同名文件抢候选）；
  无 Engine 时返回空，行为与之前一致（路径/零候选）。

### 2.6 不做的事

- **实时签名提示**：行编辑器只给 `get-completions` / `get-marks` 两个回调，
  `Hints` 是「一格结束后」的行级提示；要做实时签名 hint 得改
  `Terminal::LineEditor` 的回调面，跨依赖、性价比低。查签名继续用 `doc`。
- **包装类名**（HTML / Markdown / JSON / …）不进名字补全：噪音大于收益，
  `doc dsl` 仍列全。
- **不做类型推断式候选**（`chart` 的 `:x`/`:y` 列名、`write` 的路径等）：
  交给已有路径补全或用户表述；先把静态签名补全做稳。

## 3. 可观察验收

- `t/134-dsl-complete.t`（59 条）：名字表与 Doc 目录同源（50 个 sub、有序、无
  包装类）、参数表解析（位置 / 具名 / `:@names` / 多签名并集 / 无空串候选）、
  参数补全（`ls(`、`bind-session(`、`:re` 前缀、已用排除、第二段不给位置）、
  枚举值三种写法与 `stream`/`seek`/`open-db`、括号/方括号内逗号不切段、
  不该接管的 7 种情形、`describe('` 表名（有/无 Engine）、Session 端到端
  （`bind-ses`、`ls(`、`ls ` 与 `ls-table ` 保留、`se`→`seek `、`help ls`、
  `chart(:type<l`、注入 Engine 的 `describe('sa`）。
- 既有补全测试全绿：`t/23` 57、`t/25` 69、`t/57` 58、`t/63` 45、`t/89` 64、
  `t/91` 243、`t/92` 35、`t/127` 114、`t/51` 32、`t/34` 66、`t/64` 80。
- 版本 1.39.0；`META6.json` provides 加入 `Rakuish::REPL::DslComplete`。
