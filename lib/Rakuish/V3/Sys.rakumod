unit class Rakuish::V3::Sys;

# Rakuish::V3::Sys —— API v3 的会话级系统上下文（ADR-0001 / Phase 1）。
#
# 与 v2 最根本的差别：cwd / env 是**对象属性**，不是进程全局状态。
#   · cd 不调用 chdir，不影响 $*CWD；
#   · set-env 不改 %*ENV，只改会话 Hash；
#   · 多个 Agent / REPL 会话各持一个 Sys，互不污染；
#   · resolve 做词法归一化 + root 沙箱校验，所有 FS 操作都过它。

use Rakuish::V3::Sys::FS;
use Rakuish::V3::Sys::Proc;
use Rakuish::V3::Result;

has IO::Path $.cwd  = $*CWD.IO;
has IO::Path $.root;
has %.env    = %*ENV.Hash;
has Int  $.max-bytes = 1024 * 1024;
has Rakuish::V3::Sys::FS   $.fs;
has Rakuish::V3::Sys::Proc $.proc;

submethod TWEAK() {
    $!root = $!cwd unless $!root.defined;
    my $self = self;
    $!fs = Rakuish::V3::Sys::FS.new(
        :resolver(-> $p { $self.resolve($p) }),
        :max-bytes($!max-bytes),
    );
    $!proc = Rakuish::V3::Sys::Proc.new(:max-bytes($!max-bytes));
}

# ── 路径解析 / 沙箱 ───────────────────────────────────────────────────
# 词法归一化：统一分隔符、消解 . 与 ..，保留盘符 / UNC 前缀。
# 不用 .resolve，因为它跟随符号链接且要求路径存在；写文件前路径本就不存在。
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

method !assert-in-root(IO::Path $p) {
    my Str $r = self!norm($!root.Str);
    my Str $a = self!norm($p.Str);
    my Bool $win = so $*DISTRO.is-win;
    $r = $r.lc if $win;
    $a = $a.lc if $win;
    my Str $base = $r.ends-with('/') ?? $r.chop !! $r;
    X::Rakuish::V3::Sandbox.new(
        :detail("路径越出 root: {$p.Str} (root={$!root.Str})")).throw
        unless $a eq $base || $a.starts-with($base ~ '/');
}

method resolve($p --> IO::Path) {
    my Str $raw = $p.Str;
    my IO::Path $io = IO::Path.new($raw);
    my Str $abs = $io.is-absolute ?? $io.Str !! $io.absolute($!cwd.Str).Str;
    my IO::Path $norm = IO::Path.new(self!norm($abs));

    self!assert-in-root($norm);

    # 路径本身是符号链接时，校验它指向的真实位置仍在 root 内。
    # 中间目录的链接逐级校验留给 Phase 4 的 Sandbox（ADR-0001 §3）。
    if $norm.l {
        my $real = try { $norm.resolve };
        self!assert-in-root($real) if $real ~~ IO::Path;
    }
    $norm
}

# ── 会话状态 ──────────────────────────────────────────────────────────
method cd($p --> IO::Path) {
    my IO::Path $d = self.resolve($p);
    X::Rakuish::V3::NotFound.new(:detail("目录不存在: {$d.Str}")).throw unless $d.d;
    $!cwd = $d;                 # 只改会话值，不 chdir
    $d
}

method get-env(Str $k)       { %!env{$k} }
method set-env(Str $k, Str $v) { %!env{$k} = $v; $v }
method unset-env(Str $k)     { %!env{$k}:delete }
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
method read(|c)   { $!fs.read(|c) }
method write(|c)  { $!fs.write(|c) }
method append(|c) { $!fs.append(|c) }
method ls(|c)     { $!fs.ls(|c) }
method stat(|c)   { $!fs.stat(|c) }
method cp(|c)     { $!fs.cp(|c) }
method mv(|c)     { $!fs.mv(|c) }
method mkdir(|c)  { $!fs.mkdir(|c) }
method glob(|c)   { $!fs.glob(|c) }

# ── 进程 API（Phase 2）───────────────────────────────────────────────
# 把会话的 cwd / env 显式塞进 start() 的参数，不改进程全局状态。
method !proc-opts(%opts --> Hash) {
    my %o = %opts;
    %o<cwd> //= $!cwd;
    %o<env> //= %!env;
    %o
}

method exec(Str $exe, *@args, *%opts --> Result) {
    my %o = self!proc-opts(%opts);
    $!proc.exec($exe, |@args, |%o)
}

method spawn(Str $exe, *@args, *%opts) {
    my %o = self!proc-opts(%opts);
    $!proc.spawn($exe, |@args, |%o)
}

method wait($handle --> Result) { $!proc.wait($handle) }
method cancel($handle --> Bool) { $!proc.cancel($handle) }

# 会话 root 本身不允许被删除（文件系统根由 FS 侧再挡一道）
method rm($p, *%opts --> Result) {
    my IO::Path $d = self.resolve($p);
    X::Rakuish::V3::Sandbox.new(:detail("拒绝删除会话 root: {$d.Str}")).throw
        if self!norm($d.Str) eq self!norm($!root.Str);
    $!fs.rm($p, |%opts)
}
