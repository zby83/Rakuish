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

    # ── §7.3：POSIX 上 uid/gid/mode 必须有值 ──────────────────────
    # Raku 核心不暴露这三个字段，退回 coreutils/BSD stat 取；
    # 取不到就保持未定义（绝不假报 0，上层只准用 .defined 判断）。
    method stat(Str $p --> Stat) {
        my $st = callsame();
        return $st unless $st.is-file || $st.is-dir;

        my ($uid, $gid, $mode);
        # GNU stat：-c '%u %g %a'；BSD/macOS stat：-f '%u %g %Lp'
        for ('-c', '%u %g %a'), ('-f', '%u %g %Lp') -> ($flag, $fmt) {
            my $out = try {
                my $proc = run('stat', $flag, $fmt, $p, :out, :err);
                $proc.out.slurp(:close).trim;
            };
            next unless $out.defined && $out.chars;
            my @f = $out.words;
            next unless @f.elems >= 3 && @f[0] ~~ /^\d+$/;
            ($uid, $gid, $mode) = @f[0].Int, @f[1].Int, (try { @f[2].Int.parse-base(8) });
            last;
        }

        return $st unless $uid.defined;
        $st.clone(:$uid, :$gid, :$mode);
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
