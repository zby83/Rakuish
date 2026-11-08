use lib 'lib';
use Test;
use Rakuish::Config;
use Rakuish::Platform;

# ══════════════════════════════════════════════════════════════════
# t/63-spec-userconfig.t —— 设计文档 §8.4「会话持久化」之 config.raku
# ══════════════════════════════════════════════════════════════════
#
# `~/.rakuish/config.raku` 是一份 Raku 脚本，路径由 `plat.home-dir` 解析。
# 两种写法都要支持：
#   1. 直接改 %config<...>
#   2. `return {...}` 交一份 Hash
# 文件不存在 / 脚本报错时必须"不阻塞启动"，返回 False。

my Str $home = "t/tmp-userconfig-{$*PID}";
my $h = $home.IO;
$h.mkdir unless $h.e;
my $cfgdir = $h.add('.rakuish');
$cfgdir.mkdir unless $cfgdir.e;
my Str $cfgfile = $cfgdir.add('config.raku').Str;

LEAVE {
    try { $cfgdir.add('config.raku').unlink if $cfgdir.add('config.raku').e }
    try { $cfgdir.rmdir if $cfgdir.e }
    try { $h.rmdir if $h.e }
}

# 用 HOME 覆盖平台 home-dir（Windows 看 USERPROFILE，POSIX 看 HOME）
my %saved = %*ENV<HOME USERPROFILE>.Hash;
%*ENV<HOME> = $h.absolute.Str;
%*ENV<USERPROFILE> = $h.absolute.Str;

# ── 1. 路径解析 ──────────────────────────────────────────────────
is Rakuish::Config::user-config-path().Str.subst('\\','/',:g).ends-with('.rakuish/config.raku'),
   True, 'user-config-path 指向 <home>/.rakuish/config.raku';

# ── 2. 文件不存在：不抛异常、返回 False ──────────────────────────
{
    my Bool $ok = Rakuish::Config::load-user-config();
    is $ok, False, '配置脚本不存在 → 返回 False';
}

# ── 3. 直接改 %config 的写法 ─────────────────────────────────────
{
    spurt $cfgfile, q{%config<prompt> = 'λ> ';};
    my Bool $ok = Rakuish::Config::load-user-config();
    is $ok, True, '配置脚本存在 → 返回 True';
    is %config<prompt>, 'λ> ', '改 %config<...> 的写法生效';
}

# ── 4. return Hash 的写法 ────────────────────────────────────────
{
    spurt $cfgfile, q{return { quiet => True, auto-glob => True };};
    is Rakuish::Config::load-user-config(), True, '返回 Hash 的写法加载成功';
    is %config<quiet>, True, '返回的 Hash 合并进 %config（quiet）';
    is %config<auto-glob>, True, '返回的 Hash 合并进 %config（auto-glob）';
}

# ── 5. 脚本炸了也不能拖垮启动 ────────────────────────────────────
{
    spurt $cfgfile, q{die 'boom';};
    my Bool $ok = Rakuish::Config::load-user-config();
    is $ok, False, '配置脚本报错 → 返回 False（不阻塞启动）';
}

# 复原环境
for %saved.kv -> $k, $v { %*ENV{$k} = $v }

done-testing;
