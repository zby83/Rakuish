use Test;
use JSON::Fast;
use lib 'lib';
use Rakuish::MCP;

# ════════════════════════════════════════════════════════════════════
# t/120 — MCP stdio 服务器（1.30.2）
#
# 钉住四件事：
#   ① 工具清单形状：name / description / inputSchema 齐全，eval 必在
#   ② JSON-RPC 协议帧：initialize → capabilities；响应帧 = {jsonrpc,id,result|error}
#      三键（官方 pydantic 校验拒绝顶层混入 protocolVersion —— 实测）
#   ③ 求值走 Kernel、会话跨调用持久、die → isError
#   ④ 错误路径：未知 method → -32601；坏 JSON → -32700；未 initialize → -32002
#
# 全部走真进程（bin/rakuish mcp），不 mock。tmp 文件用 3 位序号隔离。
# ════════════════════════════════════════════════════════════════════

sub repo-root(--> IO::Path) {
    my IO::Path $d = $*CWD.IO.absolute.IO;
    loop {
        return $d if $d.add('META6.json').e;
        my IO::Path $up = $d.parent;
        return $d if $up.absolute.Str eq $d.absolute.Str;
        $d = $up;
    }
}
my $root = repo-root();

my Int $seq = 0;
sub run-server(@lines, :@args = () --> Hash) {
    my Int $n = ++$seq;
    my $tmp-in  = $*TMPDIR.IO.add("mcp-t120-in-$n.jsonl");
    my $tmp-out = $*TMPDIR.IO.add("mcp-t120-out-$n.jsonl");
    my $tmp-err = $*TMPDIR.IO.add("mcp-t120-err-$n.txt");
    $tmp-in.spurt(@lines.map(* ~ "\n").join);
    # 句柄**先开再传**：Windows 上把 .open 的结果内联进 run() 会让句柄
    # 被 Proc 接管，函数尾 unlink 时仍在占用（实测 resource busy）。
    my $fh-in  = $tmp-in.open;
    my $fh-out = $tmp-out.open(:w);
    my $fh-err = $tmp-err.open(:w);
    my %env = %*ENV;
    %env<RAKUISH_AUDIT> = $tmp-err.Str;   # 审计写 tmp，不碰用户目录
    # 注意：MCP 会话**从不加载** .rakuishrc（与 -e 一致，审查确认有意行为），
    # 这里不需要 RAKUISH_NO_RC（它是装饰性的，会误导读者）。
    my $p = run($*EXECUTABLE, '-I', $root.add('lib').Str,
                $root.add('bin/rakuish').Str, 'mcp', |@args,
                :in($fh-in), :out($fh-out), :err($fh-err), :env(%env));
    my $rc = $p.exitcode;
    $fh-in.close;  $fh-out.close;  $fh-err.close;
    my @frames = $tmp-out.e ?? $tmp-out.slurp.lines.map({ from-json($_) }) !! ();
    try { $tmp-in.unlink };
    try { $tmp-out.unlink };
    try { $tmp-err.unlink };
    %( frames => @frames, rc => $rc )
}

# ── ① 工具清单形状（1.49.0 / ADR-0104：7 → 2）───────────────────────
my @tools = Rakuish::MCP::tools();
# 工具面收敛为 eval + session：schema 每轮都进客户端上下文，2 工具把
# 每轮 token 从 ~1.6–2.4k 压到 ~320–350（docs/DESIGN-MCP-AI-TOKEN.md §3）。
ok @tools.elems == 2, '工具清单恰 2 个（eval + session）';
my %names = @tools.map({ $_<name> => True }).Hash;
ok %names<eval>, '工具清单有 eval';
ok %names<session>, '工具清单有 session';
ok !%names<repl>, 'repl 已删除（回的是终端渲染副本，eval 已回过内容）';
ok !%names<snapshot>, 'snapshot 已删除（写盘副作用）';
ok !%names<capabilities>, 'capabilities 并入 session(what=capabilities)';
my $eval = @tools.first({ $_<name> eq 'eval' });
isa-ok $eval<description>, Str, 'eval 有 description';
isa-ok $eval<inputSchema>, Hash, 'eval 有 inputSchema';
is $eval<inputSchema><required>.List.List[0], 'code', 'eval 要求 code 参数';
my $sess = @tools.first({ $_<name> eq 'session' });
is-deeply $sess<inputSchema><properties><what><enum>.List,
    <info history inspect capabilities>, 'session what 枚举恰四值';
my $tools-json = to-json(@tools, :!pretty);
ok $tools-json.chars <= 1300,
    "tools/list JSON <= 1300 字符（实测 {$tools-json.chars}）";

# ── ② 协议帧形状（真进程）───────────────────────────────────────────
my %r1 = run-server([
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
]);
ok %r1<frames>.elems == 1, 'initialize 恰好一帧响应';
my %init = %r1<frames>[0];
is %init<jsonrpc>, '2.0', '响应帧带 jsonrpc';
is %init<id>, 1, '响应帧带原 id';
isa-ok %init<result>, Hash, '响应帧的 result 是对象';
is %init<result><protocolVersion>, '2025-06-18', 'protocolVersion = 2025-06-18';
is %init<result><serverInfo><name>, 'rakuish', 'serverInfo.name = rakuish';
# 官方 pydantic 的硬约束：帧顶层只有 jsonrpc/id/result|error 三键。
my @top = %init.keys.sort;
is @top.List, <id jsonrpc result>, '帧顶层恰为 jsonrpc/id/result（官方校验实测约束）';

my %r2 = run-server([
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}',
]);
my %list = %r2<frames>[1];
isa-ok %list<result><tools>, List, 'tools/list 返回数组';
ok %list<result><tools>[0]<name>:exists, 'tools 元素有 name';

my %r3 = run-server([
    '{"jsonrpc":"2.0","id":9,"method":"nope"}',
]);
is %r3<frames>[0]<error><code>, -32601, '未知 method → -32601';

my %r4 = run-server([
    'not-json-at-all',
    '{"jsonrpc":"2.0","id":3,"method":"ping"}',
]);
is %r4<frames>[0]<error><code>, -32700, '坏 JSON → -32700';
# 坏行后服务器**不死**：下一帧仍被正常处理。
# （审查 2026-12-12 🟡-7：原断言只看 id —— 错误帧同样带 id，区分不出
# 「正常 result」还是「错误 error」。改成双重断言钉死是 result 帧。）
ok %r4<frames>[1]<result>:exists, '坏 JSON 之后服务器继续服务（result 帧）';
ok !(%r4<frames>[1]<error>:exists), '…且不是错误帧混充';

# 未 initialize 直接 tools/list：MCP 语义错误（-32002）。
my %r5 = run-server([
    '{"jsonrpc":"2.0","id":4,"method":"tools/list"}',
]);
is %r5<frames>[0]<error><code>, -32002, '未 initialize 的 tools/list → -32002';

# ── ③ 求值与持久（真进程，一次会话多行）─────────────────────────────
my %r6 = run-server([
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"eval","arguments":{"code":"my $v = 6 * 7"}}}',
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"eval","arguments":{"code":"$v + 1"}}}',
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"eval","arguments":{"code":"die \'boom\'"}}}',
]);
# 多帧会话第 2 行起是 eval：确认帧数够了再下标，缺帧时给明确诊断而不是 Any。
ok %r6<frames>.elems == 4, "求值会话 4 帧（实际 {%r6<frames>.elems}）";
# tools/call 的 result 就是 CallToolResult 本体（content / isError 两键），
# 不再嵌一层 "result" —— ②段那个嵌套只在 initialize / tools-list 的 Call 包装。
is %r6<frames>[1]<result><content>[0]<text>, '42', 'eval 得 42';
ok !(%r6<frames>[1]<result><isError>:exists), '成功格无 isError 键（§4.4：规范默认 false 不发）';
is %r6<frames>[2]<result><content>[0]<text>, '43', '跨调用持久：$v+1 = 43';
ok ?%r6<frames>[3]<result><isError>, 'die → isError=True';
ok %r6<frames>[3]<result><content>[0]<text> ~~ /'boom'/, '错误文本带异常信息';
is %r6<rc>, 0, 'EOF 正常退出 rc=0';

# ── ④ 审查回归（REVIEW-MCP-2026-12-12：🔴-1/2/3 + 🟡-4/5 + 💭）─────────
# 请求行用 to-json 生成：code 里的引号 / 反斜杠交给 JSON::Fast，不手拼嵌套。

my Int $call-seq = 0;
sub req(Str $method, *%params) {
    to-json(%( jsonrpc => '2.0', id => ++$call-seq, method => $method,
               params => %params ), :!pretty)
}
sub tool-req(
    Str $name,
    %args,
) { req('tools/call', name => $name, arguments => %args) }

# 🔴-3：say 的输出必须回到客户端，不许渲染 value(True)。
my %r7 = run-server([
    req('initialize'),
    tool-req('eval', %(code => 'say 1')),
]);
my $t7 = %r7<frames>[1]<result><content>[0]<text>;
ok $t7 ~~ /'1'/, 'say 1 带回打印输出';
ok $t7 !~~ /'True'/, 'say 1 不渲染 value（🔴-3）';

# 🔴-1：write 副作用只落一次盘（repl 工具已删，改由 history 验证记账）。
my Int $nw = ++$seq;
my $tmp-w = $*TMPDIR.IO.add("mcp-t120-write-$nw.txt").absolute.subst(:g, '\\', '/');
my %r8 = run-server([
    req('initialize'),
    tool-req('eval', %(code => 'write(\'' ~ $tmp-w ~ '\',\'probe\n\',:line(1))')),
    tool-req('eval', %(code => 'read(\'' ~ $tmp-w ~ '\')')),
    tool-req('session', %(what => 'history')),
]);
ok %r8<frames>[1]<result><content>[0]<text> ~~ /^'wrote '/, 'write 给 wrote 摘要（🔴-3）';
is %r8<frames>[2]<result><content>[0]<text>, 'probe\n',
    'write 后文件单行（无二次副作用，🔴-1）';
ok %r8<frames>[3]<result><content>[0]<text> ~~ /'1: write'/,
    'history 记账 write（🟡-4）';
ok %r8<frames>[3]<result><content>[0]<text> ~~ /'2: read'/,
    'history 记账 read（🟡-4）';
ok %r8<frames>[3]<result><content>[0]<text> !~~ /'3:'/,
    'history 只有两条（🔴-1）';
try { $tmp-w.IO.unlink };

# 🔴-2：prompt 明确报错（不读协议流），下一条请求仍正常响应。
my %r9 = run-server([
    req('initialize'),
    tool-req('eval', %(code => 'prompt("q?")')),
    tool-req('eval', %(code => '7*7')),
]);
ok %r9<frames>[1]<result><isError>, 'prompt 失败（MCP 无 stdin，🔴-2）';
ok %r9<frames>[1]<result><content>[0]<text> ~~ /'没有 stdin'/,
    'prompt 错误说明无 stdin';
is %r9<frames>[2]<result><content>[0]<text>, '49',
    'prompt 后下一条请求仍响应（🔴-2）';

# 🔴-3（exec 硬规则）：!cmd 的 stderr-only 输出是 stderr 文本，不是审计 Hash。
# 平台分派：Windows 用 cmd、POSIX 用 sh —— 命令只是载体，断言的是
# 「stderr 文本被带回客户端、不泄漏审计 Hash」这条行为本身。
my $exec-stderr-only = $*DISTRO.is-win
    ?? '!cmd /c "echo ONLY-STDERR 1>&2 & exit 0"'
    !! '!sh -c "echo ONLY-STDERR 1>&2"';
my %r10 = run-server([
    req('initialize'),
    tool-req('eval', %(code => $exec-stderr-only)),
]);
my $t10 = %r10<frames>[1]<result><content>[0]<text>;
ok $t10 ~~ /'ONLY-STDERR'/, '!cmd stderr 带回客户端（🔴-3）';
ok $t10 !~~ /'argv='/, '!cmd 不泄漏审计 Hash（🔴-3）';

# 🟡-5：id:null 的请求必须回帧（id 键存在、值为 null）。
my %r11 = run-server([
    req('initialize'),
    '{"jsonrpc":"2.0","id":null,"method":"ping"}',
]);
ok %r11<frames>.elems == 2, 'id:null ping 有响应帧（🟡-5）';
ok %r11<frames>[1]<id>:exists, 'id:null 响应帧带 id 键';
ok !(%r11<frames>[1]<id>.defined), 'id 值为 null（JSON null → 未定义值）';
ok %r11<frames>[1]<result>:exists, 'id:null 响应是 result 不是 error';

# 🟡-5：批量数组帧 / 缺 method → -32600；logging/setLevel 回成功。
my %r12 = run-server([
    req('initialize'),
    '[{"jsonrpc":"2.0","id":2,"method":"ping"}]',
    '{"jsonrpc":"2.0","id":9,"params":{}}',
    '{"jsonrpc":"2.0","id":10,"method":"logging/setLevel","params":{"level":"error"}}',
]);
is %r12<frames>[1]<error><code>, -32600, '批量数组帧 → -32600（🟡-5）';
is %r12<frames>[2]<error><code>, -32600, '缺 method → -32600（🟡-5）';
ok %r12<frames>[3]<result>:exists, 'logging/setLevel 回成功（🟡-5）';

# 💭：SERVER-VERSION 与 META6 双写，这里钉住一致性（审查 💭 表）。
my %meta = from-json($root.add('META6.json').slurp);
is Rakuish::MCP::SERVER-VERSION, %meta<version>, 'MCP SERVER-VERSION 与 META6 一致';

# ── ⑤ 1.49.0 / ADR-0104：-32602 校验 + 错误文本 + instructions + 看门狗 ──
# §8.2-4：未知工具 → JSON-RPC -32602（不是 isError 工具错误）。
my %r13 = run-server([
    req('initialize'),
    tool-req('bogus', %()),
]);
is %r13<frames>[1]<error><code>, -32602, '未知工具 → -32602（不是 isError）';
ok %r13<frames>[1]<error><message> ~~ /'unknown tool'/, '未知工具错误文案';

# §8.2-5/6：缺参 / 空 code / 非字符串 code / 枚举外 what / inspect 缺 name → -32602。
my %r14 = run-server([
    req('initialize'),
    tool-req('eval', %()),
    tool-req('eval', %(code => '')),
    tool-req('eval', %(code => 123)),
    tool-req('session', %(what => 'bogus')),
    tool-req('session', %(what => 'inspect')),
]);
is %r14<frames>[1]<error><code>, -32602, 'eval 缺 code → -32602';
is %r14<frames>[2]<error><code>, -32602, 'eval 空 code → -32602';
is %r14<frames>[3]<error><code>, -32602, 'eval code 非字符串 → -32602';
is %r14<frames>[4]<error><code>, -32602, 'session 枚举外 what → -32602';
is %r14<frames>[5]<error><code>, -32602, 'session what=inspect 缺 name → -32602';

# §8.2-7/8：info 单行无 mcp-protocol；capabilities 紧凑 JSON。
my %r15 = run-server([
    req('initialize'),
    tool-req('session', %(what => 'info')),
    tool-req('session', %(what => 'capabilities')),
]);
my $info-text = %r15<frames>[1]<result><content>[0]<text>;
ok $info-text !~~ /'\n'/, 'session info 单行';
ok $info-text !~~ /'mcp-protocol'/, 'session info 无 mcp-protocol';
ok ($info-text ~~ /'cells='/ && $info-text ~~ /'history='/ && $info-text ~~ /'plugins='/),
    'session info 字段齐全（cwd/cells/history/plugins）';
ok !(%r15<frames>[1]<result><isError>:exists), 'session info 成功帧无 isError 键';
my $cap-text = %r15<frames>[2]<result><content>[0]<text>;
ok $cap-text !~~ /'\n  '/, 'capabilities 紧凑 JSON（无 pretty 缩进）';
ok (try { from-json($cap-text) }).defined, 'capabilities 文本可被 from-json 解析';

# §8.2-10：错误文本规范化（行号是提交代码内的行）。
my %r16 = run-server([
    req('initialize'),
    tool-req('eval', %(code => 'my $x = ;')),
    tool-req('eval', %(code => "my \$a = 1;\ndie \"boom\"")),
    tool-req('eval', %(code => '!')),
]);
my $t16a = %r16<frames>[1]<result><content>[0]<text>;
ok $t16a ~~ /^'compile error: '/, '编译错误 → compile error: 前缀';
ok $t16a ~~ /'in this cell'/, '编译错误 → (in this cell)（无行号不编）';
ok $t16a !~~ /'格'/, '编译错误不带服务端格号';
my $t16b = %r16<frames>[2]<result><content>[0]<text>;
ok $t16b ~~ /^'runtime error: boom'/, '运行错误 → runtime error: boom';
ok $t16b ~~ /'(line 2)'/, '多行代码错误行号 = 提交内第 2 行';
ok $t16b !~~ /'第 .* 格'/, '运行错误不带服务端格号';
is %r16<frames>[3]<result><content>[0]<text>, '! 后面没有命令',
    '! 命令错误文案原样保留';

# §8.2-3：initialize 带 instructions，顶层仍只有 3 键（pydantic 坑）。
my %r17 = run-server([
    req('initialize'),
]);
my %init17 = %r17<frames>[0];
my $instr = %init17<result><instructions>;
ok $instr.defined && $instr.chars > 200,
    "initialize 带 instructions（{$instr.chars} 字符）";
my @top17 = %init17.keys.sort;
is @top17.List, <id jsonrpc result>, 'instructions 后顶层仍只 3 键';

# §8.2-11：看门狗 --timeout=2 —— sleep 60 在 ~2s 内收到 isError 帧，进程退出。
my $wd-t0 = now;
my %r18 = run-server([
    req('initialize'),
    tool-req('eval', %(code => 'sleep 60')),
], :args(['--timeout=2']));
my Duration $wd-elapsed = now - $wd-t0;
ok %r18<frames>.elems == 2, '看门狗：恰 2 帧（initialize + 超时帧）';
my %wd-result = %r18<frames>[1]<result>;
ok ?%wd-result<isError>, '看门狗帧 isError=true';
ok %wd-result<content>[0]<text> ~~ /'fresh session'/,
    '看门狗错误文本含 fresh session';
ok %wd-result<content>[0]<text> ~~ /'--timeout'/,
    '看门狗错误文本提 --timeout 调整';
ok $wd-elapsed < 8, "看门狗 8s 内回帧（实际 {$wd-elapsed}）";
is %r18<rc>, 0, '看门狗退出码 0（客户端按正常断开重启）';

done-testing;
