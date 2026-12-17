use Test;
use lib $*PROGRAM.parent.parent.add('lib').Str;
use Rakuish::Precache;

# Rakuish::Precache::exec-profile —— Precache profile adapter 的语义对拍。
# 输出/错误/退出码必须与直接 `raku bin/rakuish -e <code>` 一致；不接的输入返回 fallback。

my $root = $*PROGRAM.parent.parent;
my $raku = $*EXECUTABLE.Str;

sub direct-e(Str $code --> Hash) {
    my $p = run($raku, $root.add('bin/rakuish').Str, '-e', $code, :out, :err);
    my $o = $p.out.slurp(:close);
    my $e = $p.err.slurp(:close);
    %( out => $o, err => $e, exit => $p.exitcode );
}

sub adapter(Str $code, Bool :$tty = False --> Hash) {
    Rakuish::Precache::exec-profile(%( binds => %( code => $code ), client_tty => $tty ));
}

{
    my %r = adapter('1+1');
    ok !%r<fallback>, '1+1 走 adapter（不 fallback）';
    is %r<exit>, 0, '1+1 exit 0';
    is %r<out>, "Out[1] = 2\n", '1+1 输出 Out[1] = 2';
    is %r<err>, '', '1+1 stderr 为空';
    my %d = direct-e('1+1');
    is %r<out>, %d<out>, '1+1 stdout 与直跑逐字节一致';
    is %r<exit>, %d<exit>, '1+1 exit 与直跑一致';
}

for ('say 6*7', '1/0') -> $code {
    my %r = adapter($code);
    ok !%r<fallback>, "{$code} 走 adapter";
    my %d = direct-e($code);
    is %r<out>, %d<out>, "{$code} stdout 与直跑一致";
    is %r<err>, %d<err>, "{$code} stderr 与直跑一致";
    is %r<exit>, %d<exit>, "{$code} exit 与直跑一致";
}

{
    for ('ls', '1; 2', 'sub f() { 1 }') -> $code {
        my %r = adapter($code);
        ok %r<fallback>, "{$code} Tier1 不接 → fallback";
        is %r<reason>, 'tier1_unsupported', "{$code} fallback reason=tier1_unsupported";
    }
    for ('exit 42', 'quit 3', 'say "exit"') -> $code {
        my %r = adapter($code);
        ok %r<fallback>, "{$code} 进程级退出 → fallback（不杀常驻 worker）";
        is %r<reason>, 'process_exit_fallback', "{$code} fallback reason=process_exit_fallback";
    }
}

{
    my %r = adapter('1+1', :tty(True));
    ok %r<fallback>, 'tty 客户端 → fallback（与直跑 CLI tty 语义一致）';
    is %r<reason>, 'tty_fallback', 'tty fallback reason';
}

done-testing;
