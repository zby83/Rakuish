use lib 'lib';
use Test;
use Rakuish::REPL::Session;
use Rakuish::Sys;

plan 18;

sub strip-ansi(Str $x --> Str) { $x.subst(/\e\[<[0..9;]>*m/, '', :g) }
sub slash(IO::Path $p --> Str) { $p.Str.subst('\\', '/', :g) }

my $base = $*TMPDIR.add("rakuish-catcolor-{$*PID}");
$base.mkdir;
LEAVE { try { $base.dir>>.unlink; $base.rmdir } }

my Str $demo = "my \$x = 42;  # 注释\nsay \"hi\";\n";
my Str $pod-src =
    "=head1 标题\n"
    ~ "\n"
    ~ "段落文字：这里 \$不是代码。\n"
    ~ "\n"
    ~ "=begin code\n"
    ~ "my \$y = 1;\n"
    ~ "=end code\n";
my Str $here-src = "my \$s = q:to/END/;\nline one\nEND\nsay \$s;\n";

my $raku = $base.add('demo.raku');    $raku.spurt($demo);
my $txt  = $base.add('demo.txt');     $txt.spurt($demo);
my $test = $base.add('demo.rakutest'); $test.spurt("use Test;\nplan 1;\nok True;\n");
my $pod  = $base.add('doc.rakupod');  $pod.spurt($pod-src);
my $here = $base.add('here.rakumod'); $here.spurt($here-src);

my $s = Rakuish::REPL::Session.new(:!tty, :color);

# ── 基本：强制着色 / 关闭 / 扩展名闸门 ──
my $r = $s.eval-line("cat --color {slash($raku)}");
ok $r.ok, 'cat --color 成功';
ok $r.out.contains("\e["), '着色后含 ANSI';
is strip-ansi($r.out), $demo, '去掉 ANSI 后与原文件逐字节一致（硬不变式）';

ok !$s.eval-line("cat --no-color {slash($raku)}").out.contains("\e["), '--no-color 关闭着色';
ok !$s.eval-line("cat {slash($raku)}").out.contains("\e["), '非终端默认不着色（管道安全）';
ok !$s.eval-line("cat --color {slash($txt)}").out.contains("\e["), '--color 也不给 .txt 着色（扩展名闸门）';
ok $s.eval-line("cat --color {slash($test)}").out.contains("\e["), '.rakutest 也着色';

my $multi = $s.eval-line("cat --color {slash($raku)} {slash($txt)}");
is strip-ansi($multi.out), $demo ~ $demo, '多文件：只染 Raku 那个，拼起来仍原样';
ok $multi.out.contains("\e["), '多文件里 raku 那份确实染了';

# ── pod：指令行染、正文不染、code 块按代码染 ──
my $p = $s.eval-line("cat --color {slash($pod)}");
ok $p.out.lines[0].contains("\e["), '=head1 指令行着色';
is $p.out.lines[2], '段落文字：这里 $不是代码。', 'pod 正文原样（不把 $ 当变量）';
ok $p.out.lines[5].contains("\e["), '=begin code 块内部按代码着色';
is strip-ansi($p.out), $pod-src, 'pod 去 ANSI 后逐字节一致';

# ── heredoc：体整行按字符串染，终止行后回到代码 ──
my $h = $s.eval-line("cat --color {slash($here)}");
ok $h.out.lines[1].contains("\e["), 'heredoc 体按字符串着色';
is strip-ansi($h.out), $here-src, 'heredoc 文件去 ANSI 后逐字节一致';
ok $h.out.lines[3].contains("\e["), 'heredoc 结束后回到代码着色';

# ── 自动档：tty + 会话颜色都开才染 ──
$s.shell.tty = True;
ok $s.eval-line("cat {slash($raku)}").out.contains("\e["), '交互终端 + 颜色开启时自动着色';
$s.shell.color = False;
ok !$s.eval-line("cat {slash($raku)}").out.contains("\e["), '会话关色后自动档不再染色';

done-testing;
