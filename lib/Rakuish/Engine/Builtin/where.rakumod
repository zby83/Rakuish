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
        if $expr ~~ /^ \.? (<[\w\-]>+) \s* ('>='|'<='|'!^='|'!$='|'=='|'!='|'!~'|'^='|'$='|'=~'|'>'|'<'|'=') \s* (.+?) $/ {
            my Str $field = $0.Str;
            my Str $op    = $1.Str;
            my Str $rhs   = $2.Str;

            # `!~~` / `~~`（Raku 智能匹配）、`==` 后面又跟运算符…… 这类写法会被
            # 上面的正则切歪：`!~~` 被读成 `!~` + 值 `~ /.../`，于是「不包含」
            # 恒为真、整列全过 —— 又是「不报错也不生效」。右边以运算符字符开头
            # 就直接判为不认识，别猜。
            if $rhs.starts-with('~') || $rhs.starts-with('=') {
                $ctx<executor>.note(
                    "rakuish: where: unsupported operator: {$op}{$rhs}"
                    ~ "（文本比较用 =~ / !~ / ^= / !^= / \$= / !\$=，不是 Raku 的 ~~）");
                return (Nil, ExitStatus.new(:exit-code(EXIT-SYNTAX)));
            }

            for @items -> $item {
                @kept.push($item) if compare($item, $field, $op, $rhs);
            }
        } else {
            # 裸字段：真值过滤
            # ⚠ `$v.truthy` 只在 Bool 上存在；size/mtime 这类字段是 Int，
            #   直接调会炸 `No such method 'truthy' for invocant of type 'Int'`
            #   （实测：`ls | where size` 就这么崩过）。统一走 Bool 上下文。
            my Str $field = $expr.subst(/^ \.? /, '');

            # 也不是裸字段（多半是花括号闭包 `{ .basename !~~ ... }` 或写错）：
            # 那就**明说不支持**。以前这里会静默放行/静默清空 ——
            # 文档写着 `where { ... }` 能过滤隐藏项，实测一个都没滤掉，
            # 这种「不报错也不生效」比报错更坏。
            my $probe = @items.elems ?? field-of(@items[0], $field) !! Nil;
            unless $probe.defined {
                $ctx<executor>.note(
                    "rakuish: where: unsupported predicate: {$expr}"
                    ~ "（写法是 <字段> <运算符> <值>，如：name !^= '.'）");
                return (Nil, ExitStatus.new(:exit-code(EXIT-SYNTAX)));
            }

            for @items -> $item {
                my $v = field-of($item, $field);
                @kept.push($item) if $v.defined && $v.Bool;
            }
        }
        (@kept.List, ok());
    }
}
