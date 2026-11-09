unit module Rakuish::Parser::Lexer;

use Rakuish::Parser::AST;
use Rakuish::Control;

# ── Lexer（设计文档 §5.2 / §5.4）─────────────────────────────────────
#
# 显式状态机（NORMAL / SQUOTE / DQUOTE / BRACE），不用正则扫 —— 引号嵌套、
# 最长匹配、反斜杠保留这三件事用正则做一定会错。
#
# 与设计文档的一处补强：Token 除 Str value 外额外携带 `parts`（WordPart 列表），
# 这样 `"a$b c"` 这种混合词在词法阶段就拆好，Parser 不需要再猜。

class Token is export {
    has Str  $.type   = 'eof';   # word|pipe|and|or|semi|redir-*|eof
    has Str  $.value  = '';
    has Int  $.line   = 1;
    has Int  $.col    = 1;
    has Bool $.quoted = False;   # 是否处于引号上下文（影响 glob）
    has List $.parts  = ();
    has Bool $.opaque = False;   # 花括号组
}

# §5.4 最长匹配顺序：必须先长后短，否则 &> 会被拆成 & + >
my constant META = ('&&', '||', '2>>', '2>', '&>', '>>', '>', '<', '|', ';');

sub syntax-error(Str $src, Int $line, Int $col, Str $reason) {
    X::Rakuish::Syntax.new(:source($src), :line($line), :col($col), :reason($reason)).throw;
}

sub unsupported(Str $src, Int $line, Int $col, Str $construct, Str $hint = '') {
    X::Rakuish::Unsupported.new(
        :source($src), :line($line), :col($col), :construct($construct), :hint($hint)
    ).throw;
}

our sub lex(Str $src --> List) is export {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Int $i = 0;
    my Int $line = 1;
    my Int $col  = 1;

    my @tokens;
    my @parts = ();
    my Bool $in-word = False;
    my Bool $quoted  = False;
    my Bool $opaque  = False;
    my Int  $wline = 1;
    my Int  $wcol  = 1;
    my Str  $state = 'NORMAL';
    my Int  $depth = 0;
    my Str  $brace-buf = '';
    my Bool $cmd-start = True;

    # ── 读一个变量（$name / $ENV{KEY}）──
    # 返回消耗的字符数；0 表示不是变量（调用方当字面 $ 处理）。
    # ── 特殊参数：$? / $$ / $0（设计文档 §4.4）──
    # 只认这三个；`$1`..`$9` 没有位置参数概念（shell 模式不接参数），
    # 当普通字面量处理，免得用户误以为拿到了什么。
    my constant SPECIALS = %( '?' => 'status', '$' => 'pid', '0' => 'name' );

    sub read-special(Int $at --> Int) {
        return 0 if $at + 1 >= $n;
        my Str $c1 = @ch[$at + 1];
        return 0 unless SPECIALS{$c1}:exists;
        start-word($line, $col);
        @parts.push: SpecialPart.new(:tag(SPECIALS{$c1}));
        2;
    }

    sub read-var(Int $at, Bool $tolerant --> Int) {
        my Int $j = $at + 1;
        return 0 if $j >= $n;
        my Str $nx = @ch[$j];
        return 0 unless $nx ~~ /^<[A..Z a..z _]>/;

        my Str $name = '';
        while $j < $n && (@ch[$j] ~~ /^<[A..Z a..z 0..9 _]>/ || @ch[$j] eq '-') {
            $name ~= @ch[$j];
            $j++;
        }

        # $ENV{KEY}
        if $name eq 'ENV' && $j < $n && @ch[$j] eq '{' {
            my Int $k = $j + 1;
            my Str $key = '';
            while $k < $n && @ch[$k] ne '}' { $key ~= @ch[$k]; $k++ }
            syntax-error($src, $line, $col, 'unterminated $ENV{ }') if $k >= $n;
            start-word($line, $col);
            @parts.push: VarPart.new(:env-key($key), :tolerant($tolerant));
            return ($k + 1) - $at;
        }

        start-word($line, $col);
        @parts.push: VarPart.new(:name($name), :tolerant($tolerant));
        $j - $at;
    }

    sub start-word(Int $l, Int $c) {
        return if $in-word;
        $in-word = True;
        $quoted  = False;
        $opaque  = False;
        $wline = $l;
        $wcol  = $c;
    }

    sub add-lit(Str $text, Int $l, Int $c) {
        start-word($l, $c);
        if @parts.elems && @parts.tail.isa(LiteralPart) {
            @parts[@parts.elems - 1] = LiteralPart.new(:text(@parts.tail.text ~ $text));
        } else {
            @parts.push: LiteralPart.new(:text($text));
        }
    }

    sub flush-word() {
        if $in-word {
            my Str $lit = @parts.map({ $_.isa(LiteralPart) ?? .text !! '' }).join;
            @tokens.push: Token.new(
                :type<word>, :value($lit), :line($wline), :col($wcol),
                :quoted($quoted), :parts(@parts.List), :opaque($opaque),
            );
            $cmd-start = False;
        }
        @parts = ();
        $in-word = False;
        $quoted  = False;
        $opaque  = False;
    }

    sub emit(Str $type, Str $value, Int $l, Int $c) {
        flush-word();
        @tokens.push: Token.new(:type($type), :value($value), :line($l), :col($c));
        $cmd-start = so $type eq 'pipe' | 'semi' | 'and' | 'or';
    }

    while $i < $n {
        my Str $c  = @ch[$i];
        my Int $cl = $line;
        my Int $cc = $col;

        # ── 单引号：完全字面 ──
        if $state eq 'SQUOTE' {
            if $c eq "'" { $state = 'NORMAL'; $i++; $col++; next }
            add-lit($c, $cl, $cc);
            if $c eq "\n" { $line++; $col = 1 } else { $col++ }
            $i++;
            next;
        }

        # ── 双引号：只认 \" \$ \\ 三种转义 ──
        if $state eq 'DQUOTE' {
            if $c eq '"' { $state = 'NORMAL'; $i++; $col++; next }
            if $c eq '\\' {
                my Str $nx = ($i + 1 < $n) ?? @ch[$i + 1] !! '';
                if $nx eq '"' | '$' | '\\' {
                    add-lit($nx, $cl, $cc);
                    $i += 2; $col += 2;
                    next;
                }
                add-lit('\\', $cl, $cc);
                $i++; $col++;
                next;
            }
            if $c eq '$' {
                my Int $sp = read-special($i);
                if $sp > 0 { $col += $sp; $i += $sp; next }
                my Int $used = read-var($i, True);
                if $used > 0 { $col += $used; $i += $used; next }
            }
            add-lit($c, $cl, $cc);
            if $c eq "\n" { $line++; $col = 1 } else { $col++ }
            $i++;
            next;
        }

        # ── 花括号组：整段当字面量（where { .size > 1024 }）──
        if $state eq 'BRACE' {
            if $c eq '{' { $depth++; $brace-buf ~= $c; $i++; $col++; next }
            if $c eq '}' {
                $depth--;
                if $depth == 0 {
                    add-lit($brace-buf, $wline, $wcol);
                    $opaque = True;
                    $quoted = True;
                    $brace-buf = '';
                    $state = 'NORMAL';
                    $i++; $col++;
                    next;
                }
                $brace-buf ~= $c; $i++; $col++; next;
            }
            if $c eq "\n" { $brace-buf ~= $c; $line++; $col = 1; $i++; next }
            $brace-buf ~= $c; $i++; $col++; next;
        }

        # ── NORMAL ──
        if $c eq "\n" { flush-word(); $i++; $line++; $col = 1; next }
        if $c eq ' ' | "\t" | "\r" { flush-word(); $i++; $col++; next }

        # 注释：# 到行尾
        if $c eq '#' { while $i < $n && @ch[$i] ne "\n" { $i++ }; $col++; next }

        # 反斜杠：仅 "\ " 有转义意义，其余原样保留（Windows 路径靠这条）
        if $c eq '\\' {
            my Str $nx = ($i + 1 < $n) ?? @ch[$i + 1] !! '';
            if $nx eq "\n" { $i += 2; $line++; $col = 1; next }
            if $nx eq ' ' { add-lit(' ', $cl, $cc); $i += 2; $col += 2; next }
            add-lit('\\', $cl, $cc); $i++; $col++; next;
        }

        if $c eq "'" { start-word($cl, $cc); $quoted = True; $state = 'SQUOTE'; $i++; $col++; next }
        if $c eq '"' { start-word($cl, $cc); $quoted = True; $state = 'DQUOTE'; $i++; $col++; next }

        if $c eq '{' {
            unsupported($src, $cl, $cc, 'compound command { }', '改写成 Raku 块或单条命令')
                if $cmd-start;
            start-word($cl, $cc);
            $state = 'BRACE';
            $depth = 1;
            $brace-buf = '';
            $i++; $col++;
            next;
        }
        if $c eq '}' {
            unsupported($src, $cl, $cc, 'unbalanced }') if $cmd-start;
            add-lit($c, $cl, $cc); $i++; $col++; next;
        }

        # `[[ ... ]]` 是 bash 的条件表达式，SPEC §9 明确不支持；
        # 单个 `[` 仍是 test 的别名，不能误伤，所以只在命令起始位置看紧跟的第二个 `[`
        if $c eq '[' && ($i + 1 < $n) && @ch[$i + 1] eq '[' && $cmd-start {
            unsupported($src, $cl, $cc, 'conditional expression [[ ]]', '用 test / [ ... ]')
        }

        if $c eq '(' { unsupported($src, $cl, $cc, "subshell '( )'") }
        if $c eq ')' { unsupported($src, $cl, $cc, "subshell '( )'") }

        if $c eq '$' {
            my Str $nx = ($i + 1 < $n) ?? @ch[$i + 1] !! '';
            if $nx eq '(' { unsupported($src, $cl, $cc, 'command substitution $( )') }
            if $nx eq '{' { unsupported($src, $cl, $cc, 'parameter expansion ${ }') }
            my Int $sp = read-special($i);
            if $sp > 0 { $col += $sp; $i += $sp; next }
            my Int $used = read-var($i, $state eq 'DQUOTE');
            if $used > 0 { $col += $used; $i += $used; next }
            add-lit('$', $cl, $cc); $i++; $col++; next;
        }

        # here-doc / here-string：必须在 `<` 的重定向匹配之前拦下来，
        # 否则 `<<EOF` 会被读成一个普通的 redir-in，报成"缺重定向目标"（误导性错误）。
        if $c eq '<' && ($i + 1 < $n) && @ch[$i + 1] eq '<' {
            unsupported($src, $cl, $cc, 'here-doc / here-string');
        }

        # 元字符：最长匹配
        my Str $hit = '';
        for META -> $m {
            my Int $len = $m.chars;
            next if $i + $len > $n;
            my Str $slice = @ch[$i ..^ $i + $len].join;
            if $slice eq $m { $hit = $m; last }
        }

        # `2>` / `2>>` 只在词边界才是 stderr 重定向（bash 语义）
        if $hit eq '2>' | '2>>' {
            $hit = '' unless !$in-word;
        }

        if $hit.chars {
            my Str $type = do given $hit {
                when '&&'  { 'and' }
                when '||'  { 'or' }
                when '|'   { 'pipe' }
                when ';'   { 'semi' }
                when '>'   { 'redir-out' }
                when '>>'  { 'redir-append' }
                when '<'   { 'redir-in' }
                when '2>'  { 'redir-err' }
                when '2>>' { 'redir-err-append' }
                when '&>'  { 'redir-both' }
                default    { 'word' }
            };
            emit($type, $hit, $cl, $cc);
            $i += $hit.chars;
            $col += $hit.chars;
            next;
        }

        if $c eq '<' {
            my Str $nx = ($i + 1 < $n) ?? @ch[$i + 1] !! '';
            unsupported($src, $cl, $cc, 'here-doc / here-string') if $nx eq '<';
        }

        if $c eq '&' {
            my Str $nx = ($i + 1 < $n) ?? @ch[$i + 1] !! '';
            unsupported($src, $cl, $cc, "background '&'") unless $nx eq '\'';
            add-lit('&', $cl, $cc); $i++; $col++; next;
        }

        add-lit($c, $cl, $cc);
        $i++;
        $col++;
    }

    if $state eq 'SQUOTE' { syntax-error($src, $wline, $wcol, 'unterminated single quote') }
    if $state eq 'DQUOTE' { syntax-error($src, $wline, $wcol, 'unterminated double quote') }
    if $state eq 'BRACE'  { syntax-error($src, $wline, $wcol, 'unterminated { block') }

    flush-word();
    @tokens.push: Token.new(:type<eof>, :value(''), :line($line), :col($col));
    @tokens.List;
}
