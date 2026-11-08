use v6.d;
use Test;
use lib 'lib';
use Rakuish::REPL::Dispatcher;
use Rakuish::REPL::Printer;

# ══════════════════════════════════════════════════════════════
# t/60 — SPEC 第 12 章：宿主层分发与打印
# ══════════════════════════════════════════════════════════════
# 两个纯函数/纯方法的纪律：
#   分发 —— 只有两个分支，绝不"猜这行是不是 shell"
#   打印 —— 谁产出值谁不打印，空值不打印但 0/False 要打印

plan 21;

# ── S-1201 分发：两个分支 ───────────────────────────────────
is dispatch-kind(''), 'empty', 'S-1201：空行 → empty';
is dispatch-kind("   \n"), 'empty', 'S-1201：只有空白 → empty';
is dispatch-kind('1 + 1'), 'raku', 'S-1201：普通表达式 → raku';
is dispatch-kind('my $x = 42'), 'raku', 'S-1201：Raku 声明 → raku';
is dispatch-kind('!ls'), 'command', 'S-1201：! 开头（无空格）→ command';
is dispatch-kind('! ls -l'), 'command', 'S-1201：! 开头（有空格）→ command';
is dispatch-kind('!= 3'), 'raku', 'S-1201：!= 是 Raku 运算符，不是命令';
is dispatch-kind('!~~ /x/'), 'raku', 'S-1201：!~~ 也是 Raku 运算符';

# 命令体剥离
is command-body('! ls -l'), 'ls -l', 'command-body 去掉前缀与空白';
is command-body('!ls'), 'ls', 'command-body 支持紧贴写法';
is command-body('ls'), '', 'command-body 非命令行返回空串';

# ── S-1202/1203 打印：raku 模式带 Out[n] ────────────────────
my $p = Printer.new(:mode<raku>);
my Str $out = $p.render(42);
like $out, /^'Out[' \d+ ']' \s+ '42'$/, 'S-1202：raku 模式打 Out[n] + 值';
like $p.render('hi'), /'Out[' \d+ ']' \s+ 'hi'$/, 'Out[n] 序号自增';

# ── S-1203 command 模式无标签 ───────────────────────────────
my $pc = Printer.new(:mode<command>);
is $pc.render(42), '42', 'S-1203：command 模式直接打值，无 Out[n]';

# ── S-1204 quiet / S-1205 script ────────────────────────────
is Printer.new(:mode<quiet>).render(42), '', 'S-1204：quiet 模式不打印';
is Printer.new(:mode<script>).render(42), '', 'S-1205：脚本模式一律不自动打印';

# ── 空值不发，0/False 要发 ──────────────────────────────────
my $pn = Printer.new(:mode<command>);
is $pn.render(Nil), '', 'Nil 不打印';
is $pn.render(Str), '', '空 Str 不打印';
is $pn.render(()), '', '空 List 不打印';
is $pn.render(0), '0', '0 是有效值，必须打印';
is $pn.render(False), 'False', 'False 是有效值，必须打印';

done-testing;
