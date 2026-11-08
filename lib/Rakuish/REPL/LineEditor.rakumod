unit module Rakuish::REPL::LineEditor;

# ══════════════════════════════════════════════════════════════════
# 行编辑与提示符（设计文档 §8.1 / §14）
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

# 主/续行提示符
our sub prompt-for(|c) is export { Rakuish::Loop::prompt-for(|c) }

# 右侧提示符（cwd / git 分支）
our sub right-prompt(|c) is export { Rakuish::Loop::right-prompt(|c) }

# 终端宽度（惰性求值 + 缓存）
our sub get-terminal-width(|c) is export { Rakuish::Loop::get-terminal-width(|c) }

# 缓存失效
our sub invalidate-terminal-width(|c) is export { Rakuish::Loop::invalidate-terminal-width(|c) }

# 历史入栈（去重规则集中在这里）
our sub push-history(|c) is export { Rakuish::Loop::push-history(|c) }

# Ctrl-C 信号处理
our sub install-signal-handler(|c) is export { Rakuish::Loop::install-signal-handler(|c) }

# 取走中断标记
our sub take-interrupt(|c) is export { Rakuish::Loop::take-interrupt(|c) }

# 记一次中断
our sub note-interrupt(|c) is export { Rakuish::Loop::note-interrupt(|c) }

