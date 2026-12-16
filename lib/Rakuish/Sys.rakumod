unit class Rakuish::Sys;

# Rakuish::Sys —— API v3 的会话级系统上下文（ADR-0001 / Phase 1）。
#
# 与 v2 最根本的差别：cwd / env 是**对象属性**，不是进程全局状态。
#   · cd 不调用 chdir，不影响 $*CWD；
#   · set-env 不改 %*ENV，只改会话 Hash；
#   · 多个 Agent / REPL 会话各持一个 Sys，互不污染；
#   · resolve 做词法归一化 + root 沙箱校验，所有 FS 操作都过它。

use Rakuish::Result;
# 1.33.3 / Phase 3：Sys::FS (52KB) / Sys::Proc (54KB) / Sys::JobTable 改**懒构造**——
# 属性不再用类型标注（否则仍要编译期加载），首次访问 self.fs / self.proc /
# self.jobs-tty 时才 require + ::("类名").new。`-e '1+1'` 不碰文件/进程，
# 因而不再加载这两个大模块（以及 Sys::Proc 的 PosixSpawn）。
# 1.33.2 / Phase 2 Batch 2：Data::Table 只在 bg-jobs / jobs 返回表时用 →
# 方法内 require + ::("类名")；Sys 是核心（-e 也会加载它），拆掉后 `-e`
# 不再为 Data 子图买单。

# 面向用户的路径文本统一用 '/'（Windows 的 IO::Path.Str 是反斜杠）。
# 只用于报错与展示，不改变 resolve / 磁盘访问用的真实路径。
my sub dp($p --> Str) { $p.Str.subst(:g, '\\', '/') }

# 0.129.1：Windows 的环境变量名**大小写不敏感**（注册表里是 `Path`，cmd 里敲
# `PATH` 照样能用），但 Rakudo 的 `%*ENV` 是普通 Hash：`%*ENV<PATH>` 在本机
# 返回 Nil（同一台机器上 `PATHEXT` 又是大写）。后果很隐蔽——`which cmd` 找不到、
# `path-executables()` 扫出空表，而「测试在别的机器上是绿的」。
# 所有读 PATH/PATHEXT 的地方都必须走这里，别再直接 `%*ENV<...>`。
our sub env-var(Str $name --> Str) is export {
    my $v = %*ENV{$name};
    return $v.Str if $v.defined;
    return '' unless $*DISTRO.is-win;
    my Str $want = $name.lc;
    for %*ENV.keys -> $k {
        next unless $k.lc eq $want;
        my $x = %*ENV{$k};
        return $x.Str if $x.defined;
    }
    '';
}

has IO::Path $.cwd  = $*CWD.IO;
has IO::Path $.root;
# Windows 没有 POSIX 的单一 `/`；REPL/脚本默认允许所有盘符。
# Agent 显式 root 不打开，仍按给定目录做文件级约束。
has Bool $.all-drives = False;
# Windows 进程环境里没有 `HOME`（只有 `USERPROFILE`），但 Rakudo 会把 `$*HOME`
# 算出来，`cd ~` 也一直用它。会话 env 若照抄 `%*ENV`，`echo $HOME` 就会因为
# 「没有这个会话变量」退回 Raku，报 Variable '$HOME' is not declared ——
# 同一个 `~` 能展开、`$HOME` 却不能，shell 观感自相矛盾（t/45 在本机必红）。
# 只在 Windows 且进程确实没给 HOME 时补一条，显式 `:env(...)` 仍完全覆盖。
sub default-env(--> Hash) {
    my %e = %*ENV.Hash;
    if $*DISTRO.is-win && !(%e<HOME>:exists) {
        my $home = try { $*HOME.Str } // '';
        %e<HOME> = $home if $home.chars;
    }
    %e;
}

has %.env    = default-env();
has Int  $.max-bytes = 1024 * 1024;
has Int  $.max-entries = 100_000;
# root 在 TWEAK 后就固定不变；逐条 ls/stat 时每个路径都要一次 root 的
# canonicalize，纯属重复（审查 P2）。首次用到时算一次并缓存。
has IO::Path $!canonical-root;
# 懒构造：首次访问 self.fs / self.proc / self.jobs-tty 时才 require + new。
has $!fs;
has $!proc;
# 0.96.0 / ADR-0031：TTY 后台作业表。与下面的 %.jobs（捕获式 spawn 的
# Handle/Promise 表）**是两套东西**：这张管真终端的进程组作业（fg / bg /
# SIGCONT），那张管带输出的后台任务（wait 收 Result）。不要合并。
has $!jobs-tty;

# 0.96.0 / ADR-0031：引擎子进程里 DSL 的 bg-exec/fg/bg/bg-jobs 必须转给
# 持有真终端的父进程（同 tty-exec 的道理）。注入后 DSL 一律走它；未注入
# （单进程 -e / 脚本 / 直接调用）时回落到本地方法。签名 (Str $op, *@args)。
has &.job-dispatch is rw;
has Int  $.job-seq = 0;
has %.jobs;                 # job-id => { handle, exe, argv, started }
has %.job-of;               # Handle.WHICH => job-id

submethod TWEAK() {
    $!root = $!cwd unless $!root.defined;
    # root 本身也可能是符号链接；先 canonicalize，后续所有比较都以真实路径为准。
    my $real-root = try { $!root.resolve };
    $!root = $real-root if $real-root ~~ IO::Path;
}

# ── 懒构造的运行期组件（首次访问才加载模块）─────────────────────────
# 1.33.3 / Phase 3：原来的 TWEAK 里直接 `Rakuish::Sys::FS.new` / `Proc.new` /
# `JobTable.new` —— 每次 Session.new 都强制加载 52KB + 54KB 两个大模块，
# 即使 `-e '1+1'` 根本不碰文件/进程。改成访问器惰性初始化。
method fs {
    unless $!fs.defined {
        require Rakuish::Sys::FS;
        my $self = self;
        $!fs = ::("Rakuish::Sys::FS").new(
            :resolver(-> $p { $self.resolve($p) }),
            :max-bytes($!max-bytes),
            :max-entries($!max-entries),
        );
    }
    $!fs;
}

method proc {
    unless $!proc.defined {
        require Rakuish::Sys::Proc;
        $!proc = ::("Rakuish::Sys::Proc").new(:max-bytes($!max-bytes));
    }
    $!proc;
}

method jobs-tty {
    unless $!jobs-tty.defined {
        require Rakuish::Sys::JobTable;
        $!jobs-tty = ::("Rakuish::Sys::JobTable").new;
    }
    $!jobs-tty;
}

# ── 路径解析 / 沙箱 ───────────────────────────────────────────────────
# 词法归一化：统一分隔符、消解 . 与 ..，保留盘符 / UNC 前缀。
method !norm(Str $s --> Str) {
    my Str $x = $s.subst(:g, '\\', '/');
    my Str $prefix = '';
    my Str $rest   = $x;
    my Bool $is-abs = $x.starts-with('/');

    if $x.chars >= 2 && $x.substr(1, 1) eq ':'
       && so($x.substr(0, 1) ~~ /^<[A..Za..z]>$/) {
        $prefix  = $x.substr(0, 2);
        $rest    = $x.substr(2);
        $is-abs  = True;
    }
    elsif $x.starts-with('//') {
        my @p = $x.substr(2).split('/').grep(*.chars);
        if @p.elems >= 2 {
            $prefix = '//' ~ @p[0] ~ '/' ~ @p[1];
            $rest   = @p.elems > 2 ?? @p[2..*].join('/') !! '';
            $is-abs = True;
        }
    }

    my @stack;
    for $rest.split('/').grep(*.chars) -> $seg {
        next if $seg eq '.';
        if $seg eq '..' { @stack.pop if @stack; next }
        @stack.push($seg);
    }
    my Str $tail = @stack.join('/');

    return $prefix eq ''
        ?? ($is-abs ?? '/' ~ $tail !! ($tail.chars ?? $tail !! '.'))
        !! ($prefix ~ ($tail.chars ?? '/' ~ $tail !! '/'));
}

# 把路径的真实目标（至少是最近的已存在祖先）解析出来。
# - 已存在的路径：.resolve 会跟随所有 symlink；
# - 不存在的新文件：解析最近的已存在父目录，再把不存在的尾部拼回去；
# - dangling symlink：.resolve 失败 → 拒绝（不能借它写 root 外）。
# 注意：本方法只用于“校验”，不替换调用方要操作的词法路径；
# 这样 `rm symlink` 仍然删链接本身，而不是删目标。
method !canonical(IO::Path $p --> IO::Path) {
    my IO::Path $cur = $p;
    my @tail;
    my Int $guard = 0;
    while !($cur.e || $cur.l) {
        my $parent = $cur.parent;
        last if $parent.Str eq $cur.Str;
        @tail.unshift($cur.basename);
        $cur = $parent;
        X::Rakuish::Bound.new(:detail("路径层级过深: {dp($p)}")).throw
            if ++$guard > 256;
    }

    my $base = $cur;
    if $cur.l || $cur.e {
        my $resolved = try { $cur.resolve };
        X::Rakuish::Bound.new(
            :detail("无法解析符号链接/路径: {dp($cur)}")
        ).throw unless $resolved ~~ IO::Path;
        $base = $resolved;
    }

    for @tail -> $seg { $base = $base.add($seg) }
    $base;
}

# root 已 canonicalize 且不可变（TWEAK 里只赋值一次），缓存结果。
method !root-canonical(--> IO::Path) {
    $!canonical-root //= self!canonical($!root);
}

method !assert-in-root(IO::Path $p) {
    my IO::Path $real = self!canonical($p);
    my IO::Path $root-real = self!root-canonical();
    my Str $r = self!norm($root-real.Str);
    my Str $a = self!norm($real.Str);
    my Bool $win = so $*DISTRO.is-win;
    $r = $r.lc if $win;
    $a = $a.lc if $win;
    # 根路径 '/' 不能 chop 成空串；前缀也必须保持 '/' 而不是 '//'。
    my Str $base = ($r.ends-with('/') && $r.chars > 1) ?? $r.chop !! $r;
    my Str $prefix = $base eq '/' ?? '/' !! $base ~ '/';
    X::Rakuish::Bound.new(
        :detail("路径越出 root: {dp($p)} (root={dp($!root)})")).throw
        unless $a eq $base || $a.starts-with($prefix);
}

# Windows 上 IO::Path.resolve **不会跟随文件类型的符号链接**：symlink 指向
# 目录时 .e=False / .l=True / .resolve 原样返回词法路径，但 OS 的 open/slurp
# 会跟随。只靠 !canonical 会让 `escape-dir/secret.txt` 读到 root 外的内容。
# 因此逐段 readlink 校验：任何一级链接的真实目标必须在 root 内。
method !assert-links-in-root(IO::Path $p --> Nil) {
    my Bool $win = so $*DISTRO.is-win;
    my Str $base = self!norm(self!root-canonical().Str);
    my Str $root-word = self!norm($!root.Str);
    $base      = $base.lc      if $win;
    $root-word = $root-word.lc if $win;
    $base      = $base.chop      if $base.ends-with('/')      && $base.chars > 1;
    $root-word = $root-word.chop if $root-word.ends-with('/') && $root-word.chars > 1;
    my Str $prefix = $base eq '/' ?? '/' !! $base ~ '/';

    my IO::Path $cur = $p;
    my @chain;
    my Int $guard = 0;
    loop {
        my Str $cur-word = self!norm($cur.Str);
        $cur-word = $cur-word.lc if $win;
        $cur-word = $cur-word.chop if $cur-word.ends-with('/') && $cur-word.chars > 1;
        last if $cur-word eq $root-word;   # root 自身允许是链接
        @chain.unshift($cur);
        X::Rakuish::Bound.new(:detail("路径层级过深: {dp($p)}")).throw
            if ++$guard > 256;
        my $parent = $cur.parent;
        last if $parent.Str eq $cur.Str;
        $cur = $parent;
    }

    for @chain -> $seg {
        next unless $seg.l;
        my $target = try { $seg.readlink };
        X::Rakuish::Bound.new(
            :detail("无法解析符号链接: {dp($seg)}")
        ).throw unless $target ~~ IO::Path;
        my IO::Path $real = $target.is-absolute
            ?? $target
            !! $seg.parent.add($target.Str);
        my Str $t = self!norm(self!canonical($real).Str);
        $t = $t.lc if $*DISTRO.is-win;
        X::Rakuish::Bound.new(
            :detail("符号链接指向 root 外: {dp($seg)} -> {dp($real)}")
        ).throw unless $t eq $base || $t.starts-with($prefix);
    }
    Nil
}

method resolve($p --> IO::Path) {
    my Str $raw = $p.Str;
    # 1.31.5：`~` / `~/xxx` 展开（与 Shell 的 !expand-home 同口径，收敛到
    # resolve 一处，ls/cat/read/stat/glob 等所有走 resolve 的入口都受益）。
    if $raw eq '~' || $raw.starts-with('~/') {
        my Str $home = (try { $*HOME.Str }) // '';
        $raw = $home ~ $raw.substr(1) if $home.chars;
    }
    my IO::Path $io = IO::Path.new($raw);
    my Str $abs = $io.is-absolute ?? $io.Str !! $io.absolute($!cwd.Str).Str;
    my IO::Path $norm = IO::Path.new(self!norm($abs));

    # 校验真实路径（含每一级中间 symlink），而不是只做字符串前缀比较。
    # !assert-links-in-root 补上 Windows .resolve 不跟随文件符号链接的缺口。
    # all-drives 是“Windows 文件系统根”的 REPL 语义，直接跳过 root 约束；
    # Agent 不会打开它。
    unless $!all-drives {
        self!assert-links-in-root($norm);
        self!assert-in-root($norm);
    }
    $norm
}

# ── 会话状态 ──────────────────────────────────────────────────────────
method cd($p --> IO::Path) {
    my IO::Path $d = self.resolve($p);
    X::Rakuish::NotFound.new(:detail("目录不存在: {dp($d)}")).throw unless $d.d;
    $!cwd = $d;                 # 只改会话值，不 chdir
    $d
}

# Windows 上变量名大小写不敏感：`%.env` 从 `%*ENV` 复制来的键是 `Path`，用户
# `export PATH=...` 敲的是大写。三处都按同一口径（仅 Windows 放宽），保证
# 「读到的 PATH」和「写进去的 PATH」永远是同一个键。
method !env-key(Str $k --> Str) {
    return $k unless $*DISTRO.is-win;
    my Str $want = $k.lc;
    for %!env.keys -> $key {
        return $key if $key.lc eq $want;
    }
    $k;
}

method get-env(Str $k)       { %!env{self!env-key($k)} }
method set-env(Str $k, Str $v) { %!env{self!env-key($k)} = $v; $v }
method unset-env(Str $k)     { %!env{self!env-key($k)}:delete }
method env(--> Hash)         { %!env.Hash }

# ── Agent 边界：异常 → Result ─────────────────────────────────────────
method try-op(Str $op, &body --> Result) {
    my Instant $t0 = now;
    my $value;
    my Bool $ok = True;
    my Str  $err = '';
    {
        CATCH { default { $ok = False; $err = .message } }
        $value = body();
    }
    Result.new(:ok($ok), :code($ok ?? 0 !! 1), :value($value),
               :err($err), :op($op), :elapsed(now - $t0))
}

# ── 委托给 Sys::FS ───────────────────────────────────────────────────
method read(|c)   { self.fs.read(|c) }

# 0.97.0：head/tail 的流式按行读（不受 max-bytes 全文上限，只读 n 行）。
method read-lines(|c) { self.fs.read-lines(|c) }
# 1.0.2：wc 的流式计数（同样不受 max-bytes 全文上限）。
method count-text(|c) { self.fs.count-text(|c) }
# 1.6.2：grep 的流式逐行扫描（同上，只读一遍、不 slurp）。
method each-line(|c) { self.fs.each-line(|c) }
# 0.99.0：tail -f 的跟随循环（轮询 + 半行缓冲 + 截断/轮转处理）。
# 交互层经 job-op('tail-follow') 把它放到持有真终端的父进程执行（引擎
# 模式）；单进程模式 job-op 回落到本地（自装 SIGINT tap 当停止信号）。
method tail-follow($p, Int $n = 10, :&should-stop, :&emit --> Result) {
    self.fs.follow($p, :lines($n), :&should-stop, :&emit)
}
method write(|c)  { self.fs.write(|c) }
method append(|c) { self.fs.append(|c) }
# 0.105.0：文件锁（独立 .lock 伴生文件 + IO::Handle.lock）
method with-lock(|c) { self.fs.with-lock(|c) }
method ls(|c)     { self.fs.ls(|c) }
method ls-table(|c) { self.fs.ls-table(|c) }
method stat(|c)   { self.fs.stat(|c) }
method cp(|c)     { self.fs.cp(|c) }
method mv(|c)     { self.fs.mv(|c) }
method mkdir(|c)  { self.fs.mkdir(|c) }
method glob(|c)   { self.fs.glob(|c) }

# ── 进程 API（Phase 2）───────────────────────────────────────────────
# 把会话的 cwd / env 显式塞进 start() 的参数，不改进程全局状态。
method !proc-opts(%opts --> Hash) {
    my %o = %opts;
    %o<cwd> //= $!cwd;
    # 显式 :cwd 也必须过 root 校验，不能让 DSL/宿主用 cwd 绕过会话边界。
    %o<cwd> = self.resolve(%o<cwd>) if %o<cwd>.defined;
    %o<env> //= %!env;
    %o
}

method exec(Str $exe, *@args, :&on-out, :&on-err, *%opts --> Result) {
    my %o = self!proc-opts(%opts);
    self.proc.exec($exe, |@args, |%o, :&on-out, :&on-err)
}

# 0.143.0 / V-347：引擎内管道（`! a | b | c`，ADR-0056）。
# @stages = ((exe, @argv), …)，末段的 stdout 才回给调用方。
method pipe-exec(@stages, :&on-out, :&on-err, *%opts --> Result) {
    my %o = self!proc-opts(%opts);
    self.proc.spawn-pipeline(@stages, |%o, :&on-out, :&on-err)
}

# 0.70 / ADR-0007：交互式子进程（嵌套 REPL / 编辑器）走 TTY 直通。
# 与 exec 同样过 !proc-opts：cwd 过 root 校验、env 用会话 Hash。
# timeout-ms / max-bytes 等捕获式参数在这里没有意义，由 Proc 侧吞掉。
method tty-exec(Str $exe, *@args, *%opts --> Result) {
    my %o = self!proc-opts(%opts);
    self.proc.tty-exec($exe, |@args, |%o)
}

# 0.96.0 / ADR-0031：TTY 后台作业（fg / bg / jobs），POSIX-only。
# 与上面的 spawn()/jobs()（捕获式后台、Promise/Handle）分工明确：
#   bg-exec  起真终端后台作业，立即返回带 job id 的 Result；
#   fg / bg  带回前台 / 后台继续；
#   bg-jobs  列出作业表（先收割已退出的）。
# 作业表在 Sys 上持有，引擎崩溃重启也不丢（父进程 Session 长生命周期）。
method bg-exec(Str $exe, *@args, *%opts --> Result) {
    my %o = self!proc-opts(%opts);
    self.proc.bg-exec($exe, |@args, |%o, :job-table(self.jobs-tty))
}

method fg(Int $id, *%opts --> Result) {
    self.proc.fg($id, |%opts, :job-table(self.jobs-tty))
}

method bg(Int $id, *%opts --> Result) {
    self.proc.bg($id, |%opts, :job-table(self.jobs-tty))
}

method bg-jobs(--> Any) {
    require Rakuish::Data::Table;
    my @rows = self.jobs-tty.list.map(-> %j {
        %( id => %j<id>, state => %j<state>, exe => %j<exe>,
           cmd => %j<cmd>, pid => %j<pid>, pgid => %j<pgid>,
           exit => %j<exit>, since => %j<since> )
    });
    ::("Rakuish::Data::Table").from-rows(
        @rows, :columns<id state exe cmd pid pgid exit since>);
}

# DSL 的统一入口：有父进程 hook 就转过去（引擎子进程模式），否则本地执行。
# $op ∈ bg-exec / fg / bg / bg-jobs / tail-follow。
# :should-stop 只对 tail-follow 有意义（停止跟随的判据，由持有 SIGINT 的
# 父层注入）；其余 op 忽略。hook 转发路径不需要它（停止语义在父侧闭环）。
method job-op(Str $op, *@args, :&should-stop --> Any) {
    if &.job-dispatch.defined {
        return &!job-dispatch($op, |@args);
    }
    given $op {
        when 'bg-exec' { self.bg-exec(|@args) }
        when 'fg'      { self.fg(|@args) }
        when 'bg'      { self.bg(|@args) }
        when 'bg-jobs' { self.bg-jobs }
        when 'tail-follow' {
            if &should-stop.defined {
                self.tail-follow(|@args, :&should-stop)
            }
            else {
                # 单进程模式：自己接管 SIGINT 当停止信号（引擎模式由父层
                # 的信号处理器置标志，见 Eval::Client 的 job-interactive）。
                my Bool $flag = False;
                my $tap = try { signal(SIGINT).tap(-> $ { $flag = True }) };
                my $r = self.tail-follow(|@args, :should-stop({ $flag }));
                try { $tap.close if $tap.defined };
                $r
            }
        }
        default {
            X::Rakuish::Unsupported.new(
                :detail("未知的作业操作: {$op}")
            ).throw;
        }
    }
}

# PTY 捕获：子进程看到终端，父进程拿回 stdout；Agent 只在显式开关下使用。
method pty-exec(Str $exe, *@args, *%opts --> Result) {
    my %o = self!proc-opts(%opts);
    self.proc.pty-exec($exe, |@args, |%o)
}

method spawn(Str $exe, *@args, *%opts) {
    my %o = self!proc-opts(%opts);
    my $h = self.proc.spawn($exe, |@args, |%o);
    $!job-seq = $!job-seq + 1;
    my Int $id = $!job-seq;
    %!jobs{$id} = {
        handle  => $h,
        exe     => $exe,
        argv    => @args.List,
        started => $h.started,
    };
    %!job-of{$h.WHICH} = $id;
    $h
}

method wait($handle, :&on-out, :&on-err --> Result) {
    my $r = self.proc.wait($handle, :&on-out, :&on-err);
    self!drop-job($handle);
    $r
}

method cancel($handle --> Bool) {
    my Bool $ok = self.proc.cancel($handle);
    self!drop-job($handle);
    $ok
}

method !drop-job($handle --> Nil) {
    my $key = $handle.WHICH;
    my $id = %!job-of{$key}:delete;
    %!jobs{$id}:delete if $id.defined;
}

method jobs(--> Any) {
    require Rakuish::Data::Table;
    my @rows;
    for %!jobs.keys.sort({ $_.Int }) -> $id {
        my %j = %!jobs{$id};
        my Str $status = %j<handle>.promise.status ~~ Planned ?? 'running' !! 'done';
        @rows.push({
            id      => $id.Int,
            status  => $status,
            exe     => %j<exe>,
            argv    => %j<argv>.join(' '),
            started => %j<started>.DateTime.Str,
        });
    }
    ::("Rakuish::Data::Table").from-rows(
        @rows, :columns<id status exe argv started>);
}

method job(Int $id) {
    %!jobs{$id}<handle> // Nil;
}

# 会话 root 本身不允许被删除（文件系统根由 FS 侧再挡一道）
method rm($p, *%opts --> Result) {
    my IO::Path $d = self.resolve($p);
    X::Rakuish::Bound.new(:detail("拒绝删除会话 root: {dp($d)}")).throw
        if self!norm($d.Str) eq self!norm($!root.Str);
    self.fs.rm($p, |%opts)
}
