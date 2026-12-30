# 1.34.0 / Phase 3 角色优化：12 个 Session role 中 10 个改为**运行期按需组合**
# （不再编译期 use / does）。
#   · 保留静态 does 的 2 个：Commands / Config —— 它们把属性并进 Session 布局
#     （$.error-mode / $!last-error-kind / $!last-error-loc / %.features），
#     Rakudo 不支持在实例创建后再补属性槽（实测 P6opaque no such attribute）。
#   · 其余 10 个（Cells / Completion / Debug / Diagnostics / Exec / GrammarDebug /
#     Persistence / Replay / Search / Sync）无属性，首次调用其方法时由 FALLBACK
#     触发 require + ^add_role + ^compose；非 minimal 会话在 TWEAK 里一次性组合
#     全部 10 个（语义与旧 does 等价），-e 的 :minimal(True) 只按实际用到的方法加载。
use MONKEY-SEE-NO-EVAL;  # EVAL 是核心能力（!eval-in-session / error-marks），
                         # 部分发行版 Rakudo（Fedora 实测）默认禁 EVAL，冷编译必加
use Rakuish::REPL::Session::Commands;  # 0.146.0：会话命令层（ADR-0060 / V-350）— 静态组合（带属性）
use Rakuish::REPL::Session::Config;    # 0.146.0：配置 / 别名 / 选项 / hook 层 — 静态组合（带属性）

use Rakuish::REPL::Parse;
use Rakuish::REPL::Render;
unit class Rakuish::REPL::Session does Rakuish::REPL::Session::Commands
                                  does Rakuish::REPL::Session::Config;

# Rakuish::REPL::Session —— API v3 的会话与求值器（ADR-0001 §2.3 / 设计 §5）。
#
# 输入只有两类，没有第三套语言：
#   · `!` 开头（第二个字符不是 = / ~）→ argv 便利入口，等价于 sys.exec(...)
#   · 其余全部（含 `%` 开头）        → Raku 表达式，直接 EVAL
#
# 明确**不做**的事（这是 Phase 3 的产品决策，别再加回来）：
#   · 没有 %magic 分流：`%STATE{...}` 就是 Raku 哈希访问（v2 的 %STORE / %RC 已删）；
#   · 没有 auto-shell：Raku 求值失败就是失败，不偷偷转交外部程序；
#   · 没有反引号 shellq / 重定向 / 变量展开 / glob 展开；
#   · 管道只有 `!` 行的顶层 `|`（0.143 / V-347，串联外部进程），Raku 表达式侧没有；
#   · 求值器自带，不复用 v2 的 eval-cell（它内置 expand-backticks）。
#
# 原 %magic 的 REPL 状态由本对象承载，用户写 `repl.history` / `repl.config`
# / `repl.trace = True`；纯交互动作（历史回调、外部编辑、中断）走快捷键，
# 见 key-bindings() / handle-key()。本对象**不提供文件 / 进程的旁路**。

use Rakuish::Sys;
use Rakuish::Sys::Term;   # 0.98.2：stdout-is-console（Windows NUL 误判修正）
use Rakuish::Result;
use Rakuish::Command;
# 1.33.3 / Phase 3：Display 不在编译期 use —— 只在 !remember 里判 Shown 类型，
# 改 `$r.value.^name eq 'Rakuish::Display::Shown'`（零加载）。
use Rakuish::DSL;
# 1.33.2 / Phase 2 Batch 2：Data::Table 必须留在 Session 词法域里 —— EVAL 语境下
# 用户/测试会写 `Rakuish::Data::Table.from-rows(...)`；没有这条 use，类名会被解析成
# Rakuish::REPL::Session::Rakuish::Data::Table 空壳（t/107 实测）。Data::Table 本身
# 只 use JSON::Fast（轻）；其它 Data::*（Data / Data::Duck / Engine …）与 Search /
# Chart 仍全部懒加载。
use Rakuish::Data::Table;
# Rakuish::Data 不导入（它导出 open-data/save-data 会覆盖 DSL 的同名导出）；
# 需要时在方法内 require。
use Rakuish::REPL::Shell;
# 1.33.1 / Phase 2：交互前端模块不再在 Session 编译期 use ——
#   · 删除（role 拆分后 Session 已不引它们的符号，各自 role 自带 use）：
#     Chrome / Hints / SqlComplete / Complete / Methods / Data::Pager / Data::Stream；
#   · 懒化（Session 只在个别命令方法里用）：Keymap（vi / vi-keys）——
#     方法内 require + 全限定调用。
# Highlight 不再 top-level use：set-continuation 在求值核心 !eval-line-body
# 里调用（C5 不改该方法体）—— 1.33.4 起它只依赖极小的 Rakuish::REPL::Continuation
# （存上次提交源码），Highlight 在真正要着色时才加载（error-marks 方法内 require /
# REPL 前端）。`-e` 不再为 32KB 高亮器买单。
use Rakuish::REPL::Continuation;  # 续行状态存储（原 Highlight.set-continuation 剥出）
# 1.56.0 / ADR-0110：Rakuish::Audit 只在 `audit` 命令 / 快照指纹里用到，
# 属性默认值 `Rakuish::Audit.new` 是构造期求值 → 顶层 use 等价强制加载。
# 改为懒：$.audit 默认 `Any`，`!audit` 方法按需 require 并 new。
# 1.33.3 / Phase 3：Incomplete 不在编译期 use —— eval-script / !eval-line-body
# 里 require + Rakuish::Incomplete::is-incomplete（其余调用点同理）。
use Rakuish::Startup;       # 启动阶段计时（RAKUISH_STARTUP_PROFILE=1）
use Rakuish::REPL::Output;  # 1.12.0：单格输出捕获上限（T5）
use JSON::Fast;

# 1.34.0 / Phase 3 角色优化 —— 懒组合表（10 个无属性 role）。
# 方法名 → role 短名（FALLBACK 靠它决定该 require 哪个 role）。
# 1.41.0 / ADR-0096：进补全池与符号快照的 CORE sub 白名单（101 个，已在 Rakudo
# 2026.11 逐一核验存在且为 Callable）。刻意不直接铺 `CORE::.keys` 全量 419 个：
# 1–2 字母前缀下噪音过大（沿用 Completion 名单「top 常用、别全列」的取舍）。
my constant CORE-SUB-NAMES = <
    say print note warn put dd die exit prompt run slurp spurt open close chdir
    mkdir rmdir unlink rename copy move chmod map grep sort join split sprintf
    printf chomp chop words lines comb substr index rindex lc uc tc trim
    trim-leading trim-trailing abs min max sum log log10 exp sqrt floor ceiling
    round keys values kv pairs elems end head tail first last pick roll rotate
    reverse unique squish flat list hash push pop shift unshift append prepend
    splice zip reduce cross deepmap duckmap classify categorize nodemap produce
    await sleep samemark unimatch samecase shell dir unival uniprop uniprops
    uniname minmax
>;

# EVAL 内自省签名的小助手（外层词法声明，内层 do 块收集时 MY:: 不会把它列进来）。
# 签名优先取具体 candidate 的 gist，过滤 proto 的 `($, |)` / `(\x)` 空壳；
# 1.44.0 / ADR-0099：__rakuish-sig-list 返回全部有效候选签名（折叠空白、截断 120、去重），
# __rakuish-sig 取首元素，保证单签名 sig 与 1.43.0 逐字节一致；全程 CATCH 兜底。
my constant SYM-SIG-HELPER = q:to/SIG/;
sub __rakuish-sig-list($o --> List) {
    my @s;
    { CATCH { default { @s = () } }; @s = $o.candidates.map({ .signature.gist.Str }) }
    @s = @s.grep({ $_.chars && $_ ne '($, |)' && $_ ne '(\x)' && $_ ne '(|)' });
    if !@s.elems {
        { CATCH { default { @s = () } }; my $g = $o.signature.gist.Str; if $g.defined { @s = ($g) } }
    }
    @s.map({
        my $t = $_.subst(/\s+/, ' ', :g);
        $t.chars > 120 ?? $t.substr(0, 120) !! $t
    }).grep(*.chars).unique.List
}
sub __rakuish-sig($o --> Str) {
    my @l = __rakuish-sig-list($o);
    @l.elems ?? @l[0].Str !! ''
}
SIG

my constant METHOD-ROLE = %(
    'cmd-cells'            => 'Cells',
    'completions'          => 'Completion',
    'resolve-type'         => 'Completion',
    'cmd-debug'            => 'Debug',
    'flush'                => 'Debug',
    'print'                => 'Debug',
    'say'                  => 'Debug',
    'cmd-audit'            => 'Diagnostics',
    'cmd-explore'          => 'Diagnostics',
    'cmd-forget'           => 'Diagnostics',
    'cmd-hint'             => 'Diagnostics',
    'cmd-log'              => 'Diagnostics',
    'cmd-perf'             => 'Diagnostics',
    'cmd-tb'               => 'Diagnostics',
    'cmd-who'              => 'Diagnostics',
    'collect-traceback'    => 'Diagnostics',
    'hint-text'            => 'Diagnostics',
    'log-line'             => 'Diagnostics',
    'next-hint'            => 'Diagnostics',
    'perf-report'          => 'Diagnostics',
    'render-trace'         => 'Diagnostics',
    'value-size'           => 'Diagnostics',
    'value-type'           => 'Diagnostics',
    'dispatch-bang'        => 'Exec',
    'cmd-gdebug'           => 'GrammarDebug',
    'cmd-gprof'            => 'GrammarDebug',
    'cmd-rxdebug'          => 'GrammarDebug',
    'cmd-snapshot'         => 'Persistence',
    'cmd-store'            => 'Persistence',
    'init-snapshot'        => 'Persistence',
    'restore-snapshot'     => 'Persistence',
    'restored'             => 'Persistence',
    'save-snapshot'        => 'Persistence',
    'thaw-pending'         => 'Persistence',
    'cmd-paste'            => 'Replay',
    'cmd-recall'           => 'Replay',
    'cmd-source'           => 'Replay',
    'cmd-seek'             => 'Search',
    'cmd-sync'             => 'Sync',
);

my constant LAZY-ROLE-ORDER = <
    Cells Completion Debug Diagnostics Exec GrammarDebug Persistence Replay Search Sync
>;

my %LAZY-ROLE-COMPOSED;

# 把一个懒 role 组合进 Session 类（幂等：调用方先查 %LAZY-ROLE-COMPOSED）。
# 每个 require 都是静态字面量（Reku 静态分析可解析），retrieve 的 ::() 与
# require 同块（Raku 运行期解析要求同词法作用域）。
method !compose-lazy-role(Str $role --> Nil) {
    given $role {
        when 'Cells' {
            require Rakuish::REPL::Session::Cells;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Cells"));
        }
        when 'Completion' {
            require Rakuish::REPL::Session::Completion;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Completion"));
        }
        when 'Debug' {
            require Rakuish::REPL::Session::Debug;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Debug"));
        }
        when 'Diagnostics' {
            require Rakuish::REPL::Session::Diagnostics;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Diagnostics"));
        }
        when 'Exec' {
            require Rakuish::REPL::Session::Exec;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Exec"));
        }
        when 'GrammarDebug' {
            require Rakuish::REPL::Session::GrammarDebug;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::GrammarDebug"));
        }
        when 'Persistence' {
            require Rakuish::REPL::Session::Persistence;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Persistence"));
        }
        when 'Replay' {
            require Rakuish::REPL::Session::Replay;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Replay"));
        }
        when 'Search' {
            require Rakuish::REPL::Session::Search;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Search"));
        }
        when 'Sync' {
            require Rakuish::REPL::Session::Sync;
            Rakuish::REPL::Session.^add_role(::("Rakuish::REPL::Session::Sync"));
        }
        default { return Nil; }
    }
    Rakuish::REPL::Session.^compose;
    Nil
}

# 未知方法：若属于某个懒 role，先组合它再重派发（只发生一次，之后类方法表）；
# 否则保持 Raku 原生 "No such method" 语义。
method FALLBACK(Str $name, |c) {
    my Str $role = (METHOD-ROLE{$name} // '').Str;
    if $role.chars {
        if !%LAZY-ROLE-COMPOSED{$role} {
            %LAZY-ROLE-COMPOSED{$role} = True;
            self!compose-lazy-role($role);
        }
        return self."$name"(|c) if self.^can($name);
    }
    die "No such method '{$name}' for invocant of type '{self.^name}'";
}

# 1.31.2：Py / Script / Plugins / Snapshot / Store 延迟加载（方法内 require + 全限定调用）。
has Rakuish::REPL::Render $.render = Rakuish::REPL::Render.new(:session(self));
has Rakuish::REPL::Parse $.parse = Rakuish::REPL::Parse.new;
has Rakuish::Sys $.sys;
has CommandRegistry $.commands;
has Rakuish::REPL::Shell $.shell;
has $!plugins;       # 懒加载：plugin 命令 / ready 帧才 require（1.31.6）
has $.engine is rw;  # 当前会话数据引擎（open-db 注册，SQL 补全用）

# 0.83.0 / ADR-0021：引擎子进程模式下，`! --tty` 必须由**持有终端的父进程**
# 执行 —— worker 的 stdin/stdout 是管道，`Sys.tty-exec` 在里面只会报「无 TTY」。
# 注入这个 hook 后，`! --tty` 改走它；hook 负责一次完整往返并返回与
# `Sys.tty-exec` 同形状的 Result。未注入（默认）时行为与 0.82 完全一致。
has &.tty-handler is rw;

# 0.144.0 / V-348 / ADR-0057：引擎子进程模式下，`! --tty a | b` 整条管道
# 必须由**持有终端的父进程**执行 —— 只有父进程的 stdin 是真终端，第 0 段
# 才能边读键盘边往管道里写。hook 收到 @stages = ((exe, @argv), …)，负责
# 一次完整往返并返回 Result；未注入时是 127（**绝不**回退引擎内：第 0 段
# 会把协议 stdin 吃掉）。
has &.pipe-handler is rw;

# 0.90.0 / ADR-0024：`!` 的流式输出。
#   · stream-out    = 本次会话要不要边跑边给用户看（由入口按 stdout 是否终端决定）
#   · chunk-handler = 引擎子进程用：把块写成协议帧（父进程负责真正打印）
# 两者都不在时完全退回 0.89 的「收完再显示」。
has Bool $.stream-out is rw = False;
has &.chunk-handler is rw;

# 0.132.0 / §4.9j：stdin 钩子。引擎子进程的 stdin 是协议管道，
# 读不到用户键盘 —— 这里注入一个 hook，prompt() / $*IN.get 会经它向父进程
# 发 input_request，等 input_reply 再返回。未注入（TTY 模式）时退回原生
# prompt，终端直接可读。
has &.input-handler is rw;

# 0.138.0 / V-342：`paste` 的读行源。默认进程 stdin（TTY 与管道同语义；
# 行编辑器在这一格已经把输入权交还，读 $*IN 不会和它抢），测试/前端可以
# 注入一个返回行的闭包（EOF 返回 Nil）。**不**复用 input-handler：那个是
# 协议通道（引擎向父进程发 input_request），语义与「读下一行源码」不同。
has &.read-line is rw;

# 供 eval 里 temp $*IN 用的极简 handle —— 只需要 .get（prompt 内部调用）
# 和 .lines（迭代器场景）。不继承 IO::Handle：它的 BUILD 会强制校验一套
# 句柄状态，我们根本没有真 fd，硬继承反而让 .new 崩。Raku 的 temp 动态变量
# 鸭子类型，$*IN 只被 prompt / .lines 读、不碰其他方法，足够。
class _RakuishIn {
    has Callable $.h is required;
    # 0.136.1 / V-340：正在等待的提问文案。内建的 `prompt` 只做 `print $msg;
    # $*IN.get`，handler 因此拿不到文案（实测收到永远是空串），文案被 print 进
    # 本格的捕获缓冲。格内那句 `my sub prompt` 会把文案交给下面的 `.prompt`，
    # 由这里记在实例上，`.get` 再把它带给 handler。
    has Str $!msg = '';
    method get(--> Str) { $!h.($!msg) // '' }
    method prompt(Str $m --> Str) {
        $!msg = $m;
        my $v = $!h.($m) // '';
        $!msg = '';
        $v
    }
    method lines(--> Seq) { Seq.from-loop({ $!h.() // '' }) }
}

# 0.90.0 / ADR-0025：`set -o` 的选项。每一个都必须有执行点，否则就是
# 一个「被存起来的布尔值」（V-211 同一条尺子）。
#   errexit     → 失败格请求退出（复用 strict）
#   xtrace      → 求值前把源码打到 stderr
#   noglob      → Shell 薄层不展开 * ?
#   noexpand    → Shell 薄层不展开 $NAME / ~
#   histexpand  → 是否认整行 !-1 / !$ / !n
# 0.146.0 / ADR-0060：声明留在这里，由 Rakuish::REPL::Session::Config 的
# 方法经**公开访问器**（`$.xtrace` 等）读写 —— role 读不到类声明的私有
# 属性，但读得到公开访问器，而且 `is rw` 的写回经实测会真正落到本对象。
has Bool $.xtrace     is rw = False;
has Bool $.noglob     is rw = False;
has Bool $.noexpand   is rw = False;
has Bool $.histexpand is rw = True;

# 0.90.0 / ADR-0025：可编程 prompt。rc 里写
#   repl.prompt = -> { "..." }
# 后每次取 prompt 都会调用它；返回空串 / Nil 则退回默认样式。
has &.prompt is rw;

method set-engine($e --> Nil) { $!engine = $e; Nil }

# 插件名单：前端只需要数量与名字，不必拿到 PluginManager 本身。
# Proxy（引擎子进程）也实现同名方法，两者形状一致。
method plugin-names(--> List) { self.plugins.names.List }

# 1.31.6：插件管理器懒加载 —— TWEAK 不再 require Rakuish::REPL::Plugins
#（-e / 纯求值启动每次白付 ~370ms）。只在 plugin 命令、Eval::Server ready
# 帧、MCP 查询点名时加载并缓存。
method plugins {
    $!plugins //= do {
        require Rakuish::REPL::Plugins;
        ::('Rakuish::REPL::Plugins::PluginManager').new;
    }
}

# ── 原 %magic 的 REPL 运行时状态（会话级，可读写）────────────────────
has @.history is rw;
has %.config  is rw;
has Bool $.trace is rw = False;
has Bool $.watch is rw = False;
has Bool $.perf  is rw = True;
# 0.74.0 / ADR-0011：结果渲染层的颜色开关，由入口按 Chrome::color-mode 传入。
# 默认 False 是刻意的 —— 忘记传参的调用点（测试、库内构造）一律退回纯文本，
# 绝不因为「代码路径没覆盖到」就给数据管道塞 ANSI。
has Bool $.color is rw = False;
# 0.87.0：**真实终端**是不是 TTY。0.83 起 REPL 跑在引擎子进程里，那里的
# `$*OUT` 是协议管道 —— `$*OUT.t` 恒为 False，于是 `clear` 静默、shell 彩色
# 全灭。探测权收归入口，引擎只接受结论。
has Bool $.tty   is rw = False;
# 0.88.0 / V-227：终端尺寸同样是「终端事实」，由入口查好再下发。
# 0 表示未知（管道 / 无控制台），排版时回落到 80 列。
has Int  $.width  is rw = 0;
# 0.89.0 / V-228：**本进程的 stdout 是不是那个终端**。
# 与 `tty` 是两件事：`tty` 说「用户面前有终端」（排版用），
# `live-out` 说「我写 stdout 就能写到它」（分页、逐行流式用）。
# 引擎子进程里恒 False（stdout 是协议管道）—— 用 `tty` 代替它会让
# 分页器把表格文本写进 JSON 流、并去读 stdin 当按键（0.87 引入的回归，
# 实测 `explore` 之后 REPL 直接卡死）。
has Bool $.live-out = False;
has Int  $.height is rw = 0;
# 0.132.0 / §4.9i：post-mortem lite。`bt` 控制是否记录失败格的异常对象
# （`tb` / `debug` 靠它回放）；`trace` 控制是否在报错后立刻打印回放。
# 两者都在 `repl` 上，仍然是运行时状态，不是 %magic。
has Bool $.bt    is rw = True;
has $!last-error;
has Str $!last-error-text = '';
# 0.132.0 / P2.5：Engine Server 要读这俩值来组装结构化错误帧。
method last-error(--> Any) is export { $!last-error }
method last-error-text(--> Str) is export { $!last-error-text }

# ── 0.140.0 / P2.2 / V-344：错误显示分级（IPython 的 %xmode 等价物）─────
# `short`（默认）= 一行「类型: 消息（第 N 格第 M 行）」；`full` = 再加上回放帧。
# 三种类型各有各的错：编译错误（fix 语法）、运行错误（fix 数据/逻辑）、
# 被拒绝（Rakuish 自己判定的失败，改代码没用，要换做法）—— 头一行就分清楚，
# 用户不必先读一屏 backtrace 才知道自己错在哪一层。
# 三个属性随 `!cmd-errors` 一起搬进 Rakuish::REPL::Session::Commands（0.146.0）：
# `!eval-raku` 的 CATCH 写它们，而「类方法读 role 声明的私有属性」是允许的。
method last-error-kind(--> Str) is export { $!last-error-kind }
method last-error-loc(--> Str)  is export { $!last-error-loc }



has @.perf-hist is rw;
has Int  $.index is rw = 0;
has Bool $.exit-requested is rw = False;
has Int  $.exit-code      is rw = 0;
has Bool $.interrupt-requested is rw = False;
has Bool $.strict is rw = False;   # set -e 等价：失败格请求退出
# 0.118.0 / V-311：脚本模式不捕获 `$*OUT`。脚本里 `exit 3` 会当场结束进程，
# 捕获模式下已经 say 的内容会**随缓冲区一起丢**（实测：MAIN 里先打印再
# exit，用户什么都看不到）。REPL 仍捕获（Out[n] / `_` 靠它）。
has Bool $!code-stream = False;
has Bool $.expanding is rw = False;      # 防历史替换递归
# 0.77.0 / ADR-0015 §3：输入序与格号分离。
#   · $!index  = 格号（成功求值/执行的格），`Out[n]` 与 perf 用它；
#   · @!history = 输入序，`history` 显示与 `!n` / `!!` 的编号用它。
# 以前两者绑在同一句 `$!index++; @!history.push(...)` 里，于是会话级命令
# （config / alias / log …）两个都不进 —— 用户敲过的那行凭空消失，
# `!!` 重放的是上一格。
has Str  $!cell-source = '';       # 本格的完整源码（多行拼接后），供 !finish 记账
# 0.161.3：render 需要知道「这一格是什么」才能决定要不要打印 Out[n]
# （声明格不打印、Nil/类型对象要打印）。`!finish` 会把 cell-source 清空，
# 而 render 在那之后才被调用 —— 以前 2047 行那个分支因此永远进不去，
# 于是 `Int` / `Int.WHAT` 静默。这里留一份渲染期的副本。
has Str  $!render-source = '';
has Bool $!skip-record = False;    # `!!` 的外层不重复记（内层已记展开结果）

# 0.75.0 / ADR-0012 §5：会话日志。状态只在内存，落盘一律经 Sys（V-125），
# 不能照抄 !save-config 的裸 .spurt —— 那是配置文件的既有例外。
has Bool $.log-on is rw = False;
has Str  $.log-path is rw = '';
has Int  $.log-seq is rw = 0;
has @.log-lines is rw;

# 0.124.0 / ADR-0048 P1：`display()` 的两条路。
#   · want-display 为真（notebook）：把展示收集进 @!displays，随结果帧交给前端；
#   · 为假（TTY / 管道 / 脚本）：直接写 stdout，立即可见。
# 收集后必须由 result-frame 取走（take-displays），否则会跨格泄漏。
has Bool $.want-display is rw = False;


# ── 求值器内部状态 ───────────────────────────────────────────────────
has Str $.accum is rw = '';  # 兼容旧字段；不再用于整份重 EVAL
has Int $.shown is rw = 0;   # 已展示过的 stdout 长度（当前格）
has %.state;                 # 跨格持久化的顶层 my/our/state 变量
has @.decls is rw;           # 跨格持久化的纯 sub/class/use 声明
has %!type-cache;            # 0.107.0：补全时按名字解析出的类型对象
# 1.41.0 / ADR-0096：函数/类型符号快照缓存。属性挂在 Session 类（role 不可加槽），
# 只在引擎主线程安全点（预热、use 成功收尾、symbols 请求）重建/补齐；补全与
# error-marks 按键路径只读哈希，不做 EVAL。
has %!sym-core-sig;
has %!sym-core-sigs;         # 1.44.0：CORE sub 裸名 → 全部候选签名列表（仅内存参数补全用）
has Bool $!sym-core-tried = False;
has %!use-sym-sig;           # `use` 导出 sub 裸名 → 签名摘要
has %!use-sym-sigs;          # 1.44.0：`use` 导出 sub 裸名 → 全部候选签名列表（仅内存参数补全用）
has %!use-sym-done;          # use 源码串 → True（成败均记账，避免每次重试 EVAL）
has Int $!sym-gen = 0;
has Str $!sym-fp = '';
# 1.52.0 / ADR-0106：符号快照缓存。声明 / use 变化时置脏，否则 symbol-snapshot
# 直接返回上次结果（引擎每格附带符号增量时不再重复构建 100+ 条目）。
has Bool $!sym-dirty = True;
has $!sym-cache = Nil;
has %!path-exist-cache;      # error-marks 的 path-exists 短 TTL 缓存
# 0.131.0 / §4.9l：上一格实际生成了多少条 `my $x := %STATE<...>` 别名。
# 只为「本格真的可能用到」的会话变量生成（见 !eval-raku）——长会话里
# 每格重放全部别名曾是大头：40 个变量后每格多 ~50 ms（实测）。
# 暴露成只读统计是为了让 t/05 能断言裁剪确实生效，不靠计时。
has Int $.prelude-aliases is rw = 0;
# 同上：上一格实际重放了几个声明（含 use / enum 这类总是重放的）。
has Int $.prelude-decls is rw = 0;

# ── 会话快照（0.84.0 / ADR-0022）──────────────────────────────────────
# 每格成功后把 `%!state` + `@.decls` 写到磁盘，崩溃重启时可以重放。
# 快照只存**声明 + 纯值**：语句格不重放（`write` / `! rm` 幂等性不成立）。
has Str  $.snapshot-path is rw = '';
has Bool $.snapshot-on   is rw = True;
# 启动时是否允许扫目录做清理（1.31.1）。目录里可能堆上千份快照，
# 在 Windows 上逐个 open/stat 要 1.5s+；`-e` 这种一次性求值直接关掉。
has Bool $.snapshot-prune is rw = True;
# 自上次折叠以来追加了多少行增量（写盘策略的内部记账，公开只为
# 让持久化层能经访问器读写 —— role 不碰类私有属性，ADR-0060 §3.2）。
has Int  $.snapshot-delta-count is rw = 0;
# T3：同一会话里，同一个变量「未持久化」只提示一次，避免每格刷屏。
has      %.snapshot-warned;

# ── 最小模式（1.33.0 / Phase 1：`-e` 轻量构造）────────────────────────
# `-e` 一次性求值不需要：用户 config（可重复性要求，ADR-0025）、功能包
# 开关、会话快照。设了它 TWEAK 跳过 load-config / apply-features /
# init-snapshot，且快照关闭（save-snapshot 首道守卫直接返回，连
# Rakuish::Snapshot 都不加载）。求值核心（C1）与命令分流不动。
has Bool $.minimal is rw = False;
has Str  $.store-path is rw = '';  # 空串 = 走 Rakuish::Store::store-path
has      %.restored-info;          # 最近一次恢复的摘要（对外方法 restored 读它）
has      @.restore-failed;         # 恢复失败的变量名
# 恢复了「有数据但当前还没注册 thaw」的变量（ADR-0022 §11）：等 rc / `use`
# 把 thaw 注册进来之后由 thaw-pending 重试，成功就从失败列表里摘掉。
has      %.pending-thaw;
has @!pending;    # 多行续行缓冲
has @.out is rw;  # 成功结果历史；Out[1] 是第一个成功格
# 0.115.0 / V-307：格记录（cell record）。与 @.out / @!history 的区别是
# **一格一条**，带输入、渲染文本、成败与耗时 —— 导出时才有东西可写。
has @.cells is rw;
has Int $!cell-seq = 0;
# `export` 自己不进格记录：否则每导出一次就多一格，继续导出时把上一次的
# `export ...` 也写进文件（自指），而且 count 与用户看到的格数永远差 1。
has Bool $.skip-cell is rw = False;
has %.hinted;                   # hints 去重：同一首词只提示一次
# 0.112.0：审计账本由 Kernel 注入（同一实例）。独立 Session（测试 / 工具）
# 默认有一本纯内存账，命令可用但查不到别的进程的记录。
# 1.56.0 / ADR-0110：审计账本改懒构造（`has $.audit is rw = Rakuish::Audit.new`
# 是构造期求值，顶层 `use Rakuish::Audit` 的加载成本白付）。显式写一个
# `method audit is rw`：首次读时 require + new，写入（`$sess.audit = $obj`，
# Kernel 注入共享实例）由 `is rw` 返回的左值落回 `$!audit`。
has $!audit;
method audit is rw {
    unless $!audit.defined {
        $!audit = Any;
        try {
            require Rakuish::Audit;
            $!audit = ::('Rakuish::Audit').new;
        }
    }
    $!audit;
}

submethod TWEAK() {
    # 进程内构造（管道 / -e / 测试）就按自己的 stdout 判定；引擎里由
    # `set-tty` 覆盖成父进程的结论（见 Server 的 eval 分支）。
    # 0.98.2：不用 `$*OUT.t` —— Windows 上它对 NUL 误报 True（见 Term）。
    $!tty = Rakuish::Sys::Term::stdout-is-console();
    $!live-out = Rakuish::Sys::Term::stdout-is-console();
    startup-mark('session.flags');
    unless $!sys.defined {
        # REPL/脚本是可信的本地环境：默认 root 是文件系统根，而不是启动 cwd。
        # 否则用户连 `cd ..` / 读绝对路径都做不到；Agent 入口仍要求显式 root。
        my IO::Path $root = $*DISTRO.is-win
            ?? IO::Path.new($*CWD.volume ~ '\\')
            !! IO::Path.new('/');
        # Windows 的 C:\ 只是当前盘根，不是“文件系统根”；REPL 应像 POSIX
        # root=/ 一样允许用户访问 D:/F: 等其他盘。Agent 走自己的 root，不受影响。
        $!sys = Rakuish::Sys.new(
            :root($root), :cwd($*CWD.IO),
            :all-drives($*DISTRO.is-win),
        );
    }
    startup-mark('session.sys');
    $!commands = default-registry()  unless $!commands.defined;
    startup-mark('session.commands');
    # Shell 构造**不**在 minimal 里跳过：`!eval-line-body` 的分流（1117 / 1219）
    # 与 Render 的 shell-command-names（162）都直接访问 `$!shell` 且无守卫，
    # 而 C5（RakuAST 2026.11 resolver bug）禁止在该方法体里加守卫。构造本身
    # 仅 ~2ms（模块是 Session 编译期 `use`，无论构造与否都已加载）。
    $!shell = Rakuish::REPL::Shell.new(:sys($!sys), :color($!color), :tty($!tty))
        unless $!shell.defined;
    # 0.132.0 / §4.6：`help` 列表要能列出插件 / 用户注册的命令。
    $!shell.commands = $!commands;
    startup-mark('session.shell');
    startup-mark('session.plugins');
    # 1.33.0 / Phase 1：minimal 跳过用户 config（-e 要保持可重复，不读
    # ~/.rakuish-config.json）、功能包开关与会话快照。
    if $!minimal {
        $!snapshot-on = False;
        startup-mark('session.minimal');
    }
    else {
        # 1.36.x：懒 role 真正按需组合——公开方法首次调用经 FALLBACK 组合对应
        # role；不在 TWEAK 里一次性 require 全部 10 个 role。init-snapshot 等
        # 初始化期方法仍会自然触发所需 role（例如 Persistence）。
        self!load-config;
        startup-mark('session.config');
        self!apply-features;
        startup-mark('session.features');
        self.init-snapshot;
        startup-mark('session.snapshot');
    }
    bind-session($!sys);
    startup-mark('session.bind');
}

# 1.36.x：常驻后端池租约交接时把已预热 Session 的 cwd 切到客户端目录。
# 引擎池进程启动在 broker 的 cwd，客户端可能从任意目录连入；这里同步
# 进程 cwd、会话 Sys.cwd 与默认快照路径（不改配置/历史/变量）。
method rebase-cwd(Str $cwd --> Nil) {
    my Str $abs = $cwd.IO.absolute.Str;
    my $d = IO::Path.new($abs);
    return unless $d.d;
    try { chdir($abs) };
    if $!sys.defined {
        try { $!sys.cd($d) };
    }
    if $.snapshot-on && !(%*ENV<RAKUISH_SNAPSHOT> // '').Str.chars {
        my $home = try { $*HOME };
        if $home.defined {
            # 1.56.0 / ADR-0110：Audit 懒加载；1.57.1：::('...::fingerprint')
            # 查不到子例程（::() 只解析类型/包），改为 require 后用静态全名。
            my $key = try {
                require Rakuish::Audit;
                Rakuish::Audit::fingerprint($.sys.cwd.Str).substr(0, 12);
            };
            if $key.defined && $key.chars {
                $.snapshot-path = $home.add('.rakuish').add("session-{$key}.json").Str;
            }
        }
    }
    Nil;
}

# ── 配置 / alias / 选项 / hook 见
#    lib/Rakuish/REPL/Session/Config.rakumod（0.146.0 / ADR-0060）────────
# 那一组方法的 `!` 私有方法在这里照样可调用（role 已组合进本类），
# 差别只是实现搬到了另一个文件。
#
# ── 诊断 / 渲染（explore / perf / tb / audit / log / hint / who）见
#    lib/Rakuish/REPL/Session/Diagnostics.rakumod（0.147.0 / ADR-0061）──
# 同上：role 里的方法调本类的 `!` 私有辅助也是按名查的，不需要再搬。




# 0.162.0：`>` / `>>` / `<` / `2>` / `2>>` / `2>&1` 的切分是 `!` 分发层的
# 私事（不进 Raku 表达式、也不服务补全），实现放在
# Rakuish::REPL::Session::Exec 的 `!split-redirect`。

# ── 顶层声明状态化（替代整份历史重 EVAL）────────────────────────────
# Raku 的 EVAL 不能跨调用保留词法 my；为了同时做到「my 跨格」和
# 「副作用只执行一次」，这里只把**顶层声明**转成状态 Hash 的别名：
#
#   my $x = 41;      →  $x = 41;        （$x 已别名到 %STATE<$x>）
#   my @a = (1,2);   →  @a = (1,2);
#   my %h = a=>1;    →  %h = a=>1;
#
# 当前格里的普通语句只执行一次；不再把上一格的 sys.write / append / exec
# 重新跑一遍。已知边界：嵌套块里的 my 保持局部（正确）；复杂类型约束/
# 自定义 trait 会被简化掉；sub/class 的跨格持久仍不在本状态层内。



# ── 会话快照：实现在 lib/Rakuish/REPL/Session/Persistence.rakumod ───────
# 0.148.0 / ADR-0062 / V-352：init-snapshot / save-snapshot /
# restore-snapshot / restored 都搬进 Persistence role；这里只留 !state-alias
# （求值状态别名，不属于快照）。
#
# 恢复要 EVAL 用户声明 —— EVAL 的词法包决定 `my class Foo` 落在哪个
# 命名空间，而快照 `.raku` 的前缀剥离认的是本类名。role 里 EVAL 会得到
# `…::Persistence::Foo`（实测），所以 EVAL 留在本类，由 Persistence 调用。
method !eval-in-session(Str $code) { EVAL $code }

# 1.36.x：预热第一次 EVAL 的编译开销（EVAL 编译器/prelude/Incomplete/Hints）。
# 不触碰会话计数/历史/Out/审计/快照。说明：实测在 Server ready 前调用总成本
# 约 0.136s、首格只省约 0.057s（总延迟净增），因此不在运行时强制预热；保留给
# 安装期 warmup-code（把懒 role/Hints 等预编译进 site/precomp）或按需调用。
method warm-eval(--> Nil) {
    # 首次 eval-line 会 require Rakuish::Incomplete（未闭合结构判断）；
    # 不预热的话这笔加载会落在用户第一格。先加载并做一次轻量调用。
    require Rakuish::Incomplete;
    try { Rakuish::Incomplete::is-incomplete('1') };
    my %STATE := %!state;
    my @in-history = (Any, |@!history);
    my \In       = @in-history;
    my \sys      = $!sys;
    my \repl     = self;
    my \registry = $!commands;
    my \_        = Any;
    my @out = (Any, |@.out);
    my \Out = @out;
    my $*RAKUISH-SESSION = self;
    my $*RAKUISH-SYS = $!sys;
    my $*RAKUISH-COMMANDS = $!commands;
    # 预热首格路径里的解析/分流辅助（首次正则/方法调用常占几十毫秒）。
    try {
        $!parse.prelude-tokens('1');
        $!parse.terminate-decl-stmt('1');
        $!parse.pure-decl('1');
        $!shell.handle('1');
    };
    # Server 的每格 result-frame 会调 next-hint（首次才 require Hints）。
    try {
        require Rakuish::REPL::Hints;
        Rakuish::REPL::Hints::hint-for('1', :shell($!shell), :registry($!commands));
        Rakuish::REPL::Hints::result-hint(Result.new(:ok), '1');
    };
    # 与 !eval-raku 同形的 EVAL prelude（含 stdin/run 包装与词法绑定）：
    # 只编译一次、代码体是常量 1，不写会话状态/历史/Out/审计/快照。
    my Str $stdin-pre = do {
        my Str $pre = '';
        if self.input-handler.defined {
            $pre ~= q:to/EIN/;
            temp $*IN = _RakuishIn.new(
                :h(-> Str $p = '' { repl.input-handler.($p) // '' })
            );
            my sub prompt(Str $msg = '') { $*IN.prompt($msg) };
            EIN
        }
        $pre ~ q:to/EIN/;
        my sub run(*@args, *%opts) {
            my Bool $script = !%opts && @args.elems > 0
                && @args[0] ~~ Str
                && @args[0].IO.e
                && so @args[0] ~~ /:i \.(raku|p6|pl|pm6|rakumod|t)$/;
            $script ?? repl.run-script(@args[0].Str, |@args.skip(1))
                    !! CORE::<&run>(|@args, |%opts);
        };
        EIN
    }.trim;
    my Str $ev = "no worries; do \{";
    $ev ~= "\n" ~ $stdin-pre if $stdin-pre.chars;
    $ev ~= "\n1\n}";
    my $warm = EVAL $ev;
    Nil;
}

# ── Completion role 的类型缓存入口（0.151.0 / ADR-0065 / V-355）──────────
# 缓存仍归 Session：!eval-raku 出现新 use 时要整块作废（见 %!type-cache 的
# 重置点）。role 拿活容器读写，不另开公开属性。
method !type-cache(--> Hash) { %!type-cache }

# Completion role 的名字池入口（只读内存，零 EVAL / 零 IO）。
method !core-sub-names(--> List) { CORE-SUB-NAMES.List }
method !use-sub-names(--> List)  { %!use-sym-sig.keys.List }

# 1.43.0 / ADR-0098（V-446）：普通函数参数补全的签名查找。只读内存，零 EVAL / 零内省 /
# 零 IO，也不触发预热收集（`!collect-core-syms` / `!collect-use-syms` 只留在安全点跑）。
# 遮蔽优先级与 Raku 词法一致：后声明的会话 sub > use 导入导出 > CORE 预热缓存。
method !sub-sig-for(Str $name --> Str) {
    return '' unless $name.chars;
    for @.decls.reverse -> $d {
        my Str $k = ($d<key> // '').Str;
        next unless $k.starts-with('sub:');
        my Int $ci = $k.index(':');
        next if $ci < 0;
        if $k.substr($ci + 1) eq $name {
            return self!decl-sub-sig(($d<src> // '').Str);
        }
    }
    if %!use-sym-sig{$name}:exists {
        my Str $us = (%!use-sym-sig{$name} // '').Str;
        return $us if $us.chars;
    }
    return (%!sym-core-sig{$name} // '').Str if %!sym-core-sig{$name}:exists;
    ''
}

# 1.44.0 / ADR-0099（V-450）：多重载参数补全的候选签名列表查找。只读内存，零 EVAL / 零内省 /
# 零 IO，也不触发预热收集。遮蔽与穿透顺序与 !sub-sig-for 完全一致（会话 sub > use > CORE）：
# 会话 sub 在 @.decls 里按 `sub:<name>` 键覆盖（跨格 multi sub 只重放最后一条），故只给单签名列表，
# 不伪造 overload；CORE / use 表有候选列表则给全量列表，否则回退单签名或空表。
method !sub-sigs-for(Str $name --> List) {
    return ().List unless $name.chars;
    for @.decls.reverse -> $d {
        my Str $k = ($d<key> // '').Str;
        next unless $k.starts-with('sub:');
        my Int $ci = $k.index(':');
        next if $ci < 0;
        if $k.substr($ci + 1) eq $name {
            my Str $sg = self!decl-sub-sig(($d<src> // '').Str);
            return $sg.chars ?? ($sg,).List !! ().List;
        }
    }
    if %!use-sym-sig{$name}:exists {
        my Str $us = (%!use-sym-sig{$name} // '').Str;
        if $us.chars {
            my @ls = (%!use-sym-sigs{$name} // []).List.grep({ $_.defined && $_.Str.chars }).map(*.Str).List;
            return @ls.elems ?? @ls.List !! ($us,).List;
        }
    }
    if %!sym-core-sig{$name}:exists {
        my Str $cs = (%!sym-core-sig{$name} // '').Str;
        return ().List unless $cs.chars;
        my @ls = (%!sym-core-sigs{$name} // []).List.grep({ $_.defined && $_.Str.chars }).map(*.Str).List;
        return @ls.elems ?? @ls.List !! ($cs,).List;
    }
    ().List
}

method !state-alias(Str $name --> Str) {
    given $name.substr(0, 1) {
        when '$' { 'my ' ~ $name ~ ' := %STATE<' ~ $name ~ '>;' }
        when '@' {
            '%STATE<' ~ $name ~ '> //= []; my ' ~ $name ~ ' := %STATE<' ~ $name ~ '>;'
        }
        when '%' {
            '%STATE<' ~ $name ~ '> //= {}; my ' ~ $name ~ ' := %STATE<' ~ $name ~ '>;'
        }
        default { '' }
    }
}










# 同名列的原位替换（与 !eval-raku 里纯声明格的处理保持一致：先删后插等价于
# 原位覆盖，只是这里不需保留顺序敏感性 —— 混合格里各声明彼此独立）。
method !put-decl(%decl --> Nil) {
    my Int $slot = @.decls.first({ .<key> eq %decl<key> }, :k) // -1;
    if $slot >= 0 { @.decls[$slot] = %decl }
    else          { @.decls.push(%decl) }
    $!sym-dirty = True;
    Nil;
}

# 1.52.0 / ADR-0106：供 role / 外部在改动声明状态后主动置脏。
method mark-symbols-dirty(--> Nil) { $!sym-dirty = True; Nil }


# ── Raku 求值：只执行当前格；顶层声明用 %STATE / @decls 持久化 ──────
method !remember(Result $r --> Nil) {
    return unless $r.ok;
    return if $r.op eq 'more' || $r.op eq 'exit' || $r.op eq 'skip';
    # 0.124.0 / ADR-0048：`display($v)` 返回哨兵 —— 它已经自己输出过内容，
    # 不能顶掉 `_`（与 V-321 内省同一条原则）。
    return if $r.value.^name eq 'Rakuish::Display::Shown';
    @.out.push($r.value);
    @.out.shift while @.out.elems > 1000;
    Nil
}

# T3：把「未持久化」回执折成一行 note，同一变量名只提示一次。
# 只处理体积 / 深度 / 条数 / 总量四类原因（closure / resource 属类型边界，
# V-218 已写明，逐格提示只会刷屏）。
method !snapshot-skip-note(@skips --> Str) {
    my @new;
    for @skips -> %s {
        my Str $k = (%s<name> // '').Str;
        next unless $k.chars;
        next if %.snapshot-warned{$k};
        %.snapshot-warned{$k} = True;
        @new.push("{$k} {(%s<reason> // '').Str}");
    }
    return '' unless @new.elems;
    '! 快照：' ~ @new.elems ~ " 个变量未持久化（{@new.join('；')}）";
}

method !eval-raku(Str $src --> Result) {
    my %scanned = $!parse.scan-cell($src);
    my @new-names = %scanned<names>.List;
    my Str $cell-code = %scanned<code>;
    my %decl = $!parse.pure-decl($cell-code) // %();
    my Bool $is-type = so %decl<is-type>;
    # 0.156.0 / ADR-0070：声明不在格首时（`my $a = 1; sub f { 42 }`）整格不是纯
    # 声明格，%decl 为空 —— 但这些顶层声明同样必须进 @.decls，否则下一格就
    # Undeclared routine。只在没有 %decl 时扫，纯声明格的结果一动不动。
    my @mixed-decls = %decl<key> ?? () !! $!parse.decls-in-cell($cell-code);

    # 声明进入 prelude 的方式：
    #   · sub / use：当前 cell 自己声明，成功后按原位插回缓存；
    #   · class / role / grammar：直接原位替换缓存，当前 cell 只引用类型名。
    #     否则重定义被继承的类型时，依赖它的声明会排在它前面（编译失败）。
    my Int $slot = -1;
    my @saved-decls = @.decls.List;
    # 0.106.2：混着其它语句的 cell（`use X; say 1`）不算纯声明格，
    # 但里面的顶层 `use` 必须留下 —— 它只是加载 + 导入，重放无副作用。
    # 1.42.0 / ADR-0097（V-443）：不在 EVAL 前写进 @.decls，等成功格收尾再写；
    # 否则 `use No::Such; say 1` 失败时残留的 `use` 会让后续每一格 prelude 都编译失败。
    # 当前格的执行不依赖 prelude 里这份 `use`（本格源码里已带完整 `use ...;`）。
    my @uses = $!parse.collect-uses($cell-code);
    if %decl<key> {
        $slot = @.decls.first({ .<key> eq %decl<key> }, :k) // -1;
        if $is-type {
            if $slot >= 0 { @.decls[$slot] = %decl }
            else          { @.decls.push(%decl) }
            $cell-code = %decl<name>;
        }
        elsif $slot >= 0 {
            @.decls = @.decls.grep({ .<key> ne %decl<key> }).List;
        }
    }

    for @new-names -> $name {
        next if %!state{$name}:exists;
        given $name.substr(0, 1) {
            when '$' { %!state{$name} = Any }
            when '@' { %!state{$name} = [] }
            when '%' { %!state{$name} = {} }
        }
    }

    my @prelude;
    # 0.123.0 / V-319：**别名必须先于声明**。
    # 声明体里可以引用会话变量（`my $n = 10` 之后 `sub f { $n }`），而前奏是
    # 每格重放的；把别名放在声明之后，第二格起 sub 就先于 `$n` 编译，直接
    # 「Variable '$n' is not declared」，而且此后**每一格**都在同一处失败
    # （会话被锁死）。别名不引用任何声明，所以整体前置是安全的。
    #
    # 0.131.0 / §4.9l：前奏**按需裁剪**（别名 + 声明都裁）。
    # 评审实测 40 个 sub 后 ~109 ms/格：每格把所有声明和 `%STATE` 别名重新
    # 编译一遍。但一格只可能用到「它在源码里点名的东西」：
    #   · 变量：本格源码里出现过的名字（scan-cell 只剥 `my`，名字仍在）；
    #   · 声明：本格点名的 sub/class，加上它们源码里点名的（传递闭包）——
    #     f 调 g 就必须连 g 一起重放；反过来没被点名的 f 不需要在场；
    #   · `use` 与 `enum` 总是重放：前者是编译期导入，后者的成员名（Red）
    #     不会以类型名出现在源码里。注意 enum / subset 的跨格重放本身有既有
    #     缺陷（第二格起 Redeclaration，见 ADR-0050 §4）；这里只是**不裁**它，
    #     并没有修它。
    #   · 名字不是普通标识符的声明（`sub infix:<+>`）也总是重放，避免把
    #     运算符的定义裁掉。
    # 旧对象的方法跨 EVAL 仍可调用（方法在编译期已绑定，实测），所以值不需要
    # 靠「重放它的类」才能用；只有源码里点了类型名才需要重放。
    my constant ALWAYS-REPLAY = ('use', 'enum');
    my %name-idx;  # 声明名 => @.decls 序号
    my %keep;      # 序号 => 无条件重放
    for @.decls.kv -> $i, %d {
        my Str $key  = (%d<key> // '').Str;
        my Str $kind = $key.split(':')[0];
        my Str $name = (%d<name> // '').Str;
        my Bool $plain = so $name ~~ /^ <[A..Za..z_]> <[A..Za..z0..9_-]>* $/;
        if !$plain || $kind (elem) ALWAYS-REPLAY {
            %keep{$i} = True;
        }
        else {
            %name-idx{$name}.push($i);
        }
    }

    # 本格「点了哪些名」：带 sigil 的与不带 sigil 的都收（`&f` 也要算 f）。
    my Set $cell-tokens = $!parse.prelude-tokens($cell-code);
    my %wanted;
    for $cell-tokens.keys -> $t {
        %wanted{$t} = True;
        %wanted{$t.substr(1)} = True if $t ~~ /^ <[$@%&]> /;
    }
    my @queue;
    for %wanted.keys -> $t {
        @queue.append(|%name-idx{$t}) if %name-idx{$t}:exists;
    }

    # 传递闭包：被点名的声明源码里又点了谁。
    my %picked;                         # 序号 => True
    while @queue {
        my Int $i = @queue.shift;
        next if %picked{$i}:exists;
        next if %keep{$i}:exists;
        %picked{$i} = True;
        my Str $d-src = (@.decls[$i]<src> // '').Str;
        for $!parse.prelude-tokens($d-src).keys -> $t {
            my Str $bare = $t ~~ /^ <[$@%&]> / ?? $t.substr(1) !! $t;
            for $bare, $t -> $cand {
                @queue.append(|%name-idx{$cand}) if %name-idx{$cand}:exists;
            }
        }
    }

    my @kept-idx = @.decls.keys.grep({ %keep{$_} || %picked{$_} });
    my @kept-src = @kept-idx.map({ (@.decls[$_]<src> // '').Str });

    my Str $reach-src = $cell-code;
    $reach-src ~= "\n" ~ @kept-src.join("\n") if @kept-src.elems;
    my $reach = $!parse.prelude-tokens($reach-src);
    my Int $alias-count = 0;
    # ADR-0022 §10：本格**可能改动**的变量（能拿到别名的就是会被
    # 注入到格里的），增量快照只写这几个 key。间接改动（闭包里改 @a）不在
    # 这里 —— 见文档里写明的崩溃窗口。
    my @touched;
    for %!state.keys.sort -> $name {
        next unless $reach{$name};
        my Str $alias = self!state-alias($name);
        next unless $alias.chars;
        @prelude.push($alias);
        @touched.push($name);
        $alias-count++;
    }
    $!prelude-aliases = $alias-count;
    $!prelude-decls   = @kept-idx.elems;
    for @kept-idx -> $i {
        my Str $s = (@.decls[$i]<src> // '').Str;
        # 0.132.1 / V-334：旧快照里可能存着「裸声明」的 src（当时扫描器只把
        # class/role/grammar 改成 `my`，enum/subset 漏了）。重放前统一补 `my`：
        # 否则它会装进 GLOBAL，第二格起整场会话 Redeclaration。
        $s = 'my ' ~ $s if $s ~~ /^ (class|role|grammar|subset|enum|constant) \s /;
        # 旧快照里可能存着没分号的 `use Foo`，重放时同样补上（见 !scan-cell）。
        $s ~= ';' if $s ~~ /^ use \s / && !$s.trim-trailing.ends-with(';');
        @prelude.push($s);
    }
    # 0.114.0 / V-306：`our sub f {}` / `my sub f {}` 单独成格时，Raku 要求
    # 语句结束符 —— 否则报「Unexpected block in infix position」。裸 `sub f {}`
    # 是 statement 不需要分号，带上声明符就变成了 term。这里补一个 `;`；
    # 只补在**整格**末尾，所以多行声明（`our sub f {\n ... \n}`）同样适用。
    $cell-code = $!parse.terminate-decl-stmt($cell-code);

    # 1.48.0 / ADR-0103：feed 链末尾 `routine.say` 形态改写。Raku 的 `==>` 右端
    # 只允许例程调用或可 `.append` 的变量，`ls('.') ==> ... ==> sort.say` 会触发
    # 编译错误；这里把它改写为 `(ls('.') ==> ... ==> sort).say`，让「sort 后再对
    # 结果调 .say」按直觉工作。只改写顶层、无分号/赋值前缀的安全形态（见 Parse）。
    $cell-code = $!parse.rewrite-feed-method($cell-code);

    my Str $code = @prelude.join("\n")
        ~ (@prelude.elems ?? "\n" !! '')
        ~ $cell-code;

    # 0.136.1 / V-340 + 1.3.0：EVAL 前注入的「stdin / run」prelude。放在
    # CATCH 之前声明，错误位置换算才能把这几行一起减掉（否则报错行号会
    # 整体偏移 prelude 的行数）。
    my Str $stdin-pre = do {
        my Str $pre = '';
        if self.input-handler.defined {
            $pre ~= q:to/EIN/;
            temp $*IN = _RakuishIn.new(
                :h(-> Str $p = '' { repl.input-handler.($p) // '' })
            );
            my sub prompt(Str $msg = '') { $*IN.prompt($msg) };
            EIN
        }
        # 1.3.0：脚本模式的函数形态。`run('x.raku')` 与 REPL 的 `run x.raku`
        # 命令同义；其余调用（外部进程）原样交给内建 `run`，不抢语义。
        # 判定条件与内建 run 的「第一个参数是命令」保持一致：只有确实存在
        # 的 Raku 脚本文件才走脚本模式，且不允许带命名参数。
        $pre ~ q:to/EIN/;
        my sub run(*@args, *%opts) {
            my Bool $script = !%opts && @args.elems > 0
                && @args[0] ~~ Str
                && @args[0].IO.e
                && so @args[0] ~~ /:i \.(raku|p6|pl|pm6|rakumod|t)$/;
            $script ?? repl.run-script(@args[0].Str, |@args.skip(1))
                    !! CORE::<&run>(|@args, |%opts);
        };
        EIN
    }.trim;
    my Int $pre-extra = $stdin-pre.chars ?? $stdin-pre.lines.elems !! 0;

    my $cap  = CapturingOut.new(:max(cell-out-max()));
    my $t0   = now;
    my $value;
    my Str $err = '';
    my Bool $ok = True;
    my $last = @.out.elems ?? @.out[*-1] !! Any;
    my @out  = (Any, |@.out);

    {
        # 部分编译期异常（典型：跨格引用未声明类型）的 .message / .gist
        # 在**方法内部**字符串化未定义值并抛 CX::Warn，仅在外面判断
        # .defined 拦不住（0.69.1 实测：警告行号就落在取消息这一行）。
        # quietly 只包住「构造异常文本」这一小块，抑制驱动自身的警告；
        # 结果仍显式收敛成 Str，最后用异常类名兜底，$err 绝不接收 Any。
        CATCH { default {
                $ok = False;
                my $ex = $_;
                my Str $text = (quietly {
                        my $m = try { $ex.message };
                        my Str $s = $m.defined ?? (try { ~$m } // '') !! '';
                        $s.chars ?? $s !! (try { ~$ex.gist } // '')
                    }) // '';
                my Str $shown = $text.chars ?? $text !! $ex.^name;
                # 0.140.0 / V-344：先分类再拼头一行。`full` 也要记录异常 ——
                # 否则 bt=False 的会话里 full 只能打出「编译错误: xxx」而没有帧。
                my Str $kind = $!parse.error-kind($ex);
                my Str $loc  = $!parse.error-loc($ex,
                    :prelude-lines(@prelude.elems + $pre-extra),
                    :cell($!cell-seq + 1));
                $!last-error-kind = $kind;
                $!last-error-loc  = $loc;
                $err = "{$kind}: {$shown}";
                $err ~= "（{$loc}）" if $loc.chars;
                # 1.48.0 / ADR-0103：`==>` 右端必须是例程调用（sort()）或可 append
                # 的变量。改写没接住的形态（`==> .table` / 赋值前缀 / 变量方法）给
                # 一条可操作提示，别让用户对着英文编译错误猜。
                if $shown.contains('feed operators') {
                    $err ~= "\n  · 提示：`==>` 右端只能接例程调用（如 `sort()`）或可 append 的变量；"
                         ~ "要对结果调方法，请把整条链括起来：`(ls('.') ==> grep(...) ==> sort()).say`";
                }
                # 0.132.0 / §4.9i：记住失败格，供 tb / debug 回放；trace 打开
                # 时直接把 backtrace 追加到错误文本（IPython 的 %xmode verbose）。
                if $!bt || $!error-mode eq 'full' {
                    $!last-error = $ex;
                    $!last-error-text = $shown;
                }
                else {
                    $!last-error = Any;
                    $!last-error-text = '';
                }
                if $!trace || $!error-mode eq 'full' {
                    my Str $extra = (try { self.render-trace }) // '';
                    $err ~= "\n" ~ $extra if $extra.chars;
                }
            } }
        # 无 sigil 词法绑定：EVAL 里可直接写 sys.read(...) / repl.history /
        # registry.names（实测 MoarVM 上 EVAL 能看到调用处的词法绑定）。
        my \sys      = $!sys;
        my \repl     = self;
        my \registry = $!commands;
        my \_        = $last;
        # 0.123.0 / V-322：`In[n]` 是**输入历史**（与 `Out[n]` 对称：前面那个
        # Any 是让编号从 1 开始的占位）。只读、只在当前格可见；不 EVAL 历史、
        # 因此没有副作用。当前这一行要等 `!finish` 才进 history，所以 `In`
        # 永远指「这一格之前」的输入 —— 与 IPython 的 `In` 口径一致。
        my @in-history = (Any, |@!history);
        my \In       = @in-history;
        my \Out      = @out;
        my $*RAKUISH-SESSION = self;
        my $*RAKUISH-SYS = $!sys;
        # 0.132.0 / §4.6：help() 在会话里要看到同一个 registry（含插件命令）。
        my $*RAKUISH-COMMANDS = $!commands;
        my %STATE := %!state;
        # 脚本模式（V-311）直通：`exit` 不该把已经打印的内容留在捕获缓冲里。
        temp $*OUT = $cap unless $!code-stream;
        # 0.132.0 / §4.9j：stdin 钩子。引擎 / notebook 模式下 input-handler 已注入
        # （Server 设置），prompt() 经它向父进程要输入，不再从协议管道读 $*IN。
        # TTY 模式下 handler 未注入，回退到原生 prompt —— 零行为变。
        # 0.136.1 / V-340：$stdin-pre 会 shadow 内建 `prompt`（实测词法能盖住
        # 导入的 sub），让 `prompt "name? "` 的文案真的进入 input_request，
        # 而不是被内建的 `print` 写进本格捕获缓冲。1.3.0 起同一段 prelude
        # 还注入 `run`（脚本模式函数形态）。
        my Str $ev = "no worries; do \{";
        $ev ~= "\n" ~ $stdin-pre if $stdin-pre.chars;
        $ev ~= "\n" ~ $code ~ "\n}";
        $value = EVAL $ev;
    }

    my Str $all = $cap.text;
    # T5：截断只作用于 Result.out（打印文本），不动 Result.value / Out[n] 的值。
    # 尾注指向既有重定向能力（ADR-0078），避免用户以为「截断 = 拿不到全量」。
    if $cap.max > 0 && $cap.dropped > 0 {
        $all ~= "\n… 输出已截断（原 {fmt-chars($cap.total)}，上限 {fmt-chars($cap.max)}；"
              ~ "完整内容请用 `> 文件` 重定向）";
    }
    $!shown = $all.chars;

    if $ok {
        # 新的 use / 声明可能带来新类型或改变名字解析；类型补全缓存整块作废
        # （重建一次约 4ms）。1.3.1：此前只在有新 use 时清 —— 先 `Foo.` 失败
        # 会把 Any 缓存住，之后再 `class Foo {}` 仍永远补不出方法。
        %!type-cache = %() if @uses.elems || %decl<key> || @mixed-decls.elems;
        if %decl<key> && !$is-type {
            if $slot >= 0 && $slot <= @.decls.elems {
                @.decls.splice($slot, 0, %decl);
            }
            else {
                @.decls.push(%decl);
            }
        }
        # 混合格里的声明与 `use`：只在成功时记。失败格不回滚 —— 这些根本没进去过。
        for @mixed-decls -> %d { self!put-decl(%d) }
        for @uses -> $u { self!put-decl($u) }
        $!sym-dirty = True if @uses.elems || %decl<key> || @mixed-decls.elems;
        # 1.41.0 / ADR-0096：声明已全部插回 @.decls 后，趁成功格收尾在主线程
        # 把尚未收集的 `use` 导出 sub 收进内存表一次（纯 use 格经 %decl 进表）。
        # 内部按 %!use-sym-done 过滤，无新 use 时零 EVAL、微秒级返回。
        # 之后的补全 / 命令标红直接读表，不在按键上 EVAL。
        self!collect-use-syms();
        $!accum = $src;
        # 0.123.0 / V-320：纯声明格不是「一个结果」。
        # IPython 的 `def f(): ...` 只推进 `In[n]`，不产生 `Out[n]`；这里过去
        # 会显示 `Out[n] = sub f (...) {...}` 并吞掉一个编号。输入序由
        # `!finish` 的 @!history / $!cell-seq 单独记，跳过格号不会让历史断号。
        $!index = $!index + 1 unless %decl<key>;
        # 0.84.0 / ADR-0022：成功格之后落一次快照。只在**成功**时写 ——
        # 失败格没有改变可持久状态，写了反而会把上一份好快照冲掉。
        # 只写本格点名的变量与（若变了）声明；原子底稿由折叠负责。
        #
        # ADR-0022 §11：恢复时没注册 thaw 的变量先 pending。rc 不一定存在，
        # 注册也可能来自本格 `use` 的模块，所以每格收尾再补一次；但用户
        # 已经给它赋了新值（不再是 Any）就尊重用户、放弃解冻。
        if %.pending-thaw.elems {
            for %.pending-thaw.keys -> $k {
                %.pending-thaw{$k}:delete if %.state{$k}.defined;
            }
            self.thaw-pending;
        }
        # 1.34.0 / Phase 3：minimal（-e）在 TWEAK 已把 snapshot-on 关掉；
        # 这里先看 $.snapshot-on，避免为一次 no-op save-snapshot 懒加载
        # Persistence role（28KB）。非 minimal 或用户手动打开时行为不变。
        if $.snapshot-on {
            my @snapshot-skips = self.save-snapshot(
                :names(@touched),
                :decls-changed(?(@uses.elems || %decl<key> || @mixed-decls.elems)),
            );
            if @snapshot-skips.elems {
                my Str $skip-note = self!snapshot-skip-note(@snapshot-skips);
                if $skip-note.chars {
                    $all ~= ($all.chars && !$all.ends-with("\n") ?? "\n" !! '')
                          ~ $skip-note ~ "\n";
                    $!shown = $all.chars;
                }
            }
        }
        # 耗时由入口 note-timing() 统一记录（覆盖 shell / ! / Raku 三类格），
        # 这里不再重复推入，否则 perf 报表会出现双倍条目。
    }
    else {
        # 声明格求值失败时回滚，不能把上一格可用的旧声明弄丢。
        @.decls = @saved-decls.List if %decl<key>;
    }
    # 0.123.0 / V-320：声明格的值（`sub` 对象 / `use` 的返回值）不是结果，
    # 不进 `_` / `Out[n]`，也不渲染 —— 与 IPython 的 `def` 一致。
    my Mu $result-value = %decl<key> ?? Any !! $value;
    # 0.125.0 / §4.9f：timed / bench / perf 的 Result 自带 op + elapsed ——
    # 保留它们，外层 eval 只做壳。否则 timed 的内部耗时会被外层 eval 覆盖。
    my Str $op = 'eval';
    my Duration $inner-elapsed;
    if $value ~~ Rakuish::Result::Result && $value.op ~~ <timed bench perf> {
        $op = $value.op;
        $result-value = $value.value;
        $inner-elapsed = $value.elapsed;
    }
    my $res = Result.new(:ok($ok), :code($ok ?? 0 !! 1), :value($result-value),
                         :out($all), :err($err), :op($op),
                         :elapsed($inner-elapsed // (now - $t0)));
    self!remember($res) unless %decl<key>;
    $res;
}

# ── 主入口 ────────────────────────────────────────────────────────────
method !strict-result(Result $r --> Result) {
    if $!strict && !$r.ok {
        $!exit-requested = True;
        $!exit-code = $r.code || 1;
    }
    $r;
}

# 0.76.0 / ADR-0013：这是 `Kernel` 的 `source` 通道实现，**不是前端入口**。
# 前端（bin/rakuish、将来的 Agent/Notebook）必须调 `Kernel.execute(Request)`，
# 让 Policy 在进入这里之前就被执行；`t/35` 有静态断言守着这条。
# 保留 public 是因为：进程内的 `repl` 对象 API（DSL）已经处在 Kernel 的执行
# 上下文里，再套一层只会绕回来。
#
# 0.77.0：拆成「执行 + 记账」两段。记账必须每行都走到，可 `!eval-line-body`
# 里有十几处 return（会话命令、`!` 前缀、shell 薄层、Raku 求值…）；
# 逐个补 `@!history.push` 正是以前漏掉一半的原因。包一层，让记账只有一处。
method eval-line(Str $line --> Result) {
    # 0.90.0 / ADR-0025：`set -o xtrace` 的执行点。打在求值之前、走 stderr，
    # 不参与 Out/值 —— 与 shell 的 `+ cmd` 同义。
    if $!xtrace && $line.trim.chars {
        $*ERR.say('+ ' ~ $line);
        try { $*ERR.flush };
    }
    my Result $r = self!eval-line-body($line);
    self!finish($line, $r);
    $r;
}

# ── 脚本模式：整份源码 + MAIN 分派（0.118.0 / V-311）─────────────────
# `rakuish 文件 参数` 与 `raku 文件 参数` 的理想差别只剩「预加载了 DSL 与
# 会话 Sys」。Rakudo 的 MAIN 分派绑在 **mainline** 上：EVAL 里定义了 MAIN
# 也不会被调用。但 `RUN-MAIN` 本身只是个普通 sub —— 把 EVAL 里的 `&MAIN`
# 取出来显式交给它，参数解析 / 类型强转 / multi 分派 / USAGE / 退出码就都是
# Rakudo 自己那一套，不用抄第二份（抄出来迟早与真 mainline 走偏）。
#
# 尾巴放进 EVAL **内部**而不是调用方：这样 RUN-MAIN 的 `callframe(1).my`
# 正好是脚本的顶层词法域 —— 脚本自定义的 `sub USAGE` / `sub GENERATE-USAGE`
# / `&MAIN` 都在里面，与真 mainline 一致；顶层 `my %*SUB-MAIN-OPTS` 的动态
# 作用域也还在（0.118.0 实测：`%*SUB-MAIN-OPTS` 在 EVAL 里可直接读，但赋值
# 需 `my` 声明，与独立脚本一致）。
#
# 用 `::('&MAIN')` 做**软查找**：没有 MAIN 时它返回 `Failure`。不能绑到
# `my &m`（Type check failed: expected Callable），也不能让它闲置 sink
# （程序结束时会冒 "Earlier failure"）—— 所以先 `~~ Failure` 认领再判断。
my constant SCRIPT-MAIN-TRAILER = q<
; (::('&MAIN') !~~ Failure) && RUN-MAIN(::('&MAIN'), Nil);
>;

method eval-script(Str $src --> Result) {
    require Rakuish::Incomplete;
    # 未闭合结构用与 eval-line 相同的判据先拦：脚本模式宁可拒绝执行，
    # 也不能把「少了个 }」的源码当完整程序跑（更不能用尾巴把它凑完整）。
    if Rakuish::Incomplete::is-incomplete($src) {
        return Result.new(:ok, :op<more>, :value(1));
    }
    # 不经过 eval-line：脚本不是「一格」，不该进 history / perf，也不该被
    # `!` 分流或会话命令截胡 —— 它就是一段完整的 Raku 程序。
    #
    # 已知边界：`=finish` / `$=finish` 用不了。Raku 的 finish 数据段是
    # **编译单元**的属性，而这里把源码放进 `do { }` 里 EVAL（0.118.0 之前
    # 就是这样），`=finish` 在块里会报 "Missing block"。这不是 MAIN 引入的
    # 回归；需要数据段就写普通 Raku 脚本或用文件 IO。
    self!eval-raku($src ~ SCRIPT-MAIN-TRAILER);
}

# ── 脚本的 run 模式（1.3.0）──────────────────────────────────────────
# REPL 的 `run x.raku` 命令与 `run('x.raku')` 函数都落到这里：脚本作为
# 独立编译单元在子进程里跑（Rakuish::Script），输出收进 Result 显示在会话中，
# 而不是把源码 EVAL 进当前词法域 —— 那会丢掉 `use v6` / `=finish` / 真
# `$*PROGRAM`。与 `source` 的分工：source 在当前会话里执行、共享变量；
# run 是干净的独立进程，脚本内部状态不回灌会话。
method run-script(Str $file, *@args --> Result) {
    require Rakuish::Script;
    my ($ok, Str $msg) = Rakuish::Script::precheck($file);
    return Result.new(:!ok, :code(2), :op<run>, :err($msg)) unless $ok;
    Rakuish::Script::capture($file, |@args, :cwd($!sys.cwd.Str));
}

# ── 启动文件（0.90.0 / ADR-0025）────────────────────────────────────
# 逐**格**执行 rc：既能写 Raku（`my $x = 1` / `use Foo`），也能写薄层命令
# （`alias ll=ls -alh` / `set -o xtrace`）—— 后者只有 eval-line 认识。
# 空行与续行中间态不记账；整份跑完后把格号 / 历史 / perf 清零，让用户的
# 第一个格仍然是 Out[1]。
method run-rc(Str $src, Str :$label = 'rc' --> Hash) {
    my @out;
    my @err;
    my Int $failed = 0;
    my Int $n = 0;
    my Bool $pending = False;

    # 一行一行喂给 eval-line：续行缓冲由 Session 自己持有（@!pending），
    # 这里再拼一遍会把同一行喂两次 —— 0.90 开发中实测 class 因此永远不完整。
    for $src.lines -> $l {
        $n++;
        my $r = self.eval-line($l);
        if $r.op eq 'more' {
            $pending = True;
            next;
        }
        $pending = False;
        # 恢复早于 rc，而 rc 是注册 freeze/thaw 的地方：每完成一格就补一次
        # 解冻，让同一份 rc 里后面的行能用上刚救回来的变量（ADR-0022 §11）。
        self.thaw-pending;
        @out.push($r.out.chomp) if $r.out.chars;
        if !$r.ok && $r.op ne 'skip' && $r.err.chars {
            $failed++;
            @err.push("{$label}:{$n}: {$r.err.trim}");
        }
    }
    if $pending {
        $failed++;
        @err.push("{$label}:{$n}: 文件结束时仍有未闭合结构");
    }

    self!reset-counters;
    %(
        out    => @out.join("\n"),
        err    => @err.join("\n"),
        failed => $failed,
        lines  => $n,
    );
}

# rc 里的命令不该占用 Out[n] / history / perf：它们不是用户敲的格。
method !reset-counters(--> Nil) {
    $!index = 0;
    @.out = ();
    @!history = ();
    @!perf-hist = ();
    $!exit-requested = False;
    $!exit-code = 0;
    @!pending = ();
    set-continuation('');
    $!cell-source = '';
    $!render-source = '';
    Nil
}


# 唯一记账点：输入序（history）在这里增长，与格号（index）彻底解耦。
# 刻意**不**在这里碰 $!index —— 「失败的 Raku 格不占 Out 编号」是既定契约
# （t/07 有断言），shell 失败格占不占号是 0.77 之前的行为，不动它。
method !finish(Str $line, Result $r --> Nil) {
    if $!skip-record {          # `!!`：内层已经记过展开后的真实命令
        $!skip-record = False;
        return;
    }
    my Str $src = $!cell-source;
    $!render.render-source = $src;
    $!cell-source = '';
    # 空行、续行中间态（`for ... {` 只敲了一半）都不是「用户提交的一行」。
    return unless $line.trim.chars;
    return if $r.op eq 'more';
    # 多行格记完整源码，不记最后一行 —— 否则 history 里只剩半个 for。
    my Str $input = $r.op eq 'eval' && $src.chars ?? $src !! $line;
    @!history.push($input);
    # 0.115.0 / V-307：格记录在同一处落账。渲染文本要等前端算完才有，
    # 所以这里只记「引擎知道的部分」，`log-line` 再补 rendered。
    ++$!cell-seq;
    @.cells.push(%(
        seq   => $!cell-seq,
        index => $!index,
        input => $input,
        ok    => ?$r.ok,
        op    => $r.op,
        code  => $r.code,
        ms    => $r.elapsed.defined ?? ($r.elapsed.Num * 1000).Int !! 0,
    ));
    @.cells.shift while @.cells.elems > 500;
    if $.skip-cell {
        @.cells.pop;
        $!cell-seq--;
        $.skip-cell = False;
    }
}

# ── 会话命令表：名字 → 方法（0.153.0 / V-357 / ADR-0067）──────────────
#
# 这里之前是 106 行 if 链：每条命令一段
#   `if $t.trim eq 'x' || $t.trim.starts-with('x ') { return self!cmd-x($t) }`。
# 现在「有哪些命令」是数据（下面这张表），「怎么分流」只有 !dispatch-command 一处。
# 新增一个无状态会话命令 = 加一行；改某个命令的取参口径 = 改一行。
#
# 字段：
#   name   主名：整行的第一个词。
#   mode   'exact'     只认整行就是 name（history / whos / tb 及别名）；
#          'argv'      认 name 本身，也认 name 后跟空白再跟参数；
#          'only-argv' 只认 name 后跟参数（裸写名字保持老行为：落回 Raku / Shell）。
#   alias  额外的精确别名（目前只有 tb 的 backtrace）。
#   arg    交给处理方法的实参：
#            'raw'   整行（trim-leading 之后，保留行尾空白）
#            'trim'  去掉首尾空白（errors / recall / paste / store 的历史口径）
#            'const' 固定串（whos 就是 `who -l`）
#            'none'  不带参
#   m      处理方法名（不带 `!`；同类或 role 里的私有方法都能动态调）。
#
# 顺序无关（名字互不为前缀）；保持与旧 if 链同序只是为了 diff 好读。
my constant SESSION-COMMANDS = (
    %( name => 'history', mode => 'exact', arg => 'none', m => 'cmd-history' ),
    %( name => 'perf', mode => 'argv', arg => 'raw', m => 'cmd-perf' ),
    %( name => 'tb', mode => 'exact', arg => 'raw', m => 'cmd-tb',
       alias => <backtrace> ),
    %( name => 'debug', mode => 'argv', arg => 'raw', m => 'cmd-debug' ),
    %( name => 'gprof', mode => 'argv', arg => 'raw', m => 'cmd-gprof',
       feature => 'grammar-debug' ),
    %( name => 'gdebug', mode => 'argv', arg => 'raw', m => 'cmd-gdebug',
       feature => 'grammar-debug' ),
    %( name => 'rxdebug', mode => 'argv', arg => 'raw', m => 'cmd-rxdebug',
       feature => 'grammar-debug' ),
    %( name => 'errors', mode => 'argv', arg => 'trim', m => 'cmd-errors' ),
    %( name => 'log', mode => 'argv', arg => 'raw', m => 'cmd-log' ),
    %( name => 'audit', mode => 'argv', arg => 'raw', m => 'cmd-audit' ),
    %( name => 'hint', mode => 'argv', arg => 'raw', m => 'cmd-hint' ),
    %( name => 'plugin', mode => 'argv', arg => 'raw', m => 'cmd-plugin' ),
    %( name => 'describe', mode => 'argv', arg => 'raw', m => 'cmd-describe' ),
    %( name => 'who', mode => 'argv', arg => 'raw', m => 'cmd-who' ),
    %( name => 'whos', mode => 'exact', arg => 'const', m => 'cmd-who',
       const => 'who -l' ),
    %( name => 'forget', mode => 'argv', arg => 'raw', m => 'cmd-forget' ),
    %( name => 'rerun', mode => 'argv', arg => 'raw', m => 'cmd-rerun' ),
    %( name => 'recall', mode => 'argv', arg => 'trim', m => 'cmd-recall' ),
    %( name => 'source', mode => 'argv', arg => 'raw', m => 'cmd-source' ),
    %( name => 'run', mode => 'argv', arg => 'raw', m => 'cmd-run' ),
    %( name => 'paste', mode => 'argv', arg => 'trim', m => 'cmd-paste' ),
    %( name => 'store', mode => 'argv', arg => 'trim', m => 'cmd-store' ),
    %( name => 'snapshot', mode => 'exact', arg => 'none', m => 'cmd-snapshot' ),
    %( name => 'cells', mode => 'argv', arg => 'raw', m => 'cmd-cells' ),
    %( name => 'checkpoint', mode => 'argv', arg => 'raw', m => 'cmd-checkpoint' ),
    %( name => 'alias', mode => 'argv', arg => 'raw', m => 'cmd-alias' ),
    %( name => 'unalias', mode => 'only-argv', arg => 'raw', m => 'cmd-unalias' ),
    %( name => 'config', mode => 'argv', arg => 'raw', m => 'cmd-config' ),
    %( name => 'features', mode => 'exact', arg => 'none', m => 'cmd-features' ),
    %( name => 'enable', mode => 'argv', arg => 'raw', m => 'cmd-enable' ),
    %( name => 'disable', mode => 'argv', arg => 'raw', m => 'cmd-disable' ),
    %( name => 'hook', mode => 'argv', arg => 'raw', m => 'cmd-hook' ),
    %( name => 'explore', mode => 'argv', arg => 'raw', m => 'cmd-explore' ),
    %( name => 'py', mode => 'argv', arg => 'trim', m => 'cmd-py' ),
    %( name => 'seek', mode => 'argv', arg => 'raw', m => 'cmd-seek', feature => 'seek' ),
    %( name => 'sync', mode => 'argv', arg => 'raw', m => 'cmd-sync', feature => 'sync' ),
);

# 表的分流器：命中返回 Result，未命中返回 Nil（调用方用 .defined 判断后继续往下）。
# 名字后跟空格或制表符才算 argv（不含换行）：多行续行不该被误认成「命令 + 参数」。
method !dispatch-command(Str $t) {
    my Str $head = $t.trim;
    for SESSION-COMMANDS -> %c {
        my Str $name = %c<name>;
        my Bool $hit = do given %c<mode> {
            when 'exact'     { $head eq $name }
            when 'only-argv' { so $head ~~ /^ $name [ ' ' | \t ] / }
            default          { $head eq $name || so $head ~~ /^ $name [ ' ' | \t ] / }
        };
        $hit = so %c<alias>.list.first({ $head eq $_ })
            if !$hit && %c<alias>;
        next unless $hit;

        # 1.21.0 / ADR-0086：功能包关闭时命令不进求值，也不落回 Raku。
        my Str $feat = (%c<feature> // '').Str;
        if $feat.chars && !self.feature-on($feat) {
            return Result.new(:!ok, :code(2), :op<feature>,
                :err("功能 {$feat} 未启用: {$name}（用 enable {$feat} 打开）"));
        }

        my Str $m = %c<m>;
        given %c<arg> {
            when 'none'  { return self."$m"() }
            when 'trim'  { return self."$m"($head) }
            when 'const' { return self."$m"(%c<const>) }
            default      { return self."$m"($t) }
        }
    }
    Nil
}

# 命令表项 history 的实现（0.153.0 从 !eval-line-body 搬出，行为不变）。
method cmd-history(--> Result) {
    my Str $text = @!history.kv.map(-> $i, $v { "{$i + 1}  {$v}" }).join("\n");
    return Result.new(:ok, :op<history>, :value(@!history.List), :out($text));
}

# 1.3.0：`run <脚本> [参数...]`（函数形态在 EVAL prelude 里注入，复用同一个
# run-script）。显式 `run` 命令总是当脚本，不会把 `run git status` 误当外部命令。
my constant RUN-COMMAND = 'run';
method cmd-run(Str $line --> Result) {
    my @argv = $!parse.split-argv($line.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq RUN-COMMAND;
    unless @argv.elems {
        return Result.new(:!ok, :code(2), :op<run>,
            :err('用法: run <脚本> [参数...]'));
    }
    self.run-script(@argv[0], |@argv.skip(1));
}
method !eval-line-body(Str $line --> Result) {
    require Rakuish::Incomplete;
    # 预填缓冲只活到下一格（0.140.0 / V-344）：recall 把它放进去，前端在下一次
    # 提示符之前用 take-prefill 读走；用户真敲了别的行，它就是过期的了。
    $!prefill = '' if $line.trim.chars;
    return Result.new(:ok, :op<skip>) if $line.trim.chars == 0;

    my Str $t = $line.trim-leading;

    # 1.27.0 起内建命令不再有 `|` 管道 —— 设计里管道只在 `!` 外部命令里
    # 实现（ADR-0056 / V-347），Raku 代码链用 stream(_) 方法链（ADR-0026）。
    # 用户再敲 `cat a.txt | head -2` 时给一条指向 `!` 的明确提示，
    # 而不是落到 Raku 求值报「未定义符号 cat」。
    my Str $first-tok = ($t ~~ /^ (\S+)/) ?? ~$0 !! '';
    if $first-tok.chars && !$first-tok.starts-with('!')
        && $first-tok ∈ $!shell.command-names
        && $!parse.split-pipeline($t).elems > 1 {
        return Result.new(:!ok, :code(2), :op<pipe>, :err(
            "内置命令不支持管道：管道只在 `!` 外部命令里实现\n"
            ~ "  · 例：!cat a.txt | findstr two\n"
            ~ "  · Raku 代码链请用 stream(_)：seek(...).stream"));
    }

    # 0.163.0：中文输入法下 `！`（U+FF01）很常见。它落到 Raku 求值只会得到
    # 一句 `Bogus statement`，用户根本看不出是标点的问题 —— 在这里直说。
    if $t.starts-with('！') {
        return Result.new(:!ok, :code(2), :op<eval>, :err(
            "检测到全角「！」（U+FF01）：命令前缀要用半角「!」（Shift+1）\n"
            ~ "  · 这一行如果本来就是 Raku 代码，去掉「！」再敲"));
    }

    # `set`：0.90.0 起是一个真的选项系统（ADR-0025）。只实现有执行点的
    # 五个选项；不认识的明确报错，不做「存下来但没人读」的 inert 键。
    if $t.trim eq 'set' || $t.trim ~~ /^ 'set' \s+ <[-+]> 'o' $/ {
        my %opts = self!option-table;
        my Str $text = %opts.keys.sort
            .map({ "{$_} " ~ (%opts{$_} ?? 'on' !! 'off') }).join("\n");
        return Result.new(:ok, :op<set>, :value(%opts), :out($text));
    }
    if $t.trim ~~ /^ 'set' \s+ (<[-+]>) 'o' \s+ (\w+) ';'? $/ {
        my Bool $on   = ~$0 eq '-';
        my Str  $name = ~$1;
        unless self!set-option($name, $on) {
            return Result.new(:!ok, :code(1), :op<set>,
                :err("未知选项: {$name}（可用: {self!option-names.join(', ')}）"));
        }
        return Result.new(:ok, :op<set>, :value(self!option-table),
                          :out("{$name} " ~ ($on ?? 'on' !! 'off')));
    }
    # 兼容 shell 习惯：set -e / set +e 就是 errexit 的别名。
    if $t.trim ~~ /^ 'set' \s+ (<[-+]>) 'e' ';'? $/ {
        my Bool $on = ~$0 eq '-';
        self!set-option('errexit', $on);
        my Str $msg = $on ?? 'errexit on' !! 'errexit off';
        return Result.new(:ok, :op<set>, :value($on), :out($msg));
    }

    # 会话命令：名字 → 方法是数据，分流只有 !dispatch-command 一处（ADR-0067）。
    my $cmd = self!dispatch-command($t);
    if $cmd.defined {
        # 1.24.3：seek 的 value 是结构化行记录，记进 Out 才能让下一格的
        # `_` / Out[n] 直接喂 `stream(_)`；其它会话命令保持原样。
        self!remember($cmd) if $cmd.ok && $cmd.op ~~ 'seek';
        return $cmd;
    }

    # 0.108.0 / V-299：`名字?` = doc（IPython 的 `x?`）。Raku 没有后缀 `?`
    # 运算符，所以「整行只有 名字?」今天本来就是语法错误 —— 接过来不抢语义。
    # 非 sigil 名交给 doc（命令走 usage，类型/sub 走 Introspect）。
    if $t.trim ~~ /^ $<n>=( [ '$' | '@' | '%' ]? <[A..Za..z_]> <[A..Za..z0..9_-]>*
                      ['::' <[A..Za..z_]> <[A..Za..z0..9_-]>*]*) \s* '?' $/ {
        return self!cmd-question(~$<n>);
    }

    # 历史替换只认整行 !-1 / !n / !$；`!cmd` 仍是外部命令，`!!cmd` 是
    # `! --tty cmd` 的简写（1.5.2 / V-395），整行 `!!` 也归它。
    # `set +o histexpand` 关闭后，!-1 / !$ 会落回外部命令（不存在 → 127），
    # 这是显式选项，不是静默退化。
    if !$.expanding && $!histexpand
       && $t.trim ~~ /^ '!' ('$' | '-'? \d+) $/ {
        return Result.new(:!ok, :code(127), :op<history>,
                          :err('历史为空')) unless @!history.elems;
        my Str $spec = $t.trim;
        my Str $expanded;
        if $spec eq '!$' {
            $expanded = @!history[*-1].words.tail // '';
        }
        else {
            my Int $n = $spec.substr(1).Int;
            my Int $idx = $n < 0 ?? @!history.elems + $n !! $n - 1;
            return Result.new(:!ok, :code(127), :op<history>,
                              :err("没有历史项: {$spec}"))
                unless $idx >= 0 && $idx < @!history.elems;
            $expanded = @!history[$idx];
        }
        return Result.new(:!ok, :code(127), :op<history>,
                          :err("历史项为空: {$spec}")) unless $expanded.chars;
        $.expanding = True;
        my $r = self.eval-line($expanded);
        $.expanding = False;
        # 内层已经把**展开后的真实命令**记进 history；`!-1` 这一行本身不再记，
        # 否则用户敲一次 `!-1`，history 里会多出一条不存在的命令。
        $!skip-record = True;
        return $r;
    }

    # 1) `!` argv 便利入口。`!=` / `!~~` 是 Raku 运算符，仍按 Raku 求值。
    #    0.152.0 / ADR-0066 / V-356：分发细节（元选项 / 管道 / 透传 / --tty）
    #    搬进 Session/Exec.rakumod；返回 Nil 表示"不是 ! 命令"，继续往下分流。
    if $t.starts-with('!') {
        my $bang = self.dispatch-bang($t);
        return $bang if $bang.defined;
    }

    # 2) shell 习惯的常用命令：必须在续行判定前处理 `cd -`（Raku 会把它当
    #    不完整表达式）。只处理单行、无待续行的输入。
    if !@!pending && !$line.contains("\n") {
        my $shell-result = $!shell.handle(self!expand-alias($line));
        if $shell-result.defined {
            $!index = $!index + 1;
            self!remember($shell-result);
            return self!strict-result($shell-result);
        }
    }

    # 3) 其余一律 Raku（% 开头不再分流）。先处理多行续行。
    my @parts = @!pending.List;
    @parts.push($line);
    my Str $src = @parts.join("\n");

    # Raku 的 `exit` 会真的终止 REPL 进程（v2 用 prelude 覆盖）。这里显式
    # 映射成会话退出请求；这不是新命令表，不改变「只有两类输入」的分流。
    my Str $trim = $src.trim;
    # 0.114.0：也认行尾的 `;`。脚本里几乎都写 `exit 3;`，而 source 是逐行
    # 执行的 —— 漏掉分号那一路就等于把引擎真的杀掉（会话重启、状态全丢）。
    my Bool $is-exit = $trim eq 'exit'
        || so($trim ~~ /^ 'exit' [ \s+ <[0..9]>+ ]? ';'? $/);
    if $is-exit {
        $!exit-requested = True;
        my Int $code = 0;
        $code = ~$0 .Int if $trim ~~ /^ 'exit' \s+ (<[0..9]>+) ';'? $/;
        $!exit-code = $code;
        @!pending = ();
        set-continuation('');
        return Result.new(:ok, :op<exit>, :value<exit>);
    }

    if Rakuish::Incomplete::is-incomplete($src) {
        @!pending = @parts;
        # 0.97.0：把已提交的续行源码交给高亮器——它据此算出「本行开头是否
        # 还在上一行的引号里」，用户敲下一行时才能整行染对色（跨行字符串）。
        set-continuation($src);
        return Result.new(:ok, :op<more>, :value(@parts.elems));
    }
    @!pending = ();
    set-continuation('');
    $!cell-source = $src;      # 供 !finish 记完整多行源码
    self!strict-result(self!eval-raku($src))
}

# ── 渲染：值用 .gist（自动截断）+ 输出预算 ───────────────────────
# 1.2.3：`!fmt` / `!render-bytes` / `!render-path-list` 与常量已搬进
# Rakuish::REPL::Session::Diagnostics（释放行数冻结余量）；本类直接调用
# role 声明的私有方法（t/76 已验证）。








# 0.90.0 / ADR-0024：流式开关由入口决定（stdout 是不是真终端）。
# 引擎里恒为 False 的 `live-out` 解决不了这个问题：引擎没有终端，但
# **父进程有** —— 所以「要不要流式」由父进程下发，块通过 chunk-handler 走协议。
method set-stream-out(Bool $on --> Nil) {
    $!stream-out = $on;
    Nil
}

# 0.118.0 / V-311：脚本模式的输出直通开关（不捕获 `$*OUT`）。
# 只有 `eval-script` 用；REPL 与 `-e` 必须保留捕获，否则 Out[n] / `_` 就没了。
method set-code-stream(Bool $on --> Nil) {
    $!code-stream = $on;
    Nil
}




# 把一块输出交给「能看到用户的那一层」：引擎用协议帧，进程内直接打印。
# 两边都不在（测试 / 管道）时静默丢弃 —— 调用方只有在 stream-out 时才走这里。
method !emit-chunk(Str $ch, Str $text --> Nil) {
    return unless $text.chars;
    if &!chunk-handler.defined {
        try { &!chunk-handler($ch, $text) };
    }
    elsif $!stream-out {
        my $handle = $ch eq 'err' ?? $*ERR !! $*OUT;
        try { $handle.print($text); $handle.flush };
    }
    Nil
}

# ── 渲染层委托（0.2xx.0 组合式重构第二步：Rakuish::REPL::Render）────
# 公开 API 保留在门面，逻辑在 Render 组件；状态经公开访问器读写。
method render(Result $r --> Str) { $!render.render($r) }
method render-prompt(--> Str) { $!render.render-prompt }
method set-color(Bool $on --> Nil) { $!render.set-color($on); Nil }
method set-tty(Bool $on --> Nil) { $!render.set-tty($on); Nil }
method set-display(Bool $on --> Nil) { $!render.set-display($on); Nil }
method add-display(%bundle --> Nil) { $!render.add-display(%bundle); Nil }
method take-displays(--> List) { $!render.take-displays }
method pager-page-size(--> Int) { $!render.pager-page-size }
method set-size(
    Int :$width = 0,
    Int :$height = 0,
    --> Nil
) { $!render.set-size(:$width, :$height); Nil }
method want-display(--> Bool) { $!render.want-display }




# ── 计时：入口对每一格统一写入，perf 命令读 ─────────────────────────
# 这是「%time 的 Raku 原生替代」的一半：不用文本魔法，耗时是会话数据，
# 既能显示在 prompt 上，也能作为值查（repl.perf-hist）。
# 读取侧（perf-report / !cmd-perf）在 Diagnostics.rakumod。
method note-timing(Duration $d, Str $src, Bool $ok = True --> Nil) {
    if $!perf {
        @!perf-hist.push([$!index, ($d.Num * 1000).Int, $src.substr(0, 60), $ok]);
    }
}

# ── 会话日志的公开读法留在本类（ADR-0061 §2.2）────────────────────────
# `has $.log-path is rw` / `has @.log-lines is rw` 自带同名读写访问器，
# 不能再手写覆盖：手写版是只读的，role 里 `$.log-path = $path` 会报
# "Cannot modify an immutable Str"；而方法体若写 `$.log-path` 又会查回
# 自己形成自递归（症状是 MoarVM panic: Memory allocation failed）。
# 只有 `log-active` 是独立名字（属性叫 log-on），必须留下。
method log-active(--> Bool) { $!log-on }

# ── errors / question / describe / plugin 等命令见
#    lib/Rakuish/REPL/Session/Commands.rakumod（0.146.0 / ADR-0060）────────
# 说明：`!cmd-errors` 的三个属性也随它搬过去了 —— `!eval-raku` 的 CATCH
# 在类里写它们，而「类方法读 role 声明的私有属性」是允许的。

# 0.132.0 / P1.3：cursor_start 纯函数 —— 光标前最后一个单词边界就是
# prefix 起点。供 Session 内部调用。
sub prefix-start(Str $line, Int $pos --> Int) {
    my Int $s = $pos - 1;
    while $s >= 0 && $line.substr($s, 1) ~~ /<:alpha> | <:digit> | '_' | '$' | '@' | '%' | '::'/ {
        $s--;
    }
    $s + 1;
}

# ── 0.66：Vi/Helix 状态、hints、插件（ADR-0003）─────────────────────
method vi(--> Any) {
    require Rakuish::REPL::Keymap;
    Rakuish::REPL::Keymap::vi-state();
}
method vi-keys(--> Hash) {
    require Rakuish::REPL::Keymap;
    Rakuish::REPL::Keymap::vi-actions();
}

method cmd-rerun(Str $raw --> Result) {
    my @p = $raw.trim.split(/\s+/, 2);
    my Str $arg = (@p[1] // '').trim;
    my Str $usage = '用法: rerun [n]'
        ~ "\n  重跑历史里的第 n 条（负数从末尾算；不带参数 = 上一条）"
        ~ "\n  编号用 history 查；重跑本身计入 Out[n]，不额外记一条历史";
    return Result.new(:!ok, :code(127), :op<rerun>,
                      :err('还没有可重跑的历史')) unless @!history.elems;

    my Int $idx;
    if !$arg.chars {
        $idx = @!history.elems - 1;
    }
    elsif $arg ~~ /^ '-'? \d+ $/ {
        my Int $n = $arg.Int;
        $idx = $n < 0 ?? @!history.elems + $n !! $n - 1;
    }
    else {
        return Result.new(:!ok, :code(2), :op<rerun>, :err($usage));
    }
    unless $idx >= 0 && $idx < @!history.elems {
        return Result.new(:!ok, :code(127), :op<rerun>,
            :err("没有历史项: {$arg}（当前 {@!history.elems} 条，用 history 查编号）"));
    }

    my Str $src = @!history[$idx];
    # 与 `!!` 同一套路：内层照常记账（Out[n] / history 都算这次真的执行了），
    # 外层 `rerun 3` 这一行不再记 —— 否则历史里会多出「rerun 3」这种假命令。
    $.expanding = True;
    my $r = self.eval-line($src);
    $.expanding = False;
    $!skip-record = True;
    $r;
}

# ── recall / source / paste：实现见 lib/Rakuish/REPL/Session/Replay.rakumod
# 0.150.0 / ADR-0064 / V-354（原 recall 0.140.0 / V-344、source 0.114.0 /
# V-306、paste 0.138.0 / V-342）。预填缓冲与 take-prefill 仍留在这里：
# 缓冲本身是会话输入状态，role 只经 !set-prefill 写它。

has Str $!prefill = '';
method take-prefill(--> Str) {
    my Str $v = $!prefill;
    $!prefill = '';
    $v;
}
# ── Replay role 的三个窄入口（0.150.0 / ADR-0064 / V-354）──────────────
# 都是「写入 + 无对外语义」，所以用私有方法而不是公开属性：公开属性会把
# 写侧也变成 API（ADR-0063 §2 的复利是给真正需要的读侧用的，不是给写侧）。
method !set-prefill(Str $s --> Nil) { $!prefill = $s; Nil }

# `!!` / paste 的外层不重复记账：内层 eval-line 已经记过一次了。
method !mark-recorded(--> Nil) { $!skip-record = True; Nil }

# 脚本 / 块结束时清掉续行残骸，否则下一格会接着它拼，每一行都「未闭合」。
method !clear-pending(--> Nil) { @!pending = (); Nil }



# ── store：跨会话变量库，实现见 lib/Rakuish/REPL/Session/Persistence.rakumod
# 0.148.0 / ADR-0062 / V-352（原 0.139.0 / ADR-0053）。



# ── cells：格记录的查看 / 导出 —— 实现见 lib/Rakuish/REPL/Session/Cells.rakumod
# 0.149.0 / ADR-0063 / V-353（原 0.115.0 / V-307）。


# 0.109.0：`名字?` 与 notebook 的 inspect 共用这一份实现。
# 返回 `%(ok, text)` —— 前端只关心「显示什么」，不关心 Result 的错误码。
method inspect-name(Str $name --> Hash) {
    # sigil 名只看值：值就在 %!state 里，不需要 EVAL（也不会触发副作用）。
    if $name ~~ /^ ['$' | '@' | '%'] / {
        return %(ok => False,
                 text => "没有这个变量: {$name}（用 whos 看现有变量）")
            unless %!state{$name}:exists;
        my $v = %!state{$name};
        my Str $type = self.value-type($v);
        my Str $size = self.value-size($v);
        my Str $text = "{$name} : {$type}";
        $text ~= "（{$size}）" if $size ne '—';
        if $v.defined {
            # 只给一行摘要：`$x?` 是「看一眼」，不是 dump。
            my $g = try { $v.gist };
            my Str $one = $g.defined ?? $g.Str !! '';
            $one = $one.subst(:g, /<[\r\n]>/, ' ');
            $one = $one.substr(0, 160) ~ '…' if $one.chars > 160;
            $text ~= "\n  = {$one}" if $one.chars;
        }
        return %(ok => True, text => $text);
    }
    # 非 sigil：完全交给 doc —— 命令走 usage()，类型 / sub 走 Introspect。
    # 0.123.0 / V-321：doc 是 Shell 命令，正常路径会 `$!index++` 且
    # `!remember`（`Session.rakumod` 的 shell 分支）。内省是**只读查询**：
    # 它不该占一个 `Out[n]`，更不该把 `_` 换成被查询的名字 —— 那会在最需要
    # 查错的时刻改变结果历史（SPEC V-299 与 MANUAL 都宣称不占格）。
    # 这里在调用点做最小作用域隔离：只回滚格号与结果历史，history 仍由外层
    # `!finish` 记（用户确实敲了这一行）。
    my Int $saved-index = $!index;
    my @saved-out = @.out.List;
    my $r = self!eval-line-body('doc ' ~ $name);
    $!index = $saved-index;
    @.out = @saved-out;
    if !$r.ok {
        # 本会话声明的 class/role/grammar：Introspect 在自己的编译单元里看不见，
        # 但类型对象本身能通过「重放声明」取到（resolve-type），够给一份摘要。
        my Str $kind = '';
        for @.decls -> $d {
            my Str $k = ($d<key> // '').Str;
            for <class role grammar> -> $c {
                $kind = $c if $k eq "{$c}:{$name}";
            }
            last if $kind.chars;
        }
        if $kind.chars {
            my $t = self.resolve-type($name);
            # 类型对象本身 `.defined` 为假，不能拿它当「解析失败」的判据。
            if $t.WHAT.^name ne 'Any' {
                # POPULATE 是 Rakudo 给新类自动挂上的元方法，不是用户的 API。
                my $ms = try { $t.^methods.map(*.name.Str)
                                    .grep({ $_.chars && !$_.starts-with('!')
                                            && $_ ne 'POPULATE' }) };
                my @ms = $ms.defined ?? $ms.List.unique.sort !! ();
                my Str $text = "{$name} : {$kind}（本会话声明）\n  "
                    ~ "方法（{@ms.elems}）: "
                    ~ (@ms.elems ?? @ms.head(12).join(', ')
                                  ~ (@ms.elems > 12 ?? ' …' !! '') !! '（无）');
                my $why = try { $t.WHY };
                if $why.defined {
                    my Str $w = $why.Str.trim;
                    $text ~= "\n  文档: {$w}" if $w.chars;
                }
                return %(ok => True, text => $text);
            }
        }
        # 本会话声明的 sub：同样在 Introspect 之外，但至少别报「找不到」。
        if @.decls.first({ (.<key> // '').Str eq "sub:{$name}" }) {
            return %(ok => False,
                text => "{$name} 是本会话声明的 sub；doc 看不到跨格声明"
                        ~ "（`&{$name}.signature` 仍可在下一格打印签名）");
        }
        # doc 的 Introspect 是「零 EVAL」，看不到本会话 use 进来的模块（既有边界）。
        # 但 `JSON::Fast?` 这种问法是自然的 —— 至少说清楚它确实已经导入。
        my Bool $imported = False;
        for @.decls -> $d {
            my Str $k = ($d<key> // '').Str;
            next unless $k.starts-with('use:use ');
            # `use Foo :tag;` 也认：只比第一个词（先剥掉结尾分号）。
            my Str $mod = $k.substr(8).trim.subst(/\s* ';' \s* $/, '');
            my Str $first = ($mod.words.first // '').Str;
            if $first eq $name { $imported = True; last }
        }
        if $imported {
            return %(ok => False,
                text => "{$name} 是本会话 `use` 进来的模块；doc 只认编译期可见的名字，"
                        ~ "看不到跨格 use（用 `who -l` 确认已导入）");
        }
    }
    %(ok => ?$r.ok, text => ($r.ok ?? $r.out !! $r.err));
}

# ── `py`：把常驻 Python 会话当同一个工作台用（0.160.0 / V-369 / ADR-0075）
#
# 三种形态，都走同一个常驻 worker（`Rakuish::Py`）：
#   py <code>           先按表达式求值；失败且提示「语句用 exec」就改 exec；
#                        失败且提示「不可 JSON 化」就依次试表格 / 图像
#   py --table <code>   明确要回一张 Table（大表自动走 Arrow，见 Py 里的阈值）
#   py --image <code>   明确要回一张图（走 Image.to-mime，notebook 里可见）
#
# 不做的事：不写 `py --` 之类的转发语法，也不做对象句柄（ADR-0073 §3.1）。
method cmd-py(Str $raw --> Result) {
    require Rakuish::Py;
    my Str $body = $raw.trim;
    $body = $body.substr(2).trim if $body.starts-with('py');
    my Str $usage = '用法: py <代码> | py --table <代码> | py --image <代码> | py --mime <代码> | py --close'
        ~ "\n  py 1 + 1                 在常驻 Python 里求值（可跨命令累积变量）"
        ~ "\n  画图（matplotlib）：py import matplotlib.pyplot as plt"
        ~ "\n                      py fig, ax = plt.subplots(); ax.plot([1,2],[1,4])"
        ~ "\n                      py --image plt.gcf()     ← 或者直接 py plt.gcf()"
        ~ "\n  py --table df.head(5)    把表格拿回 Raku（大表走 Arrow）"
        ~ "\n  py --image <表达式>      图像（PNG，notebook / html 里可见）"
        ~ "\n  py --mime <表达式>       Jupyter 显示协议：plotly 的 text/html、altair 的 vega-lite…"
        ~ "\n  py --close               关掉 worker（下次用会重启）"
        ~ "\n  worker 脚本：resources/tools/py/rakuish_py_worker.py（RAKUISH_PY / RAKUISH_PY_WORKER 可覆盖）";

    return Result.new(:ok, :op<py>, :out($usage)) if !$body.chars || $body eq '--help' || $body eq '-h';
    return Result.new(:ok, :op<py>, :out($usage)) if $body eq 'help';

    if !Rakuish::Py::py-available() {
        return Result.new(:!ok, :code(1), :op<py>,
            :err("py: 找不到 Python 3（试过 {Rakuish::Py::py-exe().subst(:g, '\\', '/')}；用 RAKUISH_PY 指定解释器）"));
    }
    if !Rakuish::Py::worker-script-found() {
        return Result.new(:!ok, :code(1), :op<py>,
            :err("py: 找不到 worker 脚本 {Rakuish::Py::worker-script().subst(:g, '\\', '/')}（源码树里应是 resources/tools/py/rakuish_py_worker.py；也可用 RAKUISH_PY_WORKER 指定）"));
    }

    # --close：幂等，不算错误
    if $body eq '--close' || $body eq 'close' {
        Rakuish::Py::py-close();
        return Result.new(:ok, :op<py>, :out('已关闭 Python worker（下次 py 会重启）'));
    }

    # --table / --image / --mime：形态明确，不做回退（回退会把「我要表」变成「拿到图」）
    for ('--table', '--image', '--mime') -> Str $flag {
        next unless $body.starts-with($flag);
        my Str $code = $body.substr($flag.chars).trim;
        return self!py-usage($usage) unless $code.chars;
        given $flag {
            when '--table' { return self!py-table($code) }
            when '--image' { return self!py-image($code) }
            default        { return self!py-mime($code) }
        }
    }

    # 认不出的 --flag 直接给用法：把它当 Python 代码去 eval 只会得到
    # SyntaxError，反而掩盖了「你敲错了子命令」。
    return self!py-usage($usage) if $body.starts-with('-');

    # 默认：表达式优先，失败按错误信息升级
    my $r = Rakuish::Py::py-eval($body);
    # worker 的提示原文是「语句请用 mode=exec」；匹配整个片段而不是猜措辞。
    if !$r.ok && $r.err.contains('mode=exec') {
        my $e = Rakuish::Py::py-exec($body);
        my Str $printed = ($e.out // '').Str;
        return Result.new(:ok, :op<py>, :out($printed.trim-trailing)) if $e.ok;
        # 1.0.1：exec 也可能失败（`import 不存在的模块`、运行期异常）。
        # 以前这里无条件返回 ok —— 于是 `py import pandas as pd` 在没装
        # pandas 的机器上"成功"了，测试的依赖探测因此全部失真。
        my Str $err = $printed.chars ?? $printed.trim-trailing ~ "\n" ~ $e.err !! $e.err;
        return Result.new(:!ok, :code($e.code || 1), :op<py>, :err($err));
    }
    if $r.ok {
        # 0.161.2：以前只塞 :value 不塞 :out，命令层不渲染值 → `py 1 + 1` 静默成功，
        # 看起来像没执行。这里把值按 .raku 回显（Str 原样，None 写 None），
        # 与 `--table` / `--image` 各自打印摘要的做法一致。
        my $v = $r.value;
        my Str $shown = !$v.defined ?? 'None' !! ($v ~~ Str ?? ~$v !! $v.gist);
        # 0.163.0：`py print(...)` 的打印在 `$r.out` 里（worker 收进 stdout 字段）。
        # 先打印、再显示值；exec 只打印不取值时不再补一行 `None`（与 Python REPL 一致）。
        my Str $printed = ($r.out // '').Str;
        my Str $out;
        if $printed.chars {
            $out = $printed.trim-trailing;
            $out ~= "\n" ~ $shown if $v.defined;
        } else {
            $out = $shown;
        }
        return Result.new(:ok, :op<py>, :value($v), :out($out));
    }
    # 回退链的后三档：表格 → 图像 → mime 包。
    # 这里**不能**写 `my $x = try { … }`（失败值可能是 VMNull，`.defined` 会再炸，
    # 见 DEVELOPMENT §8.7）；统一走 !py-attempt。
    if $r.err.contains('不可 JSON 化') {
        my $tbl = self!py-attempt({ Rakuish::Py::py-get-table-auto($body) });
        return Result.new(:ok, :op<py>, :value($tbl)) if $tbl.defined;
        my $img = self!py-attempt({ Rakuish::Py::py-get-image($body) });
        return Result.new(:ok, :op<py>, :value($img)) if $img.defined;
        my $bundle = self!py-attempt({ Rakuish::Py::py-get-mime($body) });
        return Result.new(:ok, :op<py>, :value($bundle)) if $bundle.defined;
    }
    Result.new(:!ok, :code(1), :op<py>, :err("py: {$r.err}"));
}

method !py-usage(Str $usage --> Result) { Result.new(:!ok, :code(2), :op<py>, :err($usage)) }

# 表格形态：大表自动走 Arrow（Py 里的阈值），拿不到就明确报错而不是给半张表。
method !py-table(Str $code --> Result) {
    my Bool $arrow = Rakuish::Py::py-arrow-available();
    my $t = try { Rakuish::Py::py-get-table-auto($code) };
    return Result.new(:!ok, :code(1), :op<py>,
        :err("py --table: 拿回表格失败（表达式：{$code}；Arrow={$arrow ?? 'on' !! 'off'}）"))
        unless $t.defined;
    # 单引号串不插值，常量得显式拼（这里踩过一次：输出了字面 {PY-ARROW-ROWS}）。
    my Str $note = $arrow
        ?? ('（≥ ' ~ Rakuish::Py::PY-ARROW-ROWS ~ ' 行自动走 Arrow）')
        !! '（pyarrow 不可用，全走列式 JSON）';
    Result.new(:ok, :op<py>, :value($t),
        :out("py --table: {$t.rows.elems} 行 × {$t.columns.elems} 列 {$note}"));
}

# mime 包形态：图表生态的通用出口。plotly 给 text/html、matplotlib 给 image/png、
# altair 给 application/vnd.vega-lite+json —— 我们只搬，不解释（ADR-0076 §2）。
method !py-mime(Str $code --> Result) {
    my $bundle = self!py-attempt({ Rakuish::Py::py-get-mime($code) });
    return Result.new(:!ok, :code(1), :op<py>,
        :err("py --mime: 这个对象没有可显示的 mime（表达式：{$code}；"
           ~ "要 matplotlib 图请用 py --image plt.gcf()）"))
        unless $bundle.defined;
    Result.new(:ok, :op<py>, :value($bundle));
}

# 形态探测的统一写法：失败一律得 Nil，且**不碰 VMNull**（DEVELOPMENT §8.7）。
method !py-attempt(&code) {
    my $out = Nil;
    { CATCH { default { $out = Nil } }; $out = code() }
    $out;
}
# 图像形态：走 Image.to-mime，于是 notebook / html 里直接可见（ADR-0074 §3）。
method !py-image(Str $code --> Result) {
    my $img = try { Rakuish::Py::py-get-image($code) };
    return Result.new(:!ok, :code(1), :op<py>,
        :err("py --image: 拿回图像失败（表达式：{$code}；要 matplotlib Figure / PIL Image / 图片字节 / 图片路径）"))
        unless $img.defined;
    Result.new(:ok, :op<py>, :value($img));
}
# `名字?` 的入口：只是把 inspect-name 的哈希包成 Result（走原有渲染路径）。
method !cmd-question(Str $name --> Result) {
    my %h = self.inspect-name($name);
    %h<ok> ?? Result.new(:ok, :op<doc>, :out(%h<text>))
           !! Result.new(:!ok, :code(1), :op<doc>, :err(%h<text>));
}

method cmd-describe(Str $raw --> Result) {
    my @p = $raw.trim.split(/\s+/, 2);
    my Str $arg = (@p[1] // '').trim;
    my Str $usage = '用法: describe [表名]'
        ~ "\n  无参数：摘要上一格 Table；否则列出已注册 Engine 的表"
        ~ "\n  有参数：describe('表名') 的结构摘要（需先 open-db(...)）";

    my $table;
    if $arg.chars {
        return Result.new(:!ok, :code(2), :op<describe>,
                          :err('还没有会话 Engine，先用 open-db(...) 打开数据库'))
            unless $!engine.defined;
        $table = try { $!engine.describe($arg) };
    }
    else {
        my $last = @.out.elems ?? @.out[*-1] !! Nil;
        if $last ~~ Rakuish::Data::Table {
            $table = try { $last.describe };
        }
        elsif $!engine.defined {
            $table = try { $!engine.tables };
        }
        else {
            return Result.new(:!ok, :code(2), :op<describe>, :err($usage));
        }
    }
    return Result.new(:!ok, :code(2), :op<describe>,
                      :err(($! ?? $!.message !! 'describe 失败').Str))
        unless $table.defined;

    Result.new(:ok, :op<describe>, :value($table),
               :out($table.to-text(:max-rows(50))))
}


# ── 补全：实现在 lib/Rakuish/REPL/Session/Completion.rakumod ────────────
# 0.151.0 / ADR-0065 / V-355：completions（公开 API）+ !session-name-completions
# / !method-completions / !completion-value / resolve-type 都搬进 Completion role。
# 类型缓存 %!type-cache 仍在 Session（!eval-raku 在新 use 时清空），
# role 经 !type-cache 拿活容器；resolve-type 的 EVAL 走 !eval-in-session。


# ── 错误态标记（0.100.0 / ADR-0034 §2.4 / V-280）────────────────────────
# 纯扫描在 Highlight.error-marks（回调注入）；这里提供真实判定：
# 命令是否已知（usage / 用户层注册表 / PATH 缓存）与路径是否存在。
my %path-names-cache;

method !path-names(--> Set) {
    # 0.129.1：走 env-var（Windows 上键是 `Path`，直接 `%*ENV<PATH>` 取不到）。
    my Str $path = env-var('PATH');
    return %path-names-cache{$path} if %path-names-cache{$path}:exists;
    # 1.40.0 / ADR-0095：这里以前自己串行扫 PATH（25 个目录 / 6000 条目，
    # 实测 1.7–1.8 s）——而它是每按一键 error-marks 的同步调用链上的一环，
    # 于是「敲第一个不像内置命令的词」= 整个 REPL 假死两秒。现在只问 Shell
    # 的缓存快路径：命中即答；冷则由它后台扫一轮、本次拿空表不阻塞。
    my @names = (try { Rakuish::REPL::Shell::path-executables-cached() }) // ();
    # 空表不落缓存：不然缓存铺好后这个进程永远记着「PATH 里啥都没有」。
    return set() unless @names.elems;
    %path-names-cache{$path} = set @names.map(*.lc);
}

# 引擎侧名字可见性（V-286）：跨格 sub/class/use 声明（@.decls 的 <name>）
# 与跨格 my 变量（%!state 的带 sigil 键）。消除「上一格定义的无括号
# listop（foo bar）被当成未知命令标红」的误报——这些名字只有引擎知道。
method !known-name(Str $w --> Bool) {
    return True if @.decls.first({ (.<name> // '') eq $w });
    # 1.41.0 / ADR-0096：`use` 导入的 sub 也视为已知名字，避免无括号 listop
    # （`exported-sub arg`）在 shell 形判定里被误标 command（V-286 同源）。
    return True if %!use-sym-sig{$w}:exists;
    for '$', '@', '%', '&' -> $sigil {
        return True if %!state{"$sigil$w"}:exists;
    }
    False
}

# ── 符号快照与安全点内省（1.41.0 / ADR-0096 / V-438）─────────────────────
# 只在引擎主线程调用（预热 / use 成功收尾 / symbols RPC）。绝不在后台线程
# 调 EVAL / require（MoarVM 编译锁崩溃教训，ADR-0095 §2.3），也不从按键路径调用。

# 批量解析 CORE-SUB-NAMES 的签名摘要（每进程一次，名字本身静态可用）。
method !collect-core-syms(--> Bool) {
    return False if $!sym-core-tried;
    $!sym-core-tried = True;
    $!sym-dirty = True;
    my Str $h = q:to/H/;
no worries;
my @__r;
H
    my Str $m = q:to/M/;
do {
    for <__CORE_NAMES__> -> $n {
        my $o;
        { CATCH { default { $o = Nil } }; $o = ::('&' ~ $n) }
        if $o.defined && $o ~~ Callable {
            @__r.push($n ~ "\t" ~ __rakuish-sig($o) ~ "\t" ~ __rakuish-sig-list($o).join("\x1e"));
        }
    }
}
@__r.join("\n")
M
    my Str $code = $h ~ SYM-SIG-HELPER ~ "\n"
                 ~ $m.subst('__CORE_NAMES__', CORE-SUB-NAMES.join(' '));
    my Bool $ok = False;
    my $txt = '';
    {
        CATCH { default { $ok = False; $txt = '' } };
        $txt = self!eval-in-session($code);
        $ok = $txt ~~ Str;
    }
    return False unless $ok;
    for $txt.lines -> $ln {
        my @p = $ln.split("\t", 3);
        next unless @p.elems >= 2 && @p[0].chars;
        %!sym-core-sig{@p[0]} = @p[1].Str;
        my @sl;
        if @p.elems >= 3 {
            @sl = @p[2].split("\x1e").grep(*.chars).List;
        } elsif @p[1].chars {
            @sl = (@p[1].Str,);
        }
        %!sym-core-sigs{@p[0]} = @sl.List;
    }
    True
}

# 为尚未收集过的 `use` 行各做一次独立 EVAL（一次失败只影响该模块，不连坐；
# 每个 use 源码串无论成败只试一次）。返回是否有新数据进表。
method !collect-use-syms(--> Bool) {
    my @pending;
    my %seen-src;
    for @.decls -> $d {
        my Str $k = ($d<key> // '').Str;
        next unless $k.starts-with('use:');
        my Str $src = ($d<src> // '').Str.trim;
        # 1.42.0 / ADR-0097（V-443）：src 已由 Parse 保证是单条完整 use 语句，
        # 允许多行（含换行）；内层 do 块直接拼接原样 EVAL 即可。
        next unless $src.chars;
        next if %!use-sym-done{$src};
        next if %seen-src{$src}++;
        @pending.push($src);
    }
    return False unless @pending.elems;

    my Str $tail = q:to/T/;
}
@__u.join("\n")
T
    my Str $body = q:to/B/;
for MY::.keys.grep({ .starts-with('&') }).sort -> $__k {
    my $__o;
    { CATCH { default { $__o = Nil } }; $__o = ::($__k) }
    if $__o.defined && $__o ~~ Callable {
        @__u.push($__k.substr(1) ~ "\t" ~ __rakuish-sig($__o) ~ "\t" ~ __rakuish-sig-list($__o).join("\x1e"));
    }
}
B
    my Bool $any = False;
    for @pending -> Str $src {
        %!use-sym-done{$src} = True;
        my Str $one = $src.ends-with(';') ?? $src !! $src ~ ';';
        my $code = "no worries;\nmy \@__u;\n" ~ SYM-SIG-HELPER ~ "\ndo \{\n"
                 ~ $one ~ "\n" ~ $body ~ $tail;
        my Bool $ok = False;
        my $txt = '';
        {
            CATCH { default { $ok = False; $txt = '' } };
            $txt = self!eval-in-session($code);
            $ok = $txt ~~ Str;
        }
        next unless $ok;
        my Int $added = 0;
        for $txt.lines -> $ln {
            my @p = $ln.split("\t", 3);
            next unless @p.elems >= 2 && @p[0].chars;
            %!use-sym-sig{@p[0]} = @p[1].Str;
            my @sl;
            if @p.elems >= 3 {
                @sl = @p[2].split("\x1e").grep(*.chars).List;
            } elsif @p[1].chars {
                @sl = (@p[1].Str,);
            }
            %!use-sym-sigs{@p[0]} = @sl.List;
            $added++;
        }
        $any = True if $added;
    }
    $!sym-dirty = True if $any;
    $any;
}

# 从 @.decls 的 sub 声明源码文本里截取参数括号（`sub name( ... ) {` → `(...)`）。
# 零 EVAL：会话 sub 活在 EVAL prelude 的词法域里，外部包查找看不见它们，
# 但 `<src>` 自带完整签名文本，词法截取微秒级且无编译成本。
method !decl-sub-sig(Str $src --> Str) {
    my $m = $src.match(/ 'sub' \s+ /);
    return '' unless $m.defined;
    my Int $p = $m.to;
    my @c = $src.comb;
    my Int $n = @c.elems;
    my Int $i = $p;
    my Int $end = $n;
    my Int $depth = 0;
    my Str $q = '';
    while $i < $n {
        my Str $ch = @c[$i];
        if $q.chars {
            if $ch eq '\\' { $i += 2; next }
            if $ch eq $q { $q = '' }
            $i++; next;
        }
        if $ch eq "'" || $ch eq '"' { $q = $ch; $i++; next }
        if $ch eq '#' {
            while $i < $n && @c[$i] ne "\n" { $i++ }
            next;
        }
        if $ch eq '(' { $depth++ }
        elsif $ch eq ')' && $depth > 0 { $depth-- }
        elsif $ch eq '{' && $depth == 0 { $end = $i; last }
        $i++;
    }
    my Str $head = $src.substr($p, $end - $p);
    my Int $lp = $head.index('(');
    return '()' unless $lp.defined;
    my @sc = $head.comb;
    my Int $j = $lp;
    my Int $d = 0;
    my Int $close = -1;
    my Str $q2 = '';
    while $j < @sc.elems {
        my Str $ch = @sc[$j];
        if $q2.chars {
            if $ch eq '\\' { $j += 2; next }
            if $ch eq $q2 { $q2 = '' }
            $j++; next;
        }
        if $ch eq "'" || $ch eq '"' { $q2 = $ch; $j++; next }
        if $ch eq '(' { $d++ }
        elsif $ch eq ')' {
            $d--;
            if $d == 0 { $close = $j; last }
        }
        $j++;
    }
    return '()' unless $close >= 0;
    my Str $s = $head.substr($lp, $close - $lp + 1).subst(/\s+/, ' ', :g).trim;
    return $s.substr(0, 120) if $s.chars > 120;
    $s;
}

method warm-symbol-cache(--> Nil) {
    self!collect-core-syms;
    self!collect-use-syms;
    Nil
}

method symbol-generation(--> Int) { $!sym-gen }

# 引擎 `symbols` 请求的应答：返回 %(gen, items)。items 为 Hash 列表
# （name / kind<sub|type> / sig / source / sigs），顺序稳定，指纹不变则 gen 不变。
# 1.45.0 / ADR-0100（V-452）：items 新增 `sigs` 字符串列表字段（多重载给全部候选签名，
# 单签名给单元素列表，type 给空列表）；`sig` 仍是首候选原值，协议版本仍为 v2。
method prompt-defined(--> Bool) { self.prompt.defined }

method symbol-snapshot(--> Hash) {
    self!collect-core-syms;
    self!collect-use-syms;
    # 1.52.0 / ADR-0106：未脏且已有缓存时零重建直接返回。
    if !$!sym-dirty && $!sym-cache.defined {
        my %c = $!sym-cache.Hash;
        return %( gen => $!sym-gen, items => (%c<items> // ()).List );
    }
    my %m;
    for CORE-SUB-NAMES -> $n {
        my Str $cs = (%!sym-core-sig{$n} // '').Str;
        my @ls = (%!sym-core-sigs{$n} // []).List.grep({ $_.defined && $_.Str.chars }).map(*.Str).List;
        @ls = ($cs,).List if !@ls.elems && $cs.chars;
        %m{$n} = %( name => $n, kind => 'sub',
                    sig => $cs, sigs => @ls.List, source => 'core' );
    }
    for %!use-sym-sig.keys.sort -> $n {
        my Str $us = (%!use-sym-sig{$n} // '').Str;
        my @ls = (%!use-sym-sigs{$n} // []).List.grep({ $_.defined && $_.Str.chars }).map(*.Str).List;
        @ls = ($us,).List if !@ls.elems && $us.chars;
        %m{$n} = %( name => $n, kind => 'sub',
                    sig => $us, sigs => @ls.List, source => 'use' );
    }
    for @.decls -> $d {
        my Str $k = ($d<key> // '').Str;
        my Str $n = ($d<name> // '').Str;
        next unless $n.chars;
        if $k.starts-with('sub:') {
            my Str $sg = self!decl-sub-sig(($d<src> // '').Str);
            %m{$n} = %( name => $n, kind => 'sub', sig => $sg,
                        sigs => ($sg.chars ?? ($sg,).List !! ().List), source => 'user' );
        }
        elsif $k ~~ /^ [ class | role | grammar | subset | enum ] ':' / {
            %m{$n} = %( name => $n, kind => 'type', sig => '', sigs => ().List, source => 'user' );
        }
    }
    my @names = %m.keys.sort.List;
    my @items = @names.map({ %m{$_} }).List;
    my Str $fp = @names.map({
        $_ ~ ':' ~ %m{$_}<kind> ~ ':' ~ %m{$_}<sig> ~ ':' ~ %m{$_}<sigs>.join("\x1e")
    }).join("\n");
    if $fp ne $!sym-fp {
        $!sym-fp = $fp;
        $!sym-gen++;
    }
    $!sym-dirty = False;
    $!sym-cache = %( items => @items.List );
    %( gen => $!sym-gen, items => @items );
}

# 1.42.0 / ADR-0097 / V-442：行尾未敲完的标识符是否是某已知名字的严格前缀。
# 只读内存名字池（CORE 静态名单 + 已收集 use 导出 + @.decls 声明 + Shell 命令名），
# 零 EVAL、零 IO、不触发内省；一百余个名字比 starts-with 为微秒级。
method !prefix-of-known(Str $w --> Bool) {
    return False unless $w.chars;
    my Str $c0 = $w.substr(0, 1);
    for CORE-SUB-NAMES -> $n {
        return True if $n.substr(0, 1) eq $c0 && $n.chars > $w.chars && $n.starts-with($w);
    }
    for %!use-sym-sig.keys -> $n {
        return True if $n.substr(0, 1) eq $c0 && $n.chars > $w.chars && $n.starts-with($w);
    }
    for @.decls -> $d {
        my Str $n = ($d<name> // '').Str;
        return True if $n.chars > $w.chars && $n.starts-with($w);
    }
    if $!shell.defined {
        for $!shell.command-names.List -> $s {
            return True if $s.substr(0, 1) eq $c0 && $s.chars > $w.chars && $s.starts-with($w);
        }
    }
    False
}

method error-marks(Str $line --> List) {
    require Rakuish::REPL::Highlight;
    Rakuish::REPL::Highlight::error-marks($line,
        known-command => sub (Str $w --> Bool) {
        return True if $!shell.defined && $!shell.usage($w).chars;
        return True if $!commands.defined && $!commands.has($w);
        return True if self!known-name($w);
        so self!path-names(){$w.lc}:exists;
    },
        prefix-of-known => sub (Str $w --> Bool) { self!prefix-of-known($w) },
        path-exists => sub (Str $w --> Bool) {
        my Str $p = $w;
        if $p.starts-with('~') && $*HOME.defined {
            $p = $*HOME.Str ~ $p.substr(1);
        }
        # 1.41.0 / ADR-0096：1.5 s 短 TTL（对齐 V-436 目录缓存口径），避免光标
        # 来回改动时同一路径反复 stat（Windows 单次 stat ~6 ms）。键含进程 cwd，
        # 上限 512 条防长会话膨胀。
        my Str $key = $*CWD.Str ~ "\x0" ~ $p;
        my $now = now;
        if %!path-exist-cache{$key}:exists {
            my %hit = %!path-exist-cache{$key};
            return %hit<e> if ($now - %hit<at>) < 1.5e0;
        }
        %!path-exist-cache = %() if %!path-exist-cache.elems >= 512;
        my Bool $e = False;
        { CATCH { default { $e = False } }; my $v = $p.IO.e; $e = $v.defined && $v.so }
        %!path-exist-cache{$key} = %( e => $e, at => $now );
        $e;
    });
}

# ── 快捷键：纯交互动作不占文本命令 ────────────────────────────────────
# 0.75.0 订正：这里只列**真正绑定**的键。曾有 `Ctrl-X Ctrl-E / edit-request`
# 值 API，但 Keymap 从未绑定、入口也不消费；补实现又会撞上 V-125 的
# 「快捷键禁止读写文件、启动进程」的限制已随 Agent 线一并删除（ADR-0019）。
method key-bindings(--> Hash) {
    {
        'Up'          => '历史上一格',
        'Down'        => '历史下一格',
        'Ctrl-R'      => '循环历史检索（首按以当前行为查询串，连按走向更旧的匹配）',
        'Ctrl-X'      => '符号输入模式（∈ ∉ ∪ ⊆ 😄；输入名字后 Enter 插入，Esc 取消）',
        'CursorRight' => '接受灰字建议（无建议时右移一格）',
        'Ctrl-F'      => '同 CursorRight',
        'ShiftTab'    => '列出补全候选（分栏菜单）',
        'Ctrl-C'      => '中断当前输入 / 清空续行缓冲（不退出）',
        'Ctrl-D'      => '退出会话（EOF）',
        'Tab'         => '补全（命令名 / 选项 / 路径 / SQL 上下文）',
    }
}

method handle-key(Str $key, Str :$query = '', Int :$at --> Result) {
    given $key {
        when 'Ctrl-C' {
            $!interrupt-requested = True;
            @!pending = ();
            set-continuation('');
            Result.new(:ok, :op<key>, :value<interrupted>)
        }
        when 'Ctrl-D' {
            $!exit-requested = True;
            $!exit-code = 0;
            Result.new(:ok, :op<key>, :value<exit>)
        }
        when 'Ctrl-R' {
            my @hits = @!history.grep({ .contains($query) });
            Result.new(:ok, :op<key>, :value(@hits.List))
        }
        when 'Up' | 'Down' {
            my $i = $at.defined ?? $at !! @!history.elems - 1;
            $i = $i - 1 if $key eq 'Up';
            $i = $i + 1 if $key eq 'Down';
            $i = 0 if $i < 0;
            $i = @!history.elems - 1 if $i >= @!history.elems;
            Result.new(:ok, :op<key>,
                       :value(@!history.elems ?? @!history[$i] !! ''))
        }
        default {
            Result.new(:!ok, :code(1), :op<key>,
                       :err("未绑定按键: $key"))
        }
    }
}
