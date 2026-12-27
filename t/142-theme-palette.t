use v6.d;
use Test;
use lib 'lib';

use Rakuish::REPL::Chrome;
use Rakuish::REPL::Highlight;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Render;
use Rakuish::REPL::Session;

# t/142 —— 1.46.0 / ADR-0101（P3-②）：theme 主题色板真生效
#   · 4 套内置主题（default / light / bright / mono）键集合与 %CLR 完全一致；
#   · default（含未设置 theme 的初始状态）色板与所有着色输出逐字节等于历史 %CLR；
#   · 运行时 apply-theme 切换后，Highlight（单行+整文件）、Chrome（prompt/banner/path-color）、
#     Render（结果标签/错误/统计）、Keymap（菜单/提示条当前参数）全部读取当前色板；
#   · strip-ansi 纯文本不变式在任意主题下恒成立；未知主题回退 default 且不抛异常；
#   · color 开关 / NO_COLOR 优先级不受主题影响。
# 仓库约定：平铺断言、不用 subtest、done-testing；结束恢复 default 主题。

sub strip-ansi(Str $s --> Str) {
    $s.subst(/ \e '[' <[0..9;]>* 'm' /, :g, '');
}

my $expected-keys = %CLR.keys.sort.List;

# ── 1. 主题注册表与默认色板 ──────────────────────────────────────────
is-deeply theme-names.List, ('default', 'light', 'bright', 'mono').List,
    '内置主题为 default / light / bright / mono';
ok apply-theme('default'), 'apply-theme(default) 返回 True';
is current-theme(), 'default', '当前主题为 default';
is-deeply active-clr().keys.sort.List, $expected-keys, 'default 色板键集合与 %CLR 完全一致';
for %CLR.kv -> $k, $v {
    is active-clr(){$k}, $v, "default 色板角色 $k 与 %CLR 逐字节一致";
}
ok active-clr().WHICH eq active-clr().WHICH, 'active-clr() 返回同一不可变色板引用（不逐次拷贝）';

# default 主题下 highlight / prompt / banner 与 %CLR 显式拼装逐字节一致
my Str $sample = q{my $x = "hi" # note};
my Str $h-def = highlight-line($sample);
ok $h-def.contains(%CLR{'b-blue'} ~ 'my' ~ %CLR<reset>), 'default：关键字 my 用 b-blue';
ok $h-def.contains(%CLR<cyan> ~ '$x' ~ %CLR<reset>), 'default：变量 $x 用 cyan';
ok $h-def.contains(%CLR<green> ~ '"hi"' ~ %CLR<reset>), 'default：字符串用 green';
ok $h-def.contains(%CLR<gray> ~ '# note' ~ %CLR<reset>), 'default：注释用 gray';

my Str $h-sym = highlight-line('foo Bar 12', :sym-kinds(hash('foo' => 'sub', 'Bar' => 'type')));
ok $h-sym.contains(%CLR{'b-cyan'} ~ 'foo' ~ %CLR<reset>), 'default：函数符号用 b-cyan';
ok $h-sym.contains(%CLR{'b-green'} ~ 'Bar' ~ %CLR<reset>), 'default：类型符号用 b-green';
is strip-ansi(highlight-line($sample, :marks([%( start => 0, end => 2, kind => 'bracket' )]))) ,
   $sample, '带错误标记时纯文本仍等于原文';

my $p-def = prompt-text(:cwd('/tmp'), :index(3), :branch('main'), :color(True), :elapsed(0.5));
ok $p-def.contains(%CLR{'b-cyan'} ~ '/tmp' ~ %CLR<reset>), 'default prompt：cwd 用 b-cyan';
ok $p-def.contains(%CLR<green> ~ 'git:main' ~ %CLR<reset>), 'default prompt：分支用 green';
ok $p-def.contains(%CLR{'b-cyan'} ~ '❯ ' ~ %CLR<reset>), 'default prompt：箭头用 b-cyan';

my $b-def = banner-text(:version('9.9.9'), :cwd('/tmp'), :color(True));
ok $b-def.contains(%CLR{'b-cyan'}), 'default banner：字标用 b-cyan';
ok $b-def.contains(%CLR<gray>), 'default banner：副标题/meta 用 gray';

# ── 2. 逐一切换非默认主题：色板、高亮、prompt/banner、Render、Keymap 全部跟随 ──
my %seen-hl;
for <light bright mono> -> $t {
    ok apply-theme($t), "apply-theme($t) 返回 True";
    is current-theme(), $t, "current-theme() 为 $t";
    my $pal = active-clr();
    is-deeply $pal.keys.sort.List, $expected-keys, "$t 色板键集合与 %CLR 一致";
    is $pal<reset>, "\e[0m", "$t reset 为标准复位序列";
    ok $pal<cyan> ne %CLR<cyan> || $pal<yellow> ne %CLR<yellow> || $pal<gray> ne %CLR<gray>,
        "$t 色板与 default 确实有差异";

    my $hl = highlight-line($sample);
    %seen-hl{$t} = $hl;
    is strip-ansi($hl), $sample, "$t：strip-ansi(highlight-line) 恒等于原文（ADR-0011 不变式）";
    ok $hl.contains($pal<green> ~ '"hi"' ~ $pal<reset>), "$t：字符串段使用当前色板 green";
    ok $hl.contains($pal{'b-blue'} ~ 'my' ~ $pal<reset>), "$t：关键字段使用当前色板 b-blue";
    ok $hl.contains($pal<cyan> ~ '$x' ~ $pal<reset>), "$t：变量段使用当前色板 cyan";

    my Str $src = "my \$x = 1;\n# 注释\n=begin pod\n散文 \$notvar\n=end pod\n";
    my $src-hl = highlight-source($src);
    is strip-ansi($src-hl), $src, "$t：highlight-source 去 ANSI 后与原文件逐字节一致";

    my $pr = prompt-text(:cwd('/tmp'), :index(3), :branch('main'), :color(True));
    ok $pr.contains($pal{'b-cyan'} ~ '/tmp' ~ $pal<reset>), "$t：prompt cwd 走当前色板";
    ok $pr.contains($pal<green> ~ 'git:main' ~ $pal<reset>), "$t：prompt git 走当前色板";
    is strip-ansi($pr).subst('❯ ', '> '),
       prompt-text(:cwd('/tmp'), :index(3), :branch('main'), :color(False)),
       "$t：prompt 彩色输出去 ANSI 后与不彩色输出仅差提示箭头";

    my $bn = banner-text(:version('9.9.9'), :color(True));
    ok $bn.contains($pal{'b-cyan'}), "$t：banner 字标走当前色板";
    is strip-ansi($bn), banner-text(:version('9.9.9'), :color(False)),
       "$t：banner 彩色输出去 ANSI 后与纯文本逐字节一致";
}
apply-theme('default');
ok theme-names.elems == 4, '主题数量恒为 4';

# ── 3. mono 无彩色特性与 color 开关优先级 ────────────────────────────
apply-theme('mono');
for active-clr().kv -> $k, $v {
    next if $k eq 'reset';
    nok $v ~~ / \e \[ ( '3' | '9' ) \d+ 'm' /, "mono 角色 $k 不含任何 SGR 颜色码（纯属性强调）";
}
my $hl-mono = highlight-line('say "hi"');
ok $hl-mono.contains("\e[1msay\e[0m"), 'mono 下关键字 say 用粗体而非蓝色';
is highlight-line('say "hi"', :color(False)), 'say "hi"', 'mono 下 :color(False) 仍逐字节纯文本';

apply-theme('bright');
{
    my %saved = %*ENV;
    %*ENV<NO_COLOR> = '1';
    %*ENV<FORCE_COLOR>:delete;
    is color-mode('on', :tty(True)), False, 'NO_COLOR=1 在 bright 主题下仍强制关色';
    %*ENV<NO_COLOR>:delete;
    is color-mode('off', :tty(True)), False, 'color off 配置在 bright 主题下仍关色';
    is color-mode('auto', :tty(False)), False, '非 TTY 在 bright 主题下仍纯文本';
}

# ── 4. Render / path-color / Keymap 菜单与提示条随主题切换 ───────────
apply-theme('bright');
my $pal-b = active-clr();
my $sess = Rakuish::REPL::Session.new(:snapshot-on(False));
my $r = Rakuish::REPL::Render.new(:session($sess));
$r.set-color(True);
$r.set-tty(True);
my $eh = $r.render-env-hash(%(alpha => 1));
ok $eh.contains($pal-b<cyan> ~ 'alpha' ~ %CLR<reset>), 'Render.render-env-hash 键名用当前色板 cyan';

my $dpath = $*TMPDIR.add("rk-theme-dir-{$*PID}");
$dpath.mkdir unless $dpath.e;
is path-color($dpath), $pal-b{'b-blue'}, 'path-color 目录色使用当前色板 b-blue（bright 与 default 不同）';
apply-theme('default');
is path-color($dpath), %CLR{'b-blue'}, '恢复 default 后 path-color 回到 %CLR';

# Keymap 菜单：bright 下选中项箭头与底栏使用 bright 色板而非旧 %CLR
my &gc = -> $l, $p { ('alpha-one', 'alpha-two') };
my $cli = make-cli(:get-completions(&gc), :get-marks(-> $l { () }));
apply-theme('bright');
my $pal2 = active-clr();
{
    my $f = $cli.input-class.new(:display-width(100), :field-start(0));
    $f.do-edit('insert-string', 'al');
    my $m = $f.do-edit('complete-list');
    ok $m.contains($pal2{'b-cyan'} ~ '❯ '), 'bright 主题下菜单选中项 ❯ 用当前色板 b-cyan';
    ok $m.contains($pal2<gray> ~ '  1/2'), 'bright 主题下菜单底部计数提示用当前色板 gray';
    $f.do-edit('menu-cancel');
}

# Keymap 签名提示条当前参数高亮：bright 下用 $pal<yellow> 包高亮段
set-symbol-table([
    %( name => 'thmfn', kind => 'sub', sig => '(Int $x, Str $s --> Int)', source => 'user' ),
]);
apply-theme('bright');
{
    my $f = $cli.input-class.new(:display-width(100), :field-start(0));
    $f.do-edit('insert-string', 'thmfn(1, ');
    my $h = $f.do-edit('sig-help');
    ok $h.contains($pal2<yellow> ~ 'Str $s' ~ $pal2<gray>),
        'bright 主题下提示条当前参数段用当前色板 yellow + gray（而非写死 %CLR）';
    nok $h.contains(%CLR<yellow> ~ 'Str $s'), 'bright 主题下提示条不再出现 default 的 yellow 码';
}
set-symbol-table(());

# ── 5. 大小写不敏感、未知主题回退、恢复默认 ─────────────────────────
ok apply-theme('LIGHT'), 'apply-theme 大小写不敏感（LIGHT → light）';
is current-theme(), 'light', 'LIGHT 应用后 current-theme 归一为 light';
nok apply-theme('no-such-theme-xyz'), '未知主题 apply-theme 返回 False 而不抛异常';
is current-theme(), 'default', '未知主题回退为 default';
ok apply-theme('default'), '最后恢复 default 主题';
is current-theme(), 'default', '收尾时主题状态干净（不跨测试污染）';

$dpath.rmdir if $dpath.e && !$dpath.dir.elems;
done-testing;
