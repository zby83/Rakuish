unit class Rakuish::Sys::Proc;

# Rakuish::Sys::Proc —— API v3 的进程 API（ADR-0001 / Phase 2）。
#
# 铁律：
#   · 只接 argv 数组，**永不经过 shell**；不解析 $, |, >, *, &&, heredoc；
#   · cwd / env 是 start() 的参数，不改宿主的 $*CWD / %*ENV；
#   · 用 Proc::Async 真流式 + timeout/cancel，不再用临时文件冒充管道；
#   · exec 永远返回 Result，启动失败也收敛成 code=127，不往外抛。
#
# ⚠ Raku API 陷阱（本机 2026.09 实测）：
#   Proc::Async.new 用 *%_ 吞掉多余命名参数 —— 把 :cwd / :env 传给 new
#   不报错但**完全不生效**。必须传给 start(:cwd(...), :ENV(...))，且 ENV 大写。
#   write 返回 Promise（要 await），close-stdin 返回 Bool（不能 await）。

use Rakuish::Result;
use Terminal::API;
# 0.73.0：`tty-exec` 的进程组交接（NativeCall / ADR-0010）。
# native 符号是**调用时**解析的，Windows 上加载本模块不会碰 libc ——
# 那条路径由 `$*DISTRO.is-win` 挡在所有调用之前。
use Rakuish::Sys::PosixSpawn;

# ── 宿主 termios 快照（0.72.4 / ADR-0009 修订）────────────────────────
# `tty-exec` 把宿主 TTY 的三条 fd 直接 bind 给子进程。子进程（vim / less /
# stty …）把它改成 raw / 关掉 ISIG 后不还原时，行编辑器下一轮 prompt 会把
# 污染态当成新基准「保存并恢复」，污染就此固化（实测 lflag 35387→35376）。
# 这里在交接前多存一份，方法返回时无条件恢复。
# Terminal::API 已封装 Linux / macOS / BSD 三套 CStruct 与 Windows console
# API，不在 Rakuish 里重写 NativeCall。public 且可被子类覆盖，便于回归
# 注入「快照不可用」的对照场景。
method termios-snapshot($fd) {
    return Nil if !$fd.defined || $fd < 0;
    (try { Terminal::API::get-config($fd) }) // Nil
}

method termios-restore($saved, $fd --> Bool) {
    return False unless $saved.defined;
    so (try {
            Terminal::API::restore-config($saved, $fd,
                                          :when(Terminal::API::DRAIN));
            True
        })
}

# 去掉 PTY 输出里的终端控制序列；保留换行/Tab。ConPTY 会额外塞入
# `ESC[?9001h` 这类模式序列，Agent 不应把它们当业务输出。
# 一次扫描剥掉 CSI / OSC / 孤立控制字符。控制字符类**不含** \t(09)
# \n(0A) \r(0D)，否则会把真正的换行吞掉；旧实现分三次扫描，语义相同。
my constant ANSI-CONTROLS = /
    \e\[ .*? <[A..Z a..z]>
  | \e\] .*? \x07
  | <[ \x00..\x08 \x0B \x0C \x0E..\x1F \x7F ]>
/;
sub strip-terminal-controls(Str $s --> Str) {
    # 换行用**字面量**替换：Raku 正则按 grapheme 匹配，CRLF 是单个
    # grapheme，`/\r\n?/` 之类会漏掉 CRLF（实测）。顺序不能换：
    # 先 CRLF→LF，再把孤立 CR→LF，否则 `\r\n` 会被折成两个换行。
    my Str $t = $s.subst(:g, ANSI-CONTROLS, '');
    $t = $t.subst("\r\n", "\n", :g);
    $t.subst(:g, "\r", "\n");
}

# ── Windows .bat/.cmd spawn 兜底（ADR-0102）──────────────────────────
# CreateProcess 只认 .exe：zef 安装的工具（raku-pm / zef / rakuish …）在
# Windows 上只有 .bat 包装（.bat 脚本必须由 cmd.exe 解释执行），直接 spawn
# 报 ENOENT（-4058）。与 Shell 层 ADR-0049 的 cmd 内建重写互补：
#   内建重写  —— PATH 上**什么文件都没有**的内建（echo / dir / type …）；
#   本兜底    —— PATH 上**只有 .bat/.cmd、没有 .exe** 的脚本包装。
# 只改 argv、不引入 shell 语义：meta 字符逐个 `^` 转义后拼成一行传给
# `cmd.exe /d /c`（与 Shell::cmd-line-escape 同口径，`|` `>` `&` 仍是
# 字面参数；`%VAR%` 不展开）。找不到可改写目标时返回空 List，照旧让
# spawn 报启动失败 —— 绝不静默改变语义。
my constant WIN-CMD-META = ('&', '|', '<', '>', '^', '(', ')', '%').Set;
my constant WIN-BAT-EXTS = <bat cmd>;

sub win-cmd-escape(Str $s --> Str) {
    $s.comb.map({ WIN-CMD-META{$_} ?? '^' ~ $_ !! ~$_ }).join;
}

# Windows 的环境变量名大小写不敏感，但 Rakudo 的 %*ENV 是普通 Hash：
# 注册表里是 `Path`，`%*ENV<PATH>` 会拿 Nil（Sys.rakumod 的 env-var 注释
# 记过同一坑）。这里读 PATH 一律走大小写不敏感查找。
sub win-env-path(--> Str) {
    for %*ENV.keys -> $k {
        next unless $k.lc eq 'path';
        my $x = %*ENV{$k};
        return $x.Str if $x.defined;
    }
    '';
}

# 返回完整 argv（`cmd.exe /d /c <line>`）；不适用时返回空 List。
sub win-bat-fallback-argv(Str $exe, @args --> List) {
    return () unless $*DISTRO.is-win;
    my Bool $has-sep = $exe.contains('/') || $exe.contains('\\');
    my IO::Path $target;
    if $has-sep {
        # 显式路径：只改写「确定存在」的 .bat/.cmd；其它照旧让 spawn 报错。
        my IO::Path $p = $exe.IO;
        return () unless $p.e;
        return () unless $p.extension.lc (elem) WIN-BAT-EXTS;
        $target = $p;
    }
    else {
        # 裸命令名：按 CreateProcess 的目录顺序（当前目录 → PATH 逐项）找
        # 同名 .exe 与 .bat/.cmd。找到 .exe 就返回空（CreateProcess 能跑，
        # 轮不到 cmd）；只有 .bat/.cmd 才改写。
        my Bool $found-exe = False;
        my IO::Path $found-bat;
        my @dirs = $*CWD,
                   |win-env-path().split(';').map({
                       $_.chars ?? .IO !! Nil
                   }).grep(*.defined);
        for @dirs -> $d {
            my IO::Path $ex = $d.add($exe);
            if !$found-bat.defined && $ex.f && $ex.extension.lc (elem) WIN-BAT-EXTS {
                $found-bat = $ex;
            }
            if !$found-exe && $d.add($exe ~ '.exe').f {
                $found-exe = True;
            }
            if !$found-bat.defined {
                my IO::Path $b = $d.add($exe ~ '.bat');
                $found-bat = $b if $b.f;
                $b = $d.add($exe ~ '.cmd');
                $found-bat = $b if $b.f;
            }
        }
        return () if $found-exe || !$found-bat.defined;
        $target = $found-bat;
    }
    # 引号 / 换行 / NUL 没有可靠的 cmd 转义口径：宁可按原样让 spawn 报错，
    # 也不静默改变语义（与 ADR-0049 同一原则）。
    my Str @a = @args.map(*.Str);
    return () if @a.first({ $_.contains('"') || $_.contains(/<[\r\n\x[0]]>/) });
    my Str $line = ($target.Str, |@a).map({ win-cmd-escape($_) }).join(' ');
    # token 以反斜杠结尾时 cmd 会把收尾引号吃掉（`C:\` 实测），补空格兜底。
    $line ~= ' ' if $line.ends-with('\\');
    ('cmd.exe', '/d', '/c', $line).List;
}

# 按 UTF-8 字节上限截断，但不切坏多字节字符。
# 先编码一次到字节串，再在字节层把切点回退到字符边界 —— 旧实现二分时
# 对每个候选前缀都重新 encode，1 MiB 输出要做 ~20 次整段编码。
sub clip-bytes(Str $s, Int $cap, Bool $trunc is rw --> Str) {
    return $s if $cap <= 0;
    my $buf = $s.encode('utf-8');
    return $s if $buf.elems <= $cap;
    $trunc = True;
    my Int $cut = $cap;
    # UTF-8 续字节形如 10xxxxxx：切点落在字符中间时退到该字符起始处。
    $cut-- while $cut > 0 && ($buf[$cut] +& 0xC0) == 0x80;
    my Str $cand = $buf.subbuf(0, $cut).decode('utf-8');
    my Int $g = $cand.chars;
    return $cand unless $g;
    # 字节层只能保证不切坏码位；再校准到 grapheme 边界（组合符 / 旗帜 /
    # ZWJ emoji），与旧实现按 `substr` grapheme 截断的结果保持一致。
    ($s.substr(0, $g) eq $cand) ?? $cand !! $s.substr(0, $g - 1);
}

# ── 异步句柄 ─────────────────────────────────────────────────────────
class Handle is export {
    has Proc::Async $.proc      is required;
    has Promise     $.promise   is required;
    has Channel     $.out-ch    is required;
    has Channel     $.err-ch    is required;
    has Instant     $.started   is required;
    has Int  $.timeout-ms = 0;
    has Int  $.max-bytes  = 0;
    has Str  $.op    = 'exec';
    has Str  $.exe   = '';
    has      $.argv = ();
    # ADR-0102：Windows .bat/.cmd 被改写为 `cmd.exe /d /c` 时的标记
    # （空串 = 未改写），wait() 把它如实写进 value 供调用方区分。
    has Str  $.win-cmd-fallback = '';
    has Bool $.cancelled is rw = False;
    has Bool $.timed-out is rw = False;
    # 0.93 / ADR-0028：`in-chunks` 喂 stdin 时的两种收尾。
    #   in-early   子进程先关了 stdin（head -1 / grep -q），**不是错误**，
    #              但必须立刻停喂，否则生成器会把整条流白跑完。
    #   feed-error 生成器自己抛了（只读来源被二次消费、解析半途失败）。
    has Bool $.in-early   is rw = False;
    has Str  $.feed-error is rw = '';
    has Promise $.feed-task is rw;      # 后台喂 stdin 的任务（wait 会等它收尾）

    # 真流式：调用方可以 .tap 逐块消费，而不是等进程结束
    method stdout(--> Supply) { $!out-ch.Supply }
    method stderr(--> Supply) { $!err-ch.Supply }

    method cancel(--> Bool) {
        # 只有仍 Planned 才能取消；被 kill 的 Promise 是 Broken，不是 Kept。
        return False unless $!promise.status ~~ Planned;
        $!cancelled = True;
        so try { $!proc.kill; True }
    }

    # 0.79.0：`&on-out` / `&on-err` 让调用方在进程还在跑时逐块消费输出
    # （Agent 的 stream 帧）。回调里抛异常只会让该路停止转发，不影响收结果。
    method wait(:&on-out, :&on-err --> Result) {
        # 先并发消费 stdout/stderr，再等进程。否则子进程输出超过管道缓冲时
        # 会阻塞，`max-bytes` 也只能在进程结束后才生效（无限输出会先吃内存）。
        my Str $raw-out = '';
        my Str $raw-err = '';
        my Bool $truncated = False;

        my $out-task = start {
            my Bool $emit-ok = True;
            # 只累计新块的字节数，别每块都对整串 encode；一旦超过上限截断
            # 一次即可，后续块只排空管道、不再攒（前 cap 字节已经定型）。
            my Int  $bytes = 0;
            my Bool $full  = False;
            loop {
                my $chunk;
                my Bool $got = so try { $chunk = $!out-ch.receive; True };
                last unless $got && $chunk.defined;
                my Str $piece = $chunk.Str;
                if $emit-ok && &on-out.defined {
                    $emit-ok = (try { on-out($piece); True }) // False;
                }
                if $!max-bytes > 0 {
                    unless $full {
                        my Int $n = $piece.encode('utf-8').elems;
                        if $bytes + $n > $!max-bytes {
                            $truncated = True;
                            $raw-out = clip-bytes($raw-out ~ $piece, $!max-bytes, $truncated);
                            $full = True;
                        }
                        else {
                            $raw-out ~= $piece;
                            $bytes += $n;
                        }
                    }
                }
                else {
                    $raw-out ~= $piece;
                }
            }
        };
        my $err-task = start {
            my Bool $emit-ok = True;
            my Int  $bytes = 0;
            my Bool $full  = False;
            loop {
                my $chunk;
                my Bool $got = so try { $chunk = $!err-ch.receive; True };
                last unless $got && $chunk.defined;
                my Str $piece = $chunk.Str;
                if $emit-ok && &on-err.defined {
                    $emit-ok = (try { on-err($piece); True }) // False;
                }
                if $!max-bytes > 0 {
                    unless $full {
                        my Int $n = $piece.encode('utf-8').elems;
                        if $bytes + $n > $!max-bytes {
                            $truncated = True;
                            $raw-err = clip-bytes($raw-err ~ $piece, $!max-bytes, $truncated);
                            $full = True;
                        }
                        else {
                            $raw-err ~= $piece;
                            $bytes += $n;
                        }
                    }
                }
                else {
                    $raw-err ~= $piece;
                }
            }
        };

        # ⚠ Raku 坑（实测）：sink 上下文的 `try { await $broken };` **不会**吞掉
        #   异常，脚本会直接终止；必须把 try 的结果赋值给变量，强制非 sink 上下文。
        if $!timeout-ms > 0 {
            my $any = (try {
                    await Promise.anyof($!promise, Promise.in($!timeout-ms / 1000));
                    True
                }) // False;
            # 只有仍 Planned 才算超时：Kept 是正常结束，Broken 是启动/执行失败。
            # 把 Broken 误判成超时会报出 code=124 且 err 为空（实测踩过）。
            if $!promise.status ~~ Planned {
                $!timed-out = True;
                self.cancel;
                my $settled = try { await $!promise; True };
            }
        }
        else {
            my $settled = try { await $!promise; True };
        }

        # 进程结束后 channel 会关闭；给 5s 护栏，防止某个平台异常收尾挂死。
        my $drain = start { await Promise.allof($out-task, $err-task); True };
        my $drained = (try {
                await Promise.anyof($drain, Promise.in(5));
                True
            }) // False;
        my Bool $drain-timeout = !($drain.status ~~ Kept);
        $truncated = True if $drain-timeout;

        # 喂 stdin 的后台任务：等它收尾再出结果，否则 `in-early` / `feed-error`
        # 是「看运气」的 —— 进程退出那一刻它可能还在写。2s 上限，绝不因为
        # 一个卡住的写入方把 Result 拖住。
        if $!feed-task.defined {
            my $joined = try { await Promise.anyof($!feed-task, Promise.in(2)); True } // False;
        }

        my Str $broken-msg = '';
        if $!promise.status ~~ Broken {
            $broken-msg = (try { $!promise.cause.Str } // '进程启动或执行失败');
        }

        # 正常情况下在上面的流式循环里已按 max-bytes 截断；这里再兜底一次。
        my Str $out = clip-bytes($raw-out, $!max-bytes, $truncated);
        my Str $err = clip-bytes($raw-err, $!max-bytes, $truncated);

        my $p = try { $!promise.result };
        my Int $exit = $p.defined ?? ($p.exitcode // 1) !! ($broken-msg.chars ?? 127 !! 1);
        my Int $code = $!timed-out ?? 124 !! ($!cancelled ?? 137 !! $exit);
        my Bool $ok  = !$!timed-out && !$!cancelled && $code == 0;
        $err ~= ($err.chars ?? "\n" !! '') ~ $broken-msg
            if $broken-msg.chars && !$!timed-out && !$!cancelled;

        my %info = exe        => $!exe,
                   argv       => $!argv.List,
                   timed-out  => $!timed-out,
                   cancelled  => $!cancelled,
                   truncated  => $truncated,
                   start-failed => ($broken-msg.chars > 0),
                   signal     => ($p.defined ?? ($p.signal // 0) !! 0),
                   out-bytes  => $out.encode('utf-8').elems,
                   err-bytes  => $err.encode('utf-8').elems;

        # 0.93：`:&in-chunks` 的两种收尾要能被调用方看见 —— 子进程提前关 stdin
        # 是正常的（`head -1`），生成器自己抛则是真问题，别混成同一个信号。
        %info<in-early>   = True if $!in-early;
        %info<feed-error> = $!feed-error if $!feed-error.chars;
        %info<win-cmd-fallback> = $!win-cmd-fallback if $!win-cmd-fallback.chars;

        Result.new(:$ok, :$code, :$out, :$err, :value(%info),
                   :op($!op), :elapsed(now - $!started))
    }
}

# ── Proc 门面 ────────────────────────────────────────────────────────
has Int $.max-bytes          = 1024 * 1024;
has Int $.default-timeout-ms = 30_000;
# 0.119.0 / V-314：子进程 spawn 后回调 pid（前端据此把命令放进独立 job，
# Ctrl-C 时只收命令子树、不重启引擎）。没设就什么都不做。
has Callable $!child-cb;

# 设置子进程回调（Server 启动时接上；nil = 不回调）。
method set-child-cb(Callable $cb --> Nil) { $!child-cb = $cb }

method spawn(Str $exe, *@args,
             IO::Path :$cwd,
             :%env,
             :$in,
             :&in-chunks,
             # 0.145.0 / V-349：stdin 直接接文件（`! --stdin FILE`）。
             # 内部仍走 in-chunks（边读边写、有背压），不把整份文件读进内存。
             # 收 Str 也行 —— 协议帧跨进程传不了 IO::Path 的容器语义。
             :$stdin-file,
             Int :$timeout-ms,
             Int :$max-bytes,
             Str :$op = 'exec',
             # 0.143.0 / V-347：管道各段用 False —— 整组的 pid 由
             # spawn-pipeline 一次性上报，逐段上报会让父进程的
             # `!drop-child-job` 把上一段连 job 一起关掉（= 杀掉）。
             Bool :$announce = True --> Handle) {

    X::Rakuish::Path.new(:detail("exec: 可执行文件不能为空")).throw
        unless $exe.chars;

    my IO::Path $sf = $stdin-file.defined ?? $stdin-file.IO !! Nil;

    # 三个 stdin 来源互斥。静默挑一个会让「我明明传了」变成静默丢数据。
    X::Rakuish::Unsupported.new(
        :detail('spawn: :in / :&in-chunks / :stdin-file 只能给一个'
                ~ '（整份写 / 边算边写 / 从文件读）')
    ).throw if ($in.defined ?? 1 !! 0) + (&in-chunks.defined ?? 1 !! 0)
              + ($sf.defined ?? 1 !! 0) > 1;

    # 文件来源在本地落成一个生成器，后面走**同一套** feed-task：
    # 16KB 攒块、`await write` 背压、子进程早关 stdin 时立刻停读。
    my &chunks = &in-chunks;
    if $sf.defined {
        &chunks = -> {
            gather {
                my $fh = open $sf, :bin;
                LEAVE { try { $fh.close } }
                loop {
                    my $buf = $fh.read(16384);
                    last unless $buf.defined && $buf.elems;
                    take $buf;
                }
            }
        };
    }

    my Str $child-cwd = $cwd.defined ?? $cwd.Str !! $*CWD.Str;
    my %child-env = %env.elems ?? %env.Hash !! %*ENV.Hash;
    my Bool $has-in = $in.defined || &chunks.defined;

    # ADR-0102：Windows .bat/.cmd 兜底 —— 找到 PATH 里的同名 .bat/.cmd 时
    # 改写为 `cmd.exe /d /c`，否则 CreateProcess 报 ENOENT（-4058）。
    # 改写只影响实际 spawn 的 argv；Handle 仍记原始 exe/argv，标记进 value。
    my Str $real-exe  = $exe;
    my @real-argv     = @args.List;
    my Str $fb-target = '';
    if $*DISTRO.is-win {
        my @fb = win-bat-fallback-argv($exe, @args);
        if @fb.elems {
            $real-exe  = @fb.shift;
            @real-argv = @fb.List;
            $fb-target = 'cmd.exe /d /c';
        }
    }

    my $proc = $has-in
        ?? Proc::Async.new($real-exe, |@real-argv, :w)
        !! Proc::Async.new($real-exe, |@real-argv);

    my $out-ch = $proc.stdout.Channel;
    my $err-ch = $proc.stderr.Channel;

    # cwd / env 只在子进程生效，宿主进程全局状态一个字节都不动
    my $promise = $proc.start(:cwd($child-cwd), :ENV(%child-env));

    # 0.119.0 / V-314：把 `!` 子进程的 pid 交给前端（child 帧）。Windows 上
    # Raku 给子进程建了独立进程组，控制台的 CTRL_C_EVENT 到不了命令；前端
    # 拿到 pid 后把这条命令单独放进 job，Ctrl-C 只收命令子树，引擎不重启。
    # 只有真正 spawn 出来的命令才回调（tty-exec 走自己的前台进程组语义）。
    # 0.143.0 / V-347：回调统一收 **List** —— 单条命令是 `($pid,)`，
    # 管道是整组 pid。父进程据此建**一个**命令级 job 收全部段。
    if $*DISTRO.is-win && $!child-cb.defined && $announce {
        my Int $cpid = 0;
        try { $cpid = $proc.pid.result.Int }
        try { $!child-cb(($cpid,)) } if $cpid > 0;
    }

    my $handle = Handle.new(
        :$proc, :$promise, :$out-ch, :$err-ch,
        :started(now),
        :timeout-ms($timeout-ms // $!default-timeout-ms),
        :max-bytes($max-bytes // $!max-bytes),
        :$op, :$exe, :argv(@args),
        :win-cmd-fallback($fb-target),
    );

    # stdin 写入不能阻塞 spawn：子进程不读 stdin 时，await write 会永久卡住，
    # 而 timeout 要等 Handle 返回后才生效。放到后台任务，wait()/cancel() 仍能工作。
    if &chunks.defined {
        # 0.93.0 / ADR-0028：生成器式 stdin。`&in-chunks` 是一个返回 Iterable 的
        # Callable，这里逐块 `await write` —— **await 就是背压**：子进程不读，
        # 生成器就停在下一个 pull-one 上，整条流不会被预先算进内存。
        $handle.feed-task = start {
            my Bool $feed-ok = True;
            my Bool $stop    = False;
            # 写一块 await 一块 = 背压；攒到 16KB 再写 = 别为每行付一次往返
            # （5 万行逐行写实测 2.9s，攒块之后只剩几百次 await）。
            my $write-buf = -> $b {
                my $w = try { $proc.write($b) };
                return False unless $w.defined;
                (try { await $w; True }) // False;
            };
            {
                CATCH { default { $feed-ok = False; $handle.feed-error = .message } }
                my $it = chunks().iterator;
                my $buf = Buf.new;
                loop {
                    my $chunk = $it.pull-one;
                    # `=:=` 在这里**不可靠**：IterationEnd 是 Mu 实例，被标量容器
                    # 包一层之后身份比较会失效（DuckDB 引擎 0.7x 就踩过同一个坑）。
                    last if $chunk ~~ IterationEnd;
                    $buf.append($chunk ~~ Blob ?? $chunk !! $chunk.Str.encode('utf-8'));
                    next if $buf.elems < 16384;
                    unless $write-buf($buf) {
                        # 子进程先关了 stdin（head -1 / grep -q）：合法收尾，
                        # 但必须**立刻停**，否则一条无限流会被白跑到底。
                        $handle.in-early = True;
                        $stop = True;
                        last;
                    }
                    $buf = Buf.new;
                }
                $handle.in-early = True if !$stop && $buf.elems && !$write-buf($buf);
            }
            $handle.feed-error = '喂 stdin 时生成器异常' if !$feed-ok && !$handle.feed-error.chars;
            try { $proc.close-stdin };
        }
    }
    elsif $has-in {
        my $bytes = $in ~~ Blob ?? $in !! $in.Str.encode('utf-8');
        start {
            try { await $proc.write($bytes) };
            try { $proc.close-stdin };
        }
    }

    $handle
}

# ── 引擎内管道（0.143.0 / V-347 / ADR-0056）───────────────────────────
# `! a | b | c` 的执行体。@stages = ((exe, @argv), …)。
#
# 为什么是 Channel 泵而不是 dup2：Rakudo 的 Proc::Async 自己建匿名管道、
# 句柄不可注入，所以「前一段 stdout → 后一段 stdin」只能在进程内搬。
# 取舍要写清楚，别假装它是内核管道：
#   · 只有 stdout 被串起来；stderr 各段独立收集后按段拼接；
#   · 退出码取**末段**（shell 默认语义），各段码在 value<stages>；
#   · 背压来自 `await write`，不是内核 64K 缓冲区 —— 消费端慢会吃内存；
#   · 早停（head -1）由 write 失败触发：立刻停泵并关下游 stdin。
method spawn-pipeline(@stages,
                      IO::Path :$cwd,
                      :%env,
                      :&on-out,
                      :&on-err,
                      Int :$timeout-ms,
                      Int :$max-bytes,
                      # 0.145.0 / V-349：`! --pipe` 的透传语义。
                      #   no-capture  末段输出只走 on-out，不攒进 Result.out；
                      #   pipefail    退出码取**最右**非零段（shell 的 pipefail）；
                      #   stdin-file  第 0 段的 stdin 从这个文件流式接入。
                      Bool :$no-capture = False,
                      Bool :$pipefail = False,
                      :$stdin-file --> Result) {

    X::Rakuish::Unsupported.new(:detail('pipeline 至少需要一段')).throw
        if @stages.elems < 1;

    my Int $cap = $max-bytes // $!max-bytes;
    my Int $tm  = $timeout-ms // $!default-timeout-ms;
    my Instant $started = now;

    my @specs;
    for @stages.kv -> $i, $st {
        my @parts = $st.List;
        my Str $exe = (@parts.shift // '').Str;
        X::Rakuish::Path.new(
            :detail("pipeline 第 {$i + 1} 段可执行文件为空")).throw unless $exe.chars;
        # ⚠ 必须落成**具体的 Str 列表**：`@parts.map(*.Str)` 是惰性 Seq，
        # 存进 @specs 后再用 `my ($exe, @args) = …` 解构，@args 会收集成
        # 「一个 Seq」而不是它的元素 —— 于是 `|@args` 只滑入一个列表参数，
        # Proc::Async 把整串当成单个 argv（实测 `cmd /c "echo hello"` 变成
        # 带引号的命令行，输出多出一个 `"`）。这里 eager 成 Array 再落 List。
        my Str @argv = @parts».Str;
        @specs.push(($exe, @argv.List));
    }

    # cwd / env 会话级下发，每段各自生效；超时**不**下放到单段（整条管道
    # 共用一个预算），否则第一段先超时会把还在正常工作的下游一起取消。
    my %base = :op<exec>, :timeout-ms(0), :announce(False);
    %base<cwd> = $cwd if $cwd.defined;
    %base<env> = %env if %env.elems;

    my @handles;
    my Str $start-err = '';
    {
        CATCH { default { $start-err = .message } }
        for @specs.kv -> $i, $sp {
            # 同上：第二项已经是具体 List，一次取一个，别再解构出嵌套列表。
            my Str $exe = $sp.List[0].Str;
            my @args    = $sp.List[1].List;
            my %o = %base.Hash;
            # 段间接线复用 ADR-0028 的生成器式 stdin，而不是另写一套泵：
            # 下游的 feed-task 逐块 `await write`（背压），上游 EOF 时自动
            # close-stdin；下游先关（head -1）时 in-early 立刻停止拉取。
            if $i == 0 && $stdin-file.defined {
                # `--stdin FILE`：首段不吃继承来的 stdin，改从文件流式接入。
                %o<stdin-file> = $stdin-file;
            }
            elsif $i > 0 {
                my $up = @handles[$i - 1];
                %o<in-chunks> = -> {
                    gather {
                        loop {
                            my $c;
                            last unless (try { $c = $up.out-ch.receive; True }) // False;
                            last unless $c.defined;
                            take $c;
                        }
                    }
                };
            }
            @handles.push(self.spawn($exe, |@args, |%o));
        }
    }
    unless @handles.elems == @specs.elems {
        try { @handles>>.cancel };
        return Result.new(
            :!ok, :code(127), :op<exec>,
            :err($start-err.chars ?? $start-err !! '管道启动失败'),
            :value({ pipeline => True, stages => (), 'start-failed' => True }),
            :elapsed(now - $started));
    }

    # Windows：一次把整组 pid 交给前端。逐段回调会让父进程的
    # `!drop-child-job` 在收养下一段时关掉上一段的 job —— 而
    # KILL_ON_JOB_CLOSE 下关句柄就是终止进程。
    if $*DISTRO.is-win && $!child-cb.defined {
        my @pids;
        for @handles -> $h {
            my Int $p = 0;
            try { $p = $h.proc.pid.result.Int }
            @pids.push($p) if $p > 0;
        }
        try { $!child-cb(@pids.List) } if @pids.elems;
    }

    # stderr 各段一个收集任务 —— 不能与 stdout 泵抢同一个 Channel。
    my @err-tasks = @handles.map: -> $h {
        start {
            my Str $s = '';
            loop {
                my $c;
                last unless (try { $c = $h.err-ch.receive; True }) // False;
                last unless $c.defined;
                my Str $piece = $c.Str;
                try { on-err($piece) } if &on-err.defined;
                $s ~= $piece;
            }
            $s
        }
    };

    # 末段 stdout：边跑边交给 on-out（流式），同时按上限攒一份。
    my Str $out = '';
    my Bool $truncated = False;
    my Int $out-bytes = 0;      # 已攒的 UTF-8 字节数（cap=0 表示不限）
    my Bool $out-full = False;  # 已达上限，后续块只排空不再攒
    my $last = @handles[*-1];
    my $out-task = start {
        my Bool $emit-ok = True;
        loop {
            my $chunk;
            last unless (try { $chunk = $last.out-ch.receive; True }) // False;
            last unless $chunk.defined;
            my Str $piece = $chunk.Str;
            if $emit-ok && &on-out.defined {
                $emit-ok = (try { on-out($piece); True }) // False;
            }
            # 0.145.0 / V-349：透传时一个字节都不攒 —— 输出已经由 on-out
            # 直写终端，再攒一份只会白吃内存、还会诱使调用方重放。
            unless $no-capture {
                if $cap > 0 {
                    unless $out-full {
                        my Int $n = $piece.encode('utf-8').elems;
                        if $out-bytes + $n > $cap {
                            $truncated = True;
                            $out = clip-bytes($out ~ $piece, $cap, $truncated);
                            $out-full = True;
                        }
                        else {
                            $out ~= $piece;
                            $out-bytes += $n;
                        }
                    }
                }
                else {
                    $out ~= $piece;
                }
            }
        }
    };

    # 整条管道共用一个超时预算。
    my Bool $timed-out = False;
    my $all = Promise.allof(@handles.map(*.promise));
    if $tm > 0 {
        my $settled = try {
            await Promise.anyof($all, Promise.in($tm / 1000));
            True
        } // False;
        if $all.status ~~ Planned {
            $timed-out = True;
            try { @handles>>.cancel };
            my $forced = try { await Promise.anyof($all, Promise.in(2)); True } // False;
        }
    }
    else {
        my $settled = try { await $all; True } // False;
    }

    # 收尾护栏：drain 可能在异常平台行为下挂住，给 5s。
    my $drain-all = start { try { await Promise.anyof($out-task, Promise.in(5)); True }; True };
    my $drain-done = try { await Promise.anyof($drain-all, Promise.in(5)); True } // False;
    $truncated = True if $out-task.status ~~ Planned;

    my Str $err = '';
    for @err-tasks -> $t {
        my $joined = try { await Promise.anyof($t, Promise.in(5)); True } // False;
        my Str $s = ($t.status ~~ Kept) ?? ($t.result // '').Str !! '';
        $err ~= ($err.chars ?? "\n" !! '') ~ $s if $s.chars;
    }

    # 启动失败（exe 不存在）在 Proc::Async 里是 Broken promise，不是异常。
    my Str $broken = '';
    for @handles -> $h {
        if $h.promise.status ~~ Broken {
            $broken = (try { $h.promise.cause.Str } // '进程启动或执行失败');
            last;
        }
    }
    $err ~= ($err.chars ?? "\n" !! '') ~ $broken if $broken.chars && !$timed-out;

    my @stage-info;
    my Int $last-code = 0;
    # 0.145.0 / V-349：pipefail = 取**最右**非零段。按段序覆盖，最后留下的
    # 就是最靠右的那个非零码；全零时仍是 0。
    my Int $fail-code = 0;
    for @specs.kv -> $i, $sp {
        my $p = try { @handles[$i].promise.result };
        # 0.144.0 / V-348：被信号收掉的进程没有 exitcode（Nil），旧代码一律记 1
        # —— Ctrl-C 收尾时用户看到来路不明的 exit=1。改成 128+信号（SIGINT → 130），
        # 与 shell 的约定一致；取不到码的其余异常情况仍记 1。
        my Int $ec = 127;
        if $p.defined {
            my $xc = $p.exitcode;
            if $xc.defined {
                $ec = $xc.Int;
            }
            else {
                my $sig = try { $p.signal };
                $ec = ($sig.defined && $sig.Int > 0) ?? (128 + $sig.Int) !! 1;
            }
        }
        $last-code = $ec if $i == @specs.end;
        $fail-code = $ec if $ec != 0;
        @stage-info.push(%( exe => $sp[0], argv => $sp[1].List,
                            code => $ec, ok => ($ec == 0) ));
    }
    my Int $code = $pipefail ?? $fail-code !! $last-code;
    $code = 124 if $timed-out;

    Result.new(
        :ok(!$timed-out && $code == 0), :$code, :$out, :$err, :op<exec>,
        :value({ pipeline => True, stages => @stage-info.List,
            truncated => $truncated, 'start-failed' => ($broken.chars > 0) }),
        :elapsed(now - $started));
}

# 0.90.0 / ADR-0024：`&on-out` / `&on-err` 把块在**进程还在跑时**交给调用方
# （`!` 的流式输出）。不传时行为与 0.89 完全一致：全部收完再返回。
method exec(Str $exe, *@args, :&on-out, :&on-err, *%opts --> Result) {
    my $handle;
    my Str $start-err = '';
    {
        CATCH { default { $start-err = .message } }
        $handle = self.spawn($exe, |@args, |%opts);
    }
    return Result.new(:!ok, :code(127), :op<exec>, :err($start-err),
                      :value({ exe => $exe, argv => @args.List }))
        unless $handle.defined;
    $handle.wait(:&on-out, :&on-err)
}

# ── 交互式子进程直通（0.70 / ADR-0007）──────────────────────────────
# 与 exec() 的根本差别：不捕获输出、不设超时、把当前 TTY 的三条标准流
# 直接交给子进程。适用于嵌套 REPL / 编辑器 / 分页器等「自己会结束」的程序。
# 默认 exec() 一行未改；这里也不是后台 job（同步等待，结束即返回）。
method tty-exec(Str $exe, *@args,
                IO::Path :$cwd,
                :%env,
                Str :$op = 'tty-exec',
                *%_ --> Result) {

    # V-116：非 TTY 一律拒绝，绝不在管道里塞控制序列或无限等待 stdin。
    X::Rakuish::Unsupported.new(
        :detail('交互式命令需要 stdin 与 stdout 都是 TTY；管道/脚本请用 exec(...)（ADR-0007）')
    ).throw unless (so try { $*IN.t }) && (so try { $*OUT.t });

    X::Rakuish::Path.new(:detail('tty-exec: 可执行文件不能为空')).throw
        unless $exe.chars;

    my Str $child-cwd = $cwd.defined ?? $cwd.Str !! $*CWD.Str;
    my %child-env = %env.elems ?? %env.Hash !! %*ENV.Hash;

    # 0.72.4：交接前保存宿主 termios。此刻 prompt() 已 leave-raw-mode，
    # 取到的是规范态；必须在把终端交出去之前取，否则存的是子进程污染态。
    # 正常路径显式恢复一次（让 Result 拿到准确标记），LEAVE 幂等兜底
    # 异常 / 早退路径；全部走 try，快照失败绝不毁掉直通本身。
    my $tty-fd = (try { $*IN.native-descriptor } // -1);
    my $term-saved = self.termios-snapshot($tty-fd);
    my Bool $term-restored = False;
    my $sig-tap;

    # 0.73.0：进程组交接状态（V-175 / ADR-0010）。
    # $jc-active 的含义是「本次真的把子进程放进独立进程组**并且**切了前台」，
    # 任何一步失败都置 False 并把原因写进 $jc-reason —— 不假装成功。
    my Bool $jc-active   = False;
    my Bool $fg-restored = False;
    my Int  $my-pgid     = 0;
    my Int  $child-pgid  = 0;
    my Any  $ttou-old    = Nil;
    my Str  $jc-reason   = '';
    my Bool $need-chdir  = False;
    my Bool $spawned     = False;

    my Str $run-err = '';
    my Int $code = 127;
    my Int $sig  = 0;
    my Str $fb-target = '';   # ADR-0102：.bat/.cmd 改写标记（空 = 未改写）

    # LEAVE 是块级 phaser：非 TTY 守卫在方法开头抛异常时同样会触发，此时
    # 各状态还是类型对象。所有恢复动作都用 .defined / 布尔短路兜住，绝不
    # 让恢复动作覆盖原本的 X::Rakuish::Unsupported 异常消息。
    # 顺序有讲究：前台还给宿主 → 还原 SIGTTOU → 恢复 termios。termios 用
    # DRAIN 会丢弃排队输入，在后台做既无意义又容易踩 SIGTTOU。
    LEAVE {
        try { $sig-tap.close } if $sig-tap.defined;
        try {
            if $jc-active && !$fg-restored {
                $fg-restored = Rakuish::Sys::PosixSpawn::set-foreground($tty-fd, $my-pgid);
            }
        }
        try { Rakuish::Sys::PosixSpawn::restore-sigttou($ttou-old) };
        try {
            $term-restored = self.termios-restore($term-saved, $tty-fd)
                if $term-saved.defined && !$term-restored;
        }
    }

    # 先刷出 prompt / hint，再把终端交出去。
    try { $*OUT.flush };
    try { $*ERR.flush };

    my Instant $t0 = now;

    # ── 路径选择（V-175）────────────────────────────────────────────
    # POSIX 上优先用 posix_spawnp 做进程组交接；只有「能力确实缺失」才降级
    # 回 Proc::Async（父子同组 + SIGINT tap），并在 value 里如实标记原因。
    if !$*DISTRO.is-win {
        $need-chdir = $child-cwd ne $*CWD.Str;
        if $need-chdir {
            # 相对路径 / 冗余分隔符不该触发 chdir 动作，先做一次绝对化比较。
            my Str $abs-want = (try { $child-cwd.IO.absolute.Str }) // $child-cwd;
            my Str $abs-now  = (try { $*CWD.absolute.Str }) // $*CWD.Str;
            $need-chdir = $abs-want ne $abs-now;
        }
        if $need-chdir
           && !(try { Rakuish::Sys::PosixSpawn::addchdir-available } // False) {
            $jc-reason = 'posix_spawn_file_actions_addchdir_np 不可用'
                       ~ '（glibc < 2.29 / macOS < 10.15），无法在 spawn 时切换 cwd';
        }
        else {
            $jc-active = True;
        }
    }
    else {
        $jc-reason = 'Windows 没有 POSIX 前台进程组，Ctrl-C 由 SIGINT tap 兜住';
    }

    # ── POSIX：进程组交接 ───────────────────────────────────────────
    if $jc-active {
        # 交接后父进程就是后台进程，tcsetpgrp 会吃 SIGTTOU —— 必须**真**
        # SIG_IGN。用 Raku 的 signal().tap 是捕获语义，会让恢复那次调用
        # 返回 ENOTTY（ADR-0010 §2.3）。
        $ttou-old = Rakuish::Sys::PosixSpawn::ignore-sigttou();
        $my-pgid  = Rakuish::Sys::PosixSpawn::group-of(0);

        # 交接窗口（spawn 之后、切前台之前）前台仍是父进程组，用户此刻按
        # Ctrl-C 会打到宿主。先挂 tap 兜住，切前台成功后立刻摘掉 —— 正常
        # 运行期间**不依赖** tap，那只是这个微秒级窗口的保险。
        $sig-tap = try { signal(SIGINT).tap(-> $ { }) };

        my $sp = try {
            Rakuish::Sys::PosixSpawn::spawn-in-group(
                $exe, @args.List, %child-env, $child-cwd, $need-chdir)
        };

        if !$sp.defined {
            # NativeCall 完全不可用（异常）：退回原路径，行为等同 0.72.x。
            $jc-active = False;
            $jc-reason = 'posix_spawn 不可用，已回退到 Proc::Async（同组语义）';
        }
        elsif $sp<rc> == 0 {
            $spawned    = True;
            $child-pgid = Rakuish::Sys::PosixSpawn::group-of($sp<pid>.Int);
            if $child-pgid > 0
               && Rakuish::Sys::PosixSpawn::set-foreground($tty-fd, $child-pgid) {
                try { $sig-tap.close };
                $sig-tap = Nil;
            }
            else {
                # 切前台失败：保留 SIGINT tap 兜住宿主，如实退回同组语义。
                $jc-active = False;
                $jc-reason = 'tcsetpgrp 失败，Ctrl-C 仍会打到整个进程组';
            }
            my %w = Rakuish::Sys::PosixSpawn::wait-exit($sp<pid>.Int);
            $sig  = %w<sig>.Int;
            $code = %w<signaled> ?? (128 + $sig) !! (%w<reaped> ?? %w<exit>.Int !! 1);
        }
        else {
            $spawned = True;              # 已尝试启动，不再回退重跑
            $code = 127;
            my Int $rc = $sp<rc>.Int;
            $run-err = $rc == 2
                ?? "子进程启动失败: 找不到可执行文件 $exe"
                !! "子进程启动失败: posix_spawnp rc=$rc（阶段 $sp<stage>）";
        }
    }

    # ── 老路径：Proc::Async（Windows / 降级）────────────────────────
    if !$spawned {
        # ADR-0102：Windows .bat/.cmd 兜底（与 spawn 同款）。TTY 直通把
        # 终端借给 cmd.exe 解释执行 .bat，Result 仍按原始 exe 汇报。
        my Str $real-exe  = $exe;
        my @real-argv     = @args.List;
        if $*DISTRO.is-win {
            my @fb = win-bat-fallback-argv($exe, @args);
            if @fb.elems {
                $real-exe  = @fb.shift;
                @real-argv = @fb.List;
                $fb-target = 'cmd.exe /d /c';
            }
        }
        my $proc = Proc::Async.new($real-exe, |@real-argv);
        my Str $bind-err = '';
        {
            CATCH { default { $bind-err = .message } }
            $proc.bind-stdin($*IN);
            $proc.bind-stdout($*OUT);
            $proc.bind-stderr($*ERR);
        }
        if $bind-err.chars {
            $term-restored = self.termios-restore($term-saved, $tty-fd)
                if $term-saved.defined;
            return Result.new(:!ok, :code(127), :op($op),
                              :err('TTY 绑定失败: ' ~ $bind-err),
                              :value({ exe => $exe, argv => @args.List, tty => False,
                    termios-restored => $term-restored,
                    job-control => False,
                    'job-control-reason' => $jc-reason,
                    'fg-restored' => False, pgid => 0 }));
        }

        # 等待期间吞掉父进程的 SIGINT：Ctrl-C 属于前台子进程，不能把宿主
        # REPL 一起带走。LEAVE 关闭 tap 后恢复默认行为。
        $sig-tap = try { signal(SIGINT).tap(-> $ { }) };

        my $p = Nil;
        {
            CATCH { default { $run-err = '子进程启动失败: ' ~ .message } }
            my $promise = $proc.start(:cwd($child-cwd), :ENV(%child-env));
            $p = await $promise;         # 故意不设超时：交互时长由用户决定
        }
        $code = $p.defined ?? ($p.exitcode // 1) !! 127;
        $sig  = $p.defined ?? ($p.signal // 0) !! 0;
    }

    # 前台还给宿主（POSIX 分支）。放在 termios 恢复之前：DRAIN 会丢弃排队
    # 输入，而且后台进程改终端属性会踩 SIGTTOU。
    if $jc-active && !$fg-restored {
        $fg-restored = Rakuish::Sys::PosixSpawn::set-foreground($tty-fd, $my-pgid);
    }
    $term-restored = self.termios-restore($term-saved, $tty-fd)
        if $term-saved.defined;

    my Duration $d = now - $t0;
    my Bool $ok = $code == 0 && !$run-err.chars;

    # 子进程输出不进 Result（无法捕获，也不该伪造）。只给一行交接摘要，
    # 前导换行把光标从嵌套 REPL 的任意列拉回行首。
    my Str $summary = sprintf("\n↩ %s 已退出 · code=%d · %.2fs",
                              $exe, $code, $d.Num);
    my %info = exe       => $exe,
               argv      => @args.List,
               tty       => True,
               timed-out => False,
               exit      => $code,
               signal    => $sig,
               elapsed   => ~$d,
               termios-restored => $term-restored,
               job-control      => so $jc-active,
               fg-restored      => $fg-restored,
               pgid             => $child-pgid;
    %info<job-control-reason> = $jc-reason if $jc-reason.chars;
    %info<win-cmd-fallback>   = $fb-target if $fb-target.chars;

    Result.new(:$ok, :$code, :op($op),
               :out($run-err.chars ?? '' !! $summary),
               :err($run-err), :value(%info), :elapsed($d))
}

# ── 后台作业 / 前台带回（0.96 / ADR-0031，POSIX-only）────────────────
# 与 tty-exec 的差别只在「谁持有终端、什么时候返回」：
#   tty-exec  切前台 → 同步等 → 收回前台（一个整块）
#   bg-exec   不切前台 → 立即返回 job id（子进程继承终端 fd，直接写）
#   fg(id)    切前台 → SIGCONT → 等到退出或再次被停 → 收回前台
#   bg(id)    SIGCONT，前台不动
# 三者共用 posix_spawn 的进程组语义，共用 SIGTTOU 真忽略的坑（ADR-0010 §2.3）。
# Windows 没有前台进程组：这些方法一律返回 code=127 + 明确原因，绝不退化成
# 「看起来能跑」的捕获式后台（那是 Sys.spawn 的职责，语义不同）。

method !jc-unavailable(Str $op --> Result) {
    Result.new(:!ok, :code(127), :op($op),
               :err("作业控制是 POSIX-only：Windows 没有前台进程组（ADR-0010 §3）。"
                    ~ "要后台捕获输出请用 spawn()/jobs()"))
}

# 起一个后台作业：进程组切好、**前台不交给它**，立即返回。
# 子进程继承 fd 0/1/2，输出直接进终端（shell 的 `cmd &` 语义）。
# :job-table 由 Sys 注入；登记后调用方用 fg/bg 操作。
method bg-exec(Str $exe, *@args, :$job-table, IO::Path :$cwd,
               :%env, Str :$op = 'bg-exec', *%_ --> Result) {
    return self!jc-unavailable($op) if $*DISTRO.is-win;
    X::Rakuish::Path.new(:detail('bg-exec: 可执行文件不能为空')).throw
        unless $exe.chars;
    X::Rakuish::Unsupported.new(
        :detail('bg-exec 需要作业表（父进程 Session 注入）')
    ).throw unless $job-table.defined;

    my Str $child-cwd = $cwd.defined ?? $cwd.Str !! $*CWD.Str;
    my %child-env = %env.elems ?? %env.Hash !! %*ENV.Hash;
    my Bool $need-chdir = False;
    my Str $abs-want = (try { $child-cwd.IO.absolute.Str }) // $child-cwd;
    my Str $abs-now  = (try { $*CWD.absolute.Str }) // $*CWD.Str;
    $need-chdir = $abs-want ne $abs-now;

    if $need-chdir
       && !(try { Rakuish::Sys::PosixSpawn::addchdir-available } // False) {
        return Result.new(:!ok, :code(127), :op($op),
            :err('posix_spawn_file_actions_addchdir_np 不可用，无法在 spawn 时切 cwd'));
    }

    my $sp = try {
        Rakuish::Sys::PosixSpawn::spawn-in-group(
            $exe, @args.List, %child-env, $child-cwd, $need-chdir)
    };
    unless $sp.defined && $sp<rc> == 0 {
        my Int $rc = ($sp // %())<rc> // -1;
        return Result.new(:!ok, :code(127), :op($op),
            :err("后台作业启动失败: posix_spawnp rc={$rc}" ~
                 ($rc == 2 ?? "（找不到 $exe）" !! '')));
    }

    my Int $pid  = $sp<pid>.Int;
    my Int $pgid = Rakuish::Sys::PosixSpawn::group-of($pid);
    my Str $cmd = ($exe, |@args).join(' ');
    my Int $id  = $job-table.add(:$pid, :$pgid, :$cmd, :$exe);

    Result.new(:ok, :code(0), :op($op),
               :out("[$id] {$pid} {$exe}\n"),
               :value({ job => $id, pid => $pid, pgid => $pgid,
            cmd => $cmd, state => 'running' }))
}

# 把作业带回前台并等待。Ctrl-Z（SIGTSTP）停住时**不卡死**：收回前台、
# 把作业标记为 stopped 返回，调用者可以再 fg 或 bg 它。
# 轮询 wait-state 而不是装 SIGCHLD handler —— 后者会和 Rakudo 的回收抢信号。
method fg(Int $id, :$job-table, Str :$op = 'fg', *%_ --> Result) {
    return self!jc-unavailable($op) if $*DISTRO.is-win;
    X::Rakuish::Unsupported.new(:detail('fg 需要作业表')).throw
        unless $job-table.defined;
    my %j = $job-table.get($id);
    return Result.new(:!ok, :code(127), :op($op), :err("没有这个作业: [$id]"))
        unless %j<id>:exists;
    return Result.new(:!ok, :code(127), :op($op),
                      :err("作业 [$id] 已结束"))
        if $job-table.state($id) eq 'done';

    my Int $pgid = %j<pgid>.Int;
    my Int $pid  = %j<pid>.Int;
    my Int $tty-fd = (try { $*IN.native-descriptor } // -1);
    my Int $my-pgid = Rakuish::Sys::PosixSpawn::group-of(0);

    # 真 SIG_IGN：后台调 tcsetpgrp 会吃 SIGTTOU（ADR-0010 §2.3）。
    my $ttou-old = Rakuish::Sys::PosixSpawn::ignore-sigttou();
    my Bool $fg-done = False;
    my Bool $took-fg = False;
    LEAVE {
        # 无论退出、Ctrl-Z、异常，前台都要还给宿主。
        Rakuish::Sys::PosixSpawn::set-foreground($tty-fd, $my-pgid)
            if $took-fg && !$fg-done;
        Rakuish::Sys::PosixSpawn::restore-sigttou($ttou-old);
    }

    unless Rakuish::Sys::PosixSpawn::set-foreground($tty-fd, $pgid) {
        return Result.new(:!ok, :code(127), :op($op),
                          :err("切前台失败（pgid=$pgid），作业未带回"));
    }
    $took-fg = True;
    Rakuish::Sys::PosixSpawn::signal-group($pgid, SIGCONT.Int);
    $job-table.set-state($id, 'running');

    my Str $final = 'running';
    my Int $exit-code = -1;
    my Int $sig = 0;
    loop {
        my %w = Rakuish::Sys::PosixSpawn::wait-state($pid);
        given %w<state> {
            when 'stopped' {
                $final = 'stopped';
                $job-table.set-state($id, 'stopped');
                last;
            }
            when 'exited' | 'signaled' {
                $final = %w<state>;
                $exit-code = %w<exit>;
                $sig = %w<sig>;
                $job-table.set-state($id, 'done');
                $job-table.remove($id);
                last;
            }
            when 'gone' {
                $final = 'done';
                $job-table.remove($id);
                last;
            }
        }
        sleep 0.05;
    }

    $fg-done = True;
    Rakuish::Sys::PosixSpawn::set-foreground($tty-fd, $my-pgid);
    my Int $code = $final eq 'stopped' ?? 0
                 !! ($sig != 0 ?? 128 + $sig !! ($exit-code < 0 ?? 1 !! $exit-code));
    my Str $out = $final eq 'stopped'
        ?? "[$id] 已挂起，回到前台。用 fg($id) 继续或 bg($id) 后台跑\n"
        !! "[$id] 已结束 · code={$code}\n";
    # ok 表示「fg 这个动作成功完成」，不是「子进程退出码为 0」——
    # 后者在 code 字段里，由调用方判断。作业 exit 7 时 fg 依然成功。
    Result.new(:ok, :$code, :op($op),
               :$out, :value({ job => $id, state => $final,
            exit => $exit-code, signal => $sig,
            'fg-restored' => True }))
}

# 让挂起的作业在后台继续跑，不动前台。
method bg(Int $id, :$job-table, Str :$op = 'bg', *%_ --> Result) {
    return self!jc-unavailable($op) if $*DISTRO.is-win;
    X::Rakuish::Unsupported.new(:detail('bg 需要作业表')).throw
        unless $job-table.defined;
    my %j = $job-table.get($id);
    return Result.new(:!ok, :code(127), :op($op), :err("没有这个作业: [$id]"))
        unless %j<id>:exists;
    return Result.new(:!ok, :code(127), :op($op),
                      :err("作业 [$id] 已结束"))
        if $job-table.state($id) eq 'done';

    my Bool $ok = Rakuish::Sys::PosixSpawn::signal-group(%j<pgid>.Int, SIGCONT.Int);
    $job-table.set-state($id, 'running') if $ok;
    Result.new(:ok($ok), :code($ok ?? 0 !! 127), :op($op),
               :out($ok ?? "[$id] 已在后台继续\n" !! ''),
               :err($ok ?? '' !! "SIGCONT 失败（pgid={%j<pgid>}）"),
               :value({ job => $id, state => $ok ?? 'running' !! %j<state> }))
}

# ── PTY 能力探测（0.72.2 / R-1）──────────────────────────────────────
# `Proc::Async.new` 用 `*%_` 吞掉未知命名参数：旧 Rakudo 传 :pty 不报错、
# 不生效。只靠 META6 拦不住（zef 没有可靠的 Rakudo 下限字段），所以做
# 「版本 + 真 isatty 探针」双检，结果按进程缓存一次。
# 该方法是 public 且可被子例覆盖，便于在测试里注入「不支持」而无需装旧版。
my $PTY-CAPABILITY;
my Lock $PTY-LOCK .= new;

method pty-capability(--> Hash) {
    $PTY-LOCK.protect({
        $PTY-CAPABILITY //= self!probe-pty-capability();
        $PTY-CAPABILITY
    })
}

method !probe-pty-capability(--> Hash) {
    my $ver = try { $*RAKU.compiler.version };
    return %(
        capable => False,
        version => ($ver.defined ?? ~$ver !! 'unknown'),
        reason  => 'Rakudo 版本未知或低于 2025.12（:pty 从 2025.12 起提供）',
    ) unless $ver.defined && $ver >= v2025.12;

    # 真探针：让子进程自己报告 $*OUT.t。:pty 被吞掉时会打印 PTY-NO。
    my Bool $probe-ok = False;
    my Str  $probe-reason = 'isatty 探针失败';
    my $probe-tap;
    {
        CATCH { default { $probe-reason = .message } }
        my $probe = Proc::Async.new(
            $*EXECUTABLE.Str, '-e',
            'print $*OUT.t ?? "RAKUISH-PTY-OK" !! "RAKUISH-PTY-NO"',
            :pty(:cols(80), :rows(24)),
        );
        my Str $probe-out = '';
        my $probe-done = Promise.new;
        $probe-tap = $probe.stdout.tap(
            -> $c { $probe-out ~= $c.Str },
            done => { try { $probe-done.keep(True) } },
            quit => -> $ex { try { $probe-done.keep(True) } },
        );
        my $started = $probe.start;
        await Promise.anyof($started, Promise.in(3));
        if $started.status ~~ Planned {
            try { $probe.kill('SIGKILL') };
            try { await $started };
        }
        await Promise.anyof($probe-done, Promise.in(0.5));
        $probe-ok = $probe-out.contains('RAKUISH-PTY-OK')
                    && !$probe-out.contains('RAKUISH-PTY-NO');
        $probe-reason = ':pty 未生效，子进程没有看到 TTY' unless $probe-ok;
    }
    try { $probe-tap.close } if $probe-tap.defined;

    %(
        capable => $probe-ok,
        version => ~$ver,
        reason  => ($probe-ok ?? '' !! $probe-reason),
    )
}

# PTY 捕获：子进程看到一个真正的终端，但 stdout 由父进程捕获。
# 适用于 Agent 的“跑一个交互式程序并拿回输出”，不提供实时 stdin。
method pty-exec(Str $exe, *@args,
                IO::Path :$cwd,
                :%env,
                Int :$timeout-ms = 30_000,
                Int :$max-bytes = 1024 * 1024,
                Int :$cols = 80,
                Int :$rows = 24,
                Bool :$strip-ansi = True,
                Str :$op = 'pty-exec' --> Result) {

    X::Rakuish::Path.new(:detail('pty-exec: 可执行文件不能为空')).throw
        unless $exe.chars;

    # 0.72.2 / R-1：绝不把「可能是 PTY」写成「一定是 PTY」。
    my %cap = self.pty-capability();
    unless %cap<capable> {
        return Result.new(:!ok, :code(127), :op($op),
            :err("PTY 不可用: {%cap<reason>}；需要 Rakudo ≥ 2025.12 且 :pty 生效"),
            :value({
                exe => $exe, argv => @args.List,
                pty => False, tty => False,
                pty-capable => False, reason => %cap<reason>,
            }));
    }

    my Str $child-cwd = $cwd.defined ?? $cwd.Str !! $*CWD.Str;
    my %child-env = %env.elems ?? %env.Hash !! %*ENV.Hash;

    my $p = Proc::Async.new(
        $exe, |@args,
        :pty(:cols($cols), :rows($rows)),
    );

    # 0.72.2 / R-3：tap 内只做 O(chunk) 的追加与计数，不再反复拼接全量
    # 字符串；超过硬上限后停止累积但继续消费，内存有界。
    my @chunks;
    my Int  $raw-bytes = 0;
    my Bool $overflow = False;
    my Int  $hard-cap = $max-bytes > 0 ?? ($max-bytes * 4) !! (4 * 1024 * 1024);
    my $stdout-done = Promise.new;
    my $tap = $p.stdout.tap(
        -> $chunk {
        my Str $piece = $chunk.Str;
        $raw-bytes += $piece.encode('utf-8').elems;
        if $max-bytes > 0 && $raw-bytes > $hard-cap {
            $overflow = True;
        }
        else {
            @chunks.push($piece);
        }
    },
        done => { try { $stdout-done.keep(True) } },
        quit => -> $ex { try { $stdout-done.keep(True) } },
    );

    my $started;
    my Str $start-err = '';
    {
        CATCH { default { $start-err = .message } }
        $started = $p.start(:cwd($child-cwd), :ENV(%child-env));
    }
    unless $started.defined {
        try { $tap.close };
        return Result.new(:!ok, :code(127), :op($op),
                          :err("PTY 启动失败: {$start-err}"));
    }

    my Bool $timed-out = False;
    if $timeout-ms > 0 {
        await Promise.anyof($started, Promise.in($timeout-ms / 1000));
        if $started.status ~~ Planned {
            $timed-out = True;
            try { $p.kill('SIGKILL') };
            my $settled = try { await $started; True };
        }
    }
    else {
        my $settled = try { await $started; True };
    }

    # 0.72.2：等 stdout Supply 真正 done/quit（所有 chunk 已交付），
    # 0.5s 只是异常兜底；不再靠固定 sleep 赌最后一块。全量回归下
    # 400KB 输出曾因时间窗不足而少收，这里从机制上消除竞态。
    await Promise.anyof($stdout-done, Promise.in(0.5));
    $overflow = True unless $stdout-done.status ~~ Kept;

    my $proc = Nil;
    $proc = try { $started.result } if $started.status ~~ Kept;
    my Int $code = $timed-out ?? 124
        !! ($proc.defined ?? ($proc.exitcode // 1) !! 127);
    my Bool $ok = !$timed-out && $code == 0;

    # 先对完整输出剥离控制序列，再按 UTF-8 安全截断：控制序列既不占
    # max-bytes 配额，也不会被截成半截残留（Linux 实测 0.72.1 会留 `[31`）。
    my Str $raw   = @chunks.join;
    my Str $clean = $strip-ansi ?? strip-terminal-controls($raw) !! $raw;
    my Bool $truncated = $overflow;
    my Str $out = $max-bytes > 0
        ?? clip-bytes($clean, $max-bytes, $truncated)
        !! $clean;
    my Str $err = $timed-out ?? 'PTY 请求超时' !! '';
    try { $tap.close };

    Result.new(:$ok, :$code, :$op, :$out, :$err,
        :value({
            exe => $exe,
            argv => @args.List,
            tty => True,
            pty => True,
            pty-capable => True,
            'stderr-merged' => True,
            'stdin-unavailable' => True,
            'strip-ansi' => $strip-ansi,
            timed-out => $timed-out,
            truncated => $truncated,
            cols => $cols,
            rows => $rows,
        }),
    );
}

method wait(
    Handle $h,
    :&on-out,
    :&on-err,
    --> Result
) { $h.wait(:&on-out, :&on-err) }
method cancel(Handle $h --> Bool) { $h.cancel }
