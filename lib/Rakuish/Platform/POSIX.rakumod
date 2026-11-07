unit module Rakuish::Platform::POSIX;

use Rakuish::Platform;
use Rakuish::Platform::Base;
use Rakuish::Control;

# POSIX 后端：只覆盖与通用实现不同的部分
our class POSIX is export is Base {
    method path-sep(--> Str)  { '/' }
    method list-sep(--> Str)  { ':' }
    method exec-extensions(--> List) { () }
    method is-windows(--> Bool) { False }
    method is-case-insensitive(--> Bool) { False }

    method home-dir(--> Path) {
        my $h = %*ENV<HOME> // '.';
        Path.new(str => $h);
    }

    method temp-dir(--> Path) {
        my $t = %*ENV<TMPDIR> // '/tmp';
        Path.new(str => $t);
    }

    method chmod(Str $p, Int $mode) {
        my $r = try { run('chmod', $mode.fmt('%o'), $p, :out, :err) };
        Nil;
    }

    method enable-vt(--> Bool) { True }

    method term-width(--> Int) {
        my $r = try {
            my $proc = run('tput', 'cols', :out);
            my Str $s = $proc.out.slurp(:close).trim;
            $s.Int;
        };
        return 80 if $!;
        $r > 20 ?? $r !! 80;
    }
}
