unit module Rakuish::Shell::Exec;

use NativeCall;

use Rakuish::Shell::Lexer;
use Rakuish::Shell::Parser;
use Rakuish::Shell::Expand;
use Rakuish::Slow;

# Rakuish::Shell::Exec —— 原生管道 / 重定向执行层
#
# 移植自 v/rakuish.v 的 `run_pipeline`（V 版 608 行里的执行部分）。
#
# ══════════════════════════════════════════════════════════════════════
# ⚠⚠⚠ 本文件最重要的一条设计约束：**不要用 fork + 在子进程里 exec** ⚠⚠⚠
# ══════════════════════════════════════════════════════════════════════
#
# 原因（实测踩出来的，不是推测）：
# **MoarVM 是多线程运行时**（GC 线程、异步调度器线程…）。`fork()` 只复制调用
# 线程 —— 其它线程在 fork 那一刻正持有的锁，在子进程里**永远解不开**。
# 于是子进程里只要触发一次 GC / 调度器，就会**永久卡在 futex 上**。
#
# 症状极具迷惑性：
#   · 父进程停在 `waitpid`，子进程停在 `futex_wait`（`/proc/<pid>/wchan` 可见）
#   · **同样的代码有时能跑通、有时卡死**（取决于 fork 那一刻有没有线程持锁）
#   · 单条命令（不走 fork）永远正常
#   · 连「子进程里只调 libc 原生函数」也**不能保证安全** ——
#     NativeCall 的调度器自己会分配内存，分配可能触发 GC → 一样卡死
#     （实测：480 次执行里卡死 1 次，约 0.2%）
#
# 所以最终方案是 **`posix_spawn(3)`**：
#   · 进程创建由 **libc** 负责（内部是 clone(CLONE_VM|CLONE_VFORK)），
#     **我们的运行时完全不参与** ⇒ 没有锁继承问题 ✅
#   · 管道/重定向靠 `posix_spawn_file_actions_adddup2` 描述 ——
#     **不需要子进程**去执行 dup2 ✅（也就没有「子进程里跑 Raku 代码」的风险）
#   · argv 数组用 `strdup` + `CArray[Pointer]` 造，NULL 终止符用
#     `getenv` 取一个必然不存在的变量名（返回 NULL 指针）
#
# V 版是「fork + 子进程里 dup2 + execvp」—— V 的运行时是单线程的，
# 所以它没这个问题；Raku 这边必须换成 posix_spawn。
#
# ── 结果类型沿用 Slow::SlowResult ─────────────────────────────────
# 字段形状与 Slow 的完全一致（code / found / passed / out / stdout / stderr），
# 这样 Loop 侧不必区分「原生路径」与「sh 回退路径」两条路。

# ── libc 原语 ──────────────────────────────────────────────────────
# 注意：**必须写两个独立 trait**（`is native is symbol<...>`）。
# 写成 `is native(:symbol<chdir>)` 会把 symbol 误当库名
# （HANDOFF §4.2 坑 19）。
#
# `CArray[int32]` 形参：NativeCall 把它当**裸指针**传给 C 侧
# （实测两个后端都正确）。但有个前提 —— **数组必须先有正确的长度**：
# `CArray[int32].new(2)` 实际只建了 **1 个槽位**（实测 `.elems = 1`），
# 于是 native 写不进第二个元素（fds 变成 [3,0]）。
# 正确写法：先 `CArray[int32].new`，再给下标 **赋值**（赋值会自动扩容）。
#
# `CArray[Pointer]` 形参：execvp / posix_spawnp 的 argv 就是它 ✅。

sub c-pipe(CArray[int32]) is native is symbol<pipe> returns int32 { * }
sub c-dup2(int32, int32) is native is symbol<dup2> returns int32 { * }
sub c-close(int32) is native is symbol<close> returns int32 { * }
sub c-open(Str, int32, int32) is native is symbol<open> returns int32 { * }
sub c-waitpid(int32, CArray[int32], int32) is native is symbol<waitpid> returns int32 { * }
sub c-getpid() is native is symbol<getpid> returns int32 { * }
sub c-strdup(Str) is native is symbol<strdup> returns Pointer { * }
sub c-getenv(Str) is native is symbol<getenv> returns Pointer { * }
sub c-malloc(int32) is native is symbol<malloc> returns Pointer { * }
sub c-free(Pointer) is native is symbol<free> returns int32 { * }
sub c-fcntl(int32, int32, int32) is native is symbol<fcntl> returns int32 { * }
sub c-posix-spawn-file-actions-init(Pointer) is native is symbol<posix_spawn_file_actions_init> returns int32 { * }
sub c-posix-spawn-file-actions-adddup2(Pointer, int32, int32) is native is symbol<posix_spawn_file_actions_adddup2> returns int32 { * }
sub c-posix-spawnp(CArray[int32], Str, Pointer, Pointer, CArray[Pointer], Pointer) is native is symbol<posix_spawnp> returns int32 { * }

# Linux x86_64 的常量
our $O-RDONLY  = 0;
our $O-WRONLY  = 1;
our $O-CREAT   = 64;
our $O-TRUNC   = 512;
our $O-APPEND  = 1024;
our $FILE-MODE = 420;        # 0o644
our $F-SETFD   = 2;          # fcntl 的命令
our $FD-CLOEXEC = 1;         # 关闭即关
our $ACTIONS-SIZE = 512;     # posix_spawn_file_actions_t 的分配大小（不透明结构，取够）

# NULL 终止符的来源：getenv 一个**必然不存在**的变量名 → 返回 NULL 指针。
# （不能写死一个真实变量名 —— 万一被设置了，argv 就不 terminated 了。）
our $NULL-ENV-NAME = 'RKUISH_INTERNAL_NULL_TERMINATOR_7f3a91c8';

# ── 计划：一条命令的 argv + 重定向 ────────────────────────────────
class Plan is export {
    has List $.argv;      # List of Str（已展开）
    has List $.redirs;    # List of Redirect
}

# ── 我们**不实现**的 shell 内建 ───────────────────────────────────
# 这些命令的语义依赖**会话状态**（cd 改进程目录、export 改环境、
# read 读 stdin、exit 退出会话）。自己实现一半比交给 sh 更糟，
# 所以整段交 sh —— 行为与改造前完全一致（改造前也是 `sh -c`）。
our $SH-BUILTINS = <cd export unset set alias source . eval exec trap ulimit
                    local readonly declare jobs fg bg wait umask shopt type
                    command builtin hash let times return exit break continue
                    shift getopts read enable>;
# 注意 `echo` / `printf` / `test` / `[` / `true` / `false` **不在表里**：
# 它们都有真正的可执行文件（/bin/echo、/usr/bin/printf …），
# 直接 exec 即可，行为与 sh 内建一致（连 `-e` / `-n` 都支持）。

# ── 小工具 ────────────────────────────────────────────────────────

# 冲掉缓冲。**spawn 之前必须做**：子进程继承了父进程的输出缓冲，
# 退出时再刷一次就会**输出重复**（实测 rakupp 上会重复）。
sub flush-stdio() {
    try { $*OUT.flush };
    try { $*ERR.flush };
    Nil
}

# 捕获用的临时文件序号（同进程内递增，避免同名）
our $CAP-SEQ = 0;

# 读一个文件的内容（可能不是合法 UTF-8 → 失败时给空串而不是炸掉）
sub slurp-file(Str $path --> Str) {
    return q{} unless $path.chars;
    my $s = try { slurp($path) };
    return q{} if $!;
    return q{} unless defined $s;
    $s.Str
}

# 给 fd 打上「关闭即关」标记。
# 为什么必须打：posix_spawn 的子进程会继承父进程所有**没有** FD_CLOEXEC 的 fd。
# 管道两端如果不打标记，就会被**所有** stage 继承 —— 读端永远等不到 EOF
# （写端的副本一直开着），管道就死了。
# 另外 dup2 出来的目标 fd（fd 0/1/2）会自动清掉这个标记 ✅（POSIX 规定），
# 所以「该继承的继承、不该继承的关掉」正好成立。
sub set-cloexec(Int $fd) {
    c-fcntl($fd, $F-SETFD, $FD-CLOEXEC);
    Nil
}

# ── argv 数组（execvp / posix_spawnp 要的 char**）──────────────────
sub make-argv(List $args --> CArray[Pointer]) {
    my $argv = CArray[Pointer].new;
    # ⚠ CArray **没有** `.push`（实测两后端都报
    # "Cannot resolve caller push(CArray[Pointer])"）——
    # 只能用下标赋值（赋值会自动扩容）。
    my $i = 0;
    for @$args -> $a {
        $argv[$i] = c-strdup($a);         # strdup 给出 NUL 结尾的副本
        $i++;
    }
    $argv[$i] = c-getenv($NULL-ENV-NAME); # NULL 终止符
    $argv
}

# ── 重定向 → posix_spawn file actions ─────────────────────────────
# dup2 的参数顺序是**极易写反**的地方：`dup2(oldfd, newfd)` 里
# **oldfd 是源、newfd 是目标**。
#   `2>&1` = dup2(1, 2) —— 让 fd2 指向 fd1 当前指向的东西
# 写反的症状极具误导性：dup2 返回成功、`2> file` 正常落盘、
# 只有 `2>&1` 静默失效。
#
# 【与 V 版的差异】V 版在 fork 出的子进程里「dup2 以 fd 1 为目标会静默失效」
# （实测），它的绕法是「目标为 fd1 时先 dup(1) 再 dup2(新fd → 源fd)」。
# 那是 **V 自己的 fd_dup2 封装**的问题，不是 POSIX 的问题 ——
# 我们直接调 libc 的 dup2 / posix_spawn file actions，**不需要**那个绕法，
# `> f 2>&1` 就是「先 dup2(file→1)，再 dup2(1→2)」。
#
# ⚠ 目标文件名**在父进程里就展开好** —— 这里没有子进程，
#   但也统一「展开发生在解析阶段」这条规矩。
sub add-redir-actions(Pointer $acts, List $redirs) {
    for @$redirs -> $r {
        if $r.kind eq 'dup' {
            # `N>&M` —— 让 fd N 指向 fd M 当前所指向的目标。
            # 实现就是 dup2(M, N)（**M 是源，N 是目标**）。
            c-posix-spawn-file-actions-adddup2($acts, $r.dup-fd, $r.fd);
            next;
        }
        my $flags = $O-RDONLY;
        if $r.kind eq 'out' {
            $flags = $O-WRONLY +| $O-CREAT +| $O-TRUNC;
        }
        elsif $r.kind eq 'append' {
            $flags = $O-WRONLY +| $O-CREAT +| $O-APPEND;
        }
        my $fd = c-open($r.target, $flags, $FILE-MODE);
        if $fd < 0 {
            next;         # 打不开：跳过
        }
        # 打开出来的 fd 打上 CLOEXEC：dup2 出去的那份（fd 0/1/2）会清掉标记，
        # 原始这份在 exec 时自动关闭 ✅（不用再单独 addclose）。
        set-cloexec($fd);
        c-posix-spawn-file-actions-adddup2($acts, $fd, $r.fd);
    }
    Nil
}

# ── 原生执行一条流水线 ───────────────────────────────────────────
# 语义（对齐 bash）：
#   · 每个 pipeline 段一个进程，段间用 pipe(2) 串起来
#   · 首段 stdin 继承父进程（交互式 REPL 下就是终端）
#   · 末段 stdout：直通时继承父进程；捕获时写临时文件后读回
#     （用文件而不是管道收集：父进程先 wait 再读，彻底避免管道缓冲区打满的死锁）
#   · 重定向用 posix_spawn file actions 描述（可覆盖管道布局）
sub exec-native(List $plans, Bool $negated, Bool $capture --> SlowResult) {
    my $n = $plans.elems;
    return SlowResult.new(:code(0), :found(True)) if $n == 0;

    # ── 段间管道 ──
    my @pr;      # 读端
    my @pw;      # 写端
    for (1 .. ($n - 1)) {
        my $fds = CArray[int32].new;
        $fds[0] = -1;
        $fds[1] = -1;          # 赋值自动扩容到 2 个槽位（见文件头注释）
        my $rc = c-pipe($fds);
        if $rc != 0 {
            return SlowResult.new(:code(1), :found(False),
                                  :passed($capture), :stderr("pipe failed\n"));
        }
        set-cloexec($fds[0]);
        set-cloexec($fds[1]);
        @pr.push: $fds[0];
        @pw.push: $fds[1];
    }

    # ── 捕获模式：末段 stdout / stderr → 临时文件 ──
    my $out-path = q{};
    my $err-path = q{};
    my $out-fd = -1;
    my $err-fd = -1;
    if $capture {
        my $base = '/tmp/rakuish-cap-' ~ c-getpid() ~ '-' ~ ($CAP-SEQ++);
        $out-path = $base ~ '.out';
        $err-path = $base ~ '.err';
        $out-fd = c-open($out-path, $O-WRONLY +| $O-CREAT +| $O-TRUNC, $FILE-MODE);
        $err-fd = c-open($err-path, $O-WRONLY +| $O-CREAT +| $O-TRUNC, $FILE-MODE);
        if $out-fd < 0 { $out-path = q{}; $out-fd = -1 }
        if $err-fd < 0 { $err-path = q{}; $err-fd = -1 }
        set-cloexec($out-fd) if $out-fd >= 0;
        set-cloexec($err-fd) if $err-fd >= 0;
    }

    # ── 逐段 spawn ──
    my @pids;
    my $spawn-failed = q{};
    for (0 ..^ $n) -> $i {
        my $plan = $plans[$i];

        # argv 数组在父进程里造好（libc 自己 fork+exec，不需要子进程）
        my $argv = make-argv($plan.argv);
        my $prog = $plan.argv[0];

        # flush 一下，免得子进程退出时把父进程的缓冲重复刷一遍
        flush-stdio();

        # file actions：管道布局 + 重定向（顺序即 bash 的顺序）
        my $acts = c-malloc($ACTIONS-SIZE);
        c-posix-spawn-file-actions-init($acts);
        if $i > 0 {
            c-posix-spawn-file-actions-adddup2($acts, @pr[$i - 1], 0);  # 上游读端 → stdin
        }
        if $i < $n - 1 {
            c-posix-spawn-file-actions-adddup2($acts, @pw[$i], 1);      # 本段写端 → stdout
        }
        elsif $out-fd >= 0 {
            c-posix-spawn-file-actions-adddup2($acts, $out-fd, 1);      # 末段 stdout → 捕获文件
        }
        if $err-fd >= 0 {
            c-posix-spawn-file-actions-adddup2($acts, $err-fd, 2);      # stderr → 捕获文件
        }
        add-redir-actions($acts, $plan.redirs);

        my $pid-arr = CArray[int32].new;
        $pid-arr[0] = 0;
        my $rc = c-posix-spawnp($pid-arr, $prog, $acts,
                                c-getenv($NULL-ENV-NAME), $argv,
                                c-getenv($NULL-ENV-NAME));
        c-free($acts);
        if $rc != 0 {
            # 启动失败（最常见：命令不存在）。bash 语义：127 + 一行提示。
            $spawn-failed = $prog ~ ": command not found\n";
            @pids.push: 0;
            next;
        }
        @pids.push: $pid-arr[0];
    }

    # ── 父进程：关掉自己的管道端 copy ──
    # 否则写端永远不 EOF，末段会一直等。
    for @pr -> $fd { c-close($fd) }
    for @pw -> $fd { c-close($fd) }
    if $out-fd >= 0 { c-close($out-fd) }
    if $err-fd >= 0 { c-close($err-fd) }

    # 逐个收尸，取**最后一条**的退出码（bash 语义）
    my $code = 0;
    for @pids -> $pid {
        if $pid == 0 {
            $code = 127;        # 启动失败的那一段
            next;
        }
        my $st = CArray[int32].new;
        $st[0] = 0;
        c-waitpid($pid, $st, 0);
        my $raw = $st[0];
        # ⚠ 位运算必须用 `+&` / `+|` / `+^` —— Raku 的 `&` `|` `^` 是
        # **Junction 运算符**（两个后端实测一致：`5 & 3` 的类型是 Junction，
        # 不是 Int）。写成 `&` 会让 exitcode 变成 Junction，
        # 赋给 Int 属性时直接报 "expected Int but got Junction"。
        if ($raw +& 0x7F) == 0 {
            $code = ($raw +> 8) +& 0xFF;     # 正常退出
        }
        else {
            $code = 128 + ($raw +& 0x7F);    # 被信号杀死 → 128 + 信号号
        }
    }
    if $spawn-failed ne q{} {
        try { $*ERR.print($spawn-failed) };
    }

    my $stdout = q{};
    my $stderr = q{};
    if $capture {
        $stdout = slurp-file($out-path);
        $stderr = slurp-file($err-path);
        try { unlink $out-path };
        try { unlink $err-path };
    }

    if $negated {
        $code = $code == 0 ?? 1 !! 0;        # `! cmd` → 退出码取反
    }

    SlowResult.new(
        :code($code),
        :found($code != 127),
        :passed($capture),
        :out($stdout ~ $stderr),
        :stdout($stdout),
        :stderr($stderr),
    )
}

# ── 快路径：单命令、无重定向、直通 ────────────────────────────────
# 直接用 Raku 的 `run(@argv)`：
#   · 不接返回值 = 继承 fd1 = **流式直通 + 原生 ANSI 全保留**
#   · argv 直接给程序，**不经过 shell** ⇒ 引号不会被二次解释
#     （`"a b"` 就是一个参数，不是两个）
#   · Raku 内部走 posix_spawn，**不 fork 我们的进程** ⇒ 没有 fork 锁死问题
my sub exec-fast(List $argv --> SlowResult) {
    if $argv.elems == 0 {
        return SlowResult.new(:code(0), :found(True));
    }
    my $code = try {
        my $p = run(@$argv);
        $p.exitcode // 0;
    };
    if $! {
        # 命令不存在（或起不来）：bash 语义给 127
        try { $*ERR.print($argv[0] ~ ": command not found\n") };
        return SlowResult.new(:code(127), :found(False));
    }
    SlowResult.new(:code($code), :found($code != 127))
}

# ── 这一行能不能原生跑？──────────────────────────────────────────
# 返回 False 表示「有我们不实现的语法」→ 调用方应把**原样文本**交 sh。
our sub native-supported(Str $line --> Bool) is export {
    my $trimmed = $line.trim;
    return True if $trimmed eq q{};
    my $lexed = lex($trimmed);
    return False if $lexed.unsupported ne q{};
    my $parsed = parse($lexed.tokens);
    return False if $parsed.unsupported ne q{};
    for @($parsed.pipelines) -> $pl {
        for @($pl.commands) -> $cmd {
            for @($cmd.args) -> $raw {
                next unless has-unquoted-glob($raw);
                return False unless glob-supportable(expand-arg($raw));
            }
            # 内建：命令名要看**展开后**的（`$CMD` 也可能是内建）
            my $name = q{};
            for @($cmd.args) -> $raw {
                $name = expand-arg($raw);
                last;
            }
            return False if $name (elem) $SH-BUILTINS;
        }
    }
    True
}

# ── 顶层：跑一行 shell ───────────────────────────────────────────
#
# 路由：
#   · 能原生跑 → 原生执行（管道 / 重定向 / argv 全部自己实现）
#   · 不能原生跑（`&&` `||` `$(...)` `{...}` 内建 …）→ **原样文本交 sh**
#
# 交 sh 时传的是**原始那一行**，不是我们重新拼的 —— 重拼会改变语义
# （引号、空白、转义都可能变样）。宁可让 sh 干它擅长的事。
our sub run-shell-line(Str $line, Bool :$capture = False --> SlowResult) is export {
    my $trimmed = $line.trim;
    return SlowResult.new(:code(0), :found(True)) if $trimmed eq q{};

    my $lexed = lex($trimmed);
    if $lexed.unsupported ne q{} {
        return run-shell($trimmed, :capture($capture));
    }
    my $parsed = parse($lexed.tokens);
    if $parsed.unsupported ne q{} {
        return run-shell($trimmed, :capture($capture));
    }
    if $parsed.pipelines.elems == 0 {
        return SlowResult.new(:code(0), :found(True));
    }

    # 展开 + 预检（内建 / 不可处理的 glob）
    my @pipe-plans;
    for @($parsed.pipelines) -> $pl {
        my @plans;
        for @($pl.commands) -> $cmd {
            my @argv;
            my $bad = False;
            for @($cmd.args) -> $raw {
                my $expanded = expand-arg($raw);
                if has-unquoted-glob($raw) {
                    if not glob-supportable($expanded) {
                        $bad = True;
                        last;
                    }
                    for @(glob-expand($expanded)) -> $g { @argv.push: $g }
                }
                else {
                    @argv.push: $expanded;
                }
            }
            if $bad {
                return run-shell($trimmed, :capture($capture));
            }
            if @argv.elems > 0 and @argv[0] (elem) $SH-BUILTINS {
                return run-shell($trimmed, :capture($capture));
            }
            # 重定向目标在**解析阶段**就展开好
            my @redirs;
            for @($cmd.redirs) -> $r {
                if $r.kind eq 'dup' {
                    @redirs.push: Redirect.new(:kind('dup'), :target(q{}),
                                               :fd($r.fd), :dup-fd($r.dup-fd));
                }
                else {
                    @redirs.push: Redirect.new(:kind($r.kind),
                                               :target(expand-arg($r.target)),
                                               :fd($r.fd));
                }
            }
            # ⚠ 先拷贝再传：命名实参里的数组是**后期绑定**的
            # （`:argv(@argv)` 保存的是变量而不是当时的值）——
            # 不拷贝的话所有 Plan 都会拿到最后一条命令的参数。
            my @argv-snap = @argv;
            my @redirs-snap = @redirs;
            @plans.push: Plan.new(:argv(@argv-snap), :redirs(@redirs-snap));
        }
        my %pp;
        %pp<plans> = @plans;
        %pp<negated> = $pl.negated;
        @pipe-plans.push: %pp;
    }

    # ── 逐条流水线执行（`;` 分隔：bash 语义 —— 后面的照跑）──
    #
    # 捕获模式下要**累加**各条流水线的输出：`echo one ; echo two` 的
    # 完整输出是 "one\ntwo\n"。只留最后一条的话前半段就丢了
    # （V 版有这个同样的 bug：run_line 里 `last = run_pipeline(...)` 覆盖）。
    my $code = 0;
    my $found = True;
    my $acc-out = q{};
    my $acc-err = q{};
    for @pipe-plans -> $pp {
        my @plans = @($pp<plans>);
        my $negated = $pp<negated>;

        # 快路径：单命令、无重定向、且不捕获
        if @plans.elems == 1 and @plans[0].redirs.elems == 0 and !$capture {
            my $r = exec-fast(@plans[0].argv);
            $code = $r.code;
            $found = $r.found;
            next;
        }
        my $r = exec-native(@plans, $negated, $capture);
        $code = $r.code;
        $found = $r.found;
        if $capture {
            $acc-out ~= $r.stdout;
            $acc-err ~= $r.stderr;
        }
    }

    if $capture {
        return SlowResult.new(
            :code($code),
            :found($found),
            :passed(True),
            :out($acc-out ~ $acc-err),
            :stdout($acc-out),
            :stderr($acc-err),
        );
    }
    SlowResult.new(:code($code), :found($found))
}
