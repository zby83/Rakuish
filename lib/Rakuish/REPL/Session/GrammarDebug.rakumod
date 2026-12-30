# Rakuish::REPL::Session::GrammarDebug —— grammar / regex 调试入口（1.17.0 / ADR-0082）
#
# 三个顶层命令（不是 debug 的子命令），全部跑在**独立子进程**里：
#
#   gprof   <脚本> [参数...]   Grammar::Profiler::Simple 跑脚本，结束后按
#                              grammar / rule 打印 calls、累计耗时与占比
#   gdebug  <脚本> [参数...]   Grammar::Debugger 交互调试（子进程的 stdin
#                              由本 role 逐行转发）
#   rxdebug <正则> <文本>      用 Grammar::Tracer 跟踪单条正则的匹配过程
#
# 硬边界（docs/DESIGN-DEBUGGER.md §11）：
#   · 不复用单步调试器内核（Protocol / Debug::Session 一行不碰）；
#   · 不碰主进程的求值路径，也不碰 Rakuish::Eval::Server —— 调试期间引擎空闲；
#   · 与 debug 同一判据：引擎 / notebook 模式（input-handler 已注入）直接拒绝，
#     因为那里没有可交互终端，$*OUT 也不是用户能看到的终端；
#   · 输出是纯文本流，不进 Out[n] / history / cell（LEAVE 里 !mark-recorded）。
unit role Rakuish::REPL::Session::GrammarDebug;

use Rakuish::Result;
use Rakuish::Roots;
# 1.33.1 / Phase 2：调试用 Grammar::Runner 按需加载（方法内 require）——
# `-e` 不再为 Debug::Grammar::Runner（及其 Chdir 附加模块）买单。

# 本 role 位于 lib/Rakuish/REPL/Session/ 下：往上四层就是 lib，
# 作为 -I 传给子进程，让从源码目录运行的 rakuish 也能找到 Rakuish::Debug::*。
my sub rakuish-lib(--> Str) {
    Rakuish::Roots::lib-dir($?FILE, 4).absolute.Str;
}

# 可选运行时依赖探测：只查仓库，不加载模块 —— 加载 Grammar::Profiler::Simple
# 会安装它的 EXPORTHOW，没必要在父进程里承担这个副作用。
my sub module-present(Str $name --> Bool) {
    my $cu = try { $*REPO.resolve(CompUnit::DependencySpecification.new(:short-name($name))) };
    $cu.defined;
}

my Str $GPROF-USAGE =
    "用法: gprof <脚本> [参数...]\n"
    ~ "  在独立子进程里用 Grammar::Profiler::Simple 跑脚本，结束后按耗时降序列出\n"
    ~ "  每条规则的 calls、累计耗时与占比（累计值会重复计算嵌套规则）。\n"
    ~ "  需要: zef install Grammar::Profiler::Simple";

my Str $GDEBUG-USAGE =
    "用法: gdebug <脚本> [参数...]\n"
    ~ "  在独立子进程里用 Grammar::Debugger 交互调试 grammar 规则。\n"
    ~ "  回车单步；r 继续；rf 跑到失败；bp add/list/rm 管理规则断点；q 退出。\n"
    ~ "  需要: zef install Grammar::Debugger";

my Str $RXDEBUG-USAGE =
    "用法: rxdebug <正则> <文本>\n"
    ~ "  用 Grammar::Tracer 打印单条正则的匹配过程，最后给出 MATCH / NO MATCH。\n"
    ~ "  正则与文本都用引号包起来；匹配是整段匹配（等价于 ^...\$），不是搜索。\n"
    ~ "  需要: zef install Grammar::Tracer";

method !grammar-refuse(Str $op --> Result) {
    Result.new(:!ok, :code(1), :op($op),
        :err("{$op} 不能在引擎 / notebook 模式里启动：那里没有可交互的终端。\n"
           ~ "  请退出该模式，在普通会话窗口里运行。"));
}

method !grammar-abs(Str $given --> Str) {
    my $p = try { $.sys.resolve($given) };
    $p.defined && $p.f ?? $p.absolute.Str !! Str;
}

method !grammar-runner(Str $op, Str $abs, List $extra, Str :$module!, --> Any) {
    require Rakuish::Debug::Grammar::Runner;
    unless module-present($module) {
        die X::AdHoc.new(:payload(
            "{$op} 需要 {$module}。先安装：\n  zef install {$module}"));
    }
    my $out = $*OUT;
    ::("Rakuish::Debug::Grammar::Runner").new(
        :exe($*EXECUTABLE.Str),
        :args([
            '-I' ~ rakuish-lib(),
            '-M', 'Rakuish::Debug::Grammar::Chdir',
            '-M', $module,
            |($op eq 'gprof' ?? ('-M', 'Rakuish::Debug::Grammar::ProfilerReport') !! ()),
            $abs, |$extra,
        ].flat.List),
        # Proc::Async 的 :cwd 在 Windows 上被忽略，改由 Chdir 在子进程里切。
        :env(%( RAKUISH_DEBUG_CWD => $.sys.cwd.absolute.Str )),
        :on-output(-> Str $chunk { $out.print($chunk); $out.flush }),
    );
}

method cmd-gprof(Str $raw --> Result) {
    my @argv = $.parse.split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'gprof';
    if !@argv.elems || @argv[0] eq '-h' || @argv[0] eq '--help' {
        return Result.new(:ok, :op<gprof>, :out($GPROF-USAGE), :value($GPROF-USAGE));
    }
    return self!grammar-refuse('gprof') if self.input-handler.defined;

    my Str $abs = self!grammar-abs(@argv[0]);
    unless $abs.defined {
        return Result.new(:!ok, :code(1), :op<gprof>, :err("脚本不存在：{@argv[0]}"));
    }

    my $runner;
    LEAVE { try { $runner.stop if $runner.defined }; self!mark-recorded }

    my Int $code = -1;
    my Bool $ran = try {
        $runner = self!grammar-runner('gprof', $abs, @argv.skip(1).List,
            :module<Grammar::Profiler::Simple>);
        $code = $runner.run;
        True;
    };
    if $ran {
        return Result.new(:ok($code == 0), :code($code), :op<gprof>, :value($abs));
    }
    my $ex = $!;
    my Str $msg = $ex.defined ?? ($ex.message // $ex.Str) !! '未知错误';
    Result.new(:!ok, :code(1), :op<gprof>, :err($msg));
}

method cmd-gdebug(Str $raw --> Result) {
    my @argv = $.parse.split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'gdebug';
    if !@argv.elems || @argv[0] eq '-h' || @argv[0] eq '--help' {
        return Result.new(:ok, :op<gdebug>, :out($GDEBUG-USAGE), :value($GDEBUG-USAGE));
    }
    return self!grammar-refuse('gdebug') if self.input-handler.defined;

    my Str $abs = self!grammar-abs(@argv[0]);
    unless $abs.defined {
        return Result.new(:!ok, :code(1), :op<gdebug>, :err("脚本不存在：{@argv[0]}"));
    }

    my $runner;
    LEAVE { try { $runner.stop if $runner.defined }; self!mark-recorded }

    my Int $code = -1;
    my Bool $ran = try {
        $runner = self!grammar-runner('gdebug', $abs, @argv.skip(1).List,
            :module<Grammar::Debugger>);
        $runner.start;
        $*OUT.say('[gdebug] Grammar::Debugger 已就绪：回车单步，q 退出。');
        $*OUT.flush;

        # 交互输入：与 paste / debug 同一个读行源（测试可注入）。
        my $rl = $.read-line;
        my &reader = $rl.defined ?? (-> { $rl() }) !! (-> { $*IN.get });
        loop {
            my $line = reader();
            unless $line.defined {
                $runner.write-line('q');    # EOF：让 debugger 正常收尾
                last;
            }
            my Str $s = $line.Str;
            $runner.write-line($s);
            last if $s.trim eq 'q' || $s.trim eq 'quit' || $runner.finished;
        }
        $runner.close-stdin;
        $code = $runner.wait(:seconds(10));
        True;
    };
    unless $ran {
        my $ex = $!;
        my Str $msg = $ex.defined ?? ($ex.message // $ex.Str) !! '未知错误';
        return Result.new(:!ok, :code(1), :op<gdebug>, :err($msg));
    }
    $*OUT.say("[gdebug] 子进程已退出（exit={$code}）。");
    Result.new(:ok($code == 0), :code($code), :op<gdebug>, :value($abs));
}

method cmd-rxdebug(Str $raw --> Result) {
    my @argv = $.parse.split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'rxdebug';
    if !@argv.elems || @argv[0] eq '-h' || @argv[0] eq '--help' {
        return Result.new(:ok, :op<rxdebug>, :out($RXDEBUG-USAGE), :value($RXDEBUG-USAGE));
    }
    if @argv.elems < 2 {
        return Result.new(:!ok, :code(1), :op<rxdebug>,
            :err("rxdebug 需要两个参数：<正则> <文本>。\n{$RXDEBUG-USAGE}"));
    }
    return self!grammar-refuse('rxdebug') if self.input-handler.defined;
    require Rakuish::Debug::Grammar::Runner;

    unless module-present('Grammar::Tracer') {
        return Result.new(:!ok, :code(1), :op<rxdebug>,
            :err("rxdebug 需要 Grammar::Tracer。先安装：\n  zef install Grammar::Tracer"));
    }

    my Str $pattern = @argv[0];
    my Str $text    = @argv[1];
    my Str $src = [
        'use Grammar::Tracer;',
        'grammar RakuishRxDebug {',
        '    token TOP { ' ~ $pattern ~ ' }',
        '}',
        'my $text = ' ~ $text.raku ~ ';',
        'my $m = RakuishRxDebug.parse($text);',
        'if $m.defined {',
        "    say 'MATCH: ' ~ \$m.Str;",
        '}',
        'else {',
        "    say 'NO MATCH';",
        '}',
    ].join("\n") ~ "\n";

    my $tmp = $*TMPDIR.add("rakuish-rxdebug-{$*PID}-{DateTime.now.posix}-{(^1_000_000).pick}.raku");
    $tmp.spurt($src);

    my $runner;
    LEAVE {
        try { $runner.stop if $runner.defined };
        try { $tmp.unlink if $tmp.e };
        self!mark-recorded;
    }

    # 临时脚本自带 use Grammar::Tracer，不需要再 -M；cwd 由 Chdir 保证。
    my $out = $*OUT;
    my Int $code = -1;
    my Bool $ran = try {
        $runner = ::("Rakuish::Debug::Grammar::Runner").new(
            :exe($*EXECUTABLE.Str),
            :args([ '-I' ~ rakuish-lib(), '-M', 'Rakuish::Debug::Grammar::Chdir',
                    $tmp.absolute.Str ].flat.List),
            :env(%( RAKUISH_DEBUG_CWD => $.sys.cwd.absolute.Str )),
            :on-output(-> Str $chunk { $out.print($chunk); $out.flush }),
        );
        $code = $runner.run;
        True;
    };
    if $ran {
        return Result.new(:ok($code == 0), :code($code), :op<rxdebug>, :value($tmp.Str));
    }
    my $ex = $!;
    my Str $msg = $ex.defined ?? ($ex.message // $ex.Str) !! '未知错误';
    Result.new(:!ok, :code(1), :op<rxdebug>, :err($msg));
}
