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
            $uid  = @f[0].Int;
            $gid  = @f[1].Int;
            # %a / %Lp 给的是八进制文本（'755'），parse-base(8) → 493。
            # 别写成 .Int.parse-base(8)：Int 没有 parse-base，try 会静默吞成 Any，
            # 然后 Any 塞进 Int 属性直接炸类型检查（曾在 Linux 侧连锁 3 个测试文件）。
            $mode = try { @f[2].parse-base(8) };
            last;
        }

        return $st unless $uid.defined;
        # 逐个按 defined 取舍，绝不让 Any 进 clone
        my %extra;
        %extra<uid>  = $uid  if $uid.defined;
        %extra<gid>  = $gid  if $gid.defined;
        %extra<mode> = $mode if $mode.defined;
        %extra.elems ?? $st.clone(|%extra) !! $st;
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
