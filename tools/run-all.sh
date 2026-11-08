#!/usr/bin/env bash
# 全套件回归：每个套件在 **Rakudo（MoarVM）** 上跑，结果写 tmp/all.log。
#
# ⚠⚠ 变更记录（API v2）：测试改为**三层金字塔 + legacy 隔离**（设计文档 §10）：
#
#   t/parser/     L1 解析器：纯函数，字符串进 AST 出（占比最大）
#   t/engine/     L2 引擎 + 内建
#   t/platform/   L3 平台后端
#   t/e2e/        L4 端到端（真实进程）
#   t/legacy/     v1 老单（对拍 bash、旧栈语义细节）—— **不参与默认验收**
#
# 默认只跑前四层（v2 真值）；改回退通道或排查 v1 行为时才跑 legacy：
#   RAKUISH_PARSER=legacy bash tools/run-all.sh --legacy
#
# ⚠ 退出码和 not ok 计数必须一起看：测试崩在中途时 not ok 计数是 0 但退出码非 0，
#   只看计数会把"测试崩了"当成"全绿"。
#
# 用法：
#   bash tools/run-all.sh            # v2 全套（默认）
#   bash tools/run-all.sh --legacy   # 顺带跑 t/legacy

_here="$(cd "$(dirname "$0")" && pwd)"
source "$_here/env.sh"          # 统一探测 raku（并塞进 PATH，供 shebang 用）
cd "$_here/.." || exit 1

R=$RAKU
mkdir -p tmp

WITH_LEGACY=0
[ "$1" = "--legacy" ] && WITH_LEGACY=1

total=0
: > tmp/all.log

run_one() {
    local t="$1"
    local name
    name=$(printf '%s' "$t" | sed 's#^t/##; s#/#__#g')

    timeout 300 "$R" -Ilib "$t" > "tmp/$name.out" 2>&1
    local rc_m=$?
    local n_m p_m
    n_m=$(grep -c 'not ok' "tmp/$name.out")
    p_m=$(grep -cE '^1\.\.[0-9]+$' "tmp/$name.out")
    printf '%-36s MoarVM rc=%s notok=%s plan=%s\n' "$name" "$rc_m" "$n_m" "$p_m" >> tmp/all.log

    total=$(( total + n_m ))
    [ "$rc_m" -ne 0 ] && total=$(( total + 1 ))
    [ "$p_m" -eq 0 ] && total=$(( total + 1 ))
}

for t in t/parser/*.t t/engine/*.t t/platform/*.t t/e2e/*.t t/[0-9]*.t; do
    [ -e "$t" ] || continue
    run_one "$t"
done

if [ "$WITH_LEGACY" -eq 1 ]; then
    for t in t/legacy/*.t; do
        [ -e "$t" ] || continue
        run_one "$t"
    done
fi

echo "-----------------------------------------" >> tmp/all.log
echo "问题总数（not ok + 非零退出码 + 缺 TAP plan）: $total" >> tmp/all.log
cat tmp/all.log
exit 0
