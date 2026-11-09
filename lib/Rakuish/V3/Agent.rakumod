unit class Rakuish::V3::Agent;

# Rakuish::V3::Agent —— 类型化 op 处理器（设计 §6.1 / §6.2）。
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
use Rakuish::V3::Sys;
use Rakuish::V3::Result;
use Rakuish::V3::Command;
use Rakuish::V3::Sandbox;

has Rakuish::V3::Sandbox $.sandbox is required;
has Rakuish::V3::Sys $.sys;
has CommandRegistry $.commands;
has Str $.session-id = 'default';

submethod TWEAK() {
    $!sys = Rakuish::V3::Sys.new(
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
method handle-line(Str $line --> Str) {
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
        %r = self.handle(%req, :$t0);
    }
    to-json(%r, :!pretty)
}

# ── 主流程：认证 → 策略 → 分派 → 审计 → 响应 ─────────────────────────
method handle(%req, Instant :$t0 = now --> Hash) {
    my $id = %req<id> // 0;
    my Str $op = (%req<op> // '').Str;
    my %base = (id => $id, op => $op);

    unless self!token-ok(%req<token>) {
        my %r = self!reply(%base, :!ok, :code(401),
                           :err('token 缺失或无效'), :$t0);
        self!audit($op, %req, %r, 'auth');
        return %r;
    }

    my $policy = $!sandbox.authorize($op, %req);
    unless $policy.ok {
        my %r = self!reply(%base, :!ok, :code($policy.code),
                           :err($policy.err), :$t0);
        self!audit($op, %req, %r, 'policy');
        return %r;
    }

    my %d = self!dispatch($op, %req);
    my %r = self!reply(%base,
                       :ok(%d<ok>), :code(%d<code>),
                       :err(%d<err> // ''), :out(%d<out> // ''),
                       :value(%d<value>), :$t0);
    self!audit($op, %req, %r, 'op');
    %r
}

method !reply(%base, Bool :$ok, Int :$code, Str :$err = '',
              Str :$out = '', :$value, Instant :$t0 --> Hash) {
    my %r = %base;
    %r<ok>   = $ok;
    %r<code> = $code;
    %r<err>  = $err;
    %r<out>  = $out if $out.chars;
    %r<value> = $value if $value.defined;
    %r<elapsed_ms> = ((now - $t0) * 1000).Int;
    %r
}

method !audit(Str $op, %req, %r, Str $stage --> Nil) {
    my %e = session => $!session-id, op => $op, stage => $stage,
            ok => %r<ok>, code => %r<code>;
    %e<path> = %req<path>.Str if %req<path>.defined;
    %e<argv> = %req<argv>.map(*.Str).List
        if $op eq 'exec' && %req<argv>.defined;
    %e<err>  = %r<err> if %r<err>.chars;
    $!sandbox.audit(%e);   # 绝不传 token / content
    Nil
}

# ── 值转成纯 JSON（IO::Path → Str，Stat/WriteResult → to-hash）─────────
method !norm-path(Str $s --> Str) { $s.subst(:g, '\\', '/') }

method !json-value($v) {
    return Nil unless $v.defined;
    given $v {
        when Str | Int | Num | Bool { $v }
        # Agent 是跨进程协议：路径一律用 / 分隔，客户端不用处理两套分隔符。
        when IO::Path               { self!norm-path($v.Str) }
        when Stat | WriteResult     { $v.to-hash }
        when Result {
            my %h = $v.to-hash;
            %h<value> = self!json-value($v.value) if $v.value.defined;
            %h
        }
        when Blob      { $v.list }
        when Positional { $v.map({ self!json-value($_) }).List }
        when Hash {
            my %h = $v;
            my %out;
            for %h.kv -> $k, $val {
                %out{$k} = ($k eq 'path' && ($val ~~ Str))
                    ?? self!norm-path($val)
                    !! self!json-value($val);
            }
            %out
        }
        default { ~$v }
    }
}

method !dispatch(Str $op, %req --> Hash) {
    my $r = $!sys.try-op($op, { self!run-op($op, %req) });
    my %d = ok => $r.ok, code => $r.ok ?? 0 !! 500, err => $r.err;
    if $r.ok {
        my $v = $r.value;
        if ($v ~~ Result) {
            # exec / rm / cp / mv / mkdir 本身返回 Result：透传 ok/code/out/err，
            # 不能让外层 try-op 把子进程的失败伪装成成功（Phase 3 同类坑）。
            %d<ok>   = $v.ok;
            %d<code> = $v.ok ?? 0 !! ($v.code || 500);
            %d<err>  = $v.err;
            %d<out>  = $v.out if $v.out.chars;
            %d<value> = self!json-value($v.value) if $v.value.defined;
        }
        else {
            %d<value> = self!json-value($v) if $v.defined;
            %d<out>   = $r.out if $r.out.chars;
        }
    }
    %d
}

# ── 结构化 op → Sys 方法（唯一映射处）────────────────────────────────
method !run-op(Str $op, %req) {
    my Str $path = (%req<path> // '').Str;
    my $sys = $!sys;

    given $op {
        when 'read_file' | 'read' {
            X::Rakuish::V3::Unsupported.new(:detail('read_file 需要 path')).throw
                unless $path.chars;
            my %o = :max-bytes($!sandbox.clamp-bytes(%req<max_bytes>)),
                    :enc((%req<encoding> // 'utf-8').Str);
            %o<bin>    = True if %req<binary>;
            %o<offset> = %req<offset>.Int if %req<offset>.defined;
            %o<limit>  = %req<limit>.Int  if %req<limit>.defined;
            $sys.read($path, |%o);
        }
        when 'write_file' | 'write' {
            X::Rakuish::V3::Unsupported.new(:detail('write_file 需要 path')).throw
                unless $path.chars;
            my $content = %req<content>;
            X::Rakuish::V3::Unsupported.new(:detail('write_file 需要 content')).throw
                unless $content.defined;
            my Int $n   = $content.Str.encode('utf-8').elems;
            my Int $cap = $!sandbox.clamp-bytes(%req<max_bytes>);
            X::Rakuish::V3::Limit.new(:detail("写入超限: $n > $cap 字节")).throw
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
            X::Rakuish::V3::Unsupported.new(:detail('stat 需要 path')).throw
                unless $path.chars;
            $sys.stat($path);
        }
        when 'exec' {
            my @argv = %req<argv>.map(*.Str);
            my %o = :timeout-ms($!sandbox.clamp-timeout(%req<timeout_ms>)),
                    :max-bytes($!sandbox.clamp-output(%req<max_output>));
            if %req<cwd>.defined && %req<cwd>.Str.chars {
                %o<cwd> = $sys.resolve(%req<cwd>.Str);   # 过 root 校验
            }
            my %env = $sys.env.Hash;
            if %req<env> ~~ Hash {
                for %req<env>.kv -> $k, $val {
                    X::Rakuish::V3::Sandbox.new(
                        :detail('exec 不允许请求级覆盖 PATH')).throw
                        if $k.lc eq 'path';
                    %env{$k} = $val.Str;
                }
            }
            %o<env> = %env;
            $sys.exec(@argv[0], |@argv[1..*], |%o);
        }
        when 'rm' {
            X::Rakuish::V3::Unsupported.new(:detail('rm 需要 path')).throw
                unless $path.chars;
            $sys.rm($path, :recursive(?%req<recursive>),
                    :force(?%req<force>), :dry-run(?%req<dry_run>));
        }
        when 'mkdir' {
            X::Rakuish::V3::Unsupported.new(:detail('mkdir 需要 path')).throw
                unless $path.chars;
            $sys.mkdir($path);
        }
        when 'cp' | 'mv' {
            my Str $to = (%req<to> // '').Str;
            X::Rakuish::V3::Unsupported.new(:detail("$op 需要 path 与 to")).throw
                unless $path.chars && $to.chars;
            $op eq 'cp'
                ?? $sys.cp($path, $to, :recursive(?%req<recursive>))
                !! $sys.mv($path, $to, :overwrite(?%req<overwrite>));
        }
        when 'glob' {
            my Str $pat = (%req<pattern> // '').Str;
            X::Rakuish::V3::Unsupported.new(:detail('glob 需要 pattern')).throw
                unless $pat.chars;
            $sys.glob($pat, $path.chars ?? $path !! '.');
        }
        default {
            X::Rakuish::V3::Unsupported.new(:detail("未实现 op: $op")).throw
        }
    }
}
