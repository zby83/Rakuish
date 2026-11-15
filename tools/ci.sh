#!/usr/bin/env bash
# tools/ci.sh —— 平台无关的最小 CI 入口（0.80.1 / 发布工程化 A 路线）
#
# 目标：把「42 文件 / 2075 断言全绿」从**仓库自述**变成「任何人一条命令可复核」。
#   Linux / WSL : bash tools/ci.sh   → bash tools/run-all.sh
#   Windows     : bash tools/ci.sh   → prove6 -Ilib t
# 产出 tmp/ci-report.txt（key=value，机器可读）与 tmp/ci-runner.log；
# 退出码 0 才代表 PASS，CI 直接看退出码。
#
# 三条**独立**失败判据（任一即 FAIL）：
#   ① runner 退出码非 0（含 127 = prove6 不存在、2 = 找不到 raku）
#   ② 输出里出现 not ok / Failed test / Result: FAIL
#   ③ 防空跑：文件数或断言数为 0 —— 不能让「什么都没跑」冒充通过
# 只数 not ok 是不够的：测试崩在中途时 not ok 计数可能是 0 而退出码非 0
# （tools/run-all.sh 头部注释记过这个坑）。
#
# ⚠ 本脚本**不安装 Rakudo**：构建机需预装 Rakudo（建议 ≥ 2025.12）+
#   zef 依赖（JSON::Fast / Terminal::LineEditor / Terminal::API）。
#   缺 raku 时 env.sh 会 exit 2，这里如实记 FAIL，绝不静默跳过或降级。
# ⚠ 云端自动触发（Gitee Go / GitHub Actions）本版**未启用**，见 docs/CI.md。
#   本脚本是「可复核的入口」，不是「已接好托管 CI」的声明。

set -u
_here="$(cd "$(dirname "$0")" && pwd)"
cd "$_here/.." || exit 3

mkdir -p tmp
report=tmp/ci-report.txt
runner_log=tmp/ci-runner.log
: > "$report"

case "$(uname -s | tr '[:upper:]' '[:lower:]')" in
    mingw*|msys*|cygwin*) platform=windows ; runner_cmd="prove6 -Ilib t" ;;
    *)                    platform=linux   ; runner_cmd="bash tools/run-all.sh" ;;
esac

version="$(grep -m1 '"version"' META6.json | sed 's/.*: *"\([0-9][^"]*\)".*/\1/')"
# 在子 shell 里 source env.sh 拿 $RAKU：它找不到 raku 时会 exit 2，
# 但那只影响命令替换的结果，不会终止本脚本；失败就如实记 unknown。
raku_ver="$( bash -c 'source "$1/env.sh" >/dev/null 2>&1 && "$RAKU" -v' _ "$_here" 2>/dev/null | head -1 )"
[ -n "$raku_ver" ] || raku_ver=unknown
suites="$(ls t/*.t 2>/dev/null | wc -l | tr -d ' ')"

# ── 跑 runner ─────────────────────────────────────────────────────
if [ "$platform" = windows ]; then
    prove6 -Ilib t > "$runner_log" 2>&1
    rc=$?
else
    bash tools/run-all.sh > "$runner_log" 2>&1
    rc=$?
fi

not_ok="$(grep -cE '^not ok|^# Failed test|Result: FAIL|\[FAIL\]' "$runner_log" 2>/dev/null || true)"
[ -n "$not_ok" ] || not_ok=0

# 断言数：优先读 prove6 的 Tests=；Linux 侧 run-all.sh 会为每个套件
# 写 tmp/<name>.out，按**当前 t/*.t 清单**逐个数 ^ok，避免把历史 .out 算进来。
assertions="$(grep -oE 'Tests=[0-9]+' "$runner_log" 2>/dev/null | tail -1 | cut -d= -f2)"
if [ -z "$assertions" ] || [ "$assertions" = 0 ]; then
    assertions=0
    for t in t/*.t; do
        [ -e "$t" ] || continue
        name="$(printf '%s' "$t" | sed 's#^t/##; s#/#__#g')"
        f="tmp/$name.out"
        [ -f "$f" ] || continue
        n="$(grep -cE '^ok ' "$f" 2>/dev/null || true)"
        [ -n "$n" ] || n=0
        assertions=$(( assertions + n ))
    done
fi
files="$(grep -oE 'Files=[0-9]+' "$runner_log" 2>/dev/null | tail -1 | cut -d= -f2)"
[ -n "$files" ] || files="$suites"

# ── 判定 ──────────────────────────────────────────────────────────
result=PASS
[ "$rc" -ne 0 ]          && result=FAIL
[ "$not_ok" -gt 0 ]      && result=FAIL
[ "$files" -eq 0 ]       && result=FAIL
[ "$assertions" -eq 0 ]  && result=FAIL

{
    echo "ci_entry=tools/ci.sh"
    echo "version=$version"
    echo "platform=$platform"
    echo "raku=$raku_ver"
    echo "runner=$runner_cmd"
    echo "runner_exit=$rc"
    echo "files=$files"
    echo "assertions=$assertions"
    echo "not_ok=$not_ok"
    echo "result=$result"
} >> "$report"

cat "$report"
echo "-----------------------------------------"
if [ "$result" != PASS ]; then
    echo "CI FAIL：详情见 $runner_log 末尾" >&2
    tail -20 "$runner_log" >&2
    exit 1
fi
echo "CI PASS：报告 $report / 原始输出 $runner_log"
exit 0
