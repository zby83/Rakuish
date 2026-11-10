unit class Rakuish::Sandbox;

# Rakuish::Sandbox —— Agent 边界的安全策略集中地（设计 §6.3 / ADR 决策 5）。
#
# 设计 §6.3 要求：「这些都应该在 Sandbox 里实现，而不是在业务代码里
# 写 is-win 或 if」。所以 op 白名单、exec 开关、命令白名单、大小 / 超时 /
# 输出上限、token、审计全部在这里，Agent 只做「结构化 op → Sys 方法」的映射。
#
# 默认值（全部按设计推荐值）：
#   监听 127.0.0.1 · 启动时生成 token · 显式 root · exec 默认关闭
#   读写 1 MiB · 超时 30s · 输出 1 MiB · 审计 JSONL
#
# 路径越界不在这里重写一套：Sys.resolve 已有词法归一化 + root 校验，
# Agent 用 try-op 把 X::Rakuish::Sandbox 收敛成响应，避免两套判据。

use JSON::Fast;
use Rakuish::Result;

has $.root is required;
has Str  $.host       = '127.0.0.1';
has Str  $.token;
has Bool $.allow-exec = False;
has @.allowlist;
has Int  $.max-bytes  = 1024 * 1024;
has Int  $.timeout-ms = 30_000;
has Int  $.max-output = 1024 * 1024;
has $.audit-log;
has @!entries;

# eval 刻意不开放：Agent 边界不执行任意 Raku 代码（设计把它标为「可选」，
# 且开放后 root / allowlist / 审计全部可被绕过）。
my constant OPS = <
    read_file read write_file write list_dir list ls stat exec
    rm mkdir cp mv glob
>;

submethod TWEAK() {
    $!root = $!root.Str.IO.absolute.IO;
    $!token = self!fresh-token unless $!token.defined && $!token.chars;
    if $!audit-log.defined {
        $!audit-log = $!audit-log.Str.IO unless ($!audit-log ~~ IO::Path);
    }
}

method !fresh-token(--> Str) {
    # 本地回环会话 token：本机 PRNG，**非密码学强度**。 production 部署应
    # 显式 --token 传入外部 CSPRNG 生成的值。如实标注，不假装是安全随机源。
    (^32).map({ (rand * 256).Int }).map(*.fmt('%02x')).join
}

method allowed-ops(--> List) { OPS.List }
method op-allowed(Str $op --> Bool) { so ($op (elem) OPS.List) }

# Windows 上 exe 常带 .exe 后缀，白名单里既可以写 `git` 也可以写绝对路径。
method !basename(Str $s --> Str) {
    $s.IO.basename.lc.subst(/ '.exe' $ /, '')
}

method !path-qualified(Str $s --> Bool) {
    $s.contains('/') || $s.contains('\\')
}

# 把可执行文件解析成真实路径；解析不到（不存在 / 坏链接）返回空串。
method !real-exe(Str $s --> Str) {
    my $r = try { $s.IO.resolve };
    return '' unless $r ~~ IO::Path;
    $r.Str;
}

method !same-path(Str $a, Str $b --> Bool) {
    my Str $x = $a.subst(:g, '\\', '/');
    my Str $y = $b.subst(:g, '\\', '/');
    $x = $x.lc if $*DISTRO.is-win;
    $y = $y.lc if $*DISTRO.is-win;
    $x eq $y;
}

# 安全规则：
#   · 请求里带路径分隔符（/ 或 \）⇒ 必须与白名单里的绝对路径
#     canonicalize 后精确匹配；不能拿 basename 冒充。
#   · 请求里是裸命令名 ⇒ 只和裸命令名白名单条目按 basename 匹配。
method exe-allowed(Str $exe --> Bool) {
    return False unless @!allowlist.elems;

    my Bool $exe-qualified = self!path-qualified($exe);
    if $exe-qualified {
        my Str $real = self!real-exe($exe);
        return False unless $real.chars;
        for @!allowlist -> $a {
            my Str $entry = $a.Str;
            next unless self!path-qualified($entry);
            my Str $allowed-real = self!real-exe($entry);
            next unless $allowed-real.chars;
            return True if self!same-path($real, $allowed-real);
        }
        return False;
    }

    my Str $b = self!basename($exe);
    for @!allowlist -> $a {
        my Str $entry = $a.Str;
        next if self!path-qualified($entry);
        return True if self!basename($entry) eq $b;
    }
    False;
}

# 请求级 env 不是“任意透传”：只允许语言/时区这类安全键。
# LD_PRELOAD / LD_LIBRARY_PATH / DYLD_* / BASH_ENV / PYTHONPATH / NODE_OPTIONS
# 等都能让白名单程序加载任意代码，必须拒绝。
method env-allowed(Str $key --> Bool) {
    my Str $k = $key.uc;
    return True if $k eq 'LANG' || $k eq 'LANGUAGE' || $k eq 'TZ';
    return True if $k.starts-with('LC_');
    False;
}

method authorize(Str $op, %req --> Result) {
    return Result.new(:!ok, :code(403), :op($op), :err("op 不允许: $op"))
        unless self.op-allowed($op);

    if $op eq 'exec' {
        my $a = %req<argv>;
        return Result.new(:!ok, :code(400), :op($op),
                          :err('exec 需要 argv 数组'))
            unless $a ~~ Positional && $a.elems > 0;
        my Str $exe = $a[0].Str;
        # ADR 决策 5：默认不允许 exec，必须显式开启。
        return Result.new(:!ok, :code(403), :op($op),
                          :err('exec 未开启：需显式 --allow-exec'))
            unless $!allow-exec;
        return Result.new(:!ok, :code(403), :op($op),
                          :err("命令不在白名单: $exe"))
            unless self.exe-allowed($exe);

        # 请求级 env：只允许安全键；危险变量会让白名单程序执行任意代码。
        with %req<env> {
            return Result.new(:!ok, :code(400), :op($op),
                              :err('exec.env 必须是对象'))
                unless $_ ~~ Associative;
            for $_.kv -> $k, $v {
                return Result.new(:!ok, :code(403), :op($op),
                                  :err("env 不允许: {$k.Str}"))
                    unless self.env-allowed($k.Str);
            }
        }
    }
    Result.new(:ok, :op($op))
}

# 请求可以调小，但永远调不大（防止绕过默认上限）。
method clamp-bytes($n --> Int) {
    my Int $v = ($n // $!max-bytes).Int;
    $v > 0 && $v <= $!max-bytes ?? $v !! $!max-bytes
}
method clamp-timeout($n --> Int) {
    my Int $v = ($n // $!timeout-ms).Int;
    $v > 0 && $v <= $!timeout-ms ?? $v !! $!timeout-ms
}
method clamp-output($n --> Int) {
    my Int $v = ($n // $!max-output).Int;
    $v > 0 && $v <= $!max-output ?? $v !! $!max-output
}

method audit(%entry --> Nil) {
    my %e = %entry;
    %e<ts> = DateTime.now.Str;
    @!entries.push(%e);
    if $!audit-log.defined {
        # 单行 JSONL：必须 :!pretty，默认 pretty 会把一条记录拆成多行。
        try { $!audit-log.spurt(to-json(%e, :!pretty) ~ "\n", :append) }
    }
    Nil
}

method entries(--> List) { @!entries.List }

method summary(--> Hash) {
    { host => $!host, root => $!root.Str, allow_exec => $!allow-exec,
      allowlist => @!allowlist.List, max_bytes => $!max-bytes,
      timeout_ms => $!timeout-ms, max_output => $!max-output,
      token => $!token }
}
