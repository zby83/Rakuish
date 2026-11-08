unit module Rakuish::Engine::Builtin;

# ══════════════════════════════════════════════════════════════════
# 内建命令注册表（设计文档 §7.2 / §14）
# ══════════════════════════════════════════════════════════════════
#
# 一命令一文件，本模块只做**运行时**汇总注册，不含任何命令逻辑。
#
# 为什么用 require 而不是 use/need：
#   在 Windows 上让本模块在编译期 need 掉全部 13 个子模块，会让 precomp
#   互相等锁 → 编译直接挂死（实测 90s 无输出）。改为运行时按需 require，
#   编译期只剩一张字符串表，加载瞬间完成；同时避开 `class Test` 与
#   Raku 的 `Test` 模块同名带来的符号污染。
#
# ⚠ 常量名不能叫 CORE：CORE 是 Raku 的 setting 包名，`CORE` 会被解析成
#   类型对象 CORE:U，运行时 split 直接炸（实测）。故用 CORE-NAMES。
#
# 分层约定：Executor 只认 role Rakuish::Engine::Command，
# 不认具体类 —— 加新内建 = 加一个文件 + 在下面表里登记一行。

my constant CORE-NAMES = (
    'Rakuish::Engine::Builtin::cd::Cd',
    'Rakuish::Engine::Builtin::pwd::Pwd',
    'Rakuish::Engine::Builtin::echo::Echo',
    'Rakuish::Engine::Builtin::env::EnvCmd',
    'Rakuish::Engine::Builtin::export::Export',
    'Rakuish::Engine::Builtin::test::Test',
    'Rakuish::Engine::Builtin::extra::TestBracket',
    'Rakuish::Engine::Builtin::extra::Read',
    'Rakuish::Engine::Builtin::exit::ExitCmd',
    'Rakuish::Engine::Builtin::which::Which',
    'Rakuish::Engine::Builtin::ls::Ls',
    'Rakuish::Engine::Builtin::extra::Mkdir',
    'Rakuish::Engine::Builtin::extra::Rm',
    'Rakuish::Engine::Builtin::extra::Mv',
    'Rakuish::Engine::Builtin::extra::Cp',
    'Rakuish::Engine::Builtin::extra::Alias',
    'Rakuish::Engine::Builtin::extra::Source',
);

my constant OBJECT-NAMES = (
    'Rakuish::Engine::Builtin::where::Where',
    'Rakuish::Engine::Builtin::select::Select',
    'Rakuish::Engine::Builtin::sort::Sort',
);

sub instantiate($names --> Hash) {
    my %b;
    for @($names) -> $full {
        my @parts = $full.split('::');
        my Str $mod = @parts[0 .. *-2].join('::');
        require ::($mod);                 # 运行时按需加载，编译期零依赖
        my $klass = ::($full);
        my $inst = $klass.new;
        %b{$inst.name} = $inst;
    }
    %b;
}

# 全部内建（core + objects）
our sub all-builtins(--> Hash) is export {
    my %b = instantiate(CORE-NAMES);
    for instantiate(OBJECT-NAMES).kv -> $k, $v { %b{$k} = $v }
    %b;
}

# 兼容旧名：Rakuish::Builtin::Core::core-builtins()（不含对象管道那一组）
our sub core-builtins(--> Hash) is export { instantiate(CORE-NAMES) }

# 兼容旧名：Rakuish::Builtin::Objects::object-builtins()
our sub object-builtins(--> Hash) is export { instantiate(OBJECT-NAMES) }
