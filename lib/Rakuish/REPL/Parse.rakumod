unit class Rakuish::REPL::Parse;

# Parse：会话输入解析层（组合式重构第一步，见 docs/design-session-composition.md）。
# 从 Rakuish::REPL::Session 拆出的纯函数：只做解析，不持有任何会话状态。
# 拆分经可行性实验验证（删整方法不触发 Rakudo 2026.11 的 resolver bug）。
#
# 规则：
#   · 全部方法为纯函数（输入 -> 输出），不得引入会话状态；
#   · 不得包含 EVAL / require / use（保持编译期零依赖）；
#   · 方法体与 Session 原实现逐字节一致，只做 ! 前缀公开化与内部调用公开化。

# 从一段源码取「可能被点名的名字」：带 sigil 的变量名和裸标识符都算。
# 正则故意宽（字符串、注释里的也收），因为这份集合只用来**多留**前奏。
method prelude-tokens(Str $s --> Set) {
    $s.comb(/ <[$@%&]>? <[A..Za..z_]> <[A..Za..z0..9_-]>* /).map(*.Str).Set;
}

my constant DECL-STMT-START = rx/^ \s*
    ['our'|'my'] \s+ ['sub'|'submethod'|'method'|'class'|'role'|'grammar'|'module'|'package'] <?wb>/;

my constant COMPILE-ERROR-NAME = /^ 'X::' [ 'Comp' | 'Syntax' | 'Undeclared'
    | 'Obsolete' | 'Redeclaration' | 'Declaration' | 'Attribute' ] /;

my constant DENIED-NAME = / 'X::Rakuish' /;

method error-kind($ex --> Str) {
    my Str $name = $ex.^name;
    return '被拒绝' if $name ~~ DENIED-NAME;
    return '编译错误' if ((try { $ex ~~ X::Comp }) // False) || $name ~~ COMPILE-ERROR-NAME;
    '运行错误';
}

method error-loc($ex, Int :$prelude-lines = 0, Int :$cell = 0 --> Str) {
    my $bt = try { $ex.backtrace };
    return '' unless $bt.defined;
    return '' unless $cell > 0;
    my Int $ev-line = 0;
    for $bt.list.List -> $f {
        next if (try { $f.is-hidden }) // False;
        my Str $file = (try { $f.file } // '').Str;
        next unless $file.starts-with('EVAL') || $file.starts-with('-e');
        my Int $line = (try { $f.line } // 0).Int;
        $ev-line = $line if !$ev-line && $line > 0;
        # EVAL 帧按规则升序（首先是抛出点），取第一个有行号的就够。
        last if $ev-line;
    }
    my Int $rel = $ev-line - ($prelude-lines + 1);
    return "第 {$cell} 格" if $rel <= 0;
    "第 {$cell} 格第 {$rel} 行";
}

method unclosed-quote(Str $s --> Bool) {
    my Str $q = '';
    my Bool $escape = False;
    for $s.comb -> $ch {
        if $escape { $escape = False; next }
        if $q eq '' {
            if $ch eq '\\' { $escape = True; next }
            $q = $ch if $ch eq "'" || $ch eq '"';
        }
        else {
            if $ch eq '\\' { $escape = True; next }
            $q = '' if $ch eq $q;
        }
    }
    $q ne '';
}

method split-argv(Str $s --> List) {
    my @out;
    my Str $cur   = '';
    my Str $quote = '';
    my Bool $has  = False;
    for $s.comb -> $ch {
        if $quote eq '' {
            if $ch eq "'" || $ch eq '"' {
                $quote = $ch;
                $has = True;
            }
            elsif so($ch ~~ /\s/) {
                if $has { @out.push($cur); $cur = ''; $has = False }
            }
            else { $cur ~= $ch; $has = True }
        }
        else {
            if $ch eq $quote { $quote = '' }
            else             { $cur ~= $ch }
        }
    }
    @out.push($cur) if $has;
    @out.List
}

method split-pipeline(Str $s --> List) {
    my @out;
    my Str $cur   = '';
    my Str $quote = '';
    for $s.comb -> $ch {
        if $quote eq '' {
            if $ch eq "'" || $ch eq '"' {
                $quote = $ch;
                $cur ~= $ch;
            }
            elsif $ch eq '|' {
                @out.push($cur);
                $cur = '';
            }
            else { $cur ~= $ch }
        }
        else {
            if $ch eq $quote { $quote = '' }
            $cur ~= $ch;
        }
    }
    @out.push($cur);
    @out.map(*.trim).List
}

method take-name(Int $at, @ch, Int $n --> Str) {
    return '' if $at >= $n;
    my Str $sig = @ch[$at];
    return '' unless $sig ~~ /^<[$@%&]>$/;
    return '' if $at + 1 >= $n;
    return '' unless @ch[$at + 1] ~~ /^<[A..Za..z_]>$/;
    my Str $name = $sig;
    my Int $j = $at + 1;
    while $j < $n && @ch[$j] ~~ /^<[A..Za..z0..9_-]>$/ {
        $name ~= @ch[$j];
        $j++;
    }
    $name;
}

method scan-cell(Str $src --> Hash) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $out = '';
    my @names;
    my Str $quote = '';
    my Bool $esc = False;
    my Int $brace = 0;
    my Int $paren = 0;
    my Int $bracket = 0;
    my Bool $stmt-start = True;
    my Int $i = 0;

    while $i < $n {
        my Str $c = @ch[$i];

        if $quote ne '' {
            $out ~= $c;
            if $quote eq '"' && $esc {
                $esc = False;
            }
            elsif $quote eq '"' && $c eq '\\' {
                $esc = True;
            }
            elsif $c eq $quote {
                $quote = '';
            }
            $i++;
            next;
        }

        if $c eq q{'} || $c eq q{"} {
            $quote = $c;
            $out ~= $c;
            $stmt-start = False;
            $i++;
            next;
        }

        if $c eq '#' {
            while $i < $n {
                $out ~= @ch[$i];
                last if @ch[$i] eq "\n";
                $i++;
            }
            $i++;
            next;
        }

        if $stmt-start && $brace == 0 && $paren == 0 && $bracket == 0 {
            my Str $rest = $src.substr($i);

            # 0.106.2：`use Foo` 不带分号、后面直接换行时，同一编译单元里
            # 看不到它导入的名字（Rakudo 2026.09 实测：`do { use X⏎X::Y }` 报
            # "Could not find symbol '&Y' in '<pkg>::X'"）。这里补一个 `;`，
            # 让「用户敲 use X」和「prelude 重放 use X」都等价于 `use X;`。
            if $rest ~~ /^ use \s / {
                my Int $mark = $out.chars;
                my Str $q = '';
                my Int $hash = -1;
                my Int $depth = 0;
                while $i < $n {
                    my Str $ch = @ch[$i];
                    if $q ne '' {
                        $out ~= $ch;
                        if $q eq '"' && $ch eq '\\' && $i + 1 < $n {
                            $i++;
                            $out ~= @ch[$i];
                        }
                        elsif $ch eq $q {
                            $q = '';
                        }
                        $i++;
                        next;
                    }
                    if $ch eq q{'} || $ch eq q{"} {
                        $q = $ch;
                        $out ~= $ch;
                        $i++;
                        next;
                    }
                    if $ch eq '#' {
                        if self.use-continues-after($src, $i) {
                            while $i < $n && @ch[$i] ne "\n" {
                                $out ~= @ch[$i];
                                $i++;
                            }
                            if $i < $n { $out ~= "\n"; $i++ }
                            next;
                        }
                        $hash = $out.chars;
                        last;
                    }
                    if $ch eq ';' && $depth == 0 {
                        $out ~= $ch;
                        $i++;
                        last;
                    }
                    if $ch eq "\n" && $depth == 0 {
                        # 1.42.0 / ADR-0097：第一行括号虽闭合，但后续有效行以 `:`（形容词
                        # 参数行）或 `,` 开头时仍是同一条多行 use，不能提前补 `;` 截断。
                        if self.use-continues-after($src, $i) {
                            $out ~= "\n";
                            $i++;
                            next;
                        }
                        last;
                    }
                    $depth++ if $ch eq '(' || $ch eq '[' || $ch eq '{' || $ch eq '<';
                    $depth-- if $ch eq ')' || $ch eq ']' || $ch eq '}' || $ch eq '>';
                    $depth = 0 if $depth < 0;
                    $out ~= $ch;
                    $i++;
                }
                # 括号没闭合（多行 use）时不动它，维持原行为。
                if $depth == 0 {
                    $out ~= ';' unless $out.substr($mark).trim-trailing.ends-with(';');
                    # `use Foo # 注释`：分号要补在注释之前，注释原样接回。
                    while $hash >= 0 && $i < $n && @ch[$i] ne "\n" {
                        $out ~= @ch[$i];
                        $i++;
                    }
                }
                $stmt-start = True;
                next;
            }

            my Str $kw = '';
            for <my our state> -> $cand {
                next unless $rest.starts-with($cand);
                my Str $after = $rest.substr($cand.chars, 1);
                next if $after ~~ /^<[A..Za..z0..9_-]>$/;
                $kw = $cand;
                last;
            }
            # 顶层类型声明必须留在词法作用域：裸 class/role/grammar 会被 EVAL
            # 安装到 GLOBAL，跨格前置重放时触发 "Redeclaration of symbol"。
            # 统一改写为 my；同时不能让下面的 %STATE 扫描把 my/our/state 剥掉
            # （剥离只适用于带 sigil 的变量声明）。
            if $kw.chars {
                my Str $ahead = $rest.substr($kw.chars).trim-leading;
                # 0.114.0：`sub` / `method` / `multi` 也得走这条。旧清单里没有
                # 它们，于是 `our sub f {}` 会掉进下面的「变量声明」扫描：把
                # `sub` 当成类型约束吃掉，cell 变成 `f($n) { $n }`，然后报
                # 「Unexpected block in infix position」—— 声明根本没被保留。
                if $ahead ~~ /^ (class|role|grammar|subset|enum|constant|sub|submethod|method|multi) \s / {
                    $out ~= 'my';
                    $i += $kw.chars;
                    $stmt-start = False;
                    next;
                }
            }
            # 0.132.1 / V-334：`enum` / `subset` / `constant` 也必须补 `my`。
            # 以前这里只有 class/role/grammar，于是裸 `enum Color <Red Green>`
            # 被装进 GLOBAL：下一格重放时 `Redeclaration of symbol 'Color'`，
            # 而且**此后每一格都失败**（整场会话锁死）。`constant` 在 EVAL 的
            # do 块里恰好是词法的，所以只有 enum/subset 暴露，但一并收编更稳。
            my $tm = $kw.chars ?? Nil
                !! ($rest ~~ /^ (class|role|grammar|subset|enum|constant) \s /);
            if $tm {
                my Str $tk = ~$tm[0];
                $out ~= 'my ' ~ $tk;
                $i += $tk.chars;
                $stmt-start = False;
                next;
            }
            if $kw.chars {
                my Int $j = $i + $kw.chars;
                $j++ while $j < $n && @ch[$j] ~~ /\s/;

                # 可选类型约束：`my Int $x` / `my IO::Path $p`
                if $j < $n && @ch[$j] ne '(' && @ch[$j] !~~ /^<[$@%&]>/ {
                    while $j < $n && @ch[$j] ~~ /^<[A..Za..z0..9_:]>$/ { $j++ }
                    $j++ while $j < $n && @ch[$j] ~~ /\s/;
                }

                my @new;
                if $j < $n && @ch[$j] eq '(' {
                    my Int $k = $j + 1;
                    while $k < $n && @ch[$k] ne ')' {
                        my Str $name = self.take-name($k, @ch, $n);
                        if $name.chars {
                            @new.push($name);
                            $k += $name.chars;
                        }
                        else {
                            $k++;
                        }
                    }
                }
                else {
                    my Int $k = $j;
                    while $k < $n && @ch[$k] ne '=' && @ch[$k] ne ';' && @ch[$k] ne "\n" {
                        if @ch[$k] eq ',' { $k++; next }
                        my Str $name = self.take-name($k, @ch, $n);
                        if $name.chars {
                            @new.push($name);
                            $k += $name.chars;
                        }
                        else {
                            $k++;
                        }
                    }
                }

                @names.append(@new);
                $i = $j;
                $stmt-start = False;
                next;
            }
        }

        $out ~= $c;
        given $c {
            when '{' { $brace++ }
            when '}' { $brace-- if $brace > 0 }
            when '(' { $paren++ }
            when ')' { $paren-- if $paren > 0 }
            when '[' { $bracket++ }
            when ']' { $bracket-- if $bracket > 0 }
        }

        if $c eq ';' && $brace == 0 && $paren == 0 && $bracket == 0 {
            $stmt-start = True;
        }
        elsif $c eq "\n" {
            $stmt-start = True;
        }
        elsif $c !~~ /\s/ {
            $stmt-start = False;
        }
        $i++;
    }

    %( code => $out, names => @names.unique.List );
}

# 1.48.0 / ADR-0103：`==>` feed 运算符右端只能是例程调用或可 `.append` 的变量。
# 用户写 `A ==> B ==> sort.say`（意图是「喂进 sort 后再对结果调 .say」）时，Rakudo
# 会报「Only routine calls or variables that can '.append' ...」。这里在 EVAL 前把它
# 改写为 `(A ==> B ==> sort).say` —— 整条链括起来、方法挂到链的结果上。
#
# 边界（只改写可证明安全的形态，其余保持原编译错误）：
#   · 只认最后一个顶层 `==>` 的右端是「例程调用 + `.方法`」（如 `sort.say` /
#     `sort(:reverse).say` / `grep(...).say`）；例程名必须是裸标识符（无 sigil）。
#   · 最后一个 `==>` 之前若有顶层分号（前一语句）或裸 `=`（赋值），整格括起来会
#     改变语句结构 → 不改写，维持原错误。
#   · `<==`（反向 feed）、`==> .table`（右端是方法本身）等形态不在本改写范围。
method rewrite-feed-method(Str $src --> Str) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Bool $esc = False;
    my Int $depth = 0;
    my Int $last-feed = -1;   # 最后一个顶层 ==>
    my Int $semi-pos = -1;    # 顶层 ; 的位置
    my Int $assign-pos = -1;  # 顶层裸 = 的位置（非 ==/=>/==> 的一部分）
    my Int $i = 0;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' {
            if $quote eq '"' && $esc { $esc = False }
            elsif $quote eq '"' && $c eq '\\' { $esc = True }
            elsif $c eq $quote { $quote = '' }
            $i++; next;
        }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '#' {
            while $i < $n && @ch[$i] ne "\n" { $i++ }
            next;
        }
        # `==>`：两个 = 后跟 >
        if $c eq '=' && $i + 2 < $n && @ch[$i+1] eq '=' && @ch[$i+2] eq '>' {
            $last-feed = $i if $depth == 0;
            $i += 3;
            next;
        }
        if $depth == 0 {
            $semi-pos = $i if $c eq ';';
            # 裸 `=`（后一个字符不是 = 也不是 >）：`==` / `=>` / `==>` 不算
            if $c eq '=' && !($i + 1 < $n && (@ch[$i+1] eq '=' || @ch[$i+1] eq '>')) {
                $assign-pos = $i;
            }
        }
        if $c eq '(' || $c eq '[' || $c eq '{' { $depth++ }
        elsif $c eq ')' || $c eq ']' || $c eq '}' { $depth-- if $depth > 0 }
        $i++;
    }
    return $src if $last-feed < 0;
    # 之前的顶层 ; 或裸 = 会让整格括号改变语句结构 → 不改写
    return $src if $semi-pos >= 0 && $semi-pos < $last-feed;
    return $src if $assign-pos >= 0 && $assign-pos < $last-feed;
    # 含 heredoc（q:to / Q:to / qq:to）时不改写：字符串内部的 `==> x.say`
    # 不该被当成代码改写（宁可保留原编译错误）。
    return $src if $src ~~ /[ 'q' | 'Q' | 'qq' ] ':' 'to' /;

    # 解析最后一个 ==> 的右端：例程调用（可带参数）+ 方法调用
    my Str $after = $src.substr($last-feed + 3);
    my Str $t = $after.trim-leading;
    return $src if $t eq '' || $t !~~ /^ <[A..Za..z_]> /;
    my $name-m = $t ~~ /^ <[A..Za..z_]> <[A..Za..z0..9_-]>* /;
    my Str $routine = ~$name-m;

    my Str $r2 = $t.substr($routine.chars).trim-leading;
    my Str $args = '';
    if $r2.starts-with('(') {
        # 例程调用参数：括号平衡（跳过引号/注释/嵌套）
        my @a = $r2.comb;
        my Int $d = 0;
        my Str $q2 = '';
        my Bool $e2 = False;
        my Int $k = 0;
        my Bool $closed = False;
        while $k < @a.elems {
            my Str $cc = @a[$k];
            if $q2 ne '' {
                if $q2 eq '"' && $e2 { $e2 = False }
                elsif $q2 eq '"' && $cc eq '\\' { $e2 = True }
                elsif $cc eq $q2 { $q2 = '' }
                $k++; next;
            }
            if $cc eq q{'} || $cc eq q{"} { $q2 = $cc; $k++; next }
            if $cc eq '#' {
                while $k < @a.elems && @a[$k] ne "\n" { $k++ }
                next;
            }
            if $cc eq '(' { $d++ }
            elsif $cc eq ')' {
                $d--;
                if $d == 0 { $closed = True; $k++; last }
            }
            $k++;
        }
        return $src unless $closed;
        $args = $r2.substr(0, $k);
        $r2 = $r2.substr($k).trim-leading;
    }

    # 例程调用之后必须跟 `.方法`
    return $src unless $r2.starts-with('.');
    return $src unless $r2 ~~ /^ \. \s* <[A..Za..z_]> <[A..Za..z0..9_-]>* /;

    # 组装：(<原始直到例程调用>).方法部分
    my Str $head = $src.substr(0, $last-feed);          # 最后一个 ==> 之前
    my Str $sp   = $after.substr(0, $after.chars - $t.chars);  # ==> 与例程名之间的空白
    "({$head}==>{$sp}{$routine}{$args}){$r2}";
}

method terminate-decl-stmt(Str $src --> Str) {
    my Str $t = $src.trim;
    return $src unless $t ~~ DECL-STMT-START;
    return $src if $t.ends-with(';');
    my Str $last = $src.lines.grep({ .trim.chars }).tail // '';
    return $src if $last.contains('#');
    $src ~ ';';
}

method pure-decl(Str $src --> Hash) {
    my Str $t = $src.trim;
    return Nil unless $t.chars;

    # 0.106.2：扫描阶段会给 `use` 补分号，这里按「第一条语句」切，
    # 允许后面只跟注释；旧快照里没分号的写法也一并收编。
    if $t ~~ /^ use \s+ \S+ / {
        my Int $semi = self.use-semi-pos($t);
        my Str $one  = $semi >= 0 ?? $t.substr(0, $semi + 1) !! $t;
        my Str $tail = $semi >= 0 ?? $t.substr($semi + 1) !! '';
        return Nil unless $tail.trim ~~ /^ ['#' .*]? $/;
        $one = $one.subst(/\s* '#' .* $/, '') unless $semi >= 0;
        $one = $one.trim;
        $one ~= ';' unless $one.ends-with(';');
        return %( key => "use:$one", src => $one );
    }

    for <BEGIN INIT CHECK END START FIRST> -> $phaser {
        return Nil if $t ~~ / << $phaser >> /;
    }

    # 0.114.0：`our sub f {}` 也是顶层声明，但旧正则只认 `my`，于是它既
    # 进不了 @.decls（下一格看不见），又因为缺 `;` 连编译都过不去。
    # 0.125.0：扩展到 constant / enum / subset（S2c）。sub/class/role/grammar
    # 路径保持不变（要求纯声明格）；新类型允许混合格 — 截断到结束位置存。
    my $m = $t ~~ /^ [ ['my'|'our'] \s+ ]? [multi \s+]* (sub|class|role|grammar|constant|enum|subset) \s+ (\S+) /;
    return Nil unless $m;
    my Str $kind = ~$m[0];
    my Str $name = (~$m[1]).subst(/<[{;(]>.*$/, '');
    return Nil unless $name.chars;

    # ── sub：块查找 + 截断 src（支持混合格 S2b）───────────────────────
    if $kind eq 'sub' {
        # 1.41.0 / ADR-0096：签名默认值里也可能有花括号（如 :$h = '{a, b}'），
        # 不能拿 $t.index('{') 当函数体起点——否则会截断签名，导致后续每一格
        # prelude 重放残句而整段编译失败。只取括号/方括号外、引号外的第一个 '{'。
        my Int $open = self.find-body-open($t);
        return Nil if $open < 0;
        my @ch = $t.comb;
        my Int $n = @ch.elems;
        my Str $quote = '';
        my Bool $esc = False;
        my Int $depth = 0;
        my Int $i = $open;
        my Int $close = -1;
        while $i < $n {
            my Str $c = @ch[$i];
            if $quote ne '' {
                if $quote eq '"' && $esc { $esc = False }
                elsif $quote eq '"' && $c eq '\\' { $esc = True }
                elsif $c eq $quote { $quote = '' }
                $i++; next;
            }
            if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
            if $c eq '#' {
                while $i < $n && @ch[$i] ne "\n" { $i++ }
                next;
            }
            if $c eq '{' { $depth++ }
            elsif $c eq '}' {
                $depth--;
                if $depth == 0 { $close = $i; last }
            }
            $i++;
        }
        return Nil if $close < 0;
        # 0.126.0 / S2b：截断到 } 关闭，允许混合格（不再要求 tail 为空）
        my Str $decl-src = $t.substr(0, $close + 1).trim;
        $decl-src ~= ';' unless $decl-src.ends-with(';');
        return %( key => "{$kind}:{$name}", src => $decl-src, :name($name),
            is-type => False );
    }

    # ── class/role/grammar：保持原逻辑（纯声明格 + tail 检查）─────────
    if $kind eq any(<class role grammar>) {
        my Int $open = $t.index('{');
        return Nil unless $open.defined;
        my @ch = $t.comb;
        my Int $n = @ch.elems;
        my Str $quote = '';
        my Bool $esc = False;
        my Int $depth = 0;
        my Int $i = $open;
        my Int $close = -1;
        while $i < $n {
            my Str $c = @ch[$i];
            if $quote ne '' {
                if $quote eq '"' && $esc { $esc = False }
                elsif $quote eq '"' && $c eq '\\' { $esc = True }
                elsif $c eq $quote { $quote = '' }
                $i++; next;
            }
            if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
            if $c eq '#' {
                while $i < $n && @ch[$i] ne "\n" { $i++ }
                next;
            }
            if $c eq '{' { $depth++ }
            elsif $c eq '}' {
                $depth--;
                if $depth == 0 { $close = $i; last }
            }
            $i++;
        }
        return Nil if $close < 0;
        # class/role/grammar：原逻辑 — 要求纯声明格（tail 只允许注释或空）
        my Str $tail = $t.substr($close + 1).trim;
        return Nil if $tail.chars && $tail ne ';';
        return %( key => "{$kind}:{$name}", src => $t, :name($name),
            is-type => True );
    }

    # ── constant：到第一个顶层分号（或字符串结尾，constant 可不写分号）─
    elsif $kind eq 'constant' {
        my Int $end = self.find-top-level-semi($t);
        $end = $t.chars - 1 if $end < 0;
        my Str $src = $t.substr(0, $end + 1).trim;
        $src ~= ';' unless $src.ends-with(';');
        return %( key => "{$kind}:{$name}",
            src => $src, :name($name), is-type => False );
    }

    # ── enum：到 > 或 {} 或顶层分号 ────────────────────────────────
    elsif $kind eq 'enum' {
        my Int $end = -1;
        if $t ~~ /^ .* '<' / {
            $end = self.find-top-level-gt($t);
        }
        if $end < 0 {
            my Int $open = $t.index('{');
            if $open.defined && $open >= 0 {
                $end = self.find-block-close($t, $open);
            }
        }
        if $end < 0 {
            $end = self.find-top-level-semi($t);
        }
        $end = $t.chars - 1 if $end < 0;  # fallback：无分隔符到末尾
        my Str $src = $t.substr(0, $end + 1).trim;
        $src ~= ';' unless $src.ends-with(';');
        return %( key => "{$kind}:{$name}",
            src => $src, :name($name), is-type => False );
    }

    # ── subset：到 {} 或顶层分号 ────────────────────────────────────
    elsif $kind eq 'subset' {
        my Int $end = -1;
        my Int $open = $t.index('{');
        if $open.defined && $open >= 0 {
            $end = self.find-block-close($t, $open);
        }
        if $end < 0 {
            $end = self.find-top-level-semi($t);
        }
        $end = $t.chars - 1 if $end < 0;  # fallback：无分隔符到末尾
        my Str $src = $t.substr(0, $end + 1).trim;
        $src ~= ';' unless $src.ends-with(';');
        return %( key => "{$kind}:{$name}",
            src => $src, :name($name), is-type => False );
    }

    Nil;
}

method find-top-level-semi(Str $src --> Int) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Int $depth = 0;
    my Int $i = 0;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' { if $c eq $quote { $quote = '' }; $i++; next }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '#' { while $i < $n && @ch[$i] ne "\n" { $i++ }; next }
        if $c eq '{' | '(' | '<' { $depth++ }
        elsif $c eq '}' | ')' | '>' { $depth-- }
        elsif $c eq ';' && $depth == 0 { return $i }
        $i++;
    }
    return -1;
}

method find-top-level-gt(Str $src --> Int) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Int $depth = 0;
    my Int $i = 0;
    my Int $start = $src.index('<') // return -1;
    while $i < $start { $i++ }
    $depth = 1; $i++;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' { if $c eq $quote { $quote = '' }; $i++; next }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '<' { $depth++ }
        elsif $c eq '>' { $depth--; return $i if $depth == 0 }
        $i++;
    }
    return -1;
}

# 找过程体左花括号：跳过引号、注释以及 () / [] 内的默认值花括号。
method find-body-open(Str $src --> Int) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Bool $esc = False;
    my Int $depth = 0;
    my Int $i = 0;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' {
            if $quote eq '"' && $esc { $esc = False }
            elsif $quote eq '"' && $c eq '\\' { $esc = True }
            elsif $c eq $quote { $quote = '' }
            $i++; next;
        }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '#' {
            while $i < $n && @ch[$i] ne "\n" { $i++ }
            next;
        }
        if $c eq '(' || $c eq '[' { $depth++ }
        elsif $c eq ')' || $c eq ']' { $depth-- if $depth > 0 }
        elsif $c eq '{' && $depth == 0 { return $i }
        $i++;
    }
    return -1;
}

method find-block-close(Str $src, Int $open --> Int) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Int $depth = 0;
    my Int $i = $open;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' {
            if $c eq $quote { $quote = '' }
            $i++; next;
        }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '#' { while $i < $n && @ch[$i] ne "\n" { $i++ }; next }
        if $c eq '{' { $depth++ }
        elsif $c eq '}' { $depth--; return $i if $depth == 0 }
        $i++;
    }
    return -1;
}

method top-statements(Str $src --> List) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Bool $esc = False;
    my Int $depth = 0;
    my Int $start = 0;
    my @out;
    my Int $i = 0;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' {
            if $quote eq '"' && $esc { $esc = False }
            elsif $quote eq '"' && $c eq '\\' { $esc = True }
            elsif $c eq $quote { $quote = '' }
            $i++; next;
        }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '#' {
            while $i < $n && @ch[$i] ne "\n" { $i++ }
            next;
        }
        if $c eq '(' || $c eq '[' || $c eq '{' { $depth++ }
        elsif $c eq ')' || $c eq ']' || $c eq '}' { $depth-- if $depth > 0 }
        elsif $c eq ';' && $depth == 0 {
            @out.push($src.substr($start, $i - $start + 1));
            $start = $i + 1;
        }
        $i++;
    }
    @out.push($src.substr($start)) if $start < $n;
    @out.grep({ $_.trim.chars }).List;
}

method decls-in-cell(Str $src --> List) {
    my @out;
    for self.top-statements($src) -> Str $st {
        my %d = self.pure-decl($st) // %();
        next unless %d<key>;
        # 只收 sub / use。类型（class/role/grammar）与 constant/enum/subset 的
        # 声明体是**声明期求值**的，混合格每格重放会把副作用带进后续每一格 ——
        # 这是 ADR-0050 与 t/18 第 21/23 条的红线（`class Mixed {…}; …` 不被
        # 缓存、含 phaser 的声明不被缓存），这里不为补全去破它。
        my Str $kind = %d<key>.Str.split(':')[0];
        next unless $kind eq 'sub' || $kind eq 'use';
        @out.push(%d);
    }
    @out.List;
}

# 1.42.0 / ADR-0097：在顶层分号处切开的多行 use 也能完整识别（含换行），
# 且用 use-semi-pos 避开引号/注释/<> 词引用内部的 `;`。
method collect-uses(Str $code --> List) {
    my @found;
    for self.top-statements($code) -> Str $st {
        my Str $t = $st.trim;
        next unless $t ~~ /^ use \s+ \S+ /;
        my Int $semi = self.use-semi-pos($t);
        next if $semi < 0;
        my Str $one = $t.substr(0, $semi + 1).trim;
        next unless $one.chars;
        @found.push(%( key => "use:$one", src => $one ));
    }
    @found.List;
}

# 从换行位置向后跳过空白与注释行，看下一个有效字符是否是 `:` 或 `,`
#（use 参数延续行的标志）；注释起始位置调用时先看注释之后的行。
method use-continues-after(Str $src, Int $pos --> Bool) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Int $i = $pos;
    while $i < $n && @ch[$i] ne "\n" { $i++ }
    while $i < $n {
        my Str $c = @ch[$i];
        if $c eq ' ' || $c eq "\t" || $c eq "\r" || $c eq "\n" { $i++; next }
        if $c eq '#' {
            while $i < $n && @ch[$i] ne "\n" { $i++ }
            next;
        }
        return True if $c eq ':' || $c eq ',';
        return False;
    }
    return False;
}

# 找单条 `use` 语句的顶层分号：跳过引号（含转义）、注释、() / [] / {} 以及
# <...> 词引用（如 :tags<;>）内部的分号。找不到返回 -1。
method use-semi-pos(Str $src --> Int) {
    my @ch = $src.comb;
    my Int $n = @ch.elems;
    my Str $quote = '';
    my Bool $esc = False;
    my Int $depth = 0;
    my Int $i = 0;
    while $i < $n {
        my Str $c = @ch[$i];
        if $quote ne '' {
            if $quote eq '"' && $esc { $esc = False }
            elsif $quote eq '"' && $c eq '\\' { $esc = True }
            elsif $c eq $quote { $quote = '' }
            $i++; next;
        }
        if $c eq q{'} || $c eq q{"} { $quote = $c; $i++; next }
        if $c eq '#' {
            while $i < $n && @ch[$i] ne "\n" { $i++ }
            next;
        }
        if $c eq '(' || $c eq '[' || $c eq '{' || $c eq '<' { $depth++ }
        elsif $c eq ')' || $c eq ']' || $c eq '}' || $c eq '>' { $depth-- if $depth > 0 }
        elsif $c eq ';' && $depth == 0 { return $i }
        $i++;
    }
    return -1;
}
