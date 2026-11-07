unit module Rakuish::Shell::Engine;

use Rakuish::Shell::Session;
use Rakuish::Shell::Platform;
use Rakuish::Shell::Heredoc;
use Rakuish::Shell::Exec;
use Rakuish::Slow;
use JSON::Fast;

# Rakuish::Shell::Engine —— REPL 侧的 **shell 引擎客户端**
#
# ── 为什么要有「引擎」这一层 ────────────────────────────────────────
#
# ① **崩溃隔离**（最主要的好处）
#    `Shell::Exec` 做的是**裸 libc 调用**（pipe / dup2 / posix_spawnp /
#    malloc / waitpid / fcntl …）—— 一个野指针就是**段错误**。
#    放在独立进程里，引擎崩了只是**这一条命令**失败，REPL 活着。
#    （HANDOFF §4.5 记的那个「管道随机卡死」就是这块的伤。）
#
# ② **语义单一**：REPL 进程里**只有 Raku 语义**（`$` 永远是 Raku 变量）；
#    shell 语义（展开 / 管道 / heredoc / glob / 算术…）全在引擎那边。
#    「一个进程两套语法」的混乱从根上没了。
#
# ── 引擎有两个 **shell 后端** ────────────────────────────────────────
#
#   bash    —— 真 bash（`bash -c`）：**语义 100% 准、零维护**（默认）
#   native  —— 本项目自己实现的 Raku shell 层（Lexer/Parser/Expand/Arith/Exec）：
#              不依赖系统 bash，但只覆盖 bash 的一部分
#
#   ⚠ `native` 是**用 Raku 实现的 shell**，不是 Raku 求值器；
#     裸输入仍然在 REPL 进程里走 Raku `EVAL`，与 `%shell` 无关。
#
# 切换：`%shell native` / `%shell bash`（见 Loop 的 magic 命令）。
#
# ── 协议 ────────────────────────────────────────────────────────────
#
# **REPL → 引擎**（**临时文件** `--in`，NUL 分隔）：
#
#     <命令文本> \0 [<heredoc 分隔符> \0 <正文> \0]*
#
#   ⚠⚠ **为什么走文件而不是 stdin**：引擎的 stdin 必须**原样继承给命令**
#     （`cat`、`grep` 之类要读终端输入的 —— `run('bash', …)` 继承的就是它）。
#     如果协议占用 stdin，命令就会读到协议内容 ⇒ 完全错乱。
#     → 协议走文件；argv 里只放**路径**（不是内容 ⇒ 不泄漏到 `ps`，
#       也没有 argv 长度上限）。
#
#   ⚠ 引擎是**一次性进程**（每次命令起一个）—— 不做常驻守护进程：
#   常驻要处理「引擎挂了怎么办」「REPL 重启怎么接上」这些事，
#   而会话状态其实**很小**（就是环境变量 + 上次退出码），
#   用「环境回传」带回来更简单（见下面）。
#
# **引擎 → REPL**：
#
#   stdout / stderr —— 命令自己的输出
#   退出码          —— 命令的退出码
#   `--env-out` 指向的文件 —— **跑完之后的完整环境**（NUL 分隔的 KEY=VALUE）
#     REPL 拿它跟自己的环境**求差** ⇒ 会话变量能跨格存活
#
#   为什么回传**整个环境**而不是「差量」：
#   后端是 bash 的话，它没法知道「用户 export 了哪些」——
#   唯一能拿到的就是 bash 进程结束时的完整环境。
#   求差这步放在 REPL 侧做（REPL 知道哪些是**会话变量**）。

# ⚠ `our` 变量默认**不导出** —— 要给别的模块用必须写 `is export`
#   （否则调用方报 "Variable '$SHELL-BACKEND' is not declared"）。
our Str $SHELL-BACKEND is export = default-shell-backend();  # Phase 0: auto-detect platform
our @SHELL-BACKENDS is export = ('bash', 'cmd', 'native');  # Phase 0: +cmd for Windows

# ── Phase 0: cross-platform shell runner ──
sub run-cmd(Str $cmd, Str :$backend --> Proc) {
    my @b = shell-binary($backend // $SHELL-BACKEND);
    return run(@b[0], @b[1], $cmd);
}


# 协议分隔符（NUL）
our Str $SEP is export = "\0";

# ── daemon 路径（支持多会话：从环境变量 RAKUISH_SESSION 取后缀）──
sub session-suffix(--> Str) {
    state $s = (%*ENV<RAKUISH_SESSION> // q{}).subst(/\W/, '-', :g);
    $s;
}
sub DAEMON-PID(--> IO::Path) { IO::Path.new((default-tmpdir() ~ "/rakuish{session-suffix()}.pid")) }
sub DAEMON-REQ(--> IO::Path) { IO::Path.new((default-tmpdir() ~ "/rakuish{session-suffix()}.req")) }
sub DAEMON-RESP(--> IO::Path) { IO::Path.new((default-tmpdir() ~ "/rakuish{session-suffix()}.resp")) }
constant $POLL-INTERVAL = 0.005;   # 秒
constant $POLL-TRIES    = 200;      # 5ms × 200 = 1s 超时

# ── 环境「噪声」黑名单 ──────────────────────────────────────────────
#
# bash 每跑一次都会自己动这几个变量 —— 它们**不是**用户 export 的，
# 回传 diff 时必须忽略，否则 SHLVL 会一行一行往上爬。
# `TERM` 也在这里：`bin/rakuish-sh` 会把 dumb/空 TERM 提升为 xterm，
# 那是**子进程的终端方言**，不该反写回 REPL 的 `%*ENV`。
our @ENV-NOISE = ('SHLVL', '_', 'PWD', 'OLDPWD', 'TERM');

# ── 引擎可执行文件的位置 ────────────────────────────────────────────
#
# 三种布局都要能找到 `rakuish-sh`：
#
#   ① **源码树**：`<repo>/lib/Rakuish/Shell/Engine.rakumod` → `<repo>/bin/rakuish-sh`
#   ② **zef / raku-pm 安装**：模块源码放在 `<repo>/sources/<HASH>`（不是 lib 下面！）
#      ⇒ `$?FILE` 的父目录推算会落到 `<HOME>/bin`（不存在）。
#      正确做法是从 `$*REPO.repo-chain` 的 Installation prefix 拼 `<prefix>/bin`。
#   ③ **通过 launcher 运行**：`rakuish` 与 `rakuish-sh` 通常装在同一个 bin 目录。
#
# 另外支持 `RAKUISH_SH` 环境变量显式覆盖（自定义引擎路径 / 测试）。
#
# ⚠ 这个函数在 **2026-11-02** 修过一次真 bug：安装后 `engine-path()` 返回
#   `~/bin/rakuish-sh`，导致所有 `!cmd` 都 exit 127。根因就是 ②。
#   `t/42` 现在锁住了「安装布局」这条路径。

sub repo-prefixes(--> List) {
    my @prefixes;
    for $*REPO.repo-chain -> $r {
        my $p = try { $r.prefix.Str } // q{};
        next if $p eq q{} or not $p.IO.e;
        @prefixes.push: $p.IO.absolute.Str;
    }
    @prefixes.List
}

our sub engine-path(Str :$module-file = $?FILE.Str,
                    Str :$program = $*PROGRAM.Str,
                    Str :$path = (%*ENV<PATH> // q{}),
                    Str :$override = (%*ENV<RAKUISH_SH> // q{}),
                    :@repos = repo-prefixes() --> Str) is export {
    return $override if $override ne q{};

    my $module = abs-io($module-file);
    # ⚠ 比对前必须把两侧统一成**正斜杠**再比。
    #   `abs-io(...)` 返回的是 IO::Path，在 Windows 上 `.Str` 给的是**反斜杠**
    #   （`C:\…\sources\…`），而这里拼 prefix 用的是 `'/'` ⇒
    #   `starts-with($prefix ~ '/sources/')` 在 Windows 上**永远为假**，
    #   安装布局（zef 装的 <prefix>/sources/<hash>）整条分支被静默跳过，
    #   最后退到 PATH 兜底，返回一个不存在的 <prefix>/bin/rakuish-sh。
    #   实测 t/42「安装布局」那条就是这么红的。
    my Str $mod-norm = $module.Str.subst('\\', '/', :g);

    # ① 安装布局：模块在 <prefix>/sources/<HASH> 或 <prefix>/lib/...
    for @repos -> $prefix0 {
        my $prefix = $prefix0.IO.absolute.Str;
        my Str $pre-norm = $prefix.subst('\\', '/', :g).subst(/\/+$/, q{});
        next unless $mod-norm.starts-with($pre-norm ~ '/sources/')
                 or $mod-norm.starts-with($pre-norm ~ '/lib/');
        my $cand = $prefix.IO.add('bin').add('rakuish-sh');
        return $cand.Str if $cand.e;
    }

    # ② 源码树：<repo>/lib/Rakuish/Shell/Engine.rakumod → <repo>/bin/rakuish-sh
    # ⚠ 必须用 `.parent` 链（IO::Path 全程不转 Str）：`dirname.IO.parent` 那套
    #   在 Windows 上会丢盘符（`C:\…` → `\…`），引擎进程直接起不来。
    my $from-module = $module.parent.parent.parent.parent
        .add('bin').add('rakuish-sh');
    return $from-module.Str if $from-module.e;

    # ③ launcher 旁边（`rakuish` ↔ `rakuish-sh`）
    my $from-program = $program.IO.absolute.IO.parent.add('rakuish-sh');
    return $from-program.Str if $from-program.e;

    # ④ PATH（zef / rakubrew 的 site/bin）
    for $path.split(path-sep()) -> $dir {
        next if $dir eq q{};
        my $cand = $dir.IO.add('rakuish-sh');
        return $cand.Str if $cand.e;
    }

    # ⑤ 都找不到 ⇒ 返回源码树推算路径（调用方会得到 127，消息里能看出找过哪里）
    $from-module.Str
}

# ── 协议编解码 ──────────────────────────────────────────────────────

# ── 会话变量的**下行**编码（REPL → 引擎，P2）───────────────────────
#
# 协议：NUL 分隔的记录，`K=V` 表示设置，`-K` 表示删除。
#
# 为什么要下行：内建归宿主之后，`export FOO=1` 只改了 REPL 进程的
# `%*ENV`；引擎是**每次新起**的子进程，虽然会继承父进程环境，
# 但两个坑绕不过去：
#   ① 引擎是**异步**运行的 —— 父进程 launch 之后的 export 它看不到；
#      而 `%shell native` 引擎的会话表是**进程内**状态，更是全靠显式下传；
#   ② `unset` 之后引擎会从继承环境里**又读到旧值**（删不掉）。
# 所以每一行 shell 命令都带上"会话变量全量 + 已删除名单"，引擎先应用再跑。

# ── 引擎解释器选择（阶段 1 加速：rakupp 冷启动 ~40ms vs moar ~420ms）─
#
# 优先 rakupp（启动快 10 倍），没有就回退 moar raku。
# 用户可用 RAKUISH_RUNTIME 强制指定：rakupp | moar | auto（默认）。
#
# 为什么不依赖 shebang：moarvm 的 shebang 启动要先加载 Rakudo 运行时
# （~100-300ms），rakupp 是预编译二进制（~40ms）。每次 !cmd 都是新进程，
# 所以这个开销**每条命令都付一遍** —— 改解释器能 10x 加速。
#
# ⚠ **2026-11-05 修复安装后引擎启动失败**：zef 安装时把 `bin/rakuish` 和
#   `bin/rakuish-sh`（Raku 脚本）转换成 sh wrapper（shebang `#!/usr/bin/env sh`，
#   内部 `exec rakudo xxx.raku`）。如果还无脑用 `raku $exe` 执行，Raku 会把
#   sh wrapper 当 Raku 代码解析 → 语法错误 → 所有 !cmd / daemon 全灭。
#   修法：传 `:$script` 时检查首行 shebang，非 raku 系的脚本直接返回空串，
#   让操作系统按 shebang 执行（sh wrapper 会自己 exec rakudo）。
sub engine-interpreter(Str :$script = q{} --> Str) {
    # 脚本是 sh wrapper（zef 安装布局）⇒ 走 shebang，不套 raku 解释器
    if $script.chars > 0 && $script.IO.e {
        my $first = try { $script.IO.lines[0] } // q{};
        if $first ~~ /^ '#!/' / && $first !~~ /raku/ {
            return q{};
        }
    }
    state $cached;
    return $cached if $cached.defined;

    # Windows：没有 rakupp / rakubrew 布局 ⇒ 直接用当前解释器（$*EXECUTABLE）。
    # 不做这一步的话，下面的候选链全是 Linux 路径，必然全空 ⇒
    # start-daemon-if-needed 报 "no interpreter available"、run-engine 起不来引擎进程。
    my $win-interp = default-interpreter();
    if $win-interp.chars {
        $cached = $win-interp;
        return $cached;
    }

    my $forced = (%*ENV<RAKUISH_RUNTIME> // 'auto').lc;
    my @candidates;

    given $forced {
        when 'rakupp' { @candidates = ('/home/zby/.rakupp/bin/rakupp') }
        when 'moar'   { @candidates = ('/home/zby/.rakubrew/versions/moar-2026.09/install/bin/raku') }
        default {
            @candidates = (
                '/home/zby/.rakupp/bin/rakupp',
                '/home/zby/.rakubrew/versions/moar-2026.09/install/bin/raku',
            );
        }
    }

    for @candidates -> $path {
        next unless $path.IO.e;
        try {
            my $p = run($path, '-e', 'say 1', :out);
            if $p.exitcode == 0 {
                $cached = $path;
                return $path;
            }
        }
    }

    # 都找不到：返回空串，run-engine 退回 shebang 模式
    $cached = q{};
    return q{};
}

# ── daemon 脚本路径查找（与 engine-path() 同源）─────────────────────
#
# 搜索链：安装布局（<prefix>/bin/rakuish-daemon）→ 源码树（tools/）
#       → launcher 旁边（bin/）→ 兜底返回源码树推断路径。
# 调用方用 .e 判断是否存在。# ── daemon 存活检查（PID 文件 + kill -0 测进程）──────────────────────
our sub daemon-running(--> Bool) is export {
    return False unless daemon-supported();
    return False unless DAEMON-PID.e;
    my $pid = try { DAEMON-PID.slurp.Int } // 0;
    return False unless $pid > 0;
    # kill -0 不发信号，只测进程是否存在 + 我们能不能发信号
    my $p = run-cmd("kill -0 $pid 2>/dev/null");
    return defined($p) && $p.exitcode == 0;
}

# ── 启动 daemon（如果还没在跑）───────────────────────────────────────
# 找不到脚本 / 找不到解释器 / 启动失败 → 返回 False（不抛异常）。
# 调用方（REPL）可以忽略这个返回值 —— 引擎会自动回退单次进程。
# ── 定位 rakuish 可执行文件（repo-chain + launcher 推断）─────────
# 和 engine-path() 同搜索链，但返回 <prefix>/bin/rakuish。
our sub rakuish-bin(--> Str) is export {
    my $module = abs-io($?FILE.Str);

    # ① 源码树优先（开发态最常用 —— 源码比 zef install 新）
    my $from-module = $module.parent.parent.parent.parent
        .add('bin').add('rakuish');
    return $from-module.Str if $from-module.e;

    # ② 当前 $*PROGRAM 自己（最可靠：我们就是从 rakuish 里调的）
    # ⚠ zef 安装后 $*PROGRAM 是 `rakuish.raku`（Raku wrapper，内容是
    #   `sub MAIN(*@, *%) { run-script("rakuish") }`），它的 MAIN 不转发
    #   `--daemon` 等参数 ⇒ 用它起 daemon 会进 REPL 分支而非 daemon 分支。
    #   必须用同目录下去掉 `.raku` 后缀的 sh wrapper（`rakuish`）——
    #   它 `exec rakudo rakuish.raku "$@"`，参数原样透传。
    my $from-program = $*PROGRAM.IO.absolute.Str;
    if $from-program.IO.e {
        if $from-program.ends-with('.raku') {
            my $wrapper = $from-program.substr(0, *-5);  # 去掉 .raku
            return $wrapper if $wrapper.IO.e;
        }
        return $from-program.Str;
    }

    # ③ 安装布局：<prefix>/bin/rakuish（zef install 后的版本）
    for repo-prefixes() -> $prefix0 {
        my $cand = $prefix0.IO.absolute.IO.add('bin').add('rakuish');
        return $cand.Str if $cand.e;
    }

    # ④ PATH 里找 rakuish
    for (%*ENV<PATH> // q{}).split(path-sep()) -> $dir {
        my $cand = $dir.IO.add('rakuish');
        return $cand.Str if $cand.e;
    }

    # 兜底：源码树推断
    $from-module.Str
}

our sub start-daemon-if-needed(Bool :$silent = False --> Bool) is export {
    # Windows：daemon 不可用 ⇒ **静默**返回 False（不打印 "daemon failed to
    # start"，那是噪音）。调用方会自动回退单次引擎进程，功能等价。
    return False unless daemon-supported();
    return True if daemon-running();

    # 清理僵尸（防止上一轮 daemon 被 kill 后文件残留）
    try { DAEMON-PID.unlink };
    try { DAEMON-REQ.unlink };
    try { DAEMON-RESP.unlink };

    my $interp = engine-interpreter();
    unless $interp.chars > 0 {
        say "rakuish: no interpreter available", :to($*ERR) unless $silent;
        return False;
    }

    my $rakuish = rakuish-bin();
    unless $rakuish.IO.e {
        say "rakuish: binary not found at $rakuish", :to($*ERR) unless $silent;
        return False;
    }

    # 检查 rakuish 脚本的 shebang：sh wrapper（zef 安装后）走 shebang 直接执行，
    # Raku 脚本（源码树）才套 raku 解释器。
    $interp = engine-interpreter(:script($rakuish));

    # 通过 bash 后台化（moar 的 run() 不支持 :bg）
    # sh wrapper 直接执行 $rakuish；Raku 脚本用 $interp $rakuish
    my $cmd = $interp.chars > 0
        ?? "nohup $interp $rakuish --daemon >/dev/null 2>&1 &"
        !! "nohup $rakuish --daemon >/dev/null 2>&1 &";
    try {
        run-cmd($cmd);
    }
    # 轮询等 daemon 写 PID 文件（最多 3 秒）：daemon 要先加载 Engine 模块，
    # 固定 sleep 0.5 在慢机器上不够 ⇒ 误判「启动失败」。
    my $waited = 0;
    while $waited < 3.0 {
        last if daemon-running();
        sleep 0.1;
        $waited += 0.1;
    }

    if daemon-running() {
        say "rakuish: shell daemon started", :to($*ERR) unless $silent;
        return True;
    }
    say "rakuish: daemon failed to start", :to($*ERR) unless $silent;
    return False;
}

# ── 停 daemon（REPL 退出时清理）──────────────────────────────────────
our sub stop-daemon(--> Nil) is export {
    # Windows：从没起过 daemon（见 daemon-supported），只需保证不留僵尸文件。
    unless daemon-supported() {
        try { DAEMON-PID.unlink };
        try { DAEMON-REQ.unlink };
        try { DAEMON-RESP.unlink };
        return Nil;
    }
    # 杀 daemon。PID 文件可能是僵尸（daemon 自己崩了），
    # bash 命令里加 `|| true` 让 kill 失败不抛。
    try {
        if DAEMON-PID.e {
            my $pid = DAEMON-PID.slurp.Int;
            if $pid > 0 {
                run-cmd("kill $pid 2>/dev/null || true");
                sleep 0.15;
                run-cmd("kill -9 $pid 2>/dev/null || true");
            }
        }
    }
    # 清文件（即使 daemon 已经死了也要清）
    try { DAEMON-PID.unlink };
    try { DAEMON-REQ.unlink };
    try { DAEMON-RESP.unlink };
}

# ── daemon 连接：存活就走 IPC（~10ms），不在就返回 Nil 让调用方回退 ──
#
# 放在 engine-interpreter 之后、协议编解码之前，是因为它**完全绕开**
# 后面的临时文件 + run() 逻辑 —— 直接写 req → 轮询 resp → 构造 SlowResult。
# 失败（daemon 不在 / JSON 坏 / resp 超时）→ 返回 Nil，
# run-engine 继续走单次进程（Phase 1 rakupp 引擎，~67ms）。
our sub try-daemon-run-engine(Str $line, Hash $bodies = Hash.new,
                              Bool :$capture = False,
                              Str :$backend = q{},
                              Str :$stdin --> SlowResult) is export {
    # daemon 活着吗？
    return Nil unless DAEMON-PID.e;
    my $pid = try { DAEMON-PID.slurp.Int } // 0;
    return Nil unless $pid > 0;

    my $backend-name = $backend ne q{} ?? $backend !! $SHELL-BACKEND;

    # 清理上轮残留的 resp（如果 daemon 上轮中途被 kill）
    try { unlink DAEMON-RESP };

    # 写请求（JSON）
    my %req-hash = (
        cmd         => $line,
        backend     => $backend-name,
        capture     => $capture ?? 1 !! 0,
        last-status => last-status(),
        envin       => to-json(env-snapshot()),
        bodies      => $bodies,
    );
    try { DAEMON-REQ.spurt(to-json(%req-hash)) };
    return Nil if $!.defined;

    # 轮询响应
    my $resp-json;
    for 1..$POLL-TRIES {
        if DAEMON-RESP.e {
            $resp-json = (try { DAEMON-RESP.slurp });
            try { unlink DAEMON-RESP };
            last;
        }
        sleep $POLL-INTERVAL;
    }

    return Nil unless $resp-json.defined && $resp-json.chars > 0;

    # 解析响应
    my %resp;
    try { %resp = from-json($resp-json) };
    return Nil if $!.defined;

    my $code   = (%resp<code> // 0).Int;
    my $stdout = (%resp<stdout> // q{}).Str;
    my $stderr = (%resp<stderr> // q{}).Str;

    # 应用环境增量（与 apply-env-delta 对齐的三步同步）
    # daemon 返回的 env 是它 %*ENV 的快照 —— 视为真相做全量收敛。
    if %resp<env>.defined {
        my %env = %resp<env>.hash;

        # ① 设置 / 改值 —— 值没变就跳过（省掉不必要的 set-var 调用 + %*ENV 写）
        for %env.keys -> $k {
            next if $k ∈ @ENV-NOISE;
            my $v = %env{$k};
            if $v.defined {
                my $old-val = %*ENV{$k};
                next if $old-val.defined and $old-val.Str eq $v.Str;
                set-var($k, $v.Str);
            }
        }

        # ② 删除：REPL 会话表里有、daemon 的 env 里没了（daemon 端被 unset）
        for var-names() -> $k {
            next if $k ∈ @ENV-NOISE;
            next if %env.EXISTS-KEY($k);
            unset-var($k);
        }

        # ③ 宿主已经删掉的变量不许被 daemon 的继承环境"复活"
        # （daemon 的 env 里有，但 REPL 的 %REMOVED 说它不该存在）
        for %REMOVED.keys -> $k {
            next if $k ∈ @ENV-NOISE;
            next if %env.EXISTS-KEY($k);
            try { %*ENV{$k}:delete };
        }
    }

    set-last-status($code);

    return SlowResult.new(
        :code($code),
        :found(True),
        :passed(True),
        :out($stdout ~ $stderr),
        :stdout($stdout),
        :stderr($stderr),
    );
}

# daemon 用的会话环境快照（JSON 可序列化，不传 SESSION 对象）
sub env-snapshot(--> Hash) {
    my %snap;
    for %*ENV.keys -> $k {
        next if $k ∈ @ENV-NOISE;
        my $v = %*ENV{$k};
        next unless $v.defined;
        %snap{$k} = $v.Str;
    }
    for %REMOVED.keys -> $k {
        next if $k ∈ @ENV-NOISE;
        %snap{$k} = Nil;
    }
    %snap
}

our sub env-in-text(--> Str) is export {
    my @rec;
    for %VARS.keys.sort -> $k {
        next if $k (elem) @ENV-NOISE;
        @rec.push($k ~ '=' ~ (%VARS{$k} // q{}));
    }
    for %REMOVED.keys.sort -> $k {
        next if $k (elem) @ENV-NOISE;
        @rec.push('-' ~ $k);
    }
    @rec.elems ?? @rec.join($SEP) ~ $SEP !! q{};
}

our sub encode-input(Str $cmd, Hash $bodies --> Str) is export {
    my $s = $cmd ~ $SEP;
    for $bodies.keys.sort -> $k {
        my $v = $bodies{$k};
        $v = q{} unless $v.defined;
        $s ~= $k ~ $SEP ~ $v ~ $SEP;
    }
    $s
}

# 解出「命令文本」与「heredoc 正文表」。
#
# ⚠ 返回 **Hash**（不是 `(Str, Hash)`）—— Raku 的返回类型标注
#   **不支持**多值 tuple（写 `--> (Str, Hash)` 会报
#   "Malformed return value"）。
our sub decode-input(Str $text --> Hash) is export {
    my @parts = $text.split($SEP);
    my $cmd = @parts.elems ?? @parts[0] !! q{};
    my %bodies;
    my $i = 1;
    while $i + 1 < @parts.elems {
        %bodies{@parts[$i]} = @parts[$i + 1];
        $i += 2;
    }
    # ⚠ 奇数个字段 ⇒ 最后一个分隔符后面是**空正文**（`cat <<EOF` 空 heredoc）
    if $i < @parts.elems {
        %bodies{@parts[$i]} = q{};
    }
    { cmd => $cmd, bodies => %bodies }
}

# ── 临时文件（输入 / 环境回传各一个）────────────────────────────────
our $SEQ = 0;

our sub temp-path(Str $tag --> Str) is export {
    (default-tmpdir() ~ "/rakuish-") ~ $tag ~ '-' ~ $*PID ~ '-' ~ ($SEQ++)
}

# ── 跑一条 shell 命令（走引擎）─────────────────────────────────────
#
# `$capture` = True ⇒ 捕获 stdout / stderr；False ⇒ 直接透传到终端
# （保留流式输出与 ANSI 颜色 —— 与 `Slow::run-shell` 的直通路径同理）。
our sub run-engine(Str $line, Hash $bodies = Hash.new,
                   Bool :$capture = False,
                   Str :$backend = q{},
                   Str :$stdin --> SlowResult) is export {
    # `$stdin` = 喂给命令的标准输入正文（P3：`run 'cat' :in('data')`）。
    # 引擎本来**原样继承**自己的 stdin 给命令，所以只要把这段文本挂成
    # 引擎进程自己的 stdin 即可 —— 不占协议文件，也不改命令文本。
    # 不给 `$stdin` 时完全维持旧行为（继承终端，`cat` / `grep` 照常读键盘）。
    # `$backend` = 逐行指定的 shell 后端（`!@bash …` / `!@native …`）；
    # 空 = 用当前后端（`%shell` 设的那个）
    my $backend-name = $backend ne q{} ?? $backend !! $SHELL-BACKEND;
    my $exe = engine-path();
    unless $exe.IO.e {
        return SlowResult.new(:code(127), :found(False));
    }

    my $envpath = temp-path('envout');
    my $inpath  = temp-path('in');
    my $envinpath = temp-path('envin');

    try { $envinpath.IO.spurt: env-in-text() };

    # 构造 argv：优先显式指定解释器（避免 shebang 延迟）。
    # 但安装后 $exe 是 sh wrapper（#!/usr/bin/env sh）⇒ 直接走 shebang。
    my $interp = engine-interpreter(:script($exe));
    my @base = ($exe,
                '--backend', $backend-name,
                '--last-status', last-status().Str,
                '--env-out', $envpath,
                '--env-in', $envinpath,
                '--in', $inpath);
    my @argv = $interp.chars > 0
        ?? ($interp, |@base)
        !! @base;
    @argv.push: '--stream' unless $capture;

    try { $inpath.IO.spurt: encode-input($line, $bodies) };
    unless $inpath.IO.e {
        return SlowResult.new(:code(127), :found(False));
    }

    # stdin 正文（给了才挂）：临时文件当 stdin 比用管道省事，且不会
    # 与 Raku 的 Proc 句柄生命周期打架。
    my $stdin-fh;
    my $stdin-path;
    if $stdin.defined {
        $stdin-path = temp-path('stdin');
        try { $stdin-path.IO.spurt: $stdin };
        $stdin-fh = try { $stdin-path.IO.open(:r) };
    }

    my $r;
    if $capture {
        my $p = $stdin-fh.defined ?? &CORE::run(@argv, :out, :err, :in($stdin-fh))
                                  !! &CORE::run(@argv, :out, :err);
        # ⚠ slurp 顺序：**先 err 后 out** —— 反过来时 out 管道写满，
        #   子进程会阻塞等着。
        my $err = $p.err.slurp(:close);
        my $out = $p.out.slurp(:close);
        my $exit = norm-exitcode($p.exitcode);
        $r = SlowResult.new(
            :code($exit),
            :found($exit != 127),
            :passed(True),
            :out($out ~ $err),
            :stdout($out),
            :stderr($err),
        );
    }
    else {
        # 直通路径：**不接返回值** —— 继承 fd1，保留流式与 ANSI。
        my $p = $stdin-fh.defined ?? &CORE::run(@argv, :in($stdin-fh)) !! &CORE::run(@argv);
        my $exit = norm-exitcode($p.exitcode);
        $r = SlowResult.new(:code($exit), :found($exit != 127));
    }

    # 会话变量同步：引擎跑完后的环境 → 我们的会话表
    apply-env-delta($envpath);

    # 会话退出码：这一行的退出码 = **最后一条命令**的退出码（bash 语义）
    # → 下一行的 `$?` 就是它（引擎启动时用 `--last-status` 拿到 ✓）
    set-last-status($r.code);

    try { $stdin-fh.close if $stdin-fh.defined };
    try { unlink $stdin-path } if $stdin-path.defined;
    try { unlink $inpath };
    try { unlink $envpath };
    try { unlink $envinpath };
    $r
}

# ── 环境同步（引擎 → REPL 的会话表）────────────────────────────────
#
# 引擎把**跑完之后的完整环境**写在 `$path` 里（NUL 分隔的 KEY=VALUE）。
# 这里跟我们的环境求差：
#
#   · 环境里有、值不同 ⇒ **设置**（`set-var`：会话表 + `%*ENV` 镜像）
#   · 会话表里有、环境里没有 ⇒ **删除**（`unset Fatal` ⇒ `unset-var`）
#
# ⚠ 例外：`SHLVL` / `_` / `PWD` / `OLDPWD` 是 bash 自己动的
#   （`SHLVL` 每跑一次 +1 ⇒ 不排除的话会一行行往上爬）。
our sub apply-env-delta(Str $path --> Nil) is export {
    return unless $path.IO.e;
    my $text = q{};
    try { $text = $path.IO.slurp };
    return if $text eq q{};

    my %new;
    for $text.split($SEP) -> $pair {
        next if $pair eq q{};
        my $p = $pair.index('=') // -1;
        next if $p < 1;
        %new{$pair.substr(0, $p)} = $pair.substr($p + 1);
    }
    return unless %new.elems;

    # 设置 / 改值
    for %new.keys -> $k {
        next if $k (elem) @ENV-NOISE;
        my $old = %*ENV{$k};
        next if $old.defined and $old eq %new{$k};
        set-var($k, %new{$k});
    }

    # 删除：会话表里有、引擎的环境里没了（引擎侧 `unset FOO`）
    for var-names() -> $k {
        next if $k (elem) @ENV-NOISE;
        next if %new.EXISTS-KEY($k);
        unset-var($k);
    }

    # 宿主已经删掉的变量不许被引擎的继承环境"复活"：
    # 引擎环境里若还有同名项，只可能是它**启动时继承**的旧值（不是用户新设的），压掉。
    for %REMOVED.keys -> $k {
        next if $k (elem) @ENV-NOISE;
        try { %*ENV{$k}:delete };
    }
}


# ══════════════════════════════════════════════════════════════
#  daemon 模式入口（由 bin/rakuish --daemon 启动）
#
#  独立进程，常驻等 REPL 的 JSON 请求。省掉每次 !cmd 新起 rakupp
#  的冷启动费。bash 后端用 trap+envfile 做 env 双向同步。
#  空闲 ~300s 自动退出。
# ══════════════════════════════════════════════════════════════
# ── bash 后端脚本构造（内联 —— rakupp 不能 require 文件级 subs）──────

sub build-bash-script(Str $cmd, Hash $bodies, Int $last --> Str) {
    my $pre = "(exit $last); ";
    my $script = $cmd ~ "\n";
    for heredoc-specs($cmd) -> $spec {
        my $body = $bodies{$spec.delim};
        $body = q{} unless $body.defined;
        $script ~= $body ~ $spec.delim ~ "\n";
    }
    $pre ~ $script
}

sub run-bash-daemon(Str $cmd, Hash $bodies, Int $last, Bool $capture, Str $envfile --> Hash) {
    my $path = (default-tmpdir() ~ "/rakuish-daemon-script-") ~ $*PID ~ '-' ~ time.gist;
    my $script = build-bash-script($cmd, $bodies, $last);
    # trap 在 bash 退出时把完整环境吐出来 —— daemon 从这里拿 export 效果
    my $full = "trap 'env -0 > " ~ $envfile ~ "' EXIT; " ~ $script;
    try { $path.IO.spurt($full) };

    my ($stdout, $stderr, $code) = (q{}, q{}, 0);
    if $capture {
        my @b = shell-binary('bash'); my $p = run(@b[0], $path, :out, :err);
        $stderr = $p.err.slurp(:close);
        $stdout = $p.out.slurp(:close);
        $code = $p.exitcode.Int;
    }
    else {
        my @b = shell-binary('bash'); my $p = run(@b[0], $path);
        $code = $p.exitcode.Int;
    }
    try { unlink $path };
    return { code => $code, stdout => $stdout, stderr => $stderr, envfile => $envfile };
}

# 从 env -0 输出读 KEY=VALUE
sub read-env-out(Str $path --> Hash) {
    my %env;
    return %env unless $path.IO.e;
    my $raw = try { $path.IO.slurp } // q{};
    for $raw.split(" ") -> $rec {
        next if $rec eq q{};
        my $i = $rec.index('=') // -1;
        next if $i < 1;
        %env{$rec.substr(0, $i)} = $rec.substr($i + 1);
    }
    try { unlink $path };
    %env
}

# ── daemon 主循环 ─────────────────────────────────────────────────────

our sub run-daemon-loop() is export {
    # 清理旧的请求/响应（防止 daemon 读到上一轮残留）
    try { unlink DAEMON-REQ };
    try { unlink DAEMON-RESP };
    
    # 写 PID（Engine.rakumod 用这个判断 daemon 是否活着）
    DAEMON-PID.spurt($*PID.Str);
    say "rakuish daemon started pid=$*PID", :to($*ERR);
    
    my $idle-count = 0;
    my $max-idle = 60_000;   # ~300 秒没请求就退出（每 5ms 轮询一次）
    
    loop {
        if DAEMON-REQ.e {
            $idle-count = 0;
        }
        else {
            $idle-count++;
            if $idle-count > $max-idle {
                say "daemon idle timeout, exiting", :to($*ERR);
                last;
            }
            sleep 0.005;
            next;
        }
        
        # 读请求
        my $raw = try { DAEMON-REQ.slurp };
        unless $raw.defined && $raw.chars > 0 {
            sleep 0.01;
            next;
        }
        try { unlink DAEMON-REQ };
        
        my %req;
        try { %req = from-json($raw) };
        if $!.defined {
            DAEMON-RESP.spurt(to-json({ code => 1, stderr => "daemon: bad JSON request" }));
            next;
        }
        
        # 应用下行会话变量 + last-status
        if %req<envin>.defined {
            my $env-hash = (try { from-json(%req<envin>) }) // {};
            for $env-hash.keys -> $k {
                my $v = $env-hash{$k};
                if $v.defined { %*ENV{$k} = $v.Str } else { try { %*ENV{$k}:delete } }
            }
        }
        set-last-status(%req<last-status>.defined ?? %req<last-status>.Int !! 0);
        
        # 执行命令
        my $cmd     = %req<cmd> // q{};
        my $backend = %req<backend> // 'bash';
        my $capture = %req<capture>.defined ?? Bool(%req<capture>.Int) !! True;
        my %bodies  = %req<bodies>.defined ?? %req<bodies>.hash !! Hash.new;
        
        my ($stdout, $stderr, $code) = (q{}, q{}, 0);
        
        if $cmd.trim eq q{} {
            $code = 0;
        }
        elsif $backend eq 'native' {
            set-last-status(%req<last-status>.defined ?? %req<last-status>.Int !! 0);
            my $r = run-shell-line($cmd, %bodies, :capture($capture));
            $code = $r.code.Int;
            if $capture { $stdout = $r.stdout.Str; $stderr = $r.stderr.Str }
        }
        else {
            my $envfile = (default-tmpdir() ~ "/rakuish-daemon-env-") ~ $*PID ~ '-' ~ time.gist;
            my %r = run-bash-daemon($cmd, %bodies, last-status(), $capture, $envfile);
            $code = %r<code>;
            $stdout = %r<stdout>;
            $stderr = %r<stderr>;
            # 把 bash 进程的最终环境收敛回 daemon 的 %*ENV
            # envfile 是 bash 退出时的完整 env（trap 'env -0 > file' EXIT）。
            # bash 子进程继承了 daemon 的 %*ENV，所以 envfile = bash 视角的真相：
            #   · daemon 有、envfile 没有的 → bash 执行期间被 unset 了 → 删掉
            #   · envfile 里的值 → bash export/修改过的 → 覆盖
            #   · envfile 空（bash 崩了 / trap 没执行）→ 不碰 %*ENV
            my %bash-env = read-env-out($envfile);
            if %bash-env.elems > 0 {
                # 先删：daemon 有但 bash 子进程里没了
                for %*ENV.keys -> $k {
                    next if $k ∈ @ENV-NOISE;
                    try { %*ENV{$k}:delete } unless %bash-env.EXISTS-KEY($k);
                }
                # 再改：同步 bash 里的值
                for %bash-env.keys -> $k {
                    next if $k ∈ @ENV-NOISE;
                    %*ENV{$k} = %bash-env{$k};
                }
            }
        }
        
        # 收集环境增量
        my %env;
        for %*ENV.keys -> $k {
            next if $k ∈ @ENV-NOISE;
            %env{$k} = %*ENV{$k} // q{};
        }
        
        # 写响应（原子：先 .tmp 再 rename）
        my %resp = (code => $code, stdout => $stdout, stderr => $stderr, env => %env);
        my $tmp = DAEMON-RESP ~ '.tmp';
        try { $tmp.IO.spurt(to-json(%resp)) };
        try { rename($tmp, DAEMON-RESP) };
    }
    
    # 退出清理
    try { unlink DAEMON-PID };
    try { unlink DAEMON-REQ };
    try { unlink DAEMON-RESP };
    say "daemon pid=$*PID exited", :to($*ERR);
}


# ── Agent-friendly 批处理 JSON mode（bin/rakuish --json 入口）──────────
#
# stdin 每行一条命令，stdout 每行一条 JSON 结果。**并发执行**：所有命令
# 同时派发，结果按**完成顺序**输出（带 id 字段，agent 自行匹配）。
#
# 分流规则（agent 应显式标明意图，避免歧义）：
#   !cmd / export / unset / cd / pwd / alias / type  → shell 后端
#   其余                                             → Raku EVAL
#
# 输入格式：每行一条命令，或 JSON 对象 {"id":"...","cmd":"...","shell":true/false}
#   - id 可选，缺省自动生成 cmd-N
#   - shell 可选，缺省自动分流
#
# 输出格式：每行一个 JSON 对象，字段：
#   {id, ok, code, stdout, stderr, value, shell}
#   - id：对应请求的 id
#   - 结果按完成顺序输出，不一定是输入顺序
#
# ⚠ 并发语义：
#   · shell 命令各自独立（不共享 env/cwd/会话状态）
#   · Raku EVAL 各自快照累积源码，成功后更新（并发 EVAL 可能互不可见变量）
#   · 有依赖关系的命令请串行发送
#
# agent 端示例：
#   printf '%s\n' '!echo hello' '{"id":"calc","cmd":"1+1"}' | rakuish --json
our sub json-batch-loop(--> Int) is export {
    start-daemon-if-needed(:silent);

    say to-json({ rakuish => "ready", daemon => daemon-running() }, :!pretty);
    $*OUT.flush;

    my $accum-src = q{};   # 累积源码，跨 EVAL 重跑以保持 my 变量
    my $accum-lock = Lock.new;
    my atomicint $failed-count = 0;

    # 从 Rakuish::Eval 借来的简易 stdout 捕获类（内联避免循环依赖）
    my class CaptureOut {
        has @.cap = ();
        method print(*@a) { @!cap.push(@a.map(*.Str).join(q{})); True }
        method say(*@a)   { @!cap.push(@a.map(*.Str).join(q{}) ~ "\n"); True }
        method put(*@a)   { @!cap.push(@a.map(*.Str).join("\n") ~ "\n"); True }
        method flush()    { Nil }
        method nl-out()   { "\n" }
    }

    # ── 1. 读取并解析所有输入行 ──
    my @jobs;  # {id, cmd, is-shell, shell-cmd}
    my $id-counter = 0;
    for $*IN.lines -> $line {
        last unless defined $line;
        my $raw = $line.Str.trim;
        next if $raw eq q{};

        $id-counter++;
        my $id = "cmd-$id-counter";

        # 支持 agent JSON 输入格式：{"id":"...","cmd":"...","shell":true/false}
        my $cmd = $raw;
        my $explicit-shell;  # Bool? - agent 显式指定 or Nil 让自动分流
        if $raw.starts-with('{') and $raw.ends-with('}') {
            my %j = try { from-json($raw) };
            if %j<cmd>.defined or %j<raku>.defined or %j<shell_cmd>.defined {
                $cmd = (%j<cmd> // %j<shell_cmd> // %j<raku> // $raw).Str;
                $id = %j<id>.Str if %j<id>.defined;
                if %j<shell>.defined { $explicit-shell = Bool(%j<shell>.Int) }
                elsif %j<raku>.defined and %j<shell>.not { $explicit-shell = False }
                elsif %j<shell_cmd>.defined and %j<raku>.not { $explicit-shell = True }
            }
        }
        next if $cmd eq q{};

        # 分流：agent 显式 or 自动判定
        my ($shell-cmd, $is-shell);
        if $explicit-shell.defined {
            $is-shell = $explicit-shell;
            $shell-cmd = $cmd;
        }
        else {
            ($shell-cmd, $is-shell) = ($cmd, False);
            if $cmd.starts-with('!') {
                $shell-cmd = $cmd.substr(1).trim;
                $is-shell = True;
            }
            elsif $cmd.starts-with( any('export ', 'unset ', 'cd ', 'alias ', 'type ', 'pwd', 'history') ) {
                $is-shell = True;
            }
        }

        @jobs.push({ :$id, :$cmd, :$is-shell, :$shell-cmd });
    }

# ── 2. 并发派发所有任务 ──
    # shell 命令：完全并发（各自独立引擎进程）
    # Raku EVAL：按输入顺序串行（保留 my 变量累积语义），但与 shell 命令并发
    my $result-channel = Channel.new;
    my @tasks;
    my $eval-chain = Promise.kept;  # EVAL 串行链：每个 EVAL await 上一个

    for @jobs -> $job {
        if $job<is-shell> {
            @tasks.push: start {
                # shell 命令：独立引擎进程，不共享会话状态
                my $r = run-engine($job<shell-cmd>, Hash.new, :capture(True));
                $failed-count⚛++ if $r.code != 0;
                $result-channel.send({
                    id     => $job<id>,
                    ok     => ($r.code == 0).Bool,
                    code   => $r.code.Int,
                    stdout => $r.stdout.Str,
                    stderr => $r.stderr.Str,
                    shell  => True,
                });
            }
        }
        else {
            # Raku EVAL：挂到串行链上，保证按输入顺序执行
            my $prev-eval = $eval-chain;
            $eval-chain = start {
                await $prev-eval;  # 等上一个 EVAL 完成（累积源码可见）

                my $snapshot;
                $accum-lock.protect: { $snapshot = $accum-src };

                my ($ok, $val, $err, $captured, $hint) = (True, Nil, q{}, q{}, q{});
                try {
                    my $eval-src = ($snapshot.chars ?? $snapshot ~ ";\n" !! q{}) ~ $job<cmd>;
                    my $sink = CaptureOut.new;
                    my $*OUT = $sink;
                    $val = EVAL($eval-src);
                    $captured = $sink.cap.join;
                    $accum-lock.protect: { $accum-src = $eval-src };
                }
                if $! {
                    $err = $!.Str;
                    $ok = False;
                    my $first = $job<cmd>.words[0] // q{};
                    my @shell-bt = <export unset cd alias type pwd history source clear>;
                    if $first eq any(@shell-bt) {
                        $hint = qq/"$first" is a shell builtin -- prefix with !/;
                    }
                    elsif $job<cmd> ~~ / \| | \> / {
                        $hint = q[Looks like shell syntax -- prefix with !];
                    }
                    elsif $err ~~ /Undeclared\s+routine|Undefined\s+routine/ {
                        $hint = q[Name not declared. If shell cmd, prefix with !];
                    }
                }

                $failed-count⚛++ unless $ok;
                my %result = (
                    id     => $job<id>,
                    ok     => $ok,
                    code   => $ok ?? 0 !! 1,
                    stdout => $captured,
                    stderr => $err,
                    value  => ($val.defined ?? $val.Str !! q{}),
                    shell  => False,
                );
                %result<hint> = $hint if $hint.chars;
                $result-channel.send(%result);
            }
            @tasks.push: $eval-chain;
        }
    }

    # ── 3. 等所有任务完成，同时流式输出结果（按完成顺序） ──
    my $done-promise = Promise.allof(@tasks);
    $done-promise.then({ $result-channel.close });

    for $result-channel.list -> %result {
        say to-json(%result, :!pretty);
        $*OUT.flush;
    }

    await $done-promise;

    my $last-code = $failed-count > 0 ?? 1 !! 0;
    stop-daemon;
    say to-json({ rakuish => "done", exit => $last-code }, :!pretty);
    return $last-code;
}
