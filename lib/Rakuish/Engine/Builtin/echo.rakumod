unit module Rakuish::Engine::Builtin::echo;

# 包名用小写，与文件名（设计文档 §14 的 echo.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# echo 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Echo does Command is export {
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
