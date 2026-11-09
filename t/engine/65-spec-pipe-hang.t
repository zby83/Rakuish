use lib 'lib';
use Test;
use Rakuish::Platform;
use Rakuish::Executor;
use Rakuish::Parser;

# ══════════════════════════════════════════════════════════════════
# t/65-spec-pipe-hang.t —— 设计文档 §12 R3「管道挂死」回归用例
# ══════════════════════════════════════════════════════════════════
# R3 原文：spawn 后必须立刻关掉不属于自己的管道端，否则下游永远收不到 EOF；
#          **E2E 必须有管道挂死用例（带超时）**。
# 这里用 60 秒硬超时把"挂死"变成"测试失败"，而不是让 prove 永远卡住。
# 断言统一走「重定向到文件再读」，因为管道的最后一段是外部程序时会直接继承
# 父进程 stdout（不经过 executor 的捕获缓冲）。

my $plat = platform();
require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');

my Str $sandbox = $*CWD.add("t/tmp-pipehang-{$*PID}").Str;
$sandbox.IO.mkdir unless $sandbox.IO.e;
my Str $out = $sandbox ~ '/out.txt';
LEAVE { try { $sandbox.IO.dir>>.unlink; $sandbox.IO.rmdir } }

sub make-ex() {
    my $ex = Rakuish::Executor::Executor.new;
    for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
    for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }
    $ex.capture-mode(True);
    $ex;
}

sub guarded(Str $what, Str $line) {
    my $p = start {
        my $ex = make-ex();
        $ex.run(Rakuish::Parser::parse-ast($line));
    };
    my $done = await Promise.anyof($p, Promise.in(60));
    unless $p.status ~~ Kept {
        flunk "$what：60 秒内未返回（疑似管道挂死，R3）";
        return Nil;
    }
    $p.result;
}

# 探针用当前解释器自身：Windows 侧路径含空格风险，POSIX 侧没有 raku.exe。
my Str $RK = $*EXECUTABLE.Str ~~ /\s/ ?? '"' ~ $*EXECUTABLE.Str ~ '"' !! $*EXECUTABLE.Str;
sub rk(*@code) { $RK ~ ' ' ~ @code.map({ "-e " ~ q{'} ~ $_ ~ q{'} }).join(' ') }

# ── R3-1：大流量 外部 → 外部 ─────────────────────────────────────
# Win32 上 Rakudo 不能用 IO::Handle 做进程间直连（supports-native-pipe=False），
# 会降级成临时文件中转；这里正验降级路径不会因"父端没关"而卡住。
{
    my Str $line = rk(q{print "x" x 1048576}) ~ ' | '
                 ~ rk(q{my $n = 0; $n += .chars for $*IN.lines; say $n}) ~ " > $out";
    my $st = guarded('外部→外部 1MB 透传', $line);
    with $st {
        is .exit-code, 0, 'R3-1：1MB 外部管道不挂、退出码 0';
        like (slurp $out), /'1048576'/, 'R3-1：下游收到全部 1MB（没提前 EOF、没截断）';
    }
}

# ── R3-2：三段外部管道 ────────────────────────────────────────────
{
    my Str $line = rk(q{say (1..3).join(",")}) ~ ' | '
                 ~ rk(q{say $*IN.slurp.trim.uc}) ~ ' | '
                 ~ rk(q{say $*IN.slurp.trim ~ "!"}) ~ " > $out";
    my $st = guarded('三段管道', $line);
    with $st {
        is .exit-code, 0, 'R3-2：三段管道退出码 0（无 EOF 死锁）';
        like (slurp $out), /'1,2,3!'/, 'R3-2：数据穿透三段管道';
    }
}

# ── R3-3：外部 → 内建对象 → 外部（对象序列化后继续走管道）─────────
{
    my Str $line = rk(q{say "a"; say "b"}) ~ q{ | where name =~ 'a' | }
                 ~ rk(q{say $*IN.slurp.chars > 0}) ~ " > $out";
    my $st = guarded('对象→外部', $line);
    with $st {
        is .exit-code, 0, 'R3-3：对象→外部 链路不挂';
        like (slurp $out), /:i 'true'/, 'R3-3：外部程序收到了序列化文本';
    }
}

done-testing;
