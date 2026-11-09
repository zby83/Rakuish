unit class Rakuish::V3::Sys::Proc;

# Rakuish::V3::Sys::Proc —— API v3 的进程 API（ADR-0001 / Phase 2）。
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

use Rakuish::V3::Result;

# 按 UTF-8 字节上限截断，但不切坏多字节字符（二分找最大安全前缀）。
sub clip-bytes(Str $s, Int $cap, Bool $trunc is rw --> Str) {
    return $s if $cap <= 0 || $s.encode('utf-8').elems <= $cap;
    $trunc = True;
    my Int $lo = 0;
    my Int $hi = $s.chars;
    while $lo < $hi {
        my Int $mid = ($lo + $hi + 1) div 2;
        if $s.substr(0, $mid).encode('utf-8').elems <= $cap { $lo = $mid }
        else { $hi = $mid - 1 }
    }
    $s.substr(0, $lo)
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
    has Bool $.cancelled is rw = False;
    has Bool $.timed-out is rw = False;

    # 真流式：调用方可以 .tap 逐块消费，而不是等进程结束
    method stdout(--> Supply) { $!out-ch.Supply }
    method stderr(--> Supply) { $!err-ch.Supply }

    method cancel(--> Bool) {
        # 只有仍 Planned 才能取消；被 kill 的 Promise 是 Broken，不是 Kept。
        return False unless $!promise.status ~~ Planned;
        $!cancelled = True;
        so try { $!proc.kill; True }
    }

    method wait(--> Result) {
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

        my Str $broken-msg = '';
        if $!promise.status ~~ Broken {
            $broken-msg = (try { $!promise.cause.Str } // '进程启动或执行失败');
        }

        # Channel 由 Supply 的 done 自动关闭；kill 之后也能收尾（实测不挂死）。
        # 再用 5s 护栏兜住任何平台上的异常收尾，保证 wait 永不无限阻塞。
        my $drain = start {
            ($!out-ch.list.join, $!err-ch.list.join)
        };
        my $drained = (try {
            await Promise.anyof($drain, Promise.in(5));
            True
        }) // False;
        my Bool $drain-timeout = !($drain.status ~~ Kept);
        my ($raw-out, $raw-err) = $drain-timeout ?? ('', '') !! $drain.result.list;

        my Bool $truncated = False;
        my Str $out = clip-bytes($raw-out, $!max-bytes, $truncated);
        my Str $err = clip-bytes($raw-err, $!max-bytes, $truncated);
        $truncated = True if $drain-timeout;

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

        Result.new(:$ok, :$code, :$out, :$err, :value(%info),
                   :op($!op), :elapsed(now - $!started))
    }
}

# ── Proc 门面 ────────────────────────────────────────────────────────
has Int $.max-bytes          = 1024 * 1024;
has Int $.default-timeout-ms = 30_000;

method spawn(Str $exe, *@args,
             IO::Path :$cwd,
             :%env,
             :$in,
             Int :$timeout-ms,
             Int :$max-bytes,
             Str :$op = 'exec' --> Handle) {

    X::Rakuish::V3::Path.new(:detail("exec: 可执行文件不能为空")).throw
        unless $exe.chars;

    my Str $child-cwd = $cwd.defined ?? $cwd.Str !! $*CWD.Str;
    my %child-env = %env.elems ?? %env.Hash !! %*ENV.Hash;
    my Bool $has-in = $in.defined;

    my $proc = $has-in
        ?? Proc::Async.new($exe, |@args, :w)
        !! Proc::Async.new($exe, |@args);

    my $out-ch = $proc.stdout.Channel;
    my $err-ch = $proc.stderr.Channel;

    # cwd / env 只在子进程生效，宿主进程全局状态一个字节都不动
    my $promise = $proc.start(:cwd($child-cwd), :ENV(%child-env));

    if $has-in {
        my $bytes = $in ~~ Blob ?? $in !! $in.Str.encode('utf-8');
        my $wrote = try { await $proc.write($bytes); True };
        $proc.close-stdin;
    }

    Handle.new(
        :$proc, :$promise, :$out-ch, :$err-ch,
        :started(now),
        :timeout-ms($timeout-ms // $!default-timeout-ms),
        :max-bytes($max-bytes // $!max-bytes),
        :$op, :$exe, :argv(@args),
    )
}

method exec(Str $exe, *@args, *%opts --> Result) {
    my $handle;
    my Str $start-err = '';
    {
        CATCH { default { $start-err = .message } }
        $handle = self.spawn($exe, |@args, |%opts);
    }
    return Result.new(:!ok, :code(127), :op<exec>, :err($start-err),
                      :value({ exe => $exe, argv => @args.List }))
        unless $handle.defined;
    $handle.wait
}

method wait(Handle $h --> Result)  { $h.wait }
method cancel(Handle $h --> Bool) { $h.cancel }
