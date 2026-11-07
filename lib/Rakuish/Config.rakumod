unit module Rakuish::Config;

# ── 全局配置（v0.2）─────────────────────────────────────────────────
# 所有开关集中在这里，业务代码禁止自己读 %*ENV 判断模式。
# 对应设计文档 §11.1「%config<parser> = 'legacy' | 'new'」。
our %config is export =
    parser     => 'legacy',     # 'legacy' | 'new'
    auto-glob  => False,        # §4.3 默认不自动 glob
    prompt     => '! ',
    quiet      => False,
    ;

sub env-switch(Str $key, Str $name) {
    my $v = %*ENV{$name};
    return unless $v.defined && $v.Str.chars;
    %config{$key} = $v.Str;
}

# ⚠ 不要在模块体里调用 env-switch：Raku 的模块体在**预编译时**执行一次，
#   结果被固化进 .precomp 缓存，之后改变环境变量再也不生效
#   （实测 RAKUISH_PARSER=new 永远读回 legacy）。
#   环境变量一律在读取点实时取值。

# 解析器/执行引擎模式：'legacy'（v0.1 原样）| 'new'（v0.2 新栈）
# 优先级：环境变量 RAKUISH_PARSER > 运行时 %config<parser> > 默认 legacy
our sub parser-mode(--> Str) is export {
    my $env = %*ENV<RAKUISH_PARSER>;
    my $raw = ($env.defined && $env.Str.chars) ?? $env.Str !! (%config<parser> // 'legacy').Str;
    my $v = $raw.lc;
    return 'new' if $v eq 'new' | 'v2' | 'v0.2';
    'legacy';
}

our sub new-engine(--> Bool) is export { parser-mode() eq 'new' }
