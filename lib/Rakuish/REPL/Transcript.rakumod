unit module Rakuish::REPL::Transcript;

# ══════════════════════════════════════════════════════════════════
# 会话记录 / replay（设计文档 §8.4 / §14）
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

# replay 文件路径
our sub replay-file-path(|c) is export { Rakuish::Loop::replay-file-path(|c) }

# 打开记录
our sub open-replay(|c) is export { Rakuish::Loop::open-replay(|c) }

# 关闭记录
our sub close-replay(|c) is export { Rakuish::Loop::close-replay(|c) }

# 读回记录行
our sub replay-lines(|c) is export { Rakuish::Loop::replay-lines(|c) }

# 记录状态
our sub replay-status(|c) is export { Rakuish::Loop::replay-status(|c) }

# 哪些行值得记（敏感输入不落盘）
our sub should-log(|c) is export { Rakuish::Loop::should-log(|c) }

# 写一条记录
our sub log-parts(|c) is export { Rakuish::Loop::log-parts(|c) }

# 历史同步到文件
our sub history-sync(|c) is export { Rakuish::Loop::history-sync(|c) }

