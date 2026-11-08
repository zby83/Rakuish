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

# 绝对路径统一入口（返回 IO::Path，供后续 .parent 链使用）。
#
# ⚠ Windows 坑（实测 Rakudo 2026.09）：`"C:\a\b".IO.absolute.Str` 得到的是
#   **反斜杠 Str**，再喂回 `.IO` 时 `C:` 会被当成 URI scheme 吃掉 ⇒ 路径变成
#   `\a\b`（盘符丢失）。所以这里先把反斜杠规范成正斜杠再解析。
#   `.parent` 链全程保持 IO::Path，不经过 Str 往返，盘符就不会掉。
our sub abs-io(Str $p --> IO::Path) is export {
    my $q = $p;
    $q = $q.subst('\\', '/', :g) if $*DISTRO.is-win;
    $q.IO.absolute.IO
}

# PATH 的分隔符：POSIX `:` / Windows `;`
our sub path-sep(--> Str) is export { $*DISTRO.is-win ?? ';' !! ':' }

# PATH 的值（大小写不敏感）。
#
# ⚠ Windows 坑（实测 Rakudo 2026.09）：`%*ENV` 的键是 Windows 环境块里的**原样**
#   拼写，`Path` 而不是 `PATH`。写 `%*ENV<PATH>` 得到的是空串（不是 Nil），
#   `// q{}` 兜不住 ⇒ 所有 PATH 扫描（命令回退 / 补全 / 内建 which）**静默**失效，
#   表现成「命令明明装了却找不到」，排查时极难定位。
our sub env-path(--> Str) is export {
    my $v = %*ENV<PATH>;
    return $v.Str if $v.defined && $v.Str.chars;
    for %*ENV.kv -> $k, $val {
        return $val.Str if $k.uc eq 'PATH' && $val.defined;
    }
    q{}
}

# 常驻 shell daemon 是否可用。
# daemon 的启动 / 探活 / 关闭全是 POSIX 原语：
#   启动 `nohup … >/dev/null 2>&1 &`、探活 `kill -0 <pid>`、关闭 `kill <pid>`。
# Windows 没有 nohup / `&` / /dev/null / kill ⇒ 一律不可用，
# 调用方（start-daemon-if-needed / daemon-running / stop-daemon）应**静默**
# 退化成「每条命令起一次引擎进程」——功能完全等价，只多约 200ms 进程启动。
our sub daemon-supported(--> Bool) is export { !$*DISTRO.is-win }

# 进程退出码归一化。
# Windows 把进程退出码当 **32 位无符号**返回：命令不存在时 MoarVM 拿到
# `0xFFFFFFF0`（4294967280），POSIX 上同一情形是 -16 或 127。
# 不归一的话 REPL 会显示 `〔!nosuchcmd〕exit 4294967280`，用户完全看不懂。
our sub norm-exitcode(Int $code --> Int) is export {
    return $code if $code >= 0 and $code <= 0x7FFFFFFF;
    return $code - 0x100000000 if $code > 0x7FFFFFFF;
    $code;
}

# 「这个文件可执行吗？」
#
# ⚠ 不要在 Windows 上调 `IO::Path.x`：Rakudo 的实现会拿 PATHEXT 去
#   `rindex`，碰上空的扩展名项就抛
#   `rindex search target requires a concrete string, but got null`，
#   而且这异常在 `try` 里也能把整个 `ls -l` 拖死（实测 t/14-bin.t、
#   t/22-ls-color.t 都因此 255 退出）。
#   Windows 本来就没有 x 位 ⇒ 用扩展名集合近似（与 PATHEXT 一致的常见项）。
my constant WIN-EXEC-EXTS = <exe bat cmd com ps1>;

# Windows 的可执行扩展名（补全 / PATH 扫描要按它展开候选）
our sub exec-extensions(--> List) is export { WIN-EXEC-EXTS.List }

our sub is-exec(IO::Path $p --> Bool) is export {
    if $*DISTRO.is-win {
        return False unless $p.e and !$p.d;
        my $ext = $p.extension.lc;
        return so $ext eq any(WIN-EXEC-EXTS);
    }
    # POSIX：`try` 兜底 —— 某些文件系统不支持 x 位探测
    return so try { $p.x } // False;
}

# 引擎解释器：POSIX 上让 Engine 走 rakupp/moar 候选链（见 engine-interpreter），
# Windows 上没有 rakupp / rakubrew 那套布局，直接用**当前正在跑的** raku。
# ── 反斜杠：转义符 vs Windows 路径分隔符 ────────────────────────────
#
# bash 语义里裸位置的 `\` 是**转义符**（`a\ b` 是一个词）。但 Windows 的
# 原生路径分隔符也是 `\` —— 于是 `echo hi > C:\Users\a.txt` 按 bash 规则
# 会被吃成 `C:Usersa.txt`，重定向/参数因此指向一个不存在的路径，而且**静默**
# 失败（不报错、不建文件），在 Windows 上极难排查。
#
# 折中判据（两边语义都保住）：
#   · 反斜杠后面是**元字符**（空格/引号/`$`/`|`/`&`/`;`/`<`/`>`/`(`/`)`/
#     `*`/`?`/`[`/`]`/`~`/`#`/`\`/反引号/`{`/`}`）⇒ 仍按 bash **转义**处理，
#     `echo a\ b`、`echo \*` 这类写法在两个平台上行为一致；
#   · 后面是**普通字符**（`C:\Users` 的 `U`、`C:\Windows` 的 `W` …）⇒ 当
#     路径分隔符**原样保留**。
#
# `\` 本身是元字符 ⇒ `C:\\x`（真的想写反斜杠）依旧是转义，不会被误判。
my constant BSL-META = (' ', "\t", '"', "'", '$', '|', '&', ';', '<', '>',
                        '(', ')', '*', '?', '[', ']', '~', '#', '\\', '`', '{', '}');

# 这个反斜杠该当「Windows 路径分隔符」吗？（是则原样保留，不当转义）
our sub bsl-path-sep(Str $next --> Bool) is export {
    return False unless $*DISTRO.is-win;
    return False unless $next.chars;
    !($next.substr(0, 1) (elem) BSL-META);
}

our sub default-interpreter(--> Str) is export {
    return q{} unless $*DISTRO.is-win;
    my $exe = ($*EXECUTABLE // q{}).Str;
    return $exe if $exe.chars && $exe.IO.e;
    return q{};
}

our sub shell-binary(Str $backend --> List) is export {
    given $backend {
        when 'bash'  { return ['bash', '-c'] }
        when 'cmd'   { return ['cmd', '/c']  }
        when 'native' { return [] }
        default      { return [] }
    }
}

# ══════════════════════════════════════════════════════════════════
# 中断信号状态（0.27.2 从 Rakuish::Loop 迁出 —— Ctrl-C 处理是平台行为）
# ══════════════════════════════════════════════════════════════════

our $INTERRUPTED is export      = False;

our $SIGNAL-INSTALLED is export = False;

our sub note-interrupt(--> Nil) is export {
    $INTERRUPTED = True;
    try {
        if $*ERR.defined && $*ERR.t {
            $*ERR.print("^C\n");
        }
    }
    Nil
}

our sub take-interrupt(--> Bool) is export {
    my $v = $INTERRUPTED;
    $INTERRUPTED = False;
    $v
}

our sub install-signal-handler(--> Nil) is export {
    return if $SIGNAL-INSTALLED;        # 重复装会重复 tap，必须只装一次
    $SIGNAL-INSTALLED = True;
    try {
        signal(SIGINT).tap: { note-interrupt() };
    }
    Nil
}
