#!/usr/bin/env bash
# 安装 Rakuish 到当前 Raku 环境（zef）
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"

# 确保启动器与 shell 引擎都有可执行位（引擎由 run-engine 直接 exec）
# bin/rakuish 是 V3 默认入口；bin/rakuish-v2 是 v2 兼容入口（--v2 转发目标）
chmod +x bin/rakuish bin/rakuish-v2 bin/rakuish-v3 bin/rakuish-agent bin/rakuish-sh

if ! command -v zef >/dev/null 2>&1; then
    echo "未找到 zef。请先安装 Raku 工具链（rakubrew / rakudo 自带 zef）。" >&2
    exit 1
fi

echo "==> 用 zef 安装 Rakuish（读取 META6.json，自动拉取 Prompt / Commands 依赖）"
zef install .

echo
echo "完成。之后可直接运行："
echo "    rakuish                 # V3：Raku 原生 REPL（Raku 表达式 + ! argv）"
echo "    rakuish --v2 [args...]  # v2 兼容入口（%magic / !bash 子集）"
echo "    rakuish --agent --help  # V3 Agent（结构化 op）"
echo "    # 或：raku $here/bin/rakuish"
