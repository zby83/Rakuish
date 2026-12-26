unit module Rakuish::REPL::ArgComplete;

# Rakuish::REPL::ArgComplete —— 普通函数参数补全与签名目标定位（1.43.0 / ADR-0098；1.44.0 / ADR-0099 多重载）
#
# 纯函数模块：不做 EVAL、不内省、不读文件、不发 RPC；签名文本由调用方注入。
#   · 引擎 Session：参数补全传 `&sig-of`（只读 `%!sym-core-sig` / `%!use-sym-sig` / `@.decls`）；
#   · 父侧 Keymap：签名提示用同一个 `call-context` 定位光标所在调用的被调函数名。
#
# 与 DslComplete 的关系：
#   DslComplete 继续负责 DSL 目录里的 50 个函数（含枚举值白名单），排在前面优先接管；
#   本模块只接管不在 DSL 目录命中里的普通 sub（会话 `sub`、use 导入 sub、CORE 预热表 sub）。
#
# 约定（与 DslComplete / Shell 一致）：返回「完整替换前缀」（0..光标），不返回局部后缀。
# 候选形态与 DSL 对齐：
#   具名参数 → `:name`（`&` sigil 例外保留 `:&cb` 写法，与 DslComplete 一致）；
#   位置参数 → 参数名占位符 `$x` / `@xs` / `%opts`（`\what` 归一为 `$what`，用户补值时覆盖）；
#   `*@rest` / `**@b` / `+values` / `|c` / `*:%opts` 这类吞参占位不补（猜占位没有信息量）。
#   位置序号只数前面的**非具名**段：`:opt(1), ` 之后第一个位置参数仍是第 1 个位置参数。

# 解析缓存：sig 文本（<=120 字符，内容寻址）→ 解析后的参数表。纯函数记忆化，行为无状态。
my %PARSED;
my constant CONTROL-KW = set <if unless while until for given when loop with without do try else elsif>;

# 名字字符判定：Raku `\w` 加连字符 `-`（避免 `<[...]>` 与量词组合的字符类歧义）。
my sub is-name-char(Str $c --> Bool) {
    so ($c ~~ /\w/) || $c eq '-'
}

# 顶层逗号切分：跳过引号（含转义）与 ()[]{} 嵌套深度内的逗号。
my sub split-top-level(Str $text --> Array) {
    my @out;
    my @c = $text.comb;
    my Int $n = @c.elems;
    my Int $depth = 0;
    my Str $q = '';
    my Str $cur = '';
    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $q.chars {
            $cur ~= $ch;
            if $ch eq '\\' && $i + 1 < $n {
                $cur ~= @c[$i + 1];
                $i += 2;
                next;
            }
            $q = '' if $ch eq $q;
            $i++;
            next;
        }
        if $ch eq q{'} || $ch eq '"' {
            $q = $ch; $cur ~= $ch; $i++; next;
        }
        if $ch eq '(' || $ch eq '[' || $ch eq '{' { $depth++; $cur ~= $ch; $i++; next }
        if $ch eq ')' || $ch eq ']' || $ch eq '}' { $depth-- if $depth > 0; $cur ~= $ch; $i++; next }
        if $ch eq ',' && $depth == 0 {
            @out.push($cur); $cur = ''; $i++; next;
        }
        $cur ~= $ch;
        $i++;
    }
    @out.push($cur);
    @out
}

# 截取签名串 `(...)` 内的参数列表文本（去掉 `-->` 返回类型与外层括号）。
my sub sig-inner(Str $sig --> Str) {
    my Int $lp = $sig.index('(');
    return '' unless $lp.defined;
    my @c = $sig.comb;
    my Int $n = @c.elems;
    my Int $depth = 0;
    my Str $q = '';
    my Int $close = -1;
    my Int $i = $lp;
    while $i < $n {
        my Str $ch = @c[$i];
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
            $i++; next;
        }
        if $ch eq q{'} || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '(' { $depth++ }
        elsif $ch eq ')' {
            $depth--;
            if $depth == 0 { $close = $i; last }
        }
        $i++;
    }
    my Int $end = $close > $lp ?? $close !! $n;
    my Str $inner = $sig.substr($lp + 1, $end - $lp - 1);

    # 去掉顶层 `-->` 返回类型（默认值表达式括号里的 `-->` 不算）
    my @ic = $inner.comb;
    $depth = 0; $q = ''; $i = 0;
    my Int $m = @ic.elems;
    while $i < $m {
        my Str $ch = @ic[$i];
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
            $i++; next;
        }
        if $ch eq q{'} || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '(' || $ch eq '[' || $ch eq '{' { $depth++; $i++; next }
        if $ch eq ')' || $ch eq ']' || $ch eq '}' { $depth-- if $depth > 0; $i++; next }
        if $depth == 0 && $inner.substr($i, 3) eq '-->' {
            return $inner.substr(0, $i);
        }
        $i++;
    }
    $inner
}

# 从单个参数段里解析参数 token。跳过默认值里的引号字符串，只在段首参数说明部分找。
# 返回 %( named => Bool, slurpy => Bool, bare => Str, cand => Str ) 或 %()。
my sub parse-segment(Str $raw --> Hash) {
    my Str $s = $raw.trim;
    return %() unless $s.chars;
    return %() if $s.starts-with('|') || $s.starts-with('+');   # capture / 无 sigil 吞参

    my @c = $s.comb;
    my Int $n = @c.elems;
    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $ch eq q{'} || $ch eq '"' {
            my Str $qq = $ch;
            $i++;
            while $i < $n {
                if @c[$i] eq '\\' { $i += 2; next }
                last if @c[$i] eq $qq;
                $i++;
            }
            $i++;
            next;
        }

        # 具名：`:$name` / `Bool :$name` / `:%opts` / `:&cb`（可带 `:!`）
        if $ch eq ':' {
            my Int $k = $i + 1;
            $k++ if $k < $n && @c[$k] eq '!';
            if $k < $n && (@c[$k] eq '$' || @c[$k] eq '@' || @c[$k] eq '%' || @c[$k] eq '&') {
                my Int $sig-idx = $k;
                $k++;    # 跳过 sigil
                my Int $st = $k;
                $k++ while $k < $n && is-name-char(@c[$k]);
                my Str $bare = @c[$st ..^ $k].join;
                return %() unless $bare.chars;
                # `*:%opts`（冒号前紧贴 *）是吞名参数：自身名字 `opts` 不是业务选项，不补。
                my Int $p = $i - 1;
                $p-- while $p >= 0 && @c[$p] eq ' ';
                return %() if $p >= 0 && @c[$p] eq '*';
                my Str $sigil = @c[$sig-idx].Str;
                my Str $cand = $sigil eq '&' ?? ':&' ~ $bare !! ':' ~ $bare;
                return %( named => True, slurpy => False, bare => $bare, cand => $cand );
            }
            $i++;
            next;
        }

        # 位置参数：`$x` / `Int $x` / `&code`；跳过 `*@rest` 吞参
        if $ch eq '$' || $ch eq '@' || $ch eq '%' || $ch eq '&' {
            my Int $p = $i - 1;
            $p-- while $p >= 0 && @c[$p] eq ' ';
            return %() if $p >= 0 && @c[$p] eq '*';
            my Int $k = $i + 1;
            $k++ if $k < $n && (@c[$k] eq '!' || @c[$k] eq '.');
            my Int $st = $k;
            $k++ while $k < $n && is-name-char(@c[$k]);
            my Str $bare = @c[$st ..^ $k].join;
            return %() unless $bare.chars;
            return %( named => False, slurpy => False, bare => $bare, cand => $ch ~ $bare );
        }

        # `\what`（签名 gist 里的参数标记）：调用点应填表达式，候选给 `$what` 占位
        if $ch eq '\\' && $i + 1 < $n && @c[$i + 1] ~~ /\w/ {
            my Int $k = $i + 1;
            my Int $st = $k;
            $k++ while $k < $n && @c[$k] ~~ /\w/;
            my Str $bare = @c[$st ..^ $k].join;
            my Int $p = $i - 1;
            $p-- while $p >= 0 && @c[$p] eq ' ';
            return %() if $p >= 0 && @c[$p] eq '*';
            return %( named => False, slurpy => False, bare => $bare, cand => '$' ~ $bare );
        }

        $i++;
    }
    %()
}

# 把一条签名摘要解析成 { pos => [...], named => [ { :name, :bare, :cand } ... ] }。
our sub parse-sig-params(Str $sig --> Hash) is export {
    return %( pos => [], named => [] ) unless $sig.chars && $sig.contains('(');
    return %PARSED{$sig} if %PARSED{$sig}:exists;
    %PARSED = %() if %PARSED.elems > 256;

    my @pos;
    my @named;
    my %seen-pos;
    my %seen-named;
    for split-top-level(sig-inner($sig)).List -> $seg {
        my %p = parse-segment($seg.Str);
        next unless %p<named>:exists;
        if %p<named> {
            my Str $bare = %p<bare>;
            next if %seen-named{$bare}++;
            @named.push(%( name => $bare, bare => $bare, cand => %p<cand> ));
        }
        else {
            my Str $cand = %p<cand>;
            next if %seen-pos{$cand}++;
            @pos.push($cand);
        }
    }
    my $res = %( pos => @pos.List, named => @named.List );
    %PARSED{$sig} = $res;
    $res
}

# 光标前文本的「当前函数调用上下文」。
# 只认紧贴标识符的未闭合 `(`（`foo(`），跳过 `:param(` 具名值括号、控制流关键字括号与纯分组括号；
# 找到最内层真实调用括号后不再向外穿透（内层是未知调用时也不把外层参数名塞进来）。
# 返回字段：callee / open / arg-index（前面非具名段个数）/ seg（左裁空白）/ head / used。
our sub call-context(Str $pre --> Hash) is export {
    my @c = $pre.comb;
    my Int $n = @c.elems;
    my @stack;
    my Str $q = '';
    my Bool $comment = False;
    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $comment { $comment = False if $ch eq "\n"; $i++; next }
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
            $i++; next;
        }
        if $ch eq '#' { $comment = True; $i++; next }
        if $ch eq q{'} || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '(' { @stack.push($i) }
        elsif $ch eq ')' && @stack { @stack.pop }
        $i++;
    }
    return %() unless @stack;

    my Int $open = -1;
    my Str $callee = '';
    while @stack {
        my Int $cand-open = @stack.pop;
        my Int $j = $cand-open;
        $j-- while $j > 0 && (@c[$j - 1] ~~ /\w/ || @c[$j - 1] eq '-' || @c[$j - 1] eq ':');
        my Str $cw = @c[$j ..^ $cand-open].join;
        next unless $cw.chars;
        next if $j > 0 && @c[$j - 1] eq ':';              # `:param(` 不是被调函数
        next unless $cw ~~ /^ \w [ \w | '-' ]* [ '::' \w [ \w | '-' ]* ]* $/;
        next if CONTROL-KW{$cw};                         # `if (` / `for (` 分组括号
        $open = $cand-open;
        $callee = $cw;
        last;
    }
    return %() unless $open >= 0 && $callee.chars;

    my @segs = split-top-level($pre.substr($open + 1)).List;
    my Int $idx = @segs.elems - 1;
    my Int $pos-count = 0;
    my %used;
    for @segs[0 ..^ $idx] -> $raw {
        my Str $s = $raw.Str.trim;
        next unless $s.chars;
        # 字符串字面量先剥掉，避免默认值/字符串里的 `:foo` 被误记成已写具名参数
        my Str $clean = $s.subst(/ "'" <-[']>* "'" /, '', :g)
                          .subst(/ '"' <-["]>* '"' /, '', :g);
        my $m1 = $clean.match(/^ ':' '!'? ([ \w | '-' ]+) /);
        my $m2 = $clean.match(/^ ([ \w | '-' ]+) \s* '=>' /);
        if $m1.defined {
            %used{$m1[0].Str} = True;
        }
        elsif $m2.defined {
            %used{$m2[0].Str} = True;
        }
        unless $clean.starts-with(':') || $m2.defined {
            $pos-count++;
        }
    }

    my Str $raw = @segs[$idx].Str;
    my Str $lead = ($raw ~~ /^ (\s*) /) ?? ~$0 !! '';
    my Str $seg = $raw.substr($lead.chars);
    my Str $head = $pre.substr(0, $pre.chars - $seg.chars);
    %( callee => $callee, open => $open, arg-index => $pos-count,
       seg => $seg, head => $head, used => %used )
}

# 普通函数参数补全：&sig-of(Str $name --> Str) 由调用方注入（只读内存签名源）；
# 可选 :&sigs-of(Str $name --> List) 注入同一被调名的全部候选签名（1.44.0 / ADR-0099）。
# 有非空 :&sigs-of 列表时：位置占位取第一个覆盖第 idx 位的候选签名，具名参数跨签名按
# 首次出现顺序合并；列表为空或不可用时回退 &sig-of 单签名，行为与 1.43.0 完全一致。
our sub arg-completions(Str $line, Int $pos, &sig-of, :&sigs-of --> List) is export {
    my Int $at = ($pos max 0) min $line.chars;
    return () if $at <= 0 || $line.starts-with('!');
    my Str $pre = $line.substr(0, $at);
    my %ctx = call-context($pre);
    return () unless %ctx<callee>:exists;

    my Str $callee = %ctx<callee>.Str;
    my @sigs;
    if ?&sigs-of {
        my $got = try { &sigs-of($callee) };
        @sigs = ($got // ()).List
            .grep({ $_.defined && $_.Str.chars && $_.Str.contains('(') })
            .map(*.Str).unique.List;
    }
    unless @sigs.elems {
        my Str $sig = (&sig-of($callee) // '').Str;
        @sigs = ($sig,).List if $sig.chars && $sig.contains('(');
    }
    return () unless @sigs.elems;

    my Str $seg = %ctx<seg>;
    my Str $head = %ctx<head>;
    # 字符串、数组/块、嵌套表达式、值里的括号内不接管：交给路径 / SQL / 变量 / 名字补全
    return () if $seg.contains(q{'}) || $seg.contains(q{"})
        || $seg.contains('(') || $seg.contains(')')
        || $seg.contains('[') || $seg.contains(']')
        || $seg.contains('{') || $seg.contains('}');

    my @parsed = @sigs.map({ parse-sig-params($_) }).List;
    my @named-all;
    my %seen-named;
    for @parsed -> %p {
        for %p<named>.List -> %np {
            my Str $nm = %np<name>.Str;
            next if %seen-named{$nm}++;
            @named-all.push(%np);
        }
    }
    my %used = %ctx<used>.Hash;
    my @named = @named-all.grep({ !%used{.<name>} });

    # ① 具名前缀：`:` / `:re` / `:!re`（无正则捕获，直接逐字符校验片段）
    if $seg.starts-with(':') {
        my Str $body = $seg.substr(1);
        my Str $bang = '';
        if $body.starts-with('!') {
            $bang = '!';
            $body = $body.substr(1);
        }
        if $body ~~ /^ [ \w | '-' ]* $/ {
            my @cand = @named
                .map({ $bang eq '!' ?? ':!' ~ .<bare> !! .<cand> })
                .grep({ .starts-with($seg) })
                .unique.sort;
            return @cand.map({ $head ~ $_ }).List if @cand.elems;
            return ();
        }
    }

    # ② 空参数位：下一个位置参数占位 + 未写过的具名参数（签名顺序，去重）
    if $seg.chars == 0 {
        my Int $idx = %ctx<arg-index>.Int;
        my Str $next-pos = '';
        for @parsed -> %p {
            my @pos = %p<pos>.List;
            if $idx < @pos.elems {
                $next-pos = @pos[$idx].Str;
                last;
            }
        }
        my @cand;
        @cand.push($next-pos) if $next-pos.chars;
        @cand.push(|@named.map(*<cand>));
        my @uniq = @cand.unique;
        return @uniq.head(60).map({ $head ~ $_ }).List if @uniq.elems;
        return ();
    }

    # ③ 其它输入（`$var`、数字、裸词值……）：不抢变量与值补全
    ();
}

# 显式签名提示的目标函数名（V-448）：优先取光标所在未闭合调用的被调名；
# 不在调用括号里时取光标处（或光标左侧紧邻）的标识符。只定位名字，不查表不内省。
our sub sig-target-name(Str $line, Int $pos --> Str) is export {
    my Int $at = ($pos max 0) min $line.chars;
    return '' if $at <= 0 || $line.starts-with('!');
    my Str $pre = $line.substr(0, $at);
    my %ctx = call-context($pre);
    return %ctx<callee>.Str if %ctx<callee>:exists;

    my @c = $line.comb;
    my Int $s = $at;
    $s-- while $s > 0 && (@c[$s - 1] ~~ /\w/ || @c[$s - 1] eq '-' || @c[$s - 1] eq ':');
    my Int $e = $at;
    $e++ while $e < @c.elems && (@c[$e] ~~ /\w/ || @c[$e] eq '-' || @c[$e] eq ':');
    return '' if $e <= $s;
    my Str $w = @c[$s ..^ $e].join;
    $w = $w.subst(/ ':'+ $/, '');
    return '' unless $w ~~ /^ \w [ \w | '-' ]* [ '::' \w [ \w | '-' ]* ]* $/;
    $w
}

# ── 1.45.0 / ADR-0100：当前参数高亮（B）与参数候选类型/默认值（D）纯函数 ──
# 归一化与 Keymap 提示条完全一致（折叠空白、去控制字符、trim），保证高亮偏移
# 与画到屏幕上的签名文本逐字符对齐。
my sub clean-sig-text(Str $sig --> Str) {
    $sig.subst(/\s+/, ' ', :g).subst(:g, /<:Cc>/, '').trim
}

# 顶层 `-->` 返回类型起点（默认值括号/引号内的 `-->` 不算），没有则 -1。
my sub top-level-arrow-offset(Str $inner --> Int) {
    my @c = $inner.comb;
    my Int $n = @c.elems;
    my Int $depth = 0;
    my Str $q = '';
    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
            $i++; next;
        }
        if $ch eq q{'} || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '(' || $ch eq '[' || $ch eq '{' { $depth++; $i++; next }
        if $ch eq ')' || $ch eq ']' || $ch eq '}' { $depth-- if $depth > 0; $i++; next }
        if $depth == 0 && $inner.substr($i, 3) eq '-->' { return $i }
        $i++;
    }
    -1
}

# 把一条签名的非吞参参数解析成有序元数据列表（顺序与 parse-sig-params 的位置/具名一致）：
#   start / end : 「类型 + 参数名」在归一化签名串里的半开区间（用于 B 高亮，不含默认值）；
#   named / bare / cand : 与 parse-segment / arg-completions 候选一致的判定与拼写；
#   type / default / detail : 参数类型、默认值（≤32 字符）与菜单右侧灰色详情（≤40 字符）。
our sub param-segments-info(Str $sig --> List) is export {
    my Str $clean = clean-sig-text($sig);
    return ().List unless $clean.chars;
    my Int $lp = $clean.index('(');
    return ().List unless $lp.defined;
    my @c = $clean.comb;
    my Int $n = @c.elems;
    my Int $depth = 0;
    my Str $q = '';
    my Int $close = -1;
    my Int $i = $lp;
    while $i < $n {
        my Str $ch = @c[$i];
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
            $i++; next;
        }
        if $ch eq q{'} || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '(' { $depth++ }
        elsif $ch eq ')' {
            $depth--;
            if $depth == 0 { $close = $i; last }
        }
        $i++;
    }
    my Int $inner-start = $lp + 1;
    my Int $inner-end = $close > $lp ?? $close !! $n;
    return ().List if $inner-end <= $inner-start;
    my Str $inner = $clean.substr($inner-start, $inner-end - $inner-start);
    my Int $ar = top-level-arrow-offset($inner);
    my Int $ilen = $ar >= 0 ?? $ar !! $inner.chars;
    my @ic = $inner.comb;

    # 带内层相对偏移的顶层逗号切分（数组引用防止 push 展平）
    my @segs;
    $depth = 0; $q = ''; $i = 0;
    my Int $seg-st = 0;
    while $i < $ilen {
        my Str $ch = @ic[$i];
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
            $i++; next;
        }
        if $ch eq q{'} || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '(' || $ch eq '[' || $ch eq '{' { $depth++; $i++; next }
        if $ch eq ')' || $ch eq ']' || $ch eq '}' { $depth-- if $depth > 0; $i++; next }
        if $ch eq ',' && $depth == 0 {
            @segs.push([$seg-st, $i]);
            $seg-st = $i + 1;
        }
        $i++;
    }
    @segs.push([$seg-st, $ilen]) if $seg-st < $ilen;

    my @out;
    for @segs -> $pair {
        my Int $rs = $pair[0].Int;
        my Int $re = $pair[1].Int;
        next unless $re > $rs;
        my Str $raw = $inner.substr($rs, $re - $rs);
        my %p = parse-segment($raw);
        next unless %p<named>:exists;
        next if %p<slurpy>;
        my Int $lead = 0;
        $lead++ while $lead < $raw.chars && $raw.substr($lead, 1) ~~ /\s/;
        my Str $t-clean = $raw.substr($lead).trim-trailing;
        my @tc = $t-clean.comb;
        my Int $tn = @tc.elems;

        # 参数 token 末尾（扫描规则与 parse-segment 一致，跳过默认值引号串）
        my Int $j = 0;
        my Int $tok-st = -1;
        my Int $tok-end = -1;
        while $j < $tn {
            my Str $ch = @tc[$j];
            if $ch eq q{'} || $ch eq '"' {
                my Str $qq = $ch;
                $j++;
                while $j < $tn {
                    if @tc[$j] eq '\\' { $j += 2; next }
                    last if @tc[$j] eq $qq;
                    $j++;
                }
                $j++;
                next;
            }
            if $ch eq ':' {
                my Int $k = $j + 1;
                $k++ if $k < $tn && @tc[$k] eq '!';
                if $k < $tn && (@tc[$k] eq '$' || @tc[$k] eq '@' || @tc[$k] eq '%' || @tc[$k] eq '&') {
                    $tok-st = $j;
                    $k++;
                    $k++ while $k < $tn && is-name-char(@tc[$k]);
                    $tok-end = $k;
                    last;
                }
                $j++;
                next;
            }
            if $ch eq '$' || $ch eq '@' || $ch eq '%' || $ch eq '&' {
                $tok-st = $j;
                my Int $k = $j + 1;
                $k++ if $k < $tn && (@tc[$k] eq '!' || @tc[$k] eq '.');
                $k++ while $k < $tn && is-name-char(@tc[$k]);
                $tok-end = $k;
                last;
            }
            if $ch eq '\\' && $j + 1 < $tn && @tc[$j + 1] ~~ /\w/ {
                $tok-st = $j;
                my Int $k = $j + 1;
                $k++ while $k < $tn && @tc[$k] ~~ /\w/;
                $tok-end = $k;
                last;
            }
            $j++;
        }
        next unless $tok-st >= 0 && $tok-end > $tok-st;

        my Str $type = $t-clean.substr(0, $tok-st).trim;
        my Str $default = '';
        my Int $k = $tok-end;
        $depth = 0; $q = '';
        while $k < $tn {
            my Str $ch = @tc[$k];
            if $q.chars {
                if $ch eq '\\' { $k += 2; next }
                $q = '' if $ch eq $q;
                $k++; next;
            }
            if $ch eq q{'} || $ch eq '"' { $q = $ch; $k++; next }
            if $ch eq '(' || $ch eq '[' || $ch eq '{' { $depth++; $k++; next }
            if $ch eq ')' || $ch eq ']' || $ch eq '}' { $depth-- if $depth > 0; $k++; next }
            if $ch eq '=' && $depth == 0 {
                my Int $pn = $k - 1;
                $pn-- while $pn >= 0 && @tc[$pn] eq ' ';
                my Str $prev = $pn >= 0 ?? @tc[$pn] !! '';
                my Str $next = $k + 1 < $tn ?? @tc[$k + 1] !! '';
                unless $prev eq '=' || $prev eq '!' || $prev eq '<' || $prev eq '>' || $prev eq ':'
                    || $next eq '=' || $next eq '>' || $next eq '~' {
                    $default = $t-clean.substr($k + 1).trim;
                    last;
                }
            }
            $k++;
        }
        $default = $default.substr(0, 29) ~ '...' if $default.chars > 32;
        my Str $detail = $type.chars && $default.chars ?? "$type = $default"
                        !! ($type.chars ?? $type !! ($default.chars ?? "= $default" !! ''));
        $detail = $detail.substr(0, 37) ~ '...' if $detail.chars > 40;
        my Int $s-abs = $inner-start + $rs + $lead;
        my Int $e-abs = $inner-start + $rs + $lead + $tok-end;
        @out.push(%(
            start   => $s-abs,
            end     => $e-abs,
            named   => %p<named>.Bool,
            bare    => %p<bare>.Str,
            cand    => %p<cand>.Str,
            type    => $type,
            default => $default,
            detail  => $detail,
        ));
    }
    @out.List
}

# 当前参数高亮区间：光标段为 `:name`（或 `:!name` / `:na` 前缀）时匹配具名参数（精确优先、其次前缀）；
# 否则按非具名位置序号 $arg-index 取第 idx 个位置参数。找不到返回空 List。
our sub active-param-span(Str $sig, Int $arg-index, Str $seg --> List) is export {
    my @info = param-segments-info($sig).List;
    return ().List unless @info.elems;
    if $seg.starts-with(':') {
        my $m = $seg.match(/^ ':' '!'? ([ \w | '-' ]*) /);
        return ().List unless $m.defined;
        my Str $nm = $m[0].Str;
        return ().List unless $nm.chars;
        my @named = @info.grep(-> %it { %it<named> }).List;
        for @named -> %it {
            return (%it<start>.Int, %it<end>.Int).List if %it<bare>.Str eq $nm;
        }
        for @named -> %it {
            return (%it<start>.Int, %it<end>.Int).List if %it<bare>.Str.starts-with($nm);
        }
        return ().List;
    }
    my @pos = @info.grep(-> %it { !%it<named> }).List;
    return ().List unless $arg-index >= 0 && $arg-index < @pos.elems;
    my %it = @pos[$arg-index].Hash;
    (%it<start>.Int, %it<end>.Int).List
}

# 菜单参数候选右侧的类型/默认值详情：只接管普通参数占位（`:name` / `:!name` / `$x` 等），
# 返回该参数在签名列表里首个非空 detail；不修改候选插入串本身。
our sub param-candidate-detail(Str $raw, :&sigs-of --> Str) is export {
    return '' unless $raw.chars;
    return '' if $raw ~~ /\s$/;
    return '' if $raw.starts-with('!');
    return '' unless $raw.contains('(');
    return '' unless ?&sigs-of;
    my Str $clean = $raw.subst(:g, /<:Cc>/, '').trim;
    return '' unless $clean.chars;
    my %ctx = call-context($clean);
    return '' unless %ctx<callee>:exists;
    my Str $callee = %ctx<callee>.Str;
    my Str $seg = %ctx<seg>.Str;
    my Bool $is-named = so ($seg ~~ /^ ':' '!'? [ \w | '-' ]+ $/);
    my Bool $is-pos   = so ($seg ~~ /^ [ '$' | '@' | '%' | '&' ] [ \w | '-' ]+ $/);
    return '' unless $is-named || $is-pos;
    my Str $want-bare = $is-named ?? $seg.subst(/^ ':' '!'? /, '') !! '';

    my $got = try { &sigs-of($callee) };
    return '' unless $got.defined;
    my @sigs = $got.List.map({ $_.defined ?? $_.Str !! '' })
        .grep({ .chars && .contains('(') }).unique.List;
    return '' unless @sigs.elems;

    for @sigs -> $sg {
        for param-segments-info($sg).List -> %info {
            if $is-named {
                next unless %info<named>;
                next unless %info<bare>.Str eq $want-bare;
            }
            else {
                next if %info<named>;
                next unless %info<cand>.Str eq $seg;
            }
            my Str $d = %info<detail>.Str;
            return $d if $d.chars;
        }
    }
    ''
}
