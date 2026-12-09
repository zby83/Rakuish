use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Clock;
use Rakuish::Sync::Store;
use Rakuish::Sync::Journal;

# t/114 —— 本地优先同步层：Clock / Store / Journal（docs/DESIGN-SYNC.md 里程碑 1）
#
# 覆盖：
#   C2  事务原子性（业务写与 oplog 同提交，失败整体回滚）
#   C9  「行级最后写入者」能在本地 oplog 找到证据（无孤儿行）；
#       注：pull/merge 的 apply 幂等（C1）本里程碑未实现，见文件末尾说明
#   C10 HLC 定宽、单调、可比较
#   C11 更新日志按字段记录 before/after
#   C12 seq 连续无空洞
#
# DB::SQLite 是运行时可选依赖：未安装时整组跳过（参照 t/13）。

my $mod = try { require ::('DB::SQLite') };
my Bool $have = try { $mod.^name eq 'DB::SQLite' } // False;

if !$have {
    skip 'DB::SQLite 未安装，跳过同步存储测试', 1;
    done-testing;
}
else {
    my $NOTE-DDL = q:to/DDL/;
    create table note (
      id text primary key,
      title text not null,
      body text,
      _hlc text not null default '',
      _origin text not null default '',
      _seq integer not null default 0,
      _deleted integer not null default 0 check (_deleted in (0,1))
    );
    DDL

    sub tmp-db(--> IO::Path) {
        $*TMPDIR.add("rakuish-sync-{$*PID}-{(^9_999_999).roll}-{DateTime.now.utc.posix}.db");
    }
    sub cleanup(IO::Path $p) {
        try { $p.unlink }
        try { $p.parent.add($p.basename ~ '-wal').unlink }
        try { $p.parent.add($p.basename ~ '-shm').unlink }
    }

    # ---------------------------------------------------------------- Clock
    my $clock = Rakuish::Sync::Clock.new;
    my Str $h1 = $clock.encode(1_700_000_000_000, 0);
    is $h1.chars, 18, 'HLC 定宽 18 字符';
    is $h1, '170000000000000000', 'HLC 编码为 phys + counter';
    is $clock.decode($h1)<phys>, 1_700_000_000_000, 'HLC 解码 phys';
    is $clock.decode($h1)<counter>, 0, 'HLC 解码 counter';

    throws-like { $clock.encode(-1) }, X::Rakuish::Sync, 'HLC 物理毫秒负数拒绝';
    throws-like { $clock.encode(1, 100_000) }, X::Rakuish::Sync, 'HLC 计数器越界拒绝';
    throws-like { $clock.decode('not-a-hlc') }, X::Rakuish::Sync, 'HLC 非 18 位数字拒绝';

    is $clock.compare($clock.encode(1000), $clock.encode(2000)), -1, 'HLC 更早';
    is $clock.compare($clock.encode(2000), $clock.encode(1000)), 1, 'HLC 更晚';
    is $clock.compare($clock.encode(1000), $clock.encode(1000), 'a', 'b'), -1,
        'HLC 相等时按 origin 比较（大者更新）';
    is $clock.compare($clock.encode(1000), $clock.encode(1000), 'b', 'a'), 1,
        'HLC 相等时 origin 反序';
    is $clock.compare($clock.encode(1000), $clock.encode(1000), 'a', 'a'), 0,
        'HLC 与 origin 均相等为 0';

    my $mc = Rakuish::Sync::Clock.new;
    my @gen = (^200).map({ $mc.now }).List;
    is-deeply @gen.sort.List, @gen.List,
        'HLC 连续生成严格单调（字典序即全序）';

    my $oc = Rakuish::Sync::Clock.new;
    my Str $seed = $oc.encode(9_000_000_000_000, 500);
    $oc.observe($seed);
    my Str $after = $oc.now;
    ok $after gt $seed, 'observe 种子后同一毫秒生成更大的 HLC';
    is $oc.decode($after)<counter>, 501, 'observe 后同毫秒计数接着递增';

    # ---------------------------------------------------------------- Store
    my $path = tmp-db;
    my $store = Rakuish::Sync::Store.new(:path($path.Str), :origin<devA>);

    is $store.origin, 'devA', 'Store 绑定 origin';
    is $store.row('pragma journal_mode')<journal_mode>, 'wal', 'SQLite 使用 WAL';
    is-deeply $store.rows(
        "select name from sqlite_master where type = 'table'"
        ~ " and name not like 'sqlite_%' order by name"
    ).map(*<name>).List,
        ('_applied', '_conflict', '_field_hlc', '_oplog', '_peer_cursor',
         '_row_del', '_sync_state'), '同步辅助表已建立';
    is $store.last-local-seq, 0, '初始 last_local_seq 为 0';

    my Str $uuid = $store.uuid7;
    like $uuid,
        /^ <[0..9a..f]> ** 8 '-' <[0..9a..f]> ** 4 '-7' <[0..9a..f]> ** 3
        '-' <[89ab]> <[0..9a..f]> ** 3 '-' <[0..9a..f]> ** 12 $/,
        'uuid7 版本位与 variant 正确';

    # origin 一旦绑定不可更改；重开同一库沿用绑定值。
    my $bind-path = tmp-db;
    my $s-bind = Rakuish::Sync::Store.new(:path($bind-path.Str), :origin<fixed>);
    $s-bind.close;
    my $s-reopen = Rakuish::Sync::Store.new(:path($bind-path.Str));
    is $s-reopen.origin, 'fixed', '重开库沿用已绑定 origin';
    throws-like {
        Rakuish::Sync::Store.new(:path($bind-path.Str), :origin<other>)
    }, X::Rakuish::Sync, '不能改绑 origin';
    $s-reopen.close;
    cleanup($bind-path);

    # 未绑定 origin 的空库需要显式绑定时，Journal 拒绝工作。
    my $mem = Rakuish::Sync::Store.new(:path(':memory:'));
    is $mem.origin, '', '内存库初始未绑定 origin';
    throws-like { Rakuish::Sync::Journal.new(:store($mem)) },
        X::Rakuish::Sync, 'Journal 要求 store 先绑定 origin';
    is $mem.set-origin('memA'), 'memA', 'set-origin 绑定';
    $mem.close;

    # -------------------------------------------------------------- Journal
    $store.execute($NOTE-DDL);
    my $journal = Rakuish::Sync::Journal.new(:store($store));
    is $journal.origin, 'devA', 'Journal 继承 store 的 origin';
    throws-like {
        Rakuish::Sync::Journal.new(:store($store), :origin<devB>)
    }, X::Rakuish::Sync, 'Journal origin 与 store 不一致时拒绝';

    # insert：业务行 + 逐字段 oplog 同事务提交
    my %ins = $journal.insert('note', 'n1', { title => 'T', body => 'B' });
    is %ins<kind>, 'insert', 'insert 返回 kind';
    is-deeply %ins<seqs>, (1, 2), 'insert 每字段一条 seq';
    is %ins<seq>, 2, 'insert 末位 seq';
    is-deeply %ins<changed>, ('body', 'title'), 'insert 记录字段按字典序';

    my %row1 = $store.row('select * from note where id = ?', 'n1');
    is %row1<title>, 'T', 'insert 写入业务列';
    is %row1<_origin>, 'devA', 'insert 写入 _origin';
    is %row1<_seq>, 2, 'insert 写入行级末位 _seq';
    is %row1<_deleted>, 0, 'insert 行未删除';

    is-deeply $store.rows(
        "select field from _oplog where kind = 'insert' order by seq"
    ).map(*<field>).List, ('body', 'title'), 'insert oplog 逐字段';
    is $store.row(
        "select count(*) as n from _oplog where kind = 'insert' and prev is null"
    )<n>.Int, 2, 'insert oplog prev 为 NULL';

    # update：只记录真正变化的字段，带 before/after
    my %upd = $journal.update('note', 'n1', { title => 'T2' });
    is %upd<kind>, 'update', 'update 返回 kind';
    is-deeply %upd<changed>, ('title',), 'update 只记录变化字段';
    is %upd<seq>, 3, 'update 分配 seq';
    my %upd-op = $store.row(
        "select * from _oplog where kind = 'update' order by seq desc limit 1"
    );
    is %upd-op<field>, 'title', 'update oplog field';
    is from-json(%upd-op<prev>), 'T', 'update oplog prev 为旧值';
    is from-json(%upd-op<val>), 'T2', 'update oplog val 为新值';

    # update 无变化：不开 seq、不写日志
    my Int $ops-before = $store.row('select count(*) as n from _oplog')<n>.Int;
    my %noop = $journal.update('note', 'n1', { title => 'T2' });
    is %noop<seq>, 0, '无变化 update 不分配 seq';
    is-deeply %noop<changed>, (), '无变化 update 变更集为空';
    is $store.row('select count(*) as n from _oplog')<n>.Int, $ops-before,
        '无变化 update 不写 oplog';

    # delete：只置墓碑，业务行仍在，记录整行 before 快照
    my %del = $journal.delete('note', 'n1');
    is %del<kind>, 'delete', 'delete 返回 kind';
    is %del<seq>, 4, 'delete 分配 seq';
    my %row-del = $store.row('select * from note where id = ?', 'n1');
    is %row-del<_deleted>, 1, 'delete 置墓碑 _deleted = 1';
    is %row-del<title>, 'T2', 'delete 不物理删除业务列';
    my %del-op = $store.row(
        "select * from _oplog where kind = 'delete' order by seq desc limit 1"
    );
    is %del-op<field>, Any, 'delete oplog field 为 NULL';
    is %del-op<val>, Any, 'delete oplog val 为 NULL';
    my %snap = from-json(%del-op<prev>);
    is %snap<title>, 'T2', 'delete oplog prev 含整行快照';
    is %snap<id>, 'n1', 'delete 快照含主键';
    nok %snap<_deleted>:exists, 'delete 快照不含同步列';

    # 墓碑是终态：再次 delete 为 no-op，update 被拒
    my %del2 = $journal.delete('note', 'n1');
    is %del2<seq>, 0, '重复 delete 为 no-op';
    throws-like { $journal.update('note', 'n1', { title => 'Z' }) },
        X::Rakuish::Sync, '墓碑行不可更新';

    # 不存在的行
    throws-like { $journal.update('note', 'ghost', { title => 'Z' }) },
        X::Rakuish::Sync, '更新不存在的行报错';
    throws-like { $journal.delete('note', 'ghost') },
        X::Rakuish::Sync, '删除不存在的行报错';

    # -------------------------------------------------- pending / mark-applied
    my @pending = $journal.pending;
    is @pending.elems, 4, 'pending 返回全部未应用 op';
    is-deeply @pending.map(*<seq>).List, (1, 2, 3, 4), 'pending 按 seq 升序';
    is $journal.pending(:limit(2)).elems, 2, 'pending 支持 limit';

    is $journal.mark-applied(3), 3, 'mark-applied 标记 3 条';
    is $journal.pending.elems, 1, 'mark-applied 后剩余 1 条';
    is $store.last-pushed-seq, 3, 'last_pushed_seq 单调推进';
    is $journal.mark-applied(3), 0, '重复 mark-applied 幂等';
    throws-like { $journal.mark-applied(999) },
        X::Rakuish::Sync, 'mark-applied 超过本地最大 seq 报错';

    # ----------------------------------------------------------- integrity
    my %ig = $journal.integrity('note');
    is-deeply %ig<seq-holes>.List, (), 'C12 本地 seq 无空洞';
    is %ig<max-seq-ok>, True, 'C12 max(seq) 与 last_local_seq 一致';
    is %ig<last-pushed-ok>, True, 'C12 last_pushed_seq 不超过本地';
    is %ig<orphan-rows>.elems, 0, 'C9 无孤儿业务行';
    is %ig<update-field-missing>, 0, 'C11 更新 op 都带 field';
    is %ig<update-prev-missing>, 0, 'C11 更新 op 都带 prev';

    # ------------------------------------------------- C2 事务原子性（回滚）
    my $rb-path = tmp-db;
    my $rb-store = Rakuish::Sync::Store.new(:path($rb-path.Str), :origin<devB>);
    $rb-store.execute(q:to/DDL/);
    create table strict (
      id text primary key,
      need text not null,
      _hlc text not null default '',
      _origin text not null default '',
      _seq integer not null default 0,
      _deleted integer not null default 0
    );
    DDL
    my $rb-journal = Rakuish::Sync::Journal.new(:store($rb-store));

    throws-like { $rb-journal.insert('strict', 's1', { missing => 'x' }) },
        X::Rakuish::Sync, '写入不存在的列失败';
    is $rb-store.last-local-seq, 0, 'C2 失败事务回滚 seq 分配';
    is $rb-store.row('select count(*) as n from _oplog')<n>.Int, 0,
        'C2 失败事务回滚 oplog';
    is $rb-store.row('select count(*) as n from strict')<n>.Int, 0,
        'C2 失败事务回滚业务行';
    my %rb-ok = $rb-journal.insert('strict', 's2', { need => 'v' });
    is %rb-ok<seq>, 1, 'C2 回滚后 seq 从 1 重新开始';
    $rb-store.close;
    cleanup($rb-path);

    # ------------------------------------- C9 孤儿行 / C12 空洞的检出能力
    my $chk-path = tmp-db;
    my $chk-store = Rakuish::Sync::Store.new(:path($chk-path.Str), :origin<devC>);
    $chk-store.execute($NOTE-DDL);
    my $chk-journal = Rakuish::Sync::Journal.new(:store($chk-store));
    $chk-journal.insert('note', 'a', { title => 'T', body => 'B' });
    $chk-journal.insert('note', 'b', { title => 'U', body => 'C' });
    # 伪造一条没有 oplog 证据的业务行
    $chk-store.execute(
        "insert into note (id, title, _hlc, _origin, _seq, _deleted)"
        ~ " values ('ghost', 'G', 'x', 'devC', 999, 0)"
    );
    my %chk = $chk-journal.integrity('note');
    is %chk<orphan-rows>.elems, 1, 'C9 integrity 检出孤儿行';
    is-deeply %chk<seq-holes>.List, (), 'C12 尚无空洞';
    # 人为制造一个 seq 空洞
    $chk-store.execute('delete from _oplog where seq = 2');
    is-deeply $chk-journal.seq-holes, (2,), 'C12 seq-holes 检出空洞';
    $chk-store.close;
    cleanup($chk-path);

    # C1（apply 幂等）属于 pull/merge 路径，本里程碑未实现 apply，
    # 故不在此断言；待实现 pull 时补 t/101 用例。

    $store.close;
    cleanup($path);
    done-testing;
}
