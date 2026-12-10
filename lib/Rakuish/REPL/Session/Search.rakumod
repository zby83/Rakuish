# Rakuish 侧 `seek` 命令（1.24.0 / ADR-0089）。
#
# 与 Debug 同一个姿势：有真终端时进备用屏小窗，逐行输入过滤；不是终端时
# 退化成普通输出（`path:line:text` 每行一条），可以直接喂管道 / 测试。
#
# 查询是**过滤器组合**（见 Rakuish::Search::parse-args）：
#   t:文本 / tr:正则（内容）、f:名称 / fr:正则、e:扩展名、
#   p:路径 / pr:正则 / g:glob、z:模糊；多个过滤器按 AND 组合。
# 功能包 `seek` 默认开启（无必装依赖）；有 `rg` 时内容搜索自动加速。
unit role Rakuish::REPL::Session::Search;

use Rakuish::Result;
use Rakuish::Search;
use Rakuish::Search::Panel;

my constant USAGE =
    '用法: seek [过滤器…] [选项]' ~
    '  过滤器: t:文本 tr:正则 · f:名称 fr:正则 · e:raku,rakumod · ' ~
    'p:路径 pr:正则 g:glob z:模糊' ~
    '  选项: -t/-f/-e/-g/-p/-z 取下一参数 · -r 正则 · -F 字面 · ' ~
    '-s 区分大小写（默认忽略） · -w 整词 · -a 含隐藏 · -l N 条数 · ' ~
    '-d/--root 目录（默认当前目录） · ' ~
    '--engine auto|rg|rak|builtin · 空查询进小窗';

# 1.24.7：`-d/--root` 的目录解析。返回 (root, error)；error 为空串表示成功。
# 走 $.sys.resolve 以保留 Sys 的根约束（Windows 下 all-drives 已放行整个盘符）。
method !seek-root(Str $dir --> List) {
    my $root = try { $.sys.resolve($dir) };
    my Str $why = $root.defined ?? '' !! (try { $!.message } // '');
    unless $root.defined {
        return (Any, "目录不存在: {$dir}" ~ ($why.chars ?? "（{$why}）" !! ''));
    }
    return (Any, "目录不存在: {$dir}") unless $root.e;
    return ($root, "不是目录: {$dir}") unless $root.d;
    ($root, '');
}

# 1.24.7：结果路径统一按**当前目录**给出（默认 root 就是 cwd，等于不改）。
# 搜别的目录时，用户拿到 `path:line` 仍能直接 `cat` / `read` / 小窗选中；
# 跨盘符等无法相对化的情况退回绝对路径。
method !seek-rows(IO::Path $root, %spec --> List) {
    my @rows = search($root, %spec);
    my $cwd = try { $.sys.cwd } // $*CWD;
    return @rows if ~$root eq ~$cwd;
    @rows.map(-> %r {
        my Str $rel = (%r<path> // '').Str;
        if $rel.chars {
            my $abs = $root.add($rel);
            my $r2 = try { $abs.relative($cwd).IO };
            my Str $shown = ($r2.defined && !$r2.is-absolute)
                ?? $r2.Str !! $abs.Str;
            my %n = %r;
            %n<path> = $shown.subst('\\', '/', :g);
            %n;
        }
        else {
            %r;
        }
    }).List;
}

method !cmd-seek(Str $raw --> Result) {
    my @argv = self!split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'seek';

    my %spec = parse-args(@argv);
    if %spec<help> {
        return Result.new(:ok, :op<seek>, :out(USAGE));
    }
    my Str $err = spec-error(%spec);
    if $err.chars {
        return Result.new(:!ok, :code(2), :op<seek>, :err("{$err}\n{USAGE}"));
    }

    my $root = try { $.sys.cwd } // $*CWD;
    if %spec<root>.chars {
        my ($r2, $rerr) = self!seek-root(%spec<root>);
        if $rerr.chars {
            return Result.new(:!ok, :code(1), :op<seek>, :err($rerr));
        }
        $root = $r2;
    }

    # 引擎子进程里 stdout 是协议管道（live-out 恒 False），但父进程持有真终端：
    # tty 已由父进程同步，输出走 chunk 帧、输入走 input-handler，小窗照样可用。
    my Bool $live = $.live-out || $.stream-out || $.chunk-handler.defined;
    my Bool $interactive = $.tty && $live;

    unless $interactive {
        unless has-query(%spec) {
            return Result.new(:!ok, :code(2), :op<seek>, :err(USAGE));
        }
        my @rows = self!seek-rows($root, %spec);
        self!mark-recorded;
        my Str $out = @rows.map(-> %r {
            (%r<line> // 0).Int > 0
                ?? "{%r<path>}:{%r<line>}:{%r<text>}"
                !! (%r<path> // '').Str
        }).join("\n");
        # 1.24.3：value 给行记录（List of Hash），展示仍走 out 的
        # path:line:text。这样 `_` / Out[n] 可直接喂 `stream(_)`。
        return Result.new(:ok, :op<seek>, :out($out), :value(@rows));
    }

    my %cur = %spec;
    my @rows = has-query(%cur) ?? self!seek-rows($root, %cur) !! ();

    my $rl = $.read-line;
    my &reader;
    if $rl.defined {
        &reader = -> { $rl() };
    }
    elsif $.input-handler.defined {
        # 引擎模式：父进程持有终端，经 input_request 向用户要一行。
        my &in-h = $.input-handler;
        &reader = -> { in-h('(seek) ') // '' };
    }
    else {
        &reader = -> { $*IN.get };
    }

    # 输出：引擎里 chunk-handler 已注入（父进程实时写终端），进程内直接写句柄。
    my $panel-out = $.chunk-handler.defined
        ?? -> Str $text { self!emit-chunk('stdout', $text) }
        !! $*OUT;

    # 显式 --engine 时小窗标题要显示用户指定的后端；auto 才走探测。
    my Str $engine = %cur<engine> eq 'auto' ?? detect-engine() !! %cur<engine>;
    my $panel = Rakuish::Search::Panel.new(
        :reader(&reader),
        :out($panel-out),
        :paint($live),
        :rows($.height),
        :cols($.width),
        :query($raw.trim),
        :mode(mode-of(%cur)),
        :$engine,
        :root-label(~$root),
        :results(@rows),
    );
    $panel.notice = '引擎 builtin（未找到 rg / rak；设 RAKUISH_SEEK_ENGINE=rg 或装 ripgrep / rak 模块可加速）'
        if $engine eq 'builtin';
    $panel.notice = '终端太小（至少 40×8），改用普通输出；直接输入查询回车，q 退出'
        unless $panel.usable;

    my Str $picked = '';
    my %chosen;
    my Bool $has-chosen = False;
    LEAVE {
        try { $panel.teardown };
        self!mark-recorded;
    }

    $panel.start;
    loop {
        $panel.results = @rows;
        $panel.mode = mode-of(%cur);
        $panel.render;
        my Str $line = $panel.read-line.trim;
        last if $line eq 'q' || $line eq ':q';
        if $line ~~ /^ \d+ $/ {
            my Int $i = $line.Int - 1;
            last unless 0 <= $i < @rows.elems;
            my %r = @rows[$i];
            %chosen = %r;
            $has-chosen = True;
            my Str $path = (%r<path> // '').Str;
            my Int $ln   = (%r<line> // 0).Int;
            # 1.24.2：选中内容匹配直接给出该行片段（±5 行、带行号），
            # 不再是只回显 `path:line` 让用户自己再敲一遍 cat。
            if $ln > 0 && $path.chars {
                my $file = try { $.sys.resolve($path) } // $path.IO;
                my Str $snip = (try { snippet($file, $ln) }) // '';
                $picked = $snip.chars ?? "{$path}:{$ln}\n{$snip}" !! "{$path}:{$ln}";
            }
            else {
                $picked = $path;
            }
            last;
        }
        next unless $line.chars;

        my %next = parse-args(self!split-argv($line).map(*.Str).List);
        if %next<help> {
            $panel.notice = '过滤器: t:文本 tr:正则 · f:名称 fr:正则 · e:扩展名 · p:路径 pr:正则 g:glob z:模糊';
            next;
        }
        my Str $bad = spec-error(%next);
        if $bad.chars {
            $panel.notice = $bad;
            next;
        }
        if %next<root>.chars {
            my ($nr, $rerr) = self!seek-root(%next<root>);
            if $rerr.chars {
                $panel.notice = $rerr;
                next;
            }
            $root = $nr;
            $panel.root-label = ~$root;
        }

        %cur = %next;
        $panel.engine = %cur<engine> eq 'auto' ?? detect-engine() !! %cur<engine>;
        $panel.query = $line;
        @rows = self!seek-rows($root, %cur);
    }

    # 1.24.4：小窗按数字选中后 value 就是那一条记录（Hash），便于 `_<path>`
    # 直接取字段；没选（q / 直接退出）则仍是整组行记录（List of Hash）。
    return Result.new(:ok, :op<seek>, :out($picked),
                      :value($has-chosen ?? %chosen !! @rows));
}
