# ADR-0075：大表的 Arrow 专线与 `py` 会话命令（V-369）

- **状态**：已采纳（0.160.0）
- **日期**：2026-12-01
- **相关**：ADR-0073（借生态三层 / L3 桥）、ADR-0074（表格与图像直传）、ADR-0067（数据驱动命令表）、ADR-0071（Session 拆分冻结）
- **测试**：`t/99-py-tables-images.t`（35 条，含 Arrow 段 14 条）、`t/100-py-command.t`（40 条）、`t/91-command-table.t`（165 条）

## 1. 背景

0.159.0 的表格直传走列式 JSON：`{"columns":[…], "columns-data":[[…]]}`。它对小表合适
（一次拷贝、没有临时文件、pandas 3 万行以内几毫秒），但**大表是另一回事**：列式 JSON
要把每个单元格转成 JSON 数字再解析回来，30 万行 × 10 列就是 300 万个单元格，
内存峰值与耗时都随单元格数线性涨。

而两边都已经有 Arrow：Rakuish 有自研的纯 Raku IPC 读写（`Rakuish::Data::Arrow`），
Python 有 pyarrow。**用文件交换，双方都不必实现对方的格式。**

第二条背景：`py` 命令。0.158/0.159 只有 Raku API（`py-eval` / `py-get-table`），
会话里敲不了。用户明确要「py 交互命令」，它也是 L3 桥兑现"常驻"价值的地方 ——
不敲命令，常驻就只是省了 Raku 侧的一行 `use`。

## 2. 为什么用文件而不是管道

Arrow IPC 有两种线格式：

| 形态 | 特点 | 能不能给 Raku 侧用 |
|---|---|---|
| **file format** | 头部 + 消息 + **footer**（schema 在尾部，可随机访问） | 能 —— 我们的 `read-ipc-file` 就是这么读的 |
| stream format | 只有消息流，无 footer | 不能，除非实现分块对齐 |

Python 侧 `ipc.new_file(path, schema).write_table(t)` 写 file format，Raku 侧
`Rakuish::Data::Arrow::read-ipc-file` 读 file format —— 这是**两边都已经有的能力**，
不需要新增任何格式代码。管道只支持 stream，会逼我们写一套分块对齐，
收益只是省一次落盘（tmpfs 上可忽略）。

临时文件用 `$*TMPDIR/rakuish-py-<pid>-<seq>-<tag>.arrow`，`LEAVE { $tmp.unlink }`
兜底删除（进程被 kill 时会残留，但文件名带 pid，不会互相踩）。

## 3. 互操作实测（这是选它的依据，不是假设）

```
Raku 写 → pyarrow 读：OK  a: int64 not null / b: string not null  2 行
pyarrow 写 → Raku 读：cols=("a",) types={:a("int")} rows=3
逐行一致：via-arrow.rows == via-json.rows（t/99 第 6 条）
类型不降级：int / str / bool 三条线（列式、Arrow、引擎）都给同一个 kind
```

**唯一的不互操作是空表**：零列表走我们的写入器会产出 `fields` 为 null 的 schema，
pyarrow 报

```
读 Arrow 失败：OSError: Unexpected null field Schema.fields in flatbuffer-encoded metadata
```

处理方式是**不修写入器、也不绕共同格式**，而是在 `put-table` 里直接分流：

```raku
if $arrow && $table.columns.elems == 0 {
    return self!put-table-columnar($name, $table);   # 空表本来就是零成本
}
```

理由：空表没有数据要传，Arrow 的全部价值（大表省拷贝）在这里为零；为它改写入器的
schema 编码，等于让一个边界情况去动所有非空表的格式。

## 4. 自适应：让**知道大小的一方**决定

「大表走 Arrow」有两种实现方式：

1. Raku 侧先问 Python「这张表多大」，再决定走哪条路 —— **两次往返**，
   而且问的时候和执行的时候可能不是同一个值（表达式有副作用）。
2. Python 侧求出结果后自己决定 —— **一次往返**，判断的依据就是真实的行数。

选 2。新增 op `table-out-auto`：

```
→ {"op":"table-out-auto","code":"df","threshold":20000,"path":"/tmp/x.arrow"}
← 小表：{"ok":true,"mode":"json","rows":3,"columns":["a"],"columns-data":[[1,2,3]]}
← 大表：{"ok":true,"mode":"arrow","rows":300000,"columns":10,"path":"/tmp/x.arrow"}
```

阈值由 Raku 侧传（`PY-ARROW-ROWS = 20_000`，`is export`），所以策略只有一处；
Python 侧只按传进来的数字执行。pyarrow 不在时 `mode` 恒为 `json` —— 大表**慢一点但不报错**。

放方向（Raku → Python）同理：`put-table` 在 `rows >= PY-ARROW-ROWS` 且
`arrow-available` 为真时自动走 Arrow；`py-put-table('df', $t)` 不用写开关。

`20_000` 这个数字不是拍的：列式 JSON 在 2 万行 × 10 列（20 万单元格）量级还在百毫秒内，
再往上就开始明显（ADR-0074 的测量口径）。它是个**保守的自动档**，不是性能断崖；
需要精确控制时两个方向都能显式 `:arrow(True/False)`。

## 5. `py` 命令：三种形态，一条回退链

| 形态 | 行为 |
|---|---|
| `py <code>` | 先 eval；失败且提示 `mode=exec` 就改 exec；成功返回 `:value` |
| `py --table <code>` | 明确要表格（走自适应），拿不到就报错，不给半张表 |
| `py --image <code>` | 明确要图（走 `Image.to-mime`，notebook 里可见） |
| `py --close` | 幂等关 worker |
| `py` / `py --help` / `py help` | 用法（`code 0`，不是错误） |
| `py --bogus …` | 用法 + `code 2`（**不要**把它当 Python 代码去 eval 得到 SyntaxError） |

隐式回退链只在**默认形态**上生效：

```
eval → (mode=exec 提示) → exec
     → (不可 JSON 化) → table? → image?
```

`--table` / `--image` 不做回退：用户点名要表，回退成图只会让人更困惑。
反过来说，默认形态里「不可 JSON 化」的那一级确实有用 —— `py df` 拿到 DataFrame
时会自然落到表格线（`py --table df` 仍需显式，因为 `df` 本身是表达式不是"要表"）。

命令表加一行就够了（ADR-0067 的红利）：

```raku
%( name => 'py', mode => 'argv', arg => 'trim', m => 'cmd-py' ),
```

## 6. 代价：Session 多了 95 行

`!cmd-py` + `!py-usage` + `!py-table` + `!py-image` 共 95 行，Session 从 2,425 涨到
2,520，`t/95` 的冻结线从 2,500 抬到 2,600。

这是有意的：ADR-0071 冻结的是**求值核心与已有 role 的再拆分**，不是说会话命令面
永远不许长。`py` 是命令面（和 `who` / `cells` 同类），它的复杂度在 worker 协议里，
不在 Session。ADR-0071 §9 的"何时重看"没有触发（没有新 role、没有动核心），
所以这里只改数字并留一句说明。

## 7. 没采用的方案

- **管道传 Arrow stream format**：要自己写分块对齐，收益只是省一次落盘。
- **每张表都走 Arrow**：小表的临时文件开销（创建 / 写 footer / 读 / unlink）
  比列式 JSON 还贵；2 万行以下实测列式更快。
- **给 Raku 侧加 pyarrow 绑定**：那会把「纯 Raku、零原生依赖」这条底线打掉
  （ADR-0043 / ADR-0069 一直在守）。
- **为「py」新增一个 role**：95 行只有一条命令，拆出去只多一次接缝（ADR-0071 的判据 #2 不满足：它有四个入口）。
- **`py --status`**：本来想加，但 `py --help` 已经写了 worker 脚本位置与两个环境变量；
  再加一条状态命令等于把同一个信息放两处，先不加。

## 8. 不变量

1. 两条线（列式 / Arrow）**逐行一致、类型一致、列序一致**（`t/99` 第 6–9 条）。
2. 阈值只有一个来源：`PY-ARROW-ROWS`（导出常量），Python 侧只收参数不内置默认。
3. pyarrow 缺失 → 自动回落列式，不报错、不降级语义（只是慢）。
4. 零列表不进 Arrow 线（pyarrow 读 zero-field schema 会失败）。
5. 临时文件用 `LEAVE` 删除；名字带 pid + 序号。
6. `--table` / `--image` 不回退；默认形态的回退链顺序固定为 eval → exec → table → image。
7. 认不出的 `--flag` 给用法（`code 2`），不许变成 Python 的 SyntaxError。
8. `py --close` 幂等；关闭后再用自动重启。

## 9. 下一步

- 图像在终端目前只给摘要（ADR-0074 §3）；要不要在 TTY 里转成 ANSI 半块字符
  （sixel / kitty 之外的通用方案）是体验面的事，等有人真的需要。
- 反向：把 Rakuish 的 Table 交给 Python 的 polars / duckdb 而不是 pandas ——
  后者需要 pyarrow 之外的依赖判断，收益待评估。
- worker 池 / 多解释器（`RAKUISH_PY` 只支持一个）：真需要多环境时再设计，
  现在的协议是单 worker，简单可靠。
