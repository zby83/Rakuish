# Rakuish::REPL::Session::Debug —— `debug` 命令入口（1.16.0 / ADR-0081）
#
# 只做三件事：
#   · 判环境：引擎子进程里 stdout 是协议管道、stdin 是 input_request，但父进程
#     持有真终端，所以输出走 chunk 帧、输入走 input-handler（1.23.5 起可用）；
#   · 解析脚本路径，组装 Protocol + 前端（Tui / Plain），跑 Debug::Session；
#   · 收尾（Kill debuggee、不占 Out[n] / history / cell）。
#
# 边界：本 role 不碰求值路径（!eval-line / !eval-raku / Eval::Server）。
# debuggee 是**独立进程**，调试期间的引擎只是空闲。
#
# 空参数保持旧行为：等价 `tb`（回放上一格失败）。这是命令别名层面唯一的
# 变化 —— `debug` 从 `tb` 的别名升格为独立命令，但单独使用输出不变。

unit role Rakuish::REPL::Session::Debug;

# 引擎模式的输出适配：Plain 只会 print / say / flush，这里攒成一个 chunk
# 交给父进程（父进程再写自己的 $*OUT），避免污染引擎的协议管道。
sub engine-out(&sink) {
    my Str $buf = '';
    my class Engine-sink {
        method print(*@x --> Nil) { $buf ~= @x.map(*.Str).join; Nil }
        method say(*@x --> Nil)   { $buf ~= @x.map(*.Str).join ~ "\n"; Nil }

        method flush(--> Nil) {
            return unless $buf.chars;
            my Str $text = $buf;
            $buf = '';
            &sink($text);
            Nil
        }
    }
    Engine-sink.new;
}

use Rakuish::Result;
# 1.33.1 / Phase 2：调试子系统按需加载（方法内 require，全部走全限定名）——
# `-e` / 普通 REPL 不再为 Debug::Protocol/Session/Frontend(Tui→Term::Screen/
# Term::Width) 与 GrammarDebug 的子图买单。
method !cmd-debug(Str $raw --> Result) {
    my @argv = $.parse.split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'debug';

    # 没有脚本参数：回放模式（与 1.15.0 的 debug 完全一致）。
    unless @argv.elems {
        return self!cmd-tb('debug');
    }

    require Rakuish::Debug::Protocol;
    require Rakuish::Debug::Session;
    require Rakuish::Debug::Frontend::Plain;
    require Rakuish::Debug::Frontend::Tui;

    # 引擎子进程里 stdout 是协议管道，直接 print 会污染协议；改走 chunk 帧，
    # 由持有真终端的父进程打印。输入同理，交给 input-handler。
    my Bool $via-engine = $.chunk-handler.defined;

    my Str $script = @argv[0];
    my $path = try { $.sys.resolve($script) };
    unless $path.defined && $path.f {
        return Result.new(:!ok, :code(1), :op<debug>,
            :err("脚本不存在：{$script}"));
    }

    my Str $abs = $path.absolute.Str;
    my Str $cwd = $.sys.cwd.absolute.Str;

    my $proto = ::("Rakuish::Debug::Protocol").new(
        :script($abs), :args(@argv.skip(1).List), :cwd($cwd));

    my $out = $via-engine
        ?? engine-out(-> Str $text { self!emit-chunk('stdout', $text) })
        !! $*OUT;

    # 提示符由 input-handler 的调用方（父进程）打印，Plain 不再自己打一遍。
    my $rl = $.read-line;
    my &reader;
    if $via-engine && $.input-handler.defined {
        my &in-h = $.input-handler;
        &reader = -> { in-h('(dbg) ') // '' };
    }
    elsif $rl.defined { &reader = -> { $rl() }; }
    else { &reader = -> { $*IN.get }; }

    # 前端选择：Anolis + 真终端 + 尺寸够 → 分屏；否则 Plain（并说明原因）。
    my $front;
    my Str $fallback = '';
    my $tui = ::("Rakuish::Debug::Frontend::Tui").new(:reader(&reader), :out($out));
    if $tui.usable {
        $front = $tui;
    }
    else {
        $front = ::("Rakuish::Debug::Frontend::Plain").new(
            :reader(&reader), :out($out), :echo-prompt(!$via-engine));
        $fallback = $tui.fallback-note;
    }
    $front.note($fallback) if $fallback.chars;

    $proto.on-output = -> Str $chunk { $front.render-output($chunk) };

    LEAVE {
        try { $front.teardown if $front.can('teardown') };
        try { $proto.stop };
        self!mark-recorded;   # debug 不占 Out[n] / history / cell
    }

    my $ran = try {
        $proto.start;
        ::("Rakuish::Debug::Session").new(
            :protocol($proto),
            :frontend($front),
            :script($abs),
            :cwd($cwd),
        ).run;
    };

    if $ran.defined {
        return Result.new(:ok, :op<debug>, :out(''), :value($ran));
    }

    my $ex = $!;
    my Str $msg = $ex.defined ?? ($ex.message // $ex.Str) !! '未知错误';
    Result.new(:!ok, :code(1), :op<debug>, :err($msg));
}
