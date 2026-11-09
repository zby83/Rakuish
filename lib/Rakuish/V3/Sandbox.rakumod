unit class Rakuish::V3::Sandbox;

# Rakuish::V3::Sandbox —— Agent 边界的安全策略集中地（设计 §6.3 / ADR 决策 5）。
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
# Agent 用 try-op 把 X::Rakuish::V3::Sandbox 收敛成响应，避免两套判据。

use JSON::Fast;
use Rakuish::V3::Result;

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

method exe-allowed(Str $exe --> Bool) {
    return False unless @!allowlist.elems;
    my Str $b = self!basename($exe);
    so ($b (elem) @!allowlist.map({ self!basename($_.Str) }).List)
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
