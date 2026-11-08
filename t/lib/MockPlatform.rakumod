unit module MockPlatform;

use Rakuish::Platform;
use Rakuish::Control;

# ══════════════════════════════════════════════════════════════════
# MockPlatform —— L2「引擎 + 内建」测试用的假平台（设计文档 §10.2）
# ══════════════════════════════════════════════════════════════════
#
# 目标：**不碰真实文件系统、不起真实进程**，仍然能断言：
#   ① 外部程序 spawn 拿到的 @args 是否被正确展开（引号、变量、空参数）
#   ② IoSpec 翻译是否正确（`&>` 是否共用一个文件、`2>` 是否只改 err）
#   ③ 内建命令是否正确经由 Platform（而不是直连 %*ENV / chdir / $dir.IO）
#
# 用法：
#   my $p = MockPlatform::Mock.new;
#   $p.put-file('/w/a.txt', 'hello');
#   my $ex = Rakuish::Executor::Executor.new(:plat($p));
#   ...
#   is $p.spawns[0]<args>, ('-e', 'say 1'), 'argv 展开';
#
# 约定：
#   - 内存文件树是 Hash[Str => Str]；目录是 Hash[Str => Bool] 的集合。
#     `/` 作为根，路径一律 POSIX 风格（Windows 反斜杠在 normalize 里折成 `/`）。
#   - spawn 不真跑：按 `%!replies{argv0}` 里预置的 ExitStatus/stdout/stderr 回放，
#     默认为「成功且无输出」。测试要验证下游拿到的 stdin 内容时，读
#     `$p.spawns.tail<in-content>`（Executor 已把要喂的内容写进这个假文件）。

module Mock {
    class Mock does Rakuish::Platform is export {
        # 内存文件系统：path => content（目录用 %!dirs 标）
        has %.files;
        has %.dirs = ('/' => True);

        # 环境 / cwd / 终端
        has %.env is default(Str);
        has Str $.cwd = '/w';
        has Str $.home = '/home/u';
        has Str $.temp = '/tmp';
        has Str $.os = 'posix';        # posix | win
        has Int $.tty-width = 80;
        has Bool $.tty = False;
        has @.stdin-lines;

        # 外部程序回放表：argv0 => { out, err, code, found }
        has %.replies;
        # 记录每次 spawn 的入参（断言用）
        has @.spawns;
        # 可执行查找表：name => path
        has %.executables;

        # ── 测试辅助（非 Role 方法）─────────────────────────────
        method put-file(Str $p, Str $content) {
            my Str $n = self.normalize($p).Str;
            %!files{$n} = $content;
            self!ensure-parents($n);
        }

        method put-dir(Str $p) {
            %!dirs{self.normalize($p).Str} = True;
        }

        method reply(Str $argv0, Str :$out = '', Str :$err = '', Int :$code = 0, Bool :$found = True) {
            %!replies{$argv0} = { :$out, :$err, :$code, :$found };
        }

        method reset-spawns() { @!spawns = () }

        method !ensure-parents(Str $p) {
            my Str $d = self.dirname($p);
            while $d.chars && $d ne '/' {
                %!dirs{$d} = True if !%!dirs{$d}:exists;
                $d = self.dirname($d);
            }
        }

        # ── 进程 ────────────────────────────────────────────────
        method spawn(Rakuish::Platform::Path $exe, @args, Rakuish::Platform::Path $cwd,
                     %env, Rakuish::Platform::IoSpec $in, Rakuish::Platform::IoSpec $out,
                     Rakuish::Platform::IoSpec $err --> Rakuish::Platform::ProcessHandle) {
            # 把「上游喂进来的内容」固化下来，方便断言 S-403 序列化结果
            my Str $fed = '';
            if $in.kind eq 'read' && $in.path.defined {
                $fed = %!files{$in.path.Str} // '';
            }
            @!spawns.push({
                exe   => $exe.Str,
                args  => @args.List,
                cwd   => $cwd.Str,
                env   => %env.Hash,
                in    => $in,
                out   => $out,
                err   => $err,
                'in-content' => $fed,
            });

            my Str $argv0 = $exe.Str.IO.basename;
            my %r = %!replies{$argv0} // %!replies{$exe.Str} // { out => '', err => '', code => 0, found => True };

            # 模拟子进程 stdout 落地：write/append 目标回写内存文件
            if $out.kind eq 'write' || $out.kind eq 'append' {
                my Str $t = $out.path.Str;
                %!files{$t} = ($out.kind eq 'append' ?? (%!files{$t} // '') !! '') ~ (%r<out> // '');
            }
            if $err.kind eq 'write' || $err.kind eq 'append' {
                my Str $t = $err.path.Str;
                %!files{$t} = ($err.kind eq 'append' ?? (%!files{$t} // '') !! '') ~ (%r<err> // '');
            }

            Rakuish::Platform::ProcessHandle.new(
                :raw({ code => %r<code> // 0, found => %r<found> // True,
                       out  => %r<out> // '', err => %r<err> // '' }),
                :exe($exe.Str));
        }

        method wait(Rakuish::Platform::ProcessHandle $h --> Rakuish::Platform::ExitStatus) {
            my %raw = $h.raw;
            Rakuish::Platform::ExitStatus.new(
                :exit-code(%raw<code> // 0),
                :found(%raw<found> // True));
        }

        method supports-native-pipe(--> Bool) { False }

        method create-job(--> Rakuish::Platform::JobGroupHandle) {
            Rakuish::Platform::JobGroupHandle.new(:raw({}))
        }
        method add-to-job(Rakuish::Platform::JobGroupHandle $job, Rakuish::Platform::ProcessHandle $h) {
            $job.members.push($h);
        }
        method interrupt-job(Rakuish::Platform::JobGroupHandle $job) { }
        method release-job(Rakuish::Platform::JobGroupHandle $job) { }

        # ── 路径 ────────────────────────────────────────────────
        method path-sep(--> Str) { $!os eq 'win' ?? '\\' !! '/' }
        method list-sep(--> Str) { $!os eq 'win' ?? ';' !! ':' }

        method split-path(Str $value --> List) {
            my Str $sep = $!os eq 'win' ?? ';' !! ':';
            $value.split($sep).grep(*.chars).List;
        }

        method join-path(@parts --> Rakuish::Platform::Path) {
            Rakuish::Platform::Path.new(str => @parts.grep({ $_.defined && $_.Str.chars }).join('/'));
        }

        method basename(Str $p --> Str) { $p.IO.basename }
        method dirname(Str $p --> Str) {
            my Str $d = $p.IO.dirname;
            $d eq '.' ?? '/' !! ($d.chars ?? $d !! '/');
        }
        method is-absolute(Str $p --> Bool) {
            return True if $p.starts-with('/');
            $!os eq 'win' && $p ~~ /^ <.alpha> ':'/;
        }

        method absolute(Str $p, Str $base --> Rakuish::Platform::Path) {
            self.normalize(self.is-absolute($p) ?? $p !! ($base ~ '/' ~ $p))
        }

        method normalize(Str $p --> Rakuish::Platform::Path) {
            my Str $s = $p.subst('\\', '/', :g);
            $s = $!cwd ~ '/' ~ $s if $s.chars && !self.is-absolute($s);
            my @out;
            for $s.split('/') -> $seg {
                next if $seg eq '' || $seg eq '.';
                if $seg eq '..' { @out.pop if @out; next }
                @out.push($seg);
            }
            my Str $tail = @out.join('/');
            my Str $abs = self.is-absolute($p) ?? ('/' ~ $tail) !! ('/' ~ $tail);
            Rakuish::Platform::Path.new(str => ($abs eq '/' ?? '/' !! $abs));
        }

        method home-dir(--> Rakuish::Platform::Path) { Rakuish::Platform::Path.new(str => $!home) }
        method temp-dir(--> Rakuish::Platform::Path) { Rakuish::Platform::Path.new(str => $!temp) }

        method expand-tilde(Str $p --> Rakuish::Platform::Path) {
            return self.home-dir unless $p.chars;
            return Rakuish::Platform::Path.new(str => $!home ~ $p.substr(1)) if $p eq '~' || $p.starts-with('~/');
            Rakuish::Platform::Path.new(str => $p);
        }

        method lookup-executable(Str $name, @dirs, %env --> Rakuish::Platform::Path) {
            return Rakuish::Platform::Path.new(str => %!executables{$name}) if %!executables{$name}:exists;
            return Rakuish::Platform::Path.new(str => $name) if self.is-absolute($name) && %!files{$name}:exists;
            Rakuish::Platform::Path.new(str => '');
        }

        method exec-extensions(--> List) { $!os eq 'win' ?? <exe cmd bat> !! <''> }

        method walk(Str $pattern, Str $base --> List) {
            my Str $b = self.normalize($base).Str;
            my @hits = %!files.keys.grep({
                my Str $d = self.dirname($_);
                $d eq $b && self.basename($_) ~~ $pattern.IO.basename.IO
            });
            # 简化：只做「同目录 + 名字匹配」，够 L2 用
            @hits.sort.map({ Rakuish::Platform::Path.new(str => $_) }).List;
        }

        # ── 文件 ────────────────────────────────────────────────
        method read-file(Str $p --> Str) { (%!files{self.normalize($p).Str} // '') }
        method write-file(Str $p, Str $content) {
            my Str $n = self.normalize($p).Str;
            %!files{$n} = $content;
            self!ensure-parents($n);
        }
        method append-file(Str $p, Str $content) {
            my Str $n = self.normalize($p).Str;
            %!files{$n} = (%!files{$n} // '') ~ $content;
            self!ensure-parents($n);
        }
        method exists(Str $p --> Bool) {
            my Str $n = self.normalize($p).Str;
            %!files{$n}:exists || %!dirs{$n}:exists;
        }
        method is-dir(Str $p --> Bool) { %!dirs{self.normalize($p).Str}:exists }
        method stat(Str $p --> Rakuish::Platform::Stat) {
            my Str $n = self.normalize($p).Str;
            my Bool $is-dir = %!dirs{$n}:exists;
            my Bool $is-file = %!files{$n}:exists;
            Rakuish::Platform::Stat.new(
                :size(($is-file ?? %!files{$n}.chars !! 0)),
                :mode(0o644),
                :$is-dir,
                :$is-file,
                :type($is-dir ?? 'dir' !! ($is-file ?? 'file' !! 'none')),
                :mtime(1700000000),
                :is-symlink(False));
        }
        method list-dir(Str $p --> List) {
            my Str $n = self.normalize($p).Str;
            my @names;
            for %!files.keys -> $f { @names.push(self.basename($f)) if self.dirname($f) eq $n }
            for %!dirs.keys -> $d { @names.push(self.basename($d)) if $d ne $n && self.dirname($d) eq $n }
            @names.grep(*.chars).unique.sort
                 .map({ Rakuish::Platform::Path.new(str => ($n eq '/' ?? '' !! $n) ~ '/' ~ $_) }).List;
        }
        method is-executable(Str $p --> Bool) {
            %!executables.values.grep({ $_ eq self.normalize($p).Str }).Bool;
        }
        method mkdir(Str $p) {
            my Str $n = self.normalize($p).Str;
            %!dirs{$n} = True;
            self!ensure-parents($n);
        }
        method remove-file(Str $p) { %!files{self.normalize($p).Str}:delete }
        method remove-dir(Str $p) {
            my Str $n = self.normalize($p).Str;
            %!dirs{$n}:delete;
            %!files.keys.grep({ self.dirname($_) eq $n }).map({ %!files{$_}:delete });
        }
        method rename(Str $from, Str $to) {
            my Str $f = self.normalize($from).Str;
            my Str $t = self.normalize($to).Str;
            %!files{$t} = %!files{$f}:delete if %!files{$f}:exists;
        }
        method copy(Str $from, Str $to) {
            my Str $f = self.normalize($from).Str;
            my Str $t = self.normalize($to).Str;
            %!files{$t} = %!files{$f} if %!files{$f}:exists;
        }
        method chmod(Str $p, Int $mode) { }

        # ── 环境 ────────────────────────────────────────────────
        method env(--> Hash) { %!env.Hash }
        method get-env(Str $key --> Str) {
            for %!env.kv -> $k, $v { return $v.Str if $k.Str.uc eq $key.uc }
            '';
        }
        method set-env(Str $key, Str $value) { %!env{$key} = $value }
        method unset-env(Str $key) {
            for %!env.keys -> $k { %!env{$k}:delete if $k.uc eq $key.uc }
        }
        method get-cwd(--> Rakuish::Platform::Path) { Rakuish::Platform::Path.new(str => $!cwd) }
        method set-cwd(Str $p --> Bool) {
            my Str $n = self.normalize($p).Str;
            return False unless %!dirs{$n}:exists;
            $!cwd = $n;
            True;
        }

        # ── 终端 ────────────────────────────────────────────────
        method isatty-out(--> Bool) { $!tty }
        method term-width(--> Int) { $!tty-width }
        method term-size(--> List) { ($!tty-width, 24) }
        method read-line(--> Str) { @!stdin-lines.elems ?? @!stdin-lines.shift !! '' }
        method enable-vt(--> Bool) { True }

        # ── 其它 ────────────────────────────────────────────────
        method hostname(--> Str) { 'mock-host' }
        method user(--> Str) { 'mock-user' }
        method os-name(--> Str) { $!os }
        method is-windows(--> Bool) { $!os eq 'win' }
        method is-case-insensitive(--> Bool) { $!os eq 'win' }
    }
}
