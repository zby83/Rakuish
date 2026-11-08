unit module Rakuish::Text;

# ==================================================================
# 纯文本工具（无会话状态依赖，0.27.2 从 Rakuish::Loop 迁出）
# ==================================================================
#
# 这些东西只做字符串 / 行数组的纯计算：编辑距离、去引号、括号扫描。
# 谁都可以 use，不存在反向依赖 REPL::Loop 的问题。

our sub levenshtein(Str $s, Str $t --> Int) is export {
    return $s.chars if $t.chars == 0;
    return $t.chars if $s.chars == 0;
    return levenshtein($s.substr(1), $t.substr(1)) if $s.substr(0, 1) eq $t.substr(0, 1);
    min(
        levenshtein($s,       $t.substr(1)) + 1,
        levenshtein($s.substr(1), $t)       + 1,
        levenshtein($s.substr(1), $t.substr(1)) + 1,
    )
}


our sub strip-string-quotes(Str $s --> Str) is export {
    my $t = $s.trim;
    if $t.chars >= 2 {
        my $first = $t.substr(0, 1);
        my $last  = $t.substr(*-1, 1);
        if ($first eq chr(34) || $first eq chr(39)) && $first eq $last {
            return $t.substr(1, $t.chars - 2);
        }
    }
    return $t;
}

our sub scan-braces(Str $line --> List) is export {
    my $net = 0; my $opened = False;
    my $in-s = False; my $in-d = False; my $in-t = False; my $esc = False;
    my $SQ = chr(39); my $DQ = chr(34); my $BT = chr(96); my $BS = chr(92);
    for $line.comb -> Str $c {
        if $esc { $esc = False; next; }
        if $c eq $BS && !$in-s { $esc = True; next; }
        if $c eq $SQ && !$in-d && !$in-t { $in-s = !$in-s; next; }
        if $c eq $DQ && !$in-s && !$in-t { $in-d = !$in-d; next; }
        if $c eq $BT && !$in-s && !$in-d { $in-t = !$in-t; next; }
        next if $in-s || $in-d || $in-t;
        if $c eq '#' { last; }
        if $c eq '{' { $net++; $opened = True; }
        elsif $c eq '}' { $net--; }
    }
    ($net, $opened).List
}
