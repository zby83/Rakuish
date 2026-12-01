# ADR-0074：表格与图像过桥 —— 列式传输、pandas 硬前提、base64 与魔数（V-368）

- **状态**：已采纳（0.159.0）
- **日期**：2026-12-01
- **相关**：ADR-0073（L3 桥与三条硬约束）、ADR-0048 P1（`to-mime` 与 `extra-mime`）、`lib/Rakuish/Py.rakumod`、`resources/tools/py/rakuish_py_worker.py`、`t/99-py-tables-images.t`
- **测试**：`t/99-py-tables-images.t`（24 条；无 Python 3 时 skip 24，无 pandas 时 skip 11）

## 1. 问题

0.158.0 的 L3 桥只过 JSON 值。这留下两个真实的洞：

- **表格**：`py-eval('df.describe()')` 会撞上"值不可 JSON 化"—— pandas 的 DataFrame
  不是 JSON 值。用户要么自己 `.to_dict()` 逐行搬（慢且丢类型），要么去走 CSV 落盘（L2）。
  可只要 pandas 里已经有一张表，把它**原样**拿回来才是最省事的。
- **图像**：matplotlib / PIL 的产物根本不是值，是字节；JSON 装不下，而 notebook 用户
  要的是**看见**图。没有这条路，`.show()` 之后只能自己存盘再 `open`。

这两件事的共性：它们不是"值"，而是**数据栈的两种货币**。要么按货币的方式编码，
要么就永远出不去。

## 2. 表格：列式传输，pandas 是硬前提

### 2.1 为什么是列式

传输形状定为：

```json
{"op": "table-in", "name": "df",
 "columns": ["a", "b"], "columns-data": [[1, 2, 3], ["x", "y", "z"]]}
```

不是行式（`[{"a":1,"b":"x"}, …]`）。理由三条，按重要性排：

1. **与两端的布局一致**。pandas 的 DataFrame 与 Arrow 的 RecordBatch 都是列存的；
   列式 JSON 不需要转置，Python 侧 `pd.DataFrame({c: data[i]})` 一行到位。
2. **类型不漂**。JSON 数字过桥仍然是 `Int` / `Num`，Rakuish 的 `Table.new` 自带推断
   （`!infer-type`），所以 `int` 列回来还是 `int` —— 行式方案里常见的"全变字符串"
   在列式下不会发生，因为每列的值是同质的、一起过桥。
3. **键不重复**。行式每行都要重复一遍列名，列式只在 `columns` 里出现一次。

### 2.2 为什么必须 pandas（而不是"有就用、没有就退化"）

Python 侧 `table-in` 的第一件事是 `import pandas`，失败就直接报
`表格直传需要 pandas（pip install pandas）`。

不做"没有 pandas 就用 dict-of-lists 凑合"，理由是**这会把契约变成两套**：
`df['c'] = df['a'] * 10` 这类用法只有 DataFrame 支持；退化实现要么静默不支持，
要么在用户写第二行时才炸。表格直传的意义就是"进数据栈"，进不去就应该说清楚，
和 ADR-0073 §3.1「不能 JSON 化就明确拒绝」是同一条原则。

### 2.3 回传只认四种形状

`table-out` 接受 `DataFrame` / `Series` / `list[dict]` / `dict[str, list]`，
其余（含单个数字、自定义类）一律报错并说明"只认这四种"。
`py-get-table('42')` 返回 `Nil` 而不是抛 —— 与 `py-eval` 的 `Result` 语义保持一致：
调用方拿到的是"没有表"，不是异常。

单元格归一（`_scalar`）：`NaN → null`；`bytes → base64`；有 `isoformat` 的
（`Timestamp` / `datetime` / `date`）转 ISO 字符串；numpy 标量走 `.item()`；
其余 `str()`。

## 3. 图像：base64 过桥，魔数识别

### 3.1 线格式必须是 base64

Jupyter 的协议对 `image/*` 要求 **base64 字符串**（不是二进制、不是 data URL）。
所以 `image-out` 回的是：

```json
{"ok": true, "mime": "image/png", "base64": "iVBORw0K…", "bytes": 51}
```

`bytes` 单独给，是为了终端摘要能用（`51 B` / `1.2 KB`）而不用先解码。

### 3.2 认四种输入，按魔数判类型

`image-out` 接受：图形对象（有 `savefig`，如 matplotlib `Figure`）、PIL `Image`
（`type(v).__module__` 以 `PIL` 开头且能 `save`）、图片字节、图片文件路径。

**类型判定看魔数，不看扩展名、也不看类名**：PNG `\x89PNG\r\n\x1a\n`、JPEG `\xff\xd8\xff`、
GIF87a/89a；SVG 没有魔数，退一步看开头是不是 `<svg` 或含 `<svg` 的 XML。
判不出来就报错，并把前 8 字节带上 —— 只说"不行"等于没说。

### 3.3 展示：一个 `to-mime` 接通整条富输出链

`Image` 类实现 `method to-mime(--> Hash)`：

```raku
%m{'text/plain'} = self.Str;      # 终端摘要，零 ANSI
%m{$!mime}       = $!data;        # base64，给富前端
```

这不是给桥专用的通道 —— 它就是 ADR-0048 P1 的对象协议。于是：

```
Image → to-mime → bundle-from-mime → Bundle.extra-mime
      → Bundle.to-mime → 线上 mime 字典（image/png）
      → kernel._mime_payload → Jupyter data
```

实测（`t/99` 第 21/22 条）：`bundle-from(Result.new(value => $img)).to-hash(:mime)`
的 `mime` 字典里同时有 `text/plain` 与 `image/png`，`content` 是那条摘要。
**没有为图像加一条新的展示分支** —— 用的是已有的对象协议，这是 0.124.0 那次
`extra-mime` 设计的分红。

### 3.4 终端不显示图，但要说清

TTY 里显示不了 PNG，所以 `Str` 是
`py-image image/png（51 B；终端不显示，notebook / html 里可见）`。
这句话是有用的：它告诉用户"东西拿到了，只是这儿看不见"，而不是让用户以为桥失败了。

## 4. 没采用的方案

- **表格走 Arrow / Parquet**（L2 货币）：要两侧都装 pyarrow 与 Arrow::IPC，
  而列式 JSON 已经能保住类型；大表本来就该走 `open-data` / DuckDB 那条 L2 路。
  真需要时再加一条 `table-arrow` op，不动现在的契约。
- **表格退化实现**（无 pandas 时用 dict-of-lists）：见 §2.2，会把契约变成两套。
- **图像回 data URL**（`data:image/png;base64,…`）：Jupyter / html 两侧都要再剥一次前缀，
  徒增一个解析点；`Bundle` 里 MIME 已经是键，不需要自描述。
- **图像回"文件路径 + open"**：那是 L2 的做法，且把临时文件的清理责任推给用户。
- **支持任意 PIL 格式 / 动图**：GIF 只按魔数认，不保证动画帧；够用就好。
- **把 `Table` 直接包成 pandas 句柄长期持有**：违反 ADR-0073 §3.1（只传数据）。

## 5. 不变量

1. 表格**列式**传输（`columns` + `columns-data`），两数组长度必须一致，否则报错。
2. 表格直传的硬前提是 pandas；缺 pandas 时给可照做的报错，不退化。
3. `py-get-table` / `py-get-image` 在结果形状不对时返回 `Nil`（不抛、不返回半成品）。
4. 图像类型按**魔数**判定；判不出来时错误里带前 8 字节。
5. `Image.to-mime` 至少给 `text/plain`（摘要）+ 一个 `image/*`（base64）。
6. 终端摘要零 ANSI、不含 base64。
7. 单元格归一：`NaN → null`、`bytes → base64`、时间 → ISO、numpy 标量 → `.item()`。
8. 没有 Python 3 / 没有 pandas 时测试 skip 且 `exit 0`。

## 6. 下一步

- 大表（> 10 万行）走 Arrow 的 `table-arrow` op：需要时再加，属于同一族 op 的扩展。
- 图像回流到**终端**：等宽终端里能用半块字符画图的库（`chafa` / `viu`）存在，
  但那是终端能力问题，不是桥的问题；要做也应该做成 `Display` 的一个降级档，而不是桥。
- 交互命令（`py`）仍是 Raku API 之外的空白，见 ADR-0073 §7 的待定。
