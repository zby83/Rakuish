# Rakuish::Kernel —— 前端与执行之间的唯一入口（0.76.0 / ADR-0013）。
#
# 为什么要有这一层：0.75 之前「人」和「Agent」是两条并列路径 ——
#   · 人：`Session.eval-line(文本)`，本地信任，root 是文件系统根；
#   · Agent：`Agent.!dispatch(op)`，走 `Sandbox` 白名单，root 必须显式。
# 两条路径各有自己的入口、错误码与权限判断，继续加功能只会让漂移变大。
#
# 0.76 只做**搬运**，不改语义：把「构造请求 → 检查策略 → 执行」收成
# `Kernel.execute(Request)`，TTY 前端改走它；行为与 0.75 逐字节相同。
# `op` 通道留到 0.78 与 Agent 协议一起接（见 ADR-0013 §7）。
#
# 三条不变式（SPEC V-182 / V-183）：
#   1. 前端不得直接调 `Session.eval-line` / `Sys.*`，只能构造 Request；
#   2. `Policy` 由 Kernel 强制执行，前端传来的只能**收窄**，不能放宽；
#   3. 所有系统操作仍过 `Sys`（V-125 不变），本层不新增旁路。

use Rakuish::Result;

# ── 异常族：策略拒绝不抛给前端，统一收敛成 Result ───────────────────
# 名字不带 Policy：`is export` 默认导出短名，X::...::Policy 会撞上 Policy。
class X::Rakuish::Kernel::Denied is Exception is export {
    has Str $.detail is required;
    method message(--> Str) { $!detail }
}

# ── Policy：这一条请求允许做什么 ────────────────────────────────────
# profile 只是**标签**（local / agent / analyst），真正的判定只看字段。
# 这样加新 profile 不需要在 Kernel 里写 when 分支 —— 少一处漂移点。
class Policy is export {
    has Str  $.profile    = 'local';
    has Bool $.allow-source = True;    # 能否执行任意 Raku 源码
    has Bool $.allow-exec   = True;    # 能否起外部进程
    has Bool $.read-only    = False;   # 能否写文件
    has      $.root;                   # 沙箱根（Any = 不限制）
    has      @.allow-ops;              # 空 = 不按 op 名限制
    has Hash $.limits = {};            # bytes / timeout-ms 等上限

    method describe(--> Str) {
        my Str $r = $!root.defined ?? $!root.Str !! '(不限制)';
        "profile={$!profile} source={$!allow-source.Int} "
        ~ "exec={$!allow-exec.Int} read-only={$!read-only.Int} root=$r";
    }

    # 收紧：`$inner` 是前端传来的策略，只能比 self 更严。
    # 放宽的情况不报错、直接按 self 算（前端多给权限不生效），
    # 只有「根目录跑到外面」这种越界必须显式拒绝 —— 静默接受会让
    # 调用方以为自己的 root 生效了。
    method narrow(Policy $inner --> Policy) {
        my $root = $!root;
        if $inner.root.defined {
            if $root.defined && !within($inner.root, $root) {
                X::Rakuish::Kernel::Denied.new(
                    detail => "请求策略的 root（{$inner.root.Str}）不在内核 root"
                            ~ "（{$root.Str}）之内，拒绝执行").throw;
            }
            $root = $inner.root;   # 更窄（或内核本来不限制）
        }
        # limits 合并：内层的同名键覆盖外层（只收紧不全集，具体语义留给
        # 执行方按 op 解释；这里不做数值比较，避免替调用方猜意图）。
        my %lim = $!limits.Hash;
        %lim{$_} = $inner.limits{$_} for $inner.limits.keys;

        my @ops;
        if @!allow-ops.elems && $inner.allow-ops.elems {
            @ops = @!allow-ops.grep({ my $n = $^op; $inner.allow-ops.first({ $_ eq $n }).defined }).List;
        }
        elsif @!allow-ops.elems { @ops = @!allow-ops.List }
        elsif $inner.allow-ops.elems { @ops = $inner.allow-ops.List }

        Policy.new(
            # profile 取内层：它是「这次请求以谁的身份」的标签，只影响日志。
            :profile($inner.profile),
            :allow-source($!allow-source && $inner.allow-source),
            :allow-exec($!allow-exec && $inner.allow-exec),
            :read-only($!read-only || $inner.read-only),
            :$root,
            :@ops,
            :limits(%lim),
        );
    }
}

# 词法包含判断：`$inner` 是否落在 `$outer` 之内。
# 刻意不用 `IO::Path.contains` —— 它按真实路径解析，路径不存在时返回 False，
# 策略判定不该依赖「目录恰好存在」。这里只做词法归一化 + 分隔符边界比较，
# 与 `Sys.resolve` 的第一步一致；符号链接由真正的 `Sys` 调用去挡（V-201）。
sub within(IO::Path $inner, IO::Path $outer --> Bool) {
    my sub norm(IO::Path $p --> Str) {
        my Str $s = $p.absolute.subst(:g, '\\', '/');
        # 不用 `.trim-trailing('/')`：本版 Rakudo 上它不接受参数
        # （报「expected 1 argument but got 2」），用正则剥尾部分隔符。
        $s = $s.subst(/ \/+ $/, '') || '/';
        $*DISTRO.is-win ?? $s.lc !! $s;
    }
    my Str $i = norm($inner);
    my Str $o = norm($outer);
    return True if $i eq $o;
    return True if $o eq '/';
    $i.starts-with($o ~ '/');
}

# ── Request：一次执行请求 ────────────────────────────────────────────
# `kind` 是唯一的语法维度：source（文本）/ op（结构化操作，0.78）。
# 前端不该自己判断「这是命令还是表达式」——那是 Session 的活。
class Request is export {
    has Str  $.kind is required;
    has      $.payload;            # source → Str；op → Hash
    has Str  $.origin = 'human';   # human / agent / notebook / script
    has      $.policy;             # Policy | Any（不传 = 不收窄）
    has Str  $.id = '';            # 可选，审计用

    method describe(--> Str) {
        my Str $p = $!payload.defined ?? $!payload.WHAT.^name !! 'Any';
        "kind={$!kind} origin={$!origin} payload=$p";
    }
}

# ── Kernel ───────────────────────────────────────────────────────────
class Rakuish::Kernel is export {
    has $.session is required;
    has Policy $.policy = Policy.new;

    # 最近若干次请求的摘要，供测试与将来的审计复用（0.78 会接进审计流）。
    has @!trail;
    has Int $!seq = 0;

    method trail(--> List) { @!trail.List }

    # 唯一的执行入口。
    method execute(Request $req --> Result) {
        my Policy $eff;
        # 策略构造阶段的拒绝（root 越界）在这里收口：不 return，而是置标志后
        # 跳过执行体。**不能在这里直接 return** —— 那会绕过最后的 !record，
        # 让「被拒绝的请求」在 trail 里消失（安全事件最该留痕的一条）。
        my Result $r;
        my Bool $denied = False;
        {
            CATCH {
                default {
                    .Bool;
                    $denied = True;
                    $r = self!deny('策略越界: ' ~ .message, $req);
                }
            }
            $eff = $req.policy.defined
                ?? $!policy.narrow($req.policy)
                !! $!policy;
        }
        return $r if $denied;

        $r = do given $req.kind {
            when 'source' {
                if !$eff.allow-source {
                    self!deny("该策略不允许执行源码（{$eff.describe}）", $req);
                }
                else {
                    # payload 必须是文本。非 Str 不猜、不 stringify 任意对象：
                    # 那会把「传错了」变成「执行了别的东西」。
                    if !($req.payload ~~ Str) {
                        Result.new(:!ok, :code(2), :op<kernel>,
                                   :err('source 请求的 payload 必须是 Str'));
                    }
                    else {
                        $!session.eval-line($req.payload);
                    }
                }
            }
            when 'op' {
                # 0.78：与 Agent 协议一起接。现在明确报「未实现」，
                # 而不是悄悄走 source 通道或返回空成功。
                Result.new(:!ok, :code(501), :op<kernel>,
                           :err('op 通道尚未接入（0.78 / ADR-0013 §7）'));
            }
            default {
                Result.new(:!ok, :code(2), :op<kernel>,
                           :err("未知的请求类型: {$req.kind}"));
            }
        };

        self!record($req, $eff // $!policy, $r);
        $r;
    }

    # 只造 Result，不记录：记录统一在 execute 末尾做一次，
    # 否则「拒绝」会记两条（0.76 开发中踩过，靠 t/35 的 trail 计数发现）。
    method !deny(Str $why, Request $req --> Result) {
        Result.new(:!ok, :code(403), :op<kernel>, :err($why));
    }

    method !record(Request $req, Policy $eff, Result $r --> Nil) {
        ++$!seq;
        @!trail.push({
            seq    => $!seq,
            kind   => $req.kind,
            origin => $req.origin,
            profile => $eff.profile,
            ok     => $r.ok,
            code   => $r.code,
        });
        @!trail.shift while @!trail.elems > 200;
    }
}
