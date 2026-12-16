unit module Rakuish::REPL::Continuation;

# Rakuish::REPL::Continuation —— 「上次提交源码」的极简存储（1.33.4 / Phase 3）。
#
# 为什么要有它：`set-continuation` 是 Session / Replay 在续行时调用的状态推送
# （提交完/清空时传空串）。原来这个函数住在 32KB 的 Rakuish::REPL::Highlight 里，
# 于是 `-e '1+1'` 也被迫加载整个高亮器（词法表、token 扫描……）。剥出这个
# 只存一个字符串的模块后，Session / Replay 只 use 它；真正要着色的路径
# （REPL 前端 / cat 着色）才加载 Highlight，Highlight 在 highlight-line /
# highlight-source / error-marks 里按需读 continuation-source() 并自行算状态
# （按源码缓存，状态没变不重算）。
#
# 语义与原 Highlight.set-continuation 一致：存最近一次提交的源码；空串 = 清空。

my Str $source = '';

our sub set-continuation(Str $src --> Nil) is export {
    $source = $src;
    Nil
}

our sub continuation-source(--> Str) is export {
    $source
}
