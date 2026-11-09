unit module Rakuish::Engine::Builtin::Support;

# ══════════════════════════════════════════════════════════════════
# 内建命令共用小工具（设计文档 §7）
# ══════════════════════════════════════════════════════════════════
# 原先是散在 Builtin::Core / Builtin::Objects 里的私有 sub，拆文件后收拢一处。
# 刻意**不** use Rakuish::Engine（会与 Engine/Builtin 命名空间互相引），只依赖
# Platform + Control，保证任何内建模块都能安全加载。

use Rakuish::Platform;
use Rakuish::Control;

our sub ok(--> ExitStatus) is export  { ExitStatus.new(:exit-code(EXIT-OK)) }
our sub bad(--> ExitStatus) is export { ExitStatus.new(:exit-code(EXIT-FAIL)) }

our sub plat-of(Hash $ctx) is export { $ctx<plat> }

# @args 是未 Str 化的 Word 列表（§7.1）：内建自己决定何时展开、
# 是否保留 opaque（块参数）原样 —— 统一走 executor.resolve。
our sub resolve-args(Hash $ctx, @args --> List) is export {
    my $ex = $ctx<executor>;
    @args.map({ $ex.defined ?? $ex.resolve($_) !! $_.Str }).List;
}

# Nil 安全的所有者比较（§7.3 的 test-uid 原型）：
# 先用 .defined 判空，缺失即 False —— 业务代码里不出现 $*DISTRO.is-win。
our sub test-id($stat, Str $want, Str $field --> Bool) is export {
    my $have = $field eq 'uid' ?? $stat.uid !! $stat.gid;
    return False unless $have.defined;
    return False unless $want ~~ /^ \d+ $/;
    $have == $want.Int;
}

# 管道输入的统一取件规则（SPEC P-102 / P-103）：
#   对象 → 原样（内存直传）
#   文本 → 按行切成 Str 列表（文本管道的天然粒度就是"行"）
our sub input-items($in --> List) is export {
    return ().List unless $in.defined;
    return $in.List if $in ~~ Positional;
    return $in.Str.lines.List if $in ~~ Str;
    ($in,).List;
}

our sub field-of($item, Str $field) is export {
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

our sub unit-factor(Str $u --> Int) is export {
    given $u.lc {
        when 'k' | 'kb' { 1024 }
        when 'm' | 'mb' { 1024 * 1024 }
        when 'g' | 'gb' { 1024 * 1024 * 1024 }
        when 't' | 'tb' { 1024 * 1024 * 1024 * 1024 }
        default { 1 }
    }
}

our sub as-number($v --> Numeric) is export {
    return $v if $v ~~ Numeric;
    my Str $s = $v.Str.trim;
    if $s ~~ /^ (\d+ ('.' \d+)?) \s* (kb|mb|gb|tb|k|m|g|t)? $/ {
        my Numeric $n = $0.Str.Numeric;
        my Str $u = $1.defined ?? $1.Str !! '';
        return $n * unit-factor($u);
    }
    $s.Numeric;
}

# 排序键：数值按数值、文本按字典序，两类不互相穿越
# （否则文本字段会炸 Numeric 转换）。
our sub sort-key($v) is export {
    return (2, 0e0, '') unless $v.defined;
    my Str $s = ($v ~~ Str ?? $v !! $v.Str).trim;
    return (0, as-number($s), '') if $s ~~ /^ ['-']? \d+ ('.' \d+)? \s* (kb|mb|gb|tb|k|m|g|t)? $/;
    (1, 0e0, $s);
}

our sub compare($item, Str $field, Str $op, Str $raw-right --> Bool) is export {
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
    # 文本比较一律**字面量**，不是正则。
    #   · `=~` / `!~`：包含 / 不包含（原来 `~~ /$right/` 也是字面插值，等价，
    #     只是把行为写明白；别再往这里塞正则 —— `^[.]` 那种写法会被当字面）。
    #   · `^=` / `!^=`：以…开头 / 不以…开头（跳过隐藏项就靠这个：
    #     `ls | where name !^= '.'`，不用为 `.` 的转义操心）。
    #   · `$=` / `!$=`：以…结尾。
    given $op {
        when '!='  { $ls ne $right }
        when '='   { $ls eq $right }
        when '=~'  { $ls.contains($right) }
        when '!~'  { !$ls.contains($right) }
        when '^='  { $ls.starts-with($right) }
        when '!^=' { !$ls.starts-with($right) }
        when '$='  { $ls.ends-with($right) }
        when '!$=' { !$ls.ends-with($right) }
        default    { $ls eq $right }
    }
}
