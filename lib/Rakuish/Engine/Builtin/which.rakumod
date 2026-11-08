unit module Rakuish::Engine::Builtin::which;

# 包名用小写，与文件名（设计文档 §14 的 which.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# which 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Which does Command is export {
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
