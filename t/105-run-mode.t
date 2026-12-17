use Test;
use lib 't/lib';
use lib 'lib';
use Rakuish::REPL::Session;
use Rakuish::REPL::Shell;
use Rakuish::Script;
use Rakuish::Result;

# ════════════════════════════════════════════════════════════════════
# 105-run-mode.t —— 脚本的 run 模式（1.3.0）
#
# 普通脚本必须作为**独立编译单元**跑：`use v6` / `=finish` / `$*PROGRAM`
# 是 IO::Path / MAIN 分派 / exit 都是 Rakudo mainline 语义，不能塞进 REPL 的
# do { } 里 EVAL。三条入口共用同一执行器 Rakuish::Script：
#   · CLI：rakuish run <脚本> [参数...]（bin 在 require CLI 之前分流）
#   · CLI：rakuish -r <脚本> [参数...]（-r 是 run 的别名）
#   · CLI：rakuish <脚本> [参数...]（run 可省略）
#   · REPL：run <脚本> 命令 / run('脚本', 参数) 函数
# ════════════════════════════════════════════════════════════════════

sub repo-root(--> IO::Path) {
    my IO::Path $d = $*CWD.IO.absolute.IO;
    loop {
        return $d if $d.add('META6.json').e;
        my IO::Path $up = $d.parent;
        return $?FILE.IO.parent.parent.absolute.IO if $up.absolute.Str eq $d.absolute.Str;
        $d = $up;
    }
}

my $root = repo-root();
my $BIN  = $root.add('bin/rakuish');
my $exe  = $*EXECUTABLE.Str;

my $tmp = $*TMPDIR.IO.add("rk-run-{$*PID}");
$tmp.mkdir;
END {
    if $tmp.d {
        for $tmp.dir -> $f { try { $f.d ?? $f.rmdir !! $f.unlink } }
        try $tmp.rmdir;
    }
}

sub tmp-file(Str $name, Str $body --> IO::Path) {
    my $f = $tmp.add($name);
    $f.spurt($body);
    $f
}

sub invoke(*@args --> Hash) {
    my $p = run($exe, $BIN.Str, |@args, :out, :err, :cwd($root.Str));
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    { out => $out, err => $err, rc => $p.exitcode }
}

# 脚本里同时压 `use v6`、=finish、$*PROGRAM 的 IO::Path 语义 —— 这三样
# 正是「当 REPL 格 EVAL」时会丢的东西。
my $prog = tmp-file('prog.raku', q:to/SRC/);
    use v6;
    say "v6-ok";
    say "prog={$*PROGRAM.basename}";
    say "progtype={$*PROGRAM.^name}";
    say "args={@*ARGS.join(',')}";
    say "dsl={pwd().IO.basename}";
    =finish
    this line must not run
    SRC

# ── 1. CLI：显式 run ────────────────────────────────────────────────
my %r1 = invoke('run', $prog.Str, 'a', 'b');
is %r1<rc>, 0, 'rakuish run 正常退出';
like %r1<out>, /'v6-ok'/, 'use v6 可用（不再 Too late to switch language version）';
like %r1<out>, /'prog=prog.raku'/, '$*PROGRAM 是脚本本身';
like %r1<out>, /'progtype=IO::Path'/, '$*PROGRAM 是 IO::Path，不是 Str';
like %r1<out>, /'args=a,b'/, '参数原样进 @*ARGS';
# 目录名不能写死 `rakuish`：zef 从 git 安装时是 `Rakuish-git-...`，
# 断言必须对调用时传的 cwd（即 $root）取 basename。
my Str $root-name = $root.basename;
like %r1<out>, /"dsl=$root-name"/, '脚本里 DSL 短命令直接可用（pwd）';
unlike %r1<out>, /'must not run'/, '=finish 之后的源码不执行';

# ── 2. CLI：裸脚本（run 可省略）────────────────────────────────────
my %r2 = invoke($prog.Str, 'x');
is %r2<rc>, 0, 'rakuish <脚本> 正常退出';
like %r2<out>, /'args=x'/, '裸脚本同样把参数交给 @*ARGS';

# ── 2b. CLI：-r 别名 ───────────────────────────────────────────────
my %r2b = invoke('-r', $prog.Str, 'q');
is %r2b<rc>, 0, 'rakuish -r 与 run 同义（正常退出）';
like %r2b<out>, /'v6-ok'/, '-r 跑的是独立编译单元';
like %r2b<out>, /'args=q'/, '-r 同样把参数交给 @*ARGS';

my %r-noarg = invoke('-r');
is %r-noarg<rc>, 2, '-r 不带参数退出码 2';
like %r-noarg<err>, /'run 需要一个脚本路径'/, '-r 不给参数时给用法';

# ── 3. CLI：错误与用法 ─────────────────────────────────────────────
my %missing = invoke('run', $tmp.add('nope.raku').Str);
is %missing<rc>, 2, '缺文件退出码 2（run 形态）';
like %missing<err>, /'找不到脚本'/, '缺文件有明确报错';

my %missing2 = invoke($tmp.add('nope2.raku').Str);
is %missing2<rc>, 2, '缺文件退出码 2（裸脚本形态）';
like %missing2<err>, /'找不到脚本'/, '裸脚本缺文件同样明确';

my %noarg = invoke('run');
is %noarg<rc>, 2, 'run 不带参数退出码 2';
like %noarg<err>, /'run 需要一个脚本路径'/, 'run 不给参数时给用法';

my $open = tmp-file('open.raku', "my \@a = (\n");
my %open-r = invoke('run', $open.Str);
is %open-r<rc>, 2, '未闭合结构退出码 2';
like %open-r<err>, /'未闭合结构'/, '未闭合有明确报错';

# MAIN 分派与退出码都交给 Rakudo mainline
my $main = tmp-file('main.raku', q:to/SRC/);
    use v6;
    sub MAIN(Str $who) { say "hello $who"; exit 3 }
    SRC
my %m = invoke('run', $main.Str, '世界');
is %m<rc>, 3, 'MAIN 里的 exit 3 成为进程退出码';
like %m<out>, /'hello 世界'/, 'MAIN 正常分派';

# ── 4. bin 在 require CLI 之前分流（脚本模式不装载 Session）─────────
my Str $entry-src = $root.add('lib/Rakuish/Entry.rakumod').slurp;
my Int $i-script = $entry-src.index('require Rakuish::Script');
my Int $i-cli    = $entry-src.index('require Rakuish::CLI');
ok $i-script.defined && $i-cli.defined && $i-script < $i-cli,
   '入口调度（Rakuish::Entry）先分流脚本，再装载 CLI';
ok $entry-src.contains("eq '-r'"), '入口调度认得 -r 别名（与 run 同路径）';

# ── 5. REPL：run 命令 ──────────────────────────────────────────────
my $s = Rakuish::REPL::Session.new;
my Str $slash = $prog.Str.subst(:g, '\\', '/');
my $rc = $s.eval-line('run ' ~ $slash ~ ' a b');
is $rc.op // '', 'run', 'run 命令经命令表派发（op=run）';
ok $rc.ok, 'run 命令执行成功';
like $rc.out, /'v6-ok'/, 'REPL 里 run 的脚本也是独立编译单元';
like $rc.out, /'args=a,b'/, 'REPL 的 run 命令把参数交给脚本';
is $s.index, 0, 'run 不推进 REPL 格号';

my $miss = $s.eval-line('run ' ~ $tmp.add('no-such.raku').Str);
nok $miss.ok, 'REPL 里缺文件失败';
like $miss.err, /'找不到脚本'/, 'REPL 里缺文件报错清楚';

my $usage = $s.eval-line('run');
is $usage.code, 2, 'REPL 裸 run 退出码 2';
like $usage.err, /'用法: run'/, 'REPL 裸 run 给用法';

# ── 6. REPL：run(...) 函数 ─────────────────────────────────────────
my $fr = $s.eval-line("run('{$slash}', 'z')");
ok $fr.ok, 'run(...) 函数可用';
ok $fr.value ~~ Rakuish::Result::Result, '返回值是 Result';
like $fr.value.out, /'v6-ok'/, '函数形态同样跑独立脚本';
like $fr.value.out, /'args=z'/, '函数形态的参数进 @*ARGS';

# 其它参数形态不抢内建 run：交给 CORE::run（Proc）
my $builtin = $s.eval-line("run('{$exe}', '-e', 'say 1 + 1')");
ok $builtin.ok, '非脚本参数仍交给内建 run';
ok $builtin.value ~~ Proc, '内建 run 返回 Proc';
$builtin.value.exitcode;   # 收掉子进程，避免测试结束时残留

# ── 6b. 脚本声明与 DSL 同名的符号（1.5.1 / V-394）──────────────────
# `cat` 是 DSL 的导出（文件拼接），脚本自己写 `sub cat` 时曾报
# `Redeclaration of symbol '&cat'`。dsl-skip 静态扫出行首声明，
# 门面 Rakuish::DSL::Script 按 RAKUISH_DSL_SKIP 剔除同名项。
my $clash = tmp-file('clash.raku', q:to/SRC/);
    sub cat(*@xs) { 'mine' }
    my sub sql-quote(Str $s) { "q$s" }
    class HTML { method msg { 'own-html' } }
    say cat('a', 'b');
    say sql-quote('x');
    say HTML.msg;
    say pwd().IO.basename;
    say ls('.').elems >= 0;
    SRC

my Str $skip = Rakuish::Script::dsl-skip($clash.Str);
my @skip-names = $skip.split(',');
ok 'cat' (elem) @skip-names, 'dsl-skip 扫到脚本的 sub cat';
ok 'sql-quote' (elem) @skip-names, 'dsl-skip 扫到带连字符的 my sub sql-quote';
ok 'HTML' (elem) @skip-names, 'dsl-skip 扫到 class HTML';
nok 'sql' (elem) @skip-names, '连字符名字不会只捕到前半段（sql）';

my %c = invoke($clash.Str);
is %c<rc>, 0, '脚本声明 sub cat 时编译通过（不再 Redeclaration）';
like %c<out>, /^ 'mine' \n/, '脚本自己的 cat 优先（不是 DSL 的文件拼接）';
like %c<out>, /'qx'/, '脚本自己的 sql-quote 可用';
like %c<out>, /'own-html'/, '脚本自己的 class HTML 可用';
like %c<out>, /"$root-name"/, '其余 DSL 短命令照常可用（pwd）';
like %c<out>, /'True'/, '其余 DSL 短命令照常可用（ls）';

ok Rakuish::Script::command('x.raku').grep({ $_ eq 'Rakuish::DSL::Script' }).elems == 1,
   'command() 经 Rakuish::DSL::Script 门面加载 DSL';

# ── 7. 帮助 / 补全 / 静态守卫 ──────────────────────────────────────
ok Rakuish::REPL::Shell.usage('run').chars > 0, 'Shell.usage 认识 run';
ok $s.completions('ru', 2).elems > 0 && $s.completions('ru', 2)[0] eq 'run ',
   '命令名补全认识 run';
ok (Rakuish::REPL::Shell.command-groups<session>).List.grep(* eq 'run').elems == 1,
   'run 登记在 session 命令组里';

done-testing;
