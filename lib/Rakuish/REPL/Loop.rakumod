unit module Rakuish::REPL::Loop;

# ══════════════════════════════════════════════════════════════════
# 交互主循环（设计文档 §8.1 / §14）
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
need Rakuish::REPL::ShellDispatch;   # shell-run / shell-dispatch 已迁出 Loop
need Rakuish::REPL::Magic;           # magic-dispatch 已迁出 Loop

# 主循环：读一行 → 分发 → 打印，直到 EOF/exit
our sub drive(|c) is export { Rakuish::Loop::drive(|c) }

# CLI 入口（带参数与 rc 加载）
our sub run-loop(|c) is export { Rakuish::Loop::run-loop(|c) }

# 把脚本行序列包成 read-line 回调（测试与脚本模式共用）
our sub reader-from(|c) is export { Rakuish::Loop::reader-from(|c) }

# 新建 Loop 对象
our sub loop-new(|c) is export { Rakuish::Loop::loop-new(|c) }

# shell 格的唯一出口（REPL 与 --json 服务端共用）
our sub shell-run(|c) is export { Rakuish::REPL::ShellDispatch::shell-run(|c) }

# shell 行分流：内建/外部/后端前缀
our sub shell-dispatch(|c) is export { Rakuish::REPL::ShellDispatch::shell-dispatch(|c) }

# %magic 命令总入口
our sub magic-dispatch(|c) is export { Rakuish::REPL::Magic::magic-dispatch(|c) }

# 一行输入归类：raku / shell / magic / empty
our sub kind-of(|c) is export { Rakuish::Loop::kind-of(|c) }

# 多行输入判定（与 Rakuish::Incomplete 配合）
our sub needs-more(|c) is export { Rakuish::Loop::needs-more(|c) }

