unit module Rakuish::Engine::Builtin::export;

# 包名用小写，与文件名（设计文档 §14 的 export.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# export 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Export does Command is export {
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
