unit module Rakuish::Builtin::Core;

# ══════════════════════════════════════════════════════════════════
# 兼容壳：内建命令已拆到 lib/Rakuish/Engine/Builtin/*.rakumod
# ══════════════════════════════════════════════════════════════════
# 保留本文件是为了不破坏旧引用（`use Rakuish::Builtin::Core` 与
# `Rakuish::Builtin::Core::<类名>`）。新代码请直接用 Rakuish::Engine::Builtin。

# 全部用 need：这些模块 is export 的类名与下面要声明的兼容别名同名，
# 用 use 会直接 Redeclaration（实测）。
need Rakuish::Engine::Builtin;
need Rakuish::Engine::Builtin::cd;
need Rakuish::Engine::Builtin::pwd;
need Rakuish::Engine::Builtin::echo;
need Rakuish::Engine::Builtin::env;
need Rakuish::Engine::Builtin::ls;
need Rakuish::Engine::Builtin::test;
need Rakuish::Engine::Builtin::export;
need Rakuish::Engine::Builtin::which;
need Rakuish::Engine::Builtin::exit;
need Rakuish::Engine::Builtin::extra;

our sub core-builtins(--> Hash) is export { Rakuish::Engine::Builtin::core-builtins() }

our constant Cd           = Rakuish::Engine::Builtin::cd::Cd;
our constant Pwd          = Rakuish::Engine::Builtin::pwd::Pwd;
our constant EnvCmd       = Rakuish::Engine::Builtin::env::EnvCmd;
our constant Export       = Rakuish::Engine::Builtin::export::Export;
our constant Echo         = Rakuish::Engine::Builtin::echo::Echo;
our constant Test         = Rakuish::Engine::Builtin::test::Test;
our constant TestBracket  = Rakuish::Engine::Builtin::extra::TestBracket;
our constant Read         = Rakuish::Engine::Builtin::extra::Read;
our constant ExitCmd      = Rakuish::Engine::Builtin::exit::ExitCmd;
our constant Which        = Rakuish::Engine::Builtin::which::Which;
our constant Ls           = Rakuish::Engine::Builtin::ls::Ls;
our constant Mkdir        = Rakuish::Engine::Builtin::extra::Mkdir;
our constant Rm           = Rakuish::Engine::Builtin::extra::Rm;
our constant Mv           = Rakuish::Engine::Builtin::extra::Mv;
our constant Cp           = Rakuish::Engine::Builtin::extra::Cp;
our constant Alias        = Rakuish::Engine::Builtin::extra::Alias;
our constant Source       = Rakuish::Engine::Builtin::extra::Source;
