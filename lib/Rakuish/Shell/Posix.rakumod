unit module Rakuish::Shell::Posix;

# ── Rakuish::Shell::Posix —— POSIX-specific exec layer ────────────────
# 从 Exec.rakumod 拆出来的 POSIX NativeCall 代码
# 只在 Linux / macOS 上被 require（Windows 用 run() 外包 shell）

use NativeCall;
use Rakuish::Slow;
use Rakuish::Shell::Platform;    # default-tmpdir()
use Rakuish::Shell::Session;   # %VARS (会话变量)

# ════════════════════════════════════════════════════════════
# POSIX NativeCall 符号声明
# ════════════════════════════════════════════════════════════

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
# ⚠ 第 6 个参数（envp）是 `CArray[Pointer]`，**不是** `Pointer`。
#   之前这里写的是 `Pointer` + 传 NULL（= 继承父进程环境）——
#   实测两个后端对「`%*ENV` 的改动进不进子进程」的处理**不一致**
#   （MoarVM 进、rakupp 不进），所以改成显式传 envp。
sub c-posix-spawnp(CArray[int32], Str, Pointer, Pointer, CArray[Pointer], CArray[Pointer]) is native is symbol<posix_spawnp> returns int32 { * }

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
#
# ⚠ `export` / `unset` **不在表里**了 —— 它们由本模块自己处理
#   （见 `run-session-builtin`），因为它们要改的是**跨行存活**的
#   会话状态，交给 `sh -c` 的话进程一退出就没了。
# 内层命令（命令替换）的 stderr 暂存处。
# ⚠ 模块级变量：Rakuish 是单线程顺序执行 REPL，一行一行来 ⇒ 安全。
our Str $INNER-ERR = q{};

# 「这一行 native 后端跑不了」的退出码。0 = 没中止；2 = bash 的语法错误码。
#
# 为什么需要它（2026-11-05）：**命令替换的内层**不支持时，
# 错误发生在**内层**，而外层（`echo $( (echo a) )`）只是把内层的
# stdout 当替换结果 —— 内层的退出码/错误被**丢掉**了 ⇒
# 外层 echo 照跑、退出码 0（错！bash 这里是语法错误，退出码 2）。
#
# ⇒ 内层中止时把这个标记**传回外层**，外层在展开之后、执行之前中止。
our Int $ABORT-CODE = 0;

our $SH-BUILTINS = <cd alias source . eval exec trap ulimit
                    local readonly declare jobs fg bg wait umask shopt type
                    command builtin hash let times return exit break continue
                    shift getopts read enable>;
# 注意 `echo` / `printf` / `test` / `[` / `true` / `false` **不在表里**：
# 它们都有真正的可执行文件（/bin/echo、/usr/bin/printf …），
# 直接 exec 即可，行为与 sh 内建一致（连 `-e` / `-n` 都支持）。

# ── 小工具 ────────────────────────────────────────────────────────

# 冲掉缓冲。**spawn 之前必须做**：子进程继承了父进程的输出缓冲，
# 退出时再刷一次就会**输出重复**（实测 rakupp 上会重复）。
our sub flush-stdio() {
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

# ── envp 数组（posix_spawnp 的 envp 参数）──────────────────────────
#
# ⚠⚠ 为什么必须**显式构造** envp，而不是传 NULL（= 继承父进程环境）⚠⚠
#
# 实测（两个后端都验过）：
#   · MoarVM：`%*ENV` **就是**进程真实环境 ⇒ 传 NULL 时子进程能看到
#     REPL 里新写的 `%*ENV`。
#   · rakupp：`%*ENV` 与进程真实环境**不是同一份** ⇒ 传 NULL 时子进程
#     **看不到** REPL 里新写的 `%*ENV`。
# → 同一段代码在两个后端上**行为不同**，而且**不报错**。
#
# 这正是 HANDOFF §4.1 那类「静默给出不同结果」的坑。
# 所以：**永远显式构造 envp** —— 基础环境取 `%*ENV`（两后端都是
# 「REPL 启动时继承的那份」），再用会话变量覆盖。
# 这样两个后端行为一致，且会话变量**确定**能进到子进程。
sub make-envp(Hash $over = Hash.new --> CArray[Pointer]) {
    my $envp = CArray[Pointer].new;
    my $i = 0;

    # 基础环境：`%*ENV` 全量。
    # ⚠ `%*ENV.keys` 而不是 `for %*ENV -> $k, $v`：后者在两个后端上
    #   **都不支持**解构（rakupp 直接报 "Too few positionals passed"）。
    #   `for %*ENV -> $pair` 可以，但 key/value 要用 `.key` / `.value` 取。
    for %*ENV.keys -> Str $k {
        next if $k eq q{};              # 空 key 不合法
        next if $k.contains(q{=});      # key 里带 '=' 不合法
        # ⚠ **跳过会话变量**：同一个 key 出现两次时，各家 libc 的
        #   行为**不一致** —— 实测 `sh -c printenv` 看到的是**后者**，
        #   但 glibc 的 `getenv()` 返回的是**前者**（POSIX 也没规定）。
        #   → 绝不让同一个 key 出现两次。
        #   会话变量的值由下面那个循环统一写入（优先级更高）。
        next if %VARS.EXISTS-KEY($k);
        # 覆盖层（命令替换的子 shell 用）优先级最高，也不能重复出现
        next if $over.EXISTS-KEY($k);
        my $v = %*ENV{$k};
        $envp[$i] = c-strdup($k ~ q{=} ~ (($v // q{}).Str));
        $i++;
    }

    # 会话变量（`export` 过的）。
    # 注意 `set-var` 也会把它镜像进 `%*ENV`，所以这里其实是**兜底**：
    # 万一镜像失败（`%*ENV` 写入被拒），子进程仍能看到这个变量。
    for %VARS.keys -> Str $k {
        next if $over.EXISTS-KEY($k);   # 覆盖层优先，不能重复
        my $v = %VARS{$k};
        $envp[$i] = c-strdup($k ~ q{=} ~ (($v // q{}).Str));
        $i++;
    }

    # 覆盖层（预扫描的影子表 / 命令替换子 shell 的临时变量）
    for $over.keys -> Str $k {
        my $v = $over{$k};
        $envp[$i] = c-strdup($k ~ q{=} ~ (($v // q{}).Str));
        $i++;
    }

    $envp[$i] = c-getenv($NULL-ENV-NAME); # NULL 终止符
    $envp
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
our sub exec-native(List $plans, Bool $negated, Bool $capture,
                 Hash :$envover = Hash.new --> SlowResult) is export {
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
        my $base = (default-tmpdir() ~ "/rakuish-cap-") ~ c-getpid() ~ '-' ~ ($CAP-SEQ++);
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
        # envp **显式构造**（不传 NULL = 继承）：两个后端对
        # 「`%*ENV` 的改动是否进到子进程」的语义不同（见 make-envp
        # 的注释），显式传才能保证行为一致 + 会话变量一定传得进去。
        my $rc = c-posix-spawnp($pid-arr, $prog, $acts,
                                c-getenv($NULL-ENV-NAME), $argv,
                                make-envp($envover));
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
