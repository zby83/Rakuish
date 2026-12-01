# ADR-0073：借生态的三层与「只传数据」的 Python 桥（V-367）

- **状态**：已采纳（0.158.0）
- **日期**：2026-12-01
- **相关**：ADR-0043（Table ⟷ DuckDB）、ADR-0069（与 Duckula 的边界）、`lib/Rakuish/Py.rakumod`、`resources/tools/py/rakuish_py_worker.py`、`t/98-py-bridge.t`
- **测试**：`t/98-py-bridge.t`（23 条，本机无 Python 3 时整份 skip）

## 1. 背景

Rakuish 的目标从来不是替代生态，而是**用 Raku 造一个交互底座**；生态先借，语言层成熟后再谈自建。
这句话在 2026-11 的讨论里定过调子，但一直没落成可检验的东西 —— 哪个层次的"借"已经能做、
哪个层次明确不做、做的那个凭什么这么设计。本文把它写成决定。

三个仓库的分工也在本文里对齐：Rakuish（交互 / 值表示 / 边界）、Duckula（关系代数 / SQL 执行）、
Python 生态（数值、绘图、机器学习那一大堆）。

## 2. 三层借用（现状是"两层能做、一层只会手动做"）

| 层 | 形态 | 代价 | 现状 |
|---|---|---|---|
| **L1 进程级** | `! python x.py`、`stream().exec('python', ...)` | 每问一次起一次进程，Python 侧模块每次重导入 | **有**（0.152.0 的 `!` 分发覆盖） |
| **L2 格式级** | CSV / Parquet / Arrow IPC 换手；DuckDB + `Arrow::IPC` 读写 | 要落盘或过一遍"格式层"，拿不回富对象 | **有**（0.118–0.134 那一串 Arrow / DuckDB 工作） |
| **L3 值级 + 常驻** | Raku 里直接 `py-eval`，Python 进程一直活着，累积命名空间 | 需要协议 + 生命周期管理 | **本版新增**（`Rakuish::Py`） |

L1 与 L2 的语义差别值得说清：L1 是"每次重新开始"，L2 是"数据换手、进程无关"。
L3 补的是第三种：**状态在对面活着，但只回传数据**。

## 3. L3 的三条硬约束（为什么不做成 PyCall / reticulate）

### 3.1 只传数据，不传对象句柄

PyCall（Julia）与 reticulate（R）都允许把 Python 对象包成句柄长期持有。这条路能走通，
但要接住一整套泥潭：句柄的生命周期归谁、GC 什么时候回收、Raku 侧异常与 Python 侧析构谁先跑、
跨线程/跨会话共享怎么办、进程死了句柄怎么办。这些都是**库层面的复杂度**，而不是交互层该承担的。

Rakuish 的做法是：返回值必须能 JSON 化（标量 / list / dict / None / bool），
不能 JSON 化就**明确拒绝并说明契约**：

```raku
$r = py-eval('object()');
$r.ok;                      # False
$r.err;                     # 值不可 JSON 化：本桥只传数据，不传对象句柄（得到 object）
```

拒绝时带上实际类型（`object`），因为只说"不行"等于没说 —— 用户需要知道该改什么。

### 3.2 常驻，但不猜状态

常驻是 L3 相对 L1 的唯一价值：`import numpy` 付一次，之后每问都白拿。
所以 worker 是一个**长期存活的进程**，命名空间跨调用累积：

```raku
py-exec('x = 41');          # 语句用 exec
py-eval('x + 1');           # 42 —— 下一次问看得到上一次的变量
```

但"常驻"不等于"猜"：桥不维护任何 Python 侧影子状态，也不做变量同步；
Rakuish 侧只按行读写 JSON，Python 侧只有 `NAMESPACE` 这一个 dict。谁的状态谁负责。

### 3.3 失败是一等公民

Python 异常不抛到 Raku 侧，折成 `Result(:!ok, :code(1), :op<py>, :err(...))`，
并保留 Python 的异常类名（`ZeroDivisionError: division by zero`）。
失败之后 worker 仍然可用（协议是"行"级的，不是一个请求炸掉整个进程）。

这条和 Rakuish 其它地方一致：ADR-0021/0023 定的 `Result` / 中断语义，在 L3 也照用。

## 4. 协议（一行 JSON，一问一答）

```
→ {"code": "1 + 1", "mode": "eval"}
← {"ok": true, "value": 2}

→ {"code": "x = 41", "mode": "exec"}
← {"ok": true, "value": null}

→ {"code": "1 / 0", "mode": "eval"}
← {"ok": false, "err": "ZeroDivisionError: division by zero"}
```

- `mode` 只有 `eval` / `exec`；`eval` 里写语句会失败，并提示"语句用 exec"（比让用户自己猜好）。
- `quit` 关进程；`close` 幂等，`END` 里也会关。
- worker 脚本位置：`RAKUISH_PY_WORKER` 优先；其次 `%?RESOURCES{'tools/py/rakuish_py_worker.py'}`
  （0.161.1 起文件放在 `resources/` 下、由 META6 的 `resources` 声明，安装器复制到
  `site/resources/<hash>`）；都没有时从 `$?FILE` / `$*CWD` 逐级向上找
  `resources/tools/py/rakuish_py_worker.py`。**不要**数 `$?FILE` 的 parent：
  `zef install` 的 Testing 阶段会数到仓库外（0.161.0 实测 `C:\Users\Administrator\tools\py\...`）。
- 解释器：`RAKUISH_PY` 优先；Windows 默认 `python`，其它 `python3`；
  `py-available()` 真跑一次 `-c 'sys.exit(0 if sys.version_info[0]==3 else 1)'` 而不是猜命令存在。

## 5. 没采用的方案

- **把 Python 包成对象句柄**（PyCall 式）：见 §3.1，复杂度不该进交互层。
- **用 `pyimport` + pickle 传对象**：pickle 跨语言不安全（反序列化执行代码），且版本耦合。
- **每问一次起一次进程**：那就等于 L1，白丢掉 L3 的全部价值（numpy 导入 0.2–1 s）。
- **走 Arrow 传表**：L3 的表格路径留到需要时再做 —— 现在 `py-eval` 只回 JSON 值；
  要传表就先 `to-csv` / Parquet，那是 L2 的活。ADR-0069 已经定了"Rakuish 管值表示、
  Duckula 管关系代数"，Python 侧的 DataFrame 属于关系代数，不该由桥来拍。
- **在 CI 里强制装 Python**：`t/98` 用 `py-available()` 守卫，没有 Python 3 就整份 skip
  （CI 的干净机器上不装 Python 也能绿）。

## 6. 不变量

1. 桥的返回值**只能**是 JSON 可表示的值；对象/句柄一律拒绝，且拒绝理由带类型。
2. Python 异常**不能**让 Raku 侧抛；必须是 `Result(:!ok)`，且保留异常类名。
3. 失败之后 worker 仍可用（协议按行，不按会话）。
4. worker 脚本与解释器都可被环境变量覆盖（`RAKUISH_PY_WORKER` / `RAKUISH_PY`）。
5. `close` 幂等；`END` 兜底。
6. 没有 Python 3 时 `t/98` 整份 skip、`exit 0`，不许红。
7. 借生态的层次不许偷偷上移：L3 不提供对象代理，L2 不提供常驻，L1 不提供状态。

## 7. 下一步

- 表格路径（`py-eval` 传 Rakuish `Table` / 回 `Table`）留给需要的时候做，届时按 §5 的
  "关系代数归 Duckula"处理，不要在这里再造一套。
- 图像 / 富输出回流：`Display::Bundle` 已有 `%.extra-mime`，Python 侧产 PNG/SVG 走
  `extra-mime` 是最自然的接法（尚未做）。
- 交互层命令：`py` 目前只有 Raku API；要不要给一条 `!py` 或 `py` 命令由体验面决定，
  不急着加（命令表是数据驱动的，加一条是一行，见 ADR-0067）。
