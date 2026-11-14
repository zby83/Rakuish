unit class Rakuish::Agent;

# Rakuish::Agent —— 类型化 op 处理器（设计 §6.1 / §6.2）。
#
# 一个 Agent 实例 = 一个会话 = 一个 Sys，cwd / env 互不串（设计 §6.2）。
# 本类**不碰网络**：handle() 收结构化请求、返回结构化响应；传输层在
# Agent::Server（JSONL / TCP）。这样安全策略与协议都能在不起 socket 的情况下验收。
#
# 请求：{"id":1,"token":"...","op":"read_file","path":"a.txt","max_bytes":1024}
# 响应：{"id":1,"ok":true,"code":0,"op":"read_file","value":"...","elapsed_ms":3}
#
# 刻意的安全收紧（相对设计 §6.1 的字段表）：
#   · 不开放 eval op —— 任意 Raku 代码会绕过 root / allowlist / 审计；
#   · exec 的 cwd 必须过 Sys.resolve 的 root 校验，不直接交给 Proc；
#   · exec 拒绝请求级覆盖 PATH —— 否则白名单里的 `git` 会被 PATH 指向任意程序；
#   · 审计只记 op / path / argv / 结果，不记 token 与文件内容。

use JSON::Fast;
use Rakuish::Sys;
use Rakuish::Result;
use Rakuish::Display;   # 0.78.0：display 包（ADR-0016）
use Rakuish::Audit;     # 0.80.0：统一审计指纹与账本
use Rakuish::Result::Renderer;
use Rakuish::Command;
use Rakuish::Sandbox;

has Rakuish::Sandbox $.sandbox is required;
has Rakuish::Sys $.sys;
has CommandRegistry $.commands;
has $.engine;                    # 可选数据引擎（只读 SQL）
has Str $.session-id = 'default';

# 0.79.0 / ADR-0017：本版真正能「边跑边回」的 op 只有 exec。
# 其余 op 要么原子（读/写/stat），要么返回结构值（sql_query 走 Table），
# 不假装支持流式 —— 请求里带 stream 也只回一帧 end（streamed=false）。
my constant STREAM-OPS = <exec>;

# 请求登记表：id → 这条请求的取消入口。cancel 必须能在**别的请求还在跑**
# 的时候被读到并立刻生效，所以它不排队执行，而是在读循环就地处理。
has Lock $!inflight-lock .= new;
has %!inflight;


submethod TWEAK() {
    $!sys = Rakuish::Sys.new(
        :root($!sandbox.root), :cwd($!sandbox.root),
        :max-bytes($!sandbox.max-bytes),
    ) unless $!sys.defined;
    $!commands = default-registry() unless $!commands.defined;
}

method token(--> Str) { $!sandbox.token }

method !token-ok($t --> Bool) {
    $t.defined && $t.Str eq $!sandbox.token
}

# ── 单行 JSONL 协议（纯逻辑，便于测试与 stdin/stdout 复用）────────────
# `&emit` 只在需要流式时被调用：每帧一次（start / chunk）。返回的仍是
# 「最后一行」—— 非流式请求因此与 0.78 逐字节相同（ADR-0017 §2）。
method handle-line(Str $line, :&emit --> Str) {
    my $id = 0;
    my Str $op = '';
    my Instant $t0 = now;
    my %r;
    {
        CATCH { default {
            %r = self!reply({ id => $id, op => $op }, :!ok, :code(400),
                            :err('请求解析失败: ' ~ .message), :$t0);
        } }
        my %req = from-json($line);
        $id = %req<id> // 0;
        $op = (%req<op> // '').Str;
        %r = self.handle(%req, :$t0, :&emit);
    }
    to-json(%r, :!pretty)
}

# ── 主流程：认证 → 策略 → 分派 → 审计 → 响应 ─────────────────────────
method handle(%req, Instant :$t0 = now, :&emit --> Hash) {
    my $id = %req<id> // 0;
    my Str $op = (%req<op> // '').Str;
    my %base = (id => $id, op => $op);
    # 客户端可以要 markdown（给文档 / LLM 用）；不支持就降级到 text，
    # 并在 display.format 里如实写明给的是哪一种（ADR-0016 §4）。
    my Str $fmt = (%req<format> // 'text').Str;
    my Instant $deadline = $!sandbox.request-timeout-ms > 0
        ?? now + ($!sandbox.request-timeout-ms / 1000)
        !! Instant;

    unless self!token-ok(%req<token>) {
        my %r = self!reply(%base, :!ok, :code(401),
                           :err('token 缺失或无效'), :$t0, :$fmt);
        self!audit($op, %req, %r, 'auth');
        return %r;
    }

    my $policy = $!sandbox.authorize($op, %req);
    unless $policy.ok {
        my %r = self!reply(%base, :!ok, :code($policy.code),
                           :err($policy.err), :$t0, :$fmt);
        self!audit($op, %req, %r, 'policy');
        return %r;
    }

    # cancel 走同步路径：它不能被排在长请求后面（那就等于没取消）。
    if $op eq 'cancel' {
        my %r = self!do-cancel(%req, %base, $t0, $fmt);
        self!audit($op, %req, %r, 'cancel');
        return %r;
    }

    # 只有「客户端要流式 ∧ op 支持 ∧ 传输层给得出 emit」三条同时成立才流式。
    # 缺任何一条都退回单帧，绝不发半套帧让客户端猜。
    my Bool $stream = so (%req<stream>) && ($op (elem) STREAM-OPS.List)
                      && &emit.defined;

    self!inflight-add($id, $op);
    # 请求执行搬到独立任务（ADR-0002 §3.3）：deadline 到点立即回 504，
    # 连接不再被一个卡住的 op 占住。exec / SQL 的底层超时仍按 V-148 压进
    # 参数，它们会真的被终止；纯文件 I/O 这类不可取消操作跑完后结果直接丢弃
    # （Raku 线程无法强杀，这个边界写在 ADR-0002 §2，不假装解决）。
    my $job = start {
        LEAVE { self!inflight-drop($id) }
        $stream
            ?? self!dispatch-stream($op, %req, $id.Int, &emit)
            !! self!dispatch($op, %req);
    };
    if $deadline.defined {
        my $remaining = ($deadline - now).Num;
        $remaining = 0e0 if $remaining < 0;
        await Promise.anyof($job, Promise.in($remaining));
    }
    else {
        try { await $job };
    }

    if $job.status ~~ Broken {
        my Str $msg = (try { $job.cause.message } // 'unknown').Str;
        my %r = self!reply(%base, :!ok, :code(500),
                           :err("请求执行异常: $msg"), :$t0, :$fmt);
        self!audit($op, %req, %r, 'op');
        return %r;
    }
    if $job.status !~~ Kept {
        my %r = self!reply(%base, :!ok, :code(504),
                           :err('request timeout'), :$t0, :$fmt);
        self!audit($op, %req, %r, 'timeout');
        return %r;
    }

    my %d = $job.result;
    my %r = self!reply(%base,
                       :ok(%d<ok>), :code(%d<code>),
                       :err(%d<err> // ''), :out(%d<out> // ''),
                       :value(%d<value>), :$t0, :$fmt);
    # 流式元信息只在真的发过帧时出现，且是**附加字段**，不改既有键。
    if %d<streamed> {
        %r<streamed> = True;
        %r<chunks>   = (%d<chunks> // 0).Int;
        %r<cancelled> = True if %d<cancelled>;
        %r<truncated> = True if %d<stream-truncated>;
    }
    self!audit($op, %req, %r, 'op');
    %r
}

method !reply(%base, Bool :$ok, Int :$code, Str :$err = '',
              Str :$out = '', :$value, Instant :$t0,
              Str :$fmt = 'text' --> Hash) {
    my %r = %base;
    %r<ok>   = $ok;
    %r<code> = $code;
    %r<err>  = $err;
    %r<out>  = $out if $out.chars;
    %r<value> = $value if $value.defined;
    %r<elapsed_ms> = ((now - $t0) * 1000).Int;
    # 0.78.0 / V-184：每条回复都带 display。附加字段，不改既有键的语义 ——
    # 老客户端忽略它即可；新客户端拿它直接显示（表格类内容能给 markdown）。
    %r<display> = self!display-for(%r, $fmt);
    %r
}

# 把回复的既有字段重新包成 Result 再走同一个 bundle 构造器 —— 不写第二套
# 「值 → 展示」的判断逻辑，否则 Agent 和 REPL 会各自漂移。
method !display-for(%r, Str $fmt --> Hash) {
    my $res = Result.new(
        :ok(so %r<ok>),
        :code((%r<code> // 0).Int),
        :err((%r<err> // '').Str),
        :out((%r<out> // '').Str),
        :value(%r<value>),
        :op((%r<op> // '').Str),
    );
    bundle-from($res, :max-rows($!sandbox.max-rows)).to-hash(:format($fmt));
}

method !audit(Str $op, %req, %r, Str $stage --> Nil) {
    my %e = origin => 'agent', session => $!session-id, op => $op,
            stage => $stage, ok => %r<ok>, code => %r<code>;
    %e<path> = %req<path>.Str if %req<path>.defined;
    %e<argv> = %req<argv>.map(*.Str).List
        if $op eq 'exec' && %req<argv>.defined;
    if $op eq 'sql_query' && %req<sql>.defined {
        %e<sql-fingerprint> = self!sql-fingerprint(%req<sql>.Str);
        %e<sql-params> = (%req<params> // ()).elems;
    }
    %e<err>  = %r<err> if %r<err>.chars;
    $!sandbox.audit(%e);   # 绝不传 token / content / SQL 原文
    Nil
}

method !sql-fingerprint(Str $sql --> Str) {
    # 0.80.0：FNV-1a 的唯一实现在 Rakuish::Audit，Agent 不再自带一份。
    Rakuish::Audit::fingerprint($sql);
}

# ── 值转成纯 JSON：复用 Result::Renderer，避免两套路径/嵌套规则漂移 ──
method !json-value($v) {
    Rakuish::Result::Renderer::json-value($v);
}

method !dispatch(Str $op, %req --> Hash) {
    self!unpack($!sys.try-op($op, { self!run-op($op, %req) }))
}

# Result → 响应字段。exec / rm / cp / mv / mkdir 本身返回 Result 时要透传
# 子进程的失败，不能让外层 try-op 把失败伪装成成功（Phase 3 同类坑）。
method !unpack(Result $r --> Hash) {
    my %d = ok => $r.ok, code => $r.ok ?? 0 !! 500, err => $r.err;
    if $r.ok {
        my $v = $r.value;
        if ($v ~~ Result) {
            %d<ok>   = $v.ok;
            %d<code> = $v.ok ?? 0 !! ($v.code || 500);
            %d<err>  = $v.err;
            %d<out>  = $v.out if $v.out.chars;
            %d<value> = self!json-value($v.value) if $v.value.defined;
            # 取消/超时标记要冒泡到响应层，前端才能区分「失败了」与「被叫停」。
            %d<cancelled> = True if $v.value ~~ Hash && ($v.value<cancelled> // False);
        }
        else {
            %d<value> = self!json-value($v) if $v.defined;
            %d<out>   = $r.out if $r.out.chars;
        }
    }
    %d
}

# ── 流式：边跑边发（0.79.0 / ADR-0017）───────────────────────────────
# 帧序列固定为 start → chunk* → end；`end` 就是 v1 的那一行响应（附加
# streamed/chunks 字段）。客户端按 id 关联，seq 在本次请求内递增且跨 fd 共用。
method !dispatch-stream(Str $op, %req, Int $id, &emit --> Hash) {
    my %st = streamed => False, chunks => 0, 'stream-truncated' => False;
    my Bool $over  = False;
    my Int  $seq   = 0;
    my Int  $sent  = 0;
    my Int  $cap   = $!sandbox.max-output;
    my Lock $emit-lock .= new;

    # 回调来自两个并发任务（stdout / stderr），序号与写帧必须串行，
    # 否则同一请求的两路 chunk 会乱序、seq 会重号。
    # ⚠ 这里**不能用 `return` 早退**：回调是跨线程调用的，`return` 会产生
    #   控制异常，被下游 `try` 捕获后 MoarVM 会 panic（实测 "Did not find
    #   expected unwind target frame"）。一律用 if/else + 局部标志。
    my &on-chunk = -> Str $fd, Str $piece {
        $emit-lock.protect({
            unless $over {
                my Int $n = $piece.encode('utf-8').elems;
                if $cap > 0 && $sent + $n > $cap {
                    # 超限：不再发块（避免无限输出灌爆连接），最终响应标 truncated。
                    $over = True;
                    %st<stream-truncated> = True;
                }
                else {
                    $sent += $n;
                    emit(%(id => $id, event => 'chunk', seq => $seq, fd => $fd,
                           data => $piece));
                    $seq++;
                    %st<chunks> = %st<chunks> + 1;
                }
            }
        });
    };

    emit(%(id => $id, event => 'start', op => $op));
    %st<streamed> = True;

    my %d = self!unpack($!sys.try-op($op, { self!exec-run(%req, &on-chunk) }));
    %d<streamed> = True;
    %d<chunks>   = %st<chunks>;
    %d<stream-truncated> = True if %st<stream-truncated>;
    %d
}

# ── 请求登记：cancel 的落点（0.79.0 / ADR-0017 §3）────────────────────
method !inflight-add($id, Str $op --> Nil) {
    $!inflight-lock.protect({
        %!inflight{$id.Int} = %( op => $op, started => now,
                                 cancel => Any, 'cancel-requested' => False );
    });
    Nil
}

method !inflight-drop($id --> Nil) {
    $!inflight-lock.protect({ %!inflight{$id.Int}:delete });
    Nil
}

# exec 拿到 handle 后立刻登记取消入口。若 cancel 先到（进程还没 spawn 完），
# 这里补一刀 —— 否则「取消得太早」会变成静默失效。
method !inflight-cancel-fn(Int $id, &fn --> Nil) {
    my Bool $fire = False;
    my Bool $exists = $!inflight-lock.protect({
        if %!inflight{$id}:exists {
            %!inflight{$id}<cancel> = &fn;
            True
        }
        else { False }   # 请求已结束（或 id 冲突），不需要登记
    });
    unless $exists {
        Nil;
        return;
    }
    $fire = $!inflight-lock.protect({
        (%!inflight{$id}:exists && %!inflight{$id}<cancel-requested>) ?? True !! False
    });
    try { fn() } if $fire;
    Nil
}

# cancel 的语义边界（不假装能停一切）：
#   · 目标不存在 / 已结束      → 409 cancelled=false
#   · 目标存在但不可中断       → 409 cancelled=false + reason
#   · exec 已 spawn            → 立刻 kill，202? 不，回 0 + cancelled=true
#   · exec 还没 spawn 完       → 记 deferred，spawn 后自动补杀
method !do-cancel(%req, %base, Instant $t0, Str $fmt --> Hash) {
    my Int $target = (%req<target> // 0).Int;
    my %e;
    $!inflight-lock.protect({ %e = %!inflight{$target}.Hash if %!inflight{$target}:exists });

    unless %e.elems {
        my %r = self!reply(%base, :!ok, :code(409),
                           :err("没有在执行中的请求: $target"), :$t0, :$fmt);
        %r<cancelled> = False;
        %r<target> = $target;
        return %r;
    }

    unless %e<cancel>.defined {
        if %e<op> eq 'exec' {
            # 还在 spawn 窗口里：先记下，等 handle 一到就杀。
            $!inflight-lock.protect({ %!inflight{$target}<cancel-requested> = True });
            my %r = self!reply(%base, :ok, :code(0), :$t0, :$fmt);
            %r<cancelled> = True;
            %r<deferred>  = True;
            %r<target>    = $target;
            return %r;
        }
        my %r = self!reply(%base, :!ok, :code(409),
                           :err(%e<op> ~ ' 不可中断（只有 exec 能取消）'),
                           :$t0, :$fmt);
        %r<cancelled> = False;
        %r<target>    = $target;
        return %r;
    }

    my $cancel-fn = %e<cancel>;
    my Bool $ok = False;
    my Str $why = '';
    {
        CATCH { default { $why = .message } }
        $ok = $cancel-fn.() ?? True !! False;
    }
    my %r = $ok
        ?? self!reply(%base, :ok, :code(0), :$t0, :$fmt)
        !! self!reply(%base, :!ok, :code(409),
                      :err($why.chars ?? "无法终止: $why" !! '进程已结束或无法终止'),
                      :$t0, :$fmt);
    %r<cancelled> = $ok;
    %r<target>    = $target;
    %r
}

# ── 进程参数：一次算好，exec / pty_exec / 流式共用（不写三遍）──────────
# cwd 必须过 Sys.resolve 的 root 校验；env 只允许 Sandbox 白名单里的安全键
# —— 否则白名单里的 `git` 会被 PATH / LD_PRELOAD 指向任意程序。
method !exec-opts(%req, Str $op --> Hash) {
    my Int $cap-ms = $!sandbox.clamp-timeout(%req<timeout_ms>);
    if $!sandbox.request-timeout-ms > 0
       && ($cap-ms == 0 || $!sandbox.request-timeout-ms < $cap-ms) {
        $cap-ms = $!sandbox.request-timeout-ms;
    }
    my %o = :timeout-ms($cap-ms),
            :max-bytes($!sandbox.clamp-output(%req<max_output>));
    if %req<cwd>.defined && %req<cwd>.Str.chars {
        %o<cwd> = $!sys.resolve(%req<cwd>.Str);
    }
    my %env = $!sys.env.Hash;
    if %req<env> ~~ Hash {
        for %req<env>.kv -> $k, $val {
            X::Rakuish::Sandbox.new(
                :detail("{$op} 不允许请求级 env: {$k.Str}")).throw
                unless $!sandbox.env-allowed($k.Str);
            %env{$k} = $val.Str;
        }
    }
    %o<env> = %env;
    %o
}

# exec 的唯一实现：spawn（登记取消）→ wait（可选逐块回调）。
# `&on-chunk` 未定义时就是 0.78 的 exec 行为，一字不差。
method !exec-run(%req, &on-chunk? --> Result) {
    my @argv = %req<argv>.map(*.Str);
    X::Rakuish::Unsupported.new(:detail('exec 需要 argv 数组')).throw
        unless @argv.elems;
    my %o = self!exec-opts(%req, 'exec');
    my $sys = $!sys;
    my $h = $sys.spawn(@argv[0], |@argv[1..*], |%o);
    self!inflight-cancel-fn((%req<id> // 0).Int, -> { $sys.cancel($h) });
    &on-chunk.defined
        ?? $sys.wait($h,
                     :on-out(-> Str $p { on-chunk('stdout', $p) }),
                     :on-err(-> Str $p { on-chunk('stderr', $p) }))
        !! $sys.wait($h)
}

# ── 结构化 op → Sys 方法（唯一映射处）────────────────────────────────
method !run-op(Str $op, %req) {
    my Str $path = (%req<path> // '').Str;
    my $sys = $!sys;

    given $op {
        when 'read_file' | 'read' {
            X::Rakuish::Unsupported.new(:detail('read_file 需要 path')).throw
                unless $path.chars;
            my %o = :max-bytes($!sandbox.clamp-bytes(%req<max_bytes>)),
                    :enc((%req<encoding> // 'utf-8').Str);
            %o<bin>    = True if %req<binary>;
            %o<offset> = %req<offset>.Int if %req<offset>.defined;
            %o<limit>  = %req<limit>.Int  if %req<limit>.defined;
            $sys.read($path, |%o);
        }
        when 'write_file' | 'write' {
            X::Rakuish::Unsupported.new(:detail('write_file 需要 path')).throw
                unless $path.chars;
            my $content = %req<content>;
            X::Rakuish::Unsupported.new(:detail('write_file 需要 content')).throw
                unless $content.defined;
            my Int $n   = $content.Str.encode('utf-8').elems;
            my Int $cap = $!sandbox.clamp-bytes(%req<max_bytes>);
            X::Rakuish::Limit.new(:detail("写入超限: $n > $cap 字节")).throw
                if $n > $cap;
            $sys.write($path, $content,
                :atomic(%req<atomic> // True),
                :append(?%req<append>),
                :mkdir(?%req<mkdir>),
                :backup(?%req<backup>),
                :enc((%req<encoding> // 'utf-8').Str));
        }
        when 'list_dir' | 'list' | 'ls' {
            my %o = :recursive(?%req<recursive>), :all(?%req<hidden>);
            %o<max-depth> = %req<max_depth>.Int if %req<max_depth>.defined;
            $sys.ls($path.chars ?? $path !! '.', |%o);
        }
        when 'stat' {
            X::Rakuish::Unsupported.new(:detail('stat 需要 path')).throw
                unless $path.chars;
            $sys.stat($path);
        }
        when 'exec' {
            # 0.79.0：改走 spawn + wait（而不是 sys.exec 的一步到位），
            # 因为只有拿到 handle 才能把「取消」登记到 inflight 表里。
            # 结果语义与原来完全一致（同一个 Handle.wait）。
            self!exec-run(%req);
        }
        when 'pty_exec' {
            my @argv = %req<argv>.map(*.Str);
            X::Rakuish::Unsupported.new(:detail('pty_exec 需要 argv 数组')).throw
                unless @argv.elems;
            my Int $cols = min(300, max(20, (%req<cols> // 80).Int));
            my Int $rows = min(120, max(5, (%req<rows> // 24).Int));
            my %o = self!exec-opts(%req, 'pty_exec');
            %o<cols> = $cols;
            %o<rows> = $rows;
            $sys.pty-exec(@argv[0], |@argv[1..*], |%o);
        }
        when 'rm' {
            X::Rakuish::Unsupported.new(:detail('rm 需要 path')).throw
                unless $path.chars;
            $sys.rm($path, :recursive(?%req<recursive>),
                    :force(?%req<force>), :dry-run(?%req<dry_run>));
        }
        when 'mkdir' {
            X::Rakuish::Unsupported.new(:detail('mkdir 需要 path')).throw
                unless $path.chars;
            $sys.mkdir($path);
        }
        when 'cp' | 'mv' {
            my Str $to = (%req<to> // '').Str;
            X::Rakuish::Unsupported.new(:detail("$op 需要 path 与 to")).throw
                unless $path.chars && $to.chars;
            $op eq 'cp'
                ?? $sys.cp($path, $to, :recursive(?%req<recursive>))
                !! $sys.mv($path, $to, :overwrite(?%req<overwrite>));
        }
        when 'glob' {
            my Str $pat = (%req<pattern> // '').Str;
            X::Rakuish::Unsupported.new(:detail('glob 需要 pattern')).throw
                unless $pat.chars;
            $sys.glob($pat, $path.chars ?? $path !! '.');
        }
        when 'sql_query' {
            X::Rakuish::Unsupported.new(
                :detail('sql_query 未配置数据引擎')
            ).throw unless $!engine.defined;
            my Str $sql = (%req<sql> // '').Str;
            X::Rakuish::Unsupported.new(:detail('sql_query 需要 sql')).throw
                unless $sql.chars;
            my $params = %req<params> // ();
            X::Rakuish::Unsupported.new(
                :detail('sql_query.params 必须是数组')
            ).throw unless $params ~~ Positional;
            my $table = $!engine.query(
                $sql, |$params.List,
                :max-rows($!sandbox.max-rows));
            $table
        }
        when 'capabilities' {
            # 不需要 Sys：只回报「这个 Agent 能做什么」。0.78 的协议发现入口。
            %(
                protocol => 2,
                ops      => $!sandbox.allowed-ops.List,
                formats  => <text markdown json>.List,
                stream_ops => STREAM-OPS.List,
                cancel   => True,
                audit    => $!sandbox.audit-summary,
                limits   => %(
                    max-bytes   => $!sandbox.max-bytes,
                    max-rows    => $!sandbox.max-rows,
                    max-output  => $!sandbox.max-output,
                    timeout-ms  => $!sandbox.request-timeout-ms,
                ),
                flags    => %(
                    allow-exec      => $!sandbox.allow-exec,
                    allow-code-exec => $!sandbox.allow-code-exec,
                    allow-pty       => $!sandbox.allow-pty,
                    allow-sql       => $!sandbox.allow-sql,
                ),
            );
        }
        default {
            X::Rakuish::Unsupported.new(:detail("未实现 op: $op")).throw
        }
    }
}
