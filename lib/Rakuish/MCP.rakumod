unit module Rakuish::MCP;

# Rakuish::MCP —— 本地 MCP（Model Context Protocol）接入口（1.30.0）。
#
# 定位（ADR-0019 §5 恢复路径的窄化重开）：Rakuish 曾在 0.80 有一条 Agent 线
# （JSONL / TCP / 结构化 op），因「为了不可信输入付出的成本盖过能力」整体删除。
# MCP 服务器是它的**本地可信**子集：stdio 上的一条 JSON-RPC 2.0 线程，
# 调用方就是本机用户自己启动的 MCP 客户端（Claude Desktop / 其它 Agent），
# 与「本机 REPL」处于同一信任域 —— 因此：
#   · **不做**沙箱、白名单、token（Rakuish 是全权限本地 shell，ADR-0019）；
#   · 全部走 `Kernel.execute`（V-182：前端不得旁路 Kernel），审计 origin
#     记 `x-mcp`（0.112 的 escape hatch），`audit` 分账能查到；
#   · 协议只到 JSON-RPC 2.0 + MCP tools 这一层，不做 resource / prompt /
#     sampling —— 会话求值就是核心能力，别的以后按需加。
#
# 为什么是 stdio 新进程而不是复用引擎协议（Rakuish::Eval::Protocol）：
#   引擎协议是 REPL 父进程 ↔ 引擎子进程的**私有线格式**（seq / event 帧），
#   语义是「一格输入」；MCP 客户端需要的是 JSON-RPC 方法名 + tools 描述。
#   在 Server 里塞一层 JSON-RPC 转译会让两个前端互相污染（Server 的
#   $PROTO-IN 抓绝对句柄、config 语义都按 REPL 假设）；这里走独立进程，
#   Session 直接构造，与 `-e` 同一信任形状。
#
# stdio 契约（MCP 规范 2025-06-18 版 §transports）：
#   · stdin/stdout 各一行一个 JSON-RPC 消息（**不许**有别的字节）；
#   · 通知 / 响应没有 id 字段，请求有；
#   · 服务器收到 initialize 必须先回 capability 宣告才能接 tools 调用。
#
# 输出安全（V-324 同一条原则）：用户求值的值可能不可序列化（Complex / Sub /
# 自定义对象 / junction）。协议帧序列化失败**绝不能**带崩进程 —— 降级成
# 错误响应（isError + 文本提示），JSON-RPC 层再套一道 to-json 失败兜底。

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Display;
use Rakuish::Kernel;
use Rakuish::Kernel::Factory;
use Rakuish::REPL::Session;
use Rakuish::Audit;

our constant PROTOCOL-VERSION = '2025-06-18';
our constant SERVER-VERSION   = '1.30.0';

# ── 工具清单 ────────────────────────────────────────────────────────
# 只列真的能调的（Kernel capabilities 同一条纪律）。inputSchema 是
# JSON Schema 的一个**子集**（type/properties/required/additionalProperties），
# 客户端不该假设完整 JSON Schema 语义。

our sub tools(--> List) is export {
    [
        {
            name        => 'eval',
            description => '在 Rakuish 会话里求值一行输入。与本地 REPL 完全同语义：'
                           ~ 'Raku 表达式直接求值；以 `!` 开头则按 argv 运行外部命令'
                           ~ '（`!ls`、`!git status`）。跨调用持久：变量、声明、'
                           ~ 'cd 之后的 cwd 都保留在会话里。',
            inputSchema => {
                type       => 'object',
                properties => {
                    code => { type => 'string', description => '一行 Raku 代码或 `!` 命令' },
                },
                required              => ['code'],
                additionalProperties  => False,
            },
        },
        {
            name        => 'repl',
            description => '以 REPL 格渲染上一次调用的结果（含 Out[n] 标签、颜色关闭），'
                           ~ '并把输出存进会话历史 —— 适合把 eval 的收尾交给服务器。',
            inputSchema => {
                type       => 'object',
                properties => {},
            },
        },
        {
            name        => 'inspect',
            description => '内省一个名字（`Session.inspect-name`，与 REPL 的 `名字?` 同一份实现）。',
            inputSchema => {
                type       => 'object',
                properties => {
                    name => { type => 'string', description => '变量 / 函数 / 类型名' },
                },
                required             => ['name'],
                additionalProperties => False,
            },
        },
        {
            name        => 'info',
            description => '会话信息：cwd、格序号、配置、插件、历史条数。',
            inputSchema => {
                type       => 'object',
                properties => {},
            },
        },
        {
            name        => 'history',
            description => '本会话求值过的输入行列表。',
            inputSchema => {
                type       => 'object',
                properties => {},
            },
        },
        {
            name        => 'capabilities',
            description => 'Rakuish 能力矩阵（Kernel.capabilities）：request-kinds、'
                           ~ 'ops、展示格式、policy 字段。',
            inputSchema => {
                type       => 'object',
                properties => {},
            },
        },
        {
            name        => 'snapshot',
            description => '把当前会话存成快照（ADR-0022）。下次 start 时可恢复变量与声明。',
            inputSchema => {
                type       => 'object',
                properties => {},
            },
        },
    ];
}

# ── 服务器核心 ──────────────────────────────────────────────────────

class X::Rakuish::MCP is Exception {
    has Int $.code = -32603;
    has Str $.detail is required;
    has     $.data;
    method message(--> Str) { $!detail }
}

# 一次 JSON-RPC 调用跑完后的两样东西：响应 id 与（通知为 Nil）。
class Call is export {
    has $.id;                     # Str / Int / Nil（通知）
    has Hash $.result;            # 永不 Nil —— 出错也是 JSON-RPC error 对象
}

class Server is export {
    has $.session;
    has $.kernel;
    # 绝对句柄：Session 在 eval 时会 temp $*OUT / $*IN，协议流必须不受影响
    # （Server.rakumod V-340 同一个坑，这里在 new 的当口抓，还没人 temp）。
    has $!proto-in;
    has $!proto-out;
    has Bool $!initialized = False;
    has Int  $!seq = 0;

    submethod BUILD(:$session = Nil, :$audit = Nil) {
        $!proto-in  = $*IN;
        $!proto-out = $*OUT;
        $!session = $session.defined ?? $session
            !! Rakuish::REPL::Session.new(:color(False));
        $!session.set-tty(False);
        # Kernel 是唯一执行入口（V-182）。默认 Policy 即 local 全开 ——
        # 与 -e / REPL 同一信任域，不做第二套闸门（ADR-0019）。
        $!kernel = Rakuish::Kernel.new(:session($!session), :audit($audit.defined ?? $audit !! self!default-audit));
    }

    # 审计账本走与 -e / REPL 同一条解析（CLI.default-audit 的形状搬到这里 ——
    # MCP 不经 CLI 的 shared-audit，因为 bin 里已提前分流）：
    #   RAKUISH_AUDIT 环境变量 → $*HOME/.rakuish/audit.jsonl → 纯内存。
    # RAKUISH_NO_AUDIT=1 同样整体关闭。找不到 HOME 时纯内存，绝不弄崩。
    method !default-audit(--> Rakuish::Audit) {
        my Str $p = (%*ENV<RAKUISH_AUDIT> // '').Str;
        unless $p.chars {
            my $home = try { $*HOME };
            if $home.defined {
                my $d = $home.add('.rakuish');
                try { $d.mkdir unless $d.e };
                $p = $d.add('audit.jsonl').Str;
            }
        }
        Rakuish::Audit.new(:path($p), :default-origin<human>,
            :enabled(!(%*ENV<RAKUISH_NO_AUDIT> // '').Str.chars));
    }

    method !emit(%h --> Nil) {
        my Str $line = try { to-json(%h, :!pretty) };
        unless $line.defined {
            # 理论上不可达：!response 已把值降级成文本。仍兜底 —— 协议层
            # 宁可发一帧空错误，不能静默死。
            $line = '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"响应序列化失败"}}';
        }
        # Windows：`print` 出去的是 CRLF（nl-out 属性改不动 `$*OUT` 的实际
        # 转换，实测），客户端按行分割会把 \r 留在行尾，JSON-RPC 校验失败。
        # MCP 的 stdio 传输**必须**是 LF → 走 write(Blob)，完全绕开行层。
        $!proto-out.write(($line ~ "\n").encode('utf8'));
        $!proto-out.flush;
        Nil
    }

    # 响应帧 = `{jsonrpc, id, result|error}` 三键。**result 里的键不外溢**：
    # 官方 Python 客户端按 pydantic 的 discriminated union 校验，帧顶层多余
    # 字段（如把 initialize 的 protocolVersion 混到顶层）会判整帧非法（实测）。
    method !send(Call $c --> Nil) {
        my %frame = jsonrpc => '2.0', id => $c.id;
        %frame{ $c.result<result>:exists ?? 'result' !! 'error' } =
            $c.result<result>:exists ?? $c.result<result> !! $c.result<error>;
        self!emit(%frame) if $c.id.defined;
    }

    # 一个请求 → 一个 Call。不在方法表里的 method 抛 X（带 method-not-found 码）。
    method !handle(%msg --> Call) {
        my $id = %msg<id>;
        my Str $method = (%msg<method> // '').Str;
        my %params = (%msg<params> // %()) ~~ Hash ?? %(%msg<params>) !! %();

        given $method {
            when 'initialize' {
                $!initialized = True;
                # 响应**顶层不带** jsonrpc / id —— JSON-RPC 响应本就只回
                # result 或 error，id 由 !send 统一放；initialize 的 result
                # 里若混入 jsonrpc 字段，官方 Python 客户端的 pydantic 校验
                # 会把整帧当非法响应（实测）。
                return Call.new(:$id, :result(%(
                    result => %(
                        protocolVersion => PROTOCOL-VERSION,
                        capabilities    => {
                            tools => { listChanged => False },
                        },
                        serverInfo => {
                            name    => 'rakuish',
                            version => SERVER-VERSION,
                        },
                    ),
                )));
            }
            when 'notifications/initialized' {
                # 通知，无 id（有些客户端还是会带 —— 按通知处理，不回帧）。
                return Call.new(:id(Nil), :result(%()));
            }
            when 'ping' {
                # result 必须是对象（{}）不是 null —— pydantic 客户端判
                # null result 为非法帧（实测）。
                return Call.new(:$id, :result(%( result => %() )));
            }
            when 'tools/list' {
                self!require-init;
                return Call.new(:$id, :result(%(
                    result => %( tools => tools().List ),
                )));
            }
            when 'tools/call' {
                self!require-init;
                my Str $name = (%params<name> // '').Str;
                my %args = (%params<arguments> // %()) ~~ Hash ?? %(%params<arguments>) !! %();
                my %tool = self!call-tool($name, %args);
                return Call.new(:$id, :result(%( result => %tool<result> )));
            }
            default {
                die X::Rakuish::MCP.new(
                    :code(-32601),
                    :detail("Method not found: $method"),
                    :data("已知方法: initialize / notifications/initialized / ping / tools/list / tools/call"),
                );
            }
        }
    }

    method !require-init(--> Nil) {
        unless $!initialized {
            die X::Rakuish::MCP.new(
                :code(-32002),
                :detail('服务器尚未 initialize —— 客户端必须先发 initialize 请求'),
            );
        }
    }

    # 单个工具调用 → MCP tools/call 响应（content 数组 + isError）。
    # **任何**异常都收敛到 isError，绝不变成 JSON-RPC error —— 工具失败
    # 是正常返回路径，客户端该自己看到错误文本（MCP 规范 §tools）。
    method !call-tool(Str $name, %args --> Hash) {
        my $out = try { self!run-tool($name, %args) };
        if $! {
            my Str $msg = ($!.defined ?? ($!.message // $!.^name) !! '未知异常');
            # 序列化兜底（V-324 同一原则的 MCP 版）。
            my %r = try { %(
                result  => %(
                    content  => do { my @c; @c.push(%( type => 'text', text => "工具 $name 失败: $msg" )); @c },
                    isError  => True,
                ),
            ) };
            return %r // %(
                result  => %( content => do { my @c; @c.push(%( type => 'text',
                    text => "工具 $name 失败（错误信息本身不可序列化）" )); @c },
                    isError => True ),
            );
        }
        $out
    }

    method !run-tool(Str $name, %args --> Hash) {
        my $reply = do given $name {
            when 'eval' {
                my Str $code = (%args<code> // '').Str;
                die X::Rakuish::MCP.new(:detail('eval 缺少 code 参数')) unless $code.chars;
                self!eval($code);
            }
            when 'repl' {
                self!last-cell;
            }
            when 'inspect' {
                my Str $n = (%args<name> // '').Str;
                die X::Rakuish::MCP.new(:detail('inspect 缺少 name 参数')) unless $n.chars;
                my %h = $!kernel.inspect($n);
                %( text => (%h<text> // '').Str );
            }
            when 'info' {
                self!info;
            }
            when 'history' {
                %( text => self!history-text );
            }
            when 'capabilities' {
                my $r = $!kernel.execute(Request.new(:kind<op>, :payload(%(op => 'capabilities')), :origin<x-mcp>));
                my %h = $r.value ~~ Hash ?? %($r.value) !! %();
                %( text => to-json(%h, :pretty) );
            }
            when 'snapshot' {
                my $r = $!session.save-snapshot(:force);
                %( text => "已保存快照: {$!session.snapshot-path}" );
            }
            default {
                die X::Rakuish::MCP.new(:detail("未知工具: $name"));
            }
        }

        # $reply = Hash（text，可带 is-error）或 Result（eval / repl）。统一摊平
        # 成 content。content 数组**必须** push 组装：`[ %( ... ) ]` 在
        # Rakudo 2026.11 上会把内层 Hash 摊平成 Pair 序列（实测 2026.11，
        # JSON::Fast 按序输出两个假元素），官方客户端按 TextContent 校验直接拒收。
        my Str $text = $reply ~~ Hash ?? ($reply<text> // '').Str !! $reply<text>;
        my Bool $is-error = $reply ~~ Hash ?? ?($reply<is-error> // False) !! False;
        my %content = %( type => 'text', text => $text );
        my @content;
        @content.push(%content);
        %(
            result  => %(
                content => @content,
                isError => $is-error,
            ),
        )
    }


    # eval：走 Kernel.execute（审计 origin=x-mcp），返回**内容级**文本。
    # 不带 Out[n] 标签（MCP 客户端要的是内容，不是终端装饰），错误也走文本。
    # 求值失败返回 isError=True —— MCP 客户端靠这个位判断成败（规范 §tools），
    # 不该把编译错误伪装成正常输出。
    method !eval(Str $code --> Hash) {
        my $r = $!kernel.execute(Request.new(:kind<source>, :payload($code), :origin<x-mcp>));
        # 内容级展示包：text 档必有、零 ANSI；失败时就是错误文本。
        my $b = try { Rakuish::Display::bundle-from($r).to-hash(:format<text>) };
        my Str $text = $b.defined && $b<content>.defined
            ?? $b<content>.Str
            !! ($r.err.chars ?? $r.err !! '(空)');
        # stderr 捕获也计入失败：`!cmd` 退出码非 0 时 err 有话要说。
        # （?() 显式 Bool 化 —— Raku 的 || 链会漏出 Int。）
        my Bool $failed = (!$r.ok || ($r.err.chars && !$r.out.chars && !$r.value-defined)).Bool;
        %( text => $text, is-error => $failed );
    }

    # repl：重放上一格的终端视图 —— 渲染 + 入会话历史（`!finish` 同一条收尾）。
    method !last-cell(--> Hash) {
        my @h = $!session.history.List;
        die X::Rakuish::MCP.new(:detail('会话还没有历史')) unless @h.elems;
        my Str $last = @h[*-1].Str;
        my $r = $!session.eval-line($last);
        my Str $text = $!session.render($r);
        %( text => $text );
    }

    method !info(--> Hash) {
        my %i = $!session.^can('sys') ?? () !! %();
        my Str $cwd = try { $!session.sys.cwd.Str } // '';
        my Int $idx = try { $!session.index } // 0;
        my Int $hist = try { $!session.history.elems } // 0;
        my Int $plugins = try { $!session.plugins.names.elems } // 0;
        %( text => "cwd=$cwd\nindex=$idx\nhistory=$hist\nplugins=$plugins\nmcp-protocol={PROTOCOL-VERSION}" );
    }

    method !history-text(--> Str) {
        my @h = $!session.history.List;
        return '(空)' unless @h.elems;
        @h.map({ "{++$}: {.Str}" }).join("\n")
    }

    # 主循环：逐行读 JSON-RPC；EOF / 致命协议错 → 退出（返回码由调用方取）。
    method serve(--> Int) {
        loop {
            my $line = $!proto-in.get;
            return 0 unless $line.defined;      # EOF：客户端关闭 = 正常退出
            next unless $line.trim.chars;
            # 坏 JSON 的兜底帧必须走同一条 !emit（!send 会因为 id=Nil 静默）。
            my $ok-json = try { from-json($line) };
            if !$ok-json.defined || !($ok-json ~~ Hash) {
                self!emit(%(
                    jsonrpc => '2.0',
                    id      => Nil,
                    error   => %(
                        code    => -32700,
                        message => 'Parse error（不是合法 JSON）',
                    ),
                ));
                next;
            }
            my %msg = %($ok-json);
            my Bool $is-request = %msg<id>:exists;
            my $c = try { self!handle(%msg) };
            if $! {
                my $x = $!;
                my Int $code = $x ~~ X::Rakuish::MCP ?? $x.code !! -32603;
                my %err = %( code => $code, message => ($x.message // $x.^name) );
                %err<data> = $x.data if $x ~~ X::Rakuish::MCP && $x.data.defined;
                if $is-request {
                    self!send(Call.new(:id(%msg<id>), :result(%( error => %err ))));
                }
                # 通知上的错误不回帧（JSON-RPC 规范）；记 stderr 供调试。
                else {
                    $*ERR.say: "rakuish mcp: 通知 {$x.message}";
                }
                next;
            }
            # 有 id 才回帧；通知（notifications/initialized）只执行不回。
            self!send($c) if $c.id.defined;
        }
    }
}

# CLI 分派入口：`rakuish mcp`。返回进程退出码。
our sub serve(--> Int) is export {
    my $s = Server.new;
    $s.serve
}
