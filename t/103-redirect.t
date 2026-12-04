use v6.d;
use Test;
use lib 'lib';
use Rakuish::REPL::Session;

# 0.162.0：`!` 行的重定向（`>` `>>` `<` `2>` `2>>` `2>&1`）。
#
# 规则见 Session/Exec.rakumod 的 !split-redirect。这里只钉行为：
#   · 单命令与管道末段的落盘 / 追加 / stdin；
#   · 2>&1 的无顺序语义（stderr 跟随 stdout 目标）；
#   · 引号内与 `! --` 之后不算重定向；
#   · 越界用法（非末段、fd 级、缺目标、--tty + 重定向）都明确 127。

my $s = Rakuish::REPL::Session.new(:snapshot-on(False));

# 不依赖 shell 内建：用当前 raku 可执行文件，Windows / POSIX 都能跑。
my Str $raku = '"' ~ $*EXECUTABLE.Str ~ '"';
my IO::Path $dir = $*TMPDIR.add("rakuish-redir-{$*PID}");
$dir.mkdir unless $dir.e;
END {
    try { $dir.dir>>.unlink };
    try { $dir.rmdir };
}

sub bang(Str $tail --> Any) { $s.eval-line('! ' ~ $tail) }

# ── stdout：> 落盘、>> 追加 ───────────────────────────────────────────
my Str $p1 = $dir.add('out.txt').Str;
my $r1 = bang($raku ~ ' -e "print 42" > "' ~ $p1 ~ '"');
ok $r1.ok, '! cmd > file 成功';
is $p1.IO.slurp, '42', 'stdout 写进了文件';
is $r1.out, '', '重定向后 Result.out 为空（render 不会回放）';
nok $r1.streamed, '落盘路径不标 streamed（没有实时输出过）';

$s.eval-line('! ' ~ $raku ~ ' -e "print 43" >> "' ~ $p1 ~ '"');
is $p1.IO.slurp, '4243', '>> 追加而不是覆盖';

# 紧贴写法与引号目标
my Str $p1b = $dir.add('tight.txt').Str;
$s.eval-line('! ' ~ $raku ~ ' -e "print q{t}" >"' ~ $p1b ~ '"');
is $p1b.IO.slurp, 't', '>file 紧贴写法等价';

# 同一路写两次：后者覆盖前者（bash 的 last-wins）
my Str $pa = $dir.add('lw-a.txt').Str;
my Str $pb = $dir.add('lw-b.txt').Str;
$s.eval-line('! ' ~ $raku ~ ' -e "print 7" > "' ~ $pa ~ '" > "' ~ $pb ~ '"');
nok $pa.IO.e, '先写的目标没有被创建（只开了最后一个）';
is $pb.IO.slurp, '7', 'last-wins：最后一个目标拿到输出';

# ── stdin：< ─────────────────────────────────────────────────────────
my IO::Path $pin = $dir.add('in.txt');
$pin.spurt("a\nb\n");
my $r3 = bang($raku ~ ' -e "print $*IN.slurp.trim" < "' ~ $pin.Str ~ '"');
is $r3.out, "a\nb", '< file 把文件接到首段 stdin';

# ── stderr：2> / 2>> ─────────────────────────────────────────────────
my Str $pe = $dir.add('err.txt').Str;
my $r4 = bang($raku ~ ' -e "note 1; print 2" 2> "' ~ $pe ~ '"');
ok $r4.ok, '! cmd 2> file 成功';
is $pe.IO.slurp.trim, '1', 'stderr 写进了文件';
is $r4.out.trim, '2', 'stdout 仍然照常进 Result';
is $r4.err, '', '被重定向的 stderr 不再进 Result';

$s.eval-line('! ' ~ $raku ~ ' -e "note 3" 2>> "' ~ $pe ~ '"');
is $pe.IO.slurp.trim, "1\n3", '2>> 追加（stderr 文件里两行）';

# ── 2>&1：stderr 跟随 stdout 目标 ────────────────────────────────────
my $r5 = bang($raku ~ ' -e "note 1; print 2" 2>&1');
like $r5.out, /'1'/, '2>&1 捕获模式：stderr 并进 out';
like $r5.out, /'2'/, '2>&1 捕获模式：stdout 仍在 out';
is $r5.err, '', '2>&1 捕获模式：Result.err 为空';

my Str $pm = $dir.add('m.txt').Str;
bang($raku ~ ' -e "note 1; print 2" 2>&1 > "' ~ $pm ~ '"');
my Str $mtext = $pm.IO.slurp;
like $mtext, /'1'/, '2>&1 与 > 同时给：stderr 也进文件';
like $mtext, /'2'/, '2>&1 与 > 同时给：stdout 也进文件';
# 顺序不敏感：调换书写顺序结果一样（这是刻意和 bash 不同的一点）
my Str $pm2 = $dir.add('m2.txt').Str;
bang($raku ~ ' -e "note 1; print 2" > "' ~ $pm2 ~ '" 2>&1');
my Str $m2text = $pm2.IO.slurp;
like $m2text, /'1'/, '调换顺序后 stderr 仍进同一个文件';
like $m2text, /'2'/, '调换顺序后 stdout 仍进同一个文件';

# ── 管道：只允许末段重定向，首段可以 < ───────────────────────────────
my Str $pp = $dir.add('p.txt').Str;
my $r7 = bang($raku ~ ' -e "print 42" | '
                ~ $raku ~ ' -e "print $*IN.slurp.trim" > "' ~ $pp ~ '"');
ok $r7.ok, '管道末段 > file 成功';
is $pp.IO.slurp, '42', '管道末段输出落盘';
is $r7.out, '', '管道末段落盘后 Result.out 为空';

my Str $pp2 = $dir.add('p2.txt').Str;
my $r7b = bang($raku ~ ' -e "print $*IN.slurp.trim" < "' ~ $pin.Str ~ '" | '
                 ~ $raku ~ ' -e "print $*IN.slurp.trim" > "' ~ $pp2 ~ '"');
is $pp2.IO.slurp, "a\nb", '管道首段 < file 有效（--stdin 的同义写法）';

# ── 引号内 / -- 之后：不算重定向 ─────────────────────────────────────
my Str $pq = $dir.add('q.txt').Str;
bang($raku ~ ' -e "print q{a>b}" > "' ~ $pq ~ '"');
is $pq.IO.slurp, 'a>b', '引号内的 > 是字面量，不是重定向';

my $rb = bang('-- ' ~ $raku ~ ' -e "print @*ARGS.join(q{,})" > x');
like $rb.out, /'>'/, '! -- 之后 > 原样当参数';
like $rb.out, /'x'/, '! -- 之后目标路径也原样当参数';

# ── 明确拒绝的越界用法 ───────────────────────────────────────────────
my $e1 = bang($raku ~ ' -e "print 1" > "' ~ $dir.add('z.txt').Str
                    ~ '" | ' ~ $raku ~ ' -e "$*IN.slurp"');
is $e1.code, 127, '非末段重定向是 127';
like $e1.err, /'末段'/, '报错说明重定向只能写末段';

my $e2 = bang($raku ~ ' -e "print 1" 2>&2');
is $e2.code, 127, '2>&2 这类 fd 级重定向是 127';
like $e2.err, /'fd 级'/, '报错点名只支持 2>&1';

my $e3 = bang($raku ~ ' -e "print 1" >');
is $e3.code, 127, '重定向缺目标是 127';
like $e3.err, /'缺少目标'/, '报错说明缺目标文件';

my $e4 = bang('--tty echo hi > "' ~ $dir.add('t.txt').Str ~ '"');
is $e4.code, 127, '--tty 与重定向互斥';
like $e4.err, /'--tty'/, '报错说明终端已交给子进程';

# 1.5.2 / V-395：`!!` 是 --tty 简写（必须写在行首，不能写成 `! !!`），
# 重定向同样互斥。
my $e4b = $s.eval-line('!!echo hi > "' ~ $dir.add('t2.txt').Str ~ '"');
is $e4b.code, 127, '!! 与重定向互斥';
like $e4b.err, /'--tty'/, '!! 的报错与 --tty 一致';

my $e5 = bang($raku ~ ' -e "print 1" | ' ~ $raku ~ ' -e "$*IN.slurp" < "' ~ $pin.Str ~ '"');
is $e5.code, 127, '管道非首段写 < 是 127';
like $e5.err, /'首段'/, '报错说明 < 只能写在首段';

# --stdin 与 < 不能同时给
my $e6 = bang('--stdin "' ~ $pin.Str ~ '" ' ~ $raku ~ ' -e "$*IN.slurp" < "' ~ $pin.Str ~ '"');
is $e6.code, 127, '--stdin 与 < 同时给是 127';
like $e6.err, /'只能给一个'/, '报错说明两者都是首段 stdin';

# worker（父进程透传）下只重定向 stderr：stdout 仍得由父进程写终端，
# 没有对应协议帧，必须明确拒绝而不是把原始输出塞进协议流。
my $sw = Rakuish::REPL::Session.new(:snapshot-on(False));
$sw.pipe-handler = -> $stages, *%opts {
    Rakuish::Result.new(:ok, :code(0), :op<exec>, :out(''), :err(''));
};
my $e7 = $sw.eval-line('! --pipe ' ~ $raku ~ ' -e "note 1; print 2" 2> "'
                       ~ $dir.add('pipe-err.txt').Str ~ '"');
is $e7.code, 127, 'worker 透传 + 只重定向 stderr 是 127';
like $e7.err, /'--pipe'/, '报错指向 --pipe 的取舍';

done-testing;
