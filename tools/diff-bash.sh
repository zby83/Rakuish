#!/usr/bin/env bash
# 对拍脚本（bash 侧）：把用例文件里的每一行喂给真 bash，
# 输出「行号|stdout|stderr」（换行转义成 \n）。
#
# 用法：bash tools/diff-bash.sh tools/diff-cases/arith.txt
#
# ⚠ 不用 `mktemp` + `rm`：本机的 `rm` 走「可恢复删除」包装，会往
#   **stdout** 打印一行「moved to trash」⇒ 污染对拍输出。
cd "$(dirname "$0")/.." || exit 1

# ⚠ 变量名**不能带连字符**（bash 的变量名只有字母数字下划线）——
#   `case-file=xxx` 会被 bash 当成「跑一条叫 case-file 的命令」。
casefile=${1:?用法: bash tools/diff-bash.sh 用例文件}

i=0
while IFS= read -r line; do
    i=$(( i + 1 ))
    err="tmp/.diff-err.$$"
    out=$(bash -c "$line" 2>"$err")
    e=$(cat "$err")
    printf '%d|%s|%s\n' "$i" "${out//$'\n'/\\n}" "${e//$'\n'/\\n}"
done < "$casefile"
