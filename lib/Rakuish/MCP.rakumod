unit module Rakuish::MCP;

# Rakuish::MCP —— 本地 MCP（Model Context Protocol）接入口（1.30.2）。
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
#   · 通知 / 响应没有 id 字段，请求有（含 id:null —— 那是请求，必须回帧）；
#   · 服务器收到 initialize 必须先回 capability 宣告才能接 tools 调用。
#
# 无超时 / 无 cancel（对照 ADR-0021 对 REPL 的同一声明）：`while 1 {}` 会
# 永久卡死服务器，且阻塞在 eval 里的求值读不到 `notifications/cancelled`
# （当前实现不消费它）。这是有意取舍 —— MCP 服务器与本机 REPL 同一信任域，
# 调用方就是本机用户自己启动的客户端；要中断只能关掉连接。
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
our constant SERVER-VERSION   = '1.55.1';

# ── 工具清单（1.49.0 / ADR-0104：7 → 2）─────────────────────────────
# MCP 的成本结构：tools/list 的 schema 会被客户端塞进**每一轮**上下文，
# 工具个数 × 描述长度是每轮都要付的税（实测 1.48.1：7 工具 1747 字节
# ≈1.6–2.4k token；本版：2 工具 ~1280 字节 ≈320–350 token，省 ~80%）。
# 只保留「每次会话都可能用到且不能由另一个工具完成」的：
#   · eval —— 核心能力；
#   · session —— 四个只读内省合成一个，`snapshot`（写盘副作用）移出工具面。
# 描述写给模型看：做什么 + 坑在哪（省掉一次白跑的调用），见 docs/DESIGN-MCP-AI-TOKEN.md §3.2。

our sub tools(--> List) is export {
    [
        {
            name        => 'eval',
            description => 'Evaluate one Rakuish cell. Raku code runs with REPL semantics; '
                ~ 'input starting with `!` runs an external command in argv form (`!ls`). '
                ~ 'Code may span multiple lines. State persists across calls: variables, subs, '
                ~ 'classes and cwd. No TTY and no .rakuishrc; prompt() fails. When the code '
                ~ 'prints nothing, its last value is shown as `=> value`. A failed cell returns '
                ~ 'isError=true with the message and the session survives.',
            inputSchema => {
                type       => 'object',
                properties => {
                    code => { type => 'string',
                        description => 'Raku code or a `!` command; may span multiple lines' },
                },
                required             => ['code'],
                additionalProperties => False,
            },
        },
        {
            name        => 'session',
            description => 'Read-only view of the session eval uses. '
                ~ 'what: info | history | inspect (needs name) | capabilities. '
                ~ 'capabilities is compact JSON; the rest is plain text.',
            annotations => { readOnlyHint => True },
            inputSchema => {
                type       => 'object',
                properties => {
                    what => {
                        type => 'string',
                        enum => ['info', 'history', 'inspect', 'capabilities'],
                        description => 'info: cwd, cells, history/plugin counts. '
                            ~ 'history: inputs so far. inspect: kind/type/value of name. '
                            ~ 'capabilities: kernel matrix.',
                    },
                    name => { type => 'string',
                        description => 'name to inspect (variable, sub or type); required when what=inspect' },
                },
                required             => ['what'],
                additionalProperties => False,
            },
        },
    ];
}

# 1.49.0 / ADR-0104：共享语义只写一次，放 initialize.instructions（MCP
# 2025-06-18 的 InitializeResult 标准字段）。客户端把它当系统提示的一部分，
# 比在 7 个工具描述里各抄一遍便宜得多（一次约 430 字符 ≈ 110 token）。
our constant INSTRUCTIONS =
    'rakuish is a local Raku REPL and shell: every eval call is one REPL cell, and state '
    ~ '(variables, subs, classes, cwd) persists across calls. Input starting with `!` runs an '
    ~ 'external command in argv form. Use session(what=...) for info, history, inspect, or the '
    ~ 'capability matrix. A failed cell returns isError=true and the session survives; a '
    ~ 'compile/runtime error names the line inside the code you submitted. There is no TTY and '
    ~ 'no .rakuishrc.';

# ── 服务器核心 ──────────────────────────────────────────────────────

class X::Rakuish::MCP is Exception {
    has Int $.code = -32603;
    has Str $.detail is required;
    has     $.data;
    method message(--> Str) { $!detail }
}

# 一次 JSON-RPC 调用跑完后的两样东西：响应 id 与（通知为 Nil）。
class Call is export {
    has $.id;           # Str / Int / Nil（id:null 的请求也是 Nil）
    has Hash $.result;  # 永不 Nil —— 出错也是 JSON-RPC error 对象
    # 🟡-5（审查 2026-12-12）：区分「通知（无 id 键，不回帧）」与「请求
    # （有 id 键，值可为 null，**必须**回帧）」。$c.id 为 Nil 两种情况都有，
    # 光看 id 分不出 —— 由 !handle 按 %msg<id>:exists 决定后落在这里。
    has Bool $.is-notification = False;
}

class Server is export {
    has $.session;
    has $.kernel;
    # 绝对句柄：Session 在 eval 时会 temp $*OUT / $*IN，协议流必须不受影响
    # （Server.rakumod V-340 同一个坑，这里在 new 的当口抓，还没人 temp）。
    has $!proto-in;
    has $!proto-out;
    has Bool $!initialized = False;
    # 🟡-6：协议输出已断（客户端先关了 stdout）。写不进协议流就优雅退出，
    # 不能再让 write/flush 的异常一路抛出带栈 trace 污染 stderr 日志通道。
    has Bool $!dead = False;
    # 1.49.0 / ADR-0104：执行段看门狗（--timeout，默认 120s，0 = 关）。
    # eval 里 `while 1 {}` / 不返回的 `!` 命令会把单线程主循环钉死；到点时
    # 看门狗线程写一条**预序列化**的 isError 帧然后 exit 0（客户端下次调用
    # 自动重启一个干净进程，状态丢失写进错误文本）。只在 tools/call 执行段
    # armed；排队读帧 / initialize / ping 不 arm。
    has Int  $!timeout = 120;
    has Str  $!wd-id   = '';
    has Instant $!wd-t0;
    has atomicint $!wd-armed = 0;

    submethod BUILD(:$session = Nil, :$audit = Nil, :$timeout = 120) {
        $!proto-in  = $*IN;
        $!proto-out = $*OUT;
        # 1.49.0 / P0：minimal 会话（Phase 1 语义）。AI 会话要的是「干净 +
        # 快」，用户 config / 启动 hook / 每格快照写盘都是负担：minimal 跳过
        # load-config / apply-features / init-snapshot，快照整体关闭（不再
        # 每格把 %.state 序列化落盘 —— 这正是 MCP 会话的内存/磁盘大头）。
        # 功能包语义不受影响：feature-on 对空表回落默认值（大多为开），
        # seek / sync 等命令在 MCP 里照常可用。
        $!session = $session.defined ?? $session
            !! Rakuish::REPL::Session.new(:color(False), :minimal(True));
        $!session.set-tty(False);
        # 🔴-2（审查 2026-12-12）：MCP 的 $*IN **就是** JSON-RPC 协议管道。
        # Session 未注入 input-handler 时，prompt() 退回原生 $*IN.get，
        # 会把下一条请求帧当答案读走（实测 id=3 那一帧被消费、id=3 永远
        # 无响应）。注入 handler 让 prompt 明确报错 —— 绝不读协议句柄
        # （Eval/Server.rakumod V-340 同一原则）。
        $!session.input-handler = -> Str $prompt {
            die X::Rakuish::MCP.new(
                :detail("MCP 模式没有 stdin，prompt 不可用（{$prompt}）"),
            );
        };
        # Kernel 是唯一执行入口（V-182）。默认 Policy 即 local 全开 ——
        # 与 -e / REPL 同一信任域，不做第二套闸门（ADR-0019）。
        $!kernel = Rakuish::Kernel.new(:session($!session), :audit($audit.defined ?? $audit !! self!default-audit));
        $!timeout = $timeout;
        self!start-watchdog;
    }

    # 看门狗线程：轮询 armed 状态，超时写**手写 JSON 字符串**（绝不用
    # JSON::Fast / Session —— 主线程可能正卡在 EVAL 里持着锁 / 内存）。
    # exit 从非主线程调用在本机 Rakudo 2026.11 实测可行（docs/DESIGN-MCP-AI-TOKEN.md §6）。
    method !start-watchdog(--> Nil) {
        return unless $!timeout > 0;
        start {
            loop {
                sleep 0.25;
                next unless $!wd-armed && $!wd-id.chars;
                next if (now - $!wd-t0).Num < $!timeout;
                my Str $msg = 'evaluation ran longer than ' ~ $!timeout
                    ~ 's and the engine cannot be interrupted mid-evaluation, so this server '
                    ~ 'exits now; the next call starts a fresh session (state is lost). '
                    ~ 'Raise the limit with rakuish mcp --timeout=SECS (0 disables).';
                my Str $line = '{"jsonrpc":"2.0","id":' ~ $!wd-id
                    ~ ',"result":{"content":[{"type":"text","text":"' ~ $msg
                    ~ '"}],"isError":true}}';
                try {
                    $!proto-out.write(($line ~ "\n").encode('utf8'));
                    $!proto-out.flush;
                }
                exit 0;
            }
        };
        Nil
    }

    # 执行段 armed / disarm。id 在 arm 时一次性序列化成 Str 存好，
    # 到点只做「拼字符串 + write + flush」（见上）。
    method !wd-arm(Str $id-json --> Nil) {
        return unless $!timeout > 0;
        $!wd-id = $id-json;
        $!wd-t0 = now;
        $!wd-armed = 1;
        Nil
    }

    method !wd-disarm(--> Nil) {
        $!wd-armed = 0;
        $!wd-id = '';
        Nil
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
        # 🟡-6（审查 2026-12-12）：客户端先关 stdout 再关 stdin 时（MCP 关闭
        # 常见顺序）write/flush 会抛。包进 try（块内赋值，块外只读 Bool ——
        # 直接 `my $ok = try {...}` 再 `unless $ok` 会让 Failure 在布尔
        # 上下文重新抛出），失败记 $!dead —— serve 主循环据此优雅退出
        # （rc=0），不让栈 trace 污染 stderr 日志通道。
        my Bool $ok = False;
        try {
            $!proto-out.write(($line ~ "\n").encode('utf8'));
            $!proto-out.flush;
            $ok = True;
        }
        $!dead = !$ok;
        Nil
    }

    # 响应帧 = `{jsonrpc, id, result|error}` 三键。**result 里的键不外溢**：
    # 官方 Python 客户端按 pydantic 的 discriminated union 校验，帧顶层多余
    # 字段（如把 initialize 的 protocolVersion 混到顶层）会判整帧非法（实测）。
    # 🟡-5：id:null 的**请求**必须回帧（id 键存在、值为 null）；只有通知
    # （is-notification，无 id 键）不回。回不回由 !handle 判定，!send 不再看
    # `$c.id.defined` —— 那会把 id:null 的请求当成通知静默丢掉（实测挂等）。
    method !send(Call $c --> Nil) {
        my %frame = jsonrpc => '2.0', id => $c.id;
        %frame{ $c.result<result>:exists ?? 'result' !! 'error' } =
            $c.result<result>:exists ?? $c.result<result> !! $c.result<error>;
        self!emit(%frame) unless $c.is-notification;
    }

    # 一个请求 → 一个 Call。不在方法表里的 method 抛 X（带 method-not-found 码）。
    method !handle(%msg --> Call) {
        # 🟡-5（审查 2026-12-12）：缺 method 字段 = 请求形状非法（-32600），
        # 不是「未知方法」（-32601）。
        die X::Rakuish::MCP.new(
            :code(-32600),
            :detail('Invalid Request（缺 method 字段）'),
        ) unless (%msg<method> // '').Str.chars;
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
                # 1.49.0 / ADR-0104：加 instructions（2025-06-18 标准字段，
                # 与 protocolVersion / capabilities / serverInfo 平级）。
                return Call.new(:$id, :result(%(
                    result => %(
                        protocolVersion => PROTOCOL-VERSION,
                        instructions    => INSTRUCTIONS,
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
                return Call.new(:id(Nil), :result(%()), :is-notification);
            }
            when 'logging/setLevel' {
                # 🟡-5：未宣告 logging 能力，但真实客户端仍会发（实测）。
                # 回成功空结果 —— 拒绝会打断部分客户端的启动流程。
                return Call.new(:$id, :result(%( result => %() )));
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
                # 1.49.0 / ADR-0104：参数形状错误 / 未知工具 → JSON-RPC **-32602**
                # （规范要求，客户端不会重试）；执行失败才走工具结果 isError。
                # 校验放在 !handle 而非 !call-tool：抛出的 X::Rakuish::MCP 由主
                # 循环 catch 统一发 error 帧，不会退化成 isError。
                unless $name (elem) <eval session> {
                    die X::Rakuish::MCP.new(
                        :code(-32602),
                        :detail("unknown tool: $name (this server has eval and session)"),
                    );
                }
                if $name eq 'eval' {
                    my $code = %args<code>;
                    unless $code.defined && $code ~~ Str && $code.Str.trim.chars {
                        die X::Rakuish::MCP.new(
                            :code(-32602),
                            :detail('eval requires a string argument `code`'),
                        );
                    }
                }
                else {
                    my Str $what = (%args<what> // '').Str;
                    unless $what (elem) <info history inspect capabilities> {
                        die X::Rakuish::MCP.new(
                            :code(-32602),
                            :detail('session: what must be one of info | history | inspect | capabilities'),
                        );
                    }
                    if $what eq 'inspect' && !(%args<name> // '').Str.chars {
                        die X::Rakuish::MCP.new(
                            :code(-32602),
                            :detail('session: what=inspect requires `name`'),
                        );
                    }
                }
                # 执行段 armed：eval / session 都 arm（session 快，但 inspect 可能慢）。
                my Str $id-json = try { to-json($id, :!pretty) } // '"null"';
                self!wd-arm($id-json);
                my %tool;
                {
                    CATCH { default { self!wd-disarm; .throw } }
                    %tool = self!call-tool($name, %args);
                }
                self!wd-disarm;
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
                result => %(
                    content  => do { my @c; @c.push(%( type => 'text', text => "工具 $name 失败: $msg" )); @c },
                    isError  => True,
                ),
            ) };
            return %r // %(
                result => %( content => do { my @c; @c.push(%( type => 'text',
                    text => "工具 $name 失败（错误信息本身不可序列化）" )); @c },
                    isError => True ),
            );
        }
        $out
    }

    # 1.49.0 / ADR-0104：工具面收窄为 eval + session。参数形状校验已在
    # !handle 的 tools/call 分支做完（-32602），这里只负责执行。
    method !run-tool(Str $name, %args --> Hash) {
        my $reply = do given $name {
            when 'eval' {
                self!eval((%args<code> // '').Str);
            }
            when 'session' {
                my Str $what = (%args<what> // '').Str;
                given $what {
                    when 'info'    { self!session-info }
                    when 'history' { %( text => self!history-text ) }
                    when 'inspect' { self!session-inspect((%args<name> // '').Str) }
                    when 'capabilities' { self!session-capabilities }
                    default {
                        die X::Rakuish::MCP.new(:detail("session: 未知 what: $what"));
                    }
                }
            }
            default {
                die X::Rakuish::MCP.new(:detail("未知工具: $name"));
            }
        }

        # 所有分支都返回 Hash（text，可带 is-error）—— 统一摊平成 content。
        # content 数组**必须** push 组装：`[ %( ... ) ]` 在
        # Rakudo 2026.11 上会把内层 Hash 摊平成 Pair 序列（实测 2026.11，
        # JSON::Fast 按序输出两个假元素），官方客户端按 TextContent 校验直接拒收。
        # 1.49.0 / ADR-0104：isError **只在 true 时出现**（规范默认 false，
        # 每帧省 ~15 字节）。
        my Str $text = ($reply<text> // '').Str;
        my Bool $is-error = $reply ~~ Hash ?? ?($reply<is-error> // False) !! False;
        my %content = %( type => 'text', text => $text );
        my @content;
        @content.push(%content);
        my %result = %( content => @content );
        %result<isError> = True if $is-error;
        %( result => %result )
    }


    # eval：走 Kernel.execute（审计 origin=x-mcp），返回**内容级**文本。
    # 不带 Out[n] 标签（MCP 客户端要的是内容，不是终端装饰），错误也走文本。
    # 求值失败返回 isError=True —— MCP 客户端靠这个位判断成败（规范 §tools），
    # 不该把编译错误伪装成正常输出。
    #
    # 🔴-3（审查 2026-12-12）：取值顺序按「打印的输出 → stderr → 内容级展示」
    # 排，不再先问 bundle —— bundle 的 value-优先是给终端/notebook 设计的：
    #   · say 1 的 out='1'，bundle 却把 value(True) 当展示 → 打印丢了；
    #   · op=exec 的 value 是 Sys::Proc 的**审计 Hash**，渲染即泄漏；
    #   · display(42) 的 value 是 Shown 哨兵，bundle 给空串。
    method !eval(Str $code --> Hash) {
        my $r = $!kernel.execute(Request.new(:kind<source>, :payload($code), :origin<x-mcp>));
        my Str $text;
        if $r.out.chars {
            $text = $r.out.chomp;
            $text ~= "\n" ~ $r.err.chomp if $r.err.chars;
        }
        elsif $r.err.chars {
            $text = $r.err.chomp;
        }
        elsif $r.value ~~ Rakuish::Result::WriteResult {
            # DSL write()/append() 的表达式值：out/err 都空，bundle 只会 dump
            # 对象地址。给与 REPL 渲染同口径的 wrote 摘要（审查期望表）。
            my $w = $r.value;
            $text = "wrote {$w.bytes} bytes to {$w.path.subst(:g, '\\', '/')}";
            $text ~= ' (backup: ' ~ $w.backup.subst(:g, '\\', '/') ~ ')' if $w.backup.chars;
        }
        elsif $r.op eq 'exec' {
            # 硬规则：op=exec 的 value 是内部审计 Hash，**绝不**渲染。
            $text = $r.ok ?? '(command finished, no output)' !! '(command failed)';
        }
        else {
            my $b = try { Rakuish::Display::bundle-from($r).to-hash(:format<text>) };
            if $b.defined && $b<content>.defined && $b<content>.chars {
                $text = $b<content>.Str;
            }
            elsif (try { $r.value.defined }) && !($r.value ~~ Nil) {
                # 1.49.0 / ADR-0104：纯值兜底 `=> <gist>`（照抄 rakupp 的
                # runEval）。只在 bundle 给不出文本、值又确实定义时补 ——
                # 别把已经正常出值（7*7 → 49）的形态改成 `=> 49`。
                my Str $g = try { $r.value.gist } // (try { $r.value.raku } // '(unprintable value)');
                $text = '=> ' ~ $g;
            }
            else {
                $text = '(no output)';
            }
        }
        # 🔴-1 配套：MCP 的入口主循环没人调 log-line，格记录（V-307）的
        # rendered 键一直缺失（repl 工具已删，但 cells 记账与审计仍要）。
        # 这里补一次 —— 既写 cells 的 rendered，也走同一份会话日志
        # （log-on 时；MCP 默认关，纯内存补写，无副作用）。
        my Str $rendered = try { $!session.render($r) } // '';
        $!session.log-line($code, $r, $rendered);
        # is-error = 求值没成功（编译错误 / 运行时异常 / !cmd 非 0 退出）。
        my Bool $failed = !$r.ok;
        %( text => mcp-error-text($text), is-error => $failed );
    }

    # 1.49.0 / ADR-0104：session(what=info) —— 单行，去掉 mcp-protocol
    # （模型不需要协议版本号）。
    method !session-info(--> Hash) {
        my Str $cwd = try { $!session.sys.cwd.Str } // '';
        my Int $idx = try { $!session.index } // 0;
        my Int $hist = try { $!session.history.elems } // 0;
        my Int $plugins = try { $!session.plugins.names.elems } // 0;
        %( text => "cwd={$cwd} cells={$idx} history={$hist} plugins={$plugins}" );
    }

    method !session-inspect(Str $n --> Hash) {
        my %h = $!kernel.inspect($n);
        %( text => (%h<text> // '').Str );
    }

    # 1.49.0 / ADR-0104：session(what=capabilities) —— 紧凑 JSON（:!pretty），
    # 缩进与换行是纯 token 浪费。
    method !session-capabilities(--> Hash) {
        my $r = $!kernel.execute(Request.new(:kind<op>,
            :payload(%(op => 'capabilities')), :origin<x-mcp>));
        my %h = $r.value ~~ Hash ?? %($r.value) !! %();
        %( text => to-json(%h, :!pretty) );
    }

    # repl：1.49.0 / ADR-0104 已从工具面删除 —— 它回的是带终端装饰的渲染
    # 副本，eval 已经回过内容；MCP 是给 Agent 的，不是给终端回放的。
    # （!last-cell 与 !info 一并删除，见 git history 1.48.x。）

    method !history-text(--> Str) {
        my @h = $!session.history.List;
        return '(空)' unless @h.elems;
        # 🟡-4（审查 2026-12-12）：原 `{++$}` 里 `$` 不是 `$_`，每轮都从
        # 未初始化标量加 1 → 编号全是 1。用独立计数器 —— `{++$_}` 也不行：
        # $_ 绑定到元素（Str），Raku 的 `++` 对字符串是**字符递增**（实测
        # "say 1" ++ → "say 2"，7*7 ++ → 7*8），编号跟着内容漂。
        my Int $i = 0;
        @h.map({ "{++$i}: {.Str}" }).join("\n")
    }

    # 主循环：逐行读 JSON-RPC；EOF / 致命协议错 → 退出（返回码由调用方取）。
    method serve(--> Int) {
        loop {
            # 🟡-6：协议输出已断（客户端先关了 stdout）→ 优雅退出，别再写。
            return 0 if $!dead;
            # 🟡-6：漏网异常（工具 / !emit 之外的路）也收敛 —— 记一行 stderr
            # 供调试，进程优雅退出，不让栈 trace 污染客户端日志。
            CATCH {
                default {
                    $*ERR.say("rakuish mcp: 主循环异常 {$!.message}");
                    return 0;
                }
            }
            my $line = $!proto-in.get;
            return 0 unless $line.defined;      # EOF：客户端关闭 = 正常退出
            next unless $line.trim.chars;
            my $ok-json = try { from-json($line) };
            if !$ok-json.defined {
                # 坏 JSON 的兜底帧必须走同一条 !emit（!send 会因为 id=Nil 静默）。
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
            # 🟡-5：JSON 合法但形状非法 —— 批量数组帧（MCP 2025-06-18 不支持）
            # 回 -32600 Invalid Request，不是 -32700（JSON 本身能解析）。
            if !($ok-json ~~ Hash) {
                self!emit(%(
                    jsonrpc => '2.0',
                    id      => Nil,
                    error   => %(
                        code    => -32600,
                        message => 'Invalid Request（帧必须是单个 JSON-RPC 对象，不支持批量）',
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
            # 🟡-5：请求（id 键存在，含 id:null）回帧；通知（无 id 键）不回。
            self!send($c) unless $c.is-notification;
        }
    }
}

# CLI 分派入口：`rakuish mcp [--timeout=SECS]`。返回进程退出码。
# 1.49.0 / ADR-0104：--timeout 看门狗（默认 120s，0 = 关）；未知参数
# stderr 一行 + 返回 2（**stdout 一个字节都不能写**，stdio 是协议流）。
our sub serve(*@args --> Int) is export {
    my Int $timeout = 120;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s ~~ /^ '--timeout' '='? (\d+) $/ {
            $timeout = +$0;
        }
        else {
            $*ERR.say: "rakuish mcp: 未知参数 {$s}（用法: rakuish mcp [--timeout=SECS]，0 = 关）";
            return 2;
        }
    }
    my $s = Server.new(:$timeout);
    $s.serve
}

# 1.49.0 / ADR-0104：错误文本规范化（纯函数，便于单测）。
# 模型看不到服务端会话历史编号（「第 N 格」），只认提交代码内的行号：
#   编译错误: X（第 N 格）        → compile error: X (in this cell)
#   运行错误: X（第 N 格第 M 行） → runtime error: X (line M)
#   其余（含 `!` 命令 message / 提示行）原样保留（提示能省回合，别砍）。
our sub mcp-error-text(Str $text --> Str) is export {
    my Str $t = $text;
    $t = $t.subst(/^ '编译错误: ' /, 'compile error: ');
    $t = $t.subst(/^ '运行错误: ' /, 'runtime error: ');
    $t = $t.subst(:g, / '（第' \s* (\d+) \s* '格第' \s* (\d+) \s* '行）' /,
        -> $/ { " (line {$1})" });
    $t = $t.subst(:g, / '（第' \s* (\d+) \s* '格）' /,
        -> $/ { ' (in this cell)' });
    $t;
}
