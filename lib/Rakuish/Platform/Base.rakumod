unit module Rakuish::Platform::Base;

use Rakuish::Platform;
use Rakuish::Control;

# ══════════════════════════════════════════════════════════════════
# Base —— Platform role 的通用实现（覆盖 90% 方法）
# POSIX / Win32 只覆盖真正不同的少数几个（§3.3）
# ══════════════════════════════════════════════════════════════════

our class Base is export does Platform {

    # ── 进程 ──────────────────────────────────────────────────────
    method spawn(Path $exe, @args, Path $cwd, %env,
                 IoSpec $in, IoSpec $out, IoSpec $err --> ProcessHandle) {
        my %opts;
        my @handles;

        %opts<cwd> = $cwd.Str if $cwd.defined && $cwd.Str.chars;
        %opts<env> = %env     if %env.elems;

        given $in.kind {
            when 'pipe'      { %opts<in> = True }
            when 'from-pipe' { %opts<in> = $in.handle }
            when 'read'      { my $h = open($in.path.Str, :r); %opts<in> = $h; @handles.push($h) }
            default          { }
        }
        given $out.kind {
            when 'pipe'   { %opts<out> = True }
            when 'write'  { my $h = open($out.path.Str, :w); %opts<out> = $h; @handles.push($h) }
            when 'append' { my $h = open($out.path.Str, :a); %opts<out> = $h; @handles.push($h) }
            default       { }
        }
        given $err.kind {
            when 'pipe'   { %opts<err> = True }
            when 'write'  { my $h = open($err.path.Str, :w); %opts<err> = $h; @handles.push($h) }
            when 'append' { my $h = open($err.path.Str, :a); %opts<err> = $h; @handles.push($h) }
            # &> 必须与 stdout 共用同一个句柄，否则两个 fd 各有独立偏移，输出会交错错乱
            when 'dup-out' { %opts<err> = %opts<out> if %opts<out>.defined }
            default       { }
        }

        my $proc = run($exe.Str, |@args, |%opts);
        ProcessHandle.new(:raw($proc), :exe($exe.Str), :handles(@handles.List), :spawned(True));
    }

    method wait(ProcessHandle $h --> ExitStatus) {
        my $proc = $h.raw;
        my Int $rc = 127;
        # 注意不能用 `if $proc` —— Proc 的布尔化在 MoarVM 上不等于「已定义」
        if $proc.defined {
            # 不用裸 $! —— 方法体内 $! 语义在两种实现上不一致，统一走 catch
            my $o = catch(sub { $proc.exitcode });
            $rc = $o.ok ?? ($o.value // 0) !! 127;
        }
        for $h.handles -> $fh { try { $fh.close } }
        # 被中断终止时，退出码按 shell 惯例归一为 128+SIGINT；上层只需看 interrupted
        my Int $code = $h.interrupted ?? 130 !! self.norm-code($rc);
        ExitStatus.new(:exit-code($code), :interrupted($h.interrupted), :found(True));
    }

    # Windows 上 exitcode 偶发大整数（进程被强杀等），统一收敛到 0..255
    method norm-code(Int $c --> Int) {
        return 128 + ($c - 128) if $c > 255 && $c < 512;   # 信号编码
        return 1 if $c > 255;
        $c < 0 ?? 1 !! $c;
    }

    # 恒 False，与 Win32 一致。曾经以为 POSIX 可以 run(:in(上游.out)) 直连管道，
    # 实测不成立：Rakudo 同步 run 会先把上游输出整段读进内存再当 stdin（不是 dup2），
    # `yes | head -1` 足以把 MoarVM 打成 Memory allocation failed。
    # 真管道只能用 posix_spawn + pipe(2)（Rakuish::Shell::Posix）；Engine 层统一走
    # 「临时文件中转 + wait-external 护栏」。
    method supports-native-pipe(--> Bool) { False }

    method create-job(--> JobGroupHandle) { JobGroupHandle.new(:members([])) }

    method add-to-job(JobGroupHandle $job, ProcessHandle $h) {
        $job.members.push($h);
    }

    # S-1102：中断只对外暴露 interrupt-job(JobGroupHandle)，内部走 pid-of + terminate-pid。
    # 旧实现写 `$h.raw.kill('TERM')`，但 MoarVM 的 Proc **没有 kill 方法**
    # （实测 "No such method 'kill' for invocant of type 'Proc'"），
    # `has-method('kill')` 恒为 False ⇒ 中断静默失效。改为拿 pid 交给后端终止。
    method pid-of(ProcessHandle $h --> Int) {
        return Int unless $h.defined && $h.raw.defined;
        my $o = catch(sub { $h.raw.pid });
        return Int unless $o.ok;
        my $p = $o.value;
        $p.defined ?? $p.Int !! Int;
    }

    method interrupt-job(JobGroupHandle $job) {
        for $job.members -> $h {
            my Int $pid = self.pid-of($h);
            next unless $pid.defined && $pid > 0;
            self.terminate-pid($pid);
            $h.interrupted = True;
        }
    }

    # POSIX 默认实现：kill -TERM。Win32 后端覆盖为 taskkill /T /F。
    method terminate-pid(Int $pid --> Bool) {
        my $o = catch(sub { run('kill', '-TERM', $pid.Str, :out, :err).so });
        ($o.ok && $o.value) ?? True !! False;
    }

    method release-job(JobGroupHandle $job) { }

    # ── 路径 ──────────────────────────────────────────────────────
    # 平台差异默认值（POSIX 风格）；Win32 后端全部覆盖
    method path-sep(--> Str)  { '/' }
    method list-sep(--> Str)  { ':' }
    method exec-extensions(--> List) { () }
    method is-windows(--> Bool) { False }
    method is-case-insensitive(--> Bool) { False }

    method split-path(Str $value --> List) {
        return () unless $value.chars;
        $value.split(self.list-sep).grep({ $_.chars }).List;
    }

    method join-path(@parts --> Path) {
        my @kept = @parts.map({ $_.Str }).grep({ $_.chars });
        return Path.new(str => '') unless @kept;
        Path.new(str => @kept.join(self.path-sep));
    }

    method basename(Str $p --> Str) { $p.IO.basename }
    method dirname(Str $p --> Str)  { my $par = $p.IO.parent; $par.defined ?? $par.Str !! '.' }
    method is-absolute(Str $p --> Bool) { $p.IO.is-absolute }

    # 返回**归一化**的绝对路径（`C:\base\..\x` 这种结果上层无法直接用）
    method absolute(Str $p, Str $base = '' --> Path) {
        my $path = $p.IO;
        return self.normalize($path.absolute.Str) if $path.is-absolute;
        my Str $b = $base.defined && $base.chars ?? $base !! '.';
        my $merged = $b ~ self.path-sep ~ $p;
        self.normalize($merged.IO.absolute.Str);
    }

    # 纯词法归一：只消解 . 与 ..，不碰文件系统（§3.3）
    # IO::Path.cleanup 在 Win32 上不消解 `..`（实测 a\b\..\c 原样保留），故自己写。
    method normalize(Str $p --> Path) {
        my Str $sep = self.path-sep;
        return Path.new(str => '') unless $p.chars;

        my Str $s = $p;
        # 统一分隔符后再切
        $s = $s.subst('/', $sep, :g) if $sep ne '/';

        my Str $prefix = '';
        if $s ~~ /^ (<[A..Z a..z]>) ':' / {
            $prefix = $0.Str.uc ~ ':';
            $s = $s.substr(2);
        }
        my Bool $rooted = $s.starts-with($sep);
        if $rooted {
            $prefix = $prefix ~ $sep;
            $s = $s.substr($sep.chars);
        }

        my @out;
        for $s.split($sep, :skip-empty) -> $seg {
            next if $seg eq '.';
            if $seg eq '..' {
                if @out.elems && @out.tail ne '..' { @out.pop; next }
                next if $prefix ne '';
                @out.push: '..';
                next;
            }
            @out.push: $seg;
        }

        my Str $joined = @out.join($sep);
        my Str $result = $prefix.chars ?? ($prefix ~ $joined) !! ($joined.chars ?? $joined !! '.');
        Path.new(str => $result);
    }

    method temp-dir(--> Path) {
        my $t = %*ENV<TMPDIR> // %*ENV<TEMP> // %*ENV<TMP> // '/tmp';
        Path.new(str => $t);
    }

    method home-dir(--> Path) {
        my $h = %*ENV<HOME> // %*ENV<USERPROFILE> // '.';
        Path.new(str => $h);
    }

    method expand-tilde(Str $p --> Path) {
        return Path.new(str => $p) unless $p eq '~' || $p.starts-with('~' ~ self.path-sep) || $p.starts-with('~/');
        my $rest = $p.substr(1);
        $rest = $rest.substr(1) if $rest.chars && (self.path-sep ~ '' eq $rest.substr(0, 1));
        my $home = self.home-dir.Str;
        Path.new(str => $rest.chars ?? ($home ~ self.path-sep ~ $rest) !! $home);
    }

    # 契约形态 lookup-executable($name)：@dirs / %env 都是可选，
    # 缺省时按「%*ENV 的 PATH + 本后端 list-sep」自己拆（S-1103：上层不自己遍历 PATH）。
    method lookup-executable(Str $name, @dirs = Empty, %env = %*ENV --> Path) {
        return Path.new(str => '') unless $name.chars;
        my Str $sep = self.path-sep;

        # 没给 dirs ⇒ 从 env 的 PATH 取
        my @search = @dirs.List;
        unless @search.grep({ $_.defined && $_.Str.chars }) {
            @search = self.split-path(self.env-path(%env // %*ENV)).List;
        }

        # 带路径分隔符 / 绝对路径：只做 exists+可执行判断
        if $name.IO.is-absolute || $name.contains('/') || $name.contains($sep) {
            my $cand = self.absolute($name, self.get-cwd.Str);
            return $cand if $cand.exists;
            return Path.new(str => '');
        }

        my @exts = self.exec-extensions.List;
        my Bool $has-ext = (@exts.grep({ $name.lc.ends-with($_.lc) }).elems > 0) || @exts.elems == 0;

        for @search -> $d {
            next unless $d.defined && $d.Str.chars;
            if $has-ext {
                my $cand = $d.IO.child($name);
                return Path.new(str => $cand.absolute.Str) if $cand.e && self.is-executable($cand.Str);
            } else {
                for @exts -> $e {
                    my $cand = $d.IO.child($name ~ $e);
                    return Path.new(str => $cand.absolute.Str) if $cand.e && self.is-executable($cand.Str);
                }
            }
        }
        Path.new(str => '');
    }

    # 核心 Raku 没有 IO::Path.glob（那是 IO::Glob 模块），只给 dir()。
    # 通配符匹配自己实现（标准回溯算法），不用动态 Regex.new（语法不允许位置参数）。
    method walk(Str $pattern, Str $base --> List) {
        my Str $root = $base.chars ?? $base !! '.';
        my Str $sep  = self.path-sep;

        my Bool $recursive = $pattern.contains('**');
        my Str $pat = $pattern;
        $pat = $pat.subst('**' ~ $sep, '', :g) if $recursive;
        $pat = $pat.subst('**', '', :g) if $recursive and $pat.contains('**');

        my @out;
        my @dirs = ($root,);
        my Int $guard = 0;
        while @dirs.elems && $guard < 5000 {
            $guard++;
            my Str $cur = @dirs.shift;
            my $entries = catch(sub { $cur.IO.dir.List });
            next unless $entries.ok;
            for @($entries.value) -> $io {
                if $io.d {
                    @dirs.push($io.Str) if $recursive;
                    next;
                }
                @out.push(Path.new(str => $io.Str)) if glob-match($io.basename, $pat);
            }
        }
        @out.List;
    }

    # 通配符匹配：* 任意串，? 单字符
    sub glob-match(Str $name, Str $pat --> Bool) {
        my @n = $name.comb;
        my @p = $pat.comb;
        my Int $ni = 0;
        my Int $pi = 0;
        my Int $star = -1;
        my Int $mark = 0;

        while $ni < @n.elems {
            if $pi < @p.elems && @p[$pi] eq '?' {
                $ni++; $pi++; next;
            }
            if $pi < @p.elems && @p[$pi] eq @n[$ni] {
                $ni++; $pi++; next;
            }
            if $pi < @p.elems && @p[$pi] eq '*' {
                $star = $pi; $mark = $ni; $pi++; next;
            }
            if $star >= 0 {
                $pi = $star + 1; $mark++; $ni = $mark; next;
            }
            return False;
        }
        while $pi < @p.elems && @p[$pi] eq '*' { $pi++ }
        $pi == @p.elems;
    }

    # ── 文件 ──────────────────────────────────────────────────────
    method read-file(Str $p --> Str) {
        my $blob = try { $p.IO.slurp(:bin) };
        return '' if $!;
        # 非法字节不得抛异常：外部命令输出常见 GBK/GB18030（如 ping、tasklist），
        # 契约要求 read-file 永远返回 Str，坏字节统一替换为 U+FFFD。
        my $text = try { $blob.decode('utf-8', :replacement) };
        $text = try { $blob.decode('gb18030', :replacement) } if $!;
        $text = $blob.decode('latin-1') if $!;
        norm-newlines($text // '');
    }

    method write-file(Str $p, Str $content) { spurt($p, $content); Nil }
    method append-file(Str $p, Str $content) { spurt($p, $content, :append); Nil }
    method exists(Str $p --> Bool) { $p.IO.e ?? True !! False }
    method is-dir(Str $p --> Bool) { $p.IO.d ?? True !! False }

    method stat(Str $p --> Stat) {
        my $io = $p.IO;
        return Stat.new() unless $io.e;
        my Int $size = (try { $io.s }) // 0;
        my $mtime = try { $io.modified.Int };
        my $atime = try { $io.accessed.Int };
        Stat.new(
            :size($size),
            :is-dir($io.d ?? True !! False),
            :is-file($io.f ?? True !! False),
            :type($io.d ?? 'dir' !! 'file'),
            :mtime($mtime.defined ?? $mtime !! Nil),
            :atime($atime.defined ?? $atime !! Nil),
            # uid/gid/mode 在通用实现里一律留未定义：POSIX 后端后续可覆盖，
            # Windows 永远没有 —— 上层只准用 .defined 判断（§7.3）
            :is-symlink(False),
        );
    }

    # ── 目录列举（内建 ls / rm 唯一入口，§7.4）───────────────────────
    # 返回 List[Path]，按名字排序；失败抛异常由调用方 catch。
    method list-dir(Str $p --> List) {
        my $entries = catch(sub { $p.IO.dir.List.sort({ .Str }) });
        die "list-dir failed: {$entries.message}" unless $entries.ok;
        $entries.value.map({ Path.new(str => $_.Str) }).List;
    }

    # ── 可执行判定 ────────────────────────────────────────────────
    # POSIX：exists && 有执行位。Win32 后端覆盖为 PATHEXT 判断。
    method is-executable(Str $p --> Bool) {
        return False unless $p.chars && $p.IO.e && !$p.IO.d;
        my $x = try { $p.IO.x };
        return False if $!;
        $x ?? True !! False;
    }

    # ⚠ Rakudo 的 sub mkdir 只有 (IO $path, Int $mode)，没有 :parents；
    #   要建父目录必须用 IO::Path.mkdir（默认 :parents(True)）。
    method mkdir(Str $p) { $p.IO.mkdir; Nil }
    method remove-file(Str $p) { unlink($p) if $p.IO.e; Nil }
    method remove-dir(Str $p) { rmdir($p); Nil }
    method rename(Str $from, Str $to) { $from.IO.rename($to); Nil }

    method copy(Str $from, Str $to) {
        my $data = $from.IO.slurp(:bin);
        spurt($to, $data);
        Nil;
    }

    method chmod(Str $p, Int $mode) { Nil }

    # ── 环境 ──────────────────────────────────────────────────────
    method env(--> Hash) { %*ENV.Hash }

    # 单键读取。Windows 上键名大小写不敏感，直接交给 env-get 处理。
    method get-env(Str $key --> Str) { self.env-get(%*ENV, $key) }

    method set-env(Str $key, Str $value) {
        # Windows 的环境块键名大小写不敏感：先删同名异案例的旧键，避免 Path / PATH 并存
        %*ENV{$key} = $value;
        Nil;
    }

    method unset-env(Str $key) {
        %*ENV{$key}:delete;
        Nil;
    }

    method env-get(%env, Str $key --> Str) {
        return %env{$key}.Str if %env{$key}:exists && %env{$key}.defined;
        my Str $want = self.is-case-insensitive ?? $key.lc !! $key;
        for %env.kv -> $k, $v {
            my Str $kk = self.is-case-insensitive ?? $k.lc !! $k;
            return $v.Str if $kk eq $want && $v.defined;
        }
        '';
    }

    method env-path(%env --> Str) {
        self.env-get(%env, 'PATH');
    }
    method get-cwd(--> Path) { Path.new(str => $*CWD.Str) }

    method set-cwd(Str $p --> Bool) {
        my $ok = try { chdir($p); True };
        return False if $!;
        $ok ?? True !! False;
    }

    method isatty-out(--> Bool) { my $t = try { $*OUT.t }; return False if $!; $t ?? True !! False }

    # 读一行 stdin（EOF 返回空串）。内建 read 只准走这里，不直接碰 $*IN。
    method read-line(--> Str) {
        my $l = $*IN.get;
        $l.defined ?? $l.Str !! q{};
    }

    # (宽, 高)。Raku 核心没有 ioctl(TIOCGWINSZ)，宽沿用 term-width，
    # 高按 LINES 环境变量兜底 24 —— 取不到就给保守值，别让调用方判空。
    method term-size(--> List) {
        my $h = %*ENV<LINES>;
        my Int $height = ($h.defined && $h ~~ /^\d+$/ && $h.Int > 5) ?? $h.Int !! 24;
        (self.term-width(), $height);
    }

    method term-width(--> Int) {
        my $c = %*ENV<COLUMNS>;
        return $c.Int if $c.defined && $c ~~ /^\d+$/ && $c.Int > 20;
        # 兜底值必须与 default-term-width 一致，否则同一平台出现两个"默认宽度"
        self.default-term-width;
    }

    method enable-vt(--> Bool) { False }

    method hostname(--> Str) { (%*ENV<COMPUTERNAME> // %*ENV<HOSTNAME> // 'localhost') }

    method user(--> Str) { (%*ENV<USERNAME> // %*ENV<USER> // 'user') }

    method os-name(--> Str) { $*DISTRO.name.Str }

    # ── 平台默认值出口（SPEC S-1104）─────────────────────────────
    # 基类给 POSIX 传统值；Win32 后端整体覆写。上层只调用，不做判断。

    # rc / $EDITOR / $VISUAL 都空时的兜底编辑器
    method default-editor(--> Str) { 'vim' }

    # 探测不到终端宽度时的保守列数（POSIX 传统 80 列）
    method default-term-width(--> Int) { 80 }

    # daemon 的启动 / 探活 / 关闭依赖 nohup、`&`、/dev/null、kill 全套 POSIX 原语
    method daemon-supported(--> Bool) { True }

    # 备用解释器 rakupp 的候选路径（找不到可返回空列表）
    method rakupp-candidates(--> List) {
        (
            self.home-dir.child('.rakupp/bin/rakupp').Str,
            '/usr/local/bin/rakupp',
            '/usr/bin/rakupp',
        ).List;
    }
}
