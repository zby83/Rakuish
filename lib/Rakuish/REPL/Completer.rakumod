unit module Rakuish::REPL::Completer;

# ══════════════════════════════════════════════════════════════════
# TAB 补全（设计文档 §8.1 / §14）
# ══════════════════════════════════════════════════════════════════
#
# §14 要求 REPL 层按职责分文件。当前实现仍集中在 Rakuish::Loop
# （4000+ 行，拆分需要单独一轮并配套回归），因此本文件是**门面**：
# 只做 `|c` 参数原样转发，不含逻辑，也不改变任何语义。
#
# 这样做的两个好处：
#   1. 上层与测试可以先按目标形态 import（Rakuish::REPL::Completer 等），
#      拆分实现时调用点不用改；
#   2. 依赖方向固定为 REPL → Loop，不会出现 Loop 反向依赖 REPL。
#
# 新增函数请**先加在这里**，再去 Rakuish::Loop 落地实现。

need Rakuish::Loop;

# 按光标位置给出候选
our sub complete-at(|c) is export { Rakuish::Loop::complete-at(|c) }

# 候选收集总入口
our sub gather-candidates(|c) is export { Rakuish::Loop::gather-candidates(|c) }

# 命令名候选（内建 + PATH）
our sub command-candidates(|c) is export { Rakuish::Loop::command-candidates(|c) }

# 命令候选缓存失效
our sub reset-command-cache(|c) is export { Rakuish::Loop::reset-command-cache(|c) }

# Raku 变量名候选
our sub raku-var-names(|c) is export { Rakuish::Loop::raku-var-names(|c) }

# 会话里出现过的名字
our sub user-names(|c) is export { Rakuish::Loop::user-names(|c) }

# 关键字候选
our sub raku-keywords(|c) is export { Rakuish::Loop::raku-keywords(|c) }

# 路径是否需要引号
our sub path-needs-quote(|c) is export { Rakuish::Loop::path-needs-quote(|c) }

# 按需加引号
our sub quote-path(|c) is export { Rakuish::Loop::quote-path(|c) }

# 单词级前缀尝试
our sub word-tries(|c) is export { Rakuish::Loop::word-tries(|c) }

# 历史最近匹配
our sub hist-nearest(|c) is export { Rakuish::Loop::hist-nearest(|c) }

# 历史检索
our sub hist-search(|c) is export { Rakuish::Loop::hist-search(|c) }

