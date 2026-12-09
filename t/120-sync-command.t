use Test;
use JSON::Fast;
use Rakuish::REPL::Session;
use Rakuish::Sync::Store;
use Rakuish::Sync::Journal;
use Rakuish::Sync::Relay::Server;

# t/120 —— `sync` 会话命令（1.23.0 / ADR-0088 / V-413）
#
# 覆盖：
#   · 功能包默认关闭：命令被 feature 门拦截
#   · --help / 未知子命令 / 缺值参数：不需要 DB::SQLite
#   · init / status / push / pull / snapshot / compact 的完整控制面
#   · 两台设备经哑中继收敛，peers 游标与快照文件内容
#
# DB::SQLite 是运行时可选依赖：未安装时后半段整组跳过。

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

sub tmp-path(Str $tag --> IO::Path) {
    $*TMPDIR.add(
        "rakuish-sync-cmd-{$tag}-{$*PID}-{(^9_999_999).roll}.db");
}
sub cleanup(IO::Path $p) {
    try { $p.unlink }
    try { $p.parent.add($p.basename ~ '-wal').unlink }
    try { $p.parent.add($p.basename ~ '-shm').unlink }
}

# ── 功能门与用法（不需要 DB::SQLite）──────────────────────────────
{
    my IO::Path $cfg = $*TMPDIR.add(
        "rakuish-sync-cfg-off-{$*PID}-{(^9_999_999).roll}.json");
    temp %*ENV<RAKUISH_CONFIG> = $cfg.Str;
    temp %*ENV<RAKUISH_FEATURES> = '';

    my $r = Rakuish::REPL::Session.new.eval-line('sync status');
    is $r.op, 'feature', 'sync 默认关闭：命令被功能门拦截';
    is $r.code, 2, '功能门错误码是 2';
    like $r.err, /'sync'/, '错误里点名 sync 功能包';
}
{
    my IO::Path $cfg = $*TMPDIR.add(
        "rakuish-sync-cfg-help-{$*PID}-{(^9_999_999).roll}.json");
    temp %*ENV<RAKUISH_CONFIG> = $cfg.Str;
    temp %*ENV<RAKUISH_FEATURES> = '+sync';

    my $s = Rakuish::REPL::Session.new;
    my $help = $s.eval-line('sync --help');
    ok $help.ok, 'sync --help 成功';
    like $help.out, /'sync <子命令>'/, '用法里有子命令列表';

    my $unknown = $s.eval-line('sync nope');
    is $unknown.code, 2, '未知子命令返回 2';
    like $unknown.err, /'未知子命令'/, '错误里点名未知子命令';

    my $missing = $s.eval-line('sync status --db');
    is $missing.code, 2, '选项缺值返回 2';
    like $missing.err, /'缺少值'/, '错误里点名缺值';
}

# ── 控制面端到端（需要 DB::SQLite）────────────────────────────────
my $mod = try { require ::('DB::SQLite') };
my Bool $have = try { $mod.^name eq 'DB::SQLite' } // False;

if !$have {
    skip 'DB::SQLite 未安装，跳过 sync 命令端到端测试', 1;
    done-testing;
}
else {
    my IO::Path $relay-dir = $*TMPDIR.add(
        "rakuish-sync-cmd-relay-{$*PID}-{(^9_999_999).roll}");
    my IO::Path $pa = tmp-path('a');
    my IO::Path $pb = tmp-path('b');
    my IO::Path $cfg-a = $*TMPDIR.add(
        "rakuish-sync-cfg-a-{$*PID}-{(^9_999_999).roll}.json");
    my IO::Path $cfg-b = $*TMPDIR.add(
        "rakuish-sync-cfg-b-{$*PID}-{(^9_999_999).roll}.json");
    my IO::Path $snap-file = $*TMPDIR.add(
        "rakuish-sync-cmd-snap-{$*PID}-{(^9_999_999).roll}.json");

    my $server = Rakuish::Sync::Relay::Server.new(
        :dir($relay-dir.Str), :port(0));
    my @stores;
    END {
        try $server.stop;
        try $relay-dir.IO.rmtree;
        .close for @stores;
        cleanup($pa);
        cleanup($pb);
        try $cfg-a.unlink;
        try $cfg-b.unlink;
        try $snap-file.unlink;
    }

    my Int $port = $server.start;
    my Str $url = "http://127.0.0.1:{$port}";

    # 设备 A：业务表 + 两条本地 op（title/body 各一条，共 4 条）
    my $sa = Rakuish::Sync::Store.new(:path($pa.Str), :origin('devA'));
    @stores.push($sa);
    $sa.execute($NOTE-DDL);
    my $ja = Rakuish::Sync::Journal.new(:store($sa));
    $ja.insert('note', 'n1', %(title => 'hello', body => 'world'));
    $ja.insert('note', 'n2', %(title => 'bye', body => 'now'));
    $sa.close;

    %*ENV<RAKUISH_CONFIG> = $cfg-a.Str;
    %*ENV<RAKUISH_FEATURES> = '+sync';
    my $a = Rakuish::REPL::Session.new;

    my $init-a = $a.eval-line(
        "sync init devA --db {$pa.Str} --relay {$url}");
    ok $init-a.ok, 'sync init 成功绑定设备 A';
    like $init-a.out, /'devA'/, 'init 输出设备名';

    my $status-a = $a.eval-line('sync status');
    ok $status-a.ok, 'sync status 成功';
    like $status-a.out, /'origin=devA'/, 'status 显示 origin';
    like $status-a.out, /'pending=4'/, 'status 显示 4 条待推送 op';
    is $status-a.value<pending>, 4, 'status 返回值里 pending 是 4';

    my $push = $a.eval-line('sync push');
    ok $push.ok, 'sync push 成功';
    like $push.out, /'确认到 seq=4'/, 'push 确认到 seq=4';
    is $server.last-seq('devA'), 4, '中继记录了 devA 的 seq=4';

    my $status-a2 = $a.eval-line('sync status');
    like $status-a2.out, /'pushed=4 pending=0'/, 'push 后本地游标推进';

    # 设备 B：空业务表，通过命令拉取
    my $sb = Rakuish::Sync::Store.new(:path($pb.Str), :origin('devB'));
    @stores.push($sb);
    $sb.execute($NOTE-DDL);
    $sb.close;

    %*ENV<RAKUISH_CONFIG> = $cfg-b.Str;
    my $b = Rakuish::REPL::Session.new;
    my $init-b = $b.eval-line(
        "sync init devB --db {$pb.Str} --relay {$url}");
    ok $init-b.ok, 'sync init 成功绑定设备 B';

    my $pull = $b.eval-line('sync pull');
    ok $pull.ok, 'sync pull 成功';
    like $pull.out, /'devA: 4 条'/, 'pull 报告 devA 的 4 条 op';
    is ($pull.value<applied> // 0), 4, 'pull 应用了 4 条 op';

    my $check-b = Rakuish::Sync::Store.new(:path($pb.Str));
    @stores.push($check-b);
    is $check-b.row(
        "select title from note where id = 'n1'")<title>.Str,
        'hello', '设备 B 拉到 n1.title';
    is $check-b.row(
        "select body from note where id = 'n2'")<body>.Str,
        'now', '设备 B 拉到 n2.body';

    my $status-b = $b.eval-line('sync status');
    like $status-b.out, /'peers=devA=4'/, 'B 的 peer 游标是 devA=4';

    my $snap = $b.eval-line("sync snapshot --out {$snap-file.Str}");
    ok $snap.ok, 'sync snapshot 成功';
    ok $snap-file.e, '快照文件已落盘';
    my %json = from-json($snap-file.slurp);
    is %json<origin>, 'devB', '快照 origin 是 devB';
    is %json<rows>.elems, 2, '快照包含 2 行业务数据';
    is %json<cursors><devA>, 4, '快照游标记录了 devA=4';

    my $compact = $a.eval-line('sync compact');
    ok $compact.ok, 'sync compact 成功';
    like $compact.out, /'seq=4'/, 'compact 截断到 seq=4';
    is $server.compacted-through('devA'), 4, '中继记录了压缩水位';

    done-testing;
}
