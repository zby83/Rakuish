"""prompt 延迟探针：复现「结果出来了但 prompt 不出来」。

测两件事：
  1. `ls-table` 首次执行后，结果渲染完 → 下一个 prompt 出现的耗时
  2. 第二次执行的耗时（对比，定位冷启动）

用法（WSL / Linux）：
  python3 tools/prompt-latency-probe.py

复用 ttyprobe.py 的 PTY 驱动。
"""

import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ttyprobe import Pty, PROMPT, base_env, ROOT  # noqa: E402


def run():
    home = tempfile.mkdtemp(prefix="rakuish-latency-")
    env = base_env(home)
    raku = os.environ.get("RAKU") or "raku"
    pty = Pty([raku, os.path.join(ROOT, "bin", "rakuish")], env, ROOT)

    try:
        # 1. 等 REPL 起来（第一个 prompt）
        if not pty.wait_for(PROMPT, timeout=90):
            print("FAIL: REPL 没起来（90s 内没见 prompt）")
            return 1
        pty.settle(quiet=0.8, timeout=15)
        print("ok: REPL 启动到第一个 prompt")

        # 2. 第一次 ls-table：记录 回车 → prompt 再现 的耗时
        pty.write("ls-table")
        pty.settle(0.5, 10)
        t0 = time.time()
        pty.write("\r")
        # 等结果出现（ls-table 的 footer 形如 "N rows x M cols" 或行数提示）
        got_result = pty.wait_for("rows", timeout=60) or pty.wait_for("row", timeout=5)
        t_result = time.time()
        if not got_result:
            print("WARN: 没等到结果关键字，继续等 prompt")
        # 等下一个 prompt（结果之后新出现的 ❯）
        before = pty.text()
        end = time.time() + 60
        t_prompt = None
        while time.time() < end:
            pty.pump(0.2)
            txt = pty.text()
            # 结果出现之后，文本里 prompt 符号数量增加 = 新 prompt 画出来了
            if txt.count(PROMPT) > before.count(PROMPT):
                t_prompt = time.time()
                break
        if t_prompt:
            print(f"第一次 ls-table: 回车→结果 {(t_result - t0):.2f}s, "
                  f"结果→prompt {(t_prompt - t_result):.2f}s")
        else:
            print(f"第一次 ls-table: 回车→结果 {(t_result - t0):.2f}s, "
                  f"结果→prompt >60s 【prompt 没出来！】")

        # 3. 第二次 ls-table 对比
        pty.settle(quiet=0.8, timeout=15)
        pty.write("ls-table")
        pty.settle(0.5, 10)
        t0 = time.time()
        pty.write("\r")
        pty.wait_for("rows", timeout=60) or pty.wait_for("row", timeout=5)
        t_result = time.time()
        before = pty.text()
        end = time.time() + 60
        t_prompt = None
        while time.time() < end:
            pty.pump(0.2)
            if pty.text().count(PROMPT) > before.count(PROMPT):
                t_prompt = time.time()
                break
        if t_prompt:
            print(f"第二次 ls-table: 回车→结果 {(t_result - t0):.2f}s, "
                  f"结果→prompt {(t_prompt - t_result):.2f}s")
        else:
            print(f"第二次 ls-table: 结果→prompt >60s 【prompt 没出来！】")

        return 0
    finally:
        pty.close()


if __name__ == "__main__":
    sys.exit(run())
