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
# 跨行状态（0.97.0）：多行续行时，第一行未闭合的引号（`"..."` / `q[...]`）
# 会让第二行整行处在「字符串内」——但行编辑器每次只把**当前那一行**交给
# highlight-line。set-continuation() 让 Session 把已提交的续行源码传进来，
# highlight-line 据此算出「进入本行时期待的闭合记号」，把本行开头染对色。
# 这是**轻量**跨行：只回答「在哪个引号里、等什么闭合」，不做完整 Raku 词法器
# （q[] 嵌套 / 插值 / heredoc / pod 仍不染，见 MANUAL 边界）。
#
# 依旧刻意不做（不是遗漏）：正则字面量 / heredoc / pod / 插值块里的代码着色。
# 它们要么需要真正的 Raku 词法器，要么在「每次按键重算一行」的热路径上不值。
# 把半截输入染错色比不染更烦人。边界写进 MANUAL。
use Rakuish::REPL::Chrome;

my constant S-RESET   = %CLR<reset>;
my constant S-STRING  = %CLR<green>;
my constant S-COMMENT = %CLR<gray>;
my constant S-NUMBER  = %CLR<yellow>;
my constant S-VAR     = %CLR<cyan>;
my constant S-KEYWORD = %CLR{'b-blue'};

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

# ── 跨行引号状态（0.97.0）────────────────────────────────────────────
# $cont-close = 进入当前行时期待的闭合记号（' / " / ] / } / ) 等），
# 空串表示代码态（正常逐 token 染色）。
my Str $cont-close = '';

# 扫一段（可能多行的）源码，返回结尾处未闭合的引号记号。
# 只认引号/quote-like 的跨行，不认括号（括号跨行不该把下一行整行染成字符串）。
# 规则与单行染色一致：`\` 跳下一字符；`q[...]` / `qq(...)` 取成对括号；
# 未闭合的引号留存。行尾 `#` 注释后本行忽略。
my sub closing-at-end(Str $src --> Str) {
    my @c = $src.comb;
    my Int $n = @c.elems;
    my Int $i = 0;
    my Str $close = '';
    while $i < $n {
        my $ch = @c[$i];
        if $close ne '' {
            # 引号内：认转义与闭合。q[...] 的同类括号可嵌套（复用 Incomplete
            # 的规则），但这里只需最外层的闭合记号，嵌套深度用计数。
            if $ch eq '\\' { $i += 2; next }
            if $close eq ']' || $close eq ')' || $close eq '}' {
                my %pair = ']' => '[', ')' => '(', '}' => '{';
                if $ch eq %pair{$close} { $i++; next }   # 同类嵌套，加深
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
    $close;
}

# Session 在续行时把已提交源码传进来；提交完成/清空时传空串。
our sub set-continuation(Str $src --> Nil) is export {
    $cont-close = closing-at-end($src);
}

# 单行着色。$color 为假时**逐字节原样返回**（不经过任何扫描）。
our sub highlight-line(Str $text, Bool :$color = True --> Str) is export {
    return $text unless $color;
    return $text unless $text.chars;

    my @c = $text.comb;
    my Int $n = @c.elems;
    my Str @out;
    my Int $i = 0;

    # 跨行续行：本行开头还在上一行未闭合的引号里。染到闭合记号（含），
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
        @out.push(seg(@c[0 ..^ $j].join, S-STRING));
        $i = $j;
    }

    while $i < $n {
        my Str $ch = @c[$i];

        # ── 注释：吞到行尾 ──
        if $ch eq '#' {
            @out.push(seg(@c[$i ..^ $n].join, S-COMMENT));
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
            @out.push(seg(@c[$i ..^ $j].join, S-STRING));
            $i = $j;
            next;
        }

        # ── 数字：整数 / 小数 / 下划线分组 / 指数 ──
        if $ch ~~ /^<digit>$/ {
            my Int $j = $i + 1;
            $j++ while $j < $n && @c[$j] ~~ /^<[0..9._eE]>$/;
            # 末尾的点不算数字的一部分（`1.` 是方法调用起点，Raku 里 1.abs）
            $j-- while $j > $i + 1 && @c[$j - 1] eq '.';
            @out.push(seg(@c[$i ..^ $j].join, S-NUMBER));
            $i = $j;
            next;
        }

        # ── 变量：$foo / @arr / %h / &code / $*CWD / $!attr ──
        if $ch eq any('$', '@', '%', '&') {
            my Int $j = $i + 1;
            $j++ while $j < $n && VAR-CHARS{@c[$j]};
            if $j > $i + 1 {
                @out.push(seg(@c[$i ..^ $j].join, S-VAR));
                $i = $j;
                next;
            }
            # 单独的 `$`（如 `$(...)` 的 sigil）原样输出
            @out.push($ch);
            $i++;
            next;
        }

        # ── 标识符 / 关键字 ──
        if $ch ~~ /^<[a..z A..Z _]>$/ {
            my Int $j = $i + 1;
            $j++ while $j < $n && (@c[$j] ~~ /^<[\w]>$/ || @c[$j] eq '-');
            my Str $w = @c[$i ..^ $j].join;
            @out.push(KEYWORDS{$w} ?? seg($w, S-KEYWORD) !! $w);
            $i = $j;
            next;
        }

        # ── 其余：逐字符原样输出（含空白、操作符、括号） ──
        @out.push($ch);
        $i++;
    }

    @out.join;
}
