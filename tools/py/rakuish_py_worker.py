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
import io
import json
import os
import sys
import traceback

NAMESPACE = {"__name__": "__rakuish__"}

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


def handle(req: dict) -> str:
    op = req.get("op")
    if op == "table-in":
        return handle_table_in(req)
    if op == "table-out":
        return handle_table_out(req)
    if op == "image-out":
        return handle_image_out(req)

    code = req.get("code")
    if not isinstance(code, str):
        return fail("请求缺 code（字符串）")
    mode = req.get("mode") or "eval"
    try:
        if mode == "exec":
            exec(compile(code, "<rakuish-py>", "exec"), NAMESPACE)  # noqa: S102
            return ok(None)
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

    try:
        return ok(value)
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
