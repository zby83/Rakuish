unit module Rakuish::Engine::Builtin::extra;

# ══════════════════════════════════════════════════════════════════
# 其余内建命令（设计文档 §7.2 清单之外，按 §14 单独成文件归档）
# ══════════════════════════════════════════════════════════════════
# `[` 是 test 的别名；read/alias/source 与 mkdir/rm/mv/cp 属于"必须有但文档
# 没单列文件"的一类，集中放这里，避免 Engine/Builtin/ 下出现 20 个碎文件。
# 边界同其他内建：不直接读 %*ENV / chdir / spawn（§7.4）。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Engine::Builtin::test;   # TestBracket 是 test 的别名子类
use Rakuish::Platform;
use Rakuish::Control;

class TestBracket is Rakuish::Engine::Builtin::test::Test is export {
    method name(--> Str) { '[' }
}

class Read does Command is export {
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

class Mkdir does Command is export {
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

class Rm does Command is export {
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
                # 顶层目标若本身是符号链接，一律只删链接，不递归进去
                my $is-link = $plat.stat($abs).is-symlink
                           || ($abs.IO.l ?? True !! False);
                if $is-link {
                    $plat.remove-file($abs);
                }
                elsif $plat.is-dir($abs) {
                    die "is a directory (use -r)" unless $recursive;
                    self.remove-tree($plat, $abs);
                }
                else {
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
            my Str $path = $io.Str;
            # 符号链接只 unlink 链接本体，绝不跟进去递归 —— 否则 rm -r 能删到
            # 链接指向的目录树，链在 / 上就是删全盘。
            # 注意 Platform::stat 的 is-symlink 在通用后端目前恒 False
            # （见 REVIEW-2026-11-09 3.1），故这里用 `:l` 补一道真实判定。
            my $is-link = $plat.stat($path).is-symlink
                       || ($path.IO.l ?? True !! False);
            if $is-link { $plat.remove-file($path) }
            elsif $plat.is-dir($path) { self.remove-tree($plat, $path) }
            else { $plat.remove-file($path) }
        }
        $plat.remove-dir($dir);
    }
}

class Mv does Command is export {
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

class Cp does Command is export {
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

class Alias does Command is export {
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

class Source does Command is export {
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
