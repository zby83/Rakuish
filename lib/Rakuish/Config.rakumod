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

env-switch('parser', 'RAKUISH_PARSER');

# 解析器/执行引擎模式：'legacy'（v0.1 原样）| 'new'（v0.2 新栈）
our sub parser-mode(--> Str) is export {
    my $v = (%config<parser> // 'legacy').Str.lc;
    return 'new' if $v eq 'new' | 'v2' | 'v0.2';
    'legacy';
}

our sub new-engine(--> Bool) is export { parser-mode() eq 'new' }
