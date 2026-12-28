"""端到端冒烟：官方 mcp Python 客户端连 rakuish mcp stdio 服务器。

跑法：python3.15 tmp-smoke/mcp-client.py
退出码 0 = initialize / tools/list / tools/call 全流程通过。
"""
import asyncio
import os
import sys

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(REPO, "bin", "rakuish")
LIB = os.path.join(REPO, "lib")


async def main() -> int:
    env = dict(os.environ)
    env["RAKUISH_AUDIT"] = os.path.join(REPO, "tmp-smoke", "mcp-audit.jsonl")
    env["RAKUISH_NO_RC"] = "1"
    params = StdioServerParameters(
        command=sys.executable if False else "C:/rakudo/bin/raku.exe",
        args=["-I", LIB, BIN, "mcp"],
        env=env,
    )
    fails = []

    async with stdio_client(params) as (read, write):
        async with ClientSession(read, write) as session:
            init = await session.initialize()
            print("server:", init.server_info.name, init.server_info.version,
                  "protocol:", init.protocol_version)
            if init.server_info.name != "rakuish":
                fails.append("serverInfo.name != rakuish")

            tools = await session.list_tools()
            names = [t.name for t in tools.tools]
            print("tools:", ",".join(names))
            if "eval" not in names:
                fails.append("tools/list 缺 eval")

            # 持久性：两次 eval 共享会话变量
            r1 = await session.call_tool("eval", {"code": "my $v = 6 * 7"})
            t1 = r1.content[0].text
            print("eval 1:", t1)
            if "42" not in t1:
                fails.append(f"eval 1 应得 42，得到 {t1!r}")

            r2 = await session.call_tool("eval", {"code": "$v + 1"})
            t2 = r2.content[0].text
            print("eval 2:", t2)
            if "43" not in t2:
                fails.append(f"会话持久失败：$v+1 应得 43，得到 {t2!r}")

            # `!` 外部命令
            r3 = await session.call_tool("eval", {"code": "!echo mcp-shell-ok"})
            t3 = r3.content[0].text
            print("eval !:", t3)
            if "mcp-shell-ok" not in t3:
                fails.append(f"`!` 命令失败：{t3!r}")

            # 错误是 isError 内容，不是协议错误
            r4 = await session.call_tool("eval", {"code": "die 'boom-mcp'"})
            t4 = r4.content[0].text
            is_err = bool(r4.is_error)
            print("eval die isError:", is_err, "text:", t4[:120].replace("\n", " | "))
            if not is_err:
                fails.append("die 应该返回 isError=True")
            if "boom-mcp" not in t4:
                fails.append(f"错误文本应包含 boom-mcp：{t4!r}")

            # 未知工具 → JSON-RPC error（1.49.0 / ADR-0104：-32602，不再 isError）
            try:
                await session.call_tool("no-such-tool", {})
                fails.append("未知工具应抛 JSON-RPC error（-32602）")
            except Exception:
                print("unknown tool -32602: ok")

            # session(what=...) 只读内省（1.49.0 工具面收敛）
            r6 = await session.call_tool("session", {"what": "inspect", "name": "Bool"})
            print("inspect Bool:", r6.content[0].text[:60].replace("\n", " | "))
            r7 = await session.call_tool("session", {"what": "info"})
            print("info:", r7.content[0].text.replace("\n", " | "))
            r8 = await session.call_tool("session", {"what": "capabilities"})
            print("capabilities:", r8.content[0].text[:60].replace("\n", " | "))

    # 审计分账
    apath = os.path.join(REPO, "tmp-smoke", "mcp-audit.jsonl")
    if os.path.exists(apath):
        with open(apath, encoding="utf-8") as fh:
            entries = [l for l in fh.read().splitlines() if l.strip()]
        x_mcp = sum(1 for l in entries if '"x-mcp"' in l)
        print("audit x-mcp entries:", x_mcp)
        if x_mcp == 0:
            fails.append("审计里没有 origin=x-mcp 记录")
    else:
        fails.append("审计文件没写出来")

    if fails:
        print("FAILURES:")
        for f in fails:
            print("  -", f)
        return 1
    print("ALL OK")
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
