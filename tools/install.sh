#!/usr/bin/env bash
# 安装 Rakuish 到当前 Raku 环境（zef）
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"

# 入口可执行位（shebang 是 #!/usr/bin/env raku，直接跑要靠它）
chmod +x bin/rakuish

if ! command -v zef >/dev/null 2>&1; then
    echo "未找到 zef。请先安装 Raku 工具链（rakubrew / rakudo 自带 zef）。" >&2
    exit 1
fi

# Windows：zef 安装会覆盖 site\bin\rakuish.exe。若有 Rakuish 会话还在跑，
# Windows 会以 "resource busy or locked" 失败 —— 先给可操作的提示，
# 而不是让用户对着 zef 的报错猜（HANDOFF §2 记过这个坑）。
case "$(uname -s 2>/dev/null || true)" in
    MINGW*|MSYS*|CYGWIN*)
        if command -v tasklist.exe >/dev/null 2>&1 &&
           tasklist.exe /FI "IMAGENAME eq rakuish.exe" /NH 2>/dev/null | grep -qi 'rakuish\.exe'; then
            echo "检测到正在运行的 rakuish.exe。" >&2
            echo "Windows 下安装会覆盖 site\\bin\\rakuish.exe，文件被占用会让 zef 失败。" >&2
            echo "请先退出所有 Rakuish 会话；确认无需保存时也可执行：" >&2
            echo "    taskkill /IM rakuish.exe /F" >&2
            exit 1
        fi
        ;;
esac

echo "==> 用 zef 安装 Rakuish（读取 META6.json；运行期依赖见该文件的 depends）"
zef install .

echo
echo "完成。之后可直接运行："
echo "    rakuish                 # REPL：Raku 表达式 + ! argv"
echo "    rakuish -e '1 + 1'      # 求值一段 Raku"
echo "    rakuish foo.raku        # 跑 Raku 脚本（已预加载 DSL）"
echo "    # 或：raku $here/bin/rakuish"
