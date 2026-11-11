unit module Rakuish::REPL::SqlComplete;

# Rakuish::REPL::SqlComplete —— SQL 字符串上下文补全（0.68 / ADR-0005 §3）。
#
# 纯函数：无文件 I/O、无进程、不解析 SQL AST、不碰 $*OUT。
# 只在「光标位于 '...' / "..." 字符串内，且该字符串是 query/cursor/execute/
# sql(...) 的参数」时给出候选；其它输入一律返回空，让 Shell 补全原样工作。
#
# 所有 Engine 调用都包在 try 里：驱动缺失 / 库被锁 / 元数据查询失败时
# 优雅退化成「没有补全」，绝不让 Tab 把 REPL 弄崩。
#
# 返回的是**完整替换行**（与 Shell.completions 的约定一致），不是词后缀。

my constant KEYWORDS = <
    select from where group by order having limit offset join left right inner
    outer on as and or not null is in like between asc desc distinct count sum
    avg min max insert into values update set delete create table describe show
    with union all
>;

my constant CALLS = <query cursor execute sql sql_query read-csv write-csv>;

# 返回空 Hash 表示「不是 SQL 上下文」。
# 命中时给出 frag（当前词）、word-start（该词在整行的起点）、mode、tail。
our sub sql-context(Str $line, Int $pos --> Hash) is export {
    my Int $at = ($pos max 0) min $line.chars;
    my Str $prefix = $line.substr(0, $at);

    # 扫描未闭合的引号；反斜杠转义按「跳过下一个字符」处理。
    my @c = $prefix.comb;
    my Str $quote = '';
    my Int $qstart = -1;
    my Int $i = 0;
    while $i < @c.elems {
        my $ch = @c[$i];
        if $quote eq '' {
            if $ch eq "'" || $ch eq '"' {
                $quote = $ch;
                $qstart = $i;
            }
        }
        else {
            if $ch eq '\\' { $i += 2; next }
            if $ch eq $quote { $quote = ''; $qstart = -1 }
        }
        $i++;
    }
    return %() if $quote eq '' || $qstart < 0;

    my Str $before = $prefix.substr(0, $qstart);
    my Str $tail-call = $before.substr(($before.chars - 100) max 0);
    return %() unless $tail-call ~~ / (<[a..z A..Z _ -]>+) \s* '(' \s* $/;
    my Str $call = ~$0;
    return %() unless $call.lc (elem) CALLS;

    my Str $sql = $prefix.substr($qstart + 1);
    my $m = $sql ~~ / (<[\w]>* ) $/;
    my Str $frag = $m.defined ?? ~$m[0] !! '';
    my Int $word-start = $at - $frag.chars;

    # 最近关键字启发式：from/join 后面补表名，select/where/... 后面补列名。
    my Str $pre = $sql.substr(0, $sql.chars - $frag.chars).lc;
    my @tokens = $pre.words;
    my Str $last = @tokens.tail // '';
    my Str $mode = $last eq 'from' | 'join' | 'into' | 'update' | 'table'
                    | 'describe' ?? 'table'
                !! ($last eq 'select' | 'where' | 'having' | 'on' | 'set'
                    | 'by' | 'and' | 'or' || $pre.ends-with(',')) ?? 'column'
                !! 'all';

    %( :$frag, :$word-start, :$mode, :$sql,
       tail => $line.substr($at) )
}

sub table-names($engine --> List) {
    my $t = try { $engine.tables() };
    return () unless $t.defined;
    my @rows = try { $t.rows.List } // ();
    @rows.map(-> $r {
        my $v = $r ~~ Associative
            ?? ($r<name> // $r<Name> // $r<table_name> // $r.values[0])
            !! $r;
        ($v.defined ?? $v.Str !! '')
    }).grep(*.chars).List
}

sub column-names($engine, Str $sql --> List) {
    my @tables;
    for $sql.lc.match(/ <|w> (from|join) \s+ (<[\w .]>+) /, :g) -> $hit {
        @tables.push(~$hit[1]) if $hit[1].defined;
    }
    @tables = table-names($engine).head(8) unless @tables.elems;

    my @out;
    for @tables.unique -> $name {
        my $s = try { $engine.schema($name) };
        next unless $s.defined;
        my @rows = try { $s.rows.List } // ();
        for @rows -> $r {
            next unless $r ~~ Associative;
            my $v = $r<name> // $r<column_name> // $r<Name> // $r.values[0];
            @out.push($v.Str) if $v.defined && $v.Str.chars;
        }
    }
    @out.unique.List
}

our sub sql-completions(Str $line, Int $pos, :$engine --> List) is export {
    my %c = sql-context($line, $pos);
    return () unless %c<frag>:exists;

    my Str $frag = %c<frag>;
    my Str $mode = %c<mode>;
    my @cand;
    @cand.append(KEYWORDS.grep({ .starts-with($frag.lc) }))
        if $frag.chars || $mode eq 'all';

    if $engine.defined {
        @cand.append(table-names($engine))  if $mode ne 'column';
        @cand.append(column-names($engine, %c<sql>)) if $mode ne 'table';
    }

    my Str $head = $line.substr(0, %c<word-start>);
    my Str $tail = %c<tail>;
    @cand.grep({ .defined })
         .map(*.Str)
         .grep({ .lc.starts-with($frag.lc) })
         .unique
         .sort
         .head(50)
         .map({ $head ~ $_ ~ $tail })
         .List
}
