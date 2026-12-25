unit module Rakuish::REPL::DslComplete;

# 1.39.0 / ADR-0094 —— Rakuish::DSL 函数补全（纯函数，零 EVAL）
#
# 解决三件事（写 DSL 代码时 Tab 什么也给不出来）：
#   1. 名字：`bind-ses<Tab>` → `bind-session`。DSL 导出的 sub 名进会话名字补全
#      （Session::Completion 上下文 3），与 Shell 命令同名的（`ls` / `read` /
#      `write` …）仍由 Shell 补「带空格命令形态」，不抢命令位。
#   2. 参数名：`ls(<Tab>` → `$p` `:all` `:recursive` `:max-depth` …；已写过的
#      具名参数不再列出，位置参数按当前参数序号给（第二个参数位不会重复给 `$p`）。
#   3. 枚举值：`:type<<Tab>` / `:type('<Tab>` / `type => '<Tab>` → 该参数的取值
#      白名单（chart :type/:to/:backend、open-db :engine、seek :engine、
#      stream :format —— 只有真正是有限枚举的 6 处，别的一律不猜）。
#
# 数据源只有一份：`Rakuish::Doc::dsl-catalog()`（与 `doc dsl` / `rakuish doc`
# 同源）。签名是展示用的签名串，这里只做词法解析（切出参数 token），不做
# 类型推断、不 EVAL、不读 `Rakuish::DSL` 源码。解析结果进程内缓存一次。
#
# 约定：返回「完整替换前缀」（0..光标），与 Shell / 方法名 / SQL 补全一致。
# 边界：字符串里、嵌套括号里、非 DSL 函数一律返回空，让路径 / SQL / 方法 /
#      会话名字补全原样工作。`!` 外部命令行不管。

use Rakuish::Doc;

# 有限枚举白名单（来源：各模块自身校验的取值表，不是猜的）：
#   chart :type   — Chart.rakumod `$t eq 'bar'|'line'|'scatter'|'hist'`
#   chart :to     — Chart.rakumod `auto | html | svg | png | dumb | term(=text)`
#   chart :backend — Chart/Backend 注册名（native / terminal / gnuplot / py / plotext / quickcharts）
#   open-db :engine — DSL.rakumod 报错原文「可选 duckdb / sqlite」
#   seek :engine  — Search.rakumod `< auto rg rak builtin >`
#   stream :format — Data::Stream.rakumod TEXT-FORMATS
my constant %ENUM = (
    'chart'   => {
        'type'    => <bar line scatter hist>,
        'to'      => <auto html svg png dumb text>,
        'backend' => <auto native terminal gnuplot py plotext quickcharts>,
    },
    'open-db' => { 'engine' => <duckdb sqlite> },
    'seek'    => { 'engine' => <auto rg rak builtin> },
    'stream'  => { 'format' => <lines csv tsv json jsonl pattern> },
);

# 解析缓存：name => { :@pos（位置参数候选）, :@named（{ :name, :bare, :cand, :type }） }
my %PARAMS;
my Bool $loaded = False;

# 从签名串切参数 token。签名的写法五花八门：
#   `ls($p = '.', Bool :$all = False --> List)`
#   `seek(IO::Path(Str) $root, %spec, Str :$engine = '' --> Result)`
#   `read(...)` 多行重载签名 → 每行分别切，参数合并去重。
#   `stream($x, ... :@names, ... :%headers = {}, :%csv-options = {} --> Stream)`
# 只认「`:`/`*` 前缀 + sigil + 名字」这一个形态；默认值里出现的 sigil 不会误中，
# 因为每段在第一个 sigil token 处就停了。
my sub parse-signature(Str $sig --> List) {
    my @out;
    for $sig.lines -> $ln {
        my Str $l = $ln.trim;
        next unless $l.contains('(');
        my Int $open = $l.index('(') // -1;
        my Int $close = $l.rindex(')') // -1;
        my Str $inner = $close > $open
            ?? $l.substr($open + 1, $close - $open - 1)
            !! $l.substr($open + 1);

        for $inner.split(',') -> $seg {
            my Str $s = $seg.trim;
            $s = $s.subst(/ '-->' .* $/, '').trim;
            next unless $s.chars;
            # `-->` 之后是返回类型，不含参数；`where` 约束整段跳过也不影响。
            # 捕获用位置序号（`$<named>=(':')?` 这种写法 Rakudo 不认，会把
            # 名字/类型全捕成空串 → 候选里混进空串）。
            my $m = $s ~~ / (':')? ('*')? (<[$@%&]>) (<[\w\-]>+) /;
            next unless $m;
            my Bool $named  = $0.defined;
            my Bool $slurpy = $1.defined;
            my Str $sigil   = ~$2;
            my Str $bare    = ~$3;
            # 具名参数的类型（`Bool :$all` 的 Bool）只用来判断「否定形态」；
            # 当前不提供 `:!name` 的 Bool 限定，字段留给测试与将来扩展。
            my Str $type = ($s ~~ / ^ (<[A..Z]> <[\w: ]>*) \s+ ':' /) ?? ~$0.trim !! '';
            if $named {
                my Str $cand = $sigil eq '&' ?? ':' ~ '&' ~ $bare !! ':' ~ $bare;
                @out.push(%( :named(True), :pos(False), :slurpy($slurpy), :name($bare),
                              :cand($cand), :type($type) ));
            }
            else {
                @out.push(%( :named(False), :pos(True), :slurpy($slurpy), :name($bare),
                              :cand($sigil ~ $bare), :type($type) ));
            }
        }
    }
    @out.List;
}

my sub load-params() {
    return if $loaded;
    $loaded = True;
    for Rakuish::Doc::dsl-catalog().List -> $e {
        next unless (($e<kind> // 'sub') eq 'sub');
        my Str $name = ($e<name> // '').Str;
        next unless $name.chars;
        my @pos;
        my @named;
        my %seen;
        for parse-signature(($e<signature> // '').Str) -> $p {
            if $p<pos> {
                next if $p<slurpy>;          # `*@args` / `*%opts` 不可补
                @pos.push($p<cand>);
            }
            else {
                next if %seen{$p<name>}++;
                @named.push($p);
            }
        }
        %PARAMS{$name} = %( :@pos, :@named );
    }
}

# DSL 导出的 sub 名（给会话名字补全）。包装类 HTML / Markdown / JSON / SVG / PNG /
# Latex / JS 是显示包装，不进候选（与 JSON::Fast 这类模块名抢前缀只会添乱）。
our sub dsl-sub-names(--> List) is export {
    load-params();
    %PARAMS.keys.sort.List;
}

# 单个 DSL sub 解析后的参数表（测试用）：`{ :pos([...]), :named([{ :name, :bare, :cand, :type, :slurpy }]) }`
our sub dsl-params(Str $name --> Hash) is export {
    load-params();
    %PARAMS{$name} // {};
}

my sub enum-values(Str $fn, Str $param --> List) {
    return () unless %ENUM{$fn}:exists;
    my %h = %ENUM{$fn};
    return () unless %h{$param}:exists;
    %h{$param}.List;
}

# 「光标所在的最内层未闭合 (」的调用上下文。返回空 Hash = 不在任何调用里。
# 字段：callee 被调名 / arg-index 当前是第几个参数 / seg 当前参数段（左裁空白）/
#       head 光标前、seg 之前的文本（拼候选用）/ used 已写过的具名参数（Hash）。
my sub call-context(Str $pre --> Hash) {
    my @c = $pre.comb;
    my @stack;
    my Str $q = '';
    my Int $i = 0;
    while $i < @c.elems {
        my Str $ch = @c[$i];
        if $q ne '' {
            if $ch eq '\\' { $i += 2; next }
            $q = '' if $ch eq $q;
        }
        elsif $ch eq "'" || $ch eq '"' { $q = $ch }
        elsif $ch eq '(' { @stack.push($i) }
        elsif $ch eq ')' && @stack { @stack.pop }
        $i++;
    }
    return %() unless @stack;
    # 从光标往回找最内层未闭合 `(`。`:type(` / `:type('x` 这种具名参数值的括号
    # 不算调用括号（否则被调名会解析成 `type` 而不是 `chart`）——沿栈上弹到
    # 真正的调用括号为止。
    my Int $open;
    my Str $callee;
    while @stack {
        $open = @stack.tail;
        my Int $j = $open;
        $j-- while $j > 0 && @c[$j - 1] ~~ /<[A..Z a..z 0..9 _ \-]>/;
        $callee = @c[$j ..^ $open].join;
        last if $callee.chars && !($j > 0 && @c[$j - 1] eq ':');
        @stack.pop;
    }
    return %() unless @stack && $callee.chars;

    # 顶层逗号切参数段（嵌套 ()[]{} 与引号内的逗号不算）
    my @segs;
    my Str $cur = '';
    my Int $depth = 0;
    my Str $q2 = '';
    my @in = @c[$open + 1 ..^ @c.elems];
    my Int $k = 0;
    while $k < @in.elems {
        my Str $ch = @in[$k];
        if $q2 ne '' {
            $cur ~= $ch;
            if $ch eq $q2 && ($k == 0 || @in[$k - 1] ne '\\') { $q2 = '' }
            $k++;
            next;
        }
        if $ch eq "'" || $ch eq '"' { $q2 = $ch; $cur ~= $ch; $k++; next }
        if $ch eq '(' || $ch eq '[' || $ch eq '{' { $depth++; $cur ~= $ch; $k++; next }
        if $ch eq ')' || $ch eq ']' || $ch eq '}' { $depth-- if $depth > 0; $cur ~= $ch; $k++; next }
        if $ch eq ',' && $depth == 0 { @segs.push($cur); $cur = ''; $k++; next }
        $cur ~= $ch;
        $k++;
    }
    @segs.push($cur);

    my Int $idx = @segs.elems - 1;
    my %used;
    for @segs[0 ..^ $idx] -> $s {
        # 字符串里的 `:` 不算具名参数（`sql($t, 'select x::int'` 之类）
        my Str $clean = $s.subst(/ "'" <-[']>* "'" /, '', :g)
                         .subst(/ '"' <-["]>* '"' /, '', :g);
        for $clean.match(/ ':' (<[\w\-]>+) /, :g) -> $m {
            %used{~$m[0]} = True;
        }
    }

    my Str $raw = @segs[$idx];
    my Str $lead = ($raw ~~ /^ (\s*) /) ?? ~$0 !! '';
    my Str $seg = $raw.substr($lead.chars);
    my Str $head = $pre.substr(0, $pre.chars - $seg.chars);
    %( :$callee, :arg-index($idx), :$seg, :$head, :used(%used) );
}

# 参数值是枚举时的上下文。返回 { :param, :form<angle|paren|fatarrow>, :quote, :frag }
# 或空 Hash。纯字符串操作 —— 引号在 Raku 正则里很别扭，这里不玩正则。
my sub value-mode(Str $seg --> Hash) {
    if $seg.starts-with(':') {
        my Str $s = $seg.substr(1);
        my Int $lt = $s.index('<');
        if $lt.defined {
            my Str $p = $s.substr(0, $lt);
            my Str $f = $s.substr($lt + 1);
            return %( :param($p), :form('angle'), :quote(''), :frag($f) )
                if $p ~~ /^ <[\w\-]>+ $/ && $f ~~ /^ <[\w\-]>* $/;
            return %();
        }
        my Int $lp = $s.index('(');
        if $lp.defined {
            my Str $p = $s.substr(0, $lp);
            my Str $rest = $s.substr($lp + 1);
            my Str $q = '';
            if $rest.chars && ($rest.substr(0, 1) eq q{'} || $rest.substr(0, 1) eq q{"}) {
                $q = $rest.substr(0, 1);
                $rest = $rest.substr(1);
            }
            return %( :param($p), :form('paren'), :quote($q), :frag($rest) )
                if $p ~~ /^ <[\w\-]>+ $/ && $rest ~~ /^ <[\w\-]>* $/;
            return %();
        }
        return %();
    }
    my Int $arrow = $seg.index('=>');
    if $arrow.defined {
        my Str $p = $seg.substr(0, $arrow).trim;
        my Str $rest = $seg.substr($arrow + 2).trim-leading;
        my Str $q = '';
        if $rest.chars && ($rest.substr(0, 1) eq q{'} || $rest.substr(0, 1) eq q{"}) {
            $q = $rest.substr(0, 1);
            $rest = $rest.substr(1);
        }
        return %() unless $q.chars;
        return %( :param($p), :form('fatarrow'), :quote($q), :frag($rest) )
            if $p ~~ /^ <[\w\-]>+ $/ && $rest ~~ /^ <[\w\-]>* $/;
    }
    %();
}

# 主入口：DSL 名字内的参数名 / 枚举值补全。
our sub dsl-completions(Str $line, Int $pos --> List) is export {
    my Int $at = ($pos max 0) min $line.chars;
    return () if $line.starts-with('!');
    my Str $pre = $line.substr(0, $at);
    my %ctx = call-context($pre);
    return () unless %ctx<callee>:exists;

    my Str $name = %ctx<callee>;
    load-params();
    return () unless %PARAMS{$name}:exists;
    my %P = %PARAMS{$name};

    my Str $seg = %ctx<seg>;
    my Str $head = %ctx<head>;

    my @named = %P<named>.grep({ !%ctx<used>{.<name>} });

    # ① 枚举值：`:type<` / `:type('` / `type => '`
    #    必须先于下面的引号检查 —— 这些上下文本身就带引号/尖括号。
    my %vm = value-mode($seg);
    if %vm<param>:exists {
        my Str $param = %vm<param>;
        my @vals = enum-values($name, $param);
        return () unless @vals.elems;
        my Str $frag = %vm<frag>;
        my @hit = @vals.grep({ .starts-with($frag) });
        return () unless @hit.elems;
        my Str $q = %vm<quote>;
        given %vm<form> {
            when 'angle' {
                return @hit.map({ $head ~ ':' ~ $param ~ '<' ~ $_ ~ '>' }).List;
            }
            when 'paren' {
                # 没写引号的 `:type(` 自动补上单引号（`:type('line')`）——裸词
                # 在 Raku 里会被当子程序调用，不是这里要的字符串值。
                my Str $qq = $q.chars ?? $q !! q{'};
                return @hit.map({ $head ~ ':' ~ $param ~ '(' ~ $qq ~ $_ ~ $qq ~ ')' }).List;
            }
            when 'fatarrow' {
                return @hit.map({ $head ~ $param ~ ' => ' ~ $q ~ $_ ~ $q }).List;
            }
        }
        return ();
    }

    # 引号 / 嵌套结构内不接管：路径、SQL 与字符串补全各自有更好的候选。
    return () if $seg.contains(q{'}) || $seg.contains(q{"})
        || $seg.contains('(') || $seg.contains(')')
        || $seg.contains('[') || $seg.contains('{');

    # ② 具名参数前缀：`:` / `:rec` / `:!rec`
    if $seg ~~ /^ ':' $<bang>=(<[!]>?) $<frag>=(<[\w\-&@%]>*) $/ {
        my Str $bang = ~($<bang> // '');
        my @cand = @named
            .map({ $bang eq '!' ?? ':!' ~ .<bare> !! .<cand> })
            .grep({ .starts-with($seg) })
            .unique.sort;
        return @cand.map({ $head ~ $_ }).List if @cand.elems;
        return ();
    }

    # ③ 空参数位（`ls(` / `ls('docs', `）→ 下一个位置参数 + 还没写的具名参数
    if $seg.chars == 0 {
        my @cand;
        my Int $idx = %ctx<arg-index>;
        my @pos = |%P<pos>;   # 注意：`my @pos = %P<pos>` 拿到的是 itemized `$[...]`，会变成单元素数组
        @cand.push(@pos[$idx]) if $idx < @pos.elems;
        @cand.push(|@named.map(*<cand>));
        return @cand.unique.map({ $head ~ $_ }).List if @cand.elems;
        return ();
    }

    ();
}

# `describe('表名` → 会话 Engine 里的表名（复用 SqlComplete 的表名取值）。
# 只在未闭合单引号、且引号前紧邻 `describe(` 时接管；别的字符串照旧走
# 路径补全（字符串路径）或 SQL 补全（query/cursor/execute/sql）。
our sub dsl-table-completions(Str $line, Int $pos, :$engine --> List) is export {
    return () unless $engine.defined;
    require Rakuish::REPL::SqlComplete;
    my Int $at = ($pos max 0) min $line.chars;
    return () if $line.starts-with('!');
    my Str $pre = $line.substr(0, $at);

    my Bool $in = False;
    my Int $open = -1;
    my Int $i = 0;
    my @c = $pre.comb;
    while $i < @c.elems {
        if @c[$i] eq q{'} {
            if $in { $in = False; $open = -1 }
            else   { $in = True;  $open = $i }
        }
        $i++;
    }
    return () unless $in && $open >= 0;
    my Str $frag = $pre.substr($open + 1);
    return () if $frag ~~ /\s/;               # 句子不是表名
    my Str $before = $pre.substr(0, $open);
    return () unless $before ~~ / 'describe' \s* '(' \s* $/;

    my @tables = Rakuish::REPL::SqlComplete::table-names($engine);
    my @cand = @tables.grep({ .starts-with($frag) }).unique.sort;
    return () unless @cand.elems;
    my Str $head = $pre.substr(0, $open + 1);
    @cand.map({ $head ~ $_ }).List;
}
