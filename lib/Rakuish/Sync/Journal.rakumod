unit class Rakuish::Sync::Journal;

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Clock;
use Rakuish::Sync::Store;

# 统一写入口（docs/DESIGN-SYNC.md §3.7 / §4.1 / §4.4）。
#
# 所有业务写入必须经过这里：业务行与 _oplog 在同一事务内提交，
# 日志按字段记录 before/after，删除只做墓碑。
#
# 本类不负责同步协议本身（租约 / pull / push / 冲突裁决）。

has Rakuish::Sync::Store $.store is required;
has Rakuish::Sync::Clock $.clock;
has Str $.origin = '';

submethod TWEAK() {
    $!clock //= Rakuish::Sync::Clock.new;
    my Str $store-origin = $!store.origin;
    X::Rakuish::Sync.new(
        :kind<journal>,
        :detail('Journal 需要 store 先绑定 origin'
            ~ '（Store.new(:origin<...>) 或 set-origin）')
    ).throw unless $store-origin.chars;
    X::Rakuish::Sync.new(
        :kind<journal>,
        :detail("Journal 的 origin=$!origin 与 store 的 origin=$store-origin 不一致")
    ).throw if $!origin.chars && $!origin ne $store-origin;
    $!origin = $store-origin;

    # 进程重启后同一毫秒内不得生成比历史更小的 HLC。
    my Str $last = $!store.last-hlc;
    $!clock.observe($last) if $last.chars;
}

sub ser($v --> Str) {
    $v.defined ?? to-json($v) !! 'null';
}

sub same-value($a, $b --> Bool) {
    return True  if !$a.defined && !$b.defined;
    return False if $a.defined != $b.defined;
    $a eqv $b;
}

method !check-tbl(Str $tbl) {
    X::Rakuish::Sync.new(
        :kind<journal>,
        :detail("非法业务表名: {$tbl.raku}（只允许字母开头的标识符）")
    ).throw unless $tbl ~~ /^ <[A..Z a..z]> <[A..Z a..z 0..9 _]>* $/;
}

method !check-pk(Str $pk) {
    X::Rakuish::Sync.new(
        :kind<journal>, :detail('业务主键不能为空')
    ).throw unless $pk.chars;
}

method !check-fields(%fields) {
    X::Rakuish::Sync.new(
        :kind<journal>, :detail('写入字段不能为空')
    ).throw unless %fields.elems;
    for %fields.keys -> $col {
        X::Rakuish::Sync.new(
            :kind<journal>,
            :detail("非法业务字段名: {$col.raku}（不允许 _ 前缀，主键用 pk 参数）")
        ).throw unless $col ~~ /^ <[A..Z a..z]> <[A..Z a..z 0..9 _]>* $/;
        X::Rakuish::Sync.new(
            :kind<journal>,
            :detail("业务字段不能叫 id：主键由独立参数传入")
        ).throw if $col eq 'id';
    }
}

# 先吸收已知最大 HLC（含远端 apply 写入的寄存器），再生成新 HLC，
# 保证本地写永远大于任何已落库的 HLC（本地的或合并来的）。
method !fresh-hlc(--> Str) {
    my Str $seen = $!store.last-hlc;
    $!clock.observe($seen) if $seen.chars;
    $!clock.now;
}

# 字段级 LWW 寄存器（docs/DESIGN-SYNC.md §13.4）。
method !put-field-hlc(Str $tbl, Str $pk, Str $field, Str $hlc, Int $seq) {
    $!store.execute(
        'insert into _field_hlc (tbl, pk, field, hlc, origin, seq)'
        ~ ' values (?, ?, ?, ?, ?, ?)'
        ~ ' on conflict(tbl, pk, field) do update set'
        ~ ' hlc = excluded.hlc, origin = excluded.origin, seq = excluded.seq',
        $tbl, $pk, $field, $hlc, $!origin, $seq
    );
}

method !put-row-del(Str $tbl, Str $pk, Str $hlc, Int $seq) {
    $!store.execute(
        'insert into _row_del (tbl, pk, hlc, origin, seq)'
        ~ ' values (?, ?, ?, ?, ?)'
        ~ ' on conflict(tbl, pk) do update set'
        ~ ' hlc = excluded.hlc, origin = excluded.origin, seq = excluded.seq',
        $tbl, $pk, $hlc, $!origin, $seq
    );
}

# 插入一行。%fields 只含业务字段（不含 id 与 _ 前缀同步列）。
# 每个字段一条 kind=insert 的 oplog，prev 为 NULL。
method insert(Str $tbl, Str $pk, %fields --> Hash) {
    self!check-tbl($tbl);
    self!check-pk($pk);
    self!check-fields(%fields);

    $!store.transaction({
        my %exists = $!store.row("select 1 as n from $tbl where id = ?", $pk);
        X::Rakuish::Sync.new(
            :kind<journal>,
            :detail("主键已存在: $tbl/$pk（删除请用 delete，得到墓碑）")
        ).throw if %exists.elems;

        my Str $hlc = self!fresh-hlc;
        my Str $txn = $!store.uuid7;
        my @cols = %fields.keys.sort;
        my @ops;
        my Int $last-seq = 0;
        for @cols -> $col {
            my Int $seq = $!store.next-seq;
            $last-seq = $seq;
            @ops.push: %(
                op_id => $!store.uuid7,
                seq   => $seq,
                field => $col,
                val   => ser(%fields{$col}),
            );
        }

        my Str $collist = ('id', |@cols, '_hlc', '_origin', '_seq', '_deleted').join(', ');
        my Str $marks = ('?' xx (@cols.elems + 5)).join(', ');
        my @values = $pk, |@cols.map({ %fields{$_} }), $hlc, $!origin, $last-seq, 0;
        $!store.execute("insert into $tbl ($collist) values ($marks)", |@values);

        for @ops -> %op {
            $!store.execute(
                'insert into _oplog (op_id, origin, seq, txn, hlc, tbl, pk, kind, field, val)'
                ~ ' values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                %op<op_id>, $!origin, %op<seq>, $txn, $hlc, $tbl, $pk,
                'insert', %op<field>, %op<val>
            );
        }
        for @ops -> %op {
            self!put-field-hlc($tbl, $pk, %op<field>, $hlc, %op<seq>.Int);
        }

        {
            txn     => $txn,
            hlc     => $hlc,
            kind    => 'insert',
            seqs    => @ops.map(*<seq>).List,
            seq     => $last-seq,
            changed => @cols.List,
        };
    });
}

# 更新一行。只记录真正变化的字段；未变化时不开 seq、不写日志。
# 墓碑行不允许更新（删除是终态）。
method update(Str $tbl, Str $pk, %changes --> Hash) {
    self!check-tbl($tbl);
    self!check-pk($pk);
    self!check-fields(%changes);

    $!store.transaction({
        my %row = $!store.row("select * from $tbl where id = ?", $pk);
        X::Rakuish::Sync.new(
            :kind<journal>, :detail("行不存在: $tbl/$pk")
        ).throw unless %row.elems;
        X::Rakuish::Sync.new(
            :kind<journal>, :detail("墓碑行不可更新: $tbl/$pk")
        ).throw if (%row<_deleted> // 0).Int == 1;

        my @cols = %changes.keys.sort.grep(
            -> $col { !same-value(%row{$col}, %changes{$col}) }
        ).List;

        if !@cols.elems {
            {
                txn => '', hlc => '', kind => 'update',
                seqs => (), seq => 0, changed => (),
            }
        }
        else {
            my Str $hlc = self!fresh-hlc;
            my Str $txn = $!store.uuid7;
            my @ops;
            my Int $last-seq = 0;
            for @cols -> $col {
                my Int $seq = $!store.next-seq;
                $last-seq = $seq;
                @ops.push: %(
                    op_id => $!store.uuid7,
                    seq   => $seq,
                    field => $col,
                    val   => ser(%changes{$col}),
                    prev  => ser(%row{$col}),
                );
            }

            my Str $sets = @cols.map({ "$_ = ?" }).join(', ');
            my @values = @cols.map({ %changes{$_} }).List;
            @values.push: $hlc, $!origin, $last-seq, $pk;
            my Int $changed-rows = $!store.execute(
                "update $tbl set $sets, _hlc = ?, _origin = ?, _seq = ?"
                ~ ' where id = ? and _deleted = 0',
                |@values
            );
            X::Rakuish::Sync.new(
                :kind<journal>,
                :detail("更新未命中: $tbl/$pk（行已删除或主键消失）")
            ).throw if $changed-rows != 1;

            for @ops -> %op {
                $!store.execute(
                    'insert into _oplog (op_id, origin, seq, txn, hlc, tbl, pk, kind, field, val, prev)'
                    ~ ' values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                    %op<op_id>, $!origin, %op<seq>, $txn, $hlc, $tbl, $pk,
                    'update', %op<field>, %op<val>, %op<prev>
                );
            }
            for @ops -> %op {
                self!put-field-hlc($tbl, $pk, %op<field>, $hlc, %op<seq>.Int);
            }

            {
                txn     => $txn,
                hlc     => $hlc,
                kind    => 'update',
                seqs    => @ops.map(*<seq>).List,
                seq     => $last-seq,
                changed => @cols.List,
            };
        }
    });
}

# 删除一行：只置墓碑 _deleted = 1，绝不物理 DELETE（§4.3）。
# 整行操作记一条 kind=delete 的 op（field 为 NULL，prev 为整行快照）。
method delete(Str $tbl, Str $pk --> Hash) {
    self!check-tbl($tbl);
    self!check-pk($pk);

    $!store.transaction({
        my %row = $!store.row("select * from $tbl where id = ?", $pk);
        X::Rakuish::Sync.new(
            :kind<journal>, :detail("行不存在: $tbl/$pk")
        ).throw unless %row.elems;

        if (%row<_deleted> // 0).Int == 1 {
            {
                txn => '', hlc => '', kind => 'delete',
                seqs => (), seq => 0, changed => (),
            }
        }
        else {
            my Str $hlc = self!fresh-hlc;
            my Str $txn = $!store.uuid7;
            my Int $seq = $!store.next-seq;
            my %prev = %row.pairs.grep({ !.key.starts-with('_') });

            my Int $changed-rows = $!store.execute(
                "update $tbl set _deleted = 1, _hlc = ?, _origin = ?, _seq = ?"
                ~ ' where id = ? and _deleted = 0',
                $hlc, $!origin, $seq, $pk
            );
            X::Rakuish::Sync.new(
                :kind<journal>,
                :detail("删除未命中: $tbl/$pk（行已删除或主键消失）")
            ).throw if $changed-rows != 1;

            $!store.execute(
                'insert into _oplog (op_id, origin, seq, txn, hlc, tbl, pk, kind, field, val, prev)'
                ~ ' values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                $!store.uuid7, $!origin, $seq, $txn, $hlc, $tbl, $pk,
                'delete', Any, Any, to-json(%prev)
            );
            self!put-row-del($tbl, $pk, $hlc, $seq);

            {
                txn => $txn, hlc => $hlc, kind => 'delete',
                seqs => ($seq,).List, seq => $seq, changed => (),
            };
        }
    });
}

method pending(Int :$limit = 0 --> List) {
    my Str $sql = 'select * from _oplog'
        ~ ' where origin = ? and applied = 0 order by seq';
    $limit > 0
        ?? $!store.rows($sql ~ ' limit ?', $!origin, $limit)
        !! $!store.rows($sql, $!origin);
}

method txn-ops(Str $txn --> List) {
    $!store.rows('select * from _oplog where txn = ? order by seq', $txn);
}

# 服务端确认到 $upto：标记 oplog 已应用，并单调推进 last_pushed_seq。
method mark-applied(Int $upto --> Int) {
    X::Rakuish::Sync.new(
        :kind<seq>, :detail("mark-applied 的 seq 不能为负: $upto")
    ).throw if $upto < 0;

    $!store.transaction({
        my Int $local = $!store.last-local-seq;
        X::Rakuish::Sync.new(
            :kind<seq>,
            :detail("mark-applied($upto) 超过本地最大 seq $local")
        ).throw if $upto > $local;

        my Int $changes = $!store.execute(
            'update _oplog set applied = 1'
            ~ ' where origin = ? and seq <= ? and applied = 0',
            $!origin, $upto
        );
        $!store.execute(
            'update _sync_state set'
            ~ ' last_pushed_seq = case when last_pushed_seq < ? then ? else last_pushed_seq end,'
            ~ ' updated_at = ? where id = 1',
            $upto, $upto, time
        );
        $changes;
    });
}

method seq-holes(--> List) {
    my @seqs = $!store.rows(
        'select seq from _oplog where origin = ? order by seq', $!origin
    ).map({ .<seq>.Int }).List;
    return () unless @seqs.elems;
    my %seen = @seqs.map({ $_ => True });
    (1..@seqs.tail).grep({ !%seen{$_} }).List;
}

# 一致性自检（§8 的 C9/C11/C12 中可在本地断言的部分）。
# @tables 传入业务表名时，额外检查「行级最后写入者」能否在 oplog 中找到
# 对应证据（C9 的本地可检形态；pull/merge 的 apply 幂等 C1 不在此范围）。
method integrity(*@tables --> Hash) {
    my Int $missing-field = $!store.row(
        "select count(*) as n from _oplog"
        ~ " where origin = ? and kind = 'update' and (field is null or field = '')",
        $!origin
    )<n>.Int;
    my Int $missing-prev = $!store.row(
        "select count(*) as n from _oplog"
        ~ " where origin = ? and kind = 'update' and prev is null",
        $!origin
    )<n>.Int;
    my Int $max-seq = ($!store.row(
        'select max(seq) as m from _oplog where origin = ?', $!origin
    )<m> // 0).Int;
    my Int $local = $!store.last-local-seq;
    my Int $pushed = $!store.last-pushed-seq;
    my @holes = self.seq-holes;

    my @orphans;
    for @tables -> $tbl {
        self!check-tbl($tbl);
        my @rows = $!store.rows(
            "select r.id as pk, r._origin as origin, r._seq as seq from $tbl r"
            ~ ' where not exists (select 1 from _oplog o'
            ~ ' where o.tbl = ? and o.pk = r.id and o.origin = r._origin and o.seq = r._seq)'
            ~ ' and not exists (select 1 from _applied a'
            ~ ' where a.origin = r._origin and a.seq = r._seq)',
            $tbl
        );
        @orphans.append(@rows);
    }

    {
        seq-holes            => @holes.List,
        update-field-missing => $missing-field,
        update-prev-missing  => $missing-prev,
        max-seq              => $max-seq,
        last-local-seq       => $local,
        last-pushed-seq      => $pushed,
        max-seq-ok           => $max-seq == $local,
        last-pushed-ok       => $pushed <= $local,
        orphan-rows          => @orphans.List,
    };
}
