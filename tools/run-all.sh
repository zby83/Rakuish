#!/usr/bin/env bash
# 全套件回归：每个套件在**两个 Raku 实现**上都跑，结果写 tmp/all.log。
#
# 为什么两个都跑：Platform 层隔离的价值就在于"纯逻辑部分两个实现必须
# 逐条断言一致"，所以只跑一个等于没验证。
#
# **退出码和 not ok 计数必须一起看**。本项目踩过：测试崩在中途
# （后面 subtest 根本没跑）时 `not ok` 计数是 0，但退出码非 0 ——
# 只看计数会把"测试崩了"当成"全绿"。
#
# 用法：bash tools/run-all.sh

cd "$(dirname "$0")/.." || exit 1

R=~/.rakubrew/versions/moar-2026.09/install/bin/raku
P=~/.rakupp/bin/rakupp
mkdir -p tmp

total=0
: > tmp/all.log

for t in t/[0-9]*.t; do
    name=$(basename "$t")

    timeout 300 "$R" "$t" > "tmp/$name.moarvm" 2>&1
    rc_m=$?
    n_m=$(grep -c 'not ok' "tmp/$name.moarvm")
    printf '%-24s MoarVM rc=%s notok=%s\n' "$name" "$rc_m" "$n_m" >> tmp/all.log

    timeout 300 "$P" "$t" > "tmp/$name.rakupp" 2>&1
    rc_r=$?
    n_r=$(grep -c 'not ok' "tmp/$name.rakupp")
    printf '%-24s rakupp rc=%s notok=%s\n' "$name" "$rc_r" "$n_r" >> tmp/all.log

    total=$(( total + n_m + n_r ))
    # 退出码非 0 也要计入（测试崩在中途的情形）
    [ "$rc_m" -ne 0 ] && total=$(( total + 1 ))
    [ "$rc_r" -ne 0 ] && total=$(( total + 1 ))
done

echo "-----------------------------------------" >> tmp/all.log
echo "问题总数（not ok + 非零退出码）: $total" >> tmp/all.log
cat tmp/all.log