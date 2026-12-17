use v6.d;
use Test;

# 1.24.10：回归守护 —— 注册给引擎客户端的钩子一律**不许写 `return`**。
#
# 这些钩子是点状块（`-> ... { }`，类型 Block），不是 Routine；其中的
# `return` 会返回到词法上**最近的 Routine**，也就是 `run()` 本身。于是主循环
# 被整个跳过，bin/rakuish 直接走到结尾，进程以 0 静默退出 —— 用户看到的
# 现象是「seek 小窗里无论输入什么，Rakuish 主进程都退出」。
#
# 正确写法是「块的值」：分支里给变量赋值，最后一行把值交出去；CATCH 里
# 同样只赋值，不 return。本测试用源码扫描守住这一点（注释先剥掉，避免
# 说明文字里的 return 误报）。

my Str $src = 'lib/Rakuish/CLI.rakumod'.IO.slurp;

sub strip-comments(Str $t --> Str) {
    $t.lines.map({ .subst(/\s* '#' .*$/, '') }).join("\n")
}
my Str $bare = strip-comments($src);

# 钩子注册点缩进 8 个空格，闭合行是同缩进的 `}),`。
# pipe-exec 体内还有更深缩进的 `}),`（:on-out / :on-err），所以不能用
# 简单的子串查找，必须按行扫描到同缩进的收尾。
for <tty-exec pipe-exec job-dispatch input-handler> -> Str $hook {
    my @lines = $bare.lines;
    my Int $start = @lines.first({ .contains(":{$hook}(->") }, :k) // -1;
    ok $start >= 0, "找到钩子 :{$hook} 的注册点";
    next if $start < 0;

    my Int $end = -1;
    my Str $indent = @lines[$start].match(/^ (\s*) /)[0].Str;
    my Str $close = $indent ~ '}),';
    for $start ^..^ @lines.elems -> $i {
        if @lines[$i].starts-with($close) &&
           @lines[$i].substr($close.chars).trim eq '' {
            $end = $i;
            last;
        }
    }
    ok $end > $start, "钩子 :{$hook} 有闭合行";
    next if $end <= $start;

    my Str $body = @lines[$start .. $end].join("\n");
    nok $body ~~ / <|w> 'return' <|w> /,
        "钩子 :{$hook} 内没有 return（Block 的 return 会退出 run()，静默结束 REPL）";
}

done-testing;
