use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Store;
use Rakuish::Sync::Journal;
use Rakuish::Sync::Merge;
use Rakuish::Sync::Snapshot;
use Rakuish::Sync::Relay;
use Rakuish::Sync::Relay::Server;

# t/117 —— 端到端：两台设备经哑中继收敛 + 快照接入新设备
# （docs/DESIGN-SYNC.md §13.2 / §13.7 / §13.9）
#
# 覆盖：
#   · 离线编辑：本地先写，后统一 push / pull
#   · 字段冲突：不同设备改不同字段，双向同步后终态一致
#   · 删除 / 复活：墓碑经中继传播，后来者的字段 op 通过 LWW 复活
#   · 收敛：两台设备的业务表快照哈希相同
#   · 快照接入新设备：capture -> put-snapshot -> restore
#   · 压缩后「快照 + 增量」：compact 截断旧段，新设备靠快照 + after 增量补齐
#   · 增量拉取、origins 发现、integrity 本地自检
#
# DB::SQLite 是运行时可选依赖：未安装时整组跳过（参照 t/115 / t/116）。

my $mod = try { require ::('DB::SQLite') };
my Bool $have = try { $mod.^name eq 'DB::SQLite' } // False;

if !$have {
    skip 'DB::SQLite 未安装，跳过 sync 端到端测试', 1;
    done-testing;
}
else {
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
        $*TMPDIR.add(
            "rakuish-e2e-{$*PID}-{(^9_999_999).roll}-{DateTime.now.utc.posix}.db");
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

    my IO::Path $relay-dir = $*TMPDIR.add(
        "rakuish-e2e-relay-{$*PID}-{(^9_999_999).roll}");

    my @paths;
    my @stores;
    my $server = Rakuish::Sync::Relay::Server.new(
        :dir($relay-dir.Str), :port(0));
    END {
        try $server.stop;
        try $relay-dir.IO.rmtree;
        .close for @stores;
        cleanup($_) for @paths;
    }

    my Int $port = $server.start;
    my $relay = Rakuish::Sync::Relay.new(:url("http://127.0.0.1:{$port}"));

    # ── 两台设备：本地库 + Journal（本地写） + Merge（远端合并） + Snapshot
    my $pa = tmp-db; @paths.push($pa);
    my $sa = new-store('devA', $pa); @stores.push($sa);
    my $ja = Rakuish::Sync::Journal.new(:store($sa));
    my $ma = Rakuish::Sync::Merge.new(:store($sa));
    my $na = Rakuish::Sync::Snapshot.new(:store($sa), :merge($ma));

    my $pb = tmp-db; @paths.push($pb);
    my $sb = new-store('devB', $pb); @stores.push($sb);
    my $jb = Rakuish::Sync::Journal.new(:store($sb));
    my $mb = Rakuish::Sync::Merge.new(:store($sb));
    my $nb = Rakuish::Sync::Snapshot.new(:store($sb), :merge($mb));

    my %cursor-a;    # A 对各远端 origin 的拉取游标
    my %cursor-b;    # B 对各远端 origin 的拉取游标

    sub push-pending($journal --> Int) {
        my @p = $journal.pending;
        return 0 unless @p.elems;
        my Int $upto = @p.map({ .<seq>.Int }).max.Int;
        $relay.push($journal.origin, @p);
        $journal.mark-applied($upto);
        @p.elems;
    }
    sub pull-into($merge, Str $remote, %cur --> Hash) {
        my Int $after = (%cur{$remote} // 0).Int;
        my %got = $relay.pull($remote, :$after);
        my @ops = %got<ops>.List;
        my %count = @ops.elems
            ?? $merge.apply(@ops)
            !! %(applied => 0, lost => 0, skipped => 0);
        %cur{$remote} = %got<last_seq>.Int;
        %count;
    }

    # ── 1. A 离线插入两行，再统一 push
    $ja.insert('note', 'n1', %(title => 'T1', body => 'B1'));
    $ja.insert('note', 'n2', %(title => 'X', body => 'Y'));
    is push-pending($ja), 4, 'A 首次推送四条字段 op';

    # ── 2. B 拉取并合并，两台设备收敛
    my %pulled = pull-into($mb, 'devA', %cursor-b);
    is %pulled<applied>, 4, 'B 合并 A 的四条字段 op';
    is $sb.row('select title from note where id = ?', 'n1')<title>, 'T1',
        'B 看到 A 写入的 title';
    is $ma.snapshot-hash('note'), $mb.snapshot-hash('note'),
        '初次同步后 A / B 快照哈希一致';

    # ── 3. 离线并发编辑：A 改 n1.title、删 n2；B 改 n1.body、改 n2.title
    $ja.update('note', 'n1', %(title => 'A2'));
    $ja.delete('note', 'n2');
    $jb.update('note', 'n1', %(body => 'B2'));
    $jb.update('note', 'n2', %(title => 'X2'));

    is push-pending($ja), 2, 'A 推送并发期两条 op（更新 + 删除）';
    is push-pending($jb), 2, 'B 推送并发期两条 op';

    # ── 4. 双向拉取
    my %from-a = pull-into($mb, 'devA', %cursor-b);
    my %from-b = pull-into($ma, 'devB', %cursor-a);
    is %from-a<applied> + %from-a<lost>, 2, 'B 处理 A 的两条并发 op';
    is %from-b<applied> + %from-b<lost>, 2, 'A 处理 B 的两条并发 op';

    is $ma.snapshot-hash('note'), $mb.snapshot-hash('note'),
        '并发编辑后 A / B 快照哈希一致';
    is $sa.row('select body from note where id = ?', 'n1')<body>, 'B2',
        'A 采纳 B 对 n1.body 的并发修改';
    is $sb.row('select title from note where id = ?', 'n1')<title>, 'A2',
        'B 采纳 A 对 n1.title 的并发修改';
    is $sa.row('select _deleted from note where id = ?', 'n2')<_deleted>.Int,
        $sb.row('select _deleted from note where id = ?', 'n2')<_deleted>.Int,
        '删除寄存器在 A / B 上物化一致';

    # ── 5. 第三方 origin 用更晚的 HLC 写 n2.title，经中继复活墓碑
    my Str $future-hlc = sprintf(
        '%013d%05d', (DateTime.now.utc.posix * 1000).floor.Int + 1_000_000, 0);
    my %resurrect = %(
        origin => 'devR', seq => 1, hlc => $future-hlc,
        tbl => 'note', pk => 'n2', kind => 'update',
        field => 'title', val => '"R"',
    );
    my @rops;
    @rops.push: %resurrect;
    $relay.push('devR', @rops);

    pull-into($mb, 'devR', %cursor-b);
    pull-into($ma, 'devR', %cursor-a);
    is $sa.row('select _deleted from note where id = ?', 'n2')<_deleted>.Int, 0,
        '更晚的字段 op 让 A 上的墓碑复活';
    is $sb.row('select title from note where id = ?', 'n2')<title>, 'R',
        '复活后的标题在 B 上可见';
    is $ma.snapshot-hash('note'), $mb.snapshot-hash('note'),
        '复活后 A / B 快照哈希一致';

    # ── 6. 从 A 采集快照上传；随后 A 再写一条增量并推送
    my %snap = $na.capture('note');
    is %snap<snapshot_seq>, 6, '快照以 A 已推送的最大 seq 为 snapshot_seq';
    is %snap<rows>.elems, 2, '快照包含两行业务状态';
    $relay.put-snapshot('devA', %snap);
    is $relay.get-snapshot('devA')<snapshot_seq>, 6, '快照已上传中继';

    $ja.update('note', 'n1', %(title => 'A3'));
    is push-pending($ja), 1, 'A 推送快照之后的一条增量 op';

    # ── 7. 压缩：截断 seq <= 6 的旧段，只保留增量
    my %compacted = $relay.compact('devA', 6);
    is %compacted<compacted_through>, 6, '中继截断到 snapshot_seq';
    my %rest = $relay.pull('devA');
    is %rest<ops>.map({ .<seq> }).List, (7,), '压缩后中继只剩增量 op';
    is %rest<compacted_through>, 6, '读取报告已压缩到位';

    # ── 8. 新设备 C：快照恢复 + 按游标拉增量
    my $pc = tmp-db; @paths.push($pc);
    my $sc = new-store('devC', $pc); @stores.push($sc);
    my $mc = Rakuish::Sync::Merge.new(:store($sc));
    my $nc = Rakuish::Sync::Snapshot.new(:store($sc), :merge($mc));

    my %restored = $nc.restore(%snap);
    is %restored<rows>, 2, 'C 从快照恢复两行';
    is $sc.row('select title from note where id = ?', 'n1')<title>, 'A2',
        'C 恢复到快照时的 title';

    my %ccursor = (devA => 6);
    my %inc = pull-into($mc, 'devA', %ccursor);
    is %inc<applied>, 1, 'C 拉取并应用一条增量 op';
    is $ma.snapshot-hash('note'), $mc.snapshot-hash('note'),
        'C「快照 + 增量」后与 A 快照哈希一致';

    # ── 9. origins 与本地 integrity
    my @origins = $relay.origins.map({ .<origin> }).List;
    is @origins.sort.List, ('devA', 'devB', 'devR'), '中继记录三个 origin';
    ok $server.read('devA')<has_snapshot>, 'A 的 origin 标记有快照';

    my %ia = $ja.integrity('note');
    ok %ia<max-seq-ok>, 'A 的 oplog 最大 seq 与 last_local_seq 一致';
    is %ia<seq-holes>, (), 'A 的 oplog 无空洞';
    is %ia<orphan-rows>, (), 'A 无孤儿业务行';

    my %ib = $jb.integrity('note');
    ok %ib<max-seq-ok>, 'B 的 oplog 自洽';
    is %ib<seq-holes>, (), 'B 的 oplog 无空洞';
    is %ib<orphan-rows>, (), 'B 无孤儿业务行';

    done-testing;
}
