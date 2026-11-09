#!/usr/bin/env raku
use lib 'lib';
use JSON::Fast;
use Rakuish::NativeSocket;

# 74-json-server-tcp.t —— TCP JSON server 契约（REVIEW 2.1 / 2.2）
#
# 1) --host 必须真的决定 bind 地址；默认只绑 127.0.0.1
# 2) 非回环绑定必须 --allow-remote，且必须带 --token
# 3) UTF-8 中文往返不坏、大响应不被部分写截断
# 4) 认证发生在 ready 行之前：未认证连接拿不到任何执行入口
#
# NativeSocket 是 POSIX ABI（poll / int32 fd），Windows 上整文件 SKIP。
# 客户端也用 NativeSocket（同一字节层），因此断言的就是服务端真实收发的字节流。

if !Rakuish::NativeSocket::native-supported() {
    say "1..0 # SKIP tcp server needs POSIX: NativeSocket uses poll() and int32 fds";
    exit 0;
}

my $count = 0;
my @detail;
my @server-err;

sub check(Str $desc, Bool $ok, Str $extra = '') {
    $count++;
    say ($ok ?? "ok {$count} - " !! "not ok {$count} - ") ~ $desc;
    @detail.push("{$desc} [实际: {$extra}]") unless $ok;
}

# ── 非阻塞读一行：先查缓冲，再 poll，最后才阻塞 ──────────────────
sub recv-line(%c, Int $secs = 20 --> Str) {
    my $deadline = now + $secs;
    loop {
        return %c<rd>.read-line if %c<rd>.has-buffered-line;
        my Int $left = (($deadline - now) * 1000).Int;
        return '' if $left <= 0;
        return %c<rd>.read-line if native-can-read(%c<fd>, $left);
    }
}

sub recv-until(%c, &pred, Int $secs = 20 --> Str) {
    my $deadline = now + $secs;
    my Str $seen = '';
    loop {
        my Int $left = ($deadline - now).Int;
        last if $left <= 0;
        my Str $l = recv-line(%c, $left);
        last if $l eq '';
        $seen ~= $l ~ q{ | };
        return $l if pred($l);
    }
    return $seen.trim;
}

sub connect(Int $port --> Hash) {
    my int32 $fd = native-connect('127.0.0.1', $port);
    return %(:$fd, :rd(BufferedReader.new(:$fd)));
}

sub close-conn(%c) { native-close(%c<fd>) }

# 发请求并读到含该 id 的回包（中间可能夹 progress / event 行）
sub send-req(%c, Str $cmd, Str $id, Int $secs = 25 --> Str) {
    native-write-line(%c<fd>, to-json({ :$cmd, :$id }, :!pretty));
    return recv-until(%c, -> Str $l { $l.contains($id) }, $secs);
}

sub spawn-server(*@args --> Hash) {
    my $proc = Proc::Async.new($*EXECUTABLE, '-Ilib', 'rakuish-serve.raku', |@args);
    my $ch = Channel.new;
    $proc.stdout.lines.tap({ $ch.send($_) });
    $proc.stderr.lines.tap({ @server-err.push($_) });
    my $exit = $proc.start;              # 进程退出时才完成，不阻塞
    my Str $banner = '';
    my $bp = start { $banner = ($ch.receive // '').Str }
    await Promise.anyof($bp, Promise.in(30));
    return %(:$proc, :$exit, :$banner);
}

sub stop-server(%s) {
    %s<proc>.kill('TERM');
    try { await Promise.anyof(%s<exit>, Promise.in(10)) }
}

# ── A：默认 localhost → 只绑 127.0.0.1，中文与大响应正常 ────────────
my $port-a = 24100 + (^800).pick;
my %sa = spawn-server("--port={$port-a}", "--host=localhost", "--no-daemon");

check('server 打印 serve banner', %sa<banner>.contains('"serve"'), %sa<banner>.substr(0, 160));
check('banner 的绑定地址是 127.0.0.1', %sa<banner>.contains('127.0.0.1'), %sa<banner>.substr(0, 160));
check('banner 的 url 与实际绑定一致', %sa<banner>.contains("tcp://127.0.0.1:{$port-a}"), %sa<banner>.substr(0, 160));

my %ca = connect($port-a);
my Str $ready = recv-until(%ca, -> Str $l { $l.contains('ready') }, 20);
check('连接后收到 ready 行', $ready.contains('ready'), $ready.substr(0, 200));

my Str $resp-cn = send-req(%ca, '!echo 中文测试 Rakuish', 't1');
check('echo 中文能原样回来（读侧不再 int8.chr 崩）',
      $resp-cn.contains('中文测试 Rakuish'), $resp-cn.substr(0, 200));

# 大响应：3000 个汉字 ≈ 9000 字节，单次 write 写不完 ⇒ 必须走部分写循环
my Str $big = '中' x 3000;
my Str $resp-big = send-req(%ca, "!echo {$big}", 't2', 40);
check('大响应（9000 字节中文）不被截断',
      $resp-big.contains('中' x 200) && $resp-big.chars >= 3000, "chars={$resp-big.chars}");

close-conn(%ca);
stop-server(%sa);

# ── B：非回环绑定但没 --allow-remote → 必须拒绝启动 ─────────────────
my $port-b = 25100 + (^800).pick;
my %sb = spawn-server("--port={$port-b}", "--host=0.0.0.0", "--no-daemon");
check('0.0.0.0 无 --allow-remote 时拒绝启动',
      %sb<banner>.contains('allow-remote'), %sb<banner>.substr(0, 200));
try { await Promise.anyof(%sb<exit>, Promise.in(20)) }
check('拒绝启动的退出码是 2', (%sb<exit>.status ~~ Kept) && %sb<exit>.result == 2);

# ── C：非回环 + allow-remote 但没 token → 仍然拒绝 ──────────────────
my $port-c = 26100 + (^800).pick;
my %sc = spawn-server("--port={$port-c}", "--host=0.0.0.0", "--allow-remote", "--no-daemon");
check('allow-remote 但缺 --token 时拒绝启动',
      %sc<banner>.contains('--token'), %sc<banner>.substr(0, 200));

# ── D：token 模式下未认证连接拿不到 ready ──────────────────────────
my $port-d = 27100 + (^800).pick;
my %sd = spawn-server("--port={$port-d}", "--host=localhost", "--token=s3cret", "--no-daemon");
check('token 模式 banner 标注 auth=token', %sd<banner>.contains('"token"'), %sd<banner>.substr(0, 200));

my %cd = connect($port-d);
# 故意发错 token：必须被拒，且拒绝发生在 ready 之前
native-write-line(%cd<fd>, to-json({ token => 'wrong' }, :!pretty));
my Str $denied = recv-until(%cd, -> Str $l { $l.contains('unauthorized') || $l.contains('ready') }, 20);
check('无 token 的连接被拒绝（且没收到 ready）',
      $denied.contains('unauthorized') && !$denied.contains('ready'), $denied.substr(0, 200));
close-conn(%cd);

my %cd2 = connect($port-d);
native-write-line(%cd2<fd>, to-json({ token => 's3cret' }, :!pretty));
my Str $after-auth = recv-until(%cd2, -> Str $l { $l.contains('ready') || $l.contains('error') }, 20);
check('带正确 token 后收到 ready', $after-auth.contains('ready'), $after-auth.substr(0, 200));

my Str $resp-auth = send-req(%cd2, '!echo authed', 't3');
check('认证后可正常执行', $resp-auth.contains('authed'), $resp-auth.substr(0, 200));

close-conn(%cd2);
stop-server(%sd);

say "1..{$count}";
if @detail {
    note "失败明细:";

    note "  - {$_}" for @detail;
    note "server stderr: {$_}" for @server-err.head(10);
    exit 1;
}
exit 0;
