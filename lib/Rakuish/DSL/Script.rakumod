use Rakuish::DSL;

# Rakuish::DSL::Script —— 脚本预加载用的 DSL 门面（1.5.1）。
#
# `rakuish <脚本>` 用 `-M Rakuish::DSL::Script` 把短命令导入脚本 mainline。
# 脚本自己声明了同名符号（`sub cat` / `class HTML` …）时，编译期会报
# `Redeclaration`；Rakuish::Script 静态扫出这些名字，经 RAKUISH_DSL_SKIP
# （逗号分隔的裸名）传进来，这里在导入时剔除同名符号：脚本自己的定义优先，
# 其余短命令照旧可用。REPL / 手写 `use Rakuish::DSL` 不走这里，导出面不变。
#
# 为什么单独一层：模块自己带 `is export` 时，Rakudo 会同时应用 EXPORT::DEFAULT
# 和自定义 EXPORT，光靠 EXPORT 过滤不掉（实测 2026.11）；这个门面自身没有
# 导出，EXPORT 的返回值就是全部。EXPORT 还必须写在 `unit module` **之前** ——
# 放在 unit module 之后不会被 `use` 调用。
sub EXPORT(*@) {
    my Str $skip = %*ENV<RAKUISH_DSL_SKIP> // '';
    my %drop = $skip.split(',').grep(*.chars).map({ .trim => True });
    my %exports;
    # 导出面以 DSL 的 EXPORT::DEFAULT 为准，不另抄一份名单。
    # 取值必须也从 EXPORT::DEFAULT 取：multi 符号（`read(Result)` / `read(@paths)`，
    # 1.28.0）在模块包里 `::Rakuish::DSL::{'&read'}` 取到 Any（实测 2026.12），
    # 只有 `EXPORT::DEFAULT::{'&read'}` 才能拿到 proto 本体。
    for ::Rakuish::DSL::EXPORT::DEFAULT::.keys -> $k {
        my Str $name = $k.Str;
        next if %drop{$name.subst(/^ '&'/, '')};
        %exports{$name} = ::Rakuish::DSL::EXPORT::DEFAULT::{$name};
    }
    %exports;
}

unit module Rakuish::DSL::Script;
