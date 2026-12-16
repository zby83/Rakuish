# Rakuish 侧 `seek` 命令（1.26.0 / 砍掉小窗与 -d/--root）。
#
# 纯命令式：返回 Result（value = List of Hash，out = path:line:text 文本），
# 天然喂管道 / `stream(_)` / Table。不再进小窗、不再需要 input-handler /
# chunk-handler / 备用屏 —— 就是一条搜索 API。
#
# 命令签名：seek [过滤器…] [选项] [<path>]
#   <path>：位置参数，可选，默认 `.`。目录=搜目录下所有文件；
#           文件=搜这一个文件。过滤器写法同前（t: tr: f: fr: e: p: pr: g: z:）。
#
# v1.26.0 砍掉：-d/--root/--dir 选项（路径改位置参数）、
#   --engine 选项（引擎选择对用户透明）、备用屏小窗 / Search::Panel / 键盘选中。
#   路径相对化、auto 降级、后端角色化、统一字段契约（path/line/text/engine/score）
#   全部保留在 Search.rakumod 门面层。
unit role Rakuish::REPL::Session::Search;

use Rakuish::Result;
# 1.33.2 / Phase 2 Batch 2：Rakuish::Search 改 !cmd-seek 内 require + 全限定
# （1.33.1 起 !cmd-seek 还未动；DEFAULT-MAX-BYTES 常量走 ::("全名")）。
# Search 模块被 Search role 独占引用（DSL 已懒化），这里拆掉后 `-e` 不再加载它。

my constant USAGE =
    '用法: seek [过滤器…] [选项] [<path>]' ~
    '  过滤器: t:文本 tr:正则 · f:名称 fr:正则 · e:raku,rakumod · ' ~
    'p:路径 pr:正则 g:glob z:模糊' ~
    '  选项: -t/-f/-e/-g/-p/-z 取下一参数 · -r 正则 · -F 字面 · ' ~
    '-s 区分大小写（默认忽略） · -w 整词 · -a 含隐藏 · -l N 条数 · ' ~
    '--max-files N · --max-bytes N · -h' ~
    '  <path>: 默认当前目录；目录=搜其下所有文件，文件=搜这一个文件';

method !cmd-seek(Str $raw --> Result) {
    require Rakuish::Search;
    my @argv = $.parse.split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'seek';

    my %spec = Rakuish::Search::parse-args(@argv);
    if %spec<help> {
        return Result.new(:ok, :op<seek>, :out(USAGE));
    }
    my Str $err = Rakuish::Search::spec-error(%spec);
    if $err.chars {
        return Result.new(:!ok, :code(2), :op<seek>, :err("{$err}\n{USAGE}"));
    }

    # 位置参数 = 搜索范围路径；默认 `.`
    my Str $raw-path = (%spec<path-pos> // '').chars ?? %spec<path-pos> !! '.';
    my $scope = try { $.sys.resolve($raw-path) };
    my Str $why = $scope.defined ?? '' !! (try { $!.message } // '');
    unless $scope.defined {
        return Result.new(:!ok, :code(1), :op<seek>,
                          :err("路径不存在: {$raw-path}" ~ ($why.chars ?? "（{$why}）" !! '')));
    }
    return Result.new(:!ok, :code(1), :op<seek>, :err("路径不存在: {$raw-path}"))
        unless $scope.e;

    my IO::Path $root;
    my %search-spec = %spec;
    if $scope.f {
        # 单文件：只搜这个文件。root 设为其父目录，隐式加 name 过滤器
        # 等于只让这个文件通过 file-match。
        $root = $scope.parent // $*CWD.IO;
        unless %search-spec<name>.chars || %search-spec<glob>.chars {
            %search-spec<name> = $scope.basename.Str;
            %search-spec<name-regex> = False;
        }
        # 1.29.1：单文件显式指定时把 max-bytes 抬到文件大小 —— 用户指定
        # 单个文件，1 MiB 的 max-bytes 防的是目录遍历吞大文件，单文件场景
        # 不适用；否则 21 MB 的 test.log 被 rg --max-filesize 1MiB 静默跳过
        # （`! rg TVB test.log` 显式文件参数能搜到、seek 0 结果）。
        my Int $sz = try { $scope.s.Int } // 0;
        %search-spec<max-bytes> = $sz max (%search-spec<max-bytes> // ::("Rakuish::Search::DEFAULT-MAX-BYTES"));
    }
    elsif $scope.d {
        $root = $scope;
    }
    else {
        return Result.new(:!ok, :code(1), :op<seek>, :err("不是文件或目录: {$raw-path}"));
    }

    # 结果路径统一按当前 cwd 相对化（与旧版 !seek-rows 同口径）。
    my $cwd = try { $.sys.cwd } // $*CWD;
    my Bool $same-root = ~$root eq ~$cwd;
    my &shown = -> %r {
        # 注意：块内禁止用 `return` —— Raku 里闭包内的 return 返回的是
        # 最近的例程（即 !cmd-seek 本身），不是闭包。v1.31.0 流式重构引入
        # 了这个写法，导致终端流式路径（same-root）带着一行 Hash 提前退出
        # 方法，触发 `Type check failed for return value; expected Result
        # but got Hash`（Fedora 上稳定复现）。全部改用末表达式语义：
        # 块求值完的值就是闭包的值，.map 正常收集。
        if $same-root {
            %r;
        }
        else {
            my Str $rel = (%r<path> // '').Str;
            if $rel.chars {
                my $abs = $root.add($rel);
                my $r2 = try { $abs.relative($cwd).IO };
                my Str $p = ($r2.defined && !$r2.is-absolute)
                    ?? $r2.Str !! $abs.Str;
                my %n = %r;
                %n<path> = $p.subst('\\', '/', :g);
                %n;
            }
            else {
                %r;
            }
        }
    };
    my &as-line = -> %r {
        (%r<line> // 0).Int > 0
            ?? "{(%r<path> // '').Str}:{(%r<line> // 0).Int}:{(%r<text> // '').Str}"
            !! (%r<path> // '').Str
    };

    # 终端里内容搜索边搜边出（父进程判定 stdout 是 TTY 时 stream-out 为真）；
    # 非终端 / DSL / 测试保持原契约：Result.out 一次性给全。
    my Bool $live = $.stream-out && %search-spec<text>.chars > 0;
    my @rows;
    my Str $out;
    my Str $seek-err;
    {
        # 1.31.3：搜索 / 渲染整段兜底 —— 任何后端或平台异常（含行记录
        # 类型不齐）都收成「seek 出错」err Result，而不是让命令崩成类型
        # 检查异常把整个会话带下去。正常路径行为不变。
        CATCH { default { $seek-err = $!.message; @rows = (); $out = '' } }
        if $live {
            @rows = Rakuish::Search::search-each($root, %search-spec, -> %r {
                self!emit-chunk('out', as-line(shown(%r)) ~ "\n");
            }).map({ shown($_) }).List;
        }
        else {
            @rows = Rakuish::Search::search($root, %search-spec);
            @rows = @rows.map({ shown($_) }).List unless $same-root;
        }
        self!mark-recorded;
        # 流式时行已经实时写过，Result.out 留空（Session.render 见 streamed 跳过重放）。
        $out = $live ?? '' !! @rows.map(&as-line).join("\n");
    }
    return Result.new(:!ok, :code(1), :op<seek>, :err("seek 出错: {$seek-err}"))
        if $seek-err.defined;

    # value 永远是 List of Hash（零结果就是空 List）；字段统一由
    # Search.rakumod 的 normalize-rows 装配，这里不再二次加工。
    return Result.new(:ok, :op<seek>, :out($out), :value(@rows), :streamed($live));
}
