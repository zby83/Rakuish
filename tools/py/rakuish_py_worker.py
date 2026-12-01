#!/usr/bin/env python3
"""Rakuish ↔ Python 常驻 worker（0.158.0 / V-367 / ADR-0073）。

协议：一行一个 JSON 请求，一行一个 JSON 响应。**只传数据，不传对象句柄** ——
这也是本桥唯一的一条硬契约：返回值必须能 JSON 化，否则拒绝并把理由说清楚，
而不是把 Python 对象偷偷包成句柄（那会把生命周期、GC、跨语言可变性全引进来）。

请求：
    {"code": "<表达式或语句>", "mode": "eval" | "exec"}

响应：
    {"ok": true,  "value": <JSON 值>}
    {"ok": false, "err": "<类型>: <消息>"}

命名空间是**常驻**的：连续两次 eval/exec 共享同一批变量 —— 这正是"值级借用"
与"进程级借用"的区别（每次起一个新进程就只能传值，不能积累栈）。

stderr 不参与协议（留给 Python 自己的警告），调用方可以照读。
"""

import json
import sys
import traceback

NAMESPACE = {"__name__": "__rakuish__"}


def fail(message: str) -> str:
    return json.dumps({"ok": False, "err": message}, ensure_ascii=False)


def handle(req: dict) -> str:
    code = req.get("code")
    if not isinstance(code, str):
        return fail("请求缺 code（字符串）")
    mode = req.get("mode") or "eval"
    try:
        compiled = compile(code, "<rakuish-py>", "exec" if mode == "exec" else "eval")
        value = eval(compiled, NAMESPACE)  # noqa: S307 —— 本地交互工具，等同 REPL
    except SyntaxError as exc:
        # eval 模式下用户写了语句（如 `x = 1`）是很常见的失误，给出可读提示。
        return fail(f"SyntaxError: {exc.msg}（语句请用 mode=exec）")
    except Exception as exc:  # noqa: BLE001 —— 一切异常都折成响应，不炸 worker
        detail = f"{type(exc).__name__}: {exc}"
        if mode == "exec":
            tb = traceback.format_exc().strip().splitlines()
            if tb:
                detail = f"{detail}（{tb[-2].strip() if len(tb) > 1 else tb[-1].strip()}）"
        return fail(detail)

    # exec 没有值；eval 的值必须能 JSON 化 —— 不能就明确拒绝，绝不返回句柄。
    if mode == "exec":
        return json.dumps({"ok": True, "value": None}, ensure_ascii=False)
    try:
        return json.dumps({"ok": True, "value": value}, ensure_ascii=False)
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
            print(json.dumps({"ok": True, "value": None}), flush=True)
            return 0
        print(handle(req if isinstance(req, dict) else {}), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
