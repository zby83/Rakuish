unit class Rakuish::Data::Table;

# Rakuish::Data::Table —— 结构化表格值（Nushell/Elvish 风格的“数据优先”）。
#
#   my $t = Table.from-rows([{name => 'a', size => 1}, ...]);
#   $t.where({ .<size> > 0 }).select('name').sort-by('name').to-text
#
# 这不是 shell 文本表格：rows 是真 Hash，get/where/select 可继续组合。

use JSON::Fast;

# 0.134.0 / 契约收口：三个属性**内部私有**，对外只给只读视图。
# 以前是 `has @.columns is rw` / `has @.rows is rw` / `has %.types is rw`：
# 任何代码都能 `$t.rows = ...` 而 columns / types 不跟着变，三个属性之间
# 没有任何不变式（表就可能自相矛盾）。全库 37 处**只读**消费、0 处写入，
# 所以收成私有 + 只读访问器是零破坏的（`t/11` 断言写入会被拒绝）。
has @!columns;
has @!rows;
has %!types;                    # column => int/num/str/bool/datetime/list/map/any

# 只读视图。想造新表就走 Table.new / 方法链。
# `types` 必须 `.clone`：`Hash.Hash` 返回的是**它自己**，不克隆的话
# `$t.types = %()` 会把内部 `%!types` 直接清空（实测 0.134.0 踩到，
# 「看起来只改了个副本，其实改的是本体」）。Array 的 `.List` 不会这样，
# 也不克隆（`rows` 在热点路径上，5 万行的浅拷贝没必要）。
method columns(--> List) { @!columns.List }
method rows(--> List) { @!rows.List }
method types(--> Hash) { %!types.clone }

# 私有写入点（只有 new 用）。Raku 不允许对**别的实例**写私有属性
# （`$obj!columns` 会报 "No such private method"），所以包一层 setter。
method !set-data(@cols, @rows, %types) {
    @!columns = @cols;
    @!rows = @rows;
    %!types = %types;
}

method new(:$columns = [], :$rows = [], :$types) {
    my @r = self!normalize-rows($rows);
    my @cols = $columns ~~ Positional ?? $columns.List !! ($columns,);
    @cols = @r[0].keys.sort unless @cols.elems || !@r.elems;
    my %t;
    if $types ~~ Hash {
        %t = $types.Hash;
    }
    if %t.elems == 0 {
        for @cols -> $c {
            # 传惰性 Seq 进去：!infer-type 只物化过滤后的值一次，
            # 不再先为每列建一份完整中间 List。
            %t{$c.Str} = self!infer-type(@r.map({ $_{$c} }));
        }
    }
    my $obj = self.bless;
    $obj!set-data(@cols, @r, %t);
    $obj;
}

method !infer-type($values --> Str) {
    my $v = $values.grep({ .defined }).List;
    return 'any' unless $v.elems;
    # 顺序是类型收窄：Bool ⊂ Int ⊂ Num，bool 必须先判，否则会被 int 抢走。
    return 'bool'  if $v.all ~~ Bool;
    return 'int'   if $v.all ~~ Int;
    return 'num'   if $v.all ~~ (Int | Num | Rat);
    return 'datetime' if $v.all ~~ (DateTime | Instant);
    return 'list'  if $v.all ~~ Positional;
    return 'map'   if $v.all ~~ Associative;
    return 'str'   if $v.all ~~ Str;
    'any';
}

method !normalize-rows($rows --> List) {
    my @raw = $rows ~~ Associative
        ?? ($rows,)
        !! $rows.List;
    my @out;
    my @pairs;
    for @raw -> $r {
        if $r ~~ Pair {
            @pairs.push($r);
            next;
        }
        if @pairs {
            my %h;
            for @pairs -> $p { %h{$p.key} = $p.value }
            @out.push(%h);
            @pairs = ();
        }
        @out.push($r.Hash) if $r ~~ Associative;
    }
    if @pairs {
        my %h;
        for @pairs -> $p { %h{$p.key} = $p.value }
        @out.push(%h);
    }
    @out.List;
}

submethod TWEAK() {
    if @!columns.elems == 0 && @!rows.elems {
        @!columns = @!rows[0].keys.sort;
    }
}

method from-rows(@rows, :@columns, :$types --> Rakuish::Data::Table) {
    my @normalized = self!normalize-rows(@rows);
    my @cols = @columns.elems
        ?? @columns
        !! (@normalized.elems ?? @normalized[0].keys.sort !! ());
    Rakuish::Data::Table.new(:columns(@cols), :rows(@normalized), :$types);
}

method elems(--> Int) { @!rows.elems }

# ── 0.64 大结果保护 ─────────────────────────────────────────────────
# batches 是惰性 Seq of Table：调用方可以逐批处理 / 提前退出，不必先把
# 全部批次物化。渲染的 :max-rows 则是展示上限，避免一次拼出巨大字符串。
method batches(Int :$size = 1000 --> Seq) {
    my Int $n = $size max 1;
    @!rows.rotor($n, :partial).map(-> @chunk {
        Rakuish::Data::Table.new(:columns(@!columns), :rows(@chunk),
                                 :types(%!types));
    });
}

method !row-limit($max-rows) {
    $max-rows.defined && $max-rows.Int >= 0 ?? $max-rows.Int !! Nil
}

method !display-rows(:$max-rows --> List) {
    my $n = self!row-limit($max-rows);
    return @!rows.List unless $n.defined;
    return @!rows.List if @!rows.elems <= $n;
    @!rows.head($n).List
}

method !truncation-note(
    :$max-rows,
    Int :$tail-rows,
    Bool :$shape = False,
    --> Str
) {
    my $n = self!row-limit($max-rows);
    return '' unless $n.defined && @!rows.elems > $n;
    my Int $t = ($tail-rows.defined && $tail-rows > 0) ?? $tail-rows.Int !! 0;
    if $t > 0 && @!rows.elems > $n + $t {
        # 头尾模式下省略行 + shape footer 已说清「截了多少」，不再叠中文提示。
        return '' if $shape;
        return "\n... 共 {@!rows.elems} 行，显示前 $n 行与后 $t 行";
    }
    "\n... 共 {@!rows.elems} 行，只显示前 $n 行";
}

method schema(--> Rakuish::Data::Table) {
    my @rows;
    for @!columns -> $c {
        my Str $name = $c.Str;
        my Bool $nullable = @!rows.elems
            && @!rows.grep({ !$_{$name}.defined }).elems > 0;
        @rows.push({
            name     => $name,
            type     => %!types{$name} // 'any',
            nullable => $nullable,
        });
    }
    Rakuish::Data::Table.new(
        :columns<name type nullable>,
        :rows(@rows),
        :types({ name => 'str', type => 'str', nullable => 'bool' }),
    );
}

# 0.69 / ADR-0006 §3：列级摘要仍是**值**（Table），不是文本报告。
# 与 Engine.describe 返回同样的 name/type/nullable/non_null/distinct/total/sample
# 列集合，方便把「文件读进来的 Table」与「数据库里的表」用同一套代码处理。
method describe(Int :$sample = 3 --> Rakuish::Data::Table) {
    my Int $n = ($sample max 0) min 20;
    my @rows;
    for @!columns -> $c {
        my Str $name = $c.Str;
        my @defined = @!rows.map({ $_{$name} }).grep({ .defined }).List;
        my @distinct = @defined.map(*.Str).unique.List;
        @rows.push({
            name     => $name,
            type     => %!types{$name} // 'any',
            nullable => @defined.elems < @!rows.elems,
            non_null => @defined.elems,
            distinct => @distinct.elems,
            total    => @!rows.elems,
            sample   => @distinct.head($n).join(' | '),
        });
    }
    Rakuish::Data::Table.from-rows(@rows,
        :columns<name type nullable non_null distinct total sample>)
}

method column-type(Str $col --> Str) { %!types{$col} // 'any' }

method limit(Int $n --> Rakuish::Data::Table) {
    my @rows = @!rows.head($n);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

# 0.128.0 / §4.9g：Table.head/tail — 评审说 `$t.head(2)` 走到 Any.head
# 返回包着整表的 Seq（因为自定义类没有 head 方法）。limit 已经能取前 N，
# 现在用 head/tail 名字补齐，语义对齐 pandas/DataFrame。
multi method head(Int $n = 10 --> Rakuish::Data::Table) {
    self.limit($n);
}
multi method head(Range $r --> Rakuish::Data::Table) {
    self.limit($r.max + 1).offset($r.min);
}

method tail(Int $n = 10 --> Rakuish::Data::Table) {
    my @rows = @!rows.tail($n);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

method offset(Int $n --> Rakuish::Data::Table) {
    my @rows = @!rows.skip($n).List;
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

method each(&f --> List) {
    @!rows.map(&f).List;
}

method count(--> Int) { @!rows.elems }

# 数值口径与 Stream.!numeric 保持一致：CSV / `!` 输出里的数字是**字符串**，
# 只按 `~~ Numeric` 过滤会把它们全丢掉（实测 sum('size') 返回 0）。
# 这里按字面数值再认一次，不做进制 / 千分位。
my constant NUMERIC-LITERAL = /^ '-'? \d+ [ '.' \d+ ]? $/;

method !numeric(Str $col --> List) {
    my @out;
    for @!rows -> $r {
        my $v = $r{$col};
        next unless $v.defined;
        if $v ~~ Numeric { @out.push($v.Num); next }
        my Str $s = $v.Str.trim;
        @out.push($s.Num) if $s ~~ NUMERIC-LITERAL;
    }
    @out.List;
}

# 0.155.0 / ADR-0069：**空列的聚合是 NULL，不是 0。**
#   `sum` / `mean` 原来在空列上返回 `0e0`，`min` / `max` 返回 `Nil` —— 同一个
#   「没有值」在 Table 里有两个答案，而 SQL（以及 Duckula）回的是 NULL。现在
#   统一成 `Any`（Rakuish 里 NULL 的值表示），和 `$t.sql(...)` 拿回的空值同
#   口径；调用方用 `.defined` 判断，别指望 `+ 0`。
method sum(Str $col --> Any) {
    my @v = self!numeric($col);
    @v.elems ?? @v.sum.Num !! Any;
}

method mean(Str $col --> Any) {
    my @v = self!numeric($col);
    @v.elems ?? (@v.sum / @v.elems).Num !! Any;
}

method min(Str $col --> Any) {
    my @v = self!numeric($col);
    @v.elems ?? @v.min !! Any;
}

method max(Str $col --> Any) {
    my @v = self!numeric($col);
    @v.elems ?? @v.max !! Any;
}

method distinct(*@cols --> Rakuish::Data::Table) {
    my @keep = @cols.elems ?? @cols.map(*.Str) !! @!columns;
    my @rows;
    my %seen;
    for @!rows -> $row {
        my Str $key = @keep.map({ ($row{$_} // '') ~ "\x[1F]" }).join('');
        next if %seen{$key};
        %seen{$key} = True;
        @rows.push($row);
    }
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

# 列合并规则：左列在前、右列其次；右列与已有列重名时加 :suffix（默认 _right），
# **不丢列**。只做纯计算，不碰行 —— Table.join / Stream.join / Stream.zip 共用，
# 免得三处各有一套后缀规则（0.94 / ADR-0029）。
# 返回：columns（输出列名）与 right-map（右列名 → 输出列名）。
method join-columns(@left-cols, @right-cols, Str :$suffix = '_right' --> Hash) {
    my @cols = @left-cols.map(*.Str);
    my %seen = @cols.map({ $_ => True });
    my @map;
    for @right-cols.map(*.Str) -> $c {
        my Str $name = %seen{$c} ?? $c ~ $suffix !! $c;
        %seen{$name} = True;
        @cols.push($name);
        @map.push($c => $name);
    }
    %( columns => @cols.List, right-map => @map.List );
}

# 把一条右行按 right-map 并进左行；$r 未定义时只输出左行
# （left / outer 的未匹配分支）。两侧都不改原 Hash。
method join-merge($l, $r, @right-map --> Hash) {
    my %row = $l.Hash;
    return %row unless $r.defined;
    for @right-map -> $p { %row{$p.value} = $r{$p.key} }
    %row;
}

# 关系连接。**默认 left**，与本项目 0.6x 起的 Table.join 行为一致；
# 想要 SQL / POSIX join 的语义写 :how<inner> —— 两个默认值不同的 API 比
# 一个会静默改变既有脚本行为的 API 更糟，所以这里选择「保持历史默认」。
method join(Rakuish::Data::Table $other, Str :$on,
            Str :$left-on = $on, Str :$right-on = $on,
            Str :$how = 'left', Str :$suffix = '_right'
            --> Rakuish::Data::Table) {

    X::Rakuish::Unsupported.new(
        :detail('join 需要 :on（或同时给 :left-on 与 :right-on）')
    ).throw unless $left-on.defined && $right-on.defined;

    my Str $mode = $how.lc;
    X::Rakuish::Unsupported.new(
        :detail("join 的 :how 只支持 inner / left / right / outer，收到 '{$how}'")
    ).throw unless $mode (elem) ('inner', 'left', 'right', 'outer');

    my %plan = self.join-columns(@!columns, $other.columns, :$suffix);
    my @cols = %plan<columns>.List;
    my @rmap = %plan<right-map>.List;

    my %idx;
    my @order;
    for $other.rows -> $r {
        my Str $k = ($r{$right-on} // '').Str;
        my %slot = %( row => $r, hit => False );
        %idx{$k}.push(%slot);
        @order.push(%slot);
    }

    my @rows;
    for @!rows -> $l {
        my Str $k = ($l{$left-on} // '').Str;
        my $slots = %idx{$k};
        if $slots.defined && $slots.elems {
            for $slots.list -> %slot {
                %slot<hit> = True;
                @rows.push(self.join-merge($l, %slot<row>, @rmap));
            }
        }
        elsif $mode eq 'left' || $mode eq 'outer' {
            @rows.push(self.join-merge($l, Nil, @rmap));
        }
    }
    if $mode eq 'right' || $mode eq 'outer' {
        for @order -> %slot {
            next if %slot<hit>;
            @rows.push(self.join-merge(%(), %slot<row>, @rmap));
        }
    }

    my %types = %!types;
    for @rmap -> $p {
        %types{$p.value} = $other.column-type($p.key);
    }
    Rakuish::Data::Table.new(:columns(@cols), :rows(@rows), :types(%types));
}

method where(&pred --> Rakuish::Data::Table) {
    my @rows = @!rows.grep(&pred);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

method get(Str $col --> List) {
    @!rows.map({ $_{$col} }).List;
}

method select(*@cols --> Rakuish::Data::Table) {
    my @keep = @cols.map(*.Str);
    my @rows = @!rows.map(-> $row {
        my %r;
        for @keep -> $c { %r{$c} = $row{$c} if $row{$c}:exists }
        %r;
    });
    my %t;
    for @keep -> $c { %t{$c.Str} = %!types{$c.Str} // 'any' }
    Rakuish::Data::Table.new(:columns(@keep), :rows(@rows), :types(%t));
}

# 0.120.0 / V-315：把这张表交给 DuckDB（Duckula）跑一段 SQL，结果仍是 Table。
#   $t.sql('select kind, count(*) c from rakuish_t group by 1 order by c desc')
# 表在 SQL 里的名字默认 `t`（:name 可改）。Duckula 是可选依赖：
# 没装时抛 X::Rakuish::Unsupported，并给安装提示，不会在 `use` 阶段就把
# 原生 libduckdb 拖进来。
method sql(Str $query, Str :$name = 't' --> Rakuish::Data::Table) {
    require Rakuish::Data::Duck;
    Rakuish::Data::Duck::table-sql(self, $query, :$name);
}

# 多列时**从左到右是主 → 次**：`sort-by('dept', 'age')` 先按 dept，再按 age。
# 这与链式 `sort-by('age').sort-by('dept')` 的顺序相反 —— 链式依赖稳定排序，
# 后写的才是主键；两种写法都保留，单列调用行为不变。
method sort-by(*@cols, Bool :$reverse = False --> Rakuish::Data::Table) {
    die "sort-by 至少需要一个列名" unless @cols;
    my @keys = @cols.map(*.Str);
    my @rows = @!rows.sort(-> $a, $b {
        my Order $c = Order::Same;
        for @keys -> $col {
            my $av = $a{$col};
            my $bv = $b{$col};
            $c = $reverse
                ?? (($bv.defined ?? $bv !! '') cmp ($av.defined ?? $av !! ''))
                !! (($av.defined ?? $av !! '') cmp ($bv.defined ?? $bv !! ''));
            last unless $c == Order::Same;
        }
        $c;
    });
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

method first(Int $n = 1 --> Rakuish::Data::Table) {
    my @rows = @!rows.head($n);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

method last(Int $n = 1 --> Rakuish::Data::Table) {
    my @rows = @!rows.tail($n);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows), :types(%!types));
}

method !cell($v, Str :$null --> Str) {
    return ($null // '') unless $v.defined;
    given $v {
        # 显示层统一 '/'：Windows 上 .dir 子项会拼成 'C:/cwd\child'。
        when IO::Path { self!sanitize-display($v.Str.subst(:g, '\\', '/')) }
        when Hash | Positional {
            self!sanitize-display(JSON::Fast::to-json($v, :!pretty))
        }
        default { self!sanitize-display($v.Str) }
    }
}

# 表格是**外部数据**的显示出口：不可信 CSV / JSON 里的 ESC / OSC / CSI
# 序列能清屏、改窗口标题、写剪贴板，甚至画出伪造提示符。渲染前统一剥掉
# C0 / C1 控制符与终端转义序列。只改显示，不改 rows 里的数据本身。
method !sanitize-display(Str $s --> Str) {
    return $s unless $s ~~ /<[\x00..\x08\x0B\x0C\x0E..\x1F\x7F\x80..\x9F]>/;
    my Str $x = $s;
    # OSC（ESC ] ... BEL 或 ST），再 CSI（ESC [ 参数 终止符）。
    $x ~~ s:g/\x1B\] [<!before \x1B\\> .]* [\x07 | \x1B\\]//;
    $x ~~ s:g/\x1B\[ <[\x30..\x3F]>* <[\x20..\x2F]>* <[\x40..\x7E]>//;
    # 剩下的孤立 ESC、C0（保留 \t / \n）与 C1。
    $x ~~ s:g/<[\x00..\x08\x0B\x0C\x0E..\x1F\x7F\x80..\x9F]>//;
    $x;
}

# ── 显示宽度（V-385 / 1.2.2）────────────────────────────────────────
# 对齐不能用 `.chars`：CJK 字符在终端里占两列，`.chars` 只数 1，
# 整列会随中文错位（用户贴的 Duckula 输出就是这个问题）。这里按
# East Asian Wide / Fullwidth 的码位区间算 2，组合符与零宽字符算 0。
my constant WIDE-RANGES = (
    0x1100 .. 0x115F, 0x2E80 .. 0x303E, 0x3041 .. 0x33FF,
    0x3400 .. 0x4DBF, 0x4E00 .. 0x9FFF, 0xA000 .. 0xA4CF,
    0xAC00 .. 0xD7A3, 0xF900 .. 0xFAFF, 0xFE10 .. 0xFE19,
    0xFE30 .. 0xFE6F, 0xFF00 .. 0xFF60, 0xFFE0 .. 0xFFE6,
    # Emoji_Presentation（默认按 emoji 呈现、终端里占两列）。
    0x231A .. 0x231B, 0x23E9 .. 0x23EC, 0x23F0 .. 0x23F0,
    0x23F3 .. 0x23F3, 0x25FD .. 0x25FE, 0x2614 .. 0x2615,
    0x2648 .. 0x2653, 0x267F .. 0x267F, 0x2693 .. 0x2693,
    0x26A1 .. 0x26A1, 0x26AA .. 0x26AB, 0x26BD .. 0x26BE,
    0x26C4 .. 0x26C5, 0x26CE .. 0x26CE, 0x26D4 .. 0x26D4,
    0x26EA .. 0x26EA, 0x26F2 .. 0x26F3, 0x26F5 .. 0x26F5,
    0x26FA .. 0x26FA, 0x26FD .. 0x26FD, 0x2705 .. 0x2705,
    0x270A .. 0x270B, 0x2728 .. 0x2728, 0x274C .. 0x274C,
    0x274E .. 0x274E, 0x2753 .. 0x2755, 0x2757 .. 0x2757,
    0x2795 .. 0x2797, 0x27B0 .. 0x27B0, 0x27BF .. 0x27BF,
    0x2B1B .. 0x2B1C, 0x2B50 .. 0x2B50, 0x2B55 .. 0x2B55,
    0x1F004 .. 0x1F004, 0x1F0CF .. 0x1F0CF, 0x1F18E .. 0x1F18E,
    0x1F191 .. 0x1F19A, 0x1F200 .. 0x1F2FF, 0x1F300 .. 0x1F64F,
    0x1F680 .. 0x1F6FF, 0x1F900 .. 0x1F9FF, 0x1FA70 .. 0x1FAFF,
    0x20000 .. 0x3FFFD,
);
my constant ZERO-WIDTH-RANGES = (
    0x0300 .. 0x036F, 0x200B .. 0x200F, 0x20D0 .. 0x20FF,
    0xFE00 .. 0xFE0F, 0xFE20 .. 0xFE2F, 0x1F3FB .. 0x1F3FF,
);

# 入参是**字素簇**（`.comb` 的结果），不是码位：❤️ 是 U+2764+U+FE0F 两码位
# 一字素，国旗是两码位一字素，ZWJ 家庭序列更多 —— 只看首码位会数错。
# `.chars` 在 NFG 字符串上只数 1（❤️ / 🇨🇳 都算一个字素），所以多码位判定
# 必须走 `.ords`（真实码位列表）；`.ord` 只给首码位。
# 字素宽度是纯函数，`pad` / 列宽 / 截断会反复算同一个字素（审查 P2）。
# 缓存按字素字符串记忆，设个上限防止长时间会话里无限增长。
my %CHAR-WIDTH;
my constant CHAR-WIDTH-CACHE-MAX = 4096;

method !char-width(Str $g --> Int) {
    return %CHAR-WIDTH{$g} if %CHAR-WIDTH{$g}:exists;
    my @cp = $g.ords.List;
    my Int $w;
    # U+FE0F（emoji 变体选择符）让前面的基础字符按两列呈现：❤️ / 1️⃣。
    if @cp.elems > 1 && @cp.first(0xFE0F).defined {
        $w = 2;
    }
    # 一对区域指示符（🇨🇳）显示成一个两列旗子。
    elsif @cp.elems > 1 && @cp[0] >= 0x1F1E6 && @cp[0] <= 0x1F1FF {
        $w = 2;
    }
    else {
        my Int $o = @cp.elems ?? @cp[0] !! 0;
        if ZERO-WIDTH-RANGES.first({ $o >= $_.min && $o <= $_.max }) {
            $w = 0;
        }
        elsif WIDE-RANGES.first({ $o >= $_.min && $o <= $_.max }) {
            $w = 2;
        }
        else {
            $w = 1;
        }
    }
    %CHAR-WIDTH = () if %CHAR-WIDTH.elems >= CHAR-WIDTH-CACHE-MAX;
    %CHAR-WIDTH{$g} = $w;
    $w;
}

method !disp-width(Str $s --> Int) {
    my Int $w = 0;
    for $s.comb -> $g { $w += self!char-width($g) }
    $w;
}

method !pad(Str $s, Int $w, Bool :$right = False --> Str) {
    my Int $gap = $w - self!disp-width($s);
    return $s if $gap <= 0;
    $right ?? (' ' x $gap) ~ $s !! $s ~ (' ' x $gap);
}

# 单元格里的 `\n` 必须按视觉行拆开：否则一条多行文本会把边框撑破。
method !cell-lines(Str $s --> List) {
    $s.split("\n", :skip-empty(False)).List;
}

method !block-width(Str $s --> Int) {
    self!cell-lines($s).map({ self!disp-width($_) }).max // 0;
}

# `:max-col-width` 按显示列数截断，留 1 列给省略号。
method !clip-line(Str $s, Int $max --> Str) {
    return $s if $max <= 0 || self!disp-width($s) <= $max;
    my Str $out = '';
    my Int $w = 0;
    for $s.comb -> $g {
        my Int $gw = self!char-width($g);
        last if $w + $gw > $max - 1;
        $out ~= $g;
        $w += $gw;
    }
    $out ~ '…';
}

method !clip-cell(Str $s, Int $max --> Str) {
    self!cell-lines($s).map({ self!clip-line($_, $max) }).join("\n");
}

# pandas 式可选行（评审 P1.6 / V-341）：`:index` 前置行号列、`:dtype` 追加
# 一行 `dtypes: c1 int, c2 str`、`:shape` 追加一行 `(N rows × M cols)`。
# 三个开关默认全关 —— 不带选项的输出形态是既有契约（`gist` / `Str` 都走
# 这里，t/08 / t/11 / t/17 按它断言），新增能力不能改变老输出。
#
# V-385 / 1.2.2：宽度改按**显示列数**算（CJK 占 2），int/num 列右对齐；
# `:box` 换成 Unicode 边框，给 REPL 的默认展示用（`gist` 仍是老版式）。
method to-text(:$max-rows, Int :$tail-rows, Bool :$index = False, Bool :$dtype = False,
               Bool :$shape = False, Bool :$box = False,
               Str :$null, Int :$max-col-width, Int :$fit-width --> Str) {
    my @headers = @!columns.map(*.Str);
    return '' unless @headers.elems;
    # 1.2.4 / V-387：`:tail-rows` 打开 pandas 式「头 + … + 尾」。只有
    # `max-rows + tail-rows` 都填满且确实截断时才插省略行；不传时与原来的
    # 「只显示前 N 行」完全一致（to-markdown / to-json 也不受影响）。
    my $limit = self!row-limit($max-rows);
    my Int $tail = ($tail-rows.defined && $tail-rows > 0) ?? $tail-rows.Int !! 0;
    my @source = @!rows.List;
    my Bool $split = $limit.defined && $tail > 0
        && @source.elems > $limit + $tail;
    my @shown = $split
        ?? (|@source.head($limit), |@source.tail($tail)).List
        !! self!display-rows(:$max-rows).List;
    my Int $head-count = $split ?? $limit.Int !! @shown.elems;
    my @heads = $index ?? ('#', |@headers) !! @headers;
    # 行号是**当前表内**的 0 基序号（Table 没有 pandas 那种可命名的 index）：
    # limit/offset 之后从 0 重新数，别指望它等于原始行号。头尾模式下尾部的
    # 行号用它在整表里的真实位置，才看得出「后面还有多少」。
    my @all;
    my Int $i = 0;
    for @shown -> $row {
        my @cells = @headers.map({ self!cell($row{$_}, :$null) });
        if $index {
            my Str $label = $i.Str;
            $label = (@source.elems - (@shown.elems - $i)).Str
                if $split && $i >= $head-count;
            @cells.unshift($label);
        }
        @all.push(@cells.List);
        $i++;
    }
    if $split {
        my $ell-row = $index
            ?? ('…', |('…' xx @headers.elems)).List
            !! ('…' xx @headers.elems).List;
        @all = (|@all.head($head-count).List, item($ell-row),
                |@all.skip($head-count).List).List;
    }
    # 1.2.6 / V-388：`:fit-width` 按各列**内容自然宽度**分配预算 —— 窄列
    # （行号 / 计数）只占它需要的几列，剩下的全给宽列。旧的单一 cap 是
    # 所有列平均分，2 列表里窄列白占一半，宽列只能显示一半终端宽度。
    my @caps;
    if $fit-width.defined && $fit-width > 0 {
        my Int $ncols = @heads.elems;
        my @nat = (^$ncols).map(-> $i {
            (@heads[$i].Str, |@all.map({ $_[$i] }))
                .map({ self!block-width($_) }).max // 1;
        }).List;
        my Int $overhead = $box
            ?? 2 + 3 * ($ncols - 1) + 2 * $ncols
            !! 2 * ($ncols - 1);
        my Int $avail = ($fit-width - $overhead) max $ncols;
        @caps = @nat.List;
        if @nat.sum > $avail {
            # 水填：窄列先按自然宽度钉住，剩余预算在宽列之间均分。
            my Bool @fixed = False xx $ncols;
            @fixed[0] = True if $index;      # 行号列不压缩
            my Int $guard = 0;
            while ++$guard <= $ncols + 2 {
                my @flex = (^$ncols).grep({ !@fixed[$_] }).List;
                last unless @flex.elems;
                my Int $used = (^$ncols).grep({ @fixed[$_] })
                                        .map({ @caps[$_] }).sum;
                my Int $share = (($avail - $used) / @flex.elems).floor;
                my Bool $shrunk = False;
                for @flex -> $i {
                    if @nat[$i] <= $share { @fixed[$i] = True; $shrunk = True }
                }
                unless $shrunk {
                    for @flex -> $i { @caps[$i] = $share max 1 }
                    last;
                }
            }
        }
        @caps = @caps.map(* max 1).List;
    }
    if @caps.elems || ($max-col-width.defined && $max-col-width > 0) {
        # 表头也截断：只截数据行的话，长列名照样能把表格撑出终端宽度。
        my Int $fallback = ($max-col-width.defined && $max-col-width > 0)
            ?? $max-col-width !! 0;
        my &cap-of = -> Int $i { (@caps.elems ?? @caps[$i] !! 0) || $fallback };
        @heads = @heads.kv.map(-> $i, $h {
            self!clip-line($h.Str, cap-of($i))
        }).List;
        @all = @all.map(-> $r {
            $r.kv.map(-> $i, $c { self!clip-cell($c, cap-of($i)) }).List
        }).List;
    }
    # 数值列右对齐（数字个位对齐才看得出量级)；文本 / 时间列左对齐。
    my @numeric = @headers.map(-> $h {
        my Str $ty = %!types{$h} // 'any';
        $ty eq 'int' || $ty eq 'num';
    });
    @numeric.unshift(True) if $index;
    my @widths = @heads.kv.map(-> $i, $h {
        my @texts = ($h.Str, |@all.map({ $_[$i] }));
        @texts.map({ self!block-width($_) }).max // 1;
    });
    my @head-lines = @heads.map({ self!cell-lines($_.Str) });
    my @row-lines = @all.map(-> $r {
        $r.map({ self!cell-lines($_) }).List
    });
    my @lines;
    if $box {
        @lines.push(self!box-rule('┌', '┬', '┐', @widths));
        @lines.append(self!grid-lines(@head-lines, @widths, @numeric, ' │ ', '│'));
        @lines.push(self!box-rule('├', '┼', '┤', @widths));
        for @row-lines -> @cells {
            @lines.append(self!grid-lines(@cells, @widths, @numeric, ' │ ', '│'));
        }
        @lines.push(self!box-rule('└', '┴', '┘', @widths));
    }
    else {
        @lines.append(self!grid-lines(@head-lines, @widths, @numeric, '  '));
        @lines.push(@widths.map(-> $w { '-' x $w }).join('  '));
        for @row-lines -> @cells {
            @lines.append(self!grid-lines(@cells, @widths, @numeric, '  '));
        }
    }
    # 省略提示落在数据行之后、dtypes/shape 之前：贴在最后一行后面会被
    # 读成「shape 是被截断的」，而 shape 讲的是整表。
    my Str $note = self!truncation-note(:$max-rows, :$tail-rows, :$shape);
    @lines.push($note.trim) if $note.chars;
    @lines.push(self!dtype-line) if $dtype;
    @lines.push(self!shape-line) if $shape;
    @lines.join("\n");
}

# 一个逻辑行的多个视觉行（多行单元格）。不画行间横线，避免把一条记录切碎。
method !grid-lines(@cells, @widths, @numeric, Str $sep, Str $edge? --> List) {
    my Int $h = @cells.map({ .elems }).max // 1;
    my @out;
    for ^$h -> $ln {
        my Str $body = @widths.kv.map(-> $i, $w {
            my Str $v = @cells[$i][$ln] // '';
            self!pad($v, $w, :right(@numeric[$i]));
        }).join($sep);
        @out.push($edge.defined ?? $edge ~ ' ' ~ $body ~ ' ' ~ $edge !! $body);
    }
    @out.List;
}

method !box-rule(Str $l, Str $m, Str $r, @widths --> Str) {
    $l ~ @widths.map(-> $w { '─' x ($w + 2) }).join($m) ~ $r;
}

method !dtype-line(--> Str) {
    'dtypes: ' ~ @!columns.map(-> $c { "{$c.Str} {%!types{$c.Str} // 'any'}" }).join(', ');
}

# shape 用**整表**行数（不是被 :max-rows 截断后显示的行数）：pandas 的
# `(1000 rows × 3 cols)` 讲的是表有多大，不是这次打印了多少行。
method !shape-line(--> Str) {
    '(' ~ self.count ~ ' rows × ' ~ @!columns.elems ~ ' cols)';
}

# JSON 里不能插入「省略」文本，否则不再是合法 JSON：这里只截断行数。
method to-json(Bool :$pretty = False, :$max-rows --> Str) {
    JSON::Fast::to-json(self!display-rows(:$max-rows).Array, :$pretty);
}

method to-markdown(:$max-rows --> Str) {
    my @headers = @!columns.map(*.Str);
    return '' unless @headers.elems;
    my @lines;
    @lines.push('| ' ~ @headers.join(' | ') ~ ' |');
    @lines.push('| ' ~ @headers.map({ '---' }).join(' | ') ~ ' |');
    for self!display-rows(:$max-rows) -> $row {
        @lines.push('| ' ~ @headers.map({ self!cell($row{$_}) }).join(' | ') ~ ' |');
    }
    @lines.join("\n") ~ self!truncation-note(:$max-rows);
}

# ── HTML 出口（0.110.0 / V-301）──────────────────────────────────────
# 给 notebook / Jupyter 的 `text/html` 用：同一份 rows，换成标签而不是对齐空格。
# 转义只有 `html-escape` 一份实现，和 to-text / to-markdown 共用 !display-rows
# 与 !cell —— 不重写取值规则。样式是内联的：Jupyter 不会给我们加 CSS，
# 裸 <table> 在页面上没有边框，读起来比等宽文本还差。
#
# 它是纯函数（不碰属性之外的 IO），所以可以 `Rakuish::Data::Table.html-escape(...)`
# 在类型对象上调用 —— 与 csv-cell 同一个模式。
method html-escape($v --> Str) {
    my Str $s = $v.defined ?? $v.Str !! '';
    # `&` 必须先换，否则会把后面生成的实体再转一次。
    $s.subst('&', '&amp;', :g)
      .subst('<', '&lt;', :g)
      .subst('>', '&gt;', :g)
      .subst('"', '&quot;', :g);
}

method to-html(:$max-rows --> Str) {
    my @headers = @!columns.map(*.Str);
    return '' unless @headers.elems;
    my Str $th = 'border-bottom:1px solid #ccc;padding:4px 10px;'
               ~ 'text-align:left;background:#f4f4f4;font-weight:600';
    my Str $td = 'border-bottom:1px solid #ddd;padding:4px 10px;text-align:left';
    my Str $head = @headers.map({
        '<th style="' ~ $th ~ '">' ~ self.html-escape($_) ~ '</th>'
    }).join;
    my @body;
    for self!display-rows(:$max-rows) -> $row {
        @body.push('<tr>' ~ @headers.map({
            '<td style="' ~ $td ~ '">' ~ self.html-escape(self!cell($row{$_})) ~ '</td>'
        }).join ~ '</tr>');
    }
    my Str $tbl = '<table style="border-collapse:collapse;font:13px/1.45 '
                ~ 'ui-monospace,SFMono-Regular,Consolas,monospace">'
                ~ '<thead><tr>' ~ $head ~ '</tr></thead>'
                ~ '<tbody>' ~ @body.join ~ '</tbody></table>';
    # 截断说明留在表下面（HTML 里不能像文本那样塞进表尾）。
    my Str $note = self!truncation-note(:$max-rows).trim;
    $note.chars
        ?? $tbl ~ "\n<p style=\"color:#666;font-size:12px;margin:6px 0 0\">"
                 ~ self.html-escape($note) ~ '</p>'
        !! $tbl;
}

# 0.91.0：CSV 序列化下沉到 Table —— Stream 的 `.csv` 出口与
# `Rakuish::Data::to-csv-data` 共用同一份引号规则，不抄第二遍。
# CSV 序列化只有这一份实现：`to-csv` 用它拼整份文本，`Stream` 的
# `.exec(:format<csv>)` 用它**逐行**往子进程 stdin 里写（0.93 / ADR-0028）。
# 引号 / 逗号 / 换行的规则写两处迟早会漂，所以拆成三个可按行调用的方法。
# 都是纯函数，不碰属性 —— 因此可以 `Rakuish::Data::Table.csv-line(...)` 这样
# 在类型对象上调用，不需要 Stream 先造一个 Table。
method csv-cell($v --> Str) {
    my Str $s = $v.defined ?? $v.Str !! '';
    # 显示/导出统一 '/'：Windows 上 IO::Path.Str 是反斜杠。
    $s = $s.subst(:g, '\\', '/') if $v ~~ IO::Path;
    my Bool $need-quote = $s.contains(',') || $s.contains('"')
        || $s.contains("\n") || $s.contains("\r");
    $need-quote ?? '"' ~ $s.subst('"', '""', :g) ~ '"' !! $s;
}

method csv-header(@cols --> Str) {
    @cols.map({ self.csv-cell($_) }).join(',');
}

method csv-line(@cols, $row --> Str) {
    @cols.map({ self.csv-cell($row{$_}) }).join(',');
}

method to-csv(--> Str) {
    my @headers = @!columns.map(*.Str);
    return '' unless @headers.elems;
    my @lines;
    @lines.push(self.csv-header(@headers));
    for @!rows -> $row {
        @lines.push(self.csv-line(@headers, $row));
    }
    @lines.join("\n") ~ "\n";
}

method gist(--> Str) { self.to-text }
