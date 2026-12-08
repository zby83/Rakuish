#!/usr/bin/env raku
use lib 'lib';
use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sys;
use Rakuish::Data;
use Rakuish::Data::Table;
use Rakuish::Data::Net;
use Rakuish::DSL;

# t/111 —— 网络输入源（1.15.0）：URL → root 下临时文件 → 现有加载器。
# 全离线：本机 127.0.0.1 起一个最小 HTTP 服务，不依赖公网。

my IO::Path $base = $*TMPDIR.IO.add("rakuish-net-{$*PID}");
$base.mkdir;
my $srv;
my UInt $port;
my Bool $stop = False;
sub rmtree(IO::Path $d) {
    return unless $d.e || $d.l;
    unless $d.l {
        for (try { $d.dir } // ()) -> $c { rmtree($c) }
    }
    $d.d ?? (try $d.rmdir) !! (try $d.unlink);
}
END {
    %*ENV<RAKUISH_CONFIG>:delete;
    $stop = True;
    # Windows 上 close 不会唤醒阻塞中的 accept，用一个自连接把它踢醒。
    try { IO::Socket::INET.new(:host<127.0.0.1>, :port($port)).close } if $port;
    try { $srv.close } if $srv.defined;
    rmtree($base) if $base.e;
}

# ── 本机 HTTP 服务（阻塞 socket + 线程，不引入依赖）─────────────────

sub handle-conn($c) {
    my Str $req = '';
    loop {
        my $chunk = try { $c.recv(:bin) };
        last unless $chunk.defined && $chunk.elems;
        $req ~= $chunk.decode('latin1');
        last if $req.contains("\r\n\r\n");
    }
    my Str $line = ($req.lines.head // '');
    my Str $path = ($line.split(' ')[1] // '/');
    my Str $status = '200 OK';
    my Str $body = '';
    my %extra;

    given $path {
        when '/data.csv'   { $body = "name,size\na.txt,1\nb.txt,2\n" }
        when '/data.json'  { $body = '[{"a":1},{"a":2}]' }
        when '/missing'    { $status = '404 Not Found'; $body = 'nope' }
        when '/redirect'   { $status = '302 Found'; %extra<Location> = '/data.csv' }
        when '/loop'       { $status = '302 Found'; %extra<Location> = '/loop' }
        when '/slow'       { sleep 3; try { $c.close }; return }
        when '/big'        { $body = 'x' x 4096 }
        default            { $status = '404 Not Found'; $body = 'unknown' }
    }

    my Str $resp = "HTTP/1.1 {$status}\r\n"
        ~ "Content-Length: {$body.encode('utf-8').bytes}\r\n"
        ~ "Connection: close\r\n"
        ~ (%extra.keys.map({ "{$_}: {%extra{$_}}\r\n" }).join)
        ~ "\r\n" ~ $body;
    try { $c.print($resp) };
    try { $c.close };
}

sub start-server() {
    $srv = IO::Socket::INET.new(:listen, :localhost<127.0.0.1>, :localport(0));
    $port = $srv.localport;
    my $s = $srv;
    start {
        loop {
            last if $stop;
            my $c = try { $s.accept };
            last unless $c.defined;
            last if $stop;
            start { handle-conn($c) }
        }
    }
    $port;
}

start-server();

my IO::Path $cfg = $base.add('config.json');
sub write-config(%net) {
    $cfg.spurt(to-json({ net => %net }));
    %*ENV<RAKUISH_CONFIG> = ~$cfg;
}

sub attempt(&code) {
    my $out = Nil;
    { CATCH { default { $out = Nil } }; $out = code() }
    $out;
}
sub thrown(&code) {
    my $err;
    { CATCH { default { $err = $_ } }; code() }
    $err;
}

my $sys = Rakuish::Sys.new(:root($base), :cwd($base));
my Str $base-url = "http://127.0.0.1:{$port}";
my $tmpdir = $base.add('.rakuish-tmp');

write-config({
    hosts => ['127.0.0.1'], schemes => ['http'], 'allow-private' => True,
});

# 1. 双闸：没有 :allow-network 直接拒绝
my $e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/data.csv") });
ok $e ~~ X::Rakuish::Unsupported, '未 :allow-network 时抛 Unsupported';

# 2. CSV 正常解析（交给现有加载器）
my $t = Rakuish::Data::open-data($sys, "{$base-url}/data.csv", :allow-network);
is $t.rows.elems, 2, 'URL CSV 行数';
is $t.columns.List, ('name', 'size'), 'URL CSV 列';
is $t.column-type('size'), 'int', 'URL CSV 类型推断仍生效';
is $t.get('name').List, ('a.txt', 'b.txt'), 'URL CSV 内容';

# 3. 临时文件读完即删
ok !$tmpdir.e || !$tmpdir.dir.elems, '下载临时文件已删除';

# 4. :raw 返回原文
my Str $raw = Rakuish::Data::open-data($sys, "{$base-url}/data.csv",
                                       :allow-network, :raw);
like $raw, /'a.txt,1'/, ':raw 返回文本原文';

# 5. JSON 同样走原分流
my $jt = Rakuish::Data::open-data($sys, "{$base-url}/data.json", :allow-network);
is $jt.rows.elems, 2, 'URL JSON 行数';
is $jt.get('a').List, (1, 2), 'URL JSON 内容';

# 6. 404 → X::Rakuish::Net(kind=status)
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/missing", :allow-network) });
ok $e ~~ X::Rakuish::Net, '404 抛 X::Rakuish::Net';
is $e.kind, 'status', '404 的 kind 是 status';
ok !$tmpdir.e || !$tmpdir.dir.elems, '404 不留临时文件';

# 7. 302 跟随（每跳重新校验）
my $rt = Rakuish::Data::open-data($sys, "{$base-url}/redirect", :allow-network);
is $rt.rows.elems, 2, '302 跟随到 /data.csv';

# 8. 重定向环 → status
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/loop", :allow-network) });
ok $e ~~ X::Rakuish::Net && $e.kind eq 'status', '重定向超限抛 Net(status)';

# 9. 下载超限 → X::Rakuish::Limit
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/big",
                                       :allow-network, :max-bytes(16)) });
ok $e ~~ X::Rakuish::Limit, '超过 :max-bytes 抛 Limit';

# 10. 超时 → Net(timeout)
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/slow",
                                       :allow-network, :timeout-ms(300)) });
ok $e ~~ X::Rakuish::Net && $e.kind eq 'timeout', '超时抛 Net(timeout)';

# 11. 私有 / 回环地址默认拒绝
write-config({ hosts => ['127.0.0.1'], schemes => ['http'] });
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/data.csv", :allow-network) });
ok $e ~~ X::Rakuish::Net && $e.kind eq 'denied', '默认拒绝回环地址';

# 12. 主机白名单
write-config({ hosts => ['example.com'], schemes => ['http'],
               'allow-private' => True });
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/data.csv", :allow-network) });
ok $e ~~ X::Rakuish::Net && $e.kind eq 'denied', '主机不在 net.hosts 时拒绝';

# 13. 协议白名单默认只有 https
write-config({ hosts => ['127.0.0.1'], 'allow-private' => True });
$e = thrown({ Rakuish::Data::open-data($sys, "{$base-url}/data.csv", :allow-network) });
ok $e ~~ X::Rakuish::Net && $e.kind eq 'denied', 'net.schemes 默认只允许 https';

# 14. 本地路径行为不变
write-config({ hosts => [], schemes => ['http'] });
my IO::Path $local = $base.add('local.csv');
$local.spurt("k,v\np,7\n");
my $lt = Rakuish::Data::open-data($sys, 'local.csv');
is $lt.rows.elems, 1, '本地路径不受网络开关影响';
is $lt.get('v').List, (7,), '本地 CSV 类型不变';

# 15. stream(url) 复用同一套下载与解析
write-config({ hosts => ['127.0.0.1'], schemes => ['http'],
               'allow-private' => True });
Rakuish::DSL::bind-session($sys);
my $st = Rakuish::DSL::stream("{$base-url}/data.csv",
                              :format<csv>, :allow-network);
is $st.count, 2, 'stream(url) 行数';
is $st.first-row<name>, 'a.txt', 'stream(url) 首行内容';
ok !$tmpdir.e || !$tmpdir.dir.elems, 'stream(url) 也不留临时文件';

# 16. URL 识别
ok Rakuish::Data::Net::url-like('https://example.com/x.csv'), '识别 https URL';
ok Rakuish::Data::Net::url-like('HTTP://example.com'), '识别大写 http URL';
nok Rakuish::Data::Net::url-like('x.csv'), '普通路径不识别为 URL';

# 17. 审计打码：token 类查询参数的值不能出现在异常消息里
is Rakuish::Data::Net::mask-url('http://h/p?token=abc&x=1&API_KEY=zzz'),
   'http://h/p?token=***&x=1&API_KEY=***', 'mask-url 只打码 token 类参数';
is Rakuish::Data::Net::mask-url('http://h/p?q=1'), 'http://h/p?q=1',
   'mask-url 不改普通参数';
$e = thrown({ Rakuish::Data::open-data(
    $sys, "{$base-url}/missing?token=SECRET123&key=K456", :allow-network) });
ok $e ~~ X::Rakuish::Net, '带 token 的 404 仍抛 Net';
nok $e.message.contains('SECRET123'), '异常消息不含 token 值';
nok $e.message.contains('K456'), '异常消息不含 key 值';
like $e.message, /'token=***'/, '异常消息保留 token 参数名并打码';

# 18. 连接失败 → Net(io)（HTTP::Tiny 内部把异常折成 599，content 是 Blob）
$e = thrown({ Rakuish::Data::open-data(
    $sys, 'http://127.0.0.1:1/x.csv', :allow-network, :timeout-ms(3000)) });
ok $e ~~ X::Rakuish::Net && $e.kind eq 'io', '连接被拒抛 Net(io)';

done-testing;
