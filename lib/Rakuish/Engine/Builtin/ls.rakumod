unit module Rakuish::Engine::Builtin::ls;

# 包名用小写，与文件名（设计文档 §14 的 ls.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# ls 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Ls does Command is export {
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
