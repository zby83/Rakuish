unit module Rakuish::Engine::Builtin::sort;

# 包名用小写，与文件名（设计文档 §14 的 sort.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# sort 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Sort does Command is export {
    method name(--> Str) { 'sort' }

    method call(Hash $ctx, @args --> List) {
        my @items = input-items($ctx<input>);
        unless @items.elems {
            return ((), ok());
        }
        my @raw = resolve-args($ctx, @args);
        my Bool $reverse = False;
        my Str $field = '';
        for @raw -> $a {
            if $a eq '-r' | '--reverse' { $reverse = True; next }
            $field = $a;
        }

        my @sorted = $field.chars
            ?? @items.sort({ sort-key(field-of($_, $field)) })
            !! @items.sort({ $_.defined ?? $_.Str !! '' });

        @sorted = @sorted.reverse if $reverse;
        (@sorted.List, ok());
    }
}
