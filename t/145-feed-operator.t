use Test;
use Rakuish::REPL::Session;
use Rakuish::Sys;

# ══════════════════════════════════════════════════════════════════
# 145-feed-operator.t —— feed 链末尾 `routine.say` 形态改写（1.48.0 / ADR-0103）
# ══════════════════════════════════════════════════════════════════
# 要证的是：`==>` 右端只能是例程调用或可 `.append` 的变量，用户写
# `ls('.') ==> grep(...) ==> sort.say`（意图是「喂进 sort 后再对结果调 .say」）
# 会触发 Rakudo 编译错误。Rakuish 在 EVAL 前把整条链括起来、方法挂到结果上：
#   `(ls('.') ==> grep(...) ==> sort).say`。
# 同时：
#   · 改写只作用于顶层、无分号/赋值前缀的安全形态；
#   · 赋值前缀 / 变量方法 / 右端本就是例程调用 的形态保持原编译错误；
#   · 未改写且报 feed 运算符错误的形态附带一条可操作提示。

my $dir = $*TMPDIR.IO.add("rakuish-feed-op-{$*PID}");
$dir.mkdir;
for <a.raku b.raku c.txt> -> $f { $dir.add($f).spurt('x') }
LEAVE {
    for $dir.dir -> $f { try { $f.unlink } }
    try { $dir.rmdir }
}

my $s = Rakuish::REPL::Session.new(
    sys => Rakuish::Sys.new(:root($dir), :cwd($dir)));

# ── 1. 用户现场形态：sort.say 改写为 (链).say ─────────────────────
{
    my $r = $s.eval-line("(3,1,2) ==> sort.say");
    ok $r.ok, 'feed 链末尾 sort.say 改写后成功求值';
    like $r.out, /'1 2 3'/, 'sort 结果经 .say 输出';
    is $r.op, 'eval', '仍是 eval 格';
}

# ── 2. 与命令层同源：ls / grep / sort 串联 ─────────────────────────
{
    my $r = $s.eval-line("ls('.') ==> grep(*.extension eq 'raku') ==> sort.say");
    ok $r.ok, 'ls ==> grep ==> sort.say 改写后成功';
    like $r.out, /a\.raku/, '含 a.raku';
    like $r.out, /b\.raku/, '含 b.raku';
    nok $r.out.contains('c.txt'), '不混入非 raku 文件';
    # 输出按路径排序：a 在 b 前
    ok $r.out.index('a.raku') < $r.out.index('b.raku'), 'sort 生效（a 在 b 前）';
}

# ── 3. 带参数的例程调用：sort(块).say ──────────────────────────────
{
    my $r = $s.eval-line(q{ (1,3,2) ==> sort({$^b cmp $^a}).say });
    ok $r.ok, '带参数的例程调用 + .say 改写后成功';
    like $r.out, /'3 2 1'/, '自定义比较器排序生效';
}

# ── 4. 已有括号的例程调用：sort().say ──────────────────────────────
{
    my $r = $s.eval-line("(3,1,2) ==> sort().say");
    ok $r.ok, 'sort() + .say 改写后成功';
    like $r.out, /'1 2 3'/, '排序结果输出';
}

# ── 5. 方法链不只一个：sort.say 后还有链 ───────────────────────────
{
    my $r = $s.eval-line("(1,3,2) ==> sort.join(',')");
    ok $r.ok, 'sort.join(",") 改写为 (链).join';
    is $r.value, '1,2,3', 'join 作用在整条链的结果';
}

# ── 6. 不改写：赋值前缀（整格括号会改变语句结构）────────────────────
{
    my $r = $s.eval-line("my @x = (1,2) ==> sort.say");
    nok $r.ok, '赋值前缀的 feed 链保持原编译错误';
    like $r.err, /feed \s+ operators/, '仍是 feed 运算符编译错误';
}

# ── 7. 不改写：右端是变量方法（@x.push 语义不明）───────────────────
{
    my $r = $s.eval-line("(1,2) ==> @x.push");
    nok $r.ok, '右端是变量方法保持原错误';
    like $r.err, /feed \s+ operators/, '仍是 feed 运算符编译错误';
}

# ── 8. 不改写：右端本就是例程调用（正常 feed 链不受影响）────────────
{
    my $r = $s.eval-line("(3,1,2) ==> sort()");
    ok $r.ok, '右端是例程调用的正常 feed 链不受影响';
    is $r.value.join(','), '1,2,3', '排序结果正确';
}

# ── 9. 不改写：顶层分号前缀 ────────────────────────────────────────
{
    my $r = $s.eval-line("foo; (1,2) ==> sort.say");
    nok $r.ok, '顶层分号前缀保持原错误';
    like $r.err, /feed \s+ operators/, '仍是 feed 运算符编译错误';
}

# ── 10. 错误提示：未改写且命中 feed 运算符错误时给可操作提示 ───────
{
    my $r = $s.eval-line("(1,2) ==> .table");
    nok $r.ok, '`==> .table` 保持不合法（文档边界）';
    like $r.err, /提示/, '附一条可操作提示';
}

# ── 11. 字符串 / 注释里的 ==> 不受改写 ─────────────────────────────
{
    my $r = $s.eval-line('say "a ==> b.say"');
    ok $r.ok, '字符串里的 ==> 不是 feed 运算符';
    ok $r.out.contains('a ==> b.say'), '字符串原样输出';
}

# ── 12. heredoc 内容不参与改写 ─────────────────────────────────────
{
    my $r = $s.eval-line(q:to/EOT/.chomp);
say q:to/END/;
x ==> y.say
END
EOT
    ok $r.ok, 'heredoc 内容里的 ==> 不被改写';
    ok $r.out.contains('x ==> y.say'), 'heredoc 内容原样输出';
}

done-testing;
