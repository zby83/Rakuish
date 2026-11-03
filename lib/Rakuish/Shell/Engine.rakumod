unit module Rakuish::Shell::Engine;

use Rakuish::Shell::Session;
use Rakuish::Slow;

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
our Str $SHELL-BACKEND is export = 'bash';              # 当前 shell 后端（%shell 改它）
our @SHELL-BACKENDS is export = ('bash', 'native');     # 可选的 shell 后端

# 协议分隔符（NUL）
our Str $SEP is export = "\0";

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

    my $module = $module-file.IO.absolute.Str;

    # ① 安装布局：模块在 <prefix>/sources/<HASH> 或 <prefix>/lib/...
    for @repos -> $prefix0 {
        my $prefix = $prefix0.IO.absolute.Str;
        next unless $module.starts-with($prefix ~ '/sources/')
                 or $module.starts-with($prefix ~ '/lib/');
        my $cand = $prefix.IO.add('bin').add('rakuish-sh');
        return $cand.Str if $cand.e;
    }

    # ② 源码树：<repo>/lib/Rakuish/Shell/Engine.rakumod → <repo>/bin/rakuish-sh
    my $from-module = $module.IO.dirname.IO.parent.IO.parent.IO.parent
        .add('bin').add('rakuish-sh');
    return $from-module.Str if $from-module.e;

    # ③ launcher 旁边（`rakuish` ↔ `rakuish-sh`）
    my $from-program = $program.IO.absolute.IO.parent.add('rakuish-sh');
    return $from-program.Str if $from-program.e;

    # ④ PATH（zef / rakubrew 的 site/bin）
    for $path.split(':') -> $dir {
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
    '/tmp/rakuish-' ~ $tag ~ '-' ~ $*PID ~ '-' ~ ($SEQ++)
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

    my @argv = ($exe,
                '--backend', $backend-name,
                '--last-status', last-status().Str,
                '--env-out', $envpath,
                '--env-in', $envinpath,
                '--in', $inpath);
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
        my $p = $stdin-fh.defined ?? run(@argv, :out, :err, :in($stdin-fh))
                                  !! run(@argv, :out, :err);
        # ⚠ slurp 顺序：**先 err 后 out** —— 反过来时 out 管道写满，
        #   子进程会阻塞等着。
        my $err = $p.err.slurp(:close);
        my $out = $p.out.slurp(:close);
        $r = SlowResult.new(
            :code($p.exitcode),
            :found($p.exitcode != 127),
            :passed(True),
            :out($out ~ $err),
            :stdout($out),
            :stderr($err),
        );
    }
    else {
        # 直通路径：**不接返回值** —— 继承 fd1，保留流式与 ANSI。
        my $p = $stdin-fh.defined ?? run(@argv, :in($stdin-fh)) !! run(@argv);
        $r = SlowResult.new(:code($p.exitcode), :found($p.exitcode != 127));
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
