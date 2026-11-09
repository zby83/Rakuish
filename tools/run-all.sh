#!/usr/bin/env bash
# 全套件回归：每个套件在 **Rakudo（MoarVM）** 上跑，结果写 tmp/all.log。
#
# ⚠⚠ 变更记录（API v2）：测试改为**三层金字塔 + legacy 隔离**（设计文档 §10）：
#
#   t/parser/     L1 解析器：纯函数，字符串进 AST 出（占比最大）
#   t/engine/     L2 引擎 + 内建
#   t/platform/   L3 平台后端
#   t/e2e/        L4 端到端（真实进程）
#   t/v3/         API v3：Sys + DSL / Command / REPL + Agent / Sandbox + 入口收口（双平台，0.29.0 起）
#
# ⚠ 0.33.0（Phase 5a）起 `bin/rakuish` 是 V3 默认入口；v2 脚本模式用例已统一
#   指向兼容入口 `bin/rakuish-v2`（t/e2e/43、50、52，t/engine/45，
#   tools/bash-parity.sh、tools/stress.sh）。v2 语义本身没动。
#
# t/legacy/ 已下线（v0.27.3）：其中值得留的语义用例已按 SPEC 重写进
# t/e2e/68-spec-andor-session.t，其余（bash 对拍、ls 着色、$(( )) 算术、
# 双后端委托等）按 SPEC §9「明确不支持」淘汰。
#
# t/repl/ 与 t/shell/ 已删除（v0.27.4）：两者是 v1 老栈的单用例护栏，
# 本脚本从未扫描它们 ⇒ legacy 下线后彻底成为孤儿。其中仍有价值的语义
# 分别由 t/e2e/61-spec-e2e.t、68-spec-andor-session.t 与 t/engine|platform
# 承接，其余随 SPEC §9 一并淘汰。
# 回退通道只剩冒烟覆盖（SPEC 测试断言的是 v2 真值，legacy 下本就不该全绿）：
#   RAKUISH_PARSER=legacy raku -Ilib t/e2e/54-new-stack.t
#   RAKUISH_PARSER=legacy raku -Ilib t/e2e/55-api-v2.t
#
# ⚠ 本脚本的退出码已反映汇总结果（v0.28.0 起）：问题总数为 0 才 exit 0，
#   否则 exit 1。所以 CI 直接看 `bash tools/run-all.sh` 的退出码即可，
#   不需要再解析日志 —— 但人肉核对时仍要把 not ok 计数和退出码一起看：
#   测试崩在中途时 not ok 计数是 0 而退出码非 0，只看计数会把"崩溃"当"全绿"。
#
# 用法：
#   bash tools/run-all.sh            # 全套（v2 L1-L4 + v3，默认）

_here="$(cd "$(dirname "$0")" && pwd)"
source "$_here/env.sh"          # 统一探测 raku（并塞进 PATH，供 shebang 用）
cd "$_here/.." || exit 1

R=$RAKU
mkdir -p tmp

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
    # plan 行允许带 SKIP 注释：整文件跳过时 TAP 输出是 `1..0 # SKIP 原因`，
    # 用行尾锚定的 ^1\.[0-9]+$ 会把它误判成「缺 plan」⇒ 唯一合法跳过也报红。
    p_m=$(grep -cE '^1\.\.[0-9]+( *# *SKIP.*)?$' "tmp/$name.out")
    printf '%-36s MoarVM rc=%s notok=%s plan=%s\n' "$name" "$rc_m" "$n_m" "$p_m" >> tmp/all.log

    total=$(( total + n_m ))
    [ "$rc_m" -ne 0 ] && total=$(( total + 1 ))
    [ "$p_m" -eq 0 ] && total=$(( total + 1 ))
}

for t in t/parser/*.t t/engine/*.t t/platform/*.t t/e2e/*.t t/v3/*.t t/[0-9]*.t; do
    [ -e "$t" ] || continue
    run_one "$t"
done

echo "-----------------------------------------" >> tmp/all.log
echo "问题总数（not ok + 非零退出码 + 缺 TAP plan）: $total" >> tmp/all.log
cat tmp/all.log

# 退出码必须反映真实结果：$total 已把 not ok、非零 rc、缺 plan 三种异常
# 累加进来，为 0 才算全绿。旧版无条件 exit 0，CI/脚本调用方永远拿不到失败信号。
if [ "$total" -eq 0 ]; then
    exit 0
fi
exit 1
