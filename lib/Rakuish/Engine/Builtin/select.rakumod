unit module Rakuish::Engine::Builtin::select;

# 包名用小写，与文件名（设计文档 §14 的 select.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# select 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Select does Command is export {
    method name(--> Str) { 'select' }

    method call(Hash $ctx, @args --> List) {
        my @items = input-items($ctx<input>);
        unless @items.elems {
            return ((), ok());
        }
        my @fields = resolve-args($ctx, @args);
        return (@items.List, ok()) unless @fields.elems;

        my @out;
        for @items -> $item {
            my %row;
            for @fields -> $f {
                my $v = field-of($item, $f);
                %row{$f} = $v.defined ?? ($v ~~ Str ?? $v !! $v.Str) !! Nil;
            }
            @out.push(%row);
        }
        (@out.List, ok());
    }
}
