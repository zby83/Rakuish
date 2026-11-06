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
    # Windows: 直接走 native（跨平台纯 Raku 后端，不依赖 bash/cmd 外部依赖）
    if $*DISTRO.is-win { return 'native' }
    # Linux/macOS: 有 bash 用 bash，没有就 native
    try {
        return 'bash' if run('which', 'bash', :out, :err(Nil)).exitcode == 0;
    }
    return 'native';
}

our sub shell-binary(Str $backend --> List) is export {
    given $backend {
        when 'bash'  { return ['bash', '-c'] }
        when 'cmd'   { return ['cmd', '/c']  }
        when 'native' { return [] }
        default      { return [] }
    }
}
