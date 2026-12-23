use v6.d;
use JSON::Fast;
use Rakuish::Backend;
use Rakuish::Eval;

# Datum 测试夹具：Rakuish 后端客户端序列（driver=backend）。
# 与 Datum 官方 t/fixtures/session/backend-client.raku 同源：Datum 只发 stdin JSONL
# 指令 {cmd:...}，fixture 调 Rakuish 公共 API 并回 {cmd, ok, ...}；不实现任何线协议。
my sub emit(%f) {
    $*OUT.say(to-json(%f, :!pretty));
    $*OUT.flush;
}

my Str $lib = (%*ENV<RAKUISH_LIB> // '').Str;
my IO::Path $home = (%*ENV<SESSION_BACKEND_HOME> // $*TMPDIR.add("datum-sess-backend-{$*PID}").Str).IO;
$home.mkdir(:parents) unless $home.d;
%*ENV<HOME> = $home.Str;
%*ENV<USERPROFILE> = $home.Str;
%*ENV<RAKUISH_NO_RC> = '1';
%*ENV<RAKUISH_NO_SNAPSHOT> = '1';
%*ENV<RAKUISH_NO_AUDIT> = '1';
%*ENV<RAKUISH_BACKEND_QUIET> = '1';
%*ENV<RAKUISH_BACKEND>:delete;
%*ENV<RAKUISH_BACKEND_SESSION>:delete;
%*ENV<RAKUISH_BACKEND_RUNTIME>:delete;

my IO::Path $rt = $home.add('backend.json');
my $broker;
my $bstarted;
my %rth;
my $c1;
my $c2;
my Str $sid1 = '';
my Str $berr = '';

my sub start-broker(--> Bool) {
    my Str $rk-root = $lib.IO.parent.Str;   # lib = <repo>/lib → 仓库根
    # 用官方 `rakuish backend serve` 子命令拉起 broker：参数独立传，绕开
    # Windows 上 `-e` 内嵌 JSON 的转义/路径问题。
    $broker = Proc::Async.new($*EXECUTABLE.Str, '-I', $lib, 'bin/rakuish', 'backend', 'serve',
        "--runtime={$rt.Str}", '--pool=1', '--session-ttl=10', '--max-sticky=2',
        :r, :w, :e, :cwd($rk-root));
    $broker.stdout.tap(-> $c { });
    $broker.stderr.tap(-> $c { $berr ~= ($c ~~ Blob ?? $c.decode('utf-8', :replacement) !! $c.Str) });
    $bstarted = $broker.start;
    my $dl = now + 40;
    loop {
        if $rt.e {
            my $h = try { from-json($rt.slurp(:enc('utf-8'))) };
            if $h ~~ Hash && ($h<port> // 0).Int > 0 {
                %rth = $h.Hash;
                last if Rakuish::Backend::ping-runtime(%rth);
            }
        }
        last if now >= $dl;
        sleep 0.1;
    }
    my Bool $ok = %rth.elems > 0 && (%rth<port> // 0).Int > 0;
    unless $ok {
        try { $broker.kill } if $broker.defined;
    }
    $ok;
}

my sub mk-client(Str $session = '') {
    Rakuish::Eval::Client.new(:lib($lib.IO), backend => True,
        backend-host => '127.0.0.1',
        backend-port => (%rth<port>).Int,
        backend-token => (%rth<token> // '').Str,
        backend-session => $session);
}

my sub stop-broker() {
    try { $c1.shutdown } if $c1.defined;
    try { $c2.shutdown } if $c2.defined;
    try { $broker.kill } if $broker.defined;
    try { await Promise.anyof($bstarted, Promise.in(2e0)) } if $bstarted.defined;
}
END { stop-broker() }

for $*IN.lines -> $line {
    my Str $s = $line.trim;
    next unless $s.chars;
    my $req = try { from-json($s) };
    unless $req ~~ Hash {
        emit %( ok => False, error => 'request must be JSON object' );
        next;
    }
    my Str $cmd = ($req<cmd> // '').Str;
    if $cmd eq 'start' {
        my Bool $ok = start-broker();
        emit %( cmd => 'start', ok => $ok, runtime => $ok, port => (%rth<port> // 0).Int,
                err_tail => ($berr.chars > 300 ?? $berr.substr(*-300) !! $berr) );
    }
    elsif $cmd eq 'connect' {
        $c1 = mk-client();
        $c1.start;
        $sid1 = $c1.lease-id.Str;
        emit %( cmd => 'connect', ok => ($sid1.chars > 0), sid => $sid1 );
    }
    elsif $cmd eq 'eval' {
        my Str $code = ($req<code> // '').Str;
        my $cl = $c2.defined ?? $c2 !! $c1;
        my $ok = True;
        my Str $err = '';
        my $r = %();
        try {
            $r = $cl.eval($code, :config(%()));
            CATCH { default { $ok = False; $err = .message } }
        }
        emit %( cmd => 'eval', ok => $ok, code => $code,
                text => ($r<text> // '').Str, err => (($r<err> // $err) // '').Str );
    }
    elsif $cmd eq 'detach' {
        $c1.detach;
        sleep 0.3;
        emit %( cmd => 'detach', ok => True, sid => $sid1 );
    }
    elsif $cmd eq 'reconnect' {
        my Str $sid = ($req<sid> // $sid1).Str;
        $c2 = mk-client($sid);
        $c2.start;
        sleep 0.5;
        emit %( cmd => 'reconnect', ok => True, sid => $c2.lease-id.Str, same => ($c2.lease-id.Str eq $sid) );
    }
    elsif $cmd eq 'stats' {
        my %st = Rakuish::Backend::query-stats(%rth);
        my @leases = @(%st<leases> // []).map({
            %( session => (.<session> // '').Str, busy => ?(.<busy> // False) )
        }).List;
        emit %( cmd => 'stats', ok => True, leases => @leases );
    }
    elsif $cmd eq 'shutdown' {
        my $target = $c2.defined ?? $c2 !! $c1;
        $target.shutdown;
        emit %( cmd => 'shutdown', ok => True, sid => ($c2.defined ?? $c2.lease-id.Str !! $sid1) );
    }
    elsif $cmd eq 'stop' {
        stop-broker();
        emit %( cmd => 'stop', ok => True );
        last;
    }
    else {
        emit %( cmd => $cmd, ok => False, error => 'unknown cmd' );
    }
}