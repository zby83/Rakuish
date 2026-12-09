unit class Rakuish::Sync::Merge;

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Clock;
use Rakuish::Sync::Store;

# 远端 op 的本地合并（docs/DESIGN-SYNC.md §13.5）。
#
# 语义：每个业务字段是一个 LWW 寄存器，删除也是一个 LWW 寄存器；一行是否
# 可见（_deleted）由「删除寄存器 vs 各字段寄存器」物化而来。因此 apply 与
# 到达顺序无关，且可重复执行（幂等）。
#
# 前提：参与同步的业务表除主键外，其余列应为可空或带默认值——远端 insert
# 是逐字段到达的，需要能先建出只含 id 的壳行，再由字段 op 填充。

has Rakuish::Sync::Store $.store is required;
has Rakuish::Sync::Clock $.clock;

submethod TWEAK() {
    $!clock //= Rakuish::Sync::Clock.new;
}

method !check-tbl(Str $tbl) {
    X::Rakuish::Sync.new(
        :kind<merge>,
        :detail("非法业务表名: {$tbl.raku()}（只允许字母开头的标识符）")
    ).throw unless $tbl ~~ /^ <[A..Z a..z]> <[A..Z a..z 0..9 _]>* $/;
}

method !check-field(Str $field) {
    X::Rakuish::Sync.new(
        :kind<merge>,
        :detail("非法字段名: {$field.raku()}（不允许 _ 前缀，主键用 pk 参数）")
    ).throw unless $field ~~ /^ <[A..Z a..z]> <[A..Z a..z 0..9 _]>* $/;
    X::Rakuish::Sync.new(
        :kind<merge>, :detail('业务字段不能叫 id')
    ).throw if $field eq 'id';
}

# 远端 insert 逐字段到达：先确保存在只含 id 的壳行。
method !ensure-row(Str $tbl, Str $pk) {
    my %r = $!store.row("select 1 as n from $tbl where id = ?", $pk);
    return if %r.elems;
    $!store.execute("insert into $tbl (id) values (?)", $pk);
}

sub decode-val($val) {
    return Any unless $val.defined;
    return $val unless $val ~~ Str;
    from-json($val);
}

# 字段寄存器：仅当 incoming 胜过现有寄存器时写入业务列。
# 返回 True 表示生效，False 表示比现有值旧而被丢弃。
method !put-field(
    Str $tbl, Str $pk, Str $field, $val, Str $hlc, Str $origin, Int $seq
    --> Bool
) {
    my %reg = $!store.row(
        'select hlc, origin from _field_hlc'
        ~ ' where tbl = ? and pk = ? and field = ?',
        $tbl, $pk, $field
    );
    return False if %reg.elems && $!clock.compare(
        $hlc, %reg<hlc>.Str, $origin, %reg<origin>.Str
    ) <= 0;

    $!store.execute("update $tbl set $field = ? where id = ?", $val, $pk);
    $!store.execute(
        'insert into _field_hlc (tbl, pk, field, hlc, origin, seq)'
        ~ ' values (?, ?, ?, ?, ?, ?)'
        ~ ' on conflict(tbl, pk, field) do update set'
        ~ ' hlc = excluded.hlc, origin = excluded.origin, seq = excluded.seq',
        $tbl, $pk, $field, $hlc, $origin, $seq
    );
    True;
}

# 删除寄存器：tombstone 也走 LWW，可被更晚的字段编辑覆盖（复活）。
method !put-del(
    Str $tbl, Str $pk, Str $hlc, Str $origin, Int $seq --> Bool
) {
    my %reg = $!store.row(
        'select hlc, origin from _row_del where tbl = ? and pk = ?', $tbl, $pk
    );
    return False if %reg.elems && $!clock.compare(
        $hlc, %reg<hlc>.Str, $origin, %reg<origin>.Str
    ) <= 0;

    $!store.execute(
        'insert into _row_del (tbl, pk, hlc, origin, seq)'
        ~ ' values (?, ?, ?, ?, ?)'
        ~ ' on conflict(tbl, pk) do update set'
        ~ ' hlc = excluded.hlc, origin = excluded.origin, seq = excluded.seq',
        $tbl, $pk, $hlc, $origin, $seq
    );
    True;
}

# 物化：删除寄存器只要不早于所有字段寄存器，行即视为已删除；
# 否则行可见（复活），且 _hlc/_origin/_seq 取最近一次生效的事件。
method !materialize(Str $tbl, Str $pk) {
    my @fields = $!store.rows(
        'select field, hlc, origin, seq from _field_hlc'
        ~ ' where tbl = ? and pk = ?',
        $tbl, $pk
    );
    my %del = $!store.row(
        'select hlc, origin, seq from _row_del where tbl = ? and pk = ?',
        $tbl, $pk
    );

    my %best;
    for @fields -> %r {
        if !%best.elems {
            %best = %r;
            next;
        }
        my Int $cmp = $!clock.compare(
            %r<hlc>.Str, %best<hlc>.Str, %r<origin>.Str, %best<origin>.Str
        );
        # 同一事务内多个字段共享同一 HLC：用 seq 做确定性 tie-break，
        # 与 Journal 把行级 _seq 记为最后一条 op 的口径保持一致，否则
        # 本地写入与远端合并会得到不同的 _seq，破坏收敛哈希。
        %best = %r if $cmp > 0
            || ($cmp == 0 && %r<seq>.Int > %best<seq>.Int);
    }

    my Bool $has-field = %best.elems > 0;
    my Bool $has-del = %del.elems > 0;
    return unless $has-field || $has-del;

    my Bool $deleted;
    my %winner;
    if $has-del && (!$has-field || $!clock.compare(
        %del<hlc>.Str, %best<hlc>.Str, %del<origin>.Str, %best<origin>.Str
    ) >= 0) {
        $deleted = True;
        %winner = %del;
    }
    else {
        $deleted = False;
        %winner = %best;
    }

    $!store.execute(
        "update $tbl set _deleted = ?, _hlc = ?, _origin = ?, _seq = ?"
        ~ ' where id = ?',
        ($deleted ?? 1 !! 0), %winner<hlc>.Str, %winner<origin>.Str,
        %winner<seq>.Int, $pk
    );
}

# 单条 op 的合并；必须在 store.transaction 内调用。
# 返回 'skipped'（已应用过）、'applied'（生效）、'lost'（比现有值旧）。
method !apply-once(%op --> Str) {
    my Str $tbl = (%op<tbl> // '').Str;
    my Str $pk = (%op<pk> // '').Str;
    my Str $origin = (%op<origin> // '').Str;
    my Str $hlc = (%op<hlc> // '').Str;
    my Int $seq = (%op<seq> // 0).Int;
    my Str $kind = (%op<kind> // '').Str;

    self!check-tbl($tbl);
    X::Rakuish::Sync.new(
        :kind<merge>, :detail('op 缺少 pk')
    ).throw unless $pk.chars;
    X::Rakuish::Sync.new(
        :kind<merge>, :detail('op 缺少 origin')
    ).throw unless $origin.chars;
    X::Rakuish::Sync.new(
        :kind<merge>, :detail("op 的 seq 必须为正: $seq")
    ).throw unless $seq > 0;
    X::Rakuish::Sync.new(
        :kind<merge>, :detail("非法 HLC: {$hlc.raku()}")
    ).throw unless $hlc ~~ /^ <[0..9]> ** 18 $/;

    my %seen = $!store.row(
        'select 1 as n from _applied where origin = ? and seq = ?',
        $origin, $seq
    );
    return 'skipped' if %seen.elems;

    self!ensure-row($tbl, $pk);
    my Bool $won;
    if $kind eq 'delete' {
        $won = self!put-del($tbl, $pk, $hlc, $origin, $seq);
    }
    elsif $kind eq 'insert' || $kind eq 'update' {
        my Str $field = (%op<field> // '').Str;
        X::Rakuish::Sync.new(
            :kind<merge>, :detail("{$kind} op 缺少 field")
        ).throw unless $field.chars;
        self!check-field($field);
        $won = self!put-field(
            $tbl, $pk, $field, decode-val(%op<val>), $hlc, $origin, $seq
        );
    }
    else {
        X::Rakuish::Sync.new(
            :kind<merge>, :detail("未知 op kind: {$kind.raku()}")
        ).throw;
    }

    self!materialize($tbl, $pk);
    $!store.execute(
        'insert or ignore into _applied (origin, seq) values (?, ?)',
        $origin, $seq
    );
    $won ?? 'applied' !! 'lost';
}

# 批量 apply：同一事务内逐条生效；任一条失败则整批回滚（含 _applied）。
method apply(@ops --> Hash) {
    $!store.transaction({
        my %count = applied => 0, lost => 0, skipped => 0;
        for @ops -> %op {
            my Str $status = self!apply-once(%op);
            %count{$status}++;
        }
        %count;
    });
}

# 便捷入口：单条合并，返回是否生效（skipped / lost 均为 False）。
method apply-op(%op --> Bool) {
    $!store.transaction({
        self!apply-once(%op) eq 'applied';
    });
}

# 稳定的业务表快照哈希，用于验证「不同到达顺序 → 相同终态」。
method snapshot-hash(Str $tbl --> Str) {
    self!check-tbl($tbl);
    my @rows = $!store.rows("select * from $tbl order by id");
    my @norm = @rows.map(-> %r {
        %r.keys.sort.map({ [$_.Str, %r{$_}] }).List;
    }).List;
    to-json(@norm);
}
