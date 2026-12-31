unit module Rakuish::Eval::Server;

# Rakuish::Eval::Server —— 引擎子进程的协议服务端（0.83.0 / ADR-0021）。
#
# 为什么要有这个进程：Rakudo 上 `EVAL` 跑在宿主进程里，用户代码可以
#   · `exit` —— 直接结束整个 REPL；
#   · 段错误（NativeCall 乱指针、深度递归）—— 进程带走；
#   · `while 1 { }` —— SIGINT 打不断（实测：MoarVM 不在纯表达式循环里
#     检查中断），宿主只能被外部杀掉。
# 三条都要求**引擎与前端不在同一个进程**：同进程多实例的 C ABI 方案试过
# （0.80 探针），缺 `:pty`、并发求值不稳定，所以走进程级隔离。
#
# 这不是 V-906 否掉的「持久求值器」：V-906 的适用域是**多客户端服务**，
# 常驻编译单元会让跨请求状态泄漏；这里是单用户会话，跨格状态正是产品特性。
#
# 协议：stdin / stdout 各一行一个 JSON 对象（父进程见 Rakuish::Eval::Client）。
#   → {"seq":1,"cmd":"eval","line":"1+1","color":false,"config":{...}}
#   ← {"seq":1,"event":"result","ok":true,...,"text":"Out[1] = 1",...}
# 用户代码的 stdout 由 Session 的 CapturingOut 捕获后放进 `out` 字段，
# **不会**混进协议流；用户代码写 `$*ERR` 的内容落在本进程 stderr，
# 由父进程原样转发（不参与协议）。

use Rakuish::REPL::Session;
use Rakuish::REPL::Chrome;    # apply-theme（1.46.0 / ADR-0101 引擎侧渲染主题跟随 config）
use Rakuish::Snapshot;
use Rakuish::Result;
use Rakuish::Display;       # 0.109.0：notebook 要的 MIME 分档
use Rakuish::Data::Table;
use Rakuish::Eval::Protocol;   # 0.133.0 / ADR-0051：协议契约（版本 + 帧）
use Rakuish::Startup;
use JSON::Fast;

# 0.136.1 / V-340：协议流的**绝对句柄**。
#
# emit / read-msg 以前用动态的 `$*OUT` / `$*IN`，而 Session 在 `!eval-raku` 里
# 对每一格 `temp $*OUT = $cap`（捕获缓冲）、在 prompt 所在的 do{} 块里
# `temp $*IN = _RakuishIn`。于是从**格内部**发出的帧会写进该格的捕获缓冲
# （前端永远收不到 input_request），而 read-msg 再从 `_RakuishIn` 读一行 →
# `_RakuishIn.get` → input-handler → read-msg → … 无限递归，会话直接卡死
# （实测：`my $n = prompt "name? "` 让引擎 45 秒内刷满 handler 调用后栈爆）。
# 协议流必须与用户代码的 `$*IN` / `$*OUT` 无关，所以在这里抓住真实句柄，
# serve-engine() 启动时再重新抓一次（那一刻还没被任何人 temp）。
my $PROTO-IN  = $*IN;
my $PROTO-OUT = $*OUT;

# 1.58.0 / ADR-0112：协议输入只在**一个读线程**里碰 `$PROTO-IN.get`，主循环经
# Channel 取行。这样引擎空闲时可以在主线程推进分片预热、同时用 Channel.poll
# 立刻让已到达的请求优先；绝不让两个线程并发碰同一个 IO::Handle。
# 读线程在 ready 之后才启动（池模式的 lease-start 等握手仍走原来的阻塞读）。
my Channel $REQ-CH;

# 只有这一处写协议流。任何 `say` 都会污染 stdout，所以统一走 emit。
#
# 0.123.0 / V-324：这里是**引擎进程的最后一道护栏**。任何一格的可序列化
# 失败都不能穿出去 —— 穿出去就等于 serve-engine 抛异常、进程退出、用户丢会话。
# 正常路径不该走到 fallback；走到也宁可回一个错误帧，不能静默死掉。
sub emit(%h --> Nil) is export {
    my $line = try { to-json(%h, :!pretty) };
    unless $line.defined {
        $line = to-json(%(
            seq     => (%h<seq> // 0),
            event   => 'error',
            message => '响应无法序列化：值里有非 JSON 类型',
        ), :!pretty);
    }
    $PROTO-OUT.print($line ~ "\n");
    $PROTO-OUT.flush;
    Nil
}

# 协议行 → 请求 Hash。空行 / 坏 JSON 返回空 Hash（调用方按「父进程没了」处理）。
my sub parse-msg(Str $line --> Hash) {
    return %() unless $line.trim.chars;
    my $h = try { from-json($line) };
    ($h.defined && $h ~~ Hash) ?? $h !! %()
}

# 读一行请求；EOF 或坏 JSON 返回空 Hash（调用方按「父进程没了」处理）。
# 读线程启动后统一从 $REQ-CH 取（嵌套的 input_reply / tty 回复也走同一队列）；
# 启动早期（池模式 lease-start）尚未起线程，仍直接读 $PROTO-IN。
my sub read-msg(--> Hash) {
    my $line;
    if $REQ-CH.defined {
        try { $line = $REQ-CH.receive; CATCH { default { $line = Nil } } }
    }
    else {
        $line = $PROTO-IN.get;
    }
    return %() unless $line.defined;
    parse-msg($line.Str);
}

# 把 Session 的接口摊平成一个响应。
# `:$with-display` 是 0.109.0 加的：Jupyter 之类的前端要 MIME 分档（text /
# markdown / json），而 TTY 只要 `text`。默认不算是为了不让普通格多付一次
# markdown/json 的计算与传输 —— 同一格在 TTY 下的字节数与 0.108 完全一致。
my sub result-frame($session, $r, Str $line, Str $text, Duration $dt,
                    Bool :$with-display = False, :@displays,
                    :$symbols = Nil, Bool :$custom-prompt = False --> Hash) {
    # 0.133.0 / ADR-0051：形状由 Rakuish::Eval::Protocol::EvalReply 定义，
    # 这里只负责填值 —— 字段名/默认值只有一份，Client 用同一个类解构。
    my %display;
    if $with-display {
        # 内容级展示（零 ANSI、无 `Out[n]` 标签）：与 `text` 是两种东西，
        # 前者给「另一个前端怎么渲染」，后者给「终端直接打印什么」。
        # 0.110.0：`:mime` 让响应带齐 text/plain · text/markdown · text/html ·
        # application/json 四档 —— Jupyter 的 execute_result 正是这个形状。
        #
        # 0.123.0 / V-324：display 是展示层，算不出来也不能让引擎死。
        my $display = try { Rakuish::Display::bundle-from($r).to-hash(:mime) };
        %display = $display.defined
            ?? $display
            !! %(
                ok      => ?$r.ok,
                code    => $r.code,
                format  => 'text',
                formats => ['text'],
                content => ($r.err.chars ?? $r.err !! ''),
                meta    => %( kind => 'error', source => 'error' ),
            );
    }
    # 带连字符的字段名用 Hash 摊平传（`exit-code` 这类不能写成 `:exit-code`）。
    my %fields =
        seq          => $*SEQ,
        ok           => ?$r.ok,
        op           => $r.op,
        code         => $r.code,
        text         => $text,
        out          => $r.out,
        err          => $r.err,
        index        => $session.index,
        cwd          => $session.sys.cwd.Str,
        config       => $session.config,
        elapsed      => $dt.Str,
        exit         => ?$session.exit-requested,
        'exit-code'  => $session.exit-code,
        hint         => $session.next-hint($line, $r),
        'no-newline' => ?$r.no-newline,
        # 0.90.0 / ADR-0024：输出已经通过 chunk 帧实时送走，父进程不要再打印 text。
        streamed     => ?$r.streamed,
        display      => %display,
        displays     => @displays.List,
        'custom-prompt' => $custom-prompt,
    ;
    %fields<symbols> = $symbols if $symbols.defined;
    Rakuish::Eval::Protocol::EvalReply.new(|%fields).to-hash;
}

sub serve-engine(Bool :$pool = False --> Nil) is export {
    # 当前请求的 seq：TTY 往返的闭包要比主循环更晚取值，所以用动态变量。
    # **必须**声明在本 sub 内 —— 模块顶层的 `my $*SEQ` 不在调用链上，
    # 子进程里访问会抛「Dynamic variable $*SEQ not found」。
    my $*SEQ = 0;

    # 0.136.1 / V-340：在任何人 temp 动态变量之前抓住协议流。
    # 这一句必须在下面所有 emit 之前 —— 首个 `ready` 帧就走它。
    $PROTO-IN  = $*IN;
    $PROTO-OUT = $*OUT;
    $REQ-CH    = Nil;

    # 1.49.0 / P0：引擎初始化必须可诊断。Session 构造一旦抛异常，旧行为是
    # 「进程静默死在 ready 之前」—— 父进程只看到连接断开，自动重启后又在
    # 同一处死掉，形成「崩溃 → 重启 → 再崩溃」的无诊断死循环（Windows 上
    # 用户只能强退 rakuish）。失败时发一条 `fatal` 帧，父进程把它当 Dead
    # 的原因展示给用户，不再盲目重试。
    my $session = try { Rakuish::REPL::Session.new(:color(False)) };
    if $!.defined {
        my Str $msg = (try { $!.message }) // $!.^name;
        try { emit %( event => 'fatal',
                      message => "引擎初始化失败: {$msg}" ) };
        return;
    }

    # 0.84.0 / ADR-0022：恢复由父进程显式发起（`restore` 命令），
    # 不在启动时自动做 —— 「什么时候恢复」是会话策略，不是引擎的事。
    # 也不能靠启动参数：`Proc::Async` 的 `:ENV` 在本版 Rakudo 上不生效
    # （实测子进程仍是父环境），所以走协议而不是进程环境。
    my %restored;

    # TTY 直通必须由父进程执行：本进程的 stdin/stdout 是协议管道，不是终端。
    # 闭包发一个 tty 事件，然后**同步**等父进程回 resume（同一时刻只可能
    # 有一个请求在飞，所以这里读到的一定是对应的 resume）。
    $session.tty-handler = -> Str $exe, @argv {
        emit %( seq => $*SEQ, event => 'tty', exe => $exe, argv => @argv.List );
        # 0.101.4：等父侧结果期间吞掉 Ctrl-C（纵深防御）。tty-exec 的前台
        # 子进程与引擎共享同一个控制台（Windows 的 CTRL_C_EVENT 发给整个
        # 控制台，没有 POSIX 的前台进程组隔离），引擎收到 SIGINT 且没有
        # handler 时默认处置就是**直接退出**。0.101.4 已在父进程侧把
        # tty 直通期间的 Ctrl-C 从「SIGKILL 引擎」改成「归前台子进程」，
        # 这里再兜一层，免得引擎自己被信号带走。与下面 job-dispatch 的
        # 同款 tap 一个道理（0.99.0 在 tail-follow 上修过一次）。
        my $tap = try { signal(SIGINT).tap(-> $ {}) };
        my %res = read-msg();
        try { $tap.close if $tap.defined };
        my %t = (%res<tty> // %());
        Rakuish::Result::Result.new(
            :ok(?(%t<ok> // False)),
            :code((%t<code> // 127).Int),
            :op((%t<op> // 'tty-exec').Str),
            :out((%t<out> // '').Str),
            :err((%t<err> // '无 TTY 结果：父进程未回传').Str),
        );
    };

    # 0.144.0 / V-348 / ADR-0057：交互式管道（`! --tty a | b`）。与 tty-handler
    # 同形 —— 引擎的 stdin 是协议管道，只有父进程能把真终端交给第 0 段。
    # 发 pipe-exec 中间帧（stages = [[exe, argv...], …]），同步等父进程回
    # resume 的嵌套 `pipe` Hash，再重建 Result。等待期间同样吞掉 Ctrl-C：
    # 前台子进程与引擎共享控制台，引擎被信号带走会让整个会话丢状态。
    $session.pipe-handler = -> @stages, *%opts {
        my %frame = %( seq => $*SEQ, event => 'pipe-exec',
                stages => @stages.map(
                    -> $s { [$s.List[0].Str, |$s.List[1 .. *].map(*.Str)] }).List );
        # 0.145.0 / V-349：P1/P2 的开关原样带给父进程 —— 真正执行管道的是它。
        %frame<no-capture> = True if %opts<no-capture>;
        %frame<pipefail>   = True if %opts<pipefail>;
        %frame<stdin-file> = %opts<stdin-file>.Str if %opts<stdin-file>.defined;
        %frame<timeout-ms> = %opts<timeout-ms>.Int if %opts<timeout-ms>.defined;
        emit %frame;
        my $tap = try { signal(SIGINT).tap(-> $ {}) };
        my %res = read-msg();
        try { $tap.close if $tap.defined };
        my %p = (%res<pipe> // %());
        Rakuish::Result::Result.new(
            :ok(?(%p<ok> // False)),
            :code((%p<code> // 127).Int),
            :op((%p<op> // 'exec').Str),
            :out((%p<out> // '').Str),
            :err((%p<err> // '父进程未回传管道结果').Str),
            :value(%p<value>),
        );
    };

    # 0.96.0 / ADR-0031：作业控制帧。与 tty-handler 同理 —— 引擎的 stdout
    # 是协议管道、也没有真终端，bg-exec/fg/bg 必须由父进程执行。DSL 的四个
    # 函数走 Sys.job-op → job-dispatch → 这里 → 父进程 → resume 帧。
    # 0.99.0：等待父侧结果期间吞掉终端 Ctrl-C —— tail-follow 之类的父侧
    # 长操作里，SIGINT 属于跟随循环（父进程置停止标志），worker 必须活着
    # 接结果；否则 SIGINT 的默认处置会把 worker 直接打死（t/54 时代实测）。
    $session.sys.job-dispatch = -> Str $op, *@args {
        emit %( seq => $*SEQ, event => 'job', op => $op, args => @args.List );
        my $tap = try { signal(SIGINT).tap(-> $ {}) };
        my %res = read-msg();
        try { $tap.close if $tap.defined };
        my %p = (%res<job> // %());
        if (%p<kind> // '') eq 'table' {
            Rakuish::Data::Table.new(
                :columns((%p<columns> // []).List),
                :rows((%p<rows> // []).List));
        }
        else {
            Rakuish::Result::Result.new(
                :ok(?(%p<ok> // False)),
                :code((%p<code> // 127).Int),
                :op((%p<op> // $op).Str),
                :out((%p<out> // '').Str),
                :err((%p<err> // '').Str));
        }
    };

    # 0.132.0 / §4.9j：stdin 处理（notebook prompt 不挂死内核）。
    # 与 tty-handler / job-dispatch 同形：引擎的 stdin 是协议管道、读不到用户键盘。
    # 把请求发出去，然后 read-msg 等父进程回 input_reply。
    # 0.136.1 / V-340：这里的 emit 与 read-msg **必须**走 $PROTO-OUT/$PROTO-IN。
    # 调用链是 `prompt` → `_RakuishIn.get` → 本 handler，而此刻格内 `$*IN` 就是
    # `_RakuishIn`、`$*OUT` 就是该格的捕获缓冲：走动态变量会 ① 把 input_request
    # 写进缓冲（前端收不到）② read-msg 又读回 `_RakuishIn` → 递归到栈溢出。
    $session.input-handler = -> Str $prompt-text = '' {
        emit %( seq => $*SEQ, event => 'input_request', prompt => $prompt-text );
        my $tap = try { signal(SIGINT).tap(-> $ {}) };
        my %res = read-msg();
        try { $tap.close if $tap.defined };
        (%res<input_reply><value> // '').Str;
    };
    # 0.90.0 / ADR-0024：`!` 的流式输出。本进程的 stdout 是协议管道，
    # 所以块不能直接打印 —— 写成 chunk 帧，由持有终端的父进程实时写出。
    $session.chunk-handler = -> Str $ch, Str $text {
        emit %( seq => $*SEQ, event => 'chunk', ch => $ch, text => $text );
    };

    # 0.119.0 / V-314：把 `!` 子进程的 pid 交给前端。Windows 上没有前台
    # 进程组，控制台的 CTRL_C_EVENT 到不了命令；前端拿到 pid 后把这条命令
    # 单独放进 job，按 Ctrl-C 只收命令子树 —— 引擎不重启，会话状态不丢。
    # 0.143.0 / V-347：改成整组上报。管道是 N 个进程，逐段发帧会让前端
    # 在收养下一段时关掉上一段的 job（= 杀死）。`pid` 保留首段，老读者不炸。
    if $*DISTRO.is-win && $session.sys.proc.defined {
        $session.sys.proc.set-child-cb(-> @pids {
            emit %( seq => $*SEQ, event => 'child',
                    pid => (@pids[0] // 0), pids => @pids.List );
        });
    }

    # 常驻后端池模式：Session/处理器已预热 → 先向 broker 报 pool-ready，
    # 等 broker 递来 lease-start（带客户端 cwd）→ rebase cwd → 跑 hook → ready。
    # 每个租约仍是一个全新引擎，用完后由 broker 销毁补货，不复用旧会话状态。
    if $pool {
        emit %( event => 'pool-ready', pid => $*PID );
        my %lease = read-msg();
        return unless %lease.elems;
        unless (%lease<cmd> // '') eq 'lease-start' {
            emit %( event => 'fatal',
                    message => '后端池 worker 未收到 lease-start' );
            return;
        }
        my Str $lease-cwd = (%lease<cwd> // '').Str;
        $session.rebase-cwd($lease-cwd) if $lease-cwd.chars;
    }

    # 启动 hook 属于会话初始化，跑在引擎里（它可能要 `use` / 定义变量）。
    # 输出攒起来随 ready 帧回传，父进程负责打印。
    # 1.49.0 / P0：run-hooks 自身抛异常（用户 hook 里的 bug）也必须发 fatal
    # —— 否则引擎静默死在 ready 之前，父进程只看到「连接断开」并反复重启。
    my @hook-out;
    my @hook-err;
    my @hook-results = try { $session.run-hooks('start').List };
    if $!.defined {
        my Str $msg = (try { $!.message }) // $!.^name;
        try { emit %( event => 'fatal', message => "启动 hook 抛异常: {$msg}" ) };
        return;
    }
    for @hook-results -> $r {
        @hook-out.push($r.out) if $r.out.chars;
        @hook-err.push($r.err) if $r.err.chars;
        unless $r.ok {
            emit %( event => 'fatal',
                    message => '启动 hook 失败: ' ~ ($r.err // '').Str );
            return;
        }
    }

    # 1.40.0 / ADR-0095 / 1.49.0 + 1.58.0 / ADR-0112：补全 / 错误标记 / 重模块
    # 预热保留，但改为**分片异步** —— 不再在 ready 帧之前同步跑完，也不再在
    # ready 之后一口气阻塞主循环。
    #
    # 每片 = 一次 require 或一次补全热路径调用。分片由主循环在**协议空闲**
    # 时推进（见 ready 之后的调度器）：用户请求始终优先，最近 64 条活动重置
    # 空闲门槛；`Sys::Proc` 等重模块用更长的空闲门槛，避免正在敲命令时抢主
    # 线程。仍必须在**引擎主线程**执行（后台线程 require 会和主线程 EVAL 抢
    # 编译锁，实测 NQPMu 崩溃）；失败静默，分别由 `RAKUISH_NO_COMPLETE_PREWARM=1`
    # / `RAKUISH_NO_HEAVY_PREWARM=1` 关闭。
    my sub prewarm-completion(--> List) {
        return () if (%*ENV<RAKUISH_NO_COMPLETE_PREWARM> // '').chars;
        my Num $idle   = 0.20e0;   # 轻片（模块装载 / 小缓存）
        my Num $medium = 0.40e0;   # 首次 NativeCall 绑定 / 首轮补全热路径
        my @tasks = (
            # 先按模块拆开补全子图（每个 require 一片）；Doc 被 DslComplete 顶层
            # `use`，单独列出来避免 DslComplete 那一片把两份源码的编译叠在一起。
            %( name => 'complete.module', idle => $idle,
               run => -> { try { require Rakuish::REPL::Complete; } } ),
            %( name => 'complete.sql', idle => $idle,
               run => -> { try { require Rakuish::REPL::SqlComplete; } } ),
            %( name => 'complete.doc', idle => $idle,
               run => -> { try { require Rakuish::Doc; } } ),
            %( name => 'complete.dsl', idle => $idle,
               run => -> { try { require Rakuish::REPL::DslComplete; } } ),
            %( name => 'complete.methods', idle => $idle,
               run => -> { try { require Rakuish::REPL::Methods; } } ),
            %( name => 'complete.highlight', idle => $idle,
               run => -> { try { require Rakuish::REPL::Highlight; } } ),
            %( name => 'complete.role', idle => $idle,
               run => -> { try { require Rakuish::REPL::Session::Completion; } } ),
            # Shell 路径补全的第一次 native 调用会加载动态库 + 解析符号
            # （实测 ~130ms；available() 只加载 Raku 绑定，不够）。单独列成一片，
            # 避免它和「首次 completions('s')」叠成一个长阻塞。
            %( name => 'complete.native', idle => $medium,
               run => -> {
                   try {
                       require Rakuish::Search::Native;
                       Rakuish::Search::Native::list-dir('.', False);
                   }
               } ),
            # 先跑 Shell 首词补全：完成目录枚举 / 路径扫描的首次特化（缓存随后
            # 命中），不放进 Session.completions 那一片。
            %( name => 'complete.shell', idle => $medium,
               run => -> { try { $session.shell.completions('s', 1); } } ),
            # 再把原来的三条热路径各跑一次（此时模块 / 目录缓存已就绪，主要是
            # 会话缓存 / 懒 role 组合 / 文档目录解析），保持预热后首次 Tab 表现。
            %( name => 'complete.names', idle => $medium,
               run => -> { try { $session.completions('s', 1); } } ),
            %( name => 'complete.method', idle => $idle,
               run => -> { try { $session.completions('$x.', 3); } } ),
            %( name => 'complete.marks', idle => $idle,
               run => -> { try { $session.error-marks('say (1'); } } ),
            %( name => 'complete.paths', idle => $idle,
               run => -> { try { Rakuish::REPL::Shell::path-executables-cached(); } } ),
            # 1.41.0 / ADR-0096：预热 CORE sub 签名快照（一次批量 EVAL，引擎
            # 主线程；实测 ~165ms。拆批反而每批重放 prelude 让总耗时翻倍，故
            # 保持单片，用较高空闲门槛避免正在敲命令时撞上）。
            %( name => 'complete.symbols', idle => $medium,
               run => -> { try { $session.warm-symbol-cache(); } } ),
        );
        @tasks.List;
    }

    # 重模块同样按模块切片。`Sys::Proc` 走 `Sys.proc` 懒加载，冷 precomp 的
    # 首次 `!` 现场编译实测 ~3.9s；把它的两个大依赖（PosixSpawn / Terminal::API）
    # 也独立成片，空闲时逐片落盘 precomp 缓存，首次 `!` 只剩装载/调用开销。
    my sub prewarm-heavy(--> List) {
        return () if (%*ENV<RAKUISH_NO_HEAVY_PREWARM> // '').chars;
        my Num $idle = 0.80e0;
        (
            %( name => 'heavy.data', idle => $idle,
               run => -> { try { require Rakuish::Data; } } ),
            %( name => 'heavy.search', idle => $idle,
               run => -> { try { require Rakuish::Search; } } ),
            %( name => 'heavy.search-builtin', idle => $idle,
               run => -> { try { require Rakuish::Search::Builtin; } } ),
            %( name => 'heavy.chart', idle => $idle,
               run => -> { try { require Rakuish::Chart; } } ),
            %( name => 'heavy.highlight', idle => $idle,
               run => -> { try { require Rakuish::REPL::Highlight; } } ),
            %( name => 'heavy.proc-posix', idle => $idle,
               run => -> { try { require Rakuish::Sys::PosixSpawn; } } ),
            %( name => 'heavy.proc-terminal', idle => $idle,
               run => -> { try { require Terminal::API; } } ),
            %( name => 'heavy.proc', idle => $idle,
               run => -> { try { require Rakuish::Sys::Proc; } } ),
        )
    }

    emit %(
        event => 'ready',
        # 0.133.0 / ADR-0051：协议版本必须是 ready 的第一手信息 —— 前端据此
        # 判断「对面是不是同一代」。升级后残留的旧引擎进程会在这里被拦下。
        protocol => Rakuish::Eval::Protocol::PROTOCOL-VERSION,
        pid     => $*PID,
        cwd     => $session.sys.cwd.Str,
        config  => $session.config,
        plugins => $session.plugins.names.elems,
        plugin-names => $session.plugins.names.List,
        index   => $session.index,
        'custom-prompt' => ?$session.prompt-defined,
        out     => @hook-out.join,
        err     => @hook-err.join,
        %( restored => %restored ),
    );

    # 1.52.0 / ADR-0106：**移除此处的同步 DuckDB 预热**。
    #
    # 1.13.6 曾在这里（发完 result 帧之后）同步 `require Duckula` + 建会话 +
    # `select 1`，想把首次 SQL 的冷装载藏在用户看结果的空档里。但引擎主循环
    # 是单线程的：结果帧发出只代表父进程可以打印，引擎仍被 `prewarm-duck`
    # 卡住 1 s 以上（实测 1390 ms）——父进程随后的 `symbols` / `prompt` /
    # `error-marks` RPC 全部排队，表现就是「结果出来了但 prompt 不出来 /
    # 下一行敲不动」。
    #
    # 现在改为首次真正用 SQL / Table 时按需装载（用户对 SQL 耗时本就有预期）。
    # 不再阻塞任何格间 / 按键 RPC。

    # 1.58.0 / ADR-0112：分片异步预热调度器。
    #
    # ready 帧已经发出（前端/驱动可以立刻画乐观 prompt），这里才开始按片预热：
    #   · 请求优先：主循环每片之前先 poll 协议队列；有请求就处理，不攒批；
    #   · 空闲门槛：最近一次请求结束后至少空闲 $task<idle> 秒才跑下一片，
    #     用户正在连敲 / 补全期间不抢主线程；
    #   · 分片在主线程执行（不能后台线程 require，编译锁会撞 EVAL）；
    #   · 一片只做一次 require 或一次补全热路径调用，跑完立刻回到 poll；
    #   · 全部跑完后回到纯阻塞 receive，不再空转。
    my @warm-completion = prewarm-completion();
    my @warm-heavy      = prewarm-heavy();
    # 用 slip 而不是 flat：`flat` 会把每个任务 Hash 也递归摊成键值 Pair。
    my @warm-tasks      = |@warm-completion.List, |@warm-heavy.List;
    my Int $warm-i              = 0;
    my Int $warm-completion-end = @warm-completion.elems;
    my Int $warm-total          = @warm-tasks.elems;
    my Instant $activity-at     = now;

    my Channel $req-ch = Channel.new;
    $REQ-CH = $req-ch;
    my $proto-in = $PROTO-IN;
    my Lock $wake-lock .= new;
    my $wake-promise;
    my $wake-vow;

    # 读线程投递一行后唤醒主等待者（没有 waiter 时保持 Nil，零副作用）。
    # 注意：Lock.protect 块里不能写 `return`（repo 既有约束）。
    my sub wake-main(--> Nil) {
        $wake-lock.protect: {
            if $wake-vow.defined {
                try { $wake-vow.keep(True) };
                $wake-vow = Nil;
            }
        };
        Nil
    }

    # 协议读线程只做 `$proto-in.get` + 投递；不碰 require / EVAL / Session。
    # 这样预热分片占用主线程时，已到达的用户请求仍会立刻进 Channel 排队，
    # 当前片一结束就能被主循环取走。
    Thread.start({
        loop {
            my $line;
            my Bool $ok = False;
            try {
                $line = $proto-in.get;
                $ok = $line.defined;
                CATCH { default { $ok = False } }
            }
            unless $ok {
                try { $req-ch.close };
                wake-main();
                last;
            }
            my Bool $sent = False;
            try {
                $req-ch.send($line.Str);
                $sent = True;
                CATCH { default { $sent = False } }
            }
            unless $sent {
                try { $req-ch.close };
                wake-main();
                last;
            }
            wake-main();
        }
    });

    # 等下一行请求或超时；请求到达立即兑现 Promise，不让 Windows 的 ~16ms
    # 定时器粒度拖慢输入。返回 Nil = 本次等待窗内没有新行。
    my sub wait-line(Num $timeout) {
        my $line = $req-ch.poll;
        return $line if $line.defined;
        return Nil if $req-ch.closed;
        my $p;
        $wake-lock.protect: {
            $wake-promise = Promise.new;
            $wake-vow = $wake-promise.vow;
            $p = $wake-promise;
            $line = $req-ch.poll;
        };
        return $line if $line.defined;
        return Nil if $req-ch.closed;
        my Num $t = $timeout;
        $t = 0.001e0 if $t < 0.001e0;
        try { await Promise.anyof($p, Promise.in($t)) };
        $req-ch.poll;
    }

    # 1.42.0 / ADR-0097（V-444）：本进程上次应答的符号 gen（-1 = 尚未发过全量）。
    # 进程级局部变量随引擎重启归零为 -1，因此跨引擎重启第一次请求必回全量。
    my Int $last-sym-gen = -1;
    # 1.52.0 / ADR-0106：result 帧附带符号增量使用独立游标，避免影响
    # 显式 `symbols` RPC 的增量语义（t/41 契约）。
    my Int $last-sym-push-gen = -1;

    loop {
        my $raw;
        if $warm-i < $warm-total {
            # 已排队的请求立即处理，不给预热插队。
            $raw = $req-ch.poll;
            if !$raw.defined {
                last if $req-ch.closed;
                my $task = @warm-tasks[$warm-i];
                my Num $idle = $task<idle>.Num;
                my Num $waited = (now - $activity-at).Num;
                if $waited >= $idle {
                    try { $task<run>.() };
                    startup-mark('engine.prewarm.' ~ $task<name>.Str);
                    $warm-i++;
                    if $warm-completion-end > 0 && $warm-i == $warm-completion-end {
                        startup-mark('engine.prewarm-completion');
                    }
                    if $warm-i == $warm-total && $warm-total > $warm-completion-end {
                        startup-mark('engine.prewarm-heavy');
                    }
                    if $warm-i == $warm-total {
                        # 全部预热结束：释放 waiter 槽，之后走纯阻塞 receive。
                        $wake-lock.protect: {
                            $wake-vow = Nil;
                            $wake-promise = Nil;
                        };
                    }
                    next;
                }
                my Num $remain = $idle - $waited;
                my Num $chunk = $remain > 0.05e0 ?? 0.05e0 !! $remain;
                $raw = wait-line($chunk);
                next unless $raw.defined;
            }
        }
        else {
            try { $raw = $req-ch.receive; CATCH { default { $raw = Nil } } }
        }
        last unless $raw.defined;
        my %msg = parse-msg($raw.Str);
        last unless %msg.elems;          # EOF：父进程退出
        $activity-at = now;
        $*SEQ = (%msg<seq> // 0).Int;
        my Str $cmd = (%msg<cmd> // '').Str;

        # 0.133.0 / ADR-0051：请求必须自报协议版本（Client 每条都带）。
        # 没带 = 旧客户端；不一致 = 升级中途。两种都明确报错，不猜。
        unless (%msg<protocol> // 0).Int == Rakuish::Eval::Protocol::PROTOCOL-VERSION {
            emit %(
                seq   => $*SEQ,
                event => 'fatal',
                message => "引擎协议版本不符：本引擎 v"
                    ~ Rakuish::Eval::Protocol::PROTOCOL-VERSION
                    ~ " / 请求 v{(%msg<protocol> // '缺失')}。"
                    ~ "前后端来自同一份安装时，退出 REPL 重开即可。",
            );
            last;
        }

        given $cmd {
            when 'eval' {
                # config 由父进程当格推下来（父进程是 config 的唯一权威：
                # banner / prompt / 高亮开关都在它那边读）。
                $session.config = %msg<config>.Hash if %msg<config>.defined;
                # 1.46.0 / ADR-0101：结果渲染与路径着色在引擎进程内执行，同样按
                # config<theme> 每格应用主题；color off / NO_COLOR 仍由上层 color 开关把关。
                apply-theme(($session.config<theme> // 'default').Str);
                $session.set-color(?(%msg<color> // False));
                # 0.87.0：真实终端是不是 TTY 由父进程告知。**不能**让引擎
                # 自己看 `$*OUT.t` —— 它的 stdout 是协议管道，恒 False。
                $session.set-tty(?(%msg<tty> // $session.tty))
                    if %msg<tty>:exists;
                $session.set-size(:width((%msg<width>  // 0).Int),
                                  :height((%msg<height> // 0).Int));
                # 0.90.0：要不要边跑边出由父进程决定（只有它知道 stdout 是不是终端）。
                $session.set-stream-out(?(%msg<stream> // False))
                    if %msg<stream>:exists;
                # 0.124.0 / ADR-0048 P1：notebook 要 display() 的富输出；
                # TTY / 管道保持 False（display() 直接写 stdout）。
                $session.set-display(?(%msg<display> // False));
                my Str $line = (%msg<line> // '').Str;
                my Instant $t0 = now;
                my $r = $session.eval-line($line);
                my Duration $dt = now - $t0;
                # 0.135.0 / ADR-0051 v2：失败格的错误详情走独立中间帧，
                # 放在 result 终帧**之前** —— 父进程先存下，再返回终帧。
                # 形状由 Protocol::ERROR-INFO-FIELDS 定义；TTY 前端不读它。
                unless $r.ok {
                    my $ex = try { $session.last-error };
                    if $ex.defined {
                        my Str $ev = (try { $session.last-error-text } // '').Str;
                        emit %(
                            seq       => $*SEQ,
                            event     => 'error_info',
                            ename     => $ex.^name,
                            evalue    => ($ev.chars ?? $ev !! $ex.^name),
                            traceback => ((try { $session.collect-traceback }) // ()).List,
                        );
                    }
                }
                $session.note-timing($dt, $line, $r.ok);
                my Str $text = $session.render($r);
                # 会话日志要在能同时看到「输入 + Result + 渲染文本」的地方写。
                $session.log-line($line, $r, $text);
                # 收集的 display() 必须取走（成功 / 失败 / 超时都一样）。
                my @displays = $session.take-displays;
                # 1.52.0 / ADR-0106：把符号增量与 custom-prompt 随 result 帧
                # 带回（Session.symbol-snapshot 未脏时读缓存，几乎零成本），
                # 父进程不必在每格之后为这两件事各发一次同步 RPC。
                my %sym-snap = try { $session.symbol-snapshot } // %();
                my Int $sym-g = (%sym-snap<gen> // 0).Int;
                my $sym-items = ($sym-g == $last-sym-push-gen)
                    ?? ().List !! (%sym-snap<items> // ()).List;
                $last-sym-push-gen = $sym-g;
                emit result-frame($session, $r, $line, $text, $dt,
                                  :@displays,
                                  :symbols(%( gen => $sym-g, items => $sym-items )),
                                  :custom-prompt(?$session.prompt-defined),
                                  :with-display(?(%msg<display> // False)));
                # 1.52.0 / ADR-0106：不再在结果后同步预热 DuckDB —— 那会
                # 卡住引擎主循环，让父进程的下一个 RPC（symbols / prompt /
                # error-marks）排队。首次 SQL 时按需装载。
            }
            when 'complete' {
                my Str $line = (%msg<line> // '').Str;
                my Int $pos  = (%msg<pos> // $line.chars).Int;
                my @hint = (%msg<history-hint> // ()).List;
                emit %( seq => $*SEQ, event => 'completions',
                        items => $session.completions($line, $pos,
                                    :history-hint(@hint)).List );
            }
            when 'error-marks' {
                my Str $line = (%msg<line> // '').Str;
                emit %( seq => $*SEQ, event => 'marks',
                        items => $session.error-marks($line).List );
            }
            # 1.41.0 / ADR-0096：符号表快照（纯增量 op，父进程格间同步一次；
            # 内省与签名解析在 Session 内只对该新符号做一次，不在按键热路径）。
            when 'symbols' {
                my %snap = $session.symbol-snapshot;
                my Int $g = (%snap<gen> // 0).Int;
                # gen 未变回空 items 表示「未变化」，gen/items 仍满足必填字段；
                # 协议仍 v2。Session.symbol-snapshot 本身始终返回完整列表。
                my $items = ($g == $last-sym-gen) ?? ().List !! %snap<items>.List;
                $last-sym-gen = $g;
                # 显式 RPC 已把最新 gen 交给父进程，后续 result 帧不再重复推。
                $last-sym-push-gen = $g;
                emit %( seq => $*SEQ, event => 'symbols',
                        gen => $g, items => $items );
            }
            when 'key' {
                my $r = $session.handle-key((%msg<key> // '').Str);
                emit %( seq => $*SEQ, event => 'key',
                        ok => ?$r.ok, op => $r.op, value => $r.value.Str,
                        index => $session.index );
            }
            when 'inspect' {
                # 0.109.0：Jupyter 的 Shift+Tab。与 `名字?` 同一份实现
                # （Session.inspect-name），只是把结果摊平成 ok/text 两个字段。
                my Str $name = (%msg<name> // '').Str;
                my %h = $session.inspect-name($name);
                emit %( seq => $*SEQ, event => 'inspect',
                        ok => ?%h<ok>, text => (%h<text> // '').Str );
            }
            when 'info' {
                emit %( seq => $*SEQ, event => 'info',
                        cwd => $session.sys.cwd.Str,
                        index => $session.index,
                        config => $session.config,
                        plugins => $session.plugins.names.elems,
                        plugin-names => $session.plugins.names.List,
                        history => $session.history.elems );
            }
            when 'history' {
                # 0.132.0 / §4.9j：notebook 的 history_request 要真实历史。
                emit %( seq => $*SEQ, event => 'history',
                        items => $session.history.List );
            }
            when 'prompt' {
                emit %( seq => $*SEQ, event => 'prompt',
                        text => $session.render-prompt );
            }
            when 'rc' {
                # 0.90.0 / ADR-0025：启动文件。路径由父进程解析（RAKUISH_RC /
                # $*HOME/.rakuishrc / RAKUISH_NO_RC），引擎只负责执行 ——
                # 「读哪个文件」是会话策略，不是解释器的事。
                my Str $path = (%msg<path> // '').Str;
                my Str $src  = '';
                my Str $err  = '';
                if !$path.chars {
                    $err = '没有指定 rc 路径';
                }
                elsif !$path.IO.e {
                    $err = "启动文件不存在: {$path.subst(:g, '\\', '/')}";
                }
                else {
                    {
                        CATCH { default { $err = .message } }
                        $src = $path.IO.slurp(:enc<utf-8>);
                    }
                }
                if $err.chars {
                    emit %( seq => $*SEQ, event => 'rc', ok => False,
                            out => '', err => $err, failed => 1, lines => 0,
                            prompt => '',
                            'custom-prompt' => ?$session.prompt-defined,
                            config => $session.config,
                            cwd => $session.sys.cwd.Str,
                            index => $session.index,
                            |($session.restored.elems ?? %( restored => $session.restored ) !! %()) );
                }
                else {
                    my %h = $session.run-rc($src, :label($path.subst(:g, '\\', '/')));
                    # run-rc 里会重试 pending thaw（注册 thaw 多半就写在 rc 里）。
                    # 恢复摘要因此可能变了，随 rc 回传给父进程，重启提示才准。
                    emit %( seq => $*SEQ, event => 'rc',
                            ok => ?(%h<failed> == 0),
                            out => %h<out>, err => %h<err>,
                            failed => %h<failed>, lines => %h<lines>,
                            prompt => $session.render-prompt,
                            'custom-prompt' => ?$session.prompt-defined,
                            config => $session.config,
                            cwd => $session.sys.cwd.Str,
                            index => $session.index,
                            |($session.restored.elems ?? %( restored => $session.restored ) !! %()) );
                }
            }
            when 'restore' {
                # `snapshot-on` 同时管读写：关掉快照的会话不该去翻磁盘上
                # 上一轮留下的文件（那会把「关闭」变成「只关一半」）。
                my %r = %();
                if $session.snapshot-on {
                    # 1.49.0 / P0：load / restore 全程兜底 —— 坏快照 / 恢复异常
                    # 只能降级为「本次没恢复」，绝不能把引擎带走（否则形成
                    # 「崩溃 → 重启 → 恢复同一份坏快照 → 再崩溃」死循环）。
                    my %snap = try { Rakuish::Snapshot::load($session.snapshot-path.IO) };
                    %snap = %() unless %snap.defined && %snap ~~ Hash;
                    if %snap.elems {
                        my $r2 = try { $session.restore-snapshot(%snap) };
                        if $r2.defined && $r2 ~~ Hash {
                            %r = $r2;
                        }
                        else {
                            my Str $why = '未知原因';
                            if $!.defined {
                                $why = (try { $!.message }) // $!.^name;
                            }
                            %r = %( 'restore-error' => $why );
                        }
                    }
                }
                emit %( seq => $*SEQ, event => 'restored',
                        path => $session.snapshot-path,
                        index => $session.index, |%r );
            }
            when 'quit' {
                # 优雅退出时把增量日志折叠进底稿：下次启动只读一份完整快照，
                # 崩溃退出则主要靠 `.jsonl` 回放（ADR-0022 §7）。
                $session.save-snapshot(:force);
                last;
            }
            default {
                emit %( seq => $*SEQ, event => 'error',
                        message => "未知 cmd: $cmd" );
            }
        }
        # 一格/一次补全刚结束也算活动：不要让长求值结束后立刻被下一片预热
        # 挡住父进程随后的 symbols / prompt / 首格输入。
        $activity-at = now;
        last if $cmd eq 'quit';
    }
}
