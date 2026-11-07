unit module Rakuish::Config;

# ── 全局配置（API v2 · v0.2 新栈为默认）──────────────────────────
# 所有开关集中在这里，业务代码禁止自己读 %*ENV 判断模式。
# 对应设计文档 §11.1「%config<parser> = 'legacy' | 'new'」。
#
# API v2 起默认走新栈（'new'）；`RAKUISH_PARSER=legacy`（或 'v1'）可回退旧栈，
# 旧栈代码整条保留、测试仍守着（见 t/22、35、36、39、40、42、47 文件头）。
our %config is export =
    parser     => 'new',        # 'new'（v2 默认）| 'legacy'（v1 回退）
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

# 解析器/执行引擎模式：'legacy'（v1 旧栈）| 'new'（API v2 新栈，默认）
# 优先级：环境变量 RAKUISH_PARSER > 运行时 %config<parser> > 默认 'new'
our sub parser-mode(--> Str) is export {
    my $env = %*ENV<RAKUISH_PARSER>;
    my $raw = ($env.defined && $env.Str.chars) ?? $env.Str !! (%config<parser> // 'new').Str;
    my $v = $raw.lc;
    return 'new' if $v eq 'new' | 'v2' | 'v0.2';
    return 'legacy' if $v eq 'legacy' | 'v1' | 'v0.1';
    # 认不出来的值不静默吞：按默认栈走，但留一句 stderr 提示（只在真出事时可见）
    note "rakuish: 未知 RAKUISH_PARSER={$raw}，按 v2 新栈处理" unless %*ENV<RAKUISH_PARSER_QUIET>;
    'new';
}

our sub new-engine(--> Bool) is export { parser-mode() eq 'new' }
