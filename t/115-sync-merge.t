use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Clock;
use Rakuish::Sync::Store;
use Rakuish::Sync::Journal;
use Rakuish::Sync::Merge;

# t/115 —— 无中心同步：字段级 LWW merge（docs/DESIGN-SYNC.md §13）
#
# 覆盖 §13.6 的不变量：
#   · 基本字段合并与行级元数据物化
#   · 字段级 LWW / 较旧 op 丢弃
#   · 幂等（重复 op 跳过）
#   · 同 HLC 时按 origin 字典序 tie-break
#   · 删除寄存器：墓碑、复活、较旧更新不复活
#   · 顺序无关（正序 / 逆序 apply 终态一致）
#   · 批量 apply 的原子性（失败整批回滚）
#   · 与本地 Journal 写互通，且 integrity 不产生孤儿行
#
# DB::SQLite 是运行时可选依赖：未安装时整组跳过（参照 t/13 / t/114）。

my $mod = try { require ::('DB::SQLite') };
my Bool $have = try { $mod.^name eq 'DB::SQLite' } // False;

if !$have {
    skip 'DB::SQLite 未安装，跳过 sync merge 测试', 1;
    done-testing;
}
else {
    # title / body 可空：远端 insert 逐字段到达，需要先建只含 id 的壳行。
    my $NOTE-DDL = q:to/DDL/;
    create table note (
      id text primary key,
      title text,
      body text,
      _hlc text not null default '',
      _origin text not null default '',
      _seq integer not null default 0,
      _deleted integer not null default 0 check (_deleted in (0,1))
    );
    DDL

    sub tmp-db(--> IO::Path) {
        $*TMPDIR.add("rakuish-merge-{$*PID}-{(^9_999_999).roll}-{DateTime.now.utc.posix}.db");
    }
    sub cleanup(IO::Path $p) {
        try { $p.unlink }
        try { $p.parent.add($p.basename ~ '-wal').unlink }
        try { $p.parent.add($p.basename ~ '-shm').unlink }
    }
    sub new-store(Str $origin, IO::Path $path) {
        my $s = Rakuish::Sync::Store.new(:path($path.Str), :$origin);
        $s.execute($NOTE-DDL);
        $s;
    }

    my $clk = Rakuish::Sync::Clock.new;
    sub hlc(Int $counter --> Str) { $clk.encode(1_700_000_000_000, $counter) }

    sub fop(
        Str $origin, Int $seq, Str $pk, Str $kind, Str $field, $val, Str $h
        --> Hash
    ) {
        %(
            origin => $origin, seq => $seq, hlc => $h,
            tbl => 'note', pk => $pk, kind => $kind, field => $field,
            val => ($val.defined ?? to-json($val) !! Any),
        );
    }
    sub dop(Str $origin, Int $seq, Str $pk, Str $h --> Hash) {
        %(
            origin => $origin, seq => $seq, hlc => $h,
            tbl => 'note', pk => $pk, kind => 'delete',
        );
    }

    my @paths;

    # --------------------------------------------------------- 基本 apply
    my $p1 = tmp-db; @paths.push($p1);
    my $s1 = new-store('devB', $p1);
    my $m1 = Rakuish::Sync::Merge.new(:store($s1));

    my %r = $m1.apply((
        fop('devA', 1, 'n1', 'insert', 'title', 'T1', hlc(1)),
        fop('devA', 2, 'n1', 'insert', 'body', 'B1', hlc(2)),
    ));
    is %r<applied>, 2, '批量 apply 两条字段 op';

    my %row = $s1.row('select * from note where id = ?', 'n1');
    is %row<title>, 'T1', '远端 insert 写入 title';
    is %row<body>, 'B1', '远端 insert 写入 body';
    is %row<_deleted>.Int, 0, '合并后行可见';
    is %row<_hlc>, hlc(2), '行级 HLC 取最近事件';
    is %row<_origin>, 'devA', '行级 origin 取最近事件';
    is %row<_seq>.Int, 2, '行级 seq 取最近事件';

    # --------------------------------------------------------- 字段 LWW
    $m1.apply((fop('devA', 3, 'n1', 'update', 'title', 'T2', hlc(3)),));
    is $s1.row('select title from note where id = ?', 'n1')<title>, 'T2',
        '较新的字段 op 覆盖旧值';

    %r = $m1.apply((fop('devC', 1, 'n1', 'update', 'title', 'T0', hlc(1)),));
    is %r<lost>, 1, '较旧的字段 op 记为 lost';
    is $s1.row('select title from note where id = ?', 'n1')<title>, 'T2',
        '较旧值不覆盖';

    # --------------------------------------------------------- 幂等
    my Str $before = $m1.snapshot-hash('note');
    %r = $m1.apply((fop('devA', 3, 'n1', 'update', 'title', 'T2', hlc(3)),));
    is %r<skipped>, 1, '重复 op 因 _applied 被跳过';
    is $m1.snapshot-hash('note'), $before, '幂等：重复 apply 终态不变';

    # --------------------------------------------------------- tie-break
    %r = $m1.apply((fop('devZ', 5, 'n1', 'update', 'title', 'TZ', hlc(3)),));
    is %r<applied>, 1, '同 HLC 时 origin 更大者生效';
    is $s1.row('select title from note where id = ?', 'n1')<title>, 'TZ',
        '同 HLC 按 origin 字典序大者胜';

    # --------------------------------------------------------- 删除 LWW
    $m1.apply((dop('devA', 10, 'n1', hlc(10)),));
    is $s1.row('select _deleted from note where id = ?', 'n1')<_deleted>.Int, 1,
        '删除寄存器生效（墓碑）';

    $m1.apply((fop('devA', 11, 'n1', 'update', 'body', 'B2', hlc(11)),));
    is $s1.row('select _deleted from note where id = ?', 'n1')<_deleted>.Int, 0,
        '晚于墓碑的字段更新使行复活';
    is $s1.row('select body from note where id = ?', 'n1')<body>, 'B2',
        '复活后应用较新的字段值';

    %r = $m1.apply((fop('devC', 9, 'n1', 'update', 'body', 'B0', hlc(9)),));
    is %r<lost>, 1, '较旧的字段 op 不改变可见性';
    is $s1.row('select _deleted from note where id = ?', 'n1')<_deleted>.Int, 0,
        '较旧字段 op 不会让行重新变墓碑';
    is $s1.row('select body from note where id = ?', 'n1')<body>, 'B2',
        '较旧的字段值被丢弃';

    # --------------------------------------------------------- 顺序无关
    my @n2-ops = (
        fop('devA', 20, 'n2', 'insert', 'title', 'X', hlc(20)),
        fop('devA', 21, 'n2', 'insert', 'body', 'Y', hlc(21)),
        fop('devA', 22, 'n2', 'update', 'title', 'X2', hlc(22)),
        dop('devA', 23, 'n2', hlc(23)),
        fop('devA', 24, 'n2', 'update', 'body', 'Y2', hlc(24)),
    );

    my $p2 = tmp-db; @paths.push($p2);
    my $s2 = new-store('devB2', $p2);
    my $m2 = Rakuish::Sync::Merge.new(:store($s2));
    $m2.apply(@n2-ops);

    my $p3 = tmp-db; @paths.push($p3);
    my $s3 = new-store('devB3', $p3);
    my $m3 = Rakuish::Sync::Merge.new(:store($s3));
    $m3.apply(@n2-ops.reverse.List);

    is $m2.snapshot-hash('note'), $m3.snapshot-hash('note'),
        '顺序无关：正序与逆序 apply 终态一致';
    my %n2 = $s2.row('select * from note where id = ?', 'n2');
    is %n2<title>, 'X2', '乱序合并后 title 为最新值';
    is %n2<body>, 'Y2', '乱序合并后 body 为最新值';
    is %n2<_deleted>.Int, 0, '晚于墓碑的编辑最终使行可见';
    is %n2<_hlc>, hlc(24), '行级 HLC 取全局最近事件';

    # --------------------------------------------------------- 原子性
    my $p4 = tmp-db; @paths.push($p4);
    my $s4 = new-store('devB4', $p4);
    my $m4 = Rakuish::Sync::Merge.new(:store($s4));
    throws-like {
        $m4.apply((
            fop('devA', 1, 'n3', 'insert', 'title', 'OK', hlc(1)),
            fop('devA', 2, 'n3', 'insert', 'title', 'BAD', 'too-short'),
        ));
    }, X::Rakuish::Sync, '非法 HLC 使批量 apply 抛错';
    is $s4.row('select count(*) as n from note')<n>.Int, 0,
        '失败批次整体回滚：无业务行';
    is $s4.row('select count(*) as n from _applied')<n>.Int, 0,
        '失败批次整体回滚：无 _applied 记录';

    # --------------------------------------------------------- 与 Journal 互通
    my $p5 = tmp-db; @paths.push($p5);
    my $s5 = new-store('devL', $p5);
    my $j5 = Rakuish::Sync::Journal.new(:store($s5));
    my $m5 = Rakuish::Sync::Merge.new(:store($s5));

    $j5.insert('note', 'n4', %(title => 'L', body => 'LB'));
    %r = $m5.apply((fop('devR', 1, 'n4', 'update', 'title', 'R', hlc(0)),));
    is %r<lost>, 1, '远端的陈旧字段 op 输给本地新值';
    is $s5.row('select title from note where id = ?', 'n4')<title>, 'L',
        '本地写入不被陈旧远端覆盖';

    $m5.apply((fop('devR', 50, 'n5', 'insert', 'title', 'R5', hlc(50)),));
    is $s5.row('select title from note where id = ?', 'n5')<title>, 'R5',
        '远端 insert 与本地行共存';

    is-deeply $j5.integrity('note')<orphan-rows>, (),
        'integrity：本地行与远端 _applied 行都不构成孤儿';

    # 清理
    $s1.close; $s2.close; $s3.close; $s4.close; $s5.close;
    cleanup($_) for @paths;
    done-testing;
}
