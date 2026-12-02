#!/usr/bin/env python3
"""Rakuish ↔ Python 常驻 worker（0.158.0 / V-367 / ADR-0073，0.159.0 起加表格与图像）。

协议：一行一个 JSON 请求，一行一个 JSON 响应。**只传数据，不传对象句柄** ——
这也是本桥唯一的一条硬契约：返回值必须能 JSON 化（或按表格 / 图像的专门调制编码），
否则拒绝并把理由说清楚，而不是把 Python 对象偷偷包成句柄。

请求（`op` 省略 = 表达式 / 语句）：

    {"code": "<表达式或语句>", "mode": "eval" | "exec"}
    {"op": "table-in",  "name": "df", "columns": ["a", "b"], "columns-data": [[1,2],[3,4]]}
    {"op": "table-out", "code": "<表达式>"}
    {"op": "image-out", "code": "<表达式>"}
    {"op": "quit"}

响应：

    {"ok": true,  "value": <JSON 值>}
    {"ok": true,  "columns": [...], "columns-data": [[...], ...], "types": [...]}
    {"ok": true,  "mime": "image/png", "base64": "...", "bytes": 1234}
    {"ok": false, "err": "<类型>: <消息>"}

命名空间是**常驻**的：连续两次 eval/exec 共享同一批变量 —— 这正是"值级借用"
与"进程级借用"的区别（每次起一个新进程就只能传值，不能积累栈）。

三件事在这里各有取舍（ADR-0074）：
  · 表格**列式**传输（不是行式 JSON）：列式与 pandas / Arrow 的布局一致，
    省一次转置，也避免每行一个 dict 的键重复开销。
  · 表格**要 pandas**：没有 pandas 就不假装支持 —— 直传的意义就是进数据栈，
    给一句能照做的报错比给半个实现有用。
  · 图像**按字节**回来（base64）：不猜图形的语义，只认 PNG/JPEG/SVG 的魔数，
    以及"能 savefig / save 的图形对象"。

stderr 不参与协议（留给 Python 自己的警告），调用方可以照读。
"""

import base64
import contextlib
import io
import json
import os
import sys
import traceback

NAMESPACE = {"__name__": "__rakuish__"}

# matplotlib 的默认后端在这台机器上是 tkagg（会去开窗口）。worker 是**无界面**的
# 取图管道：每次画图都弹一个窗口既慢又泄漏，所以默认压到 Agg。
# 用 setdefault 而不是强写 —— 用户显式设了 MPLBACKEND 就尊重他。
os.environ.setdefault("MPLBACKEND", "Agg")

# 图像按魔数识别，不靠扩展名、也不靠对象的类名（类名不可靠，魔数可靠）。
MAGIC = (
    (b"\x89PNG\r\n\x1a\n", "image/png"),
    (b"\xff\xd8\xff", "image/jpeg"),
    (b"GIF87a", "image/gif"),
    (b"GIF89a", "image/gif"),
)


def fail(message: str) -> str:
    return json.dumps({"ok": False, "err": message}, ensure_ascii=False)


def ok(value=None, **extra) -> str:
    payload = {"ok": True, "value": value}
    payload.update(extra)
    return json.dumps(payload, ensure_ascii=False)


def sniff_mime(blob: bytes) -> str:
    for magic, mime in MAGIC:
        if blob.startswith(magic):
            return mime
    head = blob[:256].lstrip()
    if head.startswith(b"<svg") or (head.startswith(b"<?xml") and b"<svg" in blob[:1024]):
        return "image/svg+xml"
    return ""


# ── 表格 ─────────────────────────────────────────────────────────────
def _need_pandas():
    try:
        import pandas as pd
    except ImportError:
        raise RuntimeError(
            "表格直传需要 pandas（pip install pandas）"
        ) from None
    return pd


def _column_payload(obj) -> dict:
    """把对象转成列式 JSON：{"columns": [...], "columns-data": [[...], ...]}。"""
    pd = None
    try:
        import pandas as pd  # noqa: F401
    except ImportError:
        pd = None

    if pd is not None and isinstance(obj, pd.DataFrame):
        cols = [str(c) for c in obj.columns]
        data = [[_scalar(v) for v in obj[c].tolist()] for c in obj.columns]
        return {"columns": cols, "columns-data": data}
    if pd is not None and isinstance(obj, pd.Series):
        return {"columns": [str(obj.name or "value")],
                "columns-data": [[_scalar(v) for v in obj.tolist()]]}
    # list[dict] —— 最常见的"手工表格"
    if isinstance(obj, list) and obj and all(isinstance(r, dict) for r in obj):
        cols = []
        for row in obj:
            for key in row:
                if str(key) not in cols:
                    cols.append(str(key))
        return {"columns": cols,
                "columns-data": [[_scalar(row.get(c)) for row in obj] for c in cols]}
    # dict[str, list]
    if isinstance(obj, dict) and obj and all(isinstance(v, (list, tuple)) for v in obj.values()):
        cols = [str(k) for k in obj]
        return {"columns": cols,
                "columns-data": [[_scalar(v) for v in obj[k]] for k in obj]}
    raise TypeError(
        "表格结果只认 DataFrame / Series / list[dict] / dict[str, list]"
        f"（得到 {type(obj).__name__}）"
    )


def _scalar(v):
    """单元格：保持 JSON 能表示 —— 时间与缺失值都归一，其余原样。"""
    if v is None:
        return None
    if isinstance(v, (str, bool, int)):
        return v
    if isinstance(v, float):
        return v if v == v else None          # NaN → null
    if isinstance(v, (bytes, bytearray)):
        return base64.b64encode(bytes(v)).decode("ascii")
    # pandas / numpy 的标量与时间戳：走各自的 ISO 或原生转换
    iso = getattr(v, "isoformat", None)
    if callable(iso):
        try:
            return iso()
        except (TypeError, ValueError):
            pass
    item = getattr(v, "item", None)           # numpy 标量
    if callable(item):
        try:
            return item()
        except (TypeError, ValueError):
            pass
    return str(v)


def handle_table_in(req: dict) -> str:
    name = req.get("name")
    if not isinstance(name, str) or not name:
        return fail("table-in 缺 name（表在 Python 侧的变量名）")
    columns = req.get("columns")
    data = req.get("columns-data")
    if not isinstance(columns, list) or not isinstance(data, list):
        return fail("table-in 要 columns（列名）与 columns-data（每列一个数组）")
    if len(columns) != len(data):
        return fail(f"table-in 列数不一致：columns={len(columns)} columns-data={len(data)}")
    try:
        pd = _need_pandas()
    except RuntimeError as exc:
        return fail(str(exc))
    try:
        frame = pd.DataFrame({str(c): data[i] for i, c in enumerate(columns)})
    except Exception as exc:  # noqa: BLE001
        return fail(f"建 DataFrame 失败：{type(exc).__name__}: {exc}")
    NAMESPACE[name] = frame
    return ok(None, rows=int(frame.shape[0]), columns=int(frame.shape[1]))


def handle_table_out(req: dict) -> str:
    code = req.get("code")
    if not isinstance(code, str):
        return fail("table-out 缺 code（表达式）")
    try:
        value = eval(compile(code, "<rakuish-py>", "eval"), NAMESPACE)  # noqa: S307
    except Exception as exc:  # noqa: BLE001
        return fail(f"{type(exc).__name__}: {exc}")
    try:
        payload = _column_payload(value)
    except TypeError as exc:
        return fail(str(exc))
    return ok(None, **payload)


# ── 图像 ─────────────────────────────────────────────────────────────
def _image_bytes(value):
    """把值变成 (bytes, mime)。认四种：图形对象 / PIL 图 / 原始字节 / 文件路径。"""
    # matplotlib Figure：有 savefig
    savefig = getattr(value, "savefig", None)
    if callable(savefig):
        buf = io.BytesIO()
        savefig(buf, format="png")
        return buf.getvalue(), "image/png"
    # PIL Image：有 save，且模块名以 PIL 开头（不靠类名猜）
    saver = getattr(value, "save", None)
    if callable(saver) and type(value).__module__.startswith("PIL"):
        buf = io.BytesIO()
        saver(buf, format="PNG")
        return buf.getvalue(), "image/png"
    if isinstance(value, (bytes, bytearray)):
        blob = bytes(value)
        mime = sniff_mime(blob)
        if not mime:
            raise TypeError(
                "字节流不像图片：只认 PNG / JPEG / GIF / SVG 的魔数"
                f"（前 8 字节 {blob[:8]!r}）"
            )
        return blob, mime
    if isinstance(value, str) and os.path.isfile(value):
        with open(value, "rb") as fh:
            blob = fh.read()
        mime = sniff_mime(blob)
        if not mime:
            raise TypeError(f"文件不像图片（魔数不匹配）：{value}")
        return blob, mime
    raise TypeError(
        "图像结果只认 图形对象（savefig）/ PIL Image / 图片字节 / 图片文件路径"
        f"（得到 {type(value).__name__}）"
    )


# ── mime 包（0.161.0 / V-370 / ADR-0076）────────────────────────────────
#
# 图表生态不只有 matplotlib，也不只有 PNG。Jupyter 早就定了「对象自己说能显示成
# 什么」的协议：`_repr_mimebundle_` / `_repr_html_` / `_repr_png_` / `_repr_svg_`
# / `_repr_json_`。凡是为 notebook 写过的库（plotly、altair、bokeh、pandas Styler、
# sympy…）都实现了其中几个 —— 照这个协议问一遍，等于**一次性接上整个生态**，
# 不用为每个库写适配器。
#
# 顺序有意如此：多 mime 的 bundle 优先（信息最全），单 mime 钩子按"富到穷"排，
# 最后才是 matplotlib 的 savefig（它不在 Jupyter 协议里，是图形对象自己的方法）。

MAX_MIME_CHARS = 1_000_000      # 单个 mime 的字符上限（REPL 里贴 3 MB HTML 没意义）
MIME_CHAR_CAP_NOTE = "（超过 1,000,000 字符，已丢弃）"


def _text_of(payload, mime: str):
    """把钩子返回值规整成 (文本, 是否已 base64)。"""
    if payload is None:
        return None, False
    if isinstance(payload, (bytes, bytearray)):
        raw = bytes(payload)
        if mime.startswith("image/"):
            return base64.b64encode(raw).decode("ascii"), True
        try:
            return raw.decode("utf-8"), False
        except UnicodeDecodeError:
            return None, False
    if isinstance(payload, str):
        return payload, False
    if isinstance(payload, (dict, list, int, float, bool)):
        return json.dumps(payload, ensure_ascii=False), False
    return str(payload), False


def _repr_bundle(value):
    """按 Jupyter 协议问「你能显示成什么」，拿不到就返回 None。"""
    fn = getattr(value, "_repr_mimebundle_", None)
    if callable(fn):
        out = None
        for args in ((None, None), ()):
            try:
                out = fn(*args)
                break
            except TypeError:
                continue
            except Exception:  # noqa: BLE001
                out = None
                break
        if isinstance(out, tuple):
            out = out[0] if out else None
        if isinstance(out, dict) and out:
            bundle = {}
            dropped = []
            for mime, payload in out.items():
                text, is_b64 = _text_of(payload, str(mime))
                if text is None:
                    continue
                if len(text) > MAX_MIME_CHARS:
                    dropped.append(f"{mime}({len(text)} 字符)")
                    continue
                bundle[str(mime)] = text
            if bundle:
                return bundle, dropped
    # 单 mime 钩子：按"富到穷"排
    for attr, mime in (
        ("_repr_png_", "image/png"),
        ("_repr_svg_", "image/svg+xml"),
        ("_repr_html_", "text/html"),
        ("_repr_json_", "application/json"),
        ("_repr_latex_", "text/latex"),
    ):
        hook = getattr(value, attr, None)
        if not callable(hook):
            continue
        try:
            payload = hook()
        except Exception:  # noqa: BLE001
            continue
        text, _ = _text_of(payload, mime)
        if not text:
            continue
        dropped = []
        if len(text) > MAX_MIME_CHARS:
            dropped.append(f"{mime}({len(text)} 字符)")
            continue
        return {mime: text}, dropped
    # matplotlib Figure 不在 Jupyter 协议里（它自己也不实现 _repr_png_），
    # 但它有 savefig —— 这是 PNG 的通用出口。
    savefig = getattr(value, "savefig", None)
    if callable(savefig):
        try:
            buf = io.BytesIO()
            savefig(buf, format="png")
            return {"image/png": base64.b64encode(buf.getvalue()).decode("ascii")}, []
        except Exception:  # noqa: BLE001
            return None
    return None


def _plot_hint():
    """画完图但表达式不是图时的下一步建议（诊断，不是魔法）。"""
    plt = sys.modules.get("matplotlib.pyplot")
    if plt is None:
        return ""
    try:
        if plt.get_fignums():
            return "；你刚画过图：用 `py --image plt.gcf()` 或 `py --mime plt.gcf()` 取图"
    except Exception:  # noqa: BLE001
        pass
    return ""


def handle_mime_out(req: dict) -> str:
    code = req.get("code")
    if not isinstance(code, str):
        return fail("mime-out 缺 code（表达式）")
    try:
        value = eval(compile(code, "<rakuish-py>", "eval"), NAMESPACE)  # noqa: S307
    except Exception as exc:  # noqa: BLE001
        return fail(f"{type(exc).__name__}: {exc}")
    got = _repr_bundle(value)
    if got is None:
        return fail(
            "这个对象没有可显示的 mime（只认 Jupyter 的 _repr_mimebundle_ / "
            "_repr_png_ / _repr_svg_ / _repr_html_ / _repr_json_ / _repr_latex_，"
            "以及 matplotlib 的 savefig）"
            f"{_plot_hint()}"
        )
    bundle, dropped = got
    return ok(None, **{"mime-bundle": bundle, "dropped": dropped})

def handle_image_out(req: dict) -> str:
    code = req.get("code")
    if not isinstance(code, str):
        return fail("image-out 缺 code（表达式）")
    try:
        value = eval(compile(code, "<rakuish-py>", "eval"), NAMESPACE)  # noqa: S307
    except Exception as exc:  # noqa: BLE001
        return fail(f"{type(exc).__name__}: {exc}")
    try:
        blob, mime = _image_bytes(value)
    except TypeError as exc:
        return fail(str(exc))
    return ok(None,
              mime=mime,
              base64=base64.b64encode(blob).decode("ascii"),
              bytes=len(blob))


# ── Arrow 专线（0.160.0 / V-369 / ADR-0075）────────────────────────────
#
# 列式 JSON 适合几万行以内：一次全量过内存，没有压缩，也没有列式统计。
# 再大就该用数据栈自己的交换格式 —— Arrow IPC 文件。这条专线只做"搬"，
# 不做语义：读写都交给 pyarrow，Raku 侧的读写是自研纯 Raku（ADR-0043）。
#
# 为什么是**文件**而不是管道：Raku 侧的 Arrow 实现读的是文件格式（footer 在尾部，
# 需要随机访问）；管道只支持 stream 格式，且要求分块边界对齐。用临时文件换取
# "两边都能独立验证"。


def _need_pyarrow():
    try:
        import pyarrow as pa
        import pyarrow.ipc as ipc
    except ImportError:
        raise RuntimeError("Arrow 专线需要 pyarrow（pip install pyarrow）") from None
    return pa, ipc


def arrow_available() -> bool:
    try:
        _need_pyarrow()
    except RuntimeError:
        return False
    return True


def handle_table_in_arrow(req: dict) -> str:
    name = req.get("name")
    path = req.get("path")
    if not isinstance(name, str) or not name:
        return fail("table-in-arrow 缺 name")
    if not isinstance(path, str) or not path:
        return fail("table-in-arrow 缺 path（Raku 侧写好的 .arrow 文件）")
    try:
        _pa, ipc = _need_pyarrow()
        pd = _need_pandas()
    except RuntimeError as exc:
        return fail(str(exc))
    try:
        with open(path, "rb") as fh:
            table = ipc.open_file(fh).read_all()
        frame = table.to_pandas()
    except Exception as exc:  # noqa: BLE001
        return fail(f"读 Arrow 失败：{type(exc).__name__}: {exc}")
    NAMESPACE[name] = frame
    return ok(None, rows=int(frame.shape[0]), columns=int(frame.shape[1]))


def handle_table_out_arrow(req: dict) -> str:
    code = req.get("code")
    path = req.get("path")
    if not isinstance(code, str):
        return fail("table-out-arrow 缺 code（表达式）")
    if not isinstance(path, str) or not path:
        return fail("table-out-arrow 缺 path（要写出的 .arrow 文件）")
    try:
        pa, ipc = _need_pyarrow()
    except RuntimeError as exc:
        return fail(str(exc))
    try:
        value = eval(compile(code, "<rakuish-py>", "eval"), NAMESPACE)  # noqa: S307
    except Exception as exc:  # noqa: BLE001
        return fail(f"{type(exc).__name__}: {exc}")
    try:
        payload = _column_payload(value)
    except TypeError as exc:
        return fail(str(exc))
    # 从列式 JSON 建 pyarrow Table：与 table-out 同一套单元格归一，
    # 所以"能列式回来的"就能 Arrow 回来（反之亦然）。
    try:
        table = pa.table({c: payload["columns-data"][i]
                          for i, c in enumerate(payload["columns"])})
        with ipc.new_file(path, table.schema) as writer:
            writer.write_table(table)
    except Exception as exc:  # noqa: BLE001
        return fail(f"写 Arrow 失败：{type(exc).__name__}: {exc}")
    return ok(None, rows=int(table.num_rows), columns=int(table.num_columns))


def handle_table_out_auto(req: dict) -> str:
    """按行数自己决定用哪条线：小表列式 JSON，大表 Arrow。

    为什么让 Python 侧决定：只有它知道结果有多大。Raku 侧先问一次大小再决定，
    就变成两次往返，还可能拿到"问的时候小、回来变大"的假象。
    """
    code = req.get("code")
    if not isinstance(code, str):
        return fail("table-out-auto 缺 code（表达式）")
    threshold = req.get("threshold", 20000)
    if not isinstance(threshold, int) or threshold < 0:
        threshold = 20000
    try:
        value = eval(compile(code, "<rakuish-py>", "eval"), NAMESPACE)  # noqa: S307
    except Exception as exc:  # noqa: BLE001
        return fail(f"{type(exc).__name__}: {exc}")
    try:
        payload = _column_payload(value)
    except TypeError as exc:
        return fail(str(exc))
    rows = int(payload.get("rows", len(payload["columns-data"][0]) if payload["columns-data"] else 0))
    path = req.get("path")
    if rows >= threshold and isinstance(path, str) and path:
        try:
            pa, ipc = _need_pyarrow()
        except RuntimeError:
            # pyarrow 不在就安心走列式；"大"只是慢一点，不是错误。
            pa = None
        if pa is not None:
            try:
                table = pa.table({c: payload["columns-data"][i]
                                  for i, c in enumerate(payload["columns"])})
                with ipc.new_file(path, table.schema) as writer:
                    writer.write_table(table)
            except Exception as exc:  # noqa: BLE001
                return fail(f"写 Arrow 失败：{type(exc).__name__}: {exc}")
            return ok(None, mode="arrow", rows=int(table.num_rows),
                      columns=int(table.num_columns), path=path)
    # 列式分支：直接把 table-out 的 payload 摊平（`columns` 是名字数组，
    # 不要再传一次整数 `columns=` —— ok() 会报 multiple values）。
    return ok(None, mode="json", rows=rows,
              **{k: payload[k] for k in ("columns", "columns-data")})


def handle(req: dict) -> str:
    op = req.get("op")
    if op == "table-in":
        return handle_table_in(req)
    if op == "table-out":
        return handle_table_out(req)
    if op == "table-out-auto":
        return handle_table_out_auto(req)
    if op == "table-in-arrow":
        return handle_table_in_arrow(req)
    if op == "table-out-arrow":
        return handle_table_out_arrow(req)
    if op == "arrow-available":
        return ok(arrow_available())
    if op == "image-out":
        return handle_image_out(req)
    if op == "mime-out":
        return handle_mime_out(req)

    code = req.get("code")
    if not isinstance(code, str):
        return fail("请求缺 code（字符串）")
    mode = req.get("mode") or "eval"

    # 0.163.0：用户在 py 里 print(...) 是本能操作。以前它的输出直接落到
    # worker 的 stdout —— 也就是协议通道上 —— 应答被冲掉，Raku 侧只看到
    # 「Python worker 回了非 JSON：hello」。现在把 print 收进缓冲区，
    # 作为 stdout 字段随响应回去，由 `!cmd-py` 当普通输出显示。
    buf_out, buf_err = io.StringIO(), io.StringIO()
    try:
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            if mode == "exec":
                exec(compile(code, "<rakuish-py>", "exec"), NAMESPACE)  # noqa: S102
                value = None
            else:
                value = eval(compile(code, "<rakuish-py>", "eval"), NAMESPACE)  # noqa: S307
    except SyntaxError as exc:
        # eval 模式下用户写了语句（如 `x = 1`）是很常见的失误，给出可读提示。
        return fail(f"SyntaxError: {exc.msg}（语句请用 mode=exec）")
    except Exception as exc:  # noqa: BLE001 —— 一切异常都折成响应，不炸 worker
        detail = f"{type(exc).__name__}: {exc}"
        tb = traceback.format_exc().strip().splitlines()
        if tb:
            detail = f"{detail}（{tb[-2].strip() if len(tb) > 1 else tb[-1].strip()}）"
        return fail(detail)

    extra = {}
    printed = buf_out.getvalue()
    warned = buf_err.getvalue()
    if printed:
        extra["stdout"] = printed
    if warned:
        extra["stderr"] = warned

    try:
        return ok(value, **extra)
    except (TypeError, ValueError):
        return fail(
            "值不可 JSON 化：本桥只传数据，不传对象句柄"
            f"（得到 {type(value).__name__}）"
        )


def main() -> int:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            print(fail(f"请求不是合法 JSON：{exc}"), flush=True)
            continue
        if isinstance(req, dict) and req.get("op") == "quit":
            print(ok(None), flush=True)
            return 0
        print(handle(req if isinstance(req, dict) else {}), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
