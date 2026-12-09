unit class Rakuish::Sync::Snapshot;

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Store;
use Rakuish::Sync::Merge;

# 本地全量快照的生成与恢复（docs/DESIGN-SYNC.md §13.7）。
#
# 快照 = 当前业务状态 + 每个字段的 LWW 寄存器 + 每行删除寄存器 + 各 origin
# 已消化到的 seq（游标）。它把「历史 op 序列」折叠成「当前状态」，因此中继
# 可以在快照上传后截断 seq <= snapshot_seq 的段文件，新设备用「快照 + 增量」
# 接入，而不再需要从头重放全部历史。
#
# 快照按 origin 上传；恢复假定目标是新设备（本地位点与原 origin 不同），
# 不尝试在同一个 origin 上重建历史 oplog。

has Rakuish::Sync::Store $.store is required;
has Rakuish::Sync::Merge $.merge;

submethod TWEAK() {
    $!merge //= Rakuish::Sync::Merge.new(:$!store);
}

method !check-tbl(Str $tbl) {
    X::Rakuish::Sync.new(
        :kind<snapshot>, :detail("非法业务表名: {$tbl.raku()}")
    ).throw unless $tbl ~~ /^ <[A..Z a..z]> <[A..Z a..z 0..9 _]>* $/;
}

# 默认快照范围：所有不带 _ 前缀的用户表。
method tables(--> List) {
    my @names = $!store.rows(q{
        select name from sqlite_master
         where type = 'table'
           and name not like 'sqlite\_%' escape '\'
           and name not like '\_%' escape '\'
         order by name
    }).map({ .<name>.Str }).List;
    @names;
}

# 采集快照。@tables 省略时自动发现；:$seq 省略时取 last_pushed_seq
# （即中继已确认的最后一个本地 op）。
method capture(*@tables, Int :$seq, Str :$origin --> Hash) {
    my Str $org = ($origin // '').chars ?? $origin !! $!store.origin;
    X::Rakuish::Sync.new(
        :kind<snapshot>,
        :detail('capture 需要 store 先绑定 origin（或显式传 :origin）')
    ).throw unless $org.chars;

    my Int $snap-seq = $seq.defined ?? $seq !! $!store.last-pushed-seq;
    X::Rakuish::Sync.new(
        :kind<snapshot>, :detail("snapshot_seq 不能为负：{$snap-seq}")
    ).throw if $snap-seq < 0;

    my @scopes = @tables.elems ?? @tables.List !! self.tables;

    my %cursors;
    for $!store.rows(
        'select origin, max(seq) as m from _applied group by origin'
    ) -> %r {
        my Str $o = %r<origin>.Str;
        next unless $o.chars;
        %cursors{$o} = (%r<m> // 0).Int;
    }
    my Int $own = $!store.last-local-seq;
    %cursors{$org} = $own if $own > (%cursors{$org} // 0);

    my @rows;
    for @scopes -> $tbl {
        my Str $name = $tbl.Str;
        self!check-tbl($name);
        for $!store.rows("select * from $name order by id") -> %row {
            my Str $pk = (%row<id> // '').Str;
            next unless $pk.chars;

            my @fields;
            for $!store.rows(
                'select field, hlc, origin, seq from _field_hlc'
                ~ ' where tbl = ? and pk = ? order by field',
                $name, $pk
            ) -> %reg {
                my Str $field = %reg<field>.Str;
                next unless %row{$field}:exists;
                @fields.push: %(
                    field  => $field,
                    hlc    => %reg<hlc>.Str,
                    origin => %reg<origin>.Str,
                    seq    => %reg<seq>.Int,
                    val    => to-json(%row{$field}),
                );
            }
            next unless @fields.elems;

            my %entry = %(
                tbl => $name, pk => $pk, fields => @fields.List,
            );
            my %del = $!store.row(
                'select hlc, origin, seq from _row_del'
                ~ ' where tbl = ? and pk = ?', $name, $pk
            );
            if %del.elems {
                %entry<del> = %(
                    hlc    => %del<hlc>.Str,
                    origin => %del<origin>.Str,
                    seq    => %del<seq>.Int,
                );
            }
            @rows.push: %entry;
        }
    }

    %(
        origin       => $org,
        snapshot_seq => $snap-seq,
        created_at   => DateTime.now.utc.Str,
        cursors      => %cursors,
        rows         => @rows.List,
    );
}

# 把快照恢复进本地库：把寄存器折成一批 pseudo-op 交给 Merge，
# 再抬高 _peer_cursor。整个过程一个事务，失败全回滚。
method restore(%snapshot --> Hash) {
    my $rows = %snapshot<rows> // ();
    X::Rakuish::Sync.new(
        :kind<snapshot>, :detail('快照缺少 rows 数组')
    ).throw unless $rows ~~ Positional;

    my %cursors = %snapshot<cursors> // %();
    X::Rakuish::Sync.new(
        :kind<snapshot>, :detail('快照的 cursors 必须是对象')
    ).throw unless %cursors ~~ Hash;

    my @ops;
    for @$rows -> $row {
        X::Rakuish::Sync.new(
            :kind<snapshot>, :detail('快照 rows 的每一项都必须是对象')
        ).throw unless $row ~~ Hash;
        my Str $tbl = ($row<tbl> // '').Str;
        my Str $pk = ($row<pk> // '').Str;
        self!check-tbl($tbl);
        X::Rakuish::Sync.new(
            :kind<snapshot>, :detail('快照行缺少 pk')
        ).throw unless $pk.chars;

        my $fields = $row<fields> // ();
        X::Rakuish::Sync.new(
            :kind<snapshot>, :detail("快照行 {$tbl}/{$pk} 缺少 fields 数组")
        ).throw unless $fields ~~ Positional;
        for @$fields -> $field {
            X::Rakuish::Sync.new(
                :kind<snapshot>, :detail('快照字段项必须是对象')
            ).throw unless $field ~~ Hash;
            my $val = $field<val>;
            X::Rakuish::Sync.new(
                :kind<snapshot>,
                :detail("快照字段 {$tbl}/{$pk}/{$field<field>} 的 val 必须是 JSON 文本")
            ).throw unless $val.defined && $val ~~ Str;
            @ops.push: %(
                tbl    => $tbl,
                pk     => $pk,
                kind   => 'update',
                field  => ($field<field> // '').Str,
                val    => $val.Str,
                hlc    => ($field<hlc> // '').Str,
                origin => ($field<origin> // '').Str,
                seq    => ($field<seq> // 0).Int,
            );
        }
        if ($row<del> // Any).defined && $row<del> ~~ Hash && $row<del>.elems {
            @ops.push: %(
                tbl    => $tbl,
                pk     => $pk,
                kind   => 'delete',
                hlc    => ($row<del><hlc> // '').Str,
                origin => ($row<del><origin> // '').Str,
                seq    => ($row<del><seq> // 0).Int,
            );
        }
    }

    my %count = $!merge.apply(@ops);

    $!store.transaction({
        for %cursors.kv -> $origin, $seq {
            my Str $o = $origin.Str;
            next unless $o.chars;
            my Int $s = ($seq // 0).Int;
            next if $s <= 0;
            $!store.execute(
                'insert into _peer_cursor (origin, last_seq) values (?, ?)'
                ~ ' on conflict(origin) do update set'
                ~ ' last_seq = case when last_seq < excluded.last_seq'
                ~ ' then excluded.last_seq else last_seq end',
                $o, $s
            );
        }
    });

    %(
        rows    => @$rows.elems,
        ops     => @ops.elems,
        cursors => %cursors.elems,
        applied => (%count<applied> // 0).Int,
        lost    => (%count<lost> // 0).Int,
        skipped => (%count<skipped> // 0).Int,
    );
}
