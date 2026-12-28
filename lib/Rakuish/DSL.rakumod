unit module Rakuish::DSL;

# Rakuish::DSL —— 给 REPL 与脚本用的短命令（ADR-0001 §2.3 / 设计 §5）。
#
# 这些是**普通 Raku sub**，不是 magic、不是 bash 内建：
#   · 返回值是真值（IO::Path / Stat / Result / List），可赋值、可 .grep/.map、
#     可 && 短路、可写进脚本，不需要解析文本行；
#   · 扩展方式就是 Raku 本身：写个 sub、use 一个模块，无需改任何 given 分支
#     或 help 表（文件末尾的 `recent` 就是一个示范）；
#   · 全部委托给会话级 Sys，不直接碰文件 / 进程，root 校验与审计不会漏。
#
# REPL 里还可以直接写 `sys.read(...)` / `repl.history`：由 V3 REPL 在 EVAL
# 上下文注入 `my \sys` / `my \repl` 无 sigil 绑定（实测 EVAL 可见）。

use Rakuish::Sys;
use Rakuish::Result;
use Rakuish::Command;
use JSON::Fast;
# 1.33.2 / Phase 2 Batch 2：REPL::Shell / Display / Chart / Search / Data::* /
# Data::Engine::* 不在编译期 use/need —— 只在对应导出 sub 的方法内 require
# （同方法作用域）或 ::("类名") 动态查类。`-e` 的 EVAL prelude 只加载 DSL 本身，
# 不再为 Chart×7 + Data×11 + Search 子图买单。
# 注意：类型标注（返回值 / ~~ 判定里的类名）也随之下沉 —— 标注改 Any，
# 类型判定改 ::("全名")（require 在同一方法内）。

my $SESSION;
my $REGISTRY;

# 由 V3 REPL 的 Session 在构造时调用；脚本可自行 bind-session($sys)。
our sub bind-session(Rakuish::Sys $s --> Rakuish::Sys) is export {
    $SESSION = $s;
    $s
}

our sub session(--> Rakuish::Sys) is export {
    # Session 求值时会绑定动态 $*RAKUISH-SYS；脚本/裸用时回退到 bind-session。
    my $s = $*RAKUISH-SYS // $SESSION;
    return $s if $s.defined;
    # 1.3.0：`raku -M Rakuish::DSL::Script 脚本` 没有 Session 绑定。给一个以当前
    # 目录为 cwd / root 的默认 Sys，短命令（pwd / read / open-data …）才能
    # 直接用；要别的 root 仍然可以显式 bind-session($sys)。
    $SESSION = Rakuish::Sys.new;
}

our sub commands(--> CommandRegistry) is export {
    # 0.132.0 / §4.6：REPL 求值时注入会话 registry（Session 里的
    # `$*RAKUISH-COMMANDS`），插件注册的命令因此也进 help()；纯脚本没有
    # 注入时回退到模块级默认表。
    my $reg = $*RAKUISH-COMMANDS;
    return $reg if $reg.defined;
    $REGISTRY //= default-registry()
}

# 0.132.0 / §4.6：help() 与文本 `help` 共用 Shell 的 COMMAND-GROUPS ——
# 以前 help() 只出注册表里的 13 条，文本 `help` 出 60+ 条，是两套影子 API。
our sub help(Bool :$api = False --> List) is export {
    require Rakuish::REPL::Shell;
    my $shell-cls = ::("Rakuish::REPL::Shell");
    my $reg = commands();
    my %groups = $shell-cls.command-groups;
    my @names = $api
        ?? %groups<api>.List
        !! (|%groups<shell>, |%groups<session>, |%groups<api>).List;
    # 会话 registry 里额外注册的（插件 / 用户命令）也要出现。
    @names = (|@names, |$reg.names.grep({ !($_ (elem) @names) })).List
        unless $api;
    my @specs;
    for @names -> $n {
        my $c = $reg.get($n);
        if $c.defined {
            @specs.push($c.spec);
            next;
        }
        @specs.push(CommandSpec.new(
            :name($n),
            :summary($shell-cls.command-summary($n)),
        ));
    }
    @specs.List;
}

# ── 文件 / 目录 ──────────────────────────────────────────────────────
our sub ls(|c)     is export { session().ls(|c) }
our sub ls-table(|c) is export { session().ls-table(|c) }
# 1.29.0：`read('a.txt:5:3')` 定位读 —— Str 参数先按定位规格解析
# （Rakuish::Search::split-loc，与 REPL 命令层 `read a.txt:5:3` 同一语法），
# 命中 → snippet 矩形切片；未命中（普通路径）→ 回退整份读。这样
# `read('a.txt:12')` 与 `read(seek(...))` 走同一个 snippet 核心。
# 注意：这里**不**保留 `(|c)` capture 兜底 —— 与 `(Str, *@rest, *%opts)`
# 同时存在会让 `read('a.txt')` 分派歧义（实测 2026.12）；全部调用形态
# 都由 Str / @paths / Result 三个具体分派覆盖。
multi sub read(Str $s, *@rest, *%opts) is export {
    require Rakuish::Search;
    my $loc = Rakuish::Search::split-loc(session(), $s);
    if $loc.elems {
        my ($fp, $from, $to, $cf, $ct) = $loc;
        my Str $enc = (%opts<enc> // 'utf-8').Str;
        my Int $ctx = (%opts<context> // 5).Int;
        my %o = :enc($enc), :context($ctx);
        %o<col-from> = $cf if $cf > 0;
        %o<col-to>   = $ct if $ct > 0;
        return Rakuish::Search::snippet($fp, $from, $to, |%o);
    }
    session().read($s, |@rest, |%opts);
}
our sub cat(|c)    is export { session().read(|c) }
our sub echo(*@args) is export { @args.join(' ') }

# 1.27.0：`seek(...) ==> read()` —— 把 seek 命中行展开成带行号的上下文片段
# （每个命中行 ±$context 行）。走 DSL 多分派而不是 Result 方法，避免
# Result → Search → Result 模块循环（砍 Result.read 的同一个原因）。
# `==>` 是 Raku 原生链式运算符：`seek(...) ==> read()` ≡ `read(seek(...))`。
multi sub read(Rakuish::Result::Result $r,
               Int :$context = 5,
               Str :$enc = 'utf-8' --> Str) is export {
    require Rakuish::Search;
    my Str $text = '';
    my Str $last-path = '';
    for $r.value.List -> %h {
        my Str $rel = (%h<path> // '').Str;
        my Int $line = (%h<line> // 0).Int;
        next unless $rel.chars && $line > 0;
        my $p = try { session().resolve($rel) };
        next unless $p.defined && $p.f;
        if $rel ne $last-path {
            $text ~= "\n== {$rel} ==\n" if $text.chars;
            $last-path = $rel;
        }
        my $snip = try { Rakuish::Search::snippet($p, $line, $line, :context($context), :enc($enc)) };
        $text ~= $snip ~ "\n" if $snip.defined;
    }
    return $text.trim-trailing;
}

# 1.27.0：`ls(...) ==> read()` / `grep(...) ==> read()` —— 读路径列表
# （IO::Path / Str），逐文件拼接内容。配合 Raku 内置 grep / head / tail
# 可先筛选再读：`ls(".") ==> read()`、
# `ls(".").grep({ $_.basename ~~ /txt/ }) ==> read()`、`ls(".").head(2) ==> read()`。
# 注意：grep 的 WhateverCode 星号形式 `*.basename` 在 REPL EVAL 会被当成字符串，
# 必须用显式块。
multi sub read(@paths --> Str) is export {
    my $sys = session();
    my Str $text = '';
    my Str $last = '';
    for @paths -> $p {
        my $resolved = try { $sys.resolve($p.Str) };
        next unless $resolved.defined && $resolved.f;
        my Str $rel = $resolved.relative($sys.cwd).Str.subst('\\', '/', :g);
        if $rel ne $last {
            $text ~= "\n== {$rel} ==\n" if $text.chars;
            $last = $rel;
        }
        my $v = try { $sys.read($resolved) };
        $text ~= $v.Str if $v.defined;
    }
    return $text.trim-trailing;
}

# `use Rakuish::Search` 的导出不会自动 re-export 给 REPL EVAL，这里显式
# 转发 `seek`（1.27.0）：`seek(path, %过滤器)` 返回 Result，是 ==> read 链的入口。
# 复刻命令版的路径语义：root 按会话 cwd 解析（`.`=会话目录），root≠cwd 时
# 结果 path 重算为相对会话 cwd，read(Result) 才能按同一基准定位。
our sub seek(
    IO::Path(Str) $root,
    %spec,
    Str :$engine = '',
    --> Rakuish::Result::Result
) is export {
    require Rakuish::Search;
    my $sys = session();
    # resolve 必须收 Str：IO::Path 对象已绑定进程 cwd（IO::Path(".").absolute
    # 基于 $*CWD），直接传会绕开会话 cwd。命令版就是这么收 Str 的。
    my $p = try { $sys.resolve($root.Str) } // $sys.cwd.IO;
    my $orig = Rakuish::Search::seek($p, %spec, :$engine);
    my $cwd = $sys.cwd;
    my @rows = $orig.value.List;
    # root≠cwd 时重算 path 为相对会话 cwd（1.27.0 起复刻命令版路径语义；
    # root==cwd 时 path 本就相对 cwd，无需重算）。
    unless ~$p eq ~$cwd {
        # 1.29.1：单文件 root 时 search() 门面已把 root 转成父目录 + name
        # 过滤，rg/内置引擎返回的 rel 相对**父目录**；这里必须以 $p.parent
        # 为基准 add，否则叠成 `test.log/test.log`。
        my IO::Path $base = $p.f ?? ($p.parent // $p) !! $p;
        @rows = @rows.map(-> %h {
            my Str $rel = (%h<path> // '').Str;
            if $rel.chars {
                my $abs = $base.add($rel);
                my $r2 = try { $abs.relative($cwd).IO };
                my Str $shown = ($r2.defined && !$r2.is-absolute) ?? $r2.Str !! $abs.Str;
                my %n = %h;
                %n<path> = $shown.subst('\\', '/', :g);
                %n;
            }
            else { %h }
        }).List;
    }
    # 1.29.0：补 out（path:line:text 紧凑文本，与命令行 `seek` 同构）——
    # 之前只给 value，DSL seek 在 REPL 里显示成 value 键值展开而不是一行命中。
    my Str $out = @rows.map(-> %r {
        (%r<line> // 0).Int > 0
            ?? "{(%r<path> // '').Str}:{(%r<line> // 0).Int}:{(%r<text> // '').Str}"
            !! (%r<path> // '').Str
    }).join("\n");
    Rakuish::Result::Result.new(:ok, :op<seek>, :out($out), :value(@rows));
}

our sub open-data($path, Bool :$raw = False,
                  Bool :$allow-external = False,
                  Bool :$allow-network = False,
                  Int :$max-bytes,
                  Int :$timeout-ms,
                  :%headers = {},
                  Str :$net-tmp,
                  :%csv-options = {}) is export {
    require Rakuish::Data;
    Rakuish::Data::open-data(session(), $path.Str, :$raw,
                             :$allow-external, :$allow-network,
                             :$max-bytes, :$timeout-ms, :%headers,
                             :$net-tmp, :%csv-options);
}

# 0.91.0 / ADR-0026：结构化管道的入口。传入什么就按什么取记录：
#   · Str / IO::Path → 文本解析（:format 决定 lines / csv / tsv / json / jsonl / pattern）
#   · Result（`!` 的输出）→ 按行
#   · Table / Cursor / Positional / Hash → 直接展开成记录流
# 其余的格式选项只对文本有意义；对值传了就是调用方写错了，直接忽略会掩盖 bug，
# 所以这里只在文本分支接受它们。
our sub stream($x, Str :$format = '', Regex :$pattern, :@names,
               Bool :$allow-network = False,
               Int :$max-bytes,
               Int :$timeout-ms,
               :%headers = {},
               :%csv-options = {} --> Any) is export {
    require Rakuish::Data::Net;
    require Rakuish::Data::Stream;
    # 1.15.0：http(s) URL 先下载到 root 下的临时文件。Stream.from(IO::Path)
    # 是即时 slurp，所以这里 LEAVE 删除临时文件不影响已读入内存的记录。
    if $x ~~ Str && Rakuish::Data::Net::url-like($x) {
        my Str $tmp = Rakuish::Data::Net::fetch(session(), $x,
            :$allow-network, :$max-bytes, :$timeout-ms, :%headers);
        LEAVE { try { session().rm($tmp) } }
        return ::("Rakuish::Data::Stream").from($tmp.IO, :$format, :$pattern,
                                          :@names, :%csv-options);
    }
    if $x ~~ Str | IO::Path {
        return ::("Rakuish::Data::Stream").from($x, :$format, :$pattern,
                                          :@names, :%csv-options);
    }
    # 1.14.0：Duckula::Frame 按 limit/offset 分批下推，不整表物化。
    require Rakuish::Data::Duck;
    return ::("Rakuish::Data::Stream").from-frame($x)
        if Rakuish::Data::Duck::frame-value($x);
    ::("Rakuish::Data::Stream").from($x);
}
our sub save-data($path, $value, Bool :$pretty = True,
                  Bool :$allow-external = False,
                  Int :$batch-size,
                  :%csv-options = {}) is export {
    require Rakuish::Data;
    Rakuish::Data::save-data(session(), $path.Str, $value, :$pretty,
                             :$allow-external, :$batch-size, :%csv-options);
}

# 1.14.0 的统一「消费值 → Table」入口，DSL 侧同样按需 require Data，
# 脚本/REPL 里可直接 `to-table($df)`，无需先手动加载 Rakuish::Data。
our sub to-table($x) is export {
    require Rakuish::Data;
    Rakuish::Data::to-table($x);
}

# 0.120.0 / V-315：SQL 的短命令形态。
#   sql($t, 'select ... from t')             单表（表名默认 t）
#   sql({ a => $t1, b => $t2 }, 'select ...') 多表，键就是 SQL 里的表名
# 底层都是 Rakuish::Data::Duck：Table → 临时 Arrow IPC → Duckula → Table。
# 用 require 而不是 use：Duckula 是可选依赖，没装时不该在加载 DSL 时就炸。
# 不叫 `query`：`query(sql => '...')` 这种具名参数形态在引擎侧已有约定，
# 抢这个名字会把「少传一个参数」变成看不懂的错误。
our sub sql($source, Str $query, Str :$name = 't') is export {
    require Rakuish::Data::Duck;
    require Rakuish::Data::Table;
    if $source ~~ ::("Rakuish::Data::Table") {
        return Rakuish::Data::Duck::table-sql($source, $query, :$name);
    }
    if $source ~~ Associative {
        return Rakuish::Data::Duck::query($source.Hash, $query);
    }
    X::Rakuish::Data.new(
        :detail('sql 的第一个参数要是 Table，或 名字 => Table 的 Hash')
    ).throw;
}

# 0.69 / ADR-0006 §3：describe 是值 API —— Table 走纯值摘要，表名走会话
# Engine 的元数据摘要；两者都返回 Table，可继续组合。脚本里没有 REPL 会话时
# 表名形态明确报错，不静默返回空表。
our sub describe($value, Int :$sample = 3) is export {
    require Rakuish::Data::Table;
    return $value.describe(:$sample) if $value ~~ ::("Rakuish::Data::Table");
    # 1.14.0：Duckula::Frame 走 SQL 聚合，不为大表逐值搬回 Raku。
    require Rakuish::Data::Duck;
    return Rakuish::Data::Duck::frame-describe($value, :$sample)
        if Rakuish::Data::Duck::frame-value($value);
    if $value ~~ Str {
        my $sess = try { $*RAKUISH-SESSION };
        my $engine = $sess.defined ?? (try { $sess.engine }) !! Nil;
        X::Rakuish::Unsupported.new(
            :detail('describe 表名需要先在 REPL 里 open-db(...) 注册会话 Engine')
        ).throw unless $engine.defined;
        return $engine.describe($value.Str, :$sample);
    }
    X::Rakuish::Unsupported.new(
        :detail('describe 只接受 Table / Duckula Frame 值，或已注册 Engine 的表名')
    ).throw;
}

# 1.8.0 / V-401：内存值 → 图表。与 Shell `chart 文件.csv` 共用 chart-run：
#   chart($t)                                        Table
#   chart([{name => 'a', n => 3}, ...])              行数组
#   chart({ a => [1, 2], b => [3, 4] })              列式 Hash（等长）
#   chart({ apple => 3, pear => 5 })                 单层 Hash（键当分类）
#   chart([3, 5, 4])                                 纯数值序列（x = 行号）
# x / y 都可省略：y 取第一个数值列（脏数据退化为含数值列），x 取第一个
# 非数值列，否则行号；scatter 省略 x 时优先找第二个数值列。返回 HTML 路径。
# 注意：REPL 里 `chart $t` 无括号会被 Shell 当成文件名，请写 `chart($t)`。
our sub chart($data, Str :$type = 'bar', Str :$x = '', Str :$y = '',
              Str :$title = '', Str :$out = '', Bool :$no-open = False,
              Int :$bins = 0, Int :$limit = 0, Bool :$text = False,
              Str :$to = 'auto', Str :$backend = 'auto' --> Str) is export {
    require Rakuish::Chart;
    # 1.9.0 / V-402：:text 直接把 ASCII 图作为字符串返回，不落盘、不开浏览器。
    if $text {
        my %t = Rakuish::Chart::chart-text-run($data,
            :$type, :$x, :$y, :$title, :$limit);
        X::Rakuish::Data.new(:detail(%t<error>)).throw unless %t<ok>;
        return %t<text>.Str;
    }
    # 1.10.0 / V-403：:to / :backend 直接透传；文本后端返回图本身。
    my %r = Rakuish::Chart::chart-run(session(), $data,
        :$type, :$x, :$y, :$title, :$out, :open(!$no-open),
        :$bins, :$limit, :$to, :$backend);
    X::Rakuish::Data.new(:detail(%r<error>)).throw unless %r<ok>;
    warn "图表已生成，但浏览器启动失败：{%r<open-error>}"
        if %r<open-error>.chars;
    return %r<text>.Str if (%r<text> // '').chars;
    %r<path>.Str;
}

our sub open-db($path = ':memory:', Str :$engine = 'duckdb',
                Bool :$read-only = True, Bool :$safe = True) is export {
    require Rakuish::Data::Engine::SQLite;
    require Rakuish::Data::Engine::DuckDB;
    my Str $p = $path eq ':memory:'
        ?? ':memory:'
        !! session().resolve($path.Str).Str;
    my $e;
    given $engine.lc {
        when 'sqlite' {
            $e = ::("Rakuish::Data::Engine::SQLite").new(:path($p), :$read-only, :$safe);
        }
        when 'duckdb' {
            $e = ::("Rakuish::Data::Engine::DuckDB").new(:path($p), :$read-only, :$safe);
        }
        default {
            X::Rakuish::Unsupported.new(
                :detail("未知数据引擎: {$engine}（可选 duckdb / sqlite）")
            ).throw;
        }
    }
    # 注册为当前会话 Engine，供 SQL 上下文补全读取 tables()/schema() 元数据
    # （ADR-0005 §3）。脚本 / 非 REPL 场景没有这个动态变量，try 安静跳过。
    try { $*RAKUISH-SESSION.set-engine($e) };
    $e
}
our sub peach(@items, &code, Int :$degree = 4) is export {
    @items.hyper(:degree(($degree max 1)), :batch(1)).map(&code).List;
}

our sub write(|c)  is export { session().write(|c) }
our sub append(|c) is export { session().append(|c) }
# 0.105.0：with-lock(路径, { ... }) —— 劝告锁，异常/正常都自动解锁
our sub with-lock(|c) is export { session().with-lock(|c) }
our sub stat(|c)   is export { session().stat(|c) }
our sub rm(|c)     is export { session().rm(|c) }
our sub cp(|c)     is export { session().cp(|c) }
our sub mv(|c)     is export { session().mv(|c) }
our sub mkdir(|c)  is export { session().mkdir(|c) }
our sub glob(|c)   is export { session().glob(|c) }

# ── 进程（argv-only）─────────────────────────────────────────────────
our sub exec(|c)   is export { session().exec(|c) }
# 0.70 / ADR-0007：显式 TTY 直通，用于嵌套 REPL / 编辑器。
our sub tty-exec(|c) is export { session().tty-exec(|c) }
# PTY 捕获：子进程看到终端，调用方拿回输出；与 tty-exec 的“直通”不同。
our sub pty-exec(|c) is export { session().pty-exec(|c) }

# 0.96.0 / ADR-0031：TTY 后台作业（POSIX-only）。不是 shell 语法，是普通
# Raku 函数 —— 不碰 V-901。与上面的 spawn()/jobs()（捕获式后台）分工：
# bg-exec 起真终端作业并立即返回 job id，fg/bg 切换，bg-jobs 列表。
# 引擎里这些函数经 Sys.job-dispatch 转到持有终端的父进程。
our sub bg-exec(|c) is export { session().job-op('bg-exec', |c) }
our sub fg(|c)      is export { session().job-op('fg', |c) }
our sub bg(|c)      is export { session().job-op('bg', |c) }
our sub bg-jobs(|c) is export { session().job-op('bg-jobs', |c) }

# ── shell 文本 → 结构化值：给 `==>` / 方法链用的桥 ───────────────────
our sub cmd-result(Str $line) is export {
    my $repl = $*RAKUISH-SESSION;
    X::Rakuish::Unsupported.new(
        :detail('cmd 只在 Rakuish REPL/绑定了 REPL Session 的脚本里可用')
    ).throw unless $repl.defined;
    $repl.eval-line($line);
}

our sub cmd(Str $line) is export {
    my $r = cmd-result($line);
    X::Rakuish::CommandFailed.new(
        :result($r), :detail("cmd 失败: {$r.err.chomp}")
    ).throw unless $r.ok;
    $r.value;
}

# ── 会话状态 ─────────────────────────────────────────────────────────
our sub cd(|c)          is export { session().cd(|c) }
our sub pwd(--> Str)    is export { session().cwd.Str.subst(:g, '\\', '/') }
our sub cwd(--> IO::Path) is export { session().cwd }
our sub resolve(|c)     is export { session().resolve(|c) }
our sub env(--> Hash)   is export { session().env }
our sub get-env($k)     is export { session().get-env($k) }
our sub set-env($k, $v) is export { session().set-env($k, $v) }
our sub unset-env($k)   is export { session().unset-env($k) }
our sub try-op($op, &b) is export { session().try-op($op, &b) }

# ── 计时：%time 的 Raku 原生替代（普通 sub，返回可组合的 Result）──────
# 不是 magic、不是文本命令：返回值和耗时都是结构化值，能被赋值 / .grep /
# .<mean> / 写进脚本。timed 保留原语义，:repeat(N) 连跑 N 次取总耗时。
our sub timed(&body, Int :$repeat = 1 --> Result) is export {
    my Int $n = $repeat max 1;
    my Instant $t0 = now;
    my $v;
    $v = body() for ^$n;
    Result.new(:ok, :value($v), :op<timed>, :elapsed(now - $t0))
}

# bench 逐次计时，给 min / mean / max；value 是 Hash，可继续 .<mean>。
our sub bench(&body, Int :$repeat = 5 --> Result) is export {
    my Int $n = $repeat max 1;
    my Instant $t0 = now;
    my @secs;
    my $v;
    for ^$n {
        my Instant $s = now;
        $v = body();
        @secs.push((now - $s).Num);
    }
    my $total = (now - $t0).Num;
    my %stat = repeat => $n,
               min    => @secs.min,
               max    => @secs.max,
               mean   => (@secs.sum / @secs.elems),
               total  => $total,
               value  => $v;
    my Str $text = sprintf(
        '%d 次 · min %.2f ms · mean %.2f ms · max %.2f ms · 总 %.2f ms',
        $n, @secs.min * 1000, (@secs.sum / @secs.elems) * 1000,
        @secs.max * 1000, $total * 1000);
    Result.new(:ok, :value(%stat), :op<bench>, :out($text),
               :elapsed(Duration.new($total)))
}

# ── 示范：用户自己加一个「常用命令」────────────────────────────────
# 这正是「内建 / magic 更方便」的正确形态：一个普通 sub，返回 List[IO::Path]，
# 可被 .map / .grep / 赋值 / 写进脚本，无需注册到任何命令表。
# modified 取不到时如实跳过（Windows 上可能不可靠，不编造 1970 假时间）。
our sub recent(
    Int $days = 7,
    Str $ext = 'md',
    :$path = '.',
    --> List
) is export {
    my $sys = session();
    my @files = $sys.ls($path, :recursive).grep({ .f && .extension eq $ext });

    # Windows 上 IO::Path.modified 可能返回不可靠的 Instant（实测开发期拿到
    # Instant.from-posix(-8.2)，约 1969 年，ADR §3 已记录）。如实降级：时间源
    # 不可信时返回全量匹配，不编造时间，也不假装「最近」真的算过。
    my $y2k = Instant.from-posix(946684800);
    my @hits;
    for @files -> $f {
        my $m = try { $sys.stat($f).modified };
        return @files.List unless $m.defined && $m >= $y2k;
        @hits.push($f) if (now - $m) < $days * 86400;
    }
    @hits.List
}

# ── 显示协议：display() 与三个包装类型（0.124.0 / ADR-0048 P1）──────
# 这是 IPython `display()` / `HTML` / `Markdown` / `JSON-Wrap` 的 Raku 对应物。
# 协议本身在 Rakuish::Display：值实现 `method to-mime(--> Hash)` 即可自渲染，
# 优先级高于内置类型分派。这里只提供入口与最常用的三个包装。
#
# 命名注记（1.48.2）：JSON 包装类叫 `JSON-Wrap` 而不叫 `JSON` —— 全大写的
# `JSON` 会与 Raku 编译器加载 `JSON::Fast` 时创建的中间包名（`JSON`）撞车，
# 导致 `use Rakuish::DSL` 在冷编译/预编译失效时编译失败
# （`Cannot import symbol 'JSON' … already exists in this lexical scope`）。

# HTML 的终端降级：去标签 + 解实体 + 压空白（够读，不假装是渲染）。
my sub strip-html-tags(Str $s --> Str) {
    my Str $t = $s;
    $t = $t.subst(:g, /'<script' .*? '<\/script>'/, ' ', :i);
    $t = $t.subst(:g, /'<style'  .*? '<\/style>'/, ' ', :i);
    $t = $t.subst(:g, /'<' <-[>]>* '>'/, ' ');
    $t = $t.subst(:g, /'&nbsp;'/, ' ');
    $t = $t.subst(:g, /'&lt;'/, '<');
    $t = $t.subst(:g, /'&gt;'/, '>');
    $t = $t.subst(:g, /'&amp;'/, '&');
    $t = $t.subst(:g, /\s+/, ' ').trim;
    $t
}

our class HTML is export {
    has Str $.text is required;
    multi method new(Str $text) { self.bless(:$text) }
    method Str(--> Str)        { strip-html-tags($!text) }
    method gist(--> Str)       { self.Str }
    method to-mime(--> Hash)   { %('text/html' => $!text, 'text/plain' => self.Str) }
}

our class Markdown is export {
    has Str $.text is required;
    multi method new(Str $text) { self.bless(:$text) }
    method Str(--> Str)        { $!text }
    method gist(--> Str)       { $!text }
    method to-mime(--> Hash)   { %('text/markdown' => $!text, 'text/plain' => $!text) }
}

our class JSON-Wrap is export {
    has Mu $.value is required;
    multi method new($value)   { self.bless(:$value) }
    method Str(--> Str)        { to-json($!value, :pretty) }
    method gist(--> Str)       { self.Str }
    method to-mime(--> Hash)   {
        %('application/json' => to-json($!value, :!pretty),
          'text/plain'       => to-json($!value, :pretty))
    }
}

# ── 0.132.0 / ADR-0048 P1.1 收尾：富媒体薄包装 ──────────────────────
# 评审 P1.1 说"FORMATS 扩到 svg/png/latex/js"，HTML/Markdown/Json 在 0.124.0
# 已有，这四个是收尾。与前三个保持同一形状：带 .to-mime + text/plain 降级，
# 终端里能看懂但不假装渲染；notebook 直接拿 MIME 档用。

our class SVG is export {
    has Str $.text is required;
    multi method new(Str $text) { self.bless(:$text) }
    method Str(--> Str)        { $!text }
    method gist(--> Str)       { "<svg>（{$!text.chars} 字节，用 HTML 前端渲染）" }
    method to-mime(--> Hash)   { %('image/svg+xml' => $!text, 'text/plain' => self.gist) }
}

# PNG：接收**已编码的 base64 字符串**。zef install Base64 后用户可
# `PNG(encode-base64($buf))`；不在这里硬拉新依赖 —— 薄包装不该引入安装链。
our class PNG is export {
    has Str $.base64 is required;
    multi method new(Str $base64) { self.bless(:$base64) }
    method Str(--> Str)          { "<png image, {$!base64.chars} base64 chars>" }
    method gist(--> Str)         { self.Str }
    method to-mime(--> Hash)     { %('image/png' => $!base64, 'text/plain' => self.Str) }
}

our class Latex is export {
    has Str $.text is required;
    multi method new(Str $text) { self.bless(:$text) }
    method Str(--> Str)        { $!text }
    method gist(--> Str)       { $!text }
    method to-mime(--> Hash)   { %('text/latex' => $!text, 'text/plain' => $!text) }
}

our class JS is export {
    has Str $.text is required;
    multi method new(Str $text) { self.bless(:$text) }
    method Str(--> Str)        { "<javascript block, {$!text.chars} chars>" }
    method gist(--> Str)       { self.Str }
    method to-mime(--> Hash)   { %('application/javascript' => $!text, 'text/plain' => self.Str) }
}

# `display($v)` 是**语句**，返回哨兵（Session 三处忽略它，不改 `_` / Out[n]）。
# 前端分工：notebook 收集成 display_data；TTY / 管道直接写 stdout。
# `:$id` 为 ADR-0048 P3 的 `update_display_data` 预留，P1 忽略。
our sub display($value, Str :$id = '') is export {
    require Rakuish::Display;
    my $b = Rakuish::Display::bundle-of(
        $value, :meta(%(source => 'display')));
    my $sess = try { $*RAKUISH-SESSION };
    if $sess.defined && $sess.want-display {
        $sess.add-display($b.to-hash(:mime));
    }
    else {
        my Str $t = $b.text;
        $*OUT.say($t) if $t.chars;
    }
    ::("Rakuish::Display::Shown").new;
}
