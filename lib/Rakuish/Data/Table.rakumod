unit class Rakuish::Data::Table;

# Rakuish::Data::Table —— 结构化表格值（Nushell/Elvish 风格的“数据优先”）。
#
#   my $t = Table.from-rows([{name => 'a', size => 1}, ...]);
#   $t.where({ .<size> > 0 }).select('name').sort-by('name').to-text
#
# 这不是 shell 文本表格：rows 是真 Hash，get/where/select 可继续组合。

use JSON::Fast;

has @.columns;
has @.rows;

submethod TWEAK() {
    if @!columns.elems == 0 && @!rows.elems {
        @!columns = @!rows[0].keys.sort;
    }
}

method from-rows(@rows, :@columns --> Rakuish::Data::Table) {
    my @cols = @columns // (@rows.elems ?? @rows[0].keys.sort !! ());
    Rakuish::Data::Table.new(:columns(@cols), :rows(@rows));
}

method elems(--> Int) { @!rows.elems }

method where(&pred --> Rakuish::Data::Table) {
    my @rows = @!rows.grep(&pred);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows));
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
    Rakuish::Data::Table.new(:columns(@keep), :rows(@rows));
}

method sort-by(Str $col, Bool :$reverse = False --> Rakuish::Data::Table) {
    my @rows = @!rows.sort(-> $a, $b {
        my $av = $a{$col};
        my $bv = $b{$col};
        my $c = ($av.defined ?? $av !! '') cmp ($bv.defined ?? $bv !! '');
        $reverse ?? (($bv.defined ?? $bv !! '') cmp ($av.defined ?? $av !! '')) !! $c;
    });
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows));
}

method first(Int $n = 1 --> Rakuish::Data::Table) {
    my @rows = @!rows.head($n);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows));
}

method last(Int $n = 1 --> Rakuish::Data::Table) {
    my @rows = @!rows.tail($n);
    Rakuish::Data::Table.new(:columns(@!columns), :rows(@rows));
}

method !cell($v --> Str) {
    return '' unless $v.defined;
    given $v {
        when IO::Path { $v.Str }
        when Hash | Positional { JSON::Fast::to-json($v, :!pretty) }
        default { $v.Str }
    }
}

method to-text(--> Str) {
    my @headers = @!columns.map(*.Str);
    return '' unless @headers.elems;
    my @matrix = @!rows.map(-> $row {
        @headers.map({ self!cell($row{$_}) });
    });
    my @widths = @headers.kv.map(-> $i, $h {
        my Int $w = $h.chars;
        for @matrix -> $r { $w = $r[$i].chars if $r[$i].chars > $w }
        $w;
    });
    my Str $line = @widths.map(-> $w { '-' x $w }).join('  ');
    my Str $head = @headers.kv.map(-> $i, $h { $h ~ (' ' x (@widths[$i] - $h.chars)) }).join('  ');
    my @lines = $head, $line;
    for @matrix -> $r {
        @lines.push($r.kv.map(-> $i, $v { $v ~ (' ' x (@widths[$i] - $v.chars)) }).join('  '));
    }
    @lines.join("\n");
}

method to-json(Bool :$pretty = False --> Str) {
    JSON::Fast::to-json(@!rows, :$pretty);
}

method to-markdown(--> Str) {
    my @headers = @!columns.map(*.Str);
    return '' unless @headers.elems;
    my @lines;
    @lines.push('| ' ~ @headers.join(' | ') ~ ' |');
    @lines.push('| ' ~ @headers.map({ '---' }).join(' | ') ~ ' |');
    for @!rows -> $row {
        @lines.push('| ' ~ @headers.map({ self!cell($row{$_}) }).join(' | ') ~ ' |');
    }
    @lines.join("\n");
}

method gist(--> Str) { self.to-text }
