unit module Rakuish::Executor;

# ══════════════════════════════════════════════════════════════════
# 兼容壳（API v2 · §14 目录重构后保留旧路径）
# ══════════════════════════════════════════════════════════════════
# 真实现在 lib/Rakuish/Engine/Executor.rakumod（分层见该文件顶部）。
# 这里只做**类型别名**：不能写 `our constant Executor = ...`，否则与
# 包自身的末段名 Rakuish::Executor 抢同一个符号（Redeclaration，实测）。
# 用继承/组合声明真实类型，既保留旧全名，又不复制任何逻辑。

# 用 need 而不是 use：use 会把对方的 is export 符号（Executor / Command）
# 导入本包，正好与下面要声明的同名类型撞车（Redeclaration，实测）。
need Rakuish::Engine;
need Rakuish::Engine::Executor;

class Executor is Rakuish::Engine::Executor::Executor is export { }

# 旧名 Builtin → 新名 Command（改名原因见 Engine.rakumod 顶部注释）
role Builtin does Rakuish::Engine::Command is export { }
