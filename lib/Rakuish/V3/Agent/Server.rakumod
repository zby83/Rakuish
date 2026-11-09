unit class Rakuish::V3::Agent::Server;

# Rakuish::V3::Agent::Server —— 传输层（设计 §6，只借用 v2 的 JSONL 思路）。
#
# 两种通道，共用同一个 Agent.handle-line：
#   · run-jsonl：stdin/stdout 或任意 IO 句柄，逐行请求-响应（默认，CI 友好）；
#   · serve-once：TCP 只绑 sandbox.host（默认 127.0.0.1），一个连接 = 一个会话。
#
# 传输层**不实现任何策略**：认证、白名单、上限、审计都在 Sandbox / Agent 里。
# 这里也没有 shell 字符串解析 —— 每行必须是结构化 JSON。

use JSON::Fast;
use Rakuish::V3::Agent;
use Rakuish::V3::Sandbox;

has Rakuish::V3::Sandbox $.sandbox is required;
has Str $.session-id = 'default';

method new-agent(--> Rakuish::V3::Agent) {
    Rakuish::V3::Agent.new(:sandbox($!sandbox), :session-id($!session-id))
}

# 逐行 JSONL；返回处理的请求数。
method run-jsonl($in = $*IN, $out = $*OUT,
                 Rakuish::V3::Agent :$agent = self.new-agent --> Int) {
    my Int $n = 0;
    for $in.lines -> $line {
        next if $line.trim.chars == 0;
        $out.say($agent.handle-line($line));
        $n = $n + 1;
    }
    $n
}

# 只绑 sandbox.host（默认 127.0.0.1，绝不用 INADDR_ANY）。
method listen(Int :$port = 0) {
    IO::Socket::INET.new(:listen, :localhost($!sandbox.host), :localport($port))
}

# 接受一个连接、处理到 EOF 后关闭。:on-ready 在 accept 之前回调端口，
# 让调用方（测试 / 启动器）能在不阻塞的情况下知道实际监听端口。
method serve-once(Int :$port = 0,
                  Rakuish::V3::Agent :$agent = self.new-agent,
                  Int :$max-lines = 1000,
                  :&on-ready --> Hash) {
    my $srv = self.listen(:$port);
    my Str $host = $srv.localhost.Str;
    my Int $real-port = $srv.localport.Int;
    &on-ready.($real-port) if &on-ready.defined;

    my $conn = $srv.accept;
    my Int $n = 0;
    for $conn.lines -> $line {
        last if $n >= $max-lines;
        next if $line.trim.chars == 0;
        $conn.say($agent.handle-line($line));
        $n = $n + 1;
    }
    $conn.close;
    $srv.close;
    { host => $host, port => $real-port, lines => $n }
}
