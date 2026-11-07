unit module Rakuish::Builtin::Core;

use Rakuish::Platform;
use Rakuish::Control;
use Rakuish::Executor;

# ══════════════════════════════════════════════════════════════════
# v0.2 内建命令（设计文档 §7.2）
# ══════════════════════════════════════════════════════════════════
#
# 边界：内建**不得**直接读 %*ENV、chdir、spawn；
#       全部经由 $ctx<plat>。可以自由用 Raku 数据结构做转换。

sub ok(--> ExitStatus)  { ExitStatus.new(:exit-code(EXIT-OK)) }
sub bad(--> ExitStatus) { ExitStatus.new(:exit-code(EXIT-FAIL)) }

sub resolve-args(Hash $ctx, @args --> List) {
    my $ex = $ctx<executor>;
    @args.map({ $ex.defined ?? $ex.resolve($_) !! $_.Str }).List;
}

sub plat-of(Hash $ctx) { $ctx<plat> }

# ── cd ────────────────────────────────────────────────────────────
class Cd does Builtin is export {
    method name(--> Str) { 'cd' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        my Str $target = @a.elems ?? @a[0] !! $plat.home-dir.Str;
        my $abs = $plat.absolute($target, $plat.get-cwd.Str);
        my $norm = $plat.normalize($abs.Str);
        unless $plat.is-dir($norm.Str) {
            $ctx<executor>.note("rakuish: cd: no such directory: {$norm.Str}");
            return (Nil, bad());
        }
        unless $plat.set-cwd($norm.Str) {
            $ctx<executor>.note("rakuish: cd: cannot enter: {$norm.Str}");
            return (Nil, bad());
        }
        (Nil, ok());
    }
}

# ── pwd ───────────────────────────────────────────────────────────
class Pwd does Builtin is export {
    method name(--> Str) { 'pwd' }
    method call(Hash $ctx, @args --> List) {
        (plat-of($ctx).get-cwd, ok());
    }
}

# ── env ───────────────────────────────────────────────────────────
class EnvCmd does Builtin is export {
    method name(--> Str) { 'env' }
    method call(Hash $ctx, @args --> List) {
        (plat-of($ctx).env, ok());
    }
}

# ── export ────────────────────────────────────────────────────────
class Export does Builtin is export {
    method name(--> Str) { 'export' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        return (Nil, ok()) unless @a.elems;

        my Int $i = 0;
        while $i < @a.elems {
            my Str $item = @a[$i];
            if $item eq '-u' && $i + 1 < @a.elems {
                $plat.unset-env(@a[$i + 1]);
                $i += 2;
                next;
            }
            my Int $eq = $item.index('=');
            if $eq.defined {
                $plat.set-env($item.substr(0, $eq), $item.substr($eq + 1));
            }
            $i++;
        }
        (Nil, ok());
    }
}

# ── echo ──────────────────────────────────────────────────────────
class Echo does Builtin is export {
    method name(--> Str) { 'echo' }
    method call(Hash $ctx, @args --> List) {
        my @a = resolve-args($ctx, @args);
        my $in = $ctx<input>;
        my Str $out;
        if @a.elems {
            $out = @a.join(' ');
        } elsif $in.defined {
            my @items = $in ~~ Positional ?? $in.List !! ($in,);
            $out = @items.map({ $_ ~~ Associative ?? $_.gist !! $_.Str }).join("\n");
        } else {
            $out = '';
        }
        ($out, ok());
    }
}

# ── test / [ ──────────────────────────────────────────────────────
# Nil 安全的所有者比较（设计文档 §7.3 的 test-uid 原型）。
# 关键：先用 .defined 判空，缺失即 False —— 业务代码里没有 $*DISTRO.is-win。
sub test-id($stat, Str $want, Str $field --> Bool) {
    my $have = $field eq 'uid' ?? $stat.uid !! $stat.gid;
    return False unless $have.defined;
    return False unless $want ~~ /^ \d+ $/;
    $have == $want.Int;
}

class Test does Builtin is export {
    method name(--> Str) { 'test' }

    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        @a.pop if @a.elems && @a.tail eq ']';

        return (False, bad()) unless @a.elems;
        my Str $flag = @a[0];
        my Str $path = @a.elems > 1 ?? @a[1] !! '';
        my Bool $r;

        given $flag {
            when '-e' { $r = $plat.exists($path) }
            when '-f' { $r = $plat.exists($path) && !$plat.is-dir($path) }
            when '-d' { $r = $plat.is-dir($path) }
            when '-s' { $r = $plat.stat($path).size > 0 }
            when '-z' { $r = !$plat.exists($path) || $plat.read-file($path).chars == 0 }
            when '-n' { $r = $plat.exists($path) && $plat.read-file($path).chars > 0 }
            when '-r' { $r = $plat.exists($path) }
            when '-w' { $r = $plat.exists($path) }
            when '-x' { $r = $plat.is-executable($path) }
            # §7.3 字段缺失策略：`-u <id> <path>` / `-g <id> <path>`。
            # uid/gid 在 Windows 恒未定义 ⇒ 直接 False，**不崩**、也不写平台分支。
            when '-u' { $r = test-id($plat.stat(@a[2] // ''), @a[1], 'uid') }
            when '-g' { $r = test-id($plat.stat(@a[2] // ''), @a[1], 'gid') }
            when '-L' | '-h' { $r = $plat.stat($path).is-symlink }
            default {
                # 双参数形态：test A = B
                if @a.elems >= 3 && @a[1] eq '=' { $r = @a[0] eq @a[2] }
                elsif @a.elems >= 3 && @a[1] eq '!=' { $r = @a[0] ne @a[2] }
                else { $r = $plat.exists($flag) }
            }
        }
        ($r, $r ?? ok() !! ExitStatus.new(:exit-code(1)));
    }
}

# `[` 是 test 的别名：语义完全一致，只是名字不同（`[ -f x ]` 的收尾 `]`
# 由 Test.call 里那句 @a.pop 负责吃掉）。
class TestBracket is Test is export {
    method name(--> Str) { '[' }
}

# ── read ──────────────────────────────────────────────────────────
class Read does Builtin is export {
    method name(--> Str) { 'read' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my $in = $ctx<input>;
        if $in.defined && $in ~~ Str && $in.chars {
            return ($in.lines.head // '', ok());
        }
        # 内建边界（§7.4）：不直接碰 $*IN，读行交给 Platform
        my $line = try { $plat.read-line };
        return ('', bad()) if $!;
        (($line // ''), ($line.defined ?? ok() !! bad()));
    }
}

# ── exit ──────────────────────────────────────────────────────────
class ExitCmd does Builtin is export {
    method name(--> Str) { 'exit' }
    method call(Hash $ctx, @args --> List) {
        my @a = resolve-args($ctx, @args);
        my Int $code = @a.elems && @a[0] ~~ /^'-'?\d+$/ ?? @a[0].Int !! 0;
        X::Rakuish::Control::Exit.new(:$code).throw;
        (Nil, ok());
    }
}

# ── which ─────────────────────────────────────────────────────────
class Which does Builtin is export {
    method name(--> Str) { 'which' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        return (Nil, bad()) unless @a.elems;
        my $exe = $plat.lookup-executable(@a[0], $plat.split-path($plat.env-path($plat.env)), $plat.env);
        return (Nil, ExitStatus.new(:exit-code(EXIT-NOTFOUND), :found(False))) unless $exe.Str.chars;
        ($exe, ok());
    }
}

# ── ls ────────────────────────────────────────────────────────────
class Ls does Builtin is export {
    method name(--> Str) { 'ls' }

    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        my Bool $text = False;
        my @paths;
        for @a -> $item {
            if $item eq '--text' { $text = True; next }
            @paths.push($item);
        }

        my Str $base = @paths.elems ?? $plat.absolute(@paths[0], $plat.get-cwd.Str).Str
                                     !! $plat.get-cwd.Str;
        unless $plat.is-dir($base) {
            if $plat.exists($base) {
                my $p = Path.new(str => $base);
                return ($text ?? $base !! [$p,], ok());
            }
            $ctx<executor>.note("rakuish: ls: no such path: {$base}");
            return (Nil, bad());
        }

        # §7.4：目录列举只能经 Platform，不在内建里 $base.IO.dir
        my $entries = catch(sub { $plat.list-dir($base) });
        return (Nil, bad()) unless $entries.ok;

        my @items = @($entries.value).map({ Path.new(str => $_.Str) }).List;

        if $text {
            return (@items.map({ .basename }).join("\n"), ok());
        }
        (@items.List, ok());
    }
}

# ── mkdir / rm / mv / cp ──────────────────────────────────────────
class Mkdir does Builtin is export {
    method name(--> Str) { 'mkdir' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        unless @a.elems {
            $ctx<executor>.note("rakuish: mkdir: missing operand");
            return (Nil, bad());
        }
        for @a -> $p {
            my $target = $plat.normalize($plat.absolute($p, $plat.get-cwd.Str).Str);
            my $r = catch(sub { $plat.mkdir($target.Str) });
            unless $r.ok {
                $ctx<executor>.note("rakuish: mkdir: {$target.Str}: {$r.message}");
                return (Nil, bad());
            }
        }
        (Nil, ok());
    }
}

class Rm does Builtin is export {
    method name(--> Str) { 'rm' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        my Bool $force = False;
        my Bool $recursive = False;
        my @targets;
        for @a -> $item {
            if $item eq '-f' { $force = True; next }
            if $item eq '-r' | '-rf' | '-fr' { $recursive = True; next }
            @targets.push($item);
        }
        unless @targets.elems {
            $ctx<executor>.note("rakuish: rm: missing operand");
            return (Nil, bad());
        }
        for @targets -> $p {
            my $abs = $plat.absolute($p, $plat.get-cwd.Str).Str;
            unless $plat.exists($abs) {
                next if $force;
                $ctx<executor>.note("rakuish: rm: no such file: {$abs}");
                return (Nil, bad());
            }
            my $r = catch(sub {
                if $plat.is-dir($abs) {
                    die "is a directory (use -r)" unless $recursive;
                    self.remove-tree($plat, $abs);
                } else {
                    $plat.remove-file($abs);
                }
            });
            unless $r.ok {
                $ctx<executor>.note("rakuish: rm: {$abs}: {$r.message}");
                return (Nil, bad());
            }
        }
        (Nil, ok());
    }

    method remove-tree($plat, Str $dir) {
        my $entries = catch(sub { $plat.list-dir($dir) });
        return unless $entries.ok;
        for @($entries.value) -> $io {
            if $io.d { self.remove-tree($plat, $io.Str) }
            else { $plat.remove-file($io.Str) }
        }
        $plat.remove-dir($dir);
    }
}

class Mv does Builtin is export {
    method name(--> Str) { 'mv' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        unless @a.elems >= 2 {
            $ctx<executor>.note("rakuish: mv: need source and destination");
            return (Nil, bad());
        }
        my Str $src = $plat.absolute(@a[0], $plat.get-cwd.Str).Str;
        my Str $dst = $plat.absolute(@a[1], $plat.get-cwd.Str).Str;
        my $r = catch(sub { $plat.rename($src, $dst) });
        unless $r.ok {
            $ctx<executor>.note("rakuish: mv: {$r.message}");
            return (Nil, bad());
        }
        (Nil, ok());
    }
}

class Cp does Builtin is export {
    method name(--> Str) { 'cp' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        unless @a.elems >= 2 {
            $ctx<executor>.note("rakuish: cp: need source and destination");
            return (Nil, bad());
        }
        my Str $src = $plat.absolute(@a[0], $plat.get-cwd.Str).Str;
        my Str $dst = $plat.absolute(@a[1], $plat.get-cwd.Str).Str;
        my $r = catch(sub { $plat.copy($src, $dst) });
        unless $r.ok {
            $ctx<executor>.note("rakuish: cp: {$r.message}");
            return (Nil, bad());
        }
        (Nil, ok());
    }
}

# ── alias ─────────────────────────────────────────────────────────
class Alias does Builtin is export {
    method name(--> Str) { 'alias' }
    method call(Hash $ctx, @args --> List) {
        my $ex = $ctx<executor>;
        my @a = resolve-args($ctx, @args);
        return ($ex.alias, ok()) unless @a.elems;
        for @a -> $item {
            my Int $eq = $item.index('=');
            next unless $eq.defined;
            $ex.alias{$item.substr(0, $eq)} = $item.substr($eq + 1);
        }
        (Nil, ok());
    }
}

# ── source ────────────────────────────────────────────────────────
class Source does Builtin is export {
    method name(--> Str) { 'source' }
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        unless @a.elems {
            $ctx<executor>.note("rakuish: source: missing file");
            return (Nil, bad());
        }
        my Str $path = $plat.absolute(@a[0], $plat.get-cwd.Str).Str;
        unless $plat.exists($path) {
            $ctx<executor>.note("rakuish: source: no such file: {$path}");
            return (Nil, bad());
        }
        my Str $code = $plat.read-file($path);
        my $r = catch(sub {
            require Rakuish::Parser;
            my $cl = Rakuish::Parser::parse-ast($code);
            $ctx<executor>.run($cl);
        });
        unless $r.ok {
            $ctx<executor>.note("rakuish: source: {$r.message}");
            return (Nil, bad());
        }
        (Nil, $r.value // ok());
    }
}

# ── 注册入口 ──────────────────────────────────────────────────────
our sub core-builtins(--> Hash) is export {
    my %b;
    for (Cd, Pwd, EnvCmd, Export, Echo, Test, TestBracket, Read, ExitCmd, Which, Ls,
         Mkdir, Rm, Mv, Cp, Alias, Source) -> $klass {
        my $inst = $klass.new;
        %b{$inst.name} = $inst;
    }
    %b;
}
