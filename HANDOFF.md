# Rakuish 交接文档（API v3，0.61.0）

> 面向接手者。**想快速跑起来看 §2；想改代码看 §3–§5；提交前看 §6。**
> 规格真值：[`SPEC.md`](SPEC.md) · 方向决策：[`docs/ADR-0001-raku-native.md`](docs/ADR-0001-raku-native.md)
> · 原始设计：[`docs/DESIGN-RAKU-NATIVE.md`](docs/DESIGN-RAKU-NATIVE.md)

## 1. 这是什么

一个 **Raku 原生的命令与脚本环境**：REPL + 一套可编程的系统 API（文件 / 进程）。
**不是 shell 实现**：没有 bash 子集、没有 `%magic`、没有 auto-shell。

2026-11-09 的方向变更（0.29.0 → 0.34.0）把项目底座换了：

| 曾经（v2，已删除） | 现在（v3） |
|---|---|
| `!` 后面是自建 bash 子集（`Parser` / `Pipeline` / `Shell::*`） | `!` 只做 argv 分词，元字符原样当参数 |
| `%magic` 第二套命令语言 | `%h<a>` 就是 Raku 哈希；REPL 元能力变成 `repl` 对象 + 快捷键 |
| `$VAR` / `>` / `&&` / glob / heredoc 自建语义 | 用 Raku 本身表达 |
| 自建 `Platform::Path` | `IO::Path` |
| 独立 shell 引擎进程 + daemon | 没有；外部命令就是 OS 子进程 |
| `Rakuish::V3::*` 与 v2 并行 | 已提升为顶层 `Rakuish::*`，`api = 3` |

**v2 的 61 个模块、5 个入口、44 个测试、对拍/压测工具与相关文档已在 0.34.0 整体删除**
（Git 历史里仍可查）。所以看到任何「`bin/rakuish-v2`」「`%magic`」「bash 对拍」的旧说法，
一律视为过期。

## 2. 第一小时

```bash
cd <repo>
raku -Ilib t/01-sys-fs.t          # 单文件跑通
bash tools/run-all.sh             # 全套；退出码 0 = 无问题
raku bin/rakuish -e '1 + 1'       # 入口冒烟
raku bin/rakuish                  # 交互（TTY）
```

环境：Rakudo/MoarVM，运行期依赖只有 `JSON::Fast`；`tools/env.sh` 负责把 raku 找出来
（rakubrew 装的版本默认不在 PATH，而 `bin/rakuish` 的 shebang 是 `#!/usr/bin/env raku`）。

## 3. 代码在哪

```text
bin/rakuish              唯一入口：REPL / -e / 脚本 / --agent 转发 / help
bin/rakuish-agent        Agent 入口（JSONL over stdio，或 --mode tcp 只绑 127.0.0.1）
lib/Rakuish/
  Sys.rakumod            会话对象：cwd/env/root + resolve 沙箱 + try-op + 委托 FS/Proc
  Sys/FS.rakumod         文件 API（read/write/append/ls/stat/rm/cp/mv/mkdir/glob）
  Sys/Proc.rakumod       进程 API（exec/spawn/wait/cancel，argv-only，真流式）
  Result.rakumod         Result / Stat / WriteResult / X::Rakuish::* + render 门面
  Result/Renderer.rakumod 多格式渲染（text / json / markdown；json 稳定键序）
  Data.rakumod           open/save + JSON/CSV 数据层
  Data/Table.rakumod     Table（where/get/select/sort-by；text/json/markdown）
  Data/Engine.rakumod    数据引擎角色（query/execute/tables/schema/close）
  Data/Engine/DuckDB.rakumod 可选 DuckDB 适配器（运行时 require DB::DuckDB）
  Data/Engine/SQLite.rakumod 可选 SQLite 适配器（运行时 require DB::SQLite）
  Data/Pager.rakumod     结构化分页（explore 用；非 TTY 直接返回文本）
  DSL.rakumod            短 sub + bind-session + cmd/cmd-result 桥
  Command.rakumod        role Command / CommandSpec（→JSON Schema）/ 注册表
  REPL/Session.rakumod   REPL 会话：输入分类、配置/alias/hooks、`_`/`Out`、续行、渲染
  REPL/Shell.rakumod    日常命令薄层（cd/ls/cat/rm/...，翻译成直接 Sys 调用）
  Sandbox.rakumod        op 白名单 / token / exec 白名单 / sql_query 开关 / 上限 / JSONL 审计
  Agent.rakumod          类型化 op 处理器（不碰网络；可选只读 sql_query）
  Agent/Server.rakumod   传输层（JSONL / TCP，serve-once 异步 listen + idle timeout）
  Incomplete.rakumod     纯 Raku 的多行续行判定（括号/引号平衡）
t/01…13                 语义、渲染层、日常 shell 观感、数据层与入口契约（双平台同跑）
t/51                     META6 provides ↔ lib 文件一一对应 + 版本常量一致
t/52                     每个模块都能 require（防编译期连锁失败）
tools/run-all.sh         全套回归 → tmp/all.log，退出码 = 是否有问题
tools/env.sh             raku 探测（$RAKU + PATH）
tools/install.sh         chmod + zef install
docs/ADR-0001-*.md       方向决策与 5a/5b 拆分
SPEC.md                  唯一真值（V-xxx 条款）
```

## 4. 六条必须守住的契约

1. **入口不猜**：参数落在哪一层由用户显式写出（`rakuish --agent` / `! cmd` / Raku 表达式），
   不做「看着像命令就转 shell」——那等于把 auto-shell 换个名字。
2. **argv-only**：外部命令永不经过 shell，`| > $ * &&` 原样当参数（`t/03` 有反向断言）。
3. **会话级 `cwd` / `env`**：`cd` 不 `chdir`，`set-env` 不改 `%*ENV`；下传子进程靠
   `Proc::Async.start(:cwd, :ENV)`（注意是 `start`，不是 `new`）。
4. **一条出口**：所有文件 / 进程操作都过 `Sys`。`repl` 对象与快捷键**禁止**直接读写文件
   或起进程，否则 Agent 的 Sandbox（root / 白名单 / 上限 / 审计）会被绕过。
5. **Agent 只接结构化 op**：没有 `eval` op；`exec` 默认关闭；`sql_query` 默认关闭、
   只读参数化；请求级参数只能调小上限。
6. **内置命令带 text 渲染**：`BuiltinCommand.run` 返回的 `Result` 保留结构化
   `value/out`，同时缓存 `render('text')` 到 `rendered`；`say` / REPL 展示走 text。

## 5. 踩过的坑（都已写进代码注释，改之前先读）

**Raku 语言层**

- `Proc::Async.new` 会**静默吞掉** `:cwd` / `:env`（`*%_`）——必须传给 `start`，
  且命名参数是大写 `:ENV`。
- **sink 上下文的 `try { await $broken }` 不吞异常**，必须把结果赋值给变量
  （`my $ok = try { await $p; True }`）。
- 被 kill 的 `Proc::Async` Promise 状态是 **`Broken`**，不是 `Kept`；只有 `Planned`
  才算超时。搞错会把「命令不存在」误报成 124。
- REPL **禁止**整份历史重 EVAL：只执行当前格；顶层 `my/our/state` 由扫描器
  转成 `%STATE` 别名，副作用只跑一次。嵌套块的 `my` 保持局部。
- REPL 对 `cd ..` / `ls -la` / `rm -rf` / `cat file` 这类日常命令有 Shell 薄层；
  参数里的 `$NAME` / `~` 会展开，带 Raku 表达式或非字面参数的行仍走 Raku。
- `has @.x` 接收命名参数会摊平，但 `my ($s, @p) = %hash{...}` **不摊平** List ——
  元数据表要用 slurpy `*@params` 收集。
- `JSON::Fast::to-json` 默认 pretty 会换行；JSONL 必须 `:!pretty`。
- `IO::Path.dirname` 在 Windows 上**丢盘符**（`C:/a/b` → `/a/b`），用 `.parent`。

**平台 / 工具链**

- Windows 的 `IO::Path.modified` 可能返回 `Instant.from-posix(-8.2)`（1969 年）。
  `Stat` 如实返回，`DSL.recent` 检测到早于 2000 年就降级为全量，**不编造时间**。
- Windows 建符号链接需要权限：相关用例 SKIP 而非失败（`t/01`）。
- 本机 `core.filemode=false`：`chmod +x` **不进 git 索引**，必须
  `git update-index --chmod=+x <path>`，否则 clone 到 Linux 无法直接执行。
- `bin/rakuish` 曾长期带 UTF-8 BOM 且压在 shebang 前（`./bin/rakuish` 在 Linux 上
  直接跑不起来）。**入口文件不要带 BOM**。
- 仓库根曾出现 `Users/` 这类目录：路径拼接 bug 把相对路径写成了绝对路径。

**行为细节**

- 求值失败的格子**不占** `Out[n]` 编号（编号只在成功求值时递增）。
- `-e` 的 stdout 是**被捕获的**（`Result.out`），由 `render` 统一打印；
  想跳过 `Out[n]` 那行时只跳过渲染部分，别把 stdout 一起吞了。
- `rm` 的计划本身是「子在前、父在后」的后序，**不要 reverse**；删完要检测残留，
  否则 `rmdir` 非空目录失败被 `try` 吞掉后仍返回 `ok=True`（假绿）。
- `glob` **不要用动态正则**（`rx/<$s>/` 会把模式文本当正则解析，`/` 直接编译失败），
  用双指针回溯匹配器；`*` 不跨目录分隔符。

## 6. 提交前

1. `bash tools/run-all.sh` 退出码必须为 0（任意 `not ok` / 非零退出码 / 缺 TAP plan
   都会让退出码非 0——不要只看「not ok 计数」）。
2. 改了 `lib/` 就跑一遍 `raku -Ilib -c`（或全部模块）：`Redeclaration` 这类
   `Potential difficulties` 会出现在 `zef install` 的输出里给终端用户看。
3. **版本号必须递增**（`META6.json`）：patch = 修 bug / minor = 新能力 /
   major = 不兼容变更（删模块、改语义）。同步 `bin/rakuish` 与
   `bin/rakuish-agent` 里的版本常量（`t/51` 守护）。
4. 新增模块记得加进 `META6.json` 的 `provides`（`t/51` 会比对文件与登记）。
5. 新能力必须带断言；**正向与反向成对**（「必须含 Y」+「不得含 X」）。
6. 文档三联：`README.md`（用户视角）、`SPEC.md`（条款）、本文件（交接）。

## 7. 已知缺口

| 项 | 现状 |
|---|---|
| TTY 行编辑 | 已接 `Terminal::LineEditor`：↑/↓ 历史、Ctrl-R、历史落盘、Tab 命令/路径/help 补全 |
| glob 完整语法 | 支持 `*` / `?` / `**/` / `foo/**/bar` / `[a-z]` / `{a,b}`；转义与 brace 嵌套未实现 |
| Windows 时间戳 | `IO::Path.modified` 可能不可信，已如实降级，未做 Win32 API 兜底 |
| Agent token | 默认用 OS CSPRNG（Windows `RtlGenRandom` / POSIX `/dev/urandom`）生成 64 位 hex |
| 性能 | 未做基准；`ls(:recursive)` 有 `max-depth` / 数量上限保护，但未压测大目录 |

## 8. 回头看历史

需要 v2 的实现细节（bash 子集、magic、shell 引擎、双后端）时，用 Git 历史查：
`git show 0.33.2:META6.json`、`git log --oneline -- lib/Rakuish/Shell` 等。
0.34.0 那个提交（`删除 v2`）是一次性整体删除，`git show --stat <sha>` 能看到完整清单。
