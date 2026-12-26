unit module Rakuish::REPL::Highlight;

# Rakuish::REPL::Highlight —— 输入行的轻量语法着色（0.74.0 / ADR-0011 §4）。
#
# 纯函数：单行、无状态、不 IO、不解析 AST、不碰 $*OUT。
#
# **唯一硬约束**（ADR-0011 §4.2）：
#   `strip-ansi(highlight-line($s)) eq $s` 必须恒成立。
# 因为行编辑器用 `display-width`（对 buffer 内容算出的显示宽度）定位光标和
# 清屏，而不是用绘制结果。着色只能插入**零宽**转义序列；一旦多出或少掉一个
# 可见字符，输入区就会错位。
#
# 跨行状态（0.97.0 / 1.1.0）：多行续行时，第一行未闭合的引号（`"..."` /
# `q[...]`）、正则字面量（`rx/.../` / `m//` / `s///`）或 heredoc（`q:to/END/`）
# 会让后续行处在「字符串内」——但行编辑器每次只把**当前那一行**交给
# highlight-line。set-continuation() 让 Session 把已提交的续行源码传进来，
# highlight-line 据此算出「进入本行时期待的闭合记号」或「heredoc 终止词」，
# 把本行开头染对色。
# 这是**轻量**跨行：只回答「在哪个引号/正则里、等什么闭合」和「heredoc 体到
# 哪一行结束」，不做完整 Raku 词法器（插值 / pod / q[] 嵌套仍不染，见 MANUAL 边界）。
#
# 依旧刻意不做（不是遗漏）：pod、插值块里的代码着色、正则内的语法高亮
# （整个字面量按字符串色处理）。它们要么需要真正的 Raku 词法器，要么在
# 「每次按键重算一行」的热路径上不值。把半截输入染错色比不染更烦人。
# 边界写进 MANUAL。
use Rakuish::REPL::Chrome;
# 1.33.4 / Phase 3：续行状态改存 Rakuish::REPL::Continuation（Session/Replay 只
# use 它，不再 eager 加载 32KB 的 Highlight）；Highlight 在 highlight-line /
# highlight-source / error-marks 里按需读 continuation-source() 并算
# closing-at-end（按源码缓存）。need 不导入，避免与下面的 set-continuation 重名。
need Rakuish::REPL::Continuation;

my constant S-RESET   = %CLR<reset>;
my constant S-STRING  = %CLR<green>;
my constant S-COMMENT = %CLR<gray>;
my constant S-NUMBER  = %CLR<yellow>;
my constant S-VAR     = %CLR<cyan>;
my constant S-KEYWORD = %CLR{'b-blue'};
my constant S-ERROR   = %CLR<red>;
# 函数 / 类型（1.41.0 / ADR-0096）：来自引擎符号快照的只读副本，按名字查表。
my constant S-FUNC    = %CLR{'b-cyan'};
my constant S-TYPE    = %CLR{'b-green'};

# ── 定界符 / 正则 / heredoc 的记号表（1.1.0）──────────────────────────
# 成对定界符：q[...] / rx{...} 这类。`<` 不在表里——它在 Raku 里同样可以配对，
# 但代码态的 `<...>` 更多是 quote-words，跨行判定放进来会误伤。
my constant %DELIM-CLOSE = '[' => ']', '(' => ')', '{' => '}';
# 正则字面量（quote-like）：单段（rx// m//）与两段（s/// tr///）。
my constant RE-ONE = set <rx m ms mm>;
my constant RE-TWO = set <s S tr TR ss Ss>;
# `/` 前面的裸词若是这些「吃表达式」的关键字，按正则起点处理（`say /re/`）。
# 其余裸词（`total / count`）仍按除法，避免把常用表达式染错。
my constant RE-PREV-KW = set <say put print note warn dd grep first any all none one so not>;

# 关键字表：只收「单独出现时几乎一定是关键字」的词。变量有 $/@/%/& 前缀，
# 走变量分支，不会被这里误伤；`say` / `put` 这类看起来像函数名的也收进来，
# 因为 Raku 里它们确实是关键字（不需要括号）。
my constant KEYWORDS = set <
    my our has sub method class role module grammar package
    use need require import export also is does but
    if else elsif unless with without given when default
    for loop while until repeat return last next redo
    die fail try CATCH CONTROL LEAVE ENTER KEEP UNDO
    say put print note warn dd
    True False Nil Any Mu Str Int Num Rat Bool Array Hash Set Bag Mix
    anon state constant subset enum multi proto only
    and or not so xor eq ne lt gt le ge cmp before after
    take gather lazy eager start await react supply whenever emit
    where of returns handles
>;

# 变量名里可能出现的字符（Raku 的 twigil 与二级 sigil 都在这里）。
# 不含 `(` / `[` / `{`：那三种是「$ 后跟表达式」的写法，不该被吞进变量名。
my constant VAR-CHARS = set <
    a b c d e f g h i j k l m n o p q r s t u v w x y z
    A B C D E F G H I J K L M N O P Q R S T U V W X Y Z
    0 1 2 3 4 5 6 7 8 9 _ - * ! ? ^ . : < > +
>;

my sub seg(Str $s, Str $code --> Str) {
    return $s unless $s.chars && $code.chars;
    $code ~ $s ~ S-RESET;
}

# ── 跨行扫描的公共小工具（1.1.0）─────────────────────────────────────
my sub ws(Str $ch --> Bool) {
    $ch eq ' ' || $ch eq "\t" || $ch eq "\n" || $ch eq "\r";
}

# 下标 $i 之前的非空白字符；行首返回 ''。
my sub prev-sig(@c, Int $i --> Str) {
    my Int $j = $i - 1;
    $j-- while $j >= 0 && ws(@c[$j]);
    $j >= 0 ?? @c[$j] !! '';
}

# 下标 $i 之前的裸词（标识符字符 + '-'），跳过空白。
my sub prev-word(@c, Int $i --> Str) {
    my Int $e = $i - 1;
    $e-- while $e >= 0 && ws(@c[$e]);
    return '' if $e < 0;
    my Int $s = $e;
    $s-- while $s >= 0 && @c[$s] ~~ /^<[A..Z a..z 0..9 _ -]>$/;
    @c[($s + 1) .. $e].join;
}

# 从 $i 开始扫一个定界体：$opener 已消费，返回闭合记号**之后**的下标；
# 扫到结尾仍未闭合返回 -1。$nested 时同种开记号可嵌套（q[...] / rx{...}）。
my sub scan-delim(
    @c,
    Int $i is copy,
    Int $n,
    Str $opener,
    Str $closer,
    Bool $nested,
    --> Int
) {
    my Int $depth = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $ch eq '\\' { $i += 2; next }
        if $nested && $ch eq $opener { $depth++; $i++; next }
        if $ch eq $closer {
            if $depth > 0 { $depth--; $i++; next }
            return $i + 1;
        }
        $i++;
    }
    -1;
}

# `q:to/END/` / `qq:to<END>` 的起点识别（$i 指向 q/Q）。
# 返回 Empty（不是 heredoc）或：
#   active=True：扫到源码结尾还没出现终止行，term 是终止词；
#   active=False：终止行在源码里，next 是终止行之后的下标。
my sub heredoc-at(@c, Int $i, Int $n) {
    return Empty unless @c[$i] eq 'q' || @c[$i] eq 'Q';
    return Empty if $i > 0 && @c[$i - 1] ~~ /^<[A..Z a..z 0..9 _]>$/;
    my Int $j = $i + 1;
    $j++ while $j < $n && @c[$j] eq any('q', 'Q', 'w', 'x');
    return Empty unless $j < $n && @c[$j] eq ':';
    $j++;
    my Str $adv = '';
    while $j < $n && @c[$j] ~~ /^<[A..Z a..z 0..9 ,]>$/ { $adv ~= @c[$j]; $j++ }
    return Empty unless $adv.split(',').first(* eq 'to');
    return Empty if $j >= $n;
    my Str $opener = @c[$j];
    return Empty if ws($opener) || $opener ~~ /^<[A..Z a..z 0..9 _]>$/;
    my Str $closer = %DELIM-CLOSE{$opener} // $opener;
    # 终止词在两个定界符之间，且必须在本行内闭合
    my Int $k = $j + 1;
    my Int $close-at = -1;
    while $k < $n && @c[$k] ne "\n" {
        if @c[$k] eq '\\' { $k += 2; next }
        if @c[$k] eq $closer { $close-at = $k; last }
        $k++;
    }
    return Empty if $close-at < 0;
    my Str $term = @c[($j + 1) ..^ $close-at].join.trim;
    return Empty if $term eq '';
    # 从下一行开始找终止行（允许缩进，Raku 会剥掉公共缩进）
    my Int $p = $close-at + 1;
    $p++ while $p < $n && @c[$p] ne "\n";
    $p++;
    while $p < $n {
        my Int $e = $p;
        $e++ while $e < $n && @c[$e] ne "\n";
        return %( active => False, term => '', next => $e + 1 )
            if @c[$p ..^ $e].join.trim eq $term;
        $p = $e + 1;
    }
    %( active => True, term => $term, next => $n );
}

# `/` 是否处在「表达式起点」——起点才可能是正则，否则是除法。
my sub bare-regex-allowed(@c, Int $i --> Bool) {
    my Str $p = prev-sig(@c, $i);
    return True if $p eq '';
    return True if $p eq any('=', '(', '[', '{', ',', ';', ':', '?', '!',
                             '~', '&', '+', '-', '*', '%', '^');
    RE-PREV-KW{prev-word(@c, $i)} // False;
}

# 识别从 $i 开始的正则字面量。返回 Empty（不是正则）或：
#   已闭合：%( next => 闭合之后的 下标, unclosed => False )
#   未闭合：%( close => 闭合记号, body => 内容起点, next => n,
#             unclosed => True )——交给调用方的引号状态机继续扫。
my sub regex-at(@c, Int $i, Int $n) {
    my Str $ch = @c[$i];
    my Str $op;
    my Int $j = $i;
    if $ch eq '/' {
        return Empty unless bare-regex-allowed(@c, $i);
        $op = '/';
    }
    else {
        return Empty unless $ch ~~ /^<[A..Z a..z]>$/;
        # 词边界：`$s` / `%h<m>` / `$x.m` 里的字母不是正则算子
        return Empty if $i > 0
            && @c[$i - 1] ~~ /^<[A..Z a..z 0..9 _ . $ @ % & < > : -]>$/;
        my Int $e = $i;
        $e++ while $e < $n && @c[$e] ~~ /^<[A..Z a..z]>$/;
        $op = @c[$i ..^ $e].join;
        return Empty unless RE-ONE{$op} || RE-TWO{$op};
        $j = $e;
        # :adverb（:g / :i / :2,4 …）
        if $j < $n && @c[$j] eq ':' {
            my Int $k = $j + 1;
            $k++ while $k < $n && @c[$k] ~~ /^<[A..Z a..z 0..9 ,]>$/;
            return Empty if $k == $j + 1;
            $j = $k;
        }
    }
    return Empty if $j >= $n;
    my Str $opener = @c[$j];
    return Empty if ws($opener) || $opener ~~ /^<[A..Z a..z 0..9 _]>$/;
    my Str $closer = %DELIM-CLOSE{$opener} // $opener;
    my Bool $nested = %DELIM-CLOSE{$opener}:exists;

    my Int $end = scan-delim(@c, $j + 1, $n, $opener, $closer, $nested);
    if $end < 0 {
        return %( close => $closer, body => $j + 1, next => $n, unclosed => True );
    }
    return %( next => $end, unclosed => False ) unless RE-TWO{$op};

    # 两段式：s/a/b/ 的第一个闭合 `/` 同时是第二段的开定界符；
    # s{a}{b} 的第二段自带定界符。
    if $opener eq $closer {
        my Int $end2 = scan-delim(@c, $end, $n, $opener, $closer, False);
        return %( close => $closer, body => $end, next => $n, unclosed => True )
            if $end2 < 0;
        return %( next => $end2, unclosed => False );
    }
    return %( next => $end, unclosed => False ) if $end >= $n;
    my Str $opener2 = @c[$end];
    return %( next => $end, unclosed => False )
        if ws($opener2) || $opener2 ~~ /^<[A..Z a..z 0..9 _]>$/;
    my Str $closer2 = %DELIM-CLOSE{$opener2} // $opener2;
    my Int $end2 = scan-delim(@c, $end + 1, $n, $opener2, $closer2,
                              %DELIM-CLOSE{$opener2}:exists);
    return %( close => $closer2, body => $end + 1, next => $n, unclosed => True )
        if $end2 < 0;
    %( next => $end2, unclosed => False );
}

# ── 跨行引号 / 括号状态（0.97.0 / 0.100.0）────────────────────────────
# $cont-close = 进入当前行时期待的闭合记号（引号 / 正则定界符），空串表示
# 代码态（正常逐 token 染色）。$cont-heredoc = 进入当前行时所在 heredoc 的
# 终止词，非空表示整行都在 heredoc 体里。%cont-open = 上一行留下的**未闭合
# 开括号净数**（括号类型 → 张数）——错误态标记用它吸收跨行闭合（V-280），
# 不把「关上一行的括号」误标成落单括号。
my Str $cont-close = '';
my Str $cont-heredoc = '';
my Int %cont-open;

# 1.33.4 / Phase 3：状态不再由 set-continuation 立即推送计算 —— 改为按需从
# Rakuish::REPL::Continuation 的「上次提交源码」重算，且按源码字符串缓存
# （同一份源码的多次 highlight 调用不重算）。$refresh-src 的哨兵保证首次必算。
my Str $refresh-src = "\x[1]";
my sub refresh-cont(--> Nil) {
    my Str $s = Rakuish::REPL::Continuation::continuation-source();
    return if $s eq $refresh-src;
    $refresh-src = $s;
    my ($close, $net, $heredoc) = closing-at-end($s);
    $cont-close   = $close;
    %cont-open    = $net;
    $cont-heredoc = $heredoc;
    Nil
}

# 扫一段（可能多行的）源码，返回 (结尾未闭合记号, 开括号净数, heredoc 终止词)。
# 认引号 / quote-like / 正则字面量的跨行与 heredoc 体，不认括号（括号跨行
# 不该把下一行整行染成字符串）。规则与单行染色一致：`\` 跳下一字符；
# `q[...]` / `rx{...}` 取成对括号；未闭合的定界符留存。行尾 `#` 注释后本行忽略。
my sub closing-at-end(Str $src --> List) {
    my @c = $src.comb;
    my Int $n = @c.elems;
    my Int $i = 0;
    my Str $close = '';
    my Str $heredoc = '';
    my Int %net;
    my @stack;
    my %pair = ')' => '(', ']' => '[', '}' => '{';
    while $i < $n {
        my $ch = @c[$i];
        if $close ne '' {
            # 引号 / 正则内：认转义与闭合。成对定界符的同种开记号可嵌套，
            # 但这里只需最外层的闭合记号，嵌套深度用计数。
            if $ch eq '\\' { $i += 2; next }
            if $close eq any(']', ')', '}') {
                my %pair2 = ']' => '[', ')' => '(', '}' => '{';
                if $ch eq %pair2{$close} { $i++; next }   # 同类嵌套，加深
            }
            if $ch eq $close { $close = ''; $i++; next }
            $i++;
            next;
        }
        # 代码态
        if $ch eq '#' {
            # 跳到行尾
            $i++ while $i < $n && @c[$i] ne "\n";
            next;
        }
        if $ch eq "'" || $ch eq '"' { $close = $ch; $i++; next }
        # 括号净数（只在代码态；q[...] 的括号同样按代码态计——单行染色
        # 本来也把 q[ 当标识符+括号，保持同一口径）
        if $ch eq any('(', '[', '{') { @stack.push($ch); $i++; next }
        if $ch eq any(')', ']', '}') {
            my Str $want = %pair{$ch};
            if @stack && @stack[*-1] eq $want { @stack.pop }
            elsif @stack { }   # 类型失配：留给当前行的 error-marks 标记
            else { %net{$want}-- if %net{$want}:exists && %net{$want} > 0 }
            $i++;
            next;
        }
        # heredoc（q:to/END/）：体整段跳过；没等到终止行就把终止词传给下一行。
        if $ch eq 'q' || $ch eq 'Q' {
            if my %hd = heredoc-at(@c, $i, $n) {
                if %hd<active> { $heredoc = %hd<term>; $i = $n; next }
                $i = %hd<next>;
                next;
            }
        }
        # 正则字面量：闭合的整段跳过；未闭合转入上面的定界符状态。
        if my %re = regex-at(@c, $i, $n) {
            if %re<unclosed> {
                $close = %re<close>;
                $i = %re<body>;
                next;
            }
            $i = %re<next>;
            next;
        }
        # q[...] / qq(...) / Q{...}：取 q/Q 后紧跟的分隔符
        if $ch eq 'q' || $ch eq 'Q' {
            my Int $j = $i + 1;
            # 跳过 :adverb（如 q:to / qq:x）
            if $j < $n && @c[$j] eq ':' {
                $j++ while $j < $n && @c[$j] ~~ /^<[a..z A..Z]>$/;
            }
            if $j < $n && @c[$j] eq any('[', '(', '{') {
                my %close-of = '[' => ']', '(' => ')', '{' => '}';
                $close = %close-of{@c[$j]};
                $i = $j + 1;
                next;
            }
        }
        $i++;
    }
    # 余下的开括号是跨行净数
    for @stack -> $ch { %net{$ch}++ }
    ($close, %net, $heredoc);
}

# Session 在续行时把已提交源码传进来；提交完成/清空时传空串。
# 1.33.4 / Phase 3：转发到 Rakuish::REPL::Continuation（Session/Replay 直接 use
# 那个小模块）。保留这个导出给仍 `use Rakuish::REPL::Highlight` 的调用方（t/33）。
our sub set-continuation(Str $src --> Nil) is export {
    Rakuish::REPL::Continuation::set-continuation($src);
}

# 单行着色。$color 为假时**逐字节原样返回**（不经过任何扫描）。
# :@marks 是 error-marks 给出的 (start, end, kind) 区间列表——与区间相交的
# **段**改用错误色（V-280）。标记只换色、不增删可见字符，宽度不变式不变。
# :$sym-kinds 是符号表只读副本（名字 → 'sub'|'type'，1.41.0 / ADR-0096）：只给
# 非关键字裸标识符分类上色，仍走 seg-at —— 错误 @cover 优先级最高，且不往
# @cover 里塞符号区间（否则含部分重合的字符串/注释段会被整段染红）。
our sub highlight-line(
    Str $text,
    Bool :$color = True,
    :@marks = (),
    Hash :$sym-kinds = %(),
    --> Str
) is export {
    return $text unless $color;
    return $text unless $text.chars;
    refresh-cont();

    my @c = $text.comb;
    my Int $n = @c.elems;
    my Str @out;
    my Int $i = 0;

    # 标记覆盖位图（按字符下标）
    my Bool @cover;
    @cover = False xx $n;
    for @marks -> $m {
        my Int $s = ($m<start> // 0) max 0;
        my Int $e = ($m<end> // $n) min $n;
        @cover[$_] = True for $s ..^ $e;
    }

    # 段级换色：与任一标记区间相交 → 错误色
    my sub seg-at(Str $s, Str $code, Int $start --> Str) {
        return $s unless $s.chars;
        my Bool $hit = False;
        for $start ..^ $start + $s.chars -> $k {
            if @cover[$k] { $hit = True; last }
        }
        $hit ?? seg($s, S-ERROR) !! ($code.chars ?? seg($s, $code) !! $s)
    }

    # 跨行 heredoc：整行都在体里（终止行同样按字符串色，提交后
    # set-continuation 会据实清掉状态）。
    if $cont-heredoc ne '' {
        return seg-at(@c.join, S-STRING, 0);
    }

    # 跨行续行：本行开头还在上一行未闭合的引号 / 正则里。染到闭合记号（含），
    # 之后回到正常扫描。闭合记号和转义规则与 closing-at-end 一致。
    if $cont-close ne '' {
        my Str $close = $cont-close;
        my Int $depth = 1;
        my Int $j = 0;
        while $j < $n {
            my $ch = @c[$j];
            if $ch eq '\\' { $j += 2; next }
            if ($close eq ']' || $close eq ')' || $close eq '}')
               && $ch eq ({ ']' => '[', ')' => '(', '}' => '{' }{$close}) {
                $depth++;
                $j++;
                next;
            }
            if $ch eq $close {
                $depth--;
                $j++;
                last if $depth == 0;
                next;
            }
            $j++;
        }
        # 未闭合（$j >= n）就染到行尾；闭合了就只染到记号为止。
        @out.push(seg-at(@c[0 ..^ $j].join, S-STRING, 0));
        $i = $j;
    }

    while $i < $n {
        my Str $ch = @c[$i];

        # ── 注释：吞到行尾 ──
        if $ch eq '#' {
            @out.push(seg-at(@c[$i ..^ $n].join, S-COMMENT, $i));
            last;
        }

        # ── 字符串：单/双引号；`\` 跳过下一个字符；未闭合就染到行尾 ──
        # 未闭合（用户刚敲了引号）也照样上色，视觉上更像"字符串还开着"。
        if $ch eq "'" || $ch eq '"' {
            my Str $q = $ch;
            my Int $j = $i + 1;
            while $j < $n {
                if @c[$j] eq '\\' { $j += 2; next }
                if @c[$j] eq $q    { $j++; last }
                $j++;
            }
            $j = $n if $j > $n;
            @out.push(seg-at(@c[$i ..^ $j].join, S-STRING, $i));
            $i = $j;
            next;
        }

        # ── 正则字面量：/.../、rx//、m//、s///、tr/// ──
        # 未闭合就染到行尾（与字符串同一策略）；闭合则整段按字符串色。
        if my %re = regex-at(@c, $i, $n) {
            my Int $end = %re<unclosed> ?? $n !! (%re<next> // $n);
            @out.push(seg-at(@c[$i ..^ $end].join, S-STRING, $i));
            $i = $end;
            next;
        }

        # ── 数字：整数 / 小数 / 下划线分组 / 指数 ──
        if $ch ~~ /^<digit>$/ {
            my Int $j = $i + 1;
            $j++ while $j < $n && @c[$j] ~~ /^<[0..9._eE]>$/;
            # 末尾的点不算数字的一部分（`1.` 是方法调用起点，Raku 里 1.abs）
            $j-- while $j > $i + 1 && @c[$j - 1] eq '.';
            @out.push(seg-at(@c[$i ..^ $j].join, S-NUMBER, $i));
            $i = $j;
            next;
        }

        # ── 变量：$foo / @arr / %h / &code / $*CWD / $!attr ──
        if $ch eq any('$', '@', '%', '&') {
            my Int $j = $i + 1;
            $j++ while $j < $n && VAR-CHARS{@c[$j]};
            if $j > $i + 1 {
                @out.push(seg-at(@c[$i ..^ $j].join, S-VAR, $i));
                $i = $j;
                next;
            }
            # 单独的 `$`（如 `$(...)` 的 sigil）原样输出
            @out.push(@cover[$i] ?? seg($ch, S-ERROR) !! $ch);
            $i++;
            next;
        }

        # ── 标识符 / 关键字 ──
        if $ch ~~ /^<[a..z A..Z _]>$/ {
            my Int $j = $i + 1;
            $j++ while $j < $n && (@c[$j] ~~ /^<[\w]>$/ || @c[$j] eq '-');
            my Str $w = @c[$i ..^ $j].join;
            my Str $wc = '';
            if KEYWORDS{$w} {
                $wc = S-KEYWORD;
            }
            elsif ($sym-kinds{$w} // '') eq 'sub' {
                $wc = S-FUNC;
            }
            elsif ($sym-kinds{$w} // '') eq 'type' {
                $wc = S-TYPE;
            }
            @out.push(seg-at($w, $wc, $i));
            $i = $j;
            next;
        }

        # ── 其余：逐字符原样输出（含空白、操作符、括号） ──
        @out.push(@cover[$i] ?? seg($ch, S-ERROR) !! $ch);
        $i++;
    }

    @out.join;
}

# ── 整文件着色（0.161.0 / ADR-0077）──────────────────────────────────
# `cat` 用：代码行原样复用 highlight-line（同一套色表与 token 规则），
# 这里只补**跨行状态**：
#   * 未闭合引号（含 q[...] / qq(...) 的成对分隔符）；
#   * heredoc（q:to/END/）：体按字符串整行染，直到终止行；
#   * pod：`=begin pod` … `=end pod` 之间正文不染、指令行染；
#     `=begin code` … `=end code` 之间仍按代码染；`.rakupod` 整份都是 pod。
# 边界与 highlight-line 相同（ADR-0011 §4）：正则字面量 / 插值块 / heredoc
# 体内的插值不特殊处理。
# 不变式：去掉 ANSI 后必须与原文件逐字节相等（t/102 钉住）。
my constant %CLOSE-OF = '[' => ']', '(' => ')', '{' => '}', '<' => '>';
my constant %OPEN-OF  = %CLOSE-OF.invert;

# 从「进入本行时的引号状态」推进到行尾，返回行尾仍未闭合的闭合记号。
my sub next-close(Str $line, Str $close-in --> Str) {
    my @c = $line.comb;
    my Int $n = @c.elems;
    my Str $close = $close-in;
    my Int $depth = $close ne '' ?? 1 !! 0;
    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $close ne '' {
            if $ch eq '\\' { $i += 2; next }
            if %OPEN-OF{$close}:exists && $ch eq %OPEN-OF{$close} { $depth++; $i++; next }
            if $ch eq $close {
                $depth--;
                $i++;
                $close = '' if $depth <= 0;
                next;
            }
            $i++;
            next;
        }
        last if $ch eq '#';
        if $ch eq "'" || $ch eq '"' { $close = $ch; $depth = 1; $i++; next }
        # q[...] / qq{...} / Q(...)：可带 :adverb，分隔符成对时按深度闭合。
        my Bool $word-before = $i > 0 && so @c[$i - 1] ~~ /^<[a..z A..Z 0..9 _ -]>$/;
        if !$word-before && ($ch eq 'q' || $ch eq 'Q') {
            my Int $j = $i + 1;
            $j++ if $j < $n && (@c[$j] eq 'q' || @c[$j] eq 'Q');
            if $j < $n && @c[$j] eq ':' {
                $j++;
                $j++ while $j < $n && @c[$j] ~~ /^<[a..z A..Z _ -]>$/;
            }
            if $j < $n {
                my Str $d = @c[$j];
                if %CLOSE-OF{$d}:exists {
                    $close = %CLOSE-OF{$d};
                    $depth = 1;
                    $i = $j + 1;
                    next;
                }
                if $d !~~ /^<[a..z A..Z 0..9 _]>$/ && $d ne ' ' && $d ne "\t" {
                    $close = $d;
                    $depth = 1;
                    $i = $j + 1;
                    next;
                }
            }
        }
        $i++;
    }
    $close;
}

# `q:to/END/` / `qq:to<END>` 的终止行；不是 heredoc 起始行就返回 ''。
my sub heredoc-term(Str $line --> Str) {
    for ('qq:to', 'q:to', 'QQ:to', 'Q:to') -> Str $kw {
        my Int $at = $line.index($kw);
        next unless $at.defined;
        my Int $p = $at + $kw.chars;
        $p++ while $p < $line.chars && $line.substr($p, 1) ~~ /^<[ \t]>/;
        return '' if $p >= $line.chars;
        my Str $d = $line.substr($p, 1);
        my Int $e = $line.index($d, $p + 1);
        return '' unless $e.defined;
        return $line.substr($p + 1, $e - $p - 1).trim;
    }
    '';
}

my sub paint-code(Str $line, Str $state-in --> Str) {
    refresh-cont();
    my Str $saved = $cont-close;
    my Str $saved-hd = $cont-heredoc;
    $cont-close = $state-in;
    $cont-heredoc = '';
    my Str $r = highlight-line($line);
    $cont-close = $saved;
    $cont-heredoc = $saved-hd;
    $r;
}

# `=begin code` / `=end code` / `=head1 …` 这类 pod 指令行。
my sub pod-words(Str $line --> List) {
    return () unless $line.starts-with('=');
    return () unless $line ~~ /^ '=' (\w+) \s* (\w*)/;
    ($0.Str, $1.Str);
}

our sub highlight-source(Str $src, Bool :$pod = False --> Str) is export {
    return '' unless $src.chars;
    refresh-cont();
    my Str $state   = '';
    my Str $heredoc = '';
    my Bool $in-pod  = $pod;
    my Bool $in-code = False;
    my @out;
    for $src.split("\n", :v).kv -> $idx, $piece {
        if $idx % 2 == 1 { @out.push($piece); next }   # 换行符原样
        my Str $line = $piece;
        my Str $cr = '';
        if $line.ends-with("\r") {
            $cr = "\r";
            $line = $line.substr(0, $line.chars - 1);
        }

        my Str $painted;
        if $heredoc ne '' {
            $painted = seg($line, S-STRING);
            $heredoc = '' if $line.trim eq $heredoc;
        }
        elsif $in-code {
            my Str $dir = '';
            my Str $kind = '';
            if $line ~~ /^ '=' (\w+) \s* (\w*)/ { $dir = $0.Str; $kind = $1.Str }
            if $dir eq 'end' && ($kind eq 'code' || $kind eq 'input' || $kind eq 'output' || $kind eq 'data') {
                $painted = seg($line, S-KEYWORD);
                $in-code = False;
            }
            else {
                $painted = paint-code($line, $state);
                my Str $term = heredoc-term($line);
                if $term ne '' { $state = ''; $heredoc = $term }
                else { $state = next-close($line, $state) }
            }
        }
        elsif $in-pod {
            if $line.starts-with('=') {
                my Str $dir = '';
                my Str $kind = '';
                if $line ~~ /^ '=' (\w+) \s* (\w*)/ { $dir = $0.Str; $kind = $1.Str }
                $painted = seg($line, S-KEYWORD);
                $in-pod = False if $dir eq 'end' && $kind eq 'pod';
                $in-code = True
                    if $dir eq 'begin'
                    && ($kind eq 'code' || $kind eq 'input' || $kind eq 'output' || $kind eq 'table' || $kind eq 'data');
            }
            else {
                $painted = $line;   # pod 正文不染：散文里的 `$` / `#` 不是代码
            }
        }
        else {
            my Str $dir = '';
            my Str $kind = '';
            if $line ~~ /^ '=' (\w+) \s* (\w*)/ { $dir = $0.Str; $kind = $1.Str }
            if $dir eq 'begin' && $kind eq 'pod' {
                $painted = seg($line, S-KEYWORD);
                $in-pod = True;
            }
            elsif $dir eq 'begin' && ($kind eq 'code' || $kind eq 'input' || $kind eq 'output' || $kind eq 'table' || $kind eq 'data') {
                $painted = seg($line, S-KEYWORD);
                $in-code = True;
            }
            elsif $pod && $line.starts-with('=') {
                $painted = seg($line, S-KEYWORD);
            }
            else {
                $painted = paint-code($line, $state);
                my Str $term = heredoc-term($line);
                if $term ne '' { $state = ''; $heredoc = $term }
                else { $state = next-close($line, $state) }
            }
        }
        @out.push($painted);
        @out.push($cr) if $cr ne '';
    }
    @out.join;
}

# ── 语义标记（0.100.0 / ADR-0034 §2.4 / V-280）────────────────────────
# 纯函数（回调注入）：返回 (start, end, kind) 区间列表，kind ∈
# bracket / command / path。默认回调恒「已知 / 存在」→ 零标记。
#
# 三个探测器：
#   bracket —— 括号失配 / 落单闭合（跳过字符串与注释）。行尾未闭合的
#              开括号是**续行常态**，不标；跨行闭合由 %cont-open 吸收。
#   command —— shell 形（无未引号元字符）行的首词，不在已知命令集合
#              （COMMANDS / 注册表 / 关键字 / PATH）→ 标记。
#   path    —— shell 形行里形如路径的参数（./ ../ ~/ / 或含 /）不存在
#              → 标记。引号内的路径不标（词法器看不到）。
#
# 残余误报（ADR-0034 §2.4 记账）：用户自定义的无括号 listop 形调用
# 会被 command 误标；精确判定需要引擎侧名字可见性，列入后续。
our sub error-marks(
    Str $text,
    :&known-command,
    :&path-exists,
    :&prefix-of-known,
    --> List
) is export {
    refresh-cont();
    my &known = &known-command // sub (Str $w --> Bool) { True };
    my &exists = &path-exists  // sub (Str $w --> Bool) { True };
    # 1.42.0 / ADR-0097：可选「已知名字严格前缀」回调。默认恒 False，保持
    # 纯函数直接调用方（如 t/57 V-280）的旧行为逐字节不变。
    my &preof = &prefix-of-known // sub (Str $w --> Bool) { False };

    my @marks;
    my @c = $text.comb;
    my Int $n = @c.elems;
    return () unless $n;

    my @stack;              # (char => pos) 开括号栈
    my %pair = ')' => '(', ']' => '[', '}' => '{';
    my %cont = %cont-open;  # 跨行未闭合净数（可变副本）

    my Bool $meta = False;          # 未引号元字符 → Raku 表达式形态
    my Bool $in-comment = False;
    my Str  $quote = '';
    my Int  $quote-start = 0;

    # 词收集：代码态的裸词（标识符字符 + '-'）与路径形 token。
    # 元素用 Hash（itemized，不会被 slurpy push 扁平化——List 元组会）。
    my @words;
    my Int $ws = -1;
    my Str $buf = '';

    my sub flush-word() {
        return unless $ws >= 0;
        my Bool $pl = $buf.contains('/') || $buf.starts-with('~')
                      || $buf.starts-with('.');
        @words.push(%(start => $ws, word => $buf, path => $pl));
        $ws = -1; $buf = '';
    }

    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $in-comment { $i++; next }
        if $quote ne '' {
            if $ch eq '\\' { $i += 2; next }
            if $ch eq $quote { $quote = ''; }
            $i++;
            next;
        }
        if $ch eq '#' { flush-word(); $in-comment = True; $i++; next }
        if $ch eq "'" || $ch eq '"' {
            flush-word();
            $quote = $ch; $quote-start = $i; $i++;
            next;
        }
        if $ch eq any('$', '@', '%', '&', '(', ')', '[', ']', '{', '}', ';', '|', '<', '>') {
            $meta = True;
        }
        if $ch eq any('(', '[', '{') {
            flush-word();
            @stack.push(($ch, $i));
            $i++;
            next;
        }
        if $ch eq any(')', ']', '}') {
            flush-word();
            my Str $want = %pair{$ch};
            if @stack && @stack[*-1][0] eq $want {
                @stack.pop;
            }
            elsif @stack {
                # 类型失配：标这个闭合（开括号留栈上等真正的闭合）
                @marks.push(%(start => $i, end => $i + 1, kind => 'bracket'));
            }
            elsif (%cont{$want} // 0) > 0 {
                %cont{$want}--;    # 关上一行的开括号，不标
            }
            else {
                @marks.push(%(start => $i, end => $i + 1, kind => 'bracket'));
            }
            $i++;
            next;
        }
        # 词字符：标识符 / 路径 token
        if $ch ~~ /^<[a..z A..Z 0..9 _ . ~ \/ -]>$/ {
            $ws = $i if $ws < 0;
            $buf ~= $ch;
            $i++;
            next;
        }
        flush-word();
        $i++;
    }
    flush-word();

    # 行尾未闭合的开括号是续行常态，不标（ADR-0034 §2.4）

    # 命令 / 路径探测：只在 shell 形输入上（无未引号元字符）
    unless $meta {
        if @words.elems {
            my %w0 = @words[0];
            my Int $ws0 = %w0<start>;
            my Str $w0  = %w0<word>;
            if %w0<path> {
                # 首词即路径形（./foo ~/x dir/y）：按存在性标记
                my Bool $e = (try { so &exists($w0) }) // False;
                @marks.push(%(start => $ws0, end => $ws0 + $w0.chars,
                              kind => 'path')) unless $e;
            }
            elsif $w0.chars && !KEYWORDS{$w0} && !&known($w0) {
                # 光标正敲在行尾最后一词、且是某个已知符号/命令的严格前缀时，
                # 先不标红；一旦后面敲出空格变成 `my-fo arg` 立即按原口径标红。
                my Bool $is-prefix = False;
                if ($ws0 + $w0.chars) == $n {
                    { CATCH { default { $is-prefix = False } };
                      $is-prefix = so &preof($w0) }
                }
                @marks.push(%(start => $ws0, end => $ws0 + $w0.chars,
                              kind => 'command')) unless $is-prefix;
            }
            # 其余位置的路径形参数
            for @words.skip(1) -> %w {
                next unless %w<path>;
                my Str $w1 = %w<word>;
                next if $w1.starts-with('-');
                my Bool $e = (try { so &exists($w1) }) // False;
                @marks.push(%(start => %w<start>, end => %w<start> + $w1.chars,
                              kind => 'path')) unless $e;
            }
        }
    }

    @marks.List;
}
