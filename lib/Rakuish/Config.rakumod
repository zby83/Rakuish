unit module Rakuish::Config;
use Rakuish::Platform;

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

# ── 用户配置脚本（设计文档 §8.4）────────────────────────────────
# `~/.rakuish/config.raku` 是一份 Raku 脚本：跑一遍就算生效，
# 脚本里可以直接改 `%config<...>`（EVALFILE 在模块词法作用域里求值，
# 能看到这里的 `our %config`），也可以 `return {...}` 交一份 Hash 回来。
#
# 刻意做成**运行时调用**而不是模块体执行：模块体在预编译期就跑完了，
# 用户改配置脚本后不重启就永远读不到新值。

our sub user-config-path(--> IO::Path) is export {
    my $home = try { platform().home-dir };
    return ''.IO.add('.rakuish').add('config.raku') unless $home.defined;
    # home-dir 返回平台 Path 值对象，转成真 IO::Path 再拼路径
    $home.io.add('.rakuish').add('config.raku');
}

# 返回 True 表示真的加载了用户配置；文件不存在或脚本报错都返回 False（不阻塞启动）
our sub load-user-config(--> Bool) is export {
    my $path = user-config-path();
    return False unless $path.e && $path.f;

    # ⚠ 配置脚本里的顶层 `return {...}` 会"穿透"到调用者作用域（EVALFILE 在调用者
    #   词法环境里编译），所以必须套一层子例程接住这个 return，否则它会变成
    #   本函数的返回值，把 `--> Bool` 直接撞崩。
    my sub eval-file(Str $file) { EVALFILE($file) }

    my $ret = try { eval-file($path.Str) };
    if $! {
        note "rakuish: 用户配置 {$path} 加载失败：{$!.message}";
        $! = Nil;
        return False;
    }
    # 支持 `return {...}` 形态：脚本返回 Hash 就并进去
    if $ret.defined && $ret ~~ Associative {
        for $ret.keys { %config{$_} = $ret{$_} }
    }
    True;
}

