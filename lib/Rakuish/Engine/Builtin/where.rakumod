unit module Rakuish::Engine::Builtin::where;

# 包名用小写，与文件名（设计文档 §14 的 where.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# where 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Where does Command is export {
    method name(--> Str) { 'where' }

    method call(Hash $ctx, @args --> List) {
        my @items = input-items($ctx<input>);
        unless @items.elems {
            return ((), ok());
        }
        my @raw = resolve-args($ctx, @args);
        my Str $expr = @raw.join(' ').trim;
        $expr .= subst(/^ '{' /, '');
        $expr .= subst(/ '}' $/, '');
        $expr .= trim;

        my @kept;
        if $expr ~~ /^ \.? (<[\w\-]>+) \s* ('>='|'<='|'=='|'!='|'=~'|'>'|'<') \s* (.+?) $/ {
            my Str $field = $0.Str;
            my Str $op    = $1.Str;
            my Str $rhs   = $2.Str;
            for @items -> $item {
                @kept.push($item) if compare($item, $field, $op, $rhs);
            }
        } else {
            # 裸字段：真值过滤
            my Str $field = $expr.subst(/^ \.? /, '');
            for @items -> $item {
                my $v = field-of($item, $field);
                @kept.push($item) if $v.defined && $v.truthy;
            }
        }
        (@kept.List, ok());
    }
}
