# Rakuish 侧 `rak` 命令（1.22.0 / ADR-0087 / V-412）。
#
# 与 Debug 同一个姿势：有真终端时进备用屏小窗，逐行输入过滤；不是终端时
# 退化成普通输出（`path:line:text` 每行一条），可以直接喂管道 / 测试。
#
# 搜索本身在 Rakuish::Search：App::Rak 模块 → PATH 上的 rak（超时兜底）→
# 内置 glob + 文本匹配。功能包 `rak` 默认关闭，由 !dispatch-command 统一拦截。
unit role Rakuish::REPL::Session::Search;

use Rakuish::Result;
use Rakuish::Search;
use Rakuish::Search::Panel;

my constant USAGE =
    '用法: rak [--files|-f] [--text|-t] [查询]' ~
    '  ·  f:xxx 文件名模糊 · t:xxx 文本 · r:xxx 正则 · 空查询进小窗后输入';

method !cmd-rak(Str $raw --> Result) {
    my @argv = self!split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'rak';

    my Str $mode = 'text';
    my @words;
    for @argv -> $a {
        if $a eq '--files' || $a eq '-f' { $mode = 'files' }
        elsif $a eq '--text' || $a eq '-t' { $mode = 'text' }
        elsif $a eq '--help' || $a eq '-h' {
            return Result.new(:ok, :op<rak>, :out(USAGE));
        }
        else { @words.push($a) }
    }

    my Str $query = @words.join(' ').trim;
    my Str $needle = self!rak-normalize($query, $mode);

    my $root = try { $.sys.cwd } // $*CWD;
    my Str $engine = detect-engine();

    # 引擎子进程里 stdout 是协议管道（live-out 恒 False），但父进程持有真终端：
    # tty 已由父进程同步，输出走 chunk 帧、输入走 input-handler，小窗照样可用。
    my Bool $live = $.live-out || $.stream-out || $.chunk-handler.defined;
    my Bool $interactive = $.tty && $live;

    unless $interactive {
        unless $needle.chars {
            return Result.new(:!ok, :code(2), :op<rak>, :err(USAGE));
        }
        my @rows = search($root, $needle, :$mode, :$engine);
        self!mark-recorded;
        my Str $out = @rows.map(-> %r {
            (%r<line> // 0).Int > 0
                ?? "{%r<path>}:{%r<line>}:{%r<text>}"
                !! (%r<path> // '').Str
        }).join("\n");
        return Result.new(:ok, :op<rak>, :out($out), :value(@rows.elems));
    }

    my @rows = $needle.chars ?? search($root, $needle, :$mode, :$engine) !! ();

    my $rl = $.read-line;
    my &reader;
    if $rl.defined {
        &reader = -> { $rl() };
    }
    elsif $.input-handler.defined {
        # 引擎模式：父进程持有终端，经 input_request 向用户要一行。
        my &in-h = $.input-handler;
        &reader = -> { in-h('(rak) ') // '' };
    }
    else {
        &reader = -> { $*IN.get };
    }

    # 输出：引擎里 chunk-handler 已注入（父进程实时写终端），进程内直接写句柄。
    my $panel-out = $.chunk-handler.defined
        ?? -> Str $text { self!emit-chunk('stdout', $text) }
        !! $*OUT;

    my $panel = Rakuish::Search::Panel.new(
        :reader(&reader),
        :out($panel-out),
        :paint($live),
        :rows($.height),
        :cols($.width),
        :query($query),
        :$mode,
        :$engine,
        :root-label(~$root),
        :results(@rows),
    );
    $panel.notice = '使用内置引擎（文件名模糊 + 文本匹配）；要外部 rak 见 RAKUISH_RAK_ENGINE'
        if $engine eq 'builtin';
    $panel.notice = "终端太小（至少 40×8），改用普通输出；直接输入查询回车，q 退出"
        unless $panel.usable;

    my Str $picked = '';
    LEAVE {
        try { $panel.teardown };
        self!mark-recorded;
    }

    $panel.start;
    loop {
        $panel.results = @rows;
        $panel.render;
        my Str $line = $panel.read-line.trim;
        last if $line eq 'q' || $line eq ':q';
        if $line ~~ /^ \d+ $/ {
            my Int $i = $line.Int - 1;
            last unless 0 <= $i < @rows.elems;
            my %r = @rows[$i];
            $picked = (%r<line> // 0).Int > 0
                ?? "{%r<path>}:{%r<line>}" !! (%r<path> // '').Str;
            last;
        }
        next unless $line.chars;
        my Str $m = $mode;
        my Str $s = self!rak-normalize($line, $m);
        next unless $s.chars;
        $mode  = $m;
        $query = $line;
        $panel.query = $query;
        $panel.mode  = $mode;
        @rows = search($root, $s, :mode($mode), :$engine);
    }

    return Result.new(:ok, :op<rak>, :out($picked), :value(@rows.elems));
}

# 查询前缀：`f:xxx` 文件名模糊，`t:xxx` 文本，`r:xxx` 正则（转成 /xxx/ 交给文本搜索）。
method !rak-normalize(Str $q is copy, Str $mode is rw --> Str) {
    if $q.starts-with('f:') {
        $mode = 'files';
        $q = $q.substr(2).trim;
    }
    elsif $q.starts-with('t:') {
        $mode = 'text';
        $q = $q.substr(2).trim;
    }
    elsif $q.starts-with('r:') {
        $mode = 'text';
        $q = '/' ~ $q.substr(2) ~ '/';
    }
    $q;
}
