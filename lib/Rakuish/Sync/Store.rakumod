unit class Rakuish::Sync::Store;

use Rakuish::Result;

# 本地同步存储（docs/DESIGN-SYNC.md §3）。
#
# 职责边界：
#   · 持有一个 SQLite 连接，建同步辅助表，提供事务 / 查询 / seq / UUIDv7；
#   · 不实现租约、pull、push、冲突裁决，也不感知业务字段语义；
#   · DB::SQLite 是运行时可选依赖，缺失时抛 X::Rakuish::Unsupported。

has Str $.path = ':memory:';
has Str $.origin = '';
has Int $.busy-timeout = 10_000;

has $!db;
has $!conn;
has Bool $!in-txn = False;

# 所有返回结果集的 SQL 都必须走 rows()：DB::SQLite 的 Result 只读一行不会
# 把语句推进到 DONE，残留的活动语句会让同一连接上的 COMMIT 报 database is
# locked（实测）。rows() 统一消费完整结果集。

submethod TWEAK() {
    my $mod = try { require ::('DB::SQLite') };
    my Bool $loaded = try { $mod.^name eq 'DB::SQLite' } // False;
    X::Rakuish::Unsupported.new(
        :detail('同步存储未启用；请先 zef install DB::SQLite')
    ).throw unless $loaded;

    $!db = $mod.new(:filename($!path), :$!busy-timeout);
    $!conn = $!db.connect;
    self!init-schema;

    my Str $bound = self!state-origin;
    if $bound.chars {
        X::Rakuish::Sync.new(
            :kind<store>,
            :detail("本地库已绑定 origin=$bound，不能改为 {$!origin}"
                ~ "（构造时留空表示沿用已绑定的 origin）")
        ).throw if $!origin.chars && $!origin ne $bound;
        $!origin = $bound;
    }
    elsif $!origin.chars {
        self.set-origin($!origin);
    }
}

method !exec-raw(Str $sql --> Int) {
    self!wrap(-> { $!conn.execute($sql) });
}

method !wrap(&code) {
    my $value;
    {
        CATCH {
            default {
                .rethrow if $_ ~~ X::Rakuish::V3;
                X::Rakuish::Sync.new(
                    :kind<store>,
                    :detail('SQLite 同步存储错误: ' ~ .message.chomp)
                ).throw;
            }
        }
        $value = &code();
    }
    $value;
}

method !init-schema() {
    # WAL 只能用 execute 设置：用 query 会留下未消费的结果集，锁住后续写。
    self!exec-raw('pragma journal_mode=wal');
    self!exec-raw(q:to/DDL/);
create table if not exists _oplog (
  op_id    text    primary key,
  origin   text    not null,
  seq      integer not null,
  txn      text    not null,
  hlc      text    not null,
  tbl      text    not null,
  pk       text    not null,
  kind     text    not null check (kind in ('insert', 'update', 'delete')),
  field    text,
  val      text,
  prev     text,
  applied  integer not null default 0 check (applied in (0, 1)),
  unique (origin, seq)
);
create index if not exists idx_oplog_pending on _oplog(origin, seq) where applied = 0;
create index if not exists idx_oplog_pk on _oplog(tbl, pk, applied);
create index if not exists idx_oplog_txn on _oplog(txn);
create table if not exists _sync_state (
  id                  integer primary key check (id = 1),
  origin              text    not null,
  holder              text    not null default '',
  base_fence          integer not null default 0,
  lease_expires_at    integer not null default 0,
  last_local_seq      integer not null default 0,
  last_pushed_seq     integer not null default 0,
  last_pulled_version integer not null default 0,
  schema_version      integer not null default 1,
  updated_at          integer not null default 0
);
create table if not exists _conflict (
  conflict_id  text    primary key,
  created_at   integer not null,
  origin       text    not null,
  from_seq     integer not null,
  to_seq       integer not null,
  reason       text    not null,
  remote_fence integer not null default 0,
  patch        text    not null,
  resolved     integer not null default 0
);
create table if not exists _field_hlc (
  tbl    text    not null,
  pk     text    not null,
  field  text    not null,
  hlc    text    not null,
  origin text    not null,
  seq    integer not null default 0,
  primary key (tbl, pk, field)
);
create table if not exists _row_del (
  tbl    text    not null,
  pk     text    not null,
  hlc    text    not null,
  origin text    not null,
  seq    integer not null default 0,
  primary key (tbl, pk)
);
create table if not exists _peer_cursor (
  origin   text primary key,
  last_seq integer not null default 0
);
create table if not exists _applied (
  origin text    not null,
  seq    integer not null,
  primary key (origin, seq)
);
DDL
    self!exec-raw("insert or ignore into _sync_state (id, origin) values (1, '')");
}

method !state-origin(--> Str) {
    my %r = self.row('select origin from _sync_state where id = 1');
    (%r<origin> // '').Str;
}

method set-origin(Str $origin --> Str) {
    X::Rakuish::Sync.new(
        :kind<store>, :detail('origin 不能为空')
    ).throw unless $origin.trim.chars;
    my Str $cur = self!state-origin;
    X::Rakuish::Sync.new(
        :kind<store>,
        :detail("本地库已绑定 origin=$cur，不能改为 $origin")
    ).throw if $cur.chars && $cur ne $origin;
    self.execute(
        'update _sync_state set origin = ?, updated_at = ? where id = 1',
        $origin, time
    ) unless $cur eq $origin && $cur.chars;
    $!origin = $origin;
    $origin;
}

method execute(Str $sql, *@args --> Int) {
    self!wrap(-> {
        my $res;
        if @args.elems {
            $res = $!conn.prepare($sql).execute(|@args);
            if $res !~~ Int {
                # 误用 execute() 执行了带结果集的 SQL：先消费干净再报错，
                # 否则活动语句会锁住后续 COMMIT。
                $res.hashes.List;
                X::Rakuish::Sync.new(
                    :kind<store>,
                    :detail("execute() 不接受返回结果集的 SQL；请用 rows(): {$sql}")
                ).throw;
            }
        }
        else {
            $res = $!conn.execute($sql);
        }
        $res;
    });
}

method rows(Str $sql, *@args --> List) {
    # 关键：先用 $r 承接 !wrap 的返回值，再 $r.list 展开。
    # 若写成 `my @rows = self!wrap(...)`，返回的 Array 会被标量上下文
    # itemize 成「单元素 List（元素是 Array）」，调用方 @rows[0] 拿到
    # Array 而非 Hash（实测）。
    my $r = self!wrap(-> {
        my $res = @args.elems
            ?? $!conn.prepare($sql).execute(|@args)
            !! $!conn.query($sql);
        X::Rakuish::Sync.new(
            :kind<store>,
            :detail("rows() 的 SQL 没有结果集: {$sql}")
        ).throw unless $res.defined && $res.can('hashes');
        my @got = $res.hashes.List;
        try $res.finish;
        @got;
    });
    my @rows = $r.list;
    @rows;
}

method row(Str $sql, *@args --> Hash) {
    my @rows = self.rows($sql, |@args);
    @rows.elems ?? @rows[0] !! %();
}

method transaction(&code) {
    X::Rakuish::Sync.new(
        :kind<store>, :detail('本地同步事务不支持嵌套或并发'
            ~ '（单写者租约模型）')
    ).throw if $!in-txn;

    self!exec-raw('begin immediate');
    $!in-txn = True;
    my $value;
    {
        CATCH {
            default {
                my $err = $_;
                $!in-txn = False;
                try { $!conn.execute('rollback') }
                $err.rethrow if $err ~~ X::Rakuish::V3;
                X::Rakuish::Sync.new(
                    :kind<store>,
                    :detail('SQLite 事务失败: ' ~ $err.message.chomp)
                ).throw;
            }
        }
        $value = &code();
        $!conn.execute('commit');
        $!in-txn = False;
    }
    $value;
}

# 分配下一个本地 seq。必须在事务内调用：单行 UPDATE 保证同一 origin 内
# 连续、无空洞（SQLite 3.35+ 的 RETURNING；本项目原生库为 3.53）。
method next-seq(--> Int) {
    X::Rakuish::Sync.new(
        :kind<seq>, :detail('seq 只能在 store.transaction 内分配')
    ).throw unless $!in-txn;
    my @rows = self.rows(
        'update _sync_state set last_local_seq = last_local_seq + 1'
        ~ ' where id = 1 returning last_local_seq'
    );
    X::Rakuish::Sync.new(
        :kind<seq>,
        :detail('seq 分配失败：_sync_state 缺少 id = 1 的单行')
    ).throw unless @rows.elems;
    @rows[0]<last_local_seq>.Int;
}

# 已落库的最大 HLC：同时看本地 oplog 与合并寄存器，Journal 用它播种
# 时钟，保证进程重启或合并后生成的本地 HLC 仍然最大。
method last-hlc(--> Str) {
    my %r = self.row(q{
        select max(h) as hlc from (
            select hlc as h from _oplog
            union all select hlc as h from _field_hlc
            union all select hlc as h from _row_del
        )
    });
    (%r<hlc> // '').Str;
}

method last-local-seq(--> Int) {
    my %r = self.row('select last_local_seq from _sync_state where id = 1');
    (%r<last_local_seq> // 0).Int;
}

method last-pushed-seq(--> Int) {
    my %r = self.row('select last_pushed_seq from _sync_state where id = 1');
    (%r<last_pushed_seq> // 0).Int;
}

# UUIDv7：前 48 位毫秒时间戳，版本 7，RFC 4122 variant。
# 离线可生成，且按生成时间大致有序（op_id 用作主键）。
method uuid7(--> Str) {
    my Int $ms = (DateTime.now.utc.posix * 1000).floor.Int;
    my @b = (^256).roll(16).List;
    @b[0] = ($ms +> 40) +& 0xFF;
    @b[1] = ($ms +> 32) +& 0xFF;
    @b[2] = ($ms +> 24) +& 0xFF;
    @b[3] = ($ms +> 16) +& 0xFF;
    @b[4] = ($ms +> 8)  +& 0xFF;
    @b[5] = $ms +& 0xFF;
    @b[6] = 0x70 +| (@b[6] +& 0x0F);
    @b[8] = 0x80 +| (@b[8] +& 0x3F);
    my Str $hex = @b.map({ sprintf('%02x', $_) }).join;
    $hex.substr(0, 8) ~ '-' ~ $hex.substr(8, 4) ~ '-'
        ~ $hex.substr(12, 4) ~ '-' ~ $hex.substr(16, 4) ~ '-'
        ~ $hex.substr(20, 12);
}

method close(--> Nil) {
    try { $!db.finish if $!db.defined }
    $!conn = Nil;
    $!db = Nil;
    Nil;
}
