unit module Rakuish::Engine::Builtin::cd;

# 包名用小写，与文件名（设计文档 §14 的 cd.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# cd 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Cd does Command is export {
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
