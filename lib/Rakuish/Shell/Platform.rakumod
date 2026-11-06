unit module Rakuish::Shell::Platform;

# ── Rakuish::Shell::Platform —— 跨平台工具函数 ────────────────────────
# Phase 0 核心：把 POSIX/Linux 硬编码抽成 helper

our sub default-tmpdir(--> Str) is export {
    my $t = (%*ENV<TEMP> // %*ENV<TMP> // q{}).Str;
    return $t if $t.chars && $t.IO.e;
    return $*TMPDIR.Str if $*TMPDIR.defined && $*TMPDIR.Str.IO.e;
    return '/tmp';
}

our sub default-shell-backend(--> Str) is export {
    try {
        if $*DISTRO.is-win {
            return 'bash' if run('where', 'bash', :out, :err(Nil)).exitcode == 0;
            return 'cmd'  if run('where', 'cmd',  :out, :err(Nil)).exitcode == 0;
            return 'native';
        }
        return 'bash' if run('which', 'bash', :out, :err(Nil)).exitcode == 0;
        return 'native';
    }
    return $*DISTRO.is-win ?? 'cmd' !! 'bash';
}

our sub shell-binary(Str $backend --> List) is export {
    given $backend {
        when 'bash'  { return ['bash', '-c'] }
        when 'cmd'   { return ['cmd', '/c']  }
        when 'native' { return [] }
        default      { return [] }
    }
}
