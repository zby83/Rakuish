unit class Rakuish::Data::Stream;

# Rakuish::Data::Stream —— 结构化管道里的「管」（0.91.0 / ADR-0026）。
#
# 一个 Stream 是**惰性的记录序列**（Seq of Hash），不是文本行。它存在的理由
# 只有一条：shell 里 `a | b | c` 的位置，在 Rakuish 里换成
# 「把结构化记录喂给下一个阶段」，且不必把整份数据先物化成 Table。
#
#   stream(cmd-result('! find . -name "*.rakumod"'))   # 文本 → 记录
#         .where({ .<line> ~~ /Result/ })
#         .count;
#
#   stream(ls-table()).where({ .<size> > 4096 }).sort-by('size').table;
#
# 三条硬约定：
#   1. **不造第二套语法**。管道就是方法链；`==>` 也能用（feed 把值放在最后一个
#      参数位），但不提供 `|` / `|>` —— 前者在 Raku 里是 slip / 参数分隔符，
#      后者在 Raku 语法里根本不可定义（实测 `infix:<|>` 报
#      "expects a term, but found infix >"）。V-901 不松动。
#   2. **惰性要么真、要么说清楚**。where/select/map/limit/skip/add-column 都是
#      惰性的；sort-by / unique / group-by / count-by 必须物化（排序本来就要
#      看完全部），这一条写进方法注释与手册，不假装。
#   3. **一次性来源要报错，不能静默给空**。来自 Cursor / 子进程通道的流只能读
#      一次；第二次取会抛 X::Rakuish::Data，而不是返回一个空 Seq 让人以为没数据。
#
# 出口：table / text / json / csv / lines / count / exec（把记录喂给外部命令的
# stdin —— 这是 shell 管道的另一半，`!` 单独做不到）。

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Data::Table;
use Rakuish::Data::Cursor;
need Rakuish::Data;      # 只为复用 from-csv-data 的引号状态机，不导出它的 open-data

has Callable $!make;                 # --> Seq of Hash
has Str  $.source     = '';          # 诊断用：来源与阶段链
has Bool $.repeatable = True;        # False = 只能消费一次（游标 / 进程通道）
has      $!taken      = False;
has      @!columns;

submethod BUILD(:&make!, Str :$source = '', Bool :$repeatable = True,
                :@columns) {
    $!make       = &make;
    $!source     = $source;
    $!repeatable = $repeatable;
    @!columns    = @columns.List if @columns;
}

# ── 构造 ─────────────────────────────────────────────────────────────

# 文本解析格式只有这几个；未知格式明确报错，不做「猜」。
my constant TEXT-FORMATS = <lines csv tsv json jsonl pattern>;

multi method from(Rakuish::Data::Table $t --> Rakuish::Data::Stream) {
    my @rows = $t.rows.List;
    self.new(:make(-> { @rows.Seq }),
             :source("table({$t.elems}×{$t.columns.elems})"),
             :columns($t.columns.List));
}

multi method from(Rakuish::Data::Cursor $c --> Rakuish::Data::Stream) {
    self.new(:make(-> { $c.rows }),
             :source("cursor({$c.columns.join(',')})"),
             :repeatable(False),
             :columns($c.columns.List));
}

# 文本行是**最常见的来源**：`!` 的输出就是 Result.out。
multi method from(Result $r --> Rakuish::Data::Stream) {
    # V3 的异常族都要求 :detail（父类 required 属性），只给 result 会抛
    # X::Attribute::Required 而不是我们要的错误 —— 实测踩过。
    X::Rakuish::CommandFailed.new(
        :result($r),
        :detail("{$r.op} 失败，不能当成数据流：{$r.err.chomp}")
    ).throw unless $r.ok;
    self.from($r.out, :format<lines>, :source("{$r.op} 输出"));
}

multi method from(Associative $h --> Rakuish::Data::Stream) {
    my %row = $h.Hash;
    self.new(:make(-> { (%row,).Seq }), :source('record(1)'),
             :columns(%row.keys.List));
}

multi method from(Positional $list --> Rakuish::Data::Stream) {
    my @rows = $list.List.map(-> $x {
        $x ~~ Associative ?? $x.Hash !! %( value => $x );
    }).List;
    self.new(:make(-> { @rows.Seq }), :source("list({@rows.elems})"));
}

multi method from(IO::Path $p, Str :$format = 'lines',
                  Regex :$pattern, :@names, :%csv-options
                  --> Rakuish::Data::Stream) {
    X::Rakuish::NotFound.new(:detail("文件不存在: {$p.Str}")).throw
        unless $p.e;
    self.from($p.slurp(:enc('utf-8')), :$format, :$pattern, :@names,
              :%csv-options, :source("{$p.basename}"));
}

multi method from(Str $text, Str :$format = 'lines',
                  Regex :$pattern, :@names, :%csv-options,
                  Str :$source = 'text' --> Rakuish::Data::Stream) {
    my Str $fmt = $format.chars ?? $format.lc !! 'lines';
    X::Rakuish::Unsupported.new(
        :detail("未知的文本格式: {$format}（可选 {TEXT-FORMATS.join(' / ')}）")
    ).throw unless $fmt (elem) TEXT-FORMATS;
    X::Rakuish::Unsupported.new(
        :detail('pattern 格式必须给 :pattern（正则）')
    ).throw if $fmt eq 'pattern' && !$pattern.defined;

    # 物化成 List：文本已经在内存里了，再假装惰性没有意义；但下游阶段仍惰性。
    # 列顺序必须由解析器给出 —— Hash 的键顺序不可依赖（实测 CSV 会排成 size,name）。
    my %parsed = self!parse-text($text, $fmt, $pattern, @names, %csv-options);
    my @rows = (%parsed<rows> // ()).List;
    my @cols = (%parsed<columns> // ()).List;
    my Str $src = $fmt eq 'lines' ?? "{$source}:lines({@rows.elems})"
                                  !! "{$source}:{$fmt}({@rows.elems})";
    self.new(:make(-> { @rows.Seq }), :source($src), :columns(@cols));
}

method !parse-text(Str $text, Str $fmt, $pattern, @names, %csv-options --> Hash) {
    given $fmt {
        when 'lines' {
            return %(
                :columns< n line >,
                :rows($text.lines.kv.map(-> $i, $l {
                    { n => $i + 1, line => $l }
                }).List),
            );
        }
        when 'csv' {
            # 复用 Data 的解析器（不复制第二份引号状态机）；这里只做表 → 行。
            my $t = Rakuish::Data::from-csv-data($text);
            return %( :columns($t.columns.List), :rows($t.rows.List) );
        }
        when 'tsv' {
            my @lines = $text.lines;
            return %( :columns(), :rows() ) unless @lines.elems;
            my @cols = @lines.shift.split("\t").map(*.Str).List;
            return %(
                :columns(@cols),
                :rows(@lines.map(-> $l {
                    my @v = $l.split("\t");
                    my %r;
                    for @cols.kv -> $i, $c { %r{$c} = @v[$i] // '' }
                    %r;
                }).List),
            );
        }
        when 'json' {
            my $v = try { from-json($text) };
            X::Rakuish::Data.new(:detail('不是合法 JSON: ' ~ ($!.message // ''))).throw
                unless $v.defined;
            X::Rakuish::Data.new(
                :detail('json 格式需要对象数组（[{a:1},…]）；单个对象请直接 stream(record)')
            ).throw unless $v ~~ Positional;
            my @rows;
            for $v.List -> $x {
                X::Rakuish::Data.new(
                    :detail('JSON 数组里有非对象元素，无法当成记录')
                ).throw unless $x ~~ Associative;
                @rows.push($x.Hash);
            }
            return %( :columns(@rows.elems ?? @rows[0].keys.sort.List !! ()),
                      :rows(@rows) );
        }
        when 'jsonl' {
            my @rows;
            for $text.lines.kv -> $i, $l {
                next unless $l.trim.chars;
                my $v = try { from-json($l) };
                X::Rakuish::Data.new(
                    :detail("第 {$i + 1} 行不是合法 JSON: " ~ ($!.message // ''))
                ).throw unless $v ~~ Associative;
                @rows.push($v.Hash);
            }
            return %( :columns(@rows.elems ?? @rows[0].keys.sort.List !! ()),
                      :rows(@rows) );
        }
        when 'pattern' {
            my @rows;
            my @cols = 'n', |@names.map(*.Str);
            for $text.lines.kv -> $i, $l {
                my $m = $l.match($pattern) // next;
                my %r = n => $i + 1;
                if @names.elems {
                    my @caps = $m.list;
                    for @names.kv -> $j, $name {
                        my $v = @caps[$j] // $m.hash{$name.Str};
                        %r{$name.Str} = $v.defined ?? $v.Str !! Nil;
                    }
                }
                else {
                    %r{$_.key.Str} = $_.value.Str for $m.hash.pairs;
                    my @caps = $m.list;
                    %r{"c{$_}"} = @caps[$_].Str for ^@caps.elems;
                }
                @rows.push(%r);
            }
            @cols = @rows.elems ?? @rows[0].keys.sort.List !! () unless @cols.elems > 1;
            return %( :columns(@cols), :rows(@rows) );
        }
    }
    %( :columns(), :rows() );
}

# ── 惰性阶段 ─────────────────────────────────────────────────────────

method !derive(&f, Str $label, :@columns --> Rakuish::Data::Stream) {
    my Str $src = $!source.chars ?? "{$!source} → {$label}" !! $label;
    my @cols = @columns.defined ?? @columns.List !! @!columns.List;
    Rakuish::Data::Stream.new(
        :make(-> { f(self!seq) }),
        :source($src),
        :repeatable($!repeatable),
        :columns(@cols),
    );
}

method !seq(--> Seq) {
    if $!taken && !$!repeatable {
        X::Rakuish::Data.new(
            :detail("这个流已经读过一次（{$!source}）；游标 / 进程来源的流不能重读，请重新取源")
        ).throw;
    }
    $!taken = True;
    # 行必须是 Hash：Raku 里 `{ a => 1 }` 在块位置可能给出 Pair 列表，
    # 后续 where / select 再按 $r{...} 取值就会静默拿不到（0.91 开发中踩过）。
    # 这里统一收口，用户 .map 返回 Pairs 列表也能继续用。
    $!make.().map(-> $r { self!coerce-row($r) });
}

method !coerce-row($r --> Hash) {
    return $r.Hash if $r ~~ Associative;
    if $r ~~ Positional && $r.elems && $r.all ~~ Pair {
        my %h;
        for $r -> $p { %h{$p.key} = $p.value }
        return %h;
    }
    %( value => $r );
}

method where(&pred --> Rakuish::Data::Stream) {
    self!derive(-> $s { $s.grep(-> $r { so pred($r) }) }, 'where');
}

method select(*@cols --> Rakuish::Data::Stream) {
    my @keep = @cols.map(*.Str).List;
    self!derive(
        -> $s {
            $s.map(-> $r {
                my %h;
                for @keep -> $c { %h{$c} = $r{$c} if $r{$c}:exists }
                %h;
            })
        },
        "select({@keep.join(',')})", :columns(@keep));
}

method drop(*@cols --> Rakuish::Data::Stream) {
    my @gone = @cols.map(*.Str);
    my @keep = @!columns.grep({ !($_.Str (elem) @gone) }).map(*.Str).List;
    # 列未知（文本行之类）时按每行实际键过滤，不假装知道 schema。
    self!derive(
        -> $s {
            $s.map(-> $r {
                my %h;
                for $r.keys -> $k { %h{$k.Str} = $r{$k} unless $k.Str (elem) @gone }
                %h;
            })
        },
        "drop({@gone.join(',')})", :columns(@keep));
}

# map 之后列可能全变，所以**清空**列元数据、让出口重新推断；
# 传空列而不是不传，是为了区分「继承」与「不知道」。
method map(&f --> Rakuish::Data::Stream) {
    self!derive(
        -> $s {
            $s.map(-> $r {
                my $v = f($r);
                $v ~~ Associative ?? $v.Hash !! %( value => $v );
            })
        }, 'map', :columns(()));
}

method add-column(Str $name, &f --> Rakuish::Data::Stream) {
    self!derive(
        -> $s {
            $s.map(-> $r {
                my %h = $r.Hash;
                %h{$name} = f($r);
                %h;
            })
        }, "add-column({$name})", :columns((@!columns.List, $name).flat.List));
}

method limit(Int $n --> Rakuish::Data::Stream) {
    my Int $k = $n max 0;
    self!derive(-> $s { $s.head($k) }, "limit({$k})");
}

method skip(Int $n --> Rakuish::Data::Stream) {
    my Int $k = $n max 0;
    self!derive(-> $s { $s.skip($k) }, "skip({$k})");
}

# 排序 / 去重 / 分组必须看完全部记录：这三处是**物化边界**，注释与手册都说清楚。
method sort-by(Str $col, Bool :$reverse = False --> Rakuish::Data::Stream) {
    self!derive(
        -> $s {
            my @rows = $s.List.sort(-> $a, $b {
                my $av = $a{$col};
                my $bv = $b{$col};
                my $av-d = $av.defined ?? $av !! '';
                my $bv-d = $bv.defined ?? $bv !! '';
                $reverse ?? ($bv-d cmp $av-d) !! ($av-d cmp $bv-d);
            });
            @rows.Seq;
        }, "sort-by({$col}" ~ ($reverse ?? ', reverse)' !! ')'));
}

method unique(*@cols --> Rakuish::Data::Stream) {
    my @keep = @cols.map(*.Str);
    self!derive(
        -> $s {
            my %seen;
            my @out;
            for $s.List -> $r {
                my @keys = @keep.elems ?? @keep !! $r.keys.sort.List;
                my Str $k = @keys.map({ ($r{$_} // '') ~ "\x[1F]" }).join('');
                next if %seen{$k};
                %seen{$k} = True;
                @out.push($r);
            }
            @out.Seq;
        }, 'unique');
}

# 分组只给**计数**：想要完整的行组用 .group-by。
method count-by(Str $col --> Rakuish::Data::Stream) {
    self!derive(
        -> $s {
            my @order;
            my %n;
            for $s.List -> $r {
                my Str $k = ($r{$col} // '').Str;
                @order.push($k) unless %n{$k}:exists;
                %n{$k}++;
            }
            @order.map(-> $k { %( $col => $k, count => %n{$k} ) }).Seq;
        }, "count-by({$col})", :columns(($col, 'count')));
}

method group-by(Str $col --> Rakuish::Data::Stream) {
    self!derive(
        -> $s {
            my @order;
            my %g;
            for $s.List -> $r {
                my Str $k = ($r{$col} // '').Str;
                @order.push($k) unless %g{$k}:exists;
                %g{$k}.push($r);
            }
            @order.map(-> $k { %( $col => $k, rows => %g{$k}.List ) }).Seq;
        }, "group-by({$col})", :columns(($col, 'rows')));
}

# ── 出口 ─────────────────────────────────────────────────────────────

method !materialize(--> List) {
    my @rows = self!seq.List;
    if @!columns.elems == 0 && @rows.elems {
        my @cols;
        my %seen;
        for @rows -> $r {
            for $r.keys -> $k {
                next if %seen{$k.Str};
                %seen{$k.Str} = True;
                @cols.push($k.Str);
            }
        }
        @!columns = @cols;
    }
    @rows.List;
}

method table(--> Rakuish::Data::Table) {
    my @rows = self!materialize;
    my @cols = @!columns.List;
    # 列元数据缺失（json 来源 / map 之后）：用第一行的键推断，按名排序保证
    # 多次调用顺序一致。不做这一步的话 `.csv` / `.text` 会因为这些流没有
    # columns 而给出空字符串（0.93 把它和 `.exec` 一起修了）。
    @cols = (@rows.elems ?? @rows[0].keys.sort.List !! ()) unless @cols.elems;
    Rakuish::Data::Table.new(:columns(@cols), :rows(@rows));
}

method text(Int :$max-rows --> Str) { self.table.to-text(:$max-rows) }
method json(Bool :$pretty = False, Int :$max-rows --> Str) {
    self.table.to-json(:$pretty, :$max-rows);
}
method csv(--> Str) { self.table.to-csv }

method rows(--> Seq) { self!seq }

# 单列取值：`lines` 默认拿 line 列，`column` 拿任意列。
method column(Str $col --> List) {
    self!materialize.map({ $_{$col} }).List;
}

# 默认取 line 列；没有 line 列（例如 select 过之后）就取第一列 ——
# 不让「管道里改过列名」变成一堆 undef。
method lines($col? --> List) {
    my @rows = self!materialize;
    my Str $c = $col.defined ?? $col.Str
        !! (@!columns.grep({ $_.Str eq 'line' }).elems ?? 'line'
            !! (@!columns.elems ?? @!columns[0].Str !! 'line'));
    @rows.map({ $_{$c} }).List;
}

method count(--> Int)      { self!seq.elems }
method first-row(--> Any)  { self!seq.head(1).List.head }

# 数值口径：CSV / `!` 输出里的数字是**字符串**，`~~ Numeric` 会全过滤掉
# （实测 sum('size') 对 CSV 返回 0）。这里按字面数值再认一次，不做进制/千分位。
my constant NUMERIC-LITERAL = /^ '-'? \d+ [ '.' \d+ ]? $/;

method !numeric(Str $col --> List) {
    my @out;
    for self!seq.List -> $r {
        my $v = $r{$col};
        next unless $v.defined;
        if $v ~~ Numeric { @out.push($v.Num); next }
        my Str $s = $v.Str.trim;
        @out.push($s.Num) if $s ~~ NUMERIC-LITERAL;
    }
    @out.List;
}

method sum(Str $col --> Num)  { self!numeric($col).sum.Num }
method mean(Str $col --> Num) {
    my @v = self!numeric($col);
    @v.elems ?? @v.sum / @v.elems !! 0e0;
}
method min(Str $col --> Any) {
    my @v = self!numeric($col);
    @v.elems ?? @v.min !! Nil;
}
method max(Str $col --> Any) {
    my @v = self!numeric($col);
    @v.elems ?? @v.max !! Nil;
}

# 逐行副作用；返回值是处理过的行数（和 `wc -l` 同一种「结束才给」）。
method each(&f --> Int) {
    my Int $n = 0;
    for self!seq.List -> $r { f($r); $n++ }
    $n;
}

# ── 把记录喂给外部命令的 stdin（shell 管道的另一半）─────────────────
# 走会话级 Sys：cwd / 环境 / 超时 / 审计与 `!` 完全同一条路。
# :column 默认取第一列（文本行来源就是 line 列）。
# 出口的**流式版**：一个真正的生成器，`.exec` 靠它边算边写子进程 stdin（0.93）。
# csv / tsv 与 `.csv` 逐字节相同（转义复用 Table.csv-line，不写第二份）；
# json 只保证语义等价：逐元素紧凑序列化，键序不作承诺。
# 表头靠列元数据；元数据缺失时偷看第一行的键 —— 只拉一行，不是物化。
method !chunk-seq(Str $format, $column, $rows --> Seq) {
    my Str $fmt = $format.lc;
    my @cols = @!columns.map(*.Str).List;
    my Str $col = $column.defined ?? $column.Str
                                 !! (@cols.elems ?? @cols[0] !! 'line');

    gather {
        take '[' if $fmt eq 'json';
        my Bool $first = True;
        my Bool $header-done = $fmt ne 'csv' && $fmt ne 'tsv';

        # 用 iterator 而不是 `for $seq -> $r`：手写 for 对 Seq 的行为在本项目
        # 已经踩过（标量里的 Seq 被当成单个元素），pull-one 没有二义。
        my $it = $rows.iterator;
        loop {
            my $r = $it.pull-one;
            # 同 Proc：`=:=` 会被标量容器破坏，`~~` 才是可靠判定。
            last if $r ~~ IterationEnd;
            unless $header-done {
                @cols = $r.keys.sort.map(*.Str).List;
                take Rakuish::Data::Table.csv-header(@cols) ~ "\n" if $fmt eq 'csv';
                take @cols.join("\t") ~ "\n" if $fmt eq 'tsv';
                $header-done = True;
            }
            given $fmt {
                when 'csv'  { take Rakuish::Data::Table.csv-line(@cols, $r) ~ "\n" }
                when 'tsv'  { take @cols.map({ ($r{$_} // '').Str }).join("\t") ~ "\n" }
                when 'json' {
                    # 数组得自己拼 `[` … `]`：JSON::Fast 一次只吐一个值。
                    # `:!pretty` 是刻意的 —— 逐元素序列化的缩进版会变成一堆
                    # 错位的换行；紧凑版仍是合法 JSON 数组。
                    # 键序由 Hash 决定，与 `.json` 一样**不作承诺**（Raku 的
                    # Hash 没有插入序，`%o<k>` 后写 `%o<v>` 出来可能是 v,k）。
                    take (($first ?? '' !! ',') ~ JSON::Fast::to-json($r.Hash, :!pretty));
                }
                default     { take ($r{$col} // '').Str ~ "\n" }
            }
            $first = False;
        }

        # 零行 + 有列元数据：`.to-csv` 会给表头，这里保持一致。
        unless $header-done {
            take Rakuish::Data::Table.csv-header(@cols) ~ "\n" if $fmt eq 'csv' && @cols.elems;
            take @cols.join("\t") ~ "\n" if $fmt eq 'tsv' && @cols.elems;
        }
        take ']' if $fmt eq 'json';
    }
}

method exec($exe, *@args, Str :$column,
            Str :$format = 'lines', *%opts --> Result) {
    my $sys = $*RAKUISH-SYS;
    X::Rakuish::Unsupported.new(
        :detail('Stream.exec 需要 Rakuish 会话（找不到 $*RAKUISH-SYS）；请在 REPL 或 Session 里用')
    ).throw unless $sys.defined;

    my Str $fmt = $format.lc;
    # 不静默回落 lines：写错格式该当场知道，而不是拿到一份「看起来像」的输出。
    X::Rakuish::Unsupported.new(
        :detail("Stream.exec 的 :format 只支持 lines / csv / tsv / json，收到 '{$format}'")
    ).throw unless $fmt (elem) ('lines', 'csv', 'tsv', 'json');

    # 先同步取一次 Seq：一次性来源（游标 / 进程通道）的二次消费必须**当场**
    # 报错。写成惰性之后这一步在后台线程里跑，异常只会变成 feed-error、
    # 子进程安静地收到空输入 —— 那是「静默给空」，V-240 明令不许。
    # `!seq` 本身是惰性的，这里只建 Seq，不拉数据。
    my $rows = self!seq;

    # 0.93.0 / ADR-0028：交给子进程的是**生成器**，不是一整份文本。
    # 背压在 Proc 侧（写一块 await 一块）：子进程读多快就生成多快；它提前
    # 退出（head -1 / grep -q）时，生成器停在被拉到的位置，不会白跑整条流。
    $sys.exec($exe.Str, |@args,
              :in-chunks(-> { self!chunk-seq($fmt, $column, $rows) }), |%opts);
}

method gist(--> Str) {
    "Stream<{$!source}>（用 .table / .text / .count 取值）";
}
