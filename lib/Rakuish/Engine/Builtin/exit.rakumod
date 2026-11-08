unit module Rakuish::Engine::Builtin::exit;

# 包名用小写，与文件名（设计文档 §14 的 exit.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# exit 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class ExitCmd does Command is export {
    method name(--> Str) { 'exit' }
    method call(Hash $ctx, @args --> List) {
        my @a = resolve-args($ctx, @args);
        my Int $code = @a.elems && @a[0] ~~ /^'-'?\d+$/ ?? @a[0].Int !! 0;
        X::Rakuish::Control::Exit.new(:$code).throw;
        (Nil, ok());
    }
}
