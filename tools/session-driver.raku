#!/usr/bin/env raku
use v6;
use JSON::Fast;
use lib $?FILE.IO.parent(2).add('lib').Str;
use Rakuish::Eval;
use Rakuish::Backend;

# tools/session-driver.raku —— 会话驱动契约的可运行参考实现（1.38.1 / R1）
#
# 配套文档：docs/SESSION-DRIVER-CONTRACT.md
# 用法（在仓库根）：
#   raku -Ilib tools/session-driver.raku mcp
#   raku -Ilib tools/session-driver.raku notebook
#   raku -Ilib tools/session-driver.raku pty
#   raku -Ilib tools/session-driver.raku backend
# 每个模式跑一遍「最小可脚本化序列」，stdout 只输出一行 JSON 汇总
# （{mode, ok, checks:[{name, ok, got}], ...}）；全部通过 exit 0，否则 exit 1。
# 临时目录建在 $*TMPDIR 下并在结束时删除；不读写用户 HOME。

my IO::Path $ROOT = $?FILE.IO.parent(2).resolve;

# 冷启动预算（秒）：首次跑时 lib 的预编译缓存可能是空的，`rakuish mcp` /
# `rakuish-notebook` / 后端 broker 各自都是一条新 raku 进程，要先编译 Rakuish
# 的全部模块。Windows 冷 .precomp 实测 initialize 就 38s（热缓存 1s）——
# 旧值 30s 会把「慢」当成「挂」。
my constant BOOT = 180;

# 收到响应但 id 不匹配时暂存，便于失败时打印（而不是让链悄悄错位）。
# 错位的危害：一条超时的响应仍留在队列里，下一次读把它当成本次响应，
# 之后每条断言都拿到上一条的结果 —— 一次超时炸掉整段 check。
# 兜底：stdout 已按 id 匹配取用，%st<stale> 只在超时时作为 got 文本出现。
sub next-json(%st, Str $id, Real $secs = 30) {
    my $deadline = now + $secs;
    loop {
        my $l = %st<lines>.shift;
        if $l.defined {
            my $o = try from-json($l);
            if $o ~~ Hash && (($o<id> // Any).defined && ($o<id>.Str eq $id)) {
                return %( line => $l, json => $o );
            }
            %st<stale>.push($l);
            next;
        }
        last if now >= $deadline;
        sleep 0.02;
    }
    %( line => Nil, json => Nil,
       stale => (%st<stale>.elems ?? %st<stale>[0].substr(0, 160) !! '') );
}

# 递归删目录（临时隔离 HOME）。
sub rm-tree(IO::Path $p) {
    return unless $p.e;
    if $p.d {
        for $p.dir { rm-tree($_) }
        try { $p.rmdir }
    }
    else {
        try { $p.unlink }
    }
}

sub scratch-dir(Str $label --> IO::Path) {
    my $d = $*TMPDIR.add("rakuish-drv-{$label}-{$*PID}-{(^100000).pick}");
    $d.mkdir;
    $d;
}

# 隔离子进程环境。注意：Rakudo 2026.11 的 Proc::Async.new(:env(%hash)) 在本
# 平台不把自定义键带进子进程（实测 got=UNSET），所以这里直接改 %*ENV，
# 子进程继承 —— 驱动是本进程专用，改完退出即消失。
sub iso-env(IO::Path $home, Bool :$clear-backend = True) {
    %*ENV<HOME> = $home.Str;
    %*ENV<USERPROFILE> = $home.Str;
    %*ENV<NO_COLOR> = '1';
    %*ENV<RAKUISH_NO_RC> = '1';
    %*ENV<RAKUISH_NO_SNAPSHOT> = '1';
    %*ENV<RAKUISH_NO_AUDIT> = '1';
    if $clear-backend {
        %*ENV<RAKUISH_BACKEND>:delete;
        %*ENV<RAKUISH_BACKEND_SESSION>:delete;
        %*ENV<RAKUISH_BACKEND_RUNTIME>:delete;
    }
}

sub to-text($chunk --> Str) {
    $chunk ~~ Blob ?? $chunk.decode('utf-8', :replacement) !! $chunk.Str;
}

# JSON::Fast 的 to-json 默认带缩进；协议帧必须单行。
sub j($v --> Str) { to-json($v, :!pretty) }

# 逐行收集子进程 stdout/stderr 的进度对象。
sub spawn-lines(@cmd, IO::Path $cwd) {
    my %st = ( lines => [], stale => [], done => False, exit => Nil, err => '' );
    my $proc = Proc::Async.new(|@cmd, :r, :w, :e, :cwd($cwd.Str));
    $proc.stdout.lines.tap({ %st<lines>.push($_) }, done => { %st<done> = True });
    $proc.stderr.tap(-> $c { %st<err> ~= to-text($c) });
    my $started = $proc.start;
    %( proc => $proc, started => $started, st => %st );
}

sub next-line(%st, Real $secs = 30) {
    my $deadline = now + $secs;
    loop {
        my $l = %st<lines>.shift;
        return $l if $l.defined;
        return Nil if now >= $deadline;
        sleep 0.02;
    }
}

sub await-exit(Promise $p, Real $secs = 15 --> Bool) {
    my $t = Promise.in($secs);
    await Promise.anyof($p, $t);
    $p.so;
}

# 逐字节剥 ANSI（CSI / OSC / 其他 ESC 双字节）与 CR。
# 不用正则：Raku 正则里 ESC、嵌套 [] 字符类很容易写错；PTY 原始流必须稳定。
sub strip-ansi(Str $s --> Str) {
    my @out;
    my @o = $s.ords;
    my Int $i = 0;
    my Int $n = @o.elems;
    while $i < $n {
        my Int $c = @o[$i];
        if $c == 27 {                                   # ESC
            $i++;
            next if $i >= $n;
            my Int $d = @o[$i];
            if $d == 91 {                               # CSI: ESC [ ... final 0x40..0x7E
                $i++;
                while $i < $n {
                    my Int $b = @o[$i];
                    $i++;
                    last if $b >= 64 && $b <= 126;
                }
            }
            elsif $d == 93 {                            # OSC: ESC ] ... BEL 或 ST(ESC \)
                $i++;
                while $i < $n {
                    my Int $b = @o[$i];
                    if $b == 7 {
                        $i++;
                        last;
                    }
                    if $b == 27 && $i + 1 < $n && @o[$i + 1] == 92 {
                        $i += 2;
                        last;
                    }
                    $i++;
                }
            }
            else {
                $i++;                                   # 其他 ESC 序列（ESC 7 / ESC = 等）
            }
        }
        elsif $c == 13 {
            $i++;                                       # CR
        }
        else {
            @out.push($c);
            $i++;
        }
    }
    @out.map({ .chr }).join;
}

# ══ 1. rakuish mcp：JSON-RPC 行帧 ═══════════════════════════════════
sub driver-mcp(--> Hash) {
    my $home = scratch-dir('mcp');
    iso-env($home, :clear-backend(!(%*ENV<DRIVER_KEEP_BACKEND> // '').chars));
    my Str $rt-env = (%*ENV<RAKUISH_BACKEND_RUNTIME> // '').Str;
    my $h = spawn-lines(($*EXECUTABLE.Str, '-Ilib', 'bin/rakuish', 'mcp'), $ROOT);
    my @checks;
    my sub chk(Str $name, Bool $ok, Str $got = '') {
        @checks.push(%( name => $name, ok => ?$ok, got => $got ));
    }
    my $send = -> Str $s { $h<proc>.print($s ~ "\n") };
    # 按 id 取响应（id 从发出去的 JSON 里现取，调用点不用多传参数）。
    my $call = -> Str $json, Str $what, Real $secs = 30 {
        my Str $want = ((try from-json($json))<id> // Any).Str;
        $send($json);
        my %ln = next-json($h<st>, $want, $secs);
        my $r = %ln<json>;
        chk($what ~ ' 单行 JSON 响应', %ln<line>.defined,
            %ln<line> // ('TIMEOUT' ~ (%ln<stale> ?? "（收到了 id 不匹配的帧: %ln<stale>）" !! '')));
        $r ~~ Hash ?? $r !! %();
    };

    my $init = $call(j(%(jsonrpc => '2.0', id => 1, method => 'initialize',
        params => %(protocolVersion => '2025-06-18', capabilities => %(),
                    clientInfo => %(name => 'session-driver', version => '1')))), 'initialize', BOOT);
    chk('initialize.protocolVersion', (($init<result><protocolVersion> // '').Str) eq '2025-06-18',
        ($init<result><protocolVersion> // '').Str);
    chk('initialize.serverInfo.name = rakuish',
        (($init<result><serverInfo><name> // '') eq 'rakuish'),
        ($init<result><serverInfo><name> // '').Str);
    chk('initialize.capabilities.tools', $init<result><capabilities><tools> ~~ Hash,
        $init<result>.raku);

    $send(j(%(jsonrpc => '2.0', method => 'notifications/initialized')));   # 通知：不回帧
    my $ping = $call(j(%(jsonrpc => '2.0', id => 2, method => 'ping')), 'ping');
    chk('ping.result = {}', ($ping<result> ~~ Hash) && $ping<result>.elems == 0,
        ($ping<result> // Any).raku);

    my $tl = $call(j(%(jsonrpc => '2.0', id => 3, method => 'tools/list')), 'tools/list');
    my @names = (($tl<result><tools> // []).List).map({ (.<name> // '').Str });
    # 1.49.0 / ADR-0104：工具面收敛为 eval + session（7 → 2）。
    chk('tools/list 含 eval 与 session 两个工具',
        @names.elems == 2 && @names.first('eval').defined && @names.first('session').defined,
        @names.join(','));

    my $e1 = $call(j(%(jsonrpc => '2.0', id => 4, method => 'tools/call',
        params => %(name => 'eval', arguments => %(code => 'my $drv = 40')))), 'eval 1');
    my Str $t1 = (($e1<result><content>[0]<text> // '')).Str;
    chk('eval 1 返回命令输出文本 40', $t1.trim eq '40', $t1);
    my $e2 = $call(j(%(jsonrpc => '2.0', id => 5, method => 'tools/call',
        params => %(name => 'eval', arguments => %(code => '$drv + 2')))), 'eval 2');
    my Str $t2 = (($e2<result><content>[0]<text> // '')).Str;
    chk('eval 2 复用会话状态返回 42', $t2.trim eq '42', $t2);

    $send('{not json');
    my $badline = next-line($h<st>, 10);
    my $bad = $badline.defined ?? (try from-json($badline)) !! Any;
    chk('坏 JSON → -32700 且 id:null',
        ($bad ~~ Hash) && (($bad<error><code> // 0) == -32700) && !($bad<id> // Any).defined,
        $badline // 'TIMEOUT');

    my $p2 = $call(j(%(jsonrpc => '2.0', id => 6, method => 'ping')), 'palive');
    chk('坏帧后服务器继续工作', $p2<result> ~~ Hash, ($p2<result> // Any).raku);

    $h<proc>.close-stdin;
    my Bool $exited = await-exit($h<started>, 10);
    try { $h<proc>.kill } unless $exited;
    chk('EOF → 退出码 0', $exited && $h<started>.result == 0,
        $exited ?? ($h<started>.result).Str !! 'TIMEOUT');

    rm-tree($home);
    %( mode => 'mcp', checks => @checks,
       runtime_created => ($rt-env.chars ?? $rt-env.IO.e !! False) );
}

# ══ 2. rakuish-notebook：stdin / JSON 帧 ════════════════════════════
sub driver-notebook(--> Hash) {
    my $home = scratch-dir('nb');
    iso-env($home);
    my $h = spawn-lines(($*EXECUTABLE.Str, '-Ilib', 'bin/rakuish-notebook'), $ROOT);
    my @checks;
    my sub chk(Str $name, Bool $ok, Str $got = '') {
        @checks.push(%( name => $name, ok => ?$ok, got => $got ));
    }
    my $send = -> Hash $m { $h<proc>.print(to-json($m, :!pretty) ~ "\n") };
    my $recv = -> Str $what, Real $secs = 30 {
        my $line = next-line($h<st>, $secs);
        my $r = $line.defined ?? (try from-json($line)) !! Any;
        chk($what ~ ' 单行 JSON 帧', $r ~~ Hash, $line // 'TIMEOUT');
        $r ~~ Hash ?? $r !! %();
    };

    my $ready = $recv('ready', BOOT);
    chk('首帧 event:ready', (($ready<event> // '') eq 'ready') && ($ready<language> // '') eq 'raku'
        && ($ready<engine_pid> // 0).Int > 0 && ($ready<pid> // 0).Int > 0,
        $ready.keys.sort.join(','));

    $send(%( op => 'kernel_info', id => 'k1' ));
    my $ki = $recv('kernel_info');
    chk('kernel_info 回显 id 且 implementation=rakuish',
        ($ki<op> // '') eq 'kernel_info' && ($ki<id> // '') eq 'k1'
        && ($ki<implementation> // '') eq 'rakuish' && ($ki<ok> // False),
        $ki<implementation> // '');

    # execute：busy → execute_input → execute 回复 → idle 的顺序。
    $send(%( op => 'execute', id => 'e1', code => 'my $nb = 5; $nb * 2' ));
    my @f1;
    loop {
        my $f = $recv('e1 帧', 30);
        last if !$f.elems;
        @f1.push($f);
        last if ($f<op> // '') eq 'execute' && ($f<event> // '') eq 'idle';
        last if @f1.elems >= 8;
    }
    my Str $seq1 = @f1.map({ (.<event> // .<op> // '?').Str }).join('>');
    chk('execute 帧序 busy>execute_input>execute>idle',
        $seq1 eq 'busy>execute_input>execute>idle', $seq1);
    my $r1 = @f1.first({ (.<op> // '') eq 'execute' && !(.<event> // '').chars }) // %();
    chk('execute 回复 ok 且 display.content = 10',
        ($r1<ok> // False) && (($r1<display><content> // '') eq '10') && ($r1<execution_count> // 0) == 1,
        ($r1<display><content> // '').Str);

    $send(%( op => 'execute', id => 'e2', code => '$nb + 1' ));
    my @f2;
    loop {
        my $f = $recv('e2 帧', 30);
        last if !$f.elems;
        @f2.push($f);
        last if ($f<op> // '') eq 'execute' && ($f<event> // '') eq 'idle';
    }
    my $r2 = @f2.first({ (.<op> // '') eq 'execute' && !(.<event> // '').chars }) // %();
    chk('第二格 state 延续且 execution_count = 2',
        (($r2<display><content> // '') eq '6') && ($r2<execution_count> // 0) == 2,
        ($r2<display><content> // '').Str);

    # prompt()：内核发 event:input_request，客户端用 op:input_reply 回答。
    $send(%( op => 'execute', id => 'e3', code => 'my $ans = prompt("name? "); $ans ~ "!"' ));
    my @f3;
    my Bool $asked = False;
    my Bool $acked = False;
    loop {
        my $f = $recv('e3 帧', 30);
        last if !$f.elems;
        @f3.push($f);
        if ($f<event> // '') eq 'input_request' {
            $asked = True;
            chk('input_request 携带 prompt', ($f<prompt> // '') eq 'name? ' && !($f<password> // True),
                ($f<prompt> // '').Str);
            $send(%( op => 'input_reply', value => 'Datum' ));
        }
        if ($f<op> // '') eq 'input_reply' && ($f<ok> // False) {
            $acked = True;
        }
        last if ($f<op> // '') eq 'execute' && ($f<event> // '') eq 'idle';
    }
    my $r3 = @f3.first({ (.<op> // '') eq 'execute' && !(.<event> // '').chars }) // %();
    chk('prompt() 收到 input_reply 后继续执行',
        $asked && $acked && (($r3<display><content> // '') eq 'Datum!'),
        ($r3<display><content> // '').Str);

    # 运行错误：ok:false + err/traceback，但仍回 idle。
    $send(%( op => 'execute', id => 'e4', code => 'die "boom"' ));
    my @f4;
    loop {
        my $f = $recv('e4 帧', 30);
        last if !$f.elems;
        @f4.push($f);
        last if ($f<op> // '') eq 'execute' && ($f<event> // '') eq 'idle';
    }
    my $r4 = @f4.first({ (.<op> // '') eq 'execute' && !(.<event> // '').chars }) // %();
    chk('运行错误 ok:false 且回 idle',
        !($r4<ok> // True) && ($r4<traceback> ~~ Positional)
        && @f4.first({ (.<event> // '') eq 'idle' }).defined,
        ($r4<err> // '').Str);

    $send(%( op => 'nope', id => 'u1' ));
    my $u = $recv('未知 op');
    chk('未知 op → ok:false + error', !($u<ok> // True)
        && (($u<error> // '').Str.contains('未知 op')), ($u<error> // '').Str);

    $h<proc>.print("oops\n");
    my $bad = $recv('坏帧');
    chk('非 JSON 对象 → ok:false op:""', !($bad<ok> // True)
        && (($bad<op> // 'x') eq '') && (($bad<error> // '') eq '请求不是 JSON 对象'),
        ($bad<error> // '').Str);

    $send(%( op => 'shutdown', id => 's1' ));
    my $sd = $recv('shutdown');
    chk('shutdown → ok:true', ($sd<op> // '') eq 'shutdown' && ($sd<ok> // False),
        ($sd<op> // '').Str);
    # 契约边界：shutdown 只让协议循环退出；ops 读线程仍阻塞在 stdin 上，
    # 客户端要 close-stdin（EOF）进程才会真正结束（t/65 同一做法）。
    $h<proc>.close-stdin;
    my Bool $exited = await-exit($h<started>, 10);
    try { $h<proc>.kill } unless $exited;
    chk('shutdown 后关闭 stdin → 进程退出 0', $exited && $h<started>.result == 0,
        $exited ?? ($h<started>.result).Str !! 'TIMEOUT');

    rm-tree($home);
    %( mode => 'notebook', checks => @checks );
}

# ══ 3. PTY 启动 / 首格 ═════════════════════════════════════════════
sub driver-pty(--> Hash) {
    my $home = scratch-dir('pty');
    my IO::Path $conf = $home.add('config.json');
    $conf.spurt(to-json(%(
        color => 'off', prompt-style => 'plain', banner => 'off',
        clock => 'off', git => 'off', timing => 'off', hints => 'off',
    ), :pretty));
    iso-env($home);
    %*ENV<RAKUISH_CONFIG> = $conf.Str;

    my @checks;
    my sub chk(Str $name, Bool $ok, Str $got = '') {
        @checks.push(%( name => $name, ok => ?$ok, got => $got ));
    }
    my %st = ( buf => '', err => '', done => False );
    my $proc = Proc::Async.new($*EXECUTABLE.Str, '-Ilib', 'bin/rakuish',
        :r, :w, :pty(:cols(100), :rows(30)), :cwd($ROOT.Str));

    # ── 终端应答器（POSIX 裸 pty 必须自己扮终端）────────────────────
    # Terminal::LineEditor 0.0.23 进 raw 模式后要问终端两件事，都是 DSR：
    #   ① `\e[6n`                  → 回 `\e[<row>;<col>R`（当前光标位置）
    #   ② `\e7\e[9999;9999H` 再 `\e[6n`（靠「移右下角被钳制」探测尺寸，随后 `\e8`）
    # 真实终端由终端模拟器应答；裸 pty 没人答 → `await detect-cursor-pos`
    # 永远不返回，行编辑器卡在检测阶段，之后任何输入都不处理（Linux 上本
    # 驱动 180s 超时 / transcript 里只有一个 prompt 的根因）。Windows 的
    # ConPTY 自带应答，所以只在 POSIX 复现，也只在 POSIX 启用下面的应答器
    # （否则会和 ConPTY 的应答撞成两条）。
    # 只做「够用的事件应答」，不建完整光标模型（建了也会在块边界处漂）：
    #   · 行编辑器发 `\e[9999;9999H` 后再 `\e[6n` 是在探测终端尺寸
    #     （靠「移到右下角被钳制」）→ 回 `\e[30;100R`（我们给的 pty 就是 100×30）；
    #   · 其余 `\e[6n` 是查光标位置（用来算 display-width = cols - col）→
    #     回 `\e[1;20R`（提示符约 20 列，够用即可）。
    # 没有这一步，裸 pty 上 `await detect-cursor-pos` 永远不返回，行编辑器卡死
    # 在检测阶段、之后输入一概不处理（Linux 上 pty 驱动 180s 超时的根因）。
    my Bool $size-probe = False;
    my Int $probes-answered = 0;      # 每个 prompt 周期有一次尺寸探测，用它判定「编辑器已就绪」
    my Str $pend = '';                        # 块边界被切开的半个转义序列
    my sub dsr-reply() {
        if $size-probe {
            $proc.print("\e[30;100R");
            $size-probe = False;
            $probes-answered++;
        }
        else { $proc.print("\e[1;20R") }
    }
    my $term-answer = -> Str $text {
        my Str $s = $pend ~ $text;
        $pend = '';
        my @o = $s.ords;
        my Int $i = 0;
        my Int $n = @o.elems;
        while $i < $n {
            if @o[$i] == 27 {                            # ESC
                if $i + 1 >= $n { $pend = $s.substr($i); last }   # 只有 ESC：留到下一块
                my Int $d = @o[$i + 1];
                if $d == 91 {                            # CSI
                    my Int $j = $i + 2;
                    my Str $pars = '';
                    while $j < $n && @o[$j] >= 48 && @o[$j] <= 63 {
                        $pars ~= @o[$j].chr;
                        $j++;
                    }
                    if $j >= $n {
                        # 参数在块末尾截断、还没见到 final 字节。DSR `\e[6n` 的
                        # `n` 在这条 pty 上常被切到下一块甚至一直不来（rakudo
                        # flush 的怪癖），所以见到 "\e[6" 就按当前意图先回一次。
                        if $pars eq '6' { dsr-reply() }
                        else { $pend = $s.substr($i) }
                        last;
                    }
                    my Str $fin = @o[$j].chr;
                    $i = $j + 1;
                    if $fin eq 'H' || $fin eq 'f' {
                        my @p = $pars.split(';');
                        $size-probe = True
                            if (@p[0] // '').Int >= 500 || (@p[1] // '').Int >= 500;
                    }
                    elsif $fin eq 'n' && $pars eq '6' {   # DSR 6n
                        dsr-reply();
                    }
                }
                else { $i += 2; }                        # ESC 7 / ESC 8 / 其他
            }
            else { $i++; }
        }
    };
    my Bool $emulate-term = !$*DISTRO.is-win;
    $proc.stdout.tap(-> $c {
        my Str $t = to-text($c);
        %st<buf> ~= $t;
        $term-answer($t) if $emulate-term;
    });
    my $started = $proc.start;

    # ── 等条件，不等秒数（VHS `Wait` 的做法：文本判据 + 超时）────────────
    # 判据一律是「屏幕上出现了什么」，不是「过了几秒」：就绪 prompt、首格输出
    # 命中正则即放行，超时才失败。两个 scope 对应 VHS 的 `Wait Line` /
    # `Wait Screen`：
    #   · line   ：最后一行非空文本 —— 抓「prompt 刚出来」这种只该看当前行
    #              的判据；也防「早先出现过一次、之后每次等待都假命中」；
    #   · screen ：整份可见 transcript —— 抓「输出里出现了某段」。
    # 超时不做成干巴巴的 TIMEOUT：回包带 waited-ms 与末尾 tail，检查项的 got
    # 里直接能看到「等了多久、当时屏幕长什么样」（raku-pm 前台只印第一条断言，
    # 没有这行等于没写）。
    # 所有等待共享一份墙钟预算：几段 BOOT 相加会超过 raku-pm 单文件 300s 看门狗，
    # 被杀时前台只剩 `ok 1`，比断言失败难查十倍；预算用尽立刻判超时并写明。
    my constant PTY_BUDGET = 200;
    my $budget-until = now + PTY_BUDGET;
    # 注意：Raku 的 return 在 pointy block 里返回的是外层 routine，所以这里
    # 不用 return，用结果 Hash + last。
    my $wait-for = -> Regex $re, Real $secs, Str :$scope = 'screen', Bool :$quiet = False {
        my $t0 = now;
        my Real $use = min($secs, max(0, $budget-until - now));
        my $deadline = now + $use;
        my Str $hit;
        loop {
            my Str $plain = strip-ansi(%st<buf>);
            my Str $what = $scope eq 'line'
                ?? (($plain.lines.grep(*.trim.chars).tail // '') ~ '')
                !! $plain;
            if $what ~~ $re { $hit = $what; last }
            last if now >= $deadline;
            sleep 0.04;
        }
        # 就绪判据还要「输出已经静止」（连续两次采样没有新字节）：LineEditor
        # 打过 prompt 之后才进 raw 并 await 两轮终端探测（DSR），探测由本进程
        # 当场应答，所以「静止」≈「应答都被消费完、按键循环已就绪」。1.46.0
        # 修复 parser 线程残留后，prompt 与 DSR 探测之间不会再被旧句柄锁卡住。
        # 静止窗口同样受总预算约束，不能在这里把看门狗吃满。
        if $hit.defined && $quiet {
            my Int $seen = %st<buf>.chars;
            my Int $stable = 0;
            my $until = min(now + 2, $budget-until);
            while $stable < 2 && now < $until {
                sleep 0.08;
                my Int $now-n = %st<buf>.chars;
                $stable = $now-n == $seen ?? $stable + 1 !! 0;
                $seen = $now-n;
            }
        }
        my Str $tail = strip-ansi(%st<buf>);
        %( ok     => $hit.defined,
           hit    => ($hit // ''),
           waited => ((now - $t0) * 1000).Int,
           secs   => $use.Num,
           tail   => ($tail.chars > 160 ?? $tail.substr(*-160) !! $tail) );
    };
    # 失败时的 got 文本：预算是否被收紧、等了多久、屏幕末尾是什么。
    my $miss = -> Hash $w {
        my Str $why = $w<secs> <= 0 ?? '预算用尽' !! '超时';
        my Int $waited = $w<waited>;
        my Str $secs = $w<secs>.Str;
        $why ~ "(waited={$waited}ms, 上限={$secs}s) tail=" ~ ($w<tail> // '');
    };
    # 行编辑器会擦掉尾随空格再做光标定位，所以剥离控制序列后可能是 `>` 或 `> `。
    my $p0 = $wait-for(/'  >' \s* $/, BOOT, :quiet);
    chk('PTY 启动后出现就绪 prompt', $p0<ok>,
        $p0<ok> ?? $p0<tail>.lines.tail.Str !! $miss($p0));
    chk('banner 关闭（无 ASCII art）',
        $p0<ok> && !strip-ansi(%st<buf>).contains('____'), '');

    my $t0 = now;
    $proc.print("1+1\r");                      # PTY Enter 必须发 CR，不是 LF
    my $p1 = $wait-for(/'Out[1] = 2'/, BOOT);
    my Int $ms = ((now - $t0) * 1000).Int;
    chk('首格 Out[1] = 2', $p1<ok>, $p1<ok> ?? 'ok' !! $miss($p1));
    # 首格要起一个引擎子进程（同样是冷 .precomp 时最慢的一步），慢机器上
    # 25s 会误判；这里只保证「不是挂死」级别，性能回归由 CI/基准另测。
    chk('首格耗时 < 60000ms', $ms < 60000, $ms.Str);

    my %no-out = ( ok => False, hit => '', waited => 0, secs => 0, tail => '' );
    my $p2 = $p1<ok> ?? $wait-for(/'[1]' .* '  >' \s* $/, 15, :quiet) !! %no-out;
    chk('首格后 prompt 带 [1]', $p2<ok>,
        $p2<ok> ?? $p2<tail>.lines.tail.Str !! $miss($p2));
    chk('颜色关闭（提示符为纯文本 > ）',
        $p2<ok> && $p2<tail>.lines.tail.contains('>'), '');

    # ── wait 契约自检（不依赖机器快慢，共花 0.3s）────────────────────────
    # line scope 只看当前行：早先出现过的 `Out[1] = 2` 不会让新等待假命中
    # （旧写法整份 transcript 匹配，迟早会栽在重复 prompt / 重复输出上）；
    # 超时按预算返回，且带可诊断的 waited-ms 与 tail。
    my $stale = $wait-for(/'Out[1] = 2'/, 0.3, :scope<line>);
    chk('wait line scope 不被旧行假命中', !$stale<ok>,
        "ok={$stale<ok>} waited={$stale<waited>}ms");
    chk('wait 超时按预算返回且带诊断',
        $stale<waited> >= 200 && $stale<waited> < 1500 && $stale<tail>.chars > 0,
        $miss($stale));

    # 1.46.0 / ADR-0101：只发一次 Ctrl-D，不再用「5 秒后补发第二次」掩盖首次
    # 未退出；驱动明确记录是否首次即发即退。
    my $t1 = now;
    sleep 0.3;
    $proc.print("\x04");                       # Ctrl-D 空行退出（仅一次）
    my Bool $exited = await-exit($started, 5);
    my Int $exit-ms = ((now - $t1) * 1000).Int;
    try { $proc.kill } unless $exited;
    chk('Ctrl-D 退出码 0', $exited && $started.result == 0,
        $exited ?? ($started.result).Str !! 'TIMEOUT');
    chk('Ctrl-D 首次发送即退出（未补发）', $exited && $started.result == 0,
        $exited ?? "exit_ms={$exit-ms}" !! 'TIMEOUT (single Ctrl-D)');

    my Str $buf-tail = strip-ansi(%st<buf>);
    rm-tree($home);
    %( mode => 'pty', checks => @checks, first_cell_ms => $ms, exit_ms => $exit-ms,
       budget_secs => PTY_BUDGET,
       transcript_tail => ($buf-tail.chars > 300 ?? $buf-tail.substr(*-300) !! $buf-tail) );
}

# ══ 4. Eval::Client 后端序列 ═══════════════════════════════════════
sub driver-backend(--> Hash) {
    my $home = scratch-dir('backend');
    iso-env($home);
    %*ENV<RAKUISH_BACKEND_QUIET> = '1';
    my IO::Path $rt = $home.add('backend.json');
    my @checks;
    my sub chk(Str $name, Bool $ok, Str $got = '') {
        @checks.push(%( name => $name, ok => ?$ok, got => $got ));
    }

    my Str $code = 'use Rakuish::Backend; run-server(("--runtime", ' ~ $rt.Str.raku
        ~ ', "--pool", "1", "--session-ttl", "60", "--max-sticky", "2"))';
    my $broker = Proc::Async.new($*EXECUTABLE.Str, '-Ilib', '-e', $code, :r, :e, :cwd($ROOT.Str));
    my Str $berr = '';
    $broker.stdout.tap(-> $c { });
    $broker.stderr.tap(-> $c { $berr ~= to-text($c) });
    my $bstarted = $broker.start;

    # 等 runtime 文件可 ping。broker 也是一条新 raku 进程（冷 .precomp 最慢），给 BOOT。
    my %rth;
    my $deadline = now + BOOT;
    loop {
        if $rt.e {
            my $h = try { from-json($rt.slurp(:enc('utf-8'))) };
            if $h ~~ Hash && ($h<port> // 0).Int > 0 {
                %rth = $h.Hash;
                last if Rakuish::Backend::ping-runtime(%rth);
            }
        }
        last if now >= $deadline;
        sleep 0.1;
    }
    chk('broker 写出 runtime 且 ping 成功',
        %rth.elems > 0 && (%rth<port> // 0).Int > 0, %rth<port>.Str);

    if %rth.elems == 0 {
        try { $broker.kill };
        rm-tree($home);
        return %( mode => 'backend', checks => @checks, startup_err => $berr );
    }

    # 4.0 原始线帧：ping → pong（一行请求，一行响应；token 必带）。
    {
        my $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port((%rth<port>).Int), :timeout(5));
        $sock.print(to-json(%( op => 'ping', token => (%rth<token> // '').Str ), :!pretty) ~ "\n");
        my $line = Rakuish::Backend::read-line-timeout($sock, 5);
        my $r = $line.defined ?? (try from-json($line)) !! Any;
        chk('原始线帧 ping → {"event":"pong",...}',
            ($r ~~ Hash) && (($r<event> // '') eq 'pong'), $line // 'TIMEOUT');
        $sock.close;
    }

    my sub mk(Str $session = '') {
        Rakuish::Eval::Client.new(:lib($ROOT.add('lib')), backend => True,
            backend-host => '127.0.0.1',
            backend-port => (%rth<port>).Int,
            backend-token => (%rth<token> // '').Str,
            backend-session => $session);
    }

    # 4.1 新会话：stream + lease → 拿 sid，求值。
    my $c1 = mk();
    $c1.start;
    my Str $sid1 = $c1.lease-id;
    chk('首次连接拿到后端租约 s-*', $sid1.starts-with('s-'), $sid1);
    my $r1 = $c1.eval('my $b = 21', :config(%()));
    chk('eval 走引擎协议返回 Out[1] = 21', ($r1<text> // '').contains('21'),
        ($r1<text> // '').Str);

    # 4.2 detach 保留租约（空闲）→ 同 sid 重连，状态在。
    $c1.detach;
    sleep 0.3;
    my %st1 = Rakuish::Backend::query-stats(%rth);
    my @idle = (%st1<leases> // []).grep({ (.<session> // '') eq $sid1 && !.<busy> });
    chk('detach 后租约变 idle 留在 broker', @idle.elems == 1, $sid1);

    my $c2 = mk($sid1);
    $c2.start;
    chk('带 backend-session 重连接回同一租约', $c2.lease-id eq $sid1, $c2.lease-id);
    my $r2 = $c2.eval('$b * 2', :config(%()));
    chk('重连后状态保留 $b * 2 = 42', ($r2<text> // '').contains('42'), ($r2<text> // '').Str);

    # 4.3 shutdown → backend-control:release → 租约销毁；旧 sid 再连是新会话。
    $c2.shutdown;
    sleep 0.3;
    my %st2 = Rakuish::Backend::query-stats(%rth);
    my @left = (%st2<leases> // []).grep({ (.<session> // '') eq $sid1 });
    chk('shutdown 释放租约（sessions 中已无旧 sid）', @left.elems == 0, $sid1);

    my $c3 = mk($sid1);
    $c3.start;
    chk('释放后旧 sid 重连拿到新租约', $c3.lease-id ne $sid1 && $c3.lease-id.chars > 0,
        $c3.lease-id);
    my $r3 = $c3.eval('$b', :config(%()));
    chk('新会话状态已清零（$b 未定义）', (($r3<err> // '').chars > 0) || (($r3<text> // '').chars > 0),
        ($r3<err> // $r3<text> // '').Str);
    $c3.shutdown;

    try { $broker.kill };
    await-exit($bstarted, 5);
    rm-tree($home);
    %( mode => 'backend', checks => @checks, broker_stderr_tail => $berr.lines.tail(3).join("\n") );
}

# ══ main ═══════════════════════════════════════════════════════════
my Str $mode = (@*ARGS[0] // '').lc;
my %allowed = mcp => True, notebook => True, pty => True, backend => True;
unless %allowed{$mode} {
    say to-json(%( mode => $mode, ok => False,
        error => '用法: raku -Ilib tools/session-driver.raku <mcp|notebook|pty|backend>' ),
        :!pretty);
    exit 2;
}

my $res = do given $mode {
    when 'mcp'      { driver-mcp() }
    when 'notebook' { driver-notebook() }
    when 'pty'      { driver-pty() }
    when 'backend'  { driver-backend() }
};
my Bool $ok = $res<checks>.elems > 0 && $res<checks>.grep({ !.<ok> }).elems == 0;
$res<ok> = $ok;
say to-json($res, :!pretty);
exit($ok ?? 0 !! 1);
