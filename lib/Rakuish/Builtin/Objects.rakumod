unit module Rakuish::Builtin::Objects;

use Rakuish::Platform;
use Rakuish::Control;
use Rakuish::Executor;

# ══════════════════════════════════════════════════════════════════
# 对象管道内建：where / select / sort（设计文档 §7.2、§6.4）
# ══════════════════════════════════════════════════════════════════
#
# 这一组是 v0.2 的差异化卖点：`! ls | where { .size > 1mb } | select name`
# 全程不落地文本，不解析列宽，也就不存在"猜分隔符"的历史包袱。

sub ok(--> ExitStatus) { ExitStatus.new(:exit-code(EXIT-OK)) }
sub bad(--> ExitStatus) { ExitStatus.new(:exit-code(EXIT-FAIL)) }

# 管道输入的统一取件规则（SPEC §4 S-402 / S-404）：
#   对象 → 原样（内存直传）
#   文本 → 按行切成 Str 列表（文本管道的天然粒度就是"行"）
# 这样 where/select/sort 既能吃对象流，也能吃 `echo … |` 来的字节流。
sub input-items($in --> List) {
    return ().List unless $in.defined;
    return $in.List if $in ~~ Positional;
    return $in.Str.lines.List if $in ~~ Str;
    ($in,).List;
}

sub resolve-args(Hash $ctx, @args --> List) {
    my $ex = $ctx<executor>;
    @args.map({ $ex.defined ?? $ex.resolve($_) !! $_.Str }).List;
}

sub field-of($item, Str $field) {
    if $item ~~ Associative {
        return $item{$field} if $item{$field}:exists;
        return $item{$field.uc} if $item{$field.uc}:exists;
    }
    my $m = try { $item.^lookup($field) };
    return $item."{$field}"() if $m.defined;

    if $field eq 'name' {
        my $s = $item ~~ Str ?? $item !! $item.Str;
        return $s.IO.basename;
    }
    Nil;
}

sub unit-factor(Str $u --> Int) {
    given $u.lc {
        when 'k' | 'kb' { 1024 }
        when 'm' | 'mb' { 1024 * 1024 }
        when 'g' | 'gb' { 1024 * 1024 * 1024 }
        when 't' | 'tb' { 1024 * 1024 * 1024 * 1024 }
        default { 1 }
    }
}

sub as-number($v --> Numeric) {
    return $v if $v ~~ Numeric;
    my Str $s = $v.Str.trim;
    if $s ~~ /^ (\d+ ('.' \d+)?) \s* (kb|mb|gb|tb|k|m|g|t)? $/ {
        my Numeric $n = $0.Str.Numeric;
        my Str $u = $1.defined ?? $1.Str !! '';
        return $n * unit-factor($u);
    }
    $s.Numeric;
}

# 排序键：数值按数值、文本按字典序，两类不互相穿越（否则文本字段会炸 Numeric 转换）。
sub sort-key($v) {
    return (2, 0e0, '') unless $v.defined;
    my Str $s = ($v ~~ Str ?? $v !! $v.Str).trim;
    return (0, as-number($s), '') if $s ~~ /^ ['-']? \d+ ('.' \d+)? \s* (kb|mb|gb|tb|k|m|g|t)? $/;
    (1, 0e0, $s);
}

sub compare($item, Str $field, Str $op, Str $raw-right --> Bool) {
    my $left = field-of($item, $field);
    # 字段缺失策略：一律按 False，不崩（§7.3）
    return False unless $left.defined;

    my Str $right = $raw-right.trim;
    $right .= subst(/^ ['"' | "'"] /, '');
    $right .= subst(/ ['"' | "'"] $/, '');

    my Bool $numeric = ($left ~~ Numeric)
        || $right ~~ /^ ['-']? \d+ ('.' \d+)? \s* (kb|mb|gb|tb|k|m|g|t)? $/;

    if $numeric {
        my $l = as-number($left);
        my $r = as-number($right);
        given $op {
            when '>'  { return $l > $r }
            when '<'  { return $l < $r }
            when '>=' { return $l >= $r }
            when '<=' { return $l <= $r }
            when '==' { return $l == $r }
            when '!=' { return $l != $r }
            default   { return $l == $r }
        }
    }

    my Str $ls = $left.Str;
    given $op {
        when '!=' { $ls ne $right }
        when '=~' { $ls ~~ /$right/ ?? True !! False }
        default   { $ls eq $right }
    }
}

# ── where ─────────────────────────────────────────────────────────
class Where does Builtin is export {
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

# ── select ────────────────────────────────────────────────────────
class Select does Builtin is export {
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

# ── sort ──────────────────────────────────────────────────────────
class Sort does Builtin is export {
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

our sub object-builtins(--> Hash) is export {
    my %b;
    for (Where, Select, Sort) -> $klass {
        my $inst = $klass.new;
        %b{$inst.name} = $inst;
    }
    %b;
}
