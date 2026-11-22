"""ipykernel wrapper that bridges Jupyter messages to ``rakuish-notebook``.

Design notes
------------
* We do NOT re-implement MIME negotiation.  ``rakuish-notebook`` already returns
  a complete ``display.mime`` bundle (text/plain, text/markdown, text/html,
  application/json).  The wrapper just forwards it; the only conversion is
  ``application/json``, whose wire value is a JSON *string* while Jupyter wants
  the decoded object.
* ``execution_count`` comes from the Raku session, never from the base class:
  Rakuish does not number failed cells, so letting ipykernel increment its own
  counter would desynchronise ``In[n]`` / ``Out[n]``.
* The bridge is a long-lived process, so variables, ``use`` imports and ``Out``
  persist across cells.  A single lock serialises stdio access.
"""

from __future__ import annotations

import json
import os
import shlex
import subprocess
import threading
from typing import Any

from ipykernel.kernelbase import Kernel

DEFAULT_BRIDGE = "rakuish-notebook"


class RakuishKernel(Kernel):
    implementation = "rakuish"
    language = "raku"
    language_info = {
        "name": "raku",
        "mimetype": "text/x-raku",
        "file_extension": ".raku",
        "codemirror_mode": "raku",
        "pygments_lexer": "raku",
    }
    banner = "Rakuish — Raku 交互式内核"

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)

        # RAKUISH_NOTEBOOK may be a command line, e.g.
        #   "raku -Ilib bin/rakuish-notebook"
        # for running straight from a source tree.  shlex.split handles quotes.
        command = shlex.split(os.environ.get("RAKUISH_NOTEBOOK", DEFAULT_BRIDGE))
        if not command:
            raise RuntimeError("RAKUISH_NOTEBOOK 是空命令")

        try:
            self.bridge = subprocess.Popen(
                command,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                bufsize=1,
            )
        except OSError as exc:
            raise RuntimeError(f"无法启动 rakuish 桥 {command!r}: {exc}") from exc

        self._lock = threading.RLock()
        self._stderr_tail: list[str] = []
        threading.Thread(target=self._pump_stderr, name="rakuish-stderr", daemon=True).start()

        # The Raku side emits one `ready` frame before any request.
        ready = self._read_frame()
        if ready.get("event") != "ready":
            raise RuntimeError(f"桥接器首帧不是 ready: {ready!r}")
        self.implementation_version = str(ready.get("version", "0.0.0"))
        self.banner = (
            f"Rakuish {self.implementation_version} — Raku 交互式内核\n"
            f"  {ready.get('banner') or ''}"
        ).rstrip()

    @property
    def kernel_info(self) -> dict:
        # ipykernel 7 advertises "debugger" whenever debugpy happens to be
        # installed, and "kernel subshells" by default.  Neither works here:
        # don't claim a capability the Raku side does not implement.
        info = super().kernel_info
        info["supported_features"] = []
        return info

    # ── stdio plumbing ─────────────────────────────────────────────────
    def _pump_stderr(self) -> None:
        assert self.bridge.stderr is not None
        for raw in self.bridge.stderr:
            line = raw.rstrip()
            self._stderr_tail.append(line)
            del self._stderr_tail[:-20]
            try:
                self.log.warning("[rakuish-notebook] %s", line)
            except Exception:
                pass

    def _read_frame(self) -> dict:
        assert self.bridge.stdout is not None
        line = self.bridge.stdout.readline()
        if not line:
            tail = " | ".join(self._stderr_tail[-5:])
            raise RuntimeError(f"rakuish-notebook 已退出（stderr: {tail}）")
        try:
            frame = json.loads(line)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"桥接器返回了非 JSON 行: {line[:200]!r}") from exc
        if not isinstance(frame, dict):
            raise RuntimeError(f"桥接器返回的不是对象: {frame!r}")
        return frame

    def _ask(self, request: dict) -> dict:
        assert self.bridge.stdin is not None
        with self._lock:
            self.bridge.stdin.write(json.dumps(request, ensure_ascii=False) + "\n")
            self.bridge.stdin.flush()
            return self._read_frame()

    # ── ipykernel hooks ────────────────────────────────────────────────
    def do_execute(
        self,
        code: str,
        silent: bool,
        store_history: bool = True,
        user_expressions: dict | None = None,
        allow_stdin: bool = False,
    ) -> dict:
        reply = self._ask({"op": "execute", "code": code, "silent": bool(silent)})
        count = int(reply.get("execution_count") or self.execution_count)
        ok = bool(reply.get("ok"))
        out = reply.get("out") or ""
        err = reply.get("err") or ""

        if silent:
            return {
                "status": "ok" if ok else "error",
                "execution_count": count,
                "payload": [],
                "user_expressions": {},
            }

        # stdout/stderr are stream events; display is a separate execute_result.
        if out:
            self.send_response(
                self.iopub_socket, "stream", {"name": "stdout", "text": out}
            )
        if err:
            self.send_response(
                self.iopub_socket, "stream", {"name": "stderr", "text": err}
            )

        display = reply.get("display") or {}
        data = dict(display.get("mime") or {})
        # Wire format carries JSON as text; Jupyter wants a decoded value.
        raw_json = data.get("application/json")
        if isinstance(raw_json, str):
            try:
                data["application/json"] = json.loads(raw_json)
            except (ValueError, TypeError):
                pass  # leave the string; still better than dropping the MIME
        data.setdefault("text/plain", display.get("content") or "")

        # An empty cell (e.g. `cd`) has no display payload — don't draw a blank box.
        if any(str(value).strip() for value in data.values()):
            self.send_response(
                self.iopub_socket,
                "execute_result",
                {"data": data, "metadata": {}, "execution_count": count},
            )

        if not ok:
            message = err or display.get("content") or "执行失败"
            self.send_response(
                self.iopub_socket,
                "error",
                {
                    "ename": "RakuishError",
                    "evalue": message,
                    "traceback": [message],
                },
            )
            return {
                "status": "error",
                "ename": "RakuishError",
                "evalue": message,
                "traceback": [message],
                "execution_count": count,
                "payload": [],
                "user_expressions": {},
            }

        return {
            "status": "ok",
            "execution_count": count,
            "payload": [],
            "user_expressions": {},
        }

    def do_complete(self, code: str, cursor_pos: int) -> dict:
        reply = self._ask({"op": "complete", "code": code, "cursor_pos": cursor_pos})
        return {
            "status": "ok",
            "matches": list(reply.get("matches") or []),
            # Rakuish candidates replace the whole line, so start is always 0.
            "cursor_start": int(reply.get("cursor_start", 0)),
            "cursor_end": int(reply.get("cursor_end", cursor_pos)),
            "metadata": {},
        }

    def do_inspect(
        self,
        code: str,
        cursor_pos: int,
        detail_level: int = 0,
        omit_sections: tuple[str, ...] = (),
    ) -> dict:
        reply = self._ask(
            {"op": "inspect", "code": code, "cursor_pos": cursor_pos}
        )
        return {
            "status": "ok",
            "found": bool(reply.get("found")),
            "data": {"text/plain": reply.get("text") or ""},
            "metadata": {},
        }

    def do_is_complete(self, code: str) -> dict:
        reply = self._ask({"op": "is_complete", "code": code})
        return {
            "status": reply.get("status", "complete"),
            "indent": reply.get("indent", ""),
        }

    def do_shutdown(self, restart: bool) -> dict:
        try:
            self._ask({"op": "shutdown"})
        except Exception:
            pass
        try:
            assert self.bridge.stdin is not None
            self.bridge.stdin.close()
            self.bridge.wait(timeout=5)
        except Exception:
            pass
        return {"status": "ok", "restart": restart}
