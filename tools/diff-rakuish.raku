#!/usr/bin/env raku
# 对拍脚本（Rakuish 侧）：把用例文件里的每一行喂给**原生 shell 层**，
# 输出「行号|stdout|stderr]」（格式与 tools/diff-bash.sh 一致）。
#
# 用法：raku tools/diff-rakuish.raku tools/diff-cases/arith.txt
#
# ⚠ 本版 Rakudo **没有** `@ARGV` 这个预声明变量（实测：编译报错
#   "Variable '@ARGV' is not declared"）—— 命令行参数在 `@*ARGS` 里。
use lib 'lib';
use Rakuish::Shell::Exec;

my $file = @*ARGS[0] // 'tools/diff-cases/arith.txt';
my @lines = $file.IO.slurp.split("\n");
my $i = 0;
for @lines -> $line {
    $i++;
    next if $line.trim eq q{};
    my $r = run-shell-line($line, :capture(True));
    my $out = $r.stdout.Str;
    my $err = $r.stderr.Str;
    # bash 侧用 $(...) 捕获 → **去掉尾部换行**；这边对齐
    $out = $out.subst(/\n$/, q{}, :g);
    $err = $err.subst(/\n$/, q{}, :g);
    $out = $out.subst(/\n/, q{\n}, :g);
    $err = $err.subst(/\n/, q{\n}, :g);
    printf("%d|%s|%s\n", $i, $out, $err);
}
