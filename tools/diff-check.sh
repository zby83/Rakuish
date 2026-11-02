#!/usr/bin/env bash
# 对拍总入口：同一批用例分别喂给 **真 bash** 与 **Rakuish 原生 shell 层**，
# 比对 **stdout**（严格）与 **stderr**（仅提示）。
#
# 用法：bash tools/diff-check.sh [用例文件...]
#        不带参数 ⇒ 跑 tools/diff-cases/ 下的全部用例。
#
# 为什么必须做对拍：
#   自己实现的 bash 语义，偏差**绝大多数是静默的** —— 不报错、结果错。
#   本轮就靠它抓到了两个「看起来能跑」的 bug：
#     · 复合赋值 `+=` 全部失效（Raku 的 `<...>` 不剥引号）
#     · 除零 / `${V:?}` 不中止这条命令
#
# ⚠ **已知差异**（stderr 措辞，行为一致）：
#   · 除零：bash `1/0: division by 0 (error token is "0")`
#            我们 `1/0: division by zero`
#   · 未闭合的 `$((`：bash 报自己的语法错；我们整行交 sh ⇒ dash 的语法错
cd "$(dirname "$0")/.." || exit 1

R=${RAKU:-~/.rakubrew/versions/moar-2026.09/install/bin/raku}
mkdir -p tmp

files=("$@")
if [ ${#files[@]} -eq 0 ]; then
    files=(tools/diff-cases/*.txt)
fi

status=0
for f in "${files[@]}"; do
    bash tools/diff-bash.sh "$f" > "tmp/.diff-bash.out"
    "$R" tools/diff-rakuish.raku "$f" > "tmp/.diff-rakuish.out"

    # stdout 严格比对（第 2 段）；stderr 只提示（第 3 段）
    cut -d'|' -f1,2 "tmp/.diff-bash.out"    > "tmp/.diff-bash.out-only"
    cut -d'|' -f1,2 "tmp/.diff-rakuish.out" > "tmp/.diff-rakuish.out-only"

    if diff -u "tmp/.diff-bash.out-only" "tmp/.diff-rakuish.out-only" > "tmp/.diff.out"; then
        echo "OK   $f（stdout 逐条一致）"
    else
        echo "DIFF $f（stdout 不一致！）"
        cat "tmp/.diff.out"
        status=1
    fi

    if ! diff -u \
            <(cut -d'|' -f1,3 "tmp/.diff-bash.out" | sed 's/|bash: line 1: /|/') \
            <(cut -d'|' -f1,3 "tmp/.diff-rakuish.out") > "tmp/.diff-err.out"; then
        echo "     （stderr 措辞差异，仅提示 —— 已知：除零 / 未闭合的算术展开）"
        head -8 "tmp/.diff-err.out"
    fi
done

exit $status
