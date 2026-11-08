unit module Rakuish::Engine;

# ══════════════════════════════════════════════════════════════════
# Rakuish::Engine —— 执行引擎门面（设计文档 §6 / §14）
# ══════════════════════════════════════════════════════════════════
#
# 分层（自下而上）：
#   Platform  →  纯系统出口（无策略）
#   Engine    →  进程执行 / 重定向 / 管道 / 内建（唯一 spawn 点）
#   REPL      →  输入分流与打印（不碰进程）
#
# 这一层的文件划分对应设计文档 §14：
#   Engine/Executor.rakumod  主流程 + 单命令分派
#   Engine/Pipeline.rakumod  双模式管道（stream / objects）
#   Engine/Redirect.rakumod  重定向翻译（IoSpec）
#   Engine/Builtin/*.rakumod 内建命令，一命令一文件
#
# 关于角色名：设计文档 §7.1 写 `role Builtin`，但本目录同时要有
# `Engine/Builtin/` 命名空间，二者在 Raku 里会抢同一个符号名（Redeclaration）。
# 因此角色落名为 `Command`（全名 Rakuish::Engine::Command），
# 语义与 §7.1 完全一致：call(Hash $ctx, @args) --> (value, ExitStatus)。
# 旧名 `Rakuish::Executor::Builtin` 由兼容壳保留，不破坏既有引用。

use Rakuish::Platform;
use Rakuish::Parser::AST;
use Rakuish::Control;

role Command is export {
    # 内建命令名（不含 `!` 前缀）
    method name(--> Str) { ... }
    # $ctx: { input, is-first, plat, vars, executor }
    # @args: List[Word]（未 Str 化；内建可自行 resolve）
    # 返回：(out-value, ExitStatus)
    method call(Hash $ctx, @args --> List) { ... }
}
