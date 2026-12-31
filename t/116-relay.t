use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Relay;
use Rakuish::Sync::Relay::Server;

# t/116 —— 哑 HTTP 中继（docs/DESIGN-SYNC.md §13.2 / §13.3 / §13.9）
#
# 中继只保存每个 origin 的追加日志与快照，不保存业务状态、不做租约/CAS。
# 本测试覆盖：
#   · seq 连续性与幂等（重复批次忽略、空洞/重复拒绝）
#   · 字段校验（origin / kind / hlc / 表名 / 字段名）
#   · read 的 after / limit 与 compacted_through
#   · origins 发现
#   · 快照上传 / 读取 / 404、compact 截断
#   · HTTP 客户端 <-> 服务端端到端（含中文 origin 的百分号编码）
#   · handle 的路由与错误状态码
#
# 中继层不依赖 DB::SQLite，可独立运行。

my IO::Path $root = $*TMPDIR.add(
    "rakuish-relay-{$*PID}-{(^9_999_999).roll}"
);
# 1.58.1：与 t/117 / t/120 同口径，端口交给系统分配（:port(0)）。
# 旧写死默认 8787，开发机上只要已有服务占着 127.0.0.1:8787（例如 eam-api），
# `raku-pm install .` 的串行测试就会在这里误报失败。
my $server = Rakuish::Sync::Relay::Server.new(:dir($root.Str), :port(0));
END {
    try $server.stop;
    try $root.IO.rmtree;
}

sub hlc(Int $seq --> Str) {
    '0001754701234' ~ sprintf('%05d', $seq % 100_000);
}

sub fop(
    Str $origin, Int $seq, Str $field = 'title', Str $val = '"v"'
    --> Hash
) {
    %(
        origin => $origin, seq => $seq, hlc => hlc($seq),
        tbl => 'note', pk => 'n1', kind => 'insert',
        field => $field, val => $val,
    );
}

# ---------------------------------------------------------- 追加与幂等
my @batch = (fop('devA', 1), fop('devA', 2, 'body', '"b"'));
my %a1 = $server.append('devA', @batch);
is %a1<appended>, 2, '首次追加两条';
is %a1<ignored>, 0, '首次追加无忽略';
is %a1<last_seq>, 2, 'last_seq 推进到 2';

my %a2 = $server.append('devA', @batch);
is %a2<appended>, 0, '重放同一批全部忽略';
is %a2<ignored>, 2, '重放计数为 2';
is %a2<last_seq>, 2, 'last_seq 不变';

my %a3 = $server.append('devA', ((fop('devA', 2), fop('devA', 3))));
is %a3<appended>, 1, '重放 + 新 op 只追加新的';
is %a3<ignored>, 1, '旧 seq 被忽略';
is %a3<last_seq>, 3, 'last_seq 推进到 3';

throws-like {
    $server.append('devA', (fop('devA', 5),))
}, X::Rakuish::Sync, 'seq 空洞被拒绝';

throws-like {
    $server.append('devA', (fop('devA', 4), fop('devA', 4)))
}, X::Rakuish::Sync, '批次内 seq 重复被拒绝';

throws-like {
    $server.append('devB', (fop('devA', 1),))
}, X::Rakuish::Sync, 'op origin 与路径不一致被拒绝';

throws-like {
    $server.append('devA', (%(origin => 'devA', seq => 1,
        hlc => 'x', tbl => 'note', pk => 'n1', kind => 'insert',
        field => 'title', val => '"v"'),))
}, X::Rakuish::Sync, '非法 HLC 被拒绝';

throws-like {
    $server.append('devA', (%(origin => 'devA', seq => 1,
        hlc => hlc(1), tbl => 'note', pk => 'n1', kind => 'upsert',
        field => 'title', val => '"v"'),))
}, X::Rakuish::Sync, '未知 kind 被拒绝';

throws-like {
    $server.append('devA', (%(origin => 'devA', seq => 4,
        hlc => hlc(4), tbl => 'note', pk => 'n1', kind => 'update',
        field => '_private', val => '"v"'),))
}, X::Rakuish::Sync, '下划线字段名被拒绝';

throws-like {
    $server.append('', ())
}, X::Rakuish::Sync, '空 origin 被拒绝';

# ---------------------------------------------------------- 读取
my %r1 = $server.read('devA');
is %r1<ops>.elems, 3, 'read 默认返回全部 3 条';
is %r1<last_seq>, 3, 'read 带 last_seq';
is %r1<compacted_through>, 0, 'read 初始 compacted_through = 0';
nok %r1<has_snapshot>, 'read 初始没有快照';

my %r2 = $server.read('devA', :after(1));
is %r2<ops>.map({ .<seq> }).List, (2, 3), 'after 过滤生效';

my %r3 = $server.read('devA', :after(0), :limit(2));
is %r3<ops>.map({ .<seq> }).List, (1, 2), 'limit 截断生效';

my %r4 = $server.read('ghost');
is %r4<ops>.elems, 0, '未知 origin 读取为空';
is %r4<last_seq>, 0, '未知 origin 的 last_seq = 0';

throws-like { $server.read('devA', :after(-1)) }, X::Rakuish::Sync,
    'after 不能为负';

# ---------------------------------------------------------- origins
my @origins = $server.origins;
is @origins.elems, 1, 'origins 发现一个 origin';
is @origins[0]<origin>, 'devA', 'origins 内容正确';
is @origins[0]<last_seq>, 3, 'origins 带 last_seq';

# ---------------------------------------------------------- 快照
my %snap = %(
    origin => 'devA', snapshot_seq => 2,
    cursors => %(devA => 2), rows => (),
);
my %ps = $server.put-snapshot('devA', %snap);
is %ps<snapshot_seq>, 2, '快照上传成功';

my %gs = $server.get-snapshot('devA');
is %gs<origin>, 'devA', '快照读回 origin';
is %gs<snapshot_seq>, 2, '快照读回 snapshot_seq';
ok $server.read('devA')<has_snapshot>, 'read 报告已有快照';

is $server.get-snapshot('devB'), Nil, '无快照返回 Nil';

throws-like {
    $server.put-snapshot('devA', %(origin => 'devA'))
}, X::Rakuish::Sync, '快照缺少 snapshot_seq 被拒绝';

throws-like {
    $server.put-snapshot('devA', %(origin => 'devB', snapshot_seq => 1))
}, X::Rakuish::Sync, '快照 origin 不一致被拒绝';

# ---------------------------------------------------------- 压缩
my %c1 = $server.compact('devA', 1);
is %c1<compacted_through>, 1, 'compact 推进 compacted_through';
is $server.last-seq('devA'), 3, 'compact 不改变 last_seq';

my %r5 = $server.read('devA');
is %r5<ops>.map({ .<seq> }).List, (2, 3), '截断后只返回 seq > 1';
is %r5<compacted_through>, 1, '读取带 compacted_through';

my %c2 = $server.compact('devA', 3);
is %c2<compacted_through>, 3, '可截断到 last_seq';
is $server.read('devA')<ops>.elems, 0, '截断后日志为空';
is $server.read('devA')<last_seq>, 3, '截断后 last_seq 仍为 3';

my %c3 = $server.compact('devA', 2);
is %c3<compacted_through>, 3, 'compacted_through 单调不回退';

throws-like { $server.compact('devA', 4) }, X::Rakuish::Sync,
    'upto 超过 last_seq 被拒绝';

# ---------------------------------------------------------- 路由错误
my %e1 = $server.handle('GET', '/nope');
is %e1<status>, 404, '未知路径 404';

my %e2 = $server.handle('DELETE', '/log/devA');
is %e2<status>, 405, '不支持的方法 405';

my %e3 = $server.handle('POST', '/log/devA', %(), 'not-json');
is %e3<status>, 400, '非法 JSON 请求体 400';

my %e4 = $server.handle('POST', '/log/devA', %(), '{}');
is %e4<status>, 200, '空 ops 批次按登记处理';

my %e5 = $server.handle('POST', '/snapshot/devA', %(), '{"x":1}');
is %e5<status>, 400, '缺少 snapshot_seq 的快照 400';

# ---------------------------------------------------------- URI 编码
is Rakuish::Sync::Relay::uri-encode('设备A'), '%E8%AE%BE%E5%A4%87A',
    '中文 origin 百分号编码';
is Rakuish::Sync::Relay::uri-decode('%E8%AE%BE%E5%A4%87A'), '设备A',
    '百分号解码还原';
is Rakuish::Sync::Relay::uri-decode('a%2Fb'), 'a/b', '斜杠编码可还原';

# ---------------------------------------------------------- HTTP 端到端
my $port = $server.start;
ok $port > 0, '后台服务返回实际端口';
ok $server.is-running, '服务处于运行状态';

my $client = Rakuish::Sync::Relay.new(:url("http://127.0.0.1:{$port}"));
my @zh = (fop('设备A', 1), fop('设备A', 2, 'body', '"b"'));
my %p1 = $client.push('设备A', @zh);
is %p1<appended>, 2, 'HTTP push 追加两条';

my %p2 = $client.pull('设备A');
is %p2<origin>, '设备A', 'HTTP pull 还原中文 origin';
is %p2<ops>.elems, 2, 'HTTP pull 返回两条';

my %p3 = $client.pull('设备A', :after(1));
is %p3<ops>.elems, 1, 'HTTP pull after 生效';

my @os = $client.origins;
ok @os.grep({ .<origin> eq '设备A' }).elems == 1, 'HTTP origins 含中文 origin';

my %hs = %(origin => '设备A', snapshot_seq => 2, cursors => %(), rows => ());
$client.put-snapshot('设备A', %hs);
is $client.get-snapshot('设备A')<snapshot_seq>, 2, 'HTTP 快照往返';

is $client.get-snapshot('设备B'), Nil, 'HTTP 无快照返回 Nil';

my %cc = $client.compact('设备A', 1);
is %cc<compacted_through>, 1, 'HTTP compact 生效';

$server.stop;
nok $server.is-running, 'stop 后服务停止';

throws-like {
    Rakuish::Sync::Relay.new(:url('ftp://example.com'))
}, X::Rakuish::Sync, '非 http 地址被拒绝';

done-testing;
