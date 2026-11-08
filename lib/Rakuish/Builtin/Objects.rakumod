unit module Rakuish::Builtin::Objects;

# ══════════════════════════════════════════════════════════════════
# 兼容壳：对象管道内建已拆到 Engine/Builtin/{where,select,sort}.rakumod
# ══════════════════════════════════════════════════════════════════

# 全部用 need：这些模块 is export 的类名与下面要声明的兼容别名同名，
# 用 use 会直接 Redeclaration（实测）。
need Rakuish::Engine::Builtin;
need Rakuish::Engine::Builtin::where;
need Rakuish::Engine::Builtin::select;
need Rakuish::Engine::Builtin::sort;

our sub object-builtins(--> Hash) is export { Rakuish::Engine::Builtin::object-builtins() }

our constant Where  = Rakuish::Engine::Builtin::where::Where;
our constant Select = Rakuish::Engine::Builtin::select::Select;
our constant Sort   = Rakuish::Engine::Builtin::sort::Sort;
