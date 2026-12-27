unit class Rakuish::REPL::Render;

# Render：会话渲染层（组合式重构第二步，见 docs/design-session-composition.md §4.2）。
# 从 Session 与 Session::Diagnostics 拆出的渲染逻辑与值渲染辅助；
# 经注入的 $.session 读会话公开访问器（color/tty/width/height/index/shell/prompt）。
#
# 规则：
#   · 只读会话状态经 $.session（公开访问器），不触碰会话私有属性；
#   · 不包含 EVAL / 求值 / 命令分发逻辑；
#   · 方法体与源实现逐字节一致，只做 ! 前缀公开化与会话引用替换。

use Rakuish::REPL::Chrome;
use Rakuish::REPL::Output;
use Rakuish::Result;
use Rakuish::Command;
# 1.33.2 / Phase 2 Batch 2：Data::Table / Data::Stream / Data 不在编译期 use ——
# 值的类型判定改 `$v.^name eq '…'`（零加载）；真要用到 Table 构造的方法才
# `require Rakuish::Data::Table`（render-wide-table / render-table-value 的
# Frame 分支）。`-e` 的 render 不再为 Data 子图买单。

has $.session;
has Bool $.want-display is rw = False;
has @!displays;
# !finish（Session）写、render 读：判「这一格是不是声明格」的渲染期副本
has Str $.render-source is rw = '';

my constant FRAME-MAX-ROWS = 50;
my constant FRAME-HEAD-ROWS = 25;
my constant FRAME-TAIL-ROWS = 25;

# 1.2.5 / V-388：表格必须落在终端宽度里。magnet 链接、长 URL 这类单元格
# 能有几百列宽，一张 4 列的表就能把屏幕撑爆 —— WSL / Windows Terminal 会
# 硬折行，边框散架。`:max-col-width` 只截断不补宽，窄列不受影响。
my constant MIN-COL-WIDTH = 6;

# 宽表补充（V-388）：列太多时「平均分配再每列截断」会把每列压成 `08424…`，
# 编号 / 姓名全都分不出来（18 列挤进 200 列终端时每列只有 6 列宽）。低于这个
# 可读宽度就不再压所有列，改为与 DuckDB 一样折叠中间列、保留头尾列，并提示
# 用 select 收窄 —— 仍然遵守 V-388：TTY 下不超出终端宽度。
my constant MIN-READABLE-CAP = 10;

my constant MAX-RENDER-CHARS = 4000;

my constant BUF-PREVIEW = 16;

method render-prompt(--> Str) {
    return '' unless $!session.prompt.defined;
    my Str $text = '';
    my Bool $ok = True;
    {
        CATCH { default { $ok = False } }
        my $cap = CapturingOut.new;
        temp $*OUT = $cap;
        temp $*ERR = $cap;
        my $v = $!session.prompt.();
        $text = $v.defined ?? $v.Str !! '';
    }
    return '' unless $ok;
    # prompt 必须是单行：行编辑器按行计算光标位置。
    $text.subst(:g, /<[\r\n]>/, ' ');
}

method render-command-help(@specs --> Str) {
    my Int $w = @specs.map(*.name.chars).max // 0;
    my Bool $c = self.color-on;
    # padding 按纯文本名字长度算；着色不参与对齐。
    @specs.sort({ .name }).map({
        paint(.name, active-clr(){'b-cyan'}, $c)
        ~ (' ' x ($w - .name.chars + 2))
        ~ paint(.summary, active-clr()<dim>, $c)
    }).join("\n");
}

method render-env-hash(%h --> Str) {
    my Bool $c = self.color-on;
    %h.keys.sort({ .Str }).map({
        paint($_.Str, active-clr()<cyan>, $c) ~ '=' ~ %h{$_}.Str
    }).join("\n");
}

method render-stat(Stat $s --> Str) {
    my Bool $c = self.color-on;
    # $value 可能是 IO::Path / Int / Bool，统一在这里 stringify —— 原来用
    # 字符串插值自动转了，包成函数后必须显式做。
    my sub k(Str $name, $value --> Str) {
        paint($name, active-clr()<dim>, $c) ~ ': ' ~ $value.Str
    }
    my @lines;
    @lines.push(k('path', $s.path.Str.subst(:g, '\\', '/')));
    @lines.push(k('type', $s.type));
    @lines.push(k('size', $s.size.Str));
    @lines.push(k('mode', '0' ~ $s.mode.fmt('%o'))) if $s.mode > 0;
    # Windows 的 modified 可能是 1969 年假值；不可信就不显示，别给用户看 -0.15。
    my $y2k = Instant.from-posix(946684800);
    @lines.push(k('modified', $s.modified.DateTime.Str))
        if $s.modified.defined && $s.modified >= $y2k;
    @lines.push(k('readable', $s.readable.Str)
                ~ '  ' ~ k('writable', $s.writable.Str)
                ~ '  ' ~ k('executable', $s.executable.Str));
    @lines.join("\n");
}

method render-write(WriteResult $w --> Str) {
    my Bool $c = self.color-on;
    my Str $text = paint('wrote', active-clr()<green>, $c)
        ~ " {$w.bytes} bytes to {$w.path.subst(:g, '\\', '/')}";
    $text ~= ' (backup: ' ~ $w.backup.subst(:g, '\\', '/') ~ ')' if $w.backup.chars;
    $text ~= ' ' ~ paint('[non-atomic]', active-clr()<yellow>, $c) unless $w.atomic;
    $text;
}

method color-on(--> Bool) {
    return False unless $!session.color;
    $!session.tty;
}

method set-color(Bool $on --> Nil) {
    $!session.color = $on;
    $!session.shell.color = $on if $!session.shell.defined;
}

method set-tty(Bool $on --> Nil) {
    $!session.tty = $on;
    $!session.shell.tty = $on if $!session.shell.defined;
}

method set-display(Bool $on --> Nil) { $!want-display = $on; Nil }

method add-display(%bundle --> Nil) {
    @!displays.push(%bundle);
    Nil
}

method take-displays(--> List) {
    my @d = @!displays.List;
    @!displays = ();
    @d.List;
}

method pager-page-size(--> Int) {
    $!session.height > 2 ?? $!session.height - 2 !! 20;
}

method set-size(Int :$width = 0, Int :$height = 0 --> Nil) {
    $!session.width  = $width  if $width  > 0;
    $!session.height = $height if $height > 0;
    if $!session.shell.defined {
        $!session.shell.width  = $!session.width  if $width  > 0;
        $!session.shell.height = $!session.height if $height > 0;
    }
}

method render(Result $r --> Str) {
    my @lines;
    # 0.90.0 / ADR-0024：流式输出的字节已经实时写过，不能再重放。
    @lines.push($r.out.chomp) if !$r.streamed && $r.out.chars;
    # Shell 薄层的 Result 也按普通值展示；exec 的 value 是审计 Hash，不能套。
    # 0.77.0：op 名单从 Shell 的命令表取，不再在这里另抄一份 —— 抄写版漏过
    # doc / pushd / popd / dirs / bookmark（它们的 out 已经自带文本，所以之前
    # 没暴露；但下一次新增命令就会踩）。
    my List $shell-ops = $!session.shell.shell-command-names;
    my Bool $value-op = $r.op eq 'eval' || ($r.op (elem) $shell-ops);
    my Bool $shell-op = ($r.op (elem) $shell-ops);
    my Bool $shell-value = $r.op eq 'ls' && $r.out.chars == 0;
    if $r.ok && $r.value-defined && $value-op && (!$shell-op || $shell-value) {
        my $v = $r.value;
        # junction 不能进 fmt / smartmatch：Raku 会把参数逐分支喂给函数体。
        # 展示用它自己的 `.raku`（`any(1, 2)`），`_` / `Out[n]` 里仍是原对象。
        $v = $v.raku if $v.WHAT === Junction;
        if $v ~~ Result {
            @lines.push($v.display);
        }
        elsif $v.^name eq 'Rakuish::Data::Table' || $v.^name eq 'Duckula::Frame' {
            @lines.push(self.render-table-value($v));
        }
        elsif $v.^name eq 'Rakuish::Data::Stream' {
            # 0.91.0：流的默认展示就是它自己的表格形态（与 Table 一致）。
            # 这里会真的消费一次；一次性来源（游标）被展示后再取会明确报错，
            # 所以 Out[n] 里存的是「已经渲染过的流」，不是可以反复读的东西。
            @lines.push($v.text);
        }
        elsif $r.op eq 'ls' && $v ~~ Positional && $v.elems == 0 {
            # 空目录：shell ls 不打印任何东西
        }
        elsif $v ~~ Positional && $v.elems && $v.all ~~ IO::Path {
            # ls / glob / recent 的 shell 风格列表
            @lines.push(self.render-path-list($v));
        }
        elsif $v ~~ Positional && $v.elems && $v.all ~~ CommandSpec {
            # help() 的命令列表
            @lines.push(self.render-command-help($v));
        }
        elsif $v ~~ Positional && $v.elems && $v.all ~~ Str {
            # registry.names 这类字符串列表，一行一个
            @lines.push($v.join("\n"));
        }
        elsif $v ~~ Str {
            # read / pwd：shell 习惯是直接显示内容/路径，不显示 Raku 引号
            @lines.push($v);
        }
        elsif $v ~~ Hash {
            # env()：shell `env` 风格
            @lines.push(self.render-env-hash($v));
        }
        elsif $v ~~ Stat {
            @lines.push(self.render-stat($v));
        }
        elsif $v ~~ WriteResult {
            @lines.push(self.render-write($v));
        }
        elsif $v ~~ IO::Path {
            # cd / ls().pick 等单路径结果；显示层统一 '/'（cwd 是 'C:/...'，
            # 而 .dir 子项在 Windows 上会拼成 'cwd\child'，不归一会半 / 半 \）。
            @lines.push($v.Str.subst(:g, '\\', '/'));
        }
        elsif $v.^name eq 'Rakuish::Display::Shown' {
            # 0.124.0 / ADR-0048：display() 的哨兵。内容已在调用时写进 out，
            # 这里不再套 `Out[n] =`（否则一格会显示两遍）。
        }
        else {
            @lines.push(paint("Out[{$!session.index}] =", active-clr()<dim>, self.color-on)
                        ~ ' ' ~ self.fmt($v));
        }
    }
    # 0.125.0 / §4.9b：Nil / 类型对象（Int.WHAT）value-defined=False 但
    # 应该有 Out 行。Raku 里 Nil 是合法求值结果，用户输入了就该看到 "Nil"。
    # 注意：声明格（sub/class/module/constant）也是 value-defined=False，
    # 但 P0 V-320 特意要求它们不渲染 Out — 用声明关键字前缀过滤。
    # 0.161.3：源码取 `!render-source`（`!finish` 清 cell-source 之前留的副本）。
    # 以前这里读 `$!cell-source`，但它永远已经被清空 → 整个分支是死代码，
    # `Int` / `Int.WHAT` / `Nil` 都静默（2026-12-01 用户报障）。
    # 源码为空（独立调 render，比如测试里的 `$s.render($decl)`）时仍跳过。
    elsif $r.ok && !$r.value-defined && $r.op ne 'shell' && $r.op ne 'shell-eval'
         && $!render-source.chars
         && $!render-source !~~ /^ \s* (sub | class | grammar | role | module | enum | constant | subset | multi | proto) <|w>/ {
        # 未定义值有两种：类型对象（`Int`、`Int.WHAT`）与 `Nil`。
        # Raku REPL 把类型对象显示成 `(Int)`，把 Nil 显示成 `Nil`；
        # 但 Nil 赋进 `Mu` 属性后已经是 `Any`，两者在值层不可分 ——
        # 用 `^name` 区分：`Any` 按 Nil 显示，其余按类型对象。
        my Str $g = $r.value.^name eq 'Any' ?? 'Nil' !! '(' ~ $r.value.^name ~ ')';
        @lines.push(paint("Out[{$!session.index}] =", active-clr()<dim>, self.color-on) ~ ' ' ~ $g);
    }
    @lines.push(paint('错误: ' ~ $r.err.trim, active-clr()<red>, self.color-on)) if $r.err.chars;
    # 0.125.0 / §4.9f：timed/bench/perf 在 Out[n] 后显示耗时。
    # Kernel 会把 timed 的 Result 再包一层 eval，所以要么 op 是 timed/bench/perf，
    # 要么 value 里嵌了一个 timed/bench/perf Result — 两种都要抓。
    my Bool $is-timed = $r.op ~~ <timed bench perf>;
    $is-timed ||= $r.value ~~ Rakuish::Result::Result && $r.value.op ~~ <timed bench perf>;
    if $is-timed {
        my $elapsed = $r.elapsed // ($r.value ~~ Rakuish::Result::Result ?? $r.value.elapsed !! Nil);
        if $elapsed.defined {
            my Int $ms = ($elapsed * 1000).round;
            @lines.push(paint(sprintf("（耗时 %d ms）", $ms), active-clr()<dim>, self.color-on));
        }
    }
    @lines.join("\n")
}

method fits-width(Str $text --> Bool) {
    return True unless $!session.tty && $!session.width > 0;
    # 顶框全是宽度 1 的制表符，`.chars` 就是整张表的显示宽度。
    my $first = $text.lines.head;
    ($first.defined ?? $first.chars !! 0) <= $!session.width;
}

method col-cap(Int $cols --> Int) {
    return 0 unless $cols > 0;
    # 左右边框 2 + 列间分隔 3×(n-1) + 每列左右各 1 个内边距 2n
    my Int $overhead = 2 + 3 * ($cols - 1) + 2 * $cols;
    (($!session.width - $overhead) / $cols).floor max MIN-COL-WIDTH;
}

method fit-cap(Int $cols --> Int) {
    return 0 unless $cols > 0 && $!session.width > 0;
    my Int $overhead = 2 + 3 * ($cols - 1) + 2 * $cols;
    ((($!session.width - $overhead) / $cols).floor) max 1;
}

method table-text($t, Int :$cap = 0, Int :$fit-width = 0 --> Str) {
    my %opts = :box, :shape;
    if $t.elems > FRAME-MAX-ROWS {
        %opts<max-rows>  = FRAME-HEAD-ROWS;
        %opts<tail-rows> = FRAME-TAIL-ROWS;
    }
    %opts<max-col-width> = $cap if $cap > 0;
    # 1.2.6：按内容分配宽度，而不是每列平均分。
    %opts<fit-width> = $fit-width if $fit-width > 0;
    $t.to-text(|%opts);
}

method render-wide-table($t, Int :$total = 0, Bool :$trim = True --> Str) {
    require Rakuish::Data::Table;
    my @names = $t.columns.map(*.Str);
    my Int $cols = @names.elems;
    my Int $rows = $total > 0 ?? $total !! $t.elems;
    my Bool $cut = $trim && $t.elems > FRAME-MAX-ROWS;
    my @shown = $cut
        ?? (|$t.rows.head(FRAME-HEAD-ROWS),
            do { my %ell = @names.map({ $_ => '…' }); %ell },
            |$t.rows.tail(FRAME-TAIL-ROWS)).List
        !! $t.rows.List;

    # 与 DuckDB 一致：放不下的**中间列**折叠成一列 `...`，表头与结尾的列保留。
    # 保留 k 列（k < cols）时前 ⌈k/2⌉ 列从左侧取，其余从右侧取。
    my &pick = -> Int $k {
        my Int $left  = ($k + 1) div 2;
        my Int $right = $k - $left;
        my @head = @names[^$left].List;
        my @tail = $right > 0 ?? @names[*-$right .. *].List !! ();
        my @keep = (|@head, '...', |@tail).List;
        my @rows = @shown.map(-> $row {
            my %r;
            %r{$_} = $row{$_} for @head;
            %r{'...'} = '...';
            %r{$_} = $row{$_} for @tail;
            %r;
        }).List;
        my %types = $t.types;
        %types{'...'} = 'str';
        ::("Rakuish::Data::Table").new(:columns(@keep), :rows(@rows), :types(%types));
    };
    # 宽度随保留列数单调递增，二分找「放得下的最多保留列数」。
    my Int $best = 0;
    my Int $lo = 1;
    my Int $hi = $cols - 1;
    while $lo <= $hi {
        my Int $mid = ($lo + $hi) div 2;
        if self.fits-width(pick($mid).to-text(:box)) { $best = $mid; $lo = $mid + 1 }
        else { $hi = $mid - 1 }
    }
    # 单列本身就超宽（magnet 链接）时折叠救不了，退回按列截断。
    return self.table-text($t, :cap(self.fit-cap($cols))) if $best < 1;

    my Str $note = "… 中间省略 {$cols - $best} 列"
                 ~ "（用 select('列名', …) 或 SQL 只取需要的列）";
    pick($best).to-text(:box) ~ "\n" ~ $note ~ "\n({$rows} rows × {$cols} cols)";
}

method render-table-value($v --> Str) {
    if $v.^name eq 'Rakuish::Data::Table' {
        my Str $full = self.table-text($v);
        return $full if self.fits-width($full);
        my Int $cols = $v.columns.elems;
        my Int $cap = self.col-cap($cols);
        # 每列只剩几列宽时，截断让 ID / 姓名彼此不可分辨；改为少显示几列、
        # 每列保持完整（V-388 的「不超宽」仍然成立）。
        return self.render-wide-table($v) if $cols > 1 && $cap < MIN-READABLE-CAP;
        return self.table-text($v, :fit-width($!session.width));
    }
    my Int $total = (try { $v.shape.head.Int }) // 0;
    my Bool $truncated = $total > FRAME-MAX-ROWS;
    unless $truncated {
        my $table = try {
            require Rakuish::Data::Duck;
            Rakuish::Data::Duck::table-from-frame($v);
        };
        return self.fmt($v) unless $table.defined;
        my Str $full = $table.to-text(:box, :shape);
        return $full if self.fits-width($full);
        my Int $cap = self.col-cap($table.columns.elems);
        return self.render-wide-table($table)
            if $table.columns.elems > 1 && $cap < MIN-READABLE-CAP;
        return $table.to-text(:box, :shape, :fit-width($!session.width));
    }
    # 1.2.4 / V-387：pandas 式「头 + … + 尾」。只显示开头看不出数据长什么
    # 样、结尾对不对；头尾各取 25 行，中间插一行省略，底部用 shape 报总数。
    my $head = try {
        require Rakuish::Data::Duck;
        Rakuish::Data::Duck::table-from-frame($v.head(FRAME-HEAD-ROWS));
    };
    my $tail = try {
        Rakuish::Data::Duck::table-from-frame($v.tail(FRAME-TAIL-ROWS));
    };
    if $head.defined && $tail.defined {
        require Rakuish::Data::Table;
        my @cols = $head.columns;
        my %ell = @cols.map({ $_.Str => '…' });
        my $merged = ::("Rakuish::Data::Table").new(
            :columns(@cols),
            :rows((|$head.rows, %ell, |$tail.rows)),
            :types($head.types),
        );
        # 合并后的视图只有 51 行（25 + 省略 + 25），shape 必须报**原 Frame**
        # 的总行数，否则 footer 会说谎。
        my Str $footer = "\n({$total} rows × {@cols.elems} cols)";
        my Str $full = $merged.to-text(:box) ~ $footer;
        return $full if self.fits-width($full);
        my Int $cap = self.col-cap(@cols.elems);
        return self.render-wide-table($merged, :total($total), :!trim)
            if @cols.elems > 1 && $cap < MIN-READABLE-CAP;
        return $merged.to-text(:box, :fit-width($!session.width)) ~ $footer;
    }
    # Frame 若没有 tail / head，退回 1.2.3 的「只显示前 50 行」。
    my $table = try {
        require Rakuish::Data::Duck;
        Rakuish::Data::Duck::table-from-frame($v.head(FRAME-MAX-ROWS));
    };
    return self.fmt($v) unless $table.defined;
    my Str $suffix = "\n... 共 {$total} 行，只显示前 {FRAME-MAX-ROWS} 行"
                   ~ "\n({$total} rows × {$table.columns.elems} cols)";
    my Str $body = $table.to-text(:box);
    return $body ~ $suffix if self.fits-width($body ~ $suffix);
    my Int $cap = self.col-cap($table.columns.elems);
    if $table.columns.elems > 1 && $cap < MIN-READABLE-CAP {
        return self.render-wide-table($table, :total($total))
            ~ "\n... 共 {$total} 行，只显示前 {FRAME-MAX-ROWS} 行";
    }
    $table.to-text(:box, :fit-width($!session.width)) ~ $suffix;
}

method fmt($v --> Str) {
    my $x = $v<>;
    # 二进制必须单独处理：Buf 的 `.raku` 是**完整元素列表**（4000 字节 ≈ 14k
    # 字符），一格 `slurp(:bin)` 就能把屏幕刷掉，还会被写进 cells 记录。
    return self.render-bytes($x) if $x ~~ Blob;

    # IO::Path 列表有专门的渲染（basename 或相对 cwd）。
    return self.render-path-list($x) if $x ~~ Positional && $x.elems && $x.all ~~ IO::Path;

    my Str $s;
    if $x ~~ Junction {
        $s = $x.raku;         # junction 没有 .gist
    } elsif $x.WHAT.^name eq 'Type' || (!$x.defined && $x.gist.chars) {
        # 类型对象（Int.WHAT 之类，defined=False 但 gist 有值）
        $s = $x.gist;
    } else {
        # Positional/Hash/Scalar 统一 .gist — Raku 自动截断长容器
        $s = try { $x.gist } // try { $x.Str } // '';
    }

    # 硬预算兜底
    if $s.chars > MAX-RENDER-CHARS {
        $s = $s.substr(0, MAX-RENDER-CHARS) ~ "\n…（截断 {$s.chars - MAX-RENDER-CHARS} 字符）";
    }
    return $s;
}

method render-bytes(Blob $b --> Str) {
    my Str $type = $b.WHAT.^name;
    # `'x'.encode` 的 WHAT 是 `utf8` / `utf16` 这种裸别名，直接印出来像在报
    # 编码名而不是容器；补成 `Buf[utf8]` 才和 `Buf[uint8]` 一个读法。
    $type = "Buf[$type]" unless $type ~~ /^ ['Buf' | 'Blob'] /;
    my Int $n = $b.elems;
    return "$type 空" if $n == 0;
    my @head = $b.list.head(BUF-PREVIEW).map(* +& 0xFF);
    my Str $hex = @head.map({ sprintf('%02X', $_) }).join(' ');
    my Str $more = $n > BUF-PREVIEW ?? ' …' !! '';
    my Str $tag = '';
    my Str $magic = (try { $b.subbuf(0, 6).decode('ascii') }) // '';
    $tag = ' · Arrow IPC 文件（open-data 读，save-data 写）'
        if $n >= 6 && $magic eq 'ARROW1';
    "$type $n 字节$tag  0x<$hex$more>";
}

method render-path-list(@paths --> Str) {
    # 递归 ls 的条目来自不同目录时，只显示 basename 会丢上下文；
    # 这种情况改用相对 cwd 的路径。单目录列表仍保持 shell ls 的 basename。
    my @parents = @paths.map({ .parent.Str }).unique;
    my Str $cwd = $!session.sys.cwd.Str;
    my Bool $multi = @parents.elems > 1 || @parents.first({ $_ ne $cwd }).defined;

    # 0.74.0 / ADR-0011：每个条目同时保留「纯文本」与「路径」。
    # 列宽、列数、padding 一律按纯文本算 —— 着色只插入零宽转义，
    # 一旦把它算进宽度，多列就会错位。
    my @items = @paths.map(-> $p {
        my Str $plain = $multi
            ?? do {
            my Str $rel = $p.relative($!session.sys.cwd).Str.subst(:g, '\\', '/');
            $rel.starts-with('..') ?? $p.Str.subst(:g, '\\', '/') !! $rel;
        }
            !! $p.basename;
        %( plain => $plain, path => $p );
    }).sort({ .<plain>.lc });

    return '' unless @items.elems;

    my Bool $tty = $!session.tty;
    my Bool $color = $tty && self.color-on;

    my &shown = -> $it { paint($it<plain>, path-color($it<path>), $color) };

    return @items.map(&shown).join("\n") unless $tty && @items.elems > 1;

    # 0.88.0：尺寸来自入口查到的真实终端（V-227）。以前读 `%*ENV<COLUMNS>`，
    # 而它不是终端属性：bash 只在交互 shell 里赋值、默认不导出，`resize`
    # 之后还会变陈旧 —— 40 列终端里按 80 列排，输出直接乱序换行。
    my Int $width = $!session.width > 0 ?? $!session.width !! 80;
    my Int $max = @items.map({ .<plain>.chars }).max;
    my Int $cols = (($width + 2) div ($max + 2)) max 1;
    return @items.map(&shown).join("\n") if $cols <= 1;

    my Int $rows = (@items.elems + $cols - 1) div $cols;
    my @lines;
    for ^$rows -> $r {
        my @cells;
        for ^$cols -> $c {
            my $i = $r * $cols + $c;
            last if $i >= @items.elems;
            my Str $plain = @items[$i]<plain>;
            @cells.push(shown(@items[$i]) ~ (' ' x ($max - $plain.chars)));
        }
        # 尾部填充是纯空格，替换不会碰到中间的转义序列。
        @lines.push(@cells.join('  ').subst(/\s+$/, ''));
    }
    @lines.join("\n");
}
