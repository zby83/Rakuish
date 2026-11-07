unit module Rakuish::REPL::Dispatcher;

# ══════════════════════════════════════════════════════════════════
# Rakuish::REPL::Dispatcher —— 行的归属判定（设计文档 §8.2 / SPEC S-1201）
# ══════════════════════════════════════════════════════════════════
#
# v0.1 的教训：REPL 先用一堆正则"猜"这一行是不是 shell（`autoshell`），
# 猜错就 fallback 到 sh，用户永远不知道自己在哪一层。
#
# v0.2 只有两个分支，纯语法判定，不做任何启发式：
#   '!' 开头（`!` 后面可以紧跟空格） → command 模式，交给 Executor
#   其它（含空行）                    → raku 模式，交给 EVAL
#
# 唯一例外：行首 `!` 后面紧跟 `=` 或 `~`（`!=` `!==` `!~~`）按 Raku 处理，
# 否则 Raku 侧的否定比较会被误判成命令。其余一律命令模式。

# 行的归属：'empty' | 'command' | 'raku'
our sub dispatch-kind(Str $line --> Str) is export {
    my Str $s = $line;
    return 'empty' if $s.trim.chars == 0;
    return 'raku' unless $s.starts-with('!');
    # `!=` / `!==` / `!~~` 在行首是 Raku 运算符，不是命令前缀
    my Str $next = $s.chars > 1 ?? $s.substr(1, 1) !! '';
    return 'raku' if $next eq '=' || $next eq '~';
    'command';
}

# 命令体：去掉 `!` 前缀与紧随的空白（只去一层，`! ! ls` 不是递归写法）
our sub command-body(Str $line --> Str) is export {
    my Str $s = $line;
    return '' unless $s.starts-with('!');
    my Str $rest = $s.substr(1);
    $rest.trim-leading;
}
