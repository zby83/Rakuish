unit module Rakuish::Data;

# Rakuish::Data —— 结构化数据读写（JSON / CSV / Table）的最小公共层。
#
# 命令层（REPL / DSL）会把这里的能力暴露成 open/save；底层仍然只经 Sys
# 读写文件，不绕过 Sandbox。

use JSON::Fast;
use Rakuish::Sys;
use Rakuish::Data::Table;

our sub from-json-data(Str $text) is export {
    from-json($text);
}

our sub to-json-data($value, Bool :$pretty = False --> Str) is export {
    given $value {
        when Rakuish::Data::Table { $value.to-json(:$pretty) }
        default { to-json($value, :$pretty) }
    }
}

# 行数组 → Table；非“对象数组”原样返回。
our sub tableify($value) {
    if $value ~~ Positional && $value.elems
       && $value.all ~~ Associative {
        return Rakuish::Data::Table.from-rows($value);
    }
    $value;
}

our sub from-csv-data(Str $text --> Rakuish::Data::Table) is export {
    my @ch = $text.subst(/^ "\x[FEFF]"/, '').comb;
    my Int $n = @ch.elems;
    my Int $i = 0;
    my @records;
    my @row;
    my Str $cur = '';
    my Bool $quoted = False;

    while $i < $n {
        my Str $c = @ch[$i];
        if $quoted {
            if $c eq '"' {
                if $i + 1 < $n && @ch[$i + 1] eq '"' {
                    $cur ~= '"';
                    $i += 2;
                    next;
                }
                $quoted = False;
                $i++;
                next;
            }
            $cur ~= $c;
            $i++;
            next;
        }
        if $c eq '"' {
            $quoted = True;
            $i++;
            next;
        }
        if $c eq ',' {
            @row.push($cur);
            $cur = '';
            $i++;
            next;
        }
        if $c eq "\r" {
            $i++;
            next;
        }
        if $c eq "\n" {
            @row.push($cur);
            @records.push(@row.List);
            @row = ();
            $cur = '';
            $i++;
            next;
        }
        $cur ~= $c;
        $i++;
    }
    @row.push($cur) if $cur.chars || @row.elems;
    @records.push(@row.List) if @row.elems;

    return Rakuish::Data::Table.new(:columns(), :rows()) unless @records.elems;
    my @headers = @records.shift.map(*.Str);
    my @rows;
    for @records -> $rec {
        my %r;
        for @headers.kv -> $idx, $h {
            %r{$h} = $rec[$idx] // '';
        }
        @rows.push(%r);
    }
    Rakuish::Data::Table.new(:columns(@headers), :rows(@rows));
}

our sub to-csv-data(Rakuish::Data::Table $table --> Str) is export {
    my sub cell($v --> Str) {
        my Str $s = $v.defined ?? $v.Str !! '';
        my Bool $need-quote = $s.contains(',') || $s.contains('"')
            || $s.contains("\n") || $s.contains("\r");
        $need-quote ?? '"' ~ $s.subst('"', '""', :g) ~ '"' !! $s;
    }
    my @headers = $table.columns.map(*.Str);
    return '' unless @headers.elems;
    my @lines;
    @lines.push(@headers.map({ cell($_) }).join(','));
    for $table.rows -> $row {
        @lines.push(@headers.map({ cell($row{$_}) }).join(','));
    }
    @lines.join("\n") ~ "\n";
}

our sub open-data(Rakuish::Sys $sys, Str $path, Bool :$raw = False) is export {
    my Str $text = $sys.read($path);
    return $text if $raw;
    my Str $ext = $path.IO.extension.lc;
    return $text unless $ext.chars;
    given $ext {
        when 'json' { tableify(from-json($text)) }
        when 'csv'  { from-csv-data($text) }
        default     { $text }
    }
}

our sub save-data(Rakuish::Sys $sys, Str $path, $value, Bool :$pretty = True) is export {
    my Str $ext = $path.IO.extension.lc;
    my Str $text;
    given $ext {
        when 'json' { $text = to-json-data($value, :$pretty) }
        when 'csv'  {
            my $table = $value ~~ Rakuish::Data::Table
                ?? $value
                !! Rakuish::Data::Table.from-rows($value);
            $text = to-csv-data($table);
        }
        default { $text = $value.Str }
    }
    $sys.write($path, $text);
}
