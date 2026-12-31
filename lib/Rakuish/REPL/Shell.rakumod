unit class Rakuish::REPL::Shell;

# Rakuish::REPL::Shell —— REPL 的“日常 shell 观感”薄层。
#
# 它不是第二套 shell 引擎：不执行管道/重定向/子 shell，也不把命令变成
# 字符串协议。它只把最常见的**命令 + 参数**翻译成直接的 Sys 调用，让
# `cd ..`、`ls -la`、`rm -rf`、`cat file` 这类日常输入符合用户习惯。
# 带 `$var`、表达式、引号或非字面参数的输入仍交给 Raku。

use Rakuish::Sys;
use Rakuish::Result;
use Rakuish::Roots;
# 1.56.0：不再编译期 `use Rakuish::Search::Native`（链 NativeCall，+93ms 启动，
# 见 ADR-0110）；仅补全目录枚举真正要走 native 时才 require。
use Rakuish::REPL::Chrome;  # 色表与 paint（0.74.0 / ADR-0011）
use JSON::Fast;             # 0.142.0：PATH 可执行表的磁盘缓存
# 1.33.2 / Phase 2 Batch 2：Complete / Data / Data::Table / Chart / Introspect /
# Highlight / UnicodeInput / Search / OptTable 不在编译期 use —— 各自命令方法内
# require（同方法作用域）+ 全限定 / ::("类名") 动态查类。
# `-e` 只构造 Shell（不跑这些命令），不再为 Data×11 + Chart×7 + Search 等买单。

has Rakuish::Sys $.sys is required;
# 0.132.0 / §4.6：会话 CommandRegistry（插件 / 用户命令）。由 Session 注入，
# 只用于让 `help` 列表把注册表里的额外命令也列出来；Shell 不执行它们。
has $.commands is rw;
# 1.21.0 / ADR-0086：功能包状态（name => Bool），由 Session 注入。
has %.features is rw;
# 0.74.0 / ADR-0011：结果着色开关，由 Session 按入口的颜色能力注入。
has Bool $.color is rw = False;
# 0.87.0：同 Session.tty —— 引擎里 `$*OUT` 是管道，必须由入口告知。
has Bool $.tty   is rw = False;
has Int  $.width  is rw = 0;   # 0 = 未知（由 Session.set-size 下发）
# 0.89 / V-228：stdout 是不是真终端（决定能不能逐行流式写）。
# 引擎里是协议管道 → False，必须退回「攒成文本交给父进程打印」。
has Bool $.live-out = False;
has Int  $.height is rw = 0;
# 0.90.0 / ADR-0025：`set -o noglob` / `set -o noexpand` 的执行点。
# 选项本身在 Session 里持有，这里只是缓存——Shell 是薄层，不另开一套配置。
has Bool $.noglob   is rw = False;
has Bool $.noexpand is rw = False;
has IO::Path $.prev-cwd;
# 0.75.0 / ADR-0012 §4：目录栈与书签。和 cd 放一起，避免 Session/Shell 两处状态漂移。
has @!dir-stack;
has %!bookmarks;
# 1.32.0：`!外部命令 -<Tab>` 的选项探测缓存（命令名 => 提取出的选项列表）。
# 探测要起子进程，同一命令同一会话只探测一次；空结果也缓存，避免反复 spawn。
has %!opt-cache;
# 1.58.1：`!!cmd <Tab>` 的子命令会话缓存（命令名 => 子命令列表）。
# 与 %!opt-cache 同理：即使 RAKUISH_OPT_CACHE=off 也保证每会话只探测一次。
has %!sub-cache;

# 0.77.0 / ADR-0015 §2：命令名的**单一数据源**。
#
# 此前一个新命令要登记 ~9 处（COMMANDS / SHELL-COMMANDS / usage() / help-index /
# `given` 分发 / OPTIONS / 补全 / 文档），漏一处就是半截状态：`hint` / `plugin`
# 就是这样一直不在 COMMANDS 里，有完整用法、`help hint` 能查，但 Tab 补不出来
# （0.77.0 修的就是这个）。
#
# 现在只在这里声明「名字属于哪一组」，下面全部派生：
#   · COMMANDS / SHELL-COMMANDS；
#   · help-index 的三段分类；
#   · Tab 补全的命令名候选。
# 仍然需要人工维护的只有三处，且各有测试守着：
#   · usage() 的文案（太长，放进表里会淹没结构；t/37 断言每个名字都有用法）
#   · `given $cmd` 的分发体（要调私有方法，无法从数据生成；t/37 双向断言）
#   · OPTIONS 的 flag 清单（只对真解析选项的命令有；t/37 断言键都是已知命令）
my constant COMMAND-GROUPS = %(
    # Shell 薄层真正分发的外部/文件命令（`given $cmd` 里必须有分支）
    shell => <
        cd pwd clear ls cat read rm mkdir cp mv stat echo head tail
        export unset touch glob grep wc help jobs which version open chart
        doc pushd popd dirs bookmark
    >,
    # 会话级命令：在 Session.eval-line 的早返回分支里处理，不经过 Shell 分发
    session => <
        history set alias unalias config hook explore perf hint plugin log audit describe
        who whos rerun source run cells paste store tb debug backtrace errors recall
        gprof gdebug rxdebug features enable disable seek
    >,
    # 只有 Raku 侧 API、没有同名文本命令的名字；列进 help 供发现
    # 0.97.3：补登记后来新增、此前只在 DSL 里导出导致 help 查不到 / Tab 补不出
    # 的名字（作业 API、受控数据入口、并行/历史工具）。每个都必须有 usage()，
    # t/37 §2.2 守着这条不变量。
    api => < write append exec env ls-table open-data save-data stream
             bg-exec bg-jobs fg bg open-db tty-exec pty-exec peach recent
             timed bench sql >,
);

my constant COMMANDS = (|COMMAND-GROUPS<shell>, |COMMAND-GROUPS<session>, |COMMAND-GROUPS<api>);

# 真正由 Shell 分发的命令；COMMANDS 还包含会话级与仅 Raku API 的名字。
my constant SHELL-COMMANDS = COMMAND-GROUPS<shell>;

# 1.21.0 / ADR-0086：Shell 薄层里受功能包控制的命令（chart -> chart 包）。
my constant SHELL-FEATURES = %( chart => 'chart' );

# 0.75.0 / ADR-0012 §2：命令选项的结构化清单（Tab 补全用）。
# usage() 只是人读文本，解析它反推 flag 太脆弱，所以这里单独留一份。
# 只列 Shell 薄层真正会解析的选项；--help / -? 对所有命令通用，补全时补上。
my constant OPTIONS = %(
    'ls'    => [< -a -A -l -h -F -p -R -t -S -r -d -1 --json >],
    'head'  => [< -n >],
    'tail'  => [< -n >],
    'echo'  => [< -n >],
    'mkdir' => [< -p >],
    'cp'    => [< -r -R >],
    'rm'    => [< -r -R -f -n >],
    'grep'  => [< -i -n -v -F -E >],
    'wc'    => [< -l -w -c >],
    'pwd'   => [< -L -P >],
    'open'  => [< --raw --external --net --limit >],
    'chart' => [< --type --x --y --title --out --no-open --bins --limit >],
);

# ── 分词：空格 + 单/双引号 + 反斜杠转义 ─────────────────────────────
method !split(Str $s --> List) {
    my @out;
    my Str $cur = '';
    my Str $quote = '';
    my Bool $esc = False;
    my Bool $started = False;

    for $s.comb -> $c {
        if $quote ne '' {
            if $quote eq '"' && $esc {
                $cur ~= $c;
                $esc = False;
            }
            elsif $quote eq '"' && $c eq '\\' {
                $esc = True;
            }
            elsif $c eq $quote {
                $quote = '';
            }
            else {
                $cur ~= $c;
            }
            $started = True;
            next;
        }
        if $c eq q{'} || $c eq q{"} {
            $quote = $c;
            $started = True;
            next;
        }
        if $c eq '\\' {
            $esc = True;
            $started = True;
            next;
        }
        if $esc {
            $cur ~= $c;
            $esc = False;
            $started = True;
            next;
        }
        if $c ~~ /\s/ {
            if $started {
                @out.push($cur);
                $cur = '';
                $started = False;
            }
            next;
        }
        $cur ~= $c;
        $started = True;
    }
    @out.push($cur) if $started;
    @out.List;
}

method !expand-home(Str $arg --> Str) {
    return $arg if $!noexpand;
    return $arg unless $arg eq '~'
        || $arg.starts-with('~/') || $arg.starts-with('~\\');
    my $home = try { $*HOME };
    return $arg unless $home.defined;
    return $home.Str if $arg eq '~';
    # IO::Path.add 按路径段拼接：Windows 上 $*HOME 是 `C:\Users\x`，旧写法
    # `$home.Str ~ $arg.substr(1)` 会把 `~/foo` 拼成 `C:\Users\x/foo`（\ 与 /
    # 混拼，用户可见）。add 会把参数里的 / 与 \ 都当段分隔符，产出纯 `\` 路径。
    my Str $rest = $arg.substr(1);
    $rest = $rest.substr(1) if $rest.starts-with('/') || $rest.starts-with('\\');
    $home.add($rest).Str;
}

method !expand-env(@args --> List) {
    return @args.List if $!noexpand;
    my @out;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s ~~ /^ '$' (<[A..Za..z_]> <[A..Za..z0..9_]>*) $/ {
            my $v = $!sys.get-env(~$0);
            @out.push($v.defined ?? $v.Str !! $s);
        }
        else {
            @out.push($s);
        }
    }
    @out.List;
}

method !is-glob(Str $s --> Bool) {
    $s.contains('*') || $s.contains('?');
}

# shell 的 glob 展开；没有匹配时保留原 token（与 shell 一致）。
# 注意：这里只处理 * / ?。brace、字符集、反斜杠转义属于 Sys.glob 的
# 模式语法（见 t/18），Shell 薄层不猜参数：含 { } [ ] 的参数会交回 Raku，
# 且 !split 会把 '\' 当转义前缀吃掉。要用完整语法请写 Raku glob('...')。
method !expand-globs(@args --> List) {
    return @args.List if $!noglob;
    my @out;
    for @args -> $a {
        my Str $s = $a.Str;
        next if $s eq '';
        if self!is-glob($s) {
            my @hits = try { $!sys.glob($s) } // ();
            if @hits.elems {
                @out.append(@hits.map(*.Str));
                next;
            }
        }
        @out.push($s);
    }
    @out.List;
}

method !err(Str $op, Str $msg, Int $code = 1 --> Result) {
    Result.new(:!ok, :$code, :$op, :err($msg));
}

method !ok(
    Str $op,
    $value,
    Str :$out = '',
    Bool :$no-newline = False,
    --> Result
) {
    Result.new(:ok, :$op, :$value, :$out, :$no-newline);
}

method !stat-text(Rakuish::Result::Stat $st --> Str) {
    my @lines;
    @lines.push("path: {$st.path.Str.subst(:g, '\\', '/')}");
    @lines.push("type: {$st.type}");
    @lines.push("size: {$st.size}");
    @lines.push("mode: 0{$st.mode.fmt('%o')}") if $st.mode > 0;
    my $y2k = Instant.from-posix(946684800);
    @lines.push("modified: {$st.modified.DateTime.Str}")
        if $st.modified.defined && $st.modified >= $y2k;
    @lines.join("\n");
}

method !human-size(Int $n --> Str) {
    return $n.Str if $n < 1024;
    my Str @units = <K M G T P>;
    my Num $v = $n.Num;
    my Int $i = -1;
    while $v >= 1024 && $i < @units.elems - 1 {
        $v /= 1024;
        $i++;
    }
    my Str $num = $v < 10 ?? $v.fmt('%.1f') !! $v.fmt('%.0f');
    $num ~ @units[$i];
}

method !ls-text(@entries, Bool :$classify, Bool :$long, Bool :$human,
                Str :$sort = 'name', Bool :$reverse,
                Bool :$full-paths = False --> Str) {
    # 0.74.0 / ADR-0011：只有 TTY 且入口开了色才上色。着色只作用于名字列
    # （行尾），前面的 size / date 用 fmt 对齐，不受影响。
    my Bool $tty = $!tty;
    my Bool $color = $tty && $!color;

    my @sorted = @entries.sort(-> $a, $b {
        given $sort {
            when 'time' {
                my $am = (try { $!sys.stat($a).modified }) // Instant.from-posix(0);
                my $bm = (try { $!sys.stat($b).modified }) // Instant.from-posix(0);
                $bm <=> $am;
            }
            when 'size' {
                my $as = (try { $!sys.stat($a).size }) // 0;
                my $bs = (try { $!sys.stat($b).size }) // 0;
                $bs <=> $as;
            }
            default { $a.basename.lc cmp $b.basename.lc }
        }
    });
    @sorted = @sorted.reverse if $reverse;

    if $long {
        my @rows;
        for @sorted -> $e {
            my $st = try { $!sys.stat($e) };
            my Str $mode = $st.defined && $st.mode > 0
                ?? '0' ~ $st.mode.fmt('%o') !! '----------';
            my Int $size = $st.defined ?? $st.size !! 0;
            my Str $size-text = $human ?? self!human-size($size) !! $size.Str;
            my Str $date = '';
            if $st.defined && $st.modified.defined
               && $st.modified >= Instant.from-posix(946684800) {
                $date = $st.modified.DateTime.Str.substr(0, 10);
            }
            my Str $kind = $e.d ?? 'd' !! ($e.l ?? 'l' !! '-');
            my Str $name = $full-paths
                ?? $e.relative($!sys.cwd).Str.subst(:g, '\\', '/')
                !! $e.basename;
            $name ~= '/' if $classify && $e.d;
            @rows.push($kind ~ ' ' ~ $mode ~ ' ' ~ $size-text.fmt('%8s')
                       ~ ' ' ~ $date ~ ' ' ~ paint($name, path-color($e), $color));
        }
        return @rows.join("\n");
    }
    my @names = @sorted.map({
        my Str $name = $full-paths
            ?? .relative($!sys.cwd).Str.subst(:g, '\\', '/')
            !! .basename;
        $name ~= '/' if $classify && .d;
        paint($name, path-color($_), $color)
    });
    @names.join("\n");
}

method !ls-tree(@paths, Bool :$all, Bool :$classify, Bool :$long,
                 Bool :$human, Str :$sort = 'name', Bool :$reverse,
                 Bool :$full-paths = False,
                 :&emit --> Hash) {
    my @blocks;
    my @all;
    my sub block(Str $s) {
        if &emit.defined { emit($s) } else { @blocks.push($s) }
    }
    my sub walk(IO::Path $d) {
        my @entries = try { $!sys.ls($d, :$all, :!recursive) } // ();
        @all.append(@entries) unless &emit.defined;
        my Str $label = $d.relative($!sys.cwd).Str.subst(:g, '\\', '/');
        $label = '.' unless $label.chars;
        block("{$label}:");
        my Str $body = self!ls-text(@entries, :$classify, :$long,
                                     :$human, :$sort, :$reverse,
                                     :$full-paths);
        block($body) if $body.chars;
        for @entries.grep({ $_.d && !$_.l }).sort({ .basename.lc }) -> $child {
            walk($child);
        }
    }
    for @paths -> $path {
        my $p = try { $!sys.resolve($path) };
        next unless $p.defined;
        if $p.d && !$p.l {
            walk($p);
        }
        else {
            @all.push($p) unless &emit.defined;
            my Str $body = self!ls-text(($p,), :$classify, :$long,
                                        :$human, :$sort, :$reverse,
                                        :$full-paths);
            block($body) if $body.chars;
        }
    }
    { blocks => @blocks.List, entries => @all.List };
}

method !cmd-ls(@args --> Result) {
    require Rakuish::Data::Table;
    my Bool $all = False;
    my Bool $long = False;
    my Bool $recursive = False;
    my Bool $classify = False;
    my Bool $human = False;
    my Bool $reverse = False;
    my Bool $dirs-as-files = False;
    my Bool $json = False;
    my Str $sort = 'name';
    my @paths;

    for @args -> $a {
        my Str $s = $a.Str;
        if $s eq '--json' { $json = True; next }
        if $s.starts-with('-') && $s ne '-' {
            for $s.substr(1).comb -> $f {
                given $f {
                    when 'a' | 'A' { $all = True }
                    when 'l' { $long = True }
                    when 'R' { $recursive = True }
                    when 'F' | 'p' { $classify = True }
                    when 'h' { $human = True }
                    when 'r' { $reverse = True }
                    when 't' { $sort = 'time' }
                    when 'S' { $sort = 'size' }
                    when 'd' { $dirs-as-files = True }
                    when 'j' { $json = True }
                    when '1' | 'C' | 'x' { } # 默认列/一行；-C 不需要额外处理
                    default {
                        return self!err('ls', "不支持的 ls 选项: -{$f}");
                    }
                }
            }
        }
        else {
            @paths.push($s);
        }
    }

    my @input-paths = @paths.elems ?? @paths !! ('.');
    if $recursive && !$json {
        my %tree;
        if $!live-out {
            # 终端模式：每找到一个目录就输出并 flush，不再等整棵树。
            # 判 live-out 而不是 tty：引擎里 stdout 是协议管道，往那里
            # 写会在 JSON 流里插入表格/路径文本（0.87 的同类回归）。
            %tree = self!ls-tree(@input-paths, :$all, :$classify,
                :$long, :$human, :$sort, :$reverse,
                :emit(-> Str $s { $*OUT.print($s ~ "\n"); $*OUT.flush }));
            return self!ok('ls', (), :out(''));
        }
        %tree = self!ls-tree(@input-paths, :$all, :$classify,
            :$long, :$human, :$sort, :$reverse, :full-paths);
        return self!ok('ls', %tree<entries>,
                       :out(%tree<blocks>.join("\n\n")));
    }

    my @entries;
    for @input-paths -> $path {
        if $dirs-as-files {
            if self!is-glob($path) {
                @entries.append(try { $!sys.glob($path) } // ());
            }
            else {
                my $p = try { $!sys.resolve($path) };
                return self!err('ls', $!.message) unless $p.defined;
                @entries.push($p);
            }
        }
        elsif self!is-glob($path) {
            @entries.append(try { $!sys.glob($path) } // ());
        }
        else {
            my $r = try { $!sys.ls($path, :$all, :$recursive) };
            return self!err('ls', $!.message) unless $r.defined;
            @entries.append($r.List);
        }
    }
    if $json {
        my @rows;
        for @entries -> $e {
            my $st = try { $!sys.stat($e) };
            my Str $type = $e.l ?? 'symlink' !! ($e.d ?? 'dir' !! 'file');
            my Str $modified = '';
            if $st.defined && $st.modified.defined
               && $st.modified >= Instant.from-posix(946684800) {
                $modified = $st.modified.DateTime.Str;
            }
            @rows.push({
                name => $e.basename, type => $type,
                size => ($st.defined ?? $st.size !! 0),
                modified => $modified,
                path => $e.Str.subst(:g, '\\', '/'),
            });
        }
        my $table = ::("Rakuish::Data::Table").from-rows(@rows);
        return self!ok('ls', $table, :out($table.to-json(:pretty)));
    }
    my Str $text = ($long || $classify || $reverse || $sort ne 'name')
        ?? self!ls-text(@entries, :$classify, :$long, :$human, :$sort, :$reverse)
        !! '';
    self!ok('ls', @entries.List, :out($text));
}

# 0.102.0：`cat` / `read` 也接受 `--max-bytes=N`（K/M/G 后缀，1024 进制）。
# 以前只有 API 能抬上限，shell 用户看到「读取超限」后只能改用 Raku 调用；
# 而 `cat` / `read` 恰恰是最可能撞上大文件的两个入口。
my sub parse-size(Str $s --> Int) {
    my Str $t = $s.trim;
    return $t.Int if $t ~~ /^\d+$/;
    if $t.chars >= 2 {
        my Str $unit = $t.substr(* - 1).lc;
        my Str $num  = $t.substr(0, * - 1);
        if $unit ~~ /^<[kmg]>$/ && $num ~~ /^\d+ ['.' \d+]?$/ {
            my Int $mul = $unit eq 'k' ?? 1024
                        !! $unit eq 'm' ?? 1024 * 1024
                        !!                 1024 * 1024 * 1024;
            return ($num.Num * $mul).Int;
        }
    }
    -1;   # 非法：让调用方报用法，不要静默当成“没有上限”
}

    method !split-read-opts(@args --> List) {
    my Int $cap;
    my Str $enc;
    my @rest;
    my @a = @args.List;
    my Int $i = 0;
    while $i < @a.elems {
        my Str $s = @a[$i].Str;
        if $s eq '--max-bytes' && $i + 1 < @a.elems {
            $cap = parse-size(@a[$i + 1].Str);
            $i += 2;
            next;
        }
        if $s ~~ /^'--max-bytes='(.+)$/ {
            $cap = parse-size($0.Str);
            $i++;
            next;
        }
        # 0.104.0：--enc 走 Sys 的编码别名（gbk→gb18030 等）。
        if $s eq '--enc' && $i + 1 < @a.elems {
            $enc = @a[$i + 1].Str;
            $i += 2;
            next;
        }
        if $s ~~ /^'--enc='(.+)$/ {
            $enc = $0.Str;
            $i++;
            next;
        }
        @rest.push(@a[$i]);
        $i++;
    }
    # 0.161.0：这里必须**展平**返回。返回 `@rest.List` 作第三个元素时，
    # 调用方 `my ($cap, $enc, @files) = …` 会把整个 List 塞进 @files[0]，
    # 于是 `cat a b` 把两个路径拼成一个（"文件不存在: a b"）。
    ($cap, $enc, |@rest.List);
}

# 1.24.2 / ADR-0089：`文件:行号` / `文件:起-止` 定位。
# 1.29.0：逻辑提升为 Rakuish::Search::split-loc（公共函数），这里只转发，
# 保证 REPL 命令层与 DSL 层同一套语法。
method !split-loc(Str $arg --> List) {
    require Rakuish::Search;
    Rakuish::Search::split-loc($!sys, $arg);
}

method !cmd-cat(@args --> Result) {
    require Rakuish::REPL::Highlight;
    require Rakuish::Search;
    # 0.161.0 / ADR-0077：--color 强制、--no-color 关闭；默认只在交互终端
    # 且会话开着颜色时，对 Raku 系扩展名着色（管道 / 重定向里绝不掺 ANSI）。
    my Bool $want-color = False;
    my Bool $no-color   = False;
    my @clean;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s eq '--color' || $s eq '--colour' { $want-color = True; next }
        if $s eq '--no-color' || $s eq '--no-colour' { $no-color = True; next }
        @clean.push($a);
    }
    my ($cap, $enc, @files) = self!split-read-opts(@clean);
    return self!err('cat', '用法: cat [--color|--no-color] [--max-bytes=N] [--enc=编码] 文件...') unless @files.elems;
    return self!err('cat', '--max-bytes 需要正整数（支持 K/M/G）')
        if $cap.defined && $cap <= 0;
    my Bool $paint = $want-color || (! $no-color && $.color && $.tty);
    my Str $text = '';
    for self!expand-globs(@files) -> $p {
        my @loc = self!split-loc($p.Str);
        if @loc.elems {
            # 1.27.0：@loc 恒为五元组 (file, from, to, col-from, col-to)。
            # 之前的 `(@loc, 0, 0, 0, 0)[0..4].list` 把 @loc 当单个元素，
            # $fp 绑到整个 List、$from 恒 0，定位分支永远走不到（t/10 定位用例）。
            my ($fp, $from, $to, $cf, $ct) = @loc;
            if $from > 0 {
                my %o = :enc($enc // 'utf-8');
                %o<col-from> = $cf if $cf > 0;
                %o<col-to>   = $ct if $ct > 0;
                my $snip = try { Rakuish::Search::snippet($fp, $from, $to, |%o) };
                return self!err('cat', $!.message) unless $snip.defined;
                $text ~= $snip ~ "\n";
                next;
            }
            my $v = $cap.defined
                ?? (try { $!sys.read($p, :max-bytes($cap), :enc($enc // 'utf-8')) })
                !! (try { $!sys.read($p, :enc($enc // 'utf-8')) });
            $text ~= $v.Str if $v.defined;
            next;
        }
        my $v = $cap.defined
            ?? (try { $!sys.read($p, :max-bytes($cap), :enc($enc // 'utf-8')) })
            !! (try { $!sys.read($p, :enc($enc // 'utf-8')) });
        unless $v.defined {
            my Str $msg = $!.message;
            # 0.102.0：底层只说 Raku 调用（read(..., :max-bytes(N))），但用户敲的是
            # cat/read，直接告诉他本命令也能抬。
            $msg ~= "\n  · 本命令也能抬：cat --max-bytes=64M {$p}"
                if $msg.contains('读取超限');
            return self!err('cat', $msg);
        }
        my Str $chunk = $v.Str;
        if $paint {
            my Str $ext = $p.IO.extension.lc;
            my Bool $rakuish = $ext eq 'raku' || $ext eq 'rakumod'
                            || $ext eq 'rakutest' || $ext eq 'rakupod';
            $chunk = Rakuish::REPL::Highlight::highlight-source($chunk, :pod($ext eq 'rakupod')) if $rakuish;
        }
        $text ~= $chunk;
    }
    self!ok('cat', $text, :out($text));
}

method !cmd-read(@args --> Result) {
    require Rakuish::Search;
    return self!err('read', '用法: read [--max-bytes=N] [--enc=编码] 文件...')
        unless @args.elems;
    my ($cap, $enc, @files) = self!split-read-opts(@args);
    return self!err('read', '--max-bytes 需要正整数（支持 K/M/G）')
        if $cap.defined && $cap <= 0;
    my Str $text = '';
    for self!expand-globs(@files) -> $p {
        my @loc = self!split-loc($p.Str);
        if @loc.elems {
            # @loc 恒为五元组 (file, from, to, col-from, col-to)。
            my ($fp, $from, $to, $cf, $ct) = @loc;
            if $from > 0 {
                my %o = :enc($enc // 'utf-8');
                %o<col-from> = $cf if $cf > 0;
                %o<col-to>   = $ct if $ct > 0;
                my $snip = try { Rakuish::Search::snippet($fp, $from, $to, |%o) };
                return self!err('read', $!.message) unless $snip.defined;
                $text ~= $snip ~ "\n";
                next;
            }
            my $v = $cap.defined
                ?? (try { $!sys.read($p, :max-bytes($cap), :enc($enc // 'utf-8')) })
                !! (try { $!sys.read($p, :enc($enc // 'utf-8')) });
            $text ~= $v.Str if $v.defined;
            next;
        }
        my $v = $cap.defined
            ?? (try { $!sys.read($p, :max-bytes($cap), :enc($enc // 'utf-8')) })
            !! (try { $!sys.read($p, :enc($enc // 'utf-8')) });
        unless $v.defined {
            my Str $msg = $!.message;
            $msg ~= "\n  · 本命令也能抬：read --max-bytes=64M {$p}"
                if $msg.contains('读取超限');
            return self!err('read', $msg);
        }
        $text ~= $v.Str;
    }
    self!ok('read', $text, :out($text));
}

# 1.27.0 前曾有 seek rows 管道（`seek t:x | read`），1.28.0 起内建命令
# 不再有 `|` 管道（设计里只在 `!` 外部命令里实现）；read 直接读文件或定位。

# 所有「改当前目录」的入口都过这里：cd / pushd / popd / bookmark go。
# 只此一处更新 prev-cwd，cd - 才不会和目录栈各说各话。
method !change-dir(Str $target, Str $op = 'cd' --> Result) {
    my $old = $!sys.cwd;
    my $p = try { $!sys.cd($target) };
    return self!err($op, $!.message) unless $p.defined;
    $!prev-cwd = $old;
    self!ok($op, $p, :out(''));
}

method !cmd-cd(@args --> Result) {
    return self!err('cd', '用法: cd [目录|-]') if @args.elems > 1;
    my Str $target;
    if @args.elems == 0 {
        $target = (try { $*HOME.Str }) // '';
        return self!err('cd', '无法确定 HOME') unless $target.chars;
    }
    elsif @args[0] eq '-' {
        return self!err('cd', '没有上一个目录') unless $!prev-cwd.defined;
        $target = $!prev-cwd.Str;
    }
    else {
        $target = self!expand-home(@args[0].Str);
    }
    self!change-dir($target, 'cd');
}

# ── 0.75.0 / ADR-0012 §3：doc 内省 ─────────────────────────────────
# 1.38.8：接入 Rakuish::Doc 的 DSL 目录——REPL 的 doc 也能查 DSL 函数/类用法：
#   doc dsl [过滤]    DSL 总览（同 rakuish doc dsl）
#   doc dsl <名字>    单个 DSL 函数/类的签名、参数、返回、示例
#   doc cmd <命令名>  只看 Shell / 会话命令的 usage()
#   doc <名字>        DSL 条目（若有）→ Shell 命令 usage → 元对象内省
method !cmd-doc(@args --> Result) {
    require Rakuish::REPL::Introspect;
    require Rakuish::Doc;
    return self!ok('doc', 'doc', :out(self.usage('doc'))) unless @args.elems;
    my Str $first = @args[0].Str;

    if $first eq 'dsl' {
        if @args.elems >= 2 {
            my Str $arg = @args[1].Str;
            my $e = Rakuish::Doc::dsl-entry($arg);
            if $e.defined {
                return self!ok('doc', $arg, :out(Rakuish::Doc::render-dsl-entry($e)));
            }
            my Str $idx = Rakuish::Doc::render-dsl-index($arg);
            return self!ok('doc', $arg, :out($idx)) if $idx.chars;
            return self!err('doc', "未找到匹配的 DSL 导出或分类: {$arg}（用 `doc dsl` 看总览）");
        }
        return self!ok('doc', 'dsl', :out(Rakuish::Doc::render-dsl-index()));
    }
    if $first eq 'cmd' || $first eq 'command' {
        return self!err('doc', '用法: doc cmd <命令名>') if @args.elems != 2;
        my Str $n = @args[1].Str;
        my Str $u = self.usage($n);
        return self!ok('doc', $n, :out($u.trim-trailing)) if $u.chars;
        return self!err('doc', "未找到命令用法: {$n}");
    }
    return self!err('doc', '用法: doc <名字|dsl [过滤]|cmd <命令名>>') if @args.elems != 1;
    my Str $name = $first;

    my $de = Rakuish::Doc::dsl-entry($name);
    my Str $usage = self.usage($name).trim-trailing;
    if $de.defined {
        my Str $text = Rakuish::Doc::render-dsl-entry($de);
        if $usage.chars {
            $text ~= "\n\n── 同名 Shell 命令用法（`doc cmd {$name}`）──\n" ~ $usage;
        }
        return self!ok('doc', $name, :out($text));
    }
    return self!ok('doc', $name, :out($usage)) if $usage.chars;
    my %info = Rakuish::REPL::Introspect::introspect($name);
    return self!err('doc', %info<reason>) unless %info<ok>;
    self!ok('doc', $name, :out(%info<text>));
}

# ── 0.75.0 / ADR-0012 §4：目录栈与书签 ─────────────────────────────
method !cmd-pushd(@args --> Result) {
    return self!err('pushd', '用法: pushd 目录') unless @args.elems == 1;
    my $old = $!sys.cwd;
    my $r = self!change-dir(self!expand-home(@args[0].Str), 'pushd');
    return $r unless $r.ok;
    @!dir-stack.push($old);
    self!ok('pushd', $!sys.cwd, :out("入栈 $old（" ~ @!dir-stack.elems ~ ' 层）'));
}

method !cmd-popd(@args --> Result) {
    return self!err('popd', '用法: popd') if @args.elems;
    return self!err('popd', '目录栈为空') unless @!dir-stack.elems;
    my Str $target = @!dir-stack.pop.Str;
    my $r = self!change-dir($target, 'popd');
    return $r unless $r.ok;
    self!ok('popd', $!sys.cwd, :out("返回 $target"));
}

method !cmd-dirs(@args --> Result) {
    return self!err('dirs', '用法: dirs') if @args.elems;
    my @lines = @!dir-stack.kv.map(-> $i, $path { "$i: {$path.Str.subst(:g, '\\', '/')}" });
    @lines.push(@!dir-stack.elems ~ ': ' ~ $!sys.cwd.Str.subst(:g, '\\', '/') ~ '  (当前)');
    self!ok('dirs', @lines.List, :out(@lines.join("\n")));
}

method !cmd-bookmark(@args --> Result) {
    my Str $help = '用法: bookmark add NAME [DIR] | list | go NAME | del NAME';
    return self!err('bookmark', $help) unless @args.elems >= 1;
    my Str $sub = @args[0].Str;
    given $sub {
        when 'add' {
            return self!err('bookmark', $help)
                unless @args.elems == 2 || @args.elems == 3;
            my Str $name = @args[1].Str;
            return self!err('bookmark', '书签名字只能是字母/数字/下划线')
                unless $name ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* $/;
            my Str $dir = @args.elems == 3
                ?? self!expand-home(@args[2].Str) !! $!sys.cwd.Str;
            %!bookmarks{$name} = $dir;
            return self!ok('bookmark', $dir, :out("书签 $name → {$dir.subst(:g, '\\', '/')}"));
        }
        when 'list' {
            return self!err('bookmark', $help) if @args.elems > 1;
            my @lines = %!bookmarks.keys.sort.map({
                $_ ~ ' → ' ~ %!bookmarks{$_}.Str.subst(:g, '\\', '/')
            });
            return self!ok('bookmark', @lines.List,
                           :out(@lines.elems ?? @lines.join("\n") !! '（没有书签）'));
        }
        when 'go' {
            return self!err('bookmark', $help) unless @args.elems == 2;
            my Str $name = @args[1].Str;
            return self!err('bookmark', "没有书签: $name")
                unless %!bookmarks{$name}:exists;
            my Str $dir = %!bookmarks{$name}.Str;
            my $r = self!change-dir($dir, 'bookmark');
            return $r unless $r.ok;
            return self!ok('bookmark', $!sys.cwd, :out("→ {$dir.subst(:g, '\\', '/')}"));
        }
        when 'del' {
            return self!err('bookmark', $help) unless @args.elems == 2;
            my Str $name = @args[1].Str;
            return self!err('bookmark', "没有书签: $name")
                unless %!bookmarks{$name}:exists;
            %!bookmarks{$name}:delete;
            return self!ok('bookmark', $name, :out("已删除书签 $name"));
        }
        default {
            return self!err('bookmark', $help ~ "；未知子命令: $sub");
        }
    }
}

# 0.77.0：索引由 COMMAND-GROUPS 生成，不再手写名单 —— 手写名单正是
# `hint` / `plugin` 被漏掉的地方（它们有 usage，却不在任何一张表里）。
# 命令名清单的对外视图（0.77.0 / ADR-0015 §2）。
# 渲染层要判「这个 op 是不是 Shell 薄层的」，以前在 Session 里另抄一份名单，
# 0.75 新增的 doc / pushd / popd / dirs / bookmark 因此一直没跟上。
# 从这里取，抄写点归零。
method command-names(--> List)       { COMMANDS.List }
method shell-command-names(--> List) { SHELL-COMMANDS.List }
# 0.132.0 / §4.6：DSL 的 help() 也读这张表（懒加载，type object 上调即可，
# 两个方法都不碰实例状态）。
method command-groups(--> Hash)      { COMMAND-GROUPS }
method command-summary(Str $cmd --> Str) {
    my @lines = self.usage($cmd).lines.map(*.trim).grep(*.chars).List;
    return '' unless @lines.elems;
    # 第一行是「用法: ...」，第二行才是给人看的一句话说明。
    @lines.elems > 1 ?? @lines[1] !! @lines[0];
}

method !help-index(--> Str) {
    my sub block(Str $title, @names --> Str) {
        my @lines;
        my @cur;
        # 0.89.0：宽度已知就按真实终端折行（原本硬编码 62 —— 40 列终端会溢出，
        # 120 列终端又白白浪费半屏）。未知时保持 62，与手写版观感一致。
        my Int $limit = $!width > 0 ?? (($!width - 4) max 32) !! 62;
        my Int $width = 0;
        for @names -> $n {
            # 按累计宽度折行，保持和手写版一致的 4 空格缩进观感。
            if @cur && $width + $n.chars + 1 > $limit {
                @lines.push('  ' ~ @cur.join(' '));
                @cur = ();
                $width = 0;
            }
            @cur.push($n);
            $width += $n.chars + 1;
        }
        @lines.push('  ' ~ @cur.join(' ')) if @cur;
        $title ~ ":\n" ~ @lines.join("\n");
    }

    my Str $shell   = block('Shell 日常命令', COMMAND-GROUPS<shell>);
    my Str $session = block('会话级命令', COMMAND-GROUPS<session>);
    my Str $api     = block('Raku / 文件 API', COMMAND-GROUPS<api>);

    # 0.132.0 / §4.6：插件 / 用户注册的命令也要出现在 help 里（以前两套表
    # 都不列它们，插件命令等于隐形）。
    my @extra = $!commands.defined
        ?? $!commands.names.grep({ !($_ (elem) COMMANDS) }).List
        !! ().List;
    my Str $extra = @extra.elems
        ?? "\n\n" ~ block('插件 / 已注册命令', @extra)
        !! '';

    # 注意 `{ ... }` 不能写进双引号串：Raku 会把 `{...}` 当代码块求值，
    # 而 `...` 是 stub 操作符 —— 直接抛 "Stub code executed"。用 q[] 保住字面量。
    my Str $text = $shell ~ "\n\n" ~ $session ~ "\n\n" ~ $api ~ $extra ~ "\n\n"
    ~ "计时（Raku 原生，不是 magic）:\n"
    ~ q[  timed { ... } / bench({ ... }, :repeat(5)) / perf] ~ "\n\n"
    ~ "符号输入（Ctrl-X）:\n"
    ~ q[  按 Ctrl-X 进入，输入名字后 Enter / Tab 插入；码表见 `help unicode`。] ~ "\n\n"
    ~ "用 `help <命令>` 或 `<命令> --help` 查看具体参数。";

    # 命令块已经按名字折过行，但**散文行**（计时示例、结尾提示）是整句，
    # 窄终端下照样溢出。最后统一按空格折一遍：续行缩进 2，和命令块同观感。
    my Int $limit = $!width > 0 ?? (($!width - 4) max 32) !! 0;
    return $text unless $limit > 0;

    my @out;
    for $text.lines -> $line {
        if $line.chars <= $limit {
            @out.push($line);
            next;
        }
        # 保留原缩进：散文行以两个空格开头，折行后不该把缩进吃掉。
        my Str $indent = $line ~~ /^ (\s*) / ?? $0.Str !! '';
        my Str $cur = '';
        for $line.split(' ', :skip-empty) -> $word {
            if $cur.chars && $cur.chars + 1 + $word.chars > $limit {
                @out.push($cur);
                $cur = $indent ~ '  ' ~ $word;
            }
            else {
                $cur = $cur.chars ?? $cur ~ ' ' ~ $word !! $indent ~ $word;
            }
        }
        @out.push($cur) if $cur.chars;
    }
    @out.join("\n");
}

# `help unicode` —— 符号输入模式的码表与规则。
# 名字 / 字符从 Rakuish::REPL::UnicodeInput 取，分类顺序来自 SYMBOL-GROUPS，
# 不在 help 里另抄一份，避免源码 / MANUAL / help 三处漂移。
method !unicode-help(--> Str) {
    require Rakuish::REPL::UnicodeInput;
    my Int $limit = $!width > 0 ?? (($!width - 2) max 40) !! 78;
    my @blocks;
    my $groups = ::("Rakuish::REPL::UnicodeInput::SYMBOL-GROUPS");
    for $groups.list -> $g {
        my @lines;
        my Str $cur = '  ';
        for $g.value -> $n {
            my Str $entry = "{$n} {%Rakuish::REPL::UnicodeInput::SYMBOLS{$n}}";
            if $cur.chars > 2 && $cur.chars + 3 + $entry.chars > $limit {
                @lines.push($cur);
                $cur = '  ' ~ $entry;
            }
            else {
                $cur ~= ($cur.chars > 2 ?? '   ' !! '') ~ $entry;
            }
        }
        @lines.push($cur) if $cur.chars > 2;
        @blocks.push("{$g.key}（{$g.value.elems}）\n" ~ @lines.join("\n"));
    }
    my Str $head = q:to/UNIHELP/;
    用法: help unicode [名字]
      Ctrl-X 符号输入模式：当前行与光标位置暂存，缓冲区换成 `\`；输入名字后
      Enter / Tab 把字符插入原光标位置并恢复原行；Esc / Ctrl-C / 再按 Ctrl-X 取消。
      名字精确优先，再按小写回退（Gamma → Γ，GAMMA → γ）；未知名字不报错，
      原样插入 `\名字`；空名字等同取消；密码输入拒绝进入；模式不跨行。
      范围：集合 / 逻辑、数学、箭头、希腊字母、Emoji；不做十六进制码位输入。
      按分类列出（名字 + 插入的字符）：
    UNIHELP
    $head ~ "\n" ~ @blocks.join("\n\n")
        ~ "\n\n  查单个名字：`help unicode <名字>`；"
        ~ "分组完整表见 docs/MANUAL.md 的「Unicode 符号输入」。";
}

method usage(Str $cmd --> Str) {
    given $cmd {
        when 'cd' { q:to/USAGE/
        用法: cd [目录|-]
          cd           回到 $*HOME
          cd ..        上一级
          cd -         上一个目录
          cd ~/x       展开家目录
        USAGE
        }
        when 'pwd' { "用法: pwd [-L|-P]\n  显示当前会话目录（当前实现两种都等价）" }
        when 'clear' { "用法: clear\n  清屏；非 TTY 下不输出控制码" }
        when 'history' { "用法: history\n  显示本会话已执行的命令行（带编号）" }
        when 'who' { "用法: who [-l]\n  列出本会话的变量名；-l 连类型/大小与声明一起看（等价 whos）" }
        when 'whos' { "用法: whos\n  变量 + 声明的总览表（who -l 的别名）" }
        when 'forget' { "用法: forget [--all] 变量...\n  删除跨格变量：\$x / \@a / %h（带不带 sigil 都行）\n  --all  清空全部变量（不动声明、Out、history、环境变量）" }
        when 'rerun' { "用法: rerun [n]\n  重跑历史里的第 n 条（负数从末尾算；不带参数 = 上一条）\n  编号用 history 查；重跑会计入 Out[n]" }
        when 'recall' { q:to/RECALLUSE/
        用法: recall [n]
          把历史里的第 n 条放回输入行（负数从末尾算；不带参数 = 上一条）
          编号与 rerun 相同（用 history 查）；只回显与预填，不执行
          要直接重跑用 rerun n；放回后可以在下一行改一个字再执行
        RECALLUSE
        }
        when 'errors' { q:to/ERRUSE/
        用法: errors [short|full]
          不带参数：显示当前错误显示分级
          short（默认）：一行「类型: 消息（第 N 格第 M 行）」，不跟 backtrace
          full：同一行 + 完整回放帧（等价 repl.trace = True）
          类型分三种：编译错误 / 运行错误 / 被拒绝（X::Rakuish::* 自己判定的失败）
        ERRUSE
        }
        when 'source' { q:to/SRCUSE/
        用法: source <文件> [参数...]
          在当前会话里执行脚本文件（shell 的 source / IPython 的 %run）：
          脚本能看到会话的变量，文件里的 sub / class / use / 顶层 my 也留在会话里
          参数进 @*ARGS；给了参数且文件里有 sub MAIN 时会调用它
          脚本内部的行不占 Out[n] / history；错误按 文件:行 报出
        SRCUSE
        }
        when 'run' { q:to/RUNUSE/
        用法: run <脚本> [参数...]
          把脚本当独立 Raku 程序在子进程里执行（预加载 DSL），输出回显在会话中
          与 `rakuish run <脚本>` 相同：use v6 / =finish / $*PROGRAM / MAIN 都是
          真脚本语义；参数进 @*ARGS
          与 source 的分工：source 在**当前会话**里执行、共享变量；run 是干净
          的独立进程，脚本内部状态不回灌会话
          函数形态：run('x.raku', 'arg')；其它参数形态仍交给内建 run
        RUNUSE
        }
        when 'cells' { q:to/CELLUSE/
        用法: cells [--json|--text] [<文件|->]
          不带参数：列出本会话的格记录（编号 / 状态 / 耗时 / 输入）
          --text  导出可重放脚本：只写输入，可直接 `rakuish 文件` 或 `source 文件`
          --json  导出结构化记录：input / rendered / ok / op / code / ms / index
          `-` 代替文件名 = 打到 stdout；格数上限 500（最近的）；与 log 开关无关
        CELLUSE
        }
        when 'paste' { q:to/PASTUSE/
        用法: paste
          读 stdin 直到一行恰为 -- （或 Ctrl-D / EOF），把整段源码当一个格执行
          适合粘贴带空行 / 缩进块的 class、multi sub、for 循环；引擎 / notebook 模式下不可用
        PASTUSE
        }
        when 'store' { q:to/STOREUSE/
        用法: store [-r|-d|-l] [--clear] [-f 文件] [名字...]
          不带模式：把变量存进库（跨会话、跨目录；默认 $*HOME/.rakuish/store.json）
          -l（--list）：库里有什么（名字 / 类型 / 长度 / 保存时间）
          -r（--recall）：从库里读回变量；名字不带 sigil 时自动找唯一匹配
          -d（--delete）：从库里删掉；--clear：清空库
          拒绝: 闭包 / 连接句柄 / 进程 / 锁 / 超大值 —— 会给出具体理由，不静默跳过
        STOREUSE
        }
        when 'hint' { "用法: hint [输入行]\n  查看该输入的上下文提示；不带参数查上一格\n  config set hints on|off 控制 TTY 下自动显示" }
        when 'plugin' { "用法: plugin [list|load PATH|unload NAME|info NAME]\n  加载显式本地 Raku 插件（返回 Command 对象）；需 config set plugins on\n  加载即执行本地 Raku 代码，只加载可信文件；Agent 不开放" }
        when 'which' { "用法: which 命令\n  查 Shell 内置或 PATH 上的外部命令" }
        when 'version' { "用法: version\n  显示当前 Rakuish 版本（同 rakuish --version）" }
        when 'alias' { "用法: alias [name=command]\n  查看或设置会话别名（写入 ~/.rakuish-config.json）" }
        when 'unalias' { "用法: unalias name\n  删除别名" }
        when 'config' { "用法: config [get KEY|set KEY VALUE|unset KEY]\n  查看/修改会话配置\n  常用键：color / prompt-style / theme（default|light|bright|mono）/ edit-mode / banner / clock / timing" }
        when 'features' { "用法: features\n  列出功能包及其开关状态（on/off），* 表示与内置默认不同" }
        when 'enable' { "用法: enable NAME[,NAME...]\n  启用功能包并立即加载（写入 ~/.rakuish-config.json 的 features 段）" }
        when 'disable' { "用法: disable NAME[,NAME...]\n  停用功能包并隐藏其命令（不卸载已加载的模块）" }
        when 'hook' { "用法: hook [add EVENT CODE|clear EVENT|run EVENT]\n  管理启动等事件 hook（写入配置）" }
        when 'explore' { "用法: explore [路径]\n  分页查看上一格 Table，或从 JSON/CSV/目录加载" }
        when 'set' { "用法: set [-e|+e] | set -o NAME | set +o NAME | set -o\n  errexit（同 -e）· histexpand · noglob · noexpand · xtrace\n  不带参数或 -o 单独出现时列出全部选项" }
        when 'jobs' { "用法: jobs\n  列出本会话通过 sys.spawn 启动的后台进程" }
        when 'ls' {
            q:to/USAGE/
        用法: ls [选项] [路径...]
          -a, -A        显示隐藏项
          -l            长格式（类型/权限/大小/日期/名称）
          -h            人类可读大小（配合 -l）
          -F, -p        目录后加 /
          -R            递归
          -t            按修改时间排序
          -S            按大小排序
          -r            反向排序
          -d            只列目录本身
          -1            一行一个
          --json        输出结构化 JSON（name/type/size/modified/path）
        USAGE
        }
        when 'open' { "用法: open [--raw] [--external] [--net] [--limit N] 文件|URL\n  .json → Record/Table；.csv → Table；.parquet/.pq → Table（必须 --external）；\n  .arrow/.feather/.ipc → Table（内置解析，二进制，不支持 --raw）；其它按文本\n  --net URL 输入（http/https）：需在 ~/.rakuish-config.json 的 net.hosts 声明主机；\n        默认只允许 https，下载到 root/.rakuish-tmp 后按扩展名解析，读完即删\n  --limit N 只取前 N 行（大 CSV/Parquet 在 DuckDB 里就截断，物化前生效；0 = 不限）\n  CSV 方言参数只在 Raku 层：open-data(path, :allow-external, :csv-options(...))" }
        when 'chart' { "用法: chart [--type bar|line|scatter|hist] [--x 列] [--y 列]\n            [--title 文本] [--out 路径] [--no-open] [--bins N] [--limit N]\n            [--text|--format text|--to html|svg|png|dumb] [--backend auto|native|gnuplot|py|terminal|plotext] 文件\n  读 .csv/.json 表格，选后端渲染并用默认浏览器打开（dumb 直接在终端看）。\n  --type   bar（默认）/ line / scatter / hist（直方图，配 --bins，默认 10）\n  --x      分类 / 数值 x 列（默认取第一个非数值列；没有就用行号）\n  --y      数值列（默认取第一个 int/num 列）\n  --out    输出路径（默认 .rakuish-charts/chart-<时间>-<pid>.<按格式定>）\n  --no-open 只生成文件不打开（无头 / 测试）\n  --text   终端 ASCII 图（Text::Plot，不落盘不开浏览器；需 zef install Text::Plot）\n  --format / --to  输出形态：text（= --text）/ html（默认，native）/ svg / png / dumb\n  --backend  选渲染后端：auto（默认，按能力+优先级）/ native（内置手写 SVG，零依赖）\n             / gnuplot（需装 gnuplot，支持 png/svg/dumb）/ py（需 matplotlib，支持 png/svg）\n             / terminal（纯 Raku 终端图，需 Text::Plot，支持 dumb）\n             / plotext（需 python+plotext，支持 dumb）\n             显式指定的后端不可用或不支持该格式时直接报错，不会静默换后端。\n  --limit  N 只取前 N 行\n  内存值请用表达式形态：chart(\$t) / chart([\{...\}]) / chart(\{x=>[..]\}) /\n  chart(\{a=>1,b=>2\}) / chart([1,2,3])；无括号的 chart \$t 会被当成文件名。\n  表达式加 :text 直接在终端出图：chart(\$t, :text)；出 png：chart(\$t, :to<png>)" }
        when 'cat' { "用法: cat [--color|--no-color] [--max-bytes=N] [--enc=编码] 文件...\n  原样输出文件内容；Raku 系扩展名（.raku / .rakumod / .rakutest / .rakupod）在交互终端自动着色，--color 强制、--no-color 关闭。\n  文件:行号 / 文件:起-止 显示该行前后各 5 行（带行号，适合 seek 的 path:line）。\n  N 支持 K/M/G（默认上限 1 MiB）。\n  编码默认 utf-8；GBK/GB2312 用 --enc=gbk（内部按 gb18030 解码）" }
        when 'head' { "用法: head [-n N] 文件\n  输出前 N 行（默认 10）" }
        when 'tail' { "用法: tail [-n N] [-f|--follow] 文件\n  输出后 N 行（默认 10；-n 0 只看新增）\n  -f 轮询跟随新增内容，Ctrl-C 停止；截断 / 轮转替换后从新内容继续\n  跟随的行实时显示，不重复进结果" }
        when 'echo' { "用法: echo [-n] 文字...\n  输出参数，空格分隔；参数中的 \$NAME 按会话 env 展开" }
        when 'mkdir' { "用法: mkdir [-p] 目录...\n  创建目录" }
        when 'touch' { "用法: touch 文件...\n  文件不存在时创建空文件" }
        when 'cp' { "用法: cp [-r] 源 目标\n  -r, -R 复制目录树" }
        when 'mv' { "用法: mv 源 目标\n  移动/重命名；目标存在时覆盖" }
        when 'rm' { "用法: rm [-r] [-f] [-n] 路径...\n  -r, -R 递归\n  -f 不存在也成功\n  -n dry-run" }
        when 'stat' { "用法: stat 路径\n  显示 path/type/size/mode/modified" }
        when 'export' { "用法: export KEY=VALUE...\n  写入会话 env" }
        when 'unset' { "用法: unset KEY...\n  删除会话 env 变量" }
        when 'glob' {
            '用法: glob 模式 [目录]' ~ "\n"
              ~ '  * 不跨目录；? 单字符；**/ 任意深度；[a-z] 字符集；{a,{b,c}} 嵌套 brace' ~ "\n"
              ~ '  反斜杠转义请写 Raku glob(...)；Shell 薄层会把 \ 当转义前缀吃掉'
        }
        when 'grep' { "用法: grep [-inv] [-F|-E] 模式 文件...\n  -i 忽略大小写\n  -n 行号\n  -v 反向匹配\n  -F 字面量，-E 正则（默认）\n  按行流式扫描，大文件不受 1 MiB 读取上限" }
        when 'wc' { "用法: wc [-l] [-w] [-c] 文件...\n  -l 行数，-w 词数，-c 字符数" }
        when 'read' { "用法: read [--max-bytes=N] [--enc=编码] 文件...\n  原样读取文本文件（与 cat 同源）；N 支持 K/M/G。\n  文件:行号 / 文件:起-止 显示该行前后各 5 行（带行号，适合 seek 的 path:line）。\n  编码默认 utf-8；GBK/GB2312 用 --enc=gbk。二进制请用 sys.read(路径, :bin)" }
        when 'write' { "用法: write(路径, 数据) [:append] [:mkdir] [:backup] [:atomic]\n  Raku 调用（不是 shell 命令，不支持 > 重定向）；写入文件，默认原子替换" }
        when 'append' { "用法: append(路径, 数据)\n  Raku 调用；追加写入，不宣称原子" }
        when 'exec' { "用法: exec 程序 [参数...]\n  argv-only，不经过 shell；返回 Result" }
        when 'env' { "用法: env\n  显示会话环境变量（KEY=VALUE）" }
        when 'ls-table' { "用法: ls-table [路径]\n  返回 Rakuish::Data::Table（name/type/size/modified/path）" }
        when 'open-data' { "用法: open-data 文件|URL [--raw] [:allow-external] [:allow-network] [:csv-options]\n  .parquet/.pq 需 :allow-external；.arrow/.feather/.ipc 走内置解析（无需开关）；\n  .csv + :allow-external 可传 delimiter/quote/escape/header/skip/all-varchar/nullstr；\n  http(s) URL 需 :allow-network，且主机在 ~/.rakuish-config.json 的 net.hosts 白名单" }
        when 'save-data' { "用法: save-data 文件 值 [:allow-external] [:csv-options] [:batch-size=N]\n  按扩展名写 JSON/CSV/Parquet/Arrow（.arrow/.feather/.ipc）；\n  Arrow 可用 :batch-size=N 分多个 RecordBatch 写；\n  写出方言仅支持 delimiter/quote/escape/header/nullstr" }
        when 'stream' { "用法: stream 值 [:format<lines|csv|tsv|json|jsonl|pattern>] [:pattern(正则)] [:names(...)]\n  结构化管道的入口：文本 / Result / Table / Cursor → 惰性记录流\n  阶段：.where .select .sort-by .unique .count-by .group-by .limit .skip .add-column .drop .map\n  两条流：.zip(另一条) .join(另一条, :on<列>, :how<inner|left|right|outer>)\n  收拢：.interleave(另一条, :shortest) .append(另一条)（每行原样、不改列名）\n  出口：.table .text .json .csv .lines .count .sum .exec（边算边写 stdin） .tee(路径)" }
        when 'timed' { q[用法: timed { ... } [:repeat(N)]] ~ "\n  计时一次（或 N 次）并返回 Result（value / elapsed / op）" }
        when 'bench' { q[用法: bench({ ... }, :repeat(5))] ~ "\n  重复计时取平均，返回 Result；与 timed 同一套口径" }
        when 'sql' { "用法: sql(\$t, 'select ...') 或 sql(名字 => \$t, 'select ...')\n  用 DuckDB 对 Table 执行 SQL 并返回 Table（需 DB::DuckDB / Duckula）" }
        when 'bg-exec' { "用法: bg-exec('命令', 参数...)\n  POSIX-only：后台起作业并立即返回 Result，job id 在 .value<job>。\n  子进程继承真终端、自成进程组；Windows 返回 code=127。" }
        when 'bg-jobs' { "用法: bg-jobs()\n  列出当前后台作业，返回 Table（id/state/exe/cmd/pid/pgid/exit/since）。\n  注意与文本命令 `jobs`（捕获式后台）区分。" }
        when 'fg' { "用法: fg(job-id)\n  把后台作业带回前台并等待；Ctrl-Z 停住时归还前台并返回 state=stopped，不卡死。\n  job-id 来自 bg-exec().value<job>。" }
        when 'bg' { "用法: bg(job-id)\n  让已挂起（stopped）的作业在后台继续（SIGCONT），不切前台。" }
        when 'open-db' { "用法: open-db(':memory:'|:file:', :engine<duckdb|sqlite>, :!read-only, :!safe)\n  注册会话 Engine 供 describe / SQL 补全用；duckdb 需 zef install DB::DuckDB:ver<1.2.2+>,\n  sqlite 需 DB::SQLite。受控引擎默认只读、禁外部文件。" }
        when 'tty-exec' { "用法: tty-exec('命令', 参数...)\n  TTY 直通运行交互式子进程：继承真终端、前台进程组交接、无 30s 超时。\n  POSIX 用 tcsetpgrp 切前台；适合嵌套 REPL / 编辑器。" }
        when 'pty-exec' { "用法: pty-exec('命令', 参数...)\n  在伪终端里跑子进程并捕获输出（与 tty-exec 的直通不同）。\n  返回 Result，stdout 在 .out，适合要看 TTY 行为的程序。" }
        when 'peach' { "用法: peach(@items, &code, :degree(4))\n  并行 map：按 degree 并发处理列表，保持输入顺序返回结果。" }
        when 'recent' { "用法: recent(7, 'md', :path('.'))\n  列出指定路径下最近改动过的 .md 文件（按扩展名过滤），返回路径列表。" }
        when 'describe' { "用法: describe [表名]\n  返回结构化 Table（name/type/nullable/non_null/distinct/total/sample）\n  无参数摘要上一格 Table；有参数需先 open-db(...)" }
        when 'perf' { "用法: perf [N]\n  显示最近 N 格耗时（默认 10，上限 200）与平均/最慢；耗时由 prompt 同源数据记录" }
        when 'tb' { "用法: tb\n  回放上一格异常的异常族 / 消息 / backtrace（含源码行）\n  repl.bt=False 关闭记录，repl.trace=True 出错时自动打印" }
        when 'debug' { "用法: debug [脚本 [参数…]]\n  不带参数：同 tb，回放上一格失败位置（IPython 的 %debug 层次）\n  带脚本： 启动单步调试器（rakuish debug app.raku），在调试会话里用\n           b/s/n/f/c/p/l/bt 等命令；详见 docs/DESIGN-DEBUGGER.md" }
        when 'seek' { "用法: seek [过滤器…] [选项]\n  过滤器（可组合，AND）: t:文本 · tr:正则 · f:文件名（字面/glob） ·\n    fr:文件名正则 · e:raku,rakumod（OR） · p:路径 · pr:路径正则 ·\n    g:路径 glob · z:模糊路径\n  选项: -t/-f/-e/-g/-p/-z 取下一参数 · -r 正则 · -F 字面 ·\n    -i/-s 忽略/区分大小写（默认忽略） · -w 整词 · -a 含隐藏 ·\n    -l N 条数（默认 200） · --max-files N · --max-bytes N ·\n  引擎：自动 rg→rak→builtin 降级（v1.26.0 起无 --engine；\n    RAKUISH_SEEK_ENGINE=rg|rak|builtin 可强制）\n  有内容过滤器时输出 path:line:text，否则输出文件路径" }
        when 'backtrace' { "用法: backtrace\n  tb 的长名字；两个名字走同一个实现" }
        when 'gprof' { "用法: gprof <脚本> [参数…]\n  独立子进程里用 Grammar::Profiler::Simple 跑脚本，结束后按耗时降序列出\n  每条 grammar 规则的 calls、累计耗时与占比（需 zef install Grammar::Profiler::Simple）" }
        when 'gdebug' { "用法: gdebug <脚本> [参数…]\n  独立子进程里用 Grammar::Debugger 交互调试 grammar 规则（回车单步，q 退出）\n  需 zef install Grammar::Debugger" }
        when 'rxdebug' { "用法: rxdebug <正则> <文本>\n  用 Grammar::Tracer 打印单条正则的匹配过程，最后给出 MATCH / NO MATCH\n  整段匹配（等价于 ^...\$）；需 zef install Grammar::Tracer" }
        when 'help' { "用法: help [命令|unicode [名字]]\n  不带参数列出全部内置命令；带命令显示该命令帮助\n  help unicode 按分类列出 Ctrl-X 符号码表；help unicode <名字> 查单个符号" }
        when 'doc' { "用法: doc <名字> | doc dsl [过滤] | doc cmd <命令名>（也可直接写 `名字?`）\n  DSL 函数/类：签名、参数、返回、示例（Rakuish::DSL 全部导出，同 rakuish doc）\n  内置命令：先给 DSL 条目（若同名），再附 Shell 命令 usage()\n  Raku 名字显示类型/WHY/签名/方法（零 EVAL，看不到跨格 my/our）\n  `\$x?` 显示该变量的类型与值摘要" }
        when 'pushd' { "用法: pushd 目录\n  把当前目录压栈后切换；popd 返回" }
        when 'popd' { "用法: popd\n  弹栈顶并切回；栈空时报错" }
        when 'dirs' { "用法: dirs\n  列出目录栈与当前目录" }
        when 'bookmark' { "用法: bookmark add NAME [DIR] | list | go NAME | del NAME\n  会话内目录书签，不落盘" }
        when 'log' { "用法: log [start [路径]|stop|show]\n  会话日志：记录每格输入与结果（纯文本，写文件经 Sys）；默认 ~/.rakuish-session.log" }
        when 'audit' { "用法: audit [summary|ORIGIN|--origin ORIGIN]\n  结构化审计账本按 origin 分账（含其它进程写下的 JSONL）；不带参数列各来源计数" }
        default { '' }
    }
}

method !cmd-pwd(@args --> Result) {
    for @args -> $a {
        return self!err('pwd', "不支持的 pwd 选项: {$a.Str}")
            unless $a.Str eq '-L' || $a.Str eq '-P';
    }
    my Str $p = $!sys.cwd.Str.subst(:g, '\\', '/');
    self!ok('pwd', $p, :out($p));
}

method !cmd-clear(@args --> Result) {
    return self!err('clear', 'clear 不接受参数') if @args.elems;
    # 只在真实 TTY 下发送 ANSI；管道/重定向时不污染输出。
    # `$!tty` 由入口传入（0.87.0）：引擎子进程的 `$*OUT` 是管道，
    # 用 `$*OUT.t` 判定会让 `clear` 在 REPL 里静默失效。
    self!ok('clear', '', :out($!tty ?? "\e[2J\e[H" !! ''));
}

method !cmd-rm(@args --> Result) {
    my Bool $recursive = False;
    my Bool $force = False;
    my Bool $dry = False;
    my @paths;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s.starts-with('-') && $s ne '-' {
            for $s.substr(1).comb -> $f {
                given $f {
                    when 'r' | 'R' { $recursive = True }
                    when 'f' { $force = True }
                    when 'n' { $dry = True }
                    default { return self!err('rm', "不支持的 rm 选项: -{$f}") }
                }
            }
        }
        else { @paths.push($s) }
    }
    return self!err('rm', '用法: rm [-r] [-f] 路径...') unless @paths.elems;

    my Int $count = 0;
    my @outs;
    for self!expand-globs(@paths) -> $p {
        my $r = try { $!sys.rm($p, :$recursive, :$force, :dry-run($dry)) };
        return self!err('rm', $!.message) unless $r.defined;
        return $r unless $r.ok;
        $count += ($r.value // 0).Int;
        @outs.push($r.out) if $r.out.chars;
    }
    self!ok('rm', $count, :out(''));
}

method !cmd-mkdir(@args --> Result) {
    my @paths;
    for @args -> $a {
        if $a.Str eq '-p' || $a.Str eq '--parents' { next }
        return self!err('mkdir', "不支持的 mkdir 选项: {$a.Str}")
            if $a.Str.starts-with('-');
        @paths.push($a.Str);
    }
    return self!err('mkdir', '用法: mkdir [-p] 目录...') unless @paths.elems;
    my @made;
    for @paths -> $p {
        my $r = try { $!sys.mkdir($p) };
        return self!err('mkdir', $!.message) unless $r.defined;
        return $r unless $r.ok;
        @made.push($r.value // $p);
    }
    self!ok('mkdir', @made.List, :out(''));
}

method !cmd-cp(@args --> Result) {
    my Bool $recursive = False;
    my @paths;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s eq '-r' || $s eq '-R' || $s eq '--recursive' {
            $recursive = True;
        }
        elsif $s.starts-with('-') {
            return self!err('cp', "不支持的 cp 选项: {$s}");
        }
        else { @paths.push($s) }
    }
    return self!err('cp', '用法: cp [-r] 源 目标') unless @paths.elems == 2;
    my $r = try { $!sys.cp(@paths[0], @paths[1], :$recursive) };
    return self!err('cp', $!.message) unless $r.defined;
    return $r unless $r.ok;
    self!ok('cp', $r.value, :out(''));
}

method !cmd-mv(@args --> Result) {
    return self!err('mv', '用法: mv 源 目标') unless @args.elems == 2;
    my $r = try { $!sys.mv(@args[0], @args[1]) };
    return self!err('mv', $!.message) unless $r.defined;
    return $r unless $r.ok;
    self!ok('mv', $r.value, :out(''));
}

method !cmd-stat(@args --> Result) {
    return self!err('stat', '用法: stat 路径') unless @args.elems == 1;
    my $st = try { $!sys.stat(@args[0]) };
    return self!err('stat', $!.message) unless $st.defined;
    self!ok('stat', $st, :out(self!stat-text($st)));
}

method !cmd-echo(@args --> Result) {
    my Bool $no-newline = False;
    my @words;
    for @args -> $a {
        if $a.Str eq '-n' && !$no-newline { $no-newline = True; next }
        @words.push($a.Str);
    }
    my Str $text = @words.join(' ');
    self!ok('echo', $text, :out($text), :no-newline($no-newline));
}

method !cmd-head-tail(Str $op, @args --> Result) {
    my Int $n = 10;
    my Str $file = '';
    my Bool $follow = False;
    my Int $i = 0;
    while $i < @args.elems {
        my Str $a = @args[$i].Str;
        if $a eq '-n' {
            return self!err($op, '用法: head|tail [-n N] [-f] 文件') if $i + 1 >= @args.elems;
            $n = @args[$i + 1].Int;
            $i += 2;
        }
        elsif $a eq '-f' || $a eq '--follow' {
            return self!err($op, 'head 不支持 -f（跟随请用 tail -f）') if $op ne 'tail';
            $follow = True;
            $i++;
        }
        elsif $a ~~ /^ '-' [ (\d+) 'f' | 'f' (\d+) ] $/ {
            return self!err($op, 'head 不支持 -f（跟随请用 tail -f）') if $op ne 'tail';
            $n = ($0 // $1).Int;
            $follow = True;
            $i++;
        }
        elsif $a ~~ /^ '-' (<[0..9]>+) $/ {
            $n = $0.Int;
            $i++;
        }
        else {
            return self!err($op, '用法: head|tail [-n N] [-f] 文件') if $file.chars;
            $file = $a;
            $i++;
        }
    }
    return self!err($op, '用法: head|tail [-n N] [-f] 文件')
        unless $file.chars && $n >= 0;

    # 0.99.0：跟随走 job-op('tail-follow') —— 引擎模式转给持有真终端的
    # 父进程跑循环（Ctrl-C 只停跟随、不杀引擎），单进程模式本地跑。
    # 行经 emit 实时显示；Result 只带停止摘要（out），不重复行内容。
    if $follow {
        my $r;
        {
            CATCH { default { return self!err('tail', .message) } }
            $r = $!sys.job-op('tail-follow', $file, $n);
        }
        return $r if $r ~~ Result;
        return self!err('tail', '跟随执行器返回了非 Result: ' ~ ($r // 'Any').raku);
    }

    # 0.97.0：流式按行读，不再走 read() 的整文件 max-bytes 上限 ——
    # head/tail 只读 n 行，跟文件多大无关（大文件也能 head/tail）。
    my Str $read-err = '';
    my @selected;
    {
        CATCH { default { $read-err = .message } }
        @selected = $op eq 'head'
            ?? $!sys.read-lines($file, :head($n))
            !! $!sys.read-lines($file, :tail($n));
    }
    return self!err($op, $read-err) if $read-err.chars;
    my Str $out = @selected.join("\n");
    self!ok($op, $out, :out($out));
}

method !cmd-export(@args --> Result) {
    return self!err('export', '用法: export KEY=VALUE ...') unless @args.elems;
    for @args -> $a {
        my Str $s = $a.Str;
        my Int $eq = $s.index('=');
        return self!err('export', "需要 KEY=VALUE: {$s}") unless $eq.defined;
        $!sys.set-env($s.substr(0, $eq), $s.substr($eq + 1));
    }
    self!ok('export', @args.List, :out(''));
}

method !cmd-unset(@args --> Result) {
    return self!err('unset', '用法: unset KEY...') unless @args.elems;
    for @args -> $a { $!sys.unset-env($a.Str) }
    self!ok('unset', @args.List, :out(''));
}

method !cmd-touch(@args --> Result) {
    return self!err('touch', '用法: touch 文件...') unless @args.elems;
    for @args -> $a {
        my $p = try { $!sys.resolve($a.Str) };
        return self!err('touch', $!.message) unless $p.defined;
        if !($p.e || $p.l) {
            my $r = try { $!sys.write($a.Str, '', :atomic) };
            return self!err('touch', $!.message) unless $r.defined;
        }
    }
    self!ok('touch', @args.List, :out(''));
}

method !cmd-glob(@args --> Result) {
    return self!err('glob', '用法: glob 模式 [目录]') unless @args.elems;
    my $r = try {
        @args.elems > 1
            ?? $!sys.glob(@args[0].Str, @args[1].Str)
            !! $!sys.glob(@args[0].Str)
    };
    return self!err('glob', $!.message) unless $r.defined;
    my @names = $r.List.map(*.basename);
    self!ok('glob', $r.List, :out(@names.join("\n")));
}

method !cmd-grep(@args --> Result) {
    my Bool $ignore = False;
    my Bool $line-no = False;
    my Bool $invert = False;
    my Bool $fixed = False;
    my @rest;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s.starts-with('-') && $s ne '-' {
            for $s.substr(1).comb -> $f {
                given $f {
                    when 'i' { $ignore = True }
                    when 'n' { $line-no = True }
                    when 'v' { $invert = True }
                    when 'F' { $fixed = True }
                    when 'E' { $fixed = False }
                    default { return self!err('grep', "不支持的 grep 选项: -{$f}") }
                }
            }
        }
        else { @rest.push($s) }
    }
    return self!err('grep', '用法: grep [-inv] 模式 文件...')
        unless @rest.elems >= 2;
    my Str $pat = @rest.shift;

    my @files = self!expand-globs(@rest);
    my $rx = $fixed ?? Nil !! (try {
            $ignore ?? rx:i/ <$pat> / !! rx/ <$pat> /
        });
    return self!err('grep', "无效正则: {$pat}") if !$fixed && !$rx.defined;
    # 1.6.2：逐行流式扫描 —— 只读一遍、不 slurp 全文，**不受 read 的 1 MiB
    # 上限**（同 head/tail/wc 的豁免）。匹配结果仍累积进 Result.out。
    my @out;
    for @files -> $file {
        my Str $read-err = '';
        {
            CATCH { default { $read-err = .message } }
            $!sys.each-line($file, -> $line, $i {
                my Bool $hit;
                if $fixed {
                    $hit = $ignore
                        ?? $line.lc.contains($pat.lc)
                        !! $line.contains($pat);
                }
                else {
                    $hit = so($line ~~ $rx);
                }
                $hit = !$hit if $invert;
                if $hit {
                    my Str $row = '';
                    $row ~= "{$i}:" if $line-no;
                    $row ~= "{$file}:" if @files.elems > 1;
                    @out.push($row ~ $line);
                }
            });
        }
        return self!err('grep', $read-err) if $read-err.chars;
    }
    self!ok('grep', @out.List, :out(@out.join("\n")));
}

method !cmd-wc(@args --> Result) {
    my Bool $lines = False;
    my Bool $words = False;
    my Bool $chars = False;
    my @files;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s.starts-with('-') && $s ne '-' {
            for $s.substr(1).comb -> $f {
                given $f {
                    when 'l' { $lines = True }
                    when 'w' { $words = True }
                    when 'c' { $chars = True }
                    default { return self!err('wc', "不支持的 wc 选项: -{$f}") }
                }
            }
        }
        else { @files.push($s) }
    }
    $lines = $words = $chars = True
        unless $lines || $words || $chars;
    @files = self!expand-globs(@files);
    return self!err('wc', '用法: wc [-l] [-w] [-c] 文件...') unless @files.elems;

    my @rows;
    for @files -> $file {
        # 1.0.2：改走流式计数 —— wc 只数行/词/字符，读的量与文件多大无关，
        # 不该像 read() 那样被 1 MiB 的整份大小上限挡住（同 head/tail 的豁免）。
        my $cnt = try { $!sys.count-text($file) };
        return self!err('wc', $!.message) unless $cnt.defined;
        my @cols;
        @cols.push($cnt<lines>) if $lines;
        @cols.push($cnt<words>) if $words;
        @cols.push($cnt<chars>) if $chars;
        @cols.push($file);
        @rows.push(@cols.join(' '));
    }
    self!ok('wc', @rows.List, :out(@rows.join("\n")));
}

method !cmd-open(@args --> Result) {
    require Rakuish::Data;
    require Rakuish::Data::Net;
    require Rakuish::Data::Table;
    my Bool $raw = False;
    my Bool $external = False;
    my Bool $net = False;  # 1.15.0：URL 输入源
    my Int $limit = -1;    # -1 = 未指定
    my @paths;
    my @a = @args.List;
    while @a.elems {
        my $arg = @a.shift;
        my Str $s = $arg.Str;
        if $s eq '--raw' { $raw = True }
        elsif $s eq '--external' { $external = True }
        elsif $s eq '--net' { $net = True }
        elsif $s eq '--limit' || $s.starts-with('--limit=') {
            # 0.134.0 / AUDIT-FS-LIMITS D5：大 CSV/Parquet 的限流入口。
            my Str $val = $s.starts-with('--limit=')
                ?? $s.substr(8)
                !! (@a.elems ?? @a.shift.Str !! '');
            # 用正则先判「是不是非负整数」，**不要** `try { $val.Int }`：
            # `Str.Int` 失败时返回的是 **Failure 值**（不是抛异常），`try`
            # 接不住它 —— 于是那个 Failure 一直没人 `.defined`，GC 时在
            # DESTROY 里报 "unhandled Failure detected"（zef 日志实测）。
            unless $val ~~ /^ <[0..9]>+ $/ {
                return self!err('open', '--limit 需要非负整数（0 = 不限）');
            }
            $limit = $val.Int;
        }
        elsif $s.starts-with('-') {
            return self!err('open', "不支持的 open 选项: {$s}");
        }
        else { @paths.push($s) }
    }
    return self!err('open', '用法: open [--raw] [--external] [--net] [--limit N] 文件|URL')
        unless @paths.elems == 1;
    # 1.15.0：URL 是数据输入源，但必须显式 --net（与 net.hosts 白名单构成双闸）。
    # 报错里的 URL 也走 token 打码：错误文本会进审计 detail。
    my Bool $is-url = so @paths[0] ~~ /:i ^ 'http' 's'? '://' /;
    return self!err('open', "URL 输入需要 --net: {Rakuish::Data::Net::mask-url(@paths[0])}")
        if $is-url && !$net;
    return self!err('open', "--net 只用于 http(s):// 输入: {Rakuish::Data::Net::mask-url(@paths[0])}")
        if $net && !$is-url;
    # 0.157.0 / V-365：这里**不能**写 `my $data = try { ... }` 然后 `$data.defined`。
    # 在 Rakudo v2026.11 上，try 块抛异常时赋出来的是 **VMNull**（不是 Nil），
    # 而 VMNull 连 `.defined` / 布尔上下文都会炸 —— 于是"缺 Arrow::IPC / DuckDB 时
    # 给出可读报错"变成了 MoarVM 崩溃（干净机器上跑 t/10 就是这么红的）。
    # 用 CATCH 记下异常，正常路径与失败路径都不碰 VMNull。
    my $data;
    my $err;
    try {
        $data = Rakuish::Data::open-data($!sys, @paths[0], :$raw,
                                         :allow-external($external),
                                         :allow-network($net),
                                         |(%(:max-rows($limit)) if $limit > 0));
        CATCH { default { $err = $_ } }
    }
    return self!err('open', $err.message) if $err.defined;
    return self!err('open', "打不开: {@paths[0]}") unless $data.defined;
    my Str $out = $data ~~ ::("Rakuish::Data::Table")
        ?? $data.to-text
        !! $data ~~ Str
            ?? $data
            !! Rakuish::Data::to-json-data($data, :pretty);
    # 「只取了前 N 行」必须让用户看见 —— 限流是显式请求的，但截断本身
    # 不能只藏在数据里（Table 没有 truncated 载体）。
    $out ~= "\n（只取了前 {$limit} 行；全量请去掉 --limit）"
        if $limit > 0 && $data ~~ ::("Rakuish::Data::Table");
    self!ok('open', $data, :out($out));
}

# 1.7.0 / V-400：表格文件 → 自包含 HTML 图表 → 默认浏览器弹出。
# 选择自绘 SVG 而不是 JavaScript::D3 / Python：离线可用、零新增依赖、
# 纯函数可单测；浏览器只负责显示，不参与渲染。
method !cmd-chart(@args --> Result) {
    require Rakuish::Data;
    require Rakuish::Data::Table;
    require Rakuish::Chart;
    my Str $type  = 'bar';
    my Str $xcol  = '';
    my Str $ycol  = '';
    my Str $title = '';
    my Str $out   = '';
    my Bool $open = True;
    my Bool $text = False;     # 1.9.0：Text::Plot 终端出图
    my Str $to    = '';        # 1.10.0：html|svg|png|dumb|text
    my Str $backend = 'auto';  # 1.13.0：auto|native|gnuplot|py|terminal|plotext|quickcharts
    my Int $bins  = 0;
    my Int $limit = -1;                      # -1 = 未指定
    my @paths;
    my @a = @args.List;
    while @a.elems {
        my Str $s = @a.shift.Str;
        if $s eq '--no-open' { $open = False }
        elsif $s eq '--text' { $text = True; $to = 'text' }
        elsif $s eq '--format' || $s.starts-with('--format=')
           || $s eq '--to' || $s.starts-with('--to=') {
            my Str $name = $s.starts-with('--format') ?? '--format' !! '--to';
            my Str $v = $s.starts-with("{$name}=") ?? $s.substr($name.chars + 1)
                      !! (@a.elems ?? @a.shift.Str !! '');
            $v = $v.lc.trim;
            # 1.10.0 / V-403：--format 不再只管 text/html，后端能出什么就收什么。
            unless $v (elem) <text html svg png dumb> {
                return self!err('chart',
                    "不支持的格式: {$v}（可选 text / html / svg / png / dumb）");
            }
            $to = $v;
            $text = $v eq 'text';
        }
        elsif $s eq '--backend' || $s.starts-with('--backend=') {
            my Str $v = $s.starts-with('--backend=') ?? $s.substr(10)
                      !! (@a.elems ?? @a.shift.Str !! '');
            $v = $v.lc.trim;
            unless $v (elem) <auto native gnuplot py terminal plotext quickcharts> {
                return self!err('chart',
                    "不支持的后端: {$v}（可选 auto / native / gnuplot / py / terminal / plotext / quickcharts）");
            }
            $backend = $v;
        }
        elsif $s eq '--type' || $s.starts-with('--type=') {
            my Str $v = $s.starts-with('--type=') ?? $s.substr(7)
                      !! (@a.elems ?? @a.shift.Str !! '');
            $v = $v.lc.trim;
            unless $v (elem) <bar line scatter hist> {
                return self!err('chart', "不支持的类型: {$v}（可选 bar / line / scatter / hist）");
            }
            $type = $v;
        }
        elsif $s eq '--x' || $s.starts-with('--x=') {
            $xcol = $s.starts-with('--x=') ?? $s.substr(4)
                  !! (@a.elems ?? @a.shift.Str !! '');
        }
        elsif $s eq '--y' || $s.starts-with('--y=') {
            $ycol = $s.starts-with('--y=') ?? $s.substr(4)
                  !! (@a.elems ?? @a.shift.Str !! '');
        }
        elsif $s eq '--title' || $s.starts-with('--title=') {
            $title = $s.starts-with('--title=') ?? $s.substr(8)
                   !! (@a.elems ?? @a.shift.Str !! '');
        }
        elsif $s eq '--out' || $s.starts-with('--out=') {
            $out = $s.starts-with('--out=') ?? $s.substr(6)
                 !! (@a.elems ?? @a.shift.Str !! '');
        }
        elsif $s eq '--bins' || $s.starts-with('--bins=')
           || $s eq '--limit' || $s.starts-with('--limit=') {
            my Str $name = $s.starts-with('--bins') ?? '--bins' !! '--limit';
            my Str $val = $s.starts-with("{$name}=") ?? $s.substr($name.chars + 1)
                        !! (@a.elems ?? @a.shift.Str !! '');
            unless $val ~~ /^ <[0..9]>+ $/ {
                return self!err('chart', "{$name} 需要非负整数");
            }
            $name eq '--bins' ?? ($bins = $val.Int) !! ($limit = $val.Int);
        }
        elsif $s.starts-with('-') {
            return self!err('chart', "不支持的 chart 选项: {$s}");
        }
        else { @paths.push($s) }
    }
    return self!err('chart',
        '用法: chart [--type bar|line|scatter|hist] [--x 列] [--y 列] [--title 文本] [--out 路径] [--no-open] [--to html|svg|png|dumb|text] [--backend auto|native|gnuplot|py|terminal|plotext|quickcharts] 文件')
        unless @paths.elems == 1;

    my $data;
    my $err;
    try {
        $data = Rakuish::Data::open-data($!sys, @paths[0],
                                         |(%(:max-rows($limit)) if $limit > 0));
        CATCH { default { $err = $_ } }
    }
    return self!err('chart', $err.message) if $err.defined;
    return self!err('chart', "打不开: {@paths[0]}") unless $data.defined;
    return self!err('chart', "chart 只支持表格数据（.csv / 表格 .json）：{@paths[0]}")
        unless $data ~~ ::("Rakuish::Data::Table");

    # 1.9.0 / V-402：终端文本图走 chart-text-run（Text::Plot），不落盘、不开浏览器。
    if $text {
        my %tr = Rakuish::Chart::chart-text-run($data, :type($type), :x($xcol), :y($ycol),
                                :title($title), :limit($limit));
        return self!err('chart', %tr<error>) unless %tr<ok>;
        my Str $tmsg = %tr<text>;
        $tmsg ~= "\n  （只取了前 {%tr<limit>} 行；全量请去掉 --limit）"
            if %tr<limit> > 0;
        return self!ok('chart', $tmsg, :out($tmsg));
    }

    # 1.8.0 / V-401：列选择、归一化、渲染、落盘、打开浏览器统一走 chart-run，
    # 与 DSL 的 chart($t) 是同一套规则；这里只负责参数解析与结果消息。
    my %r = Rakuish::Chart::chart-run($!sys, $data, :type($type), :x($xcol), :y($ycol),
                      :title($title), :out($out), :open($open),
                      :bins($bins), :limit($limit),
                      :to($to), :backend($backend));
    return self!err('chart', %r<error>) unless %r<ok>;

    # 终端文本后端（gnuplot dumb）：不落盘，直接把图打到终端。
    if (%r<text> // '').chars {
        my Str $tmsg = %r<text>.Str;
        $tmsg ~= "\n  （只取了前 {%r<limit>} 行；全量请去掉 --limit）"
            if %r<limit> > 0;
        # 1.13.0 / V-405：dumb 可能来自 terminal / gnuplot / plotext / quickcharts，标出实际后端。
        $tmsg ~= "\n  （后端: {%r<backend>}）" if (%r<backend> // '').chars;
        return self!ok('chart', $tmsg, :out($tmsg));
    }

    my Str $msg = "已生成图表：{%r<path>}\n  类型: {%r<type>} · 数据点: {%r<points>}";
    $msg ~= " · 格式: {%r<format>} · 后端: {%r<backend>}"
        if (%r<format> // '').chars;
    $msg ~= " · 跳过非数值: {%r<skipped>}" if %r<skipped> > 0;
    $msg ~= "\n  已用默认浏览器打开" if %r<opened>;
    $msg ~= "\n  （--no-open：只生成文件，未打开）" unless $open;
    $msg ~= "\n  （只取了前 {%r<limit>} 行；全量请去掉 --limit）" if %r<limit> > 0;
    $msg ~= "\n  （浏览器启动失败：{%r<open-error>}；请手动打开上面的路径）"
        if %r<open-error>.chars;
    self!ok('chart', %r<path>, :out($msg));
}

method !cmd-which(@args --> Result) {
    return self!err('which', '用法: which 命令') unless @args.elems == 1;
    my Str $name = @args[0].Str;
    if $name (elem) COMMANDS {
        return self!ok('which', "shell: {$name}", :out("shell: {$name}"));
    }
    my Str $path = $!sys.get-env('PATH') // '';
    my Str $sep = $*DISTRO.is-win ?? ';' !! ':';
    my Str $suffix = $*DISTRO.is-win ?? '.exe' !! '';
    for $path.split($sep) -> $dir {
        next unless $dir.chars;
        my $candidate = IO::Path.new($dir).add($name ~ $suffix);
        # 不用 `$candidate.x`：Windows 上 Rakudo 2026.11 的 IO::Path.x 对
        # 存在的文件也抛「rindex search target requires a concrete string,
        # but got null」，异常会穿透 handle 中止整段输入（0.101.3 修，
        # 见 docs/RESEARCH 的外部评测 §4.1）。is-executable 在 Windows 走
        # 扩展名白名单、POSIX 走 x 位，两平台都安全。
        next unless $candidate.f;
        return self!ok('which', $candidate.Str.subst(:g, '\\', '/'),
                       :out($candidate.Str.subst(:g, '\\', '/')))
            if is-executable($candidate);
    }
    self!err('which', "未找到: {$name}");
}

# 1.2.6 / V-389：`version` 命令。版本读取顺序与 CLI 的 `meta-version` 一致：
# 仓库里的 META6.json → 已安装发行版元数据。Shell.rakumod 在
# lib/Rakuish/REPL/ 下，比 CLI.rakumod 多一层目录，所以往上数四层。
# 不用 `$?FILE.IO.dirname`：Windows 上它会丢掉盘符（见 CLI 里的注释）。
method !rakuish-version(--> Str) {
    my $meta = Rakuish::Roots::project-root($?FILE, 4).add('META6.json');
    if $meta.e {
        my $t = try { $meta.slurp };
        if $t.defined && $t ~~ /'"version"' \s* ':' \s* '"' (<-["]>+) '"'/ {
            return $0.Str;
        }
    }
    my $v = try { $?DISTRIBUTION.meta<version> };
    return $v.Str if $v.defined && $v.Str.chars;
    'unknown';
}

method !cmd-version(--> Result) {
    my Str $v = 'rakuish ' ~ self!rakuish-version;
    self!ok('version', $v, :out($v));
}

method !cmd-help(@args --> Result) {
    require Rakuish::REPL::UnicodeInput;
    # 0.132.0 / §4.6：注册表里额外注册的命令（插件 / 用户命令）。
    my @extra = $!commands.defined
        ?? $!commands.names.grep({ !($_ (elem) COMMANDS) }).List
        !! ().List;
    # 插件命令的「用法」来自它的 CommandSpec —— 它们没有 Shell 文本用法。
    my sub usage-of(Str $c --> Str) {
        my Str $u = self.usage($c);
        return $u if $u.chars;
        return '' unless $!commands.defined;
        my $obj = $!commands.get($c);
        return '' unless $obj.defined;
        my $spec = $obj.spec;
        return '' unless $spec.defined;
        "用法: {$c}" ~ ($spec.summary.chars ?? "\n  {$spec.summary}" !! '');
    }

    if @args.elems && @args[0].Str eq '--api' {
        my @names = COMMAND-GROUPS<api>.List;
        my Int $w = @names.map(*.chars).max // 0;
        my Str $out = @names.map({
            my Str $s = self.command-summary($_);
            $_ ~ (' ' x ($w - $_.chars + 2)) ~ $s
        }).join("\n");
        return self!ok('help', @names.List,
                       :out($out ~ "\n\n用 `help <命令>` 查看详细用法。"));
    }
    if @args.elems && @args[0].Str eq '--find' {
        my Str $needle = @args.skip(1).map(*.Str).join(' ');
        return self!err('help', '用法: help --find 文本') unless $needle.chars;
        # 1.49.0 / P1：统一索引 + 相关性排序（命令 + DSL），替代暴力子串扫。
        my @hits = self!help-search($needle);
        my Str $out = @hits.elems
            ?? @hits.map({ "{$_<kind>} {$_<name>}\n" ~ $_<text> }).join("\n\n")
            !! "没有匹配: {$needle}（试试 help 或 help --api）";
        return self!ok('help', @hits.map(*<name>).List, :out($out));
    }
    return self!ok('help', '', :out(self!help-index)) unless @args.elems;
    my Str $cmd = @args[0].Str;
    if $cmd eq 'unicode' || $cmd eq 'unicode-input' {
        my Str $q = @args.elems > 1 ?? @args[1].Str.trim !! '';
        if $q.chars {
            my Str $char = Rakuish::REPL::UnicodeInput::symbol-char($q);
            return self!ok('help', $q, :out(
                $char.chars
                    ?? "  {$q} → {$char}"
                    !! "没有这个名字: {$q}\n  用 `help unicode` 查看全部 128 个名字。"));
        }
        return self!ok('help', $cmd, :out(self!unicode-help));
    }
    my Str $usage = usage-of($cmd);
    unless $usage.chars {
        # 1.49.0 / P1：精确命令未命中时给模糊搜索结果，而不是一句冷冰冰的
        # 「没有这个内置命令」—— 帮助体系查找不便的主要摩擦点。
        my @hits = self!help-search($cmd);
        if @hits.elems {
            my Str $out = "没有内置命令 {$cmd}，找到这些相近项：\n"
                ~ @hits.map({ "  {$_<kind>} {$_<name>} —— {$_<summary>}" }).join("\n")
                ~ "\n\n用 `help --find 文本` 全文搜索";
            return self!ok('help', @hits.map(*<name>).List, :out($out));
        }
        return self!err('help', "没有这个内置命令: {$cmd}（用 `help --find 文本` 全文搜索）");
    }
    self!ok('help', $cmd, :out($usage));
}

# 1.49.0 / P1：统一帮助搜索（命令 + DSL），带相关性排序。
# 命中优先级：名字前缀 > 名字子串 > 摘要/用法全文 > 模糊子序列。DSL 目录
# 首次搜索才加载 Rakuish::Doc（help 是低频操作，不该为它付启动成本）。
method !help-search(Str $needle --> List) {
    my Str $q = $needle.trim;
    return ().List unless $q.chars;
    require Rakuish::REPL::Complete;
    my @out;
    my @names = (|COMMANDS, |($!commands.defined
        ?? $!commands.names.grep({ !($_ (elem) COMMANDS) }).List !! ())).unique.sort;
    for @names -> $c {
        my Str $u = self.usage($c);
        if !$u.chars && $!commands.defined {
            my $obj = $!commands.get($c);
            if $obj.defined {
                my $spec = $obj.spec;
                $u = "用法: {$c}"
                    ~ ($spec.defined && $spec.summary.chars ?? "\n  {$spec.summary}" !! '');
            }
        }
        my Int $rank;
        if $c.starts-with($q) { $rank = 0 }
        elsif $c.contains($q) { $rank = 1 }
        elsif $u.contains($q) { $rank = 2 }
        elsif Rakuish::REPL::Complete::fuzzy-words($q, [$c], :limit(1)).elems { $rank = 3 }
        else { next }
        @out.push(%( kind => '命令', name => $c, rank => $rank,
                     summary => $u.lines.first, text => $u ));
    }
    if self!unicode-help.contains($q) {
        @out.push(%( kind => '命令', name => 'unicode', rank => 2,
                     summary => 'Ctrl-X 符号码表', text => self!unicode-help ));
    }
    require Rakuish::Doc;
    my @cat = try { Rakuish::Doc::dsl-catalog() };
    if @cat.defined {
        for @cat -> %e {
            my Str $n = (%e<name> // '').Str;
            my Str $s = (%e<summary> // '').Str;
            my Int $rank;
            if $n.starts-with($q) { $rank = 0 }
            elsif $n.contains($q) { $rank = 1 }
            elsif $s.contains($q) { $rank = 2 }
            else { next }
            @out.push(%( kind => 'DSL', name => $n, rank => $rank,
                         summary => $s, text => "{$n}\n  {$s}" ));
        }
    }
    @out.sort({ $^a<rank> <=> $^b<rank> }).head(12).List;
}

# 0.103.0：`!` 模式的首词补全要包含 PATH 里的外部程序。
# PATH 扫描是按 Tab 才发生的热路径，按 PATH 字符串缓存；口径与 V-288 一致
# ——Windows 用扩展名白名单（is-executable），不碰会抛异常的 IO::Path.x。
#
# 0.142.0 / V-346：缓存落盘。本机 `C:\Windows\system32` 一个目录就有 4667 个
# 条目，整张表扫一遍实测 ~1.1 s；以前 CLI 在启动时 `start { path-executables() }`
# 预热，于是「刚启动就卡」——用户还没按 Tab，CPU 和磁盘已经在摸 6000 个文件名。
# 现在三级：进程内缓存 → 磁盘缓存（键 = 平台 + PATH + PATHEXT，PATH 一变就失效）
# → 真扫描（只在从没扫过或 PATH 变了时发生）。磁盘缓存超过 TTL 时**先返回旧表**，
# 后台刷新一次：不让任何人为了「新鲜度」在按 Tab 时等 1 秒。
my constant PATH-CACHE-VERSION = 1;
my constant PATH-CACHE-TTL     = 86_400;   # 一天
my %PATH-EXE-CACHE;
my %PATH-REFRESHING;
my %PATH-COLD;          # PATH 字符串 → True 表示「已在后台扫，别再读盘/重试」
my %comp-dir-cache;     # 补全专用目录清单短缓存（1.40.0 / ADR-0095）
my constant COMP-DIR-TTL = 1.5e0;

# `RAKUISH_PATH_CACHE=off`（或 none / 0）关掉磁盘缓存：测试与诊断用，
# 也留给「PATH 刚变了、我想立刻看到」的场景。
our sub path-cache-disabled(--> Bool) {
    my Str $v = ((env-var('RAKUISH_PATH_CACHE') // '')).trim.lc;
    $v eq 'off' || $v eq 'none' || $v eq '0';
}

our sub path-cache-path(--> IO::Path) {
    my Str $v = ((env-var('RAKUISH_PATH_CACHE') // '')).trim;
    return $v.IO if $v.chars && !path-cache-disabled();
    my $home = $*HOME;
    return $home.add('.rakuish').add('path-executables.json') if $home.defined;
    return 'rakuish-path-executables.json'.IO;
}

sub path-cache-key(Str $path --> Str) {
    my Str $plat = $*DISTRO.is-win ?? 'win' !! 'posix';
    $plat ~ "\x1f" ~ $path ~ "\x1f" ~ ((env-var('PATHEXT') // ''));
}

sub path-cache-load(IO::Path $file, Str $key --> Hash) {
    return %() if path-cache-disabled;
    return %() unless (try { $file.e }) // False;
    my Str $txt = (try { $file.slurp }) // '';
    return %() unless $txt.chars;
    my $h = (try { from-json($txt) }) // Nil;
    return %() unless $h ~~ Hash;
    return %() unless (($h<key> // '')).Str eq $key;
    my $names = $h<names>;
    return %() unless $names ~~ Positional;
    my @ok = $names.List.map({ $_.Str }).grep({ .chars && !.contains('/') && !.contains('\\') });
    return %() unless @ok.elems;
    %( names => @ok.List, 'saved-at' => (($h<saved-at> // 0) + 0) );
}

sub path-cache-save(IO::Path $file, Str $key, @names --> Nil) {
    return if path-cache-disabled;
    try {
        my $parent = $file.parent;
        $parent.mkdir unless $parent.e;
        spurt $file,
            to-json %(
                'cache-version' => PATH-CACHE-VERSION,
                key             => $key,
                'saved-at'      => now.Int,
                names           => @names.List,
            );
    }
}

# 真扫描：每个 PATH 目录一个线程；失败/不存在的目录跳过。
# 1.40.0 / ADR-0095：按 4 个目录一批 await —— 以前 25 个目录同时开线程，
# 6000 个 stat 一波砸下来正好撞在用户键入上；仍然远快于串行 1.1 s，
# 但 CPU 峰值小得多。
sub path-scan(Str $path-in --> List) {
    # 1.51.4 / 用户指正：WSL 的 PATH 继承了 Windows 的 /mnt/c 条目
    # （实测 122 个目录里 99 个是 /mnt/...）——它们是 DrvFs 9P 网络协议，
    # 扫描极慢（C 库单线程 17s / 纯 Raku 4 路并发也 11.6s），而 WSL 里
    # 补全用 Linux 原生命令就够了。跳过 /mnt/ 后：23 个本地目录，
    # native 117ms / 35ms（快 100 倍+）。仅非 Windows 平台过滤。
    my Str $path = $path-in;
    unless $*DISTRO.is-win {
        $path = $path.split(':').grep({ !$_.starts-with('/mnt/') }).join(':');
    }
    # 1.51.0：优先用 native C 库（Windows 原生 11.6s → 1.3s；WSL 过滤
    # /mnt/ 后 117ms）
    # 加载失败 / 调用异常自动降级到纯 Raku 原逻辑。
    state $native-tried = False;
    state $native-ok = False;
    unless $native-tried {
        # 1.58.0 修复：`::('...').defined` 对类型对象恒假（和 Keymap 1.50.1
        # input-class 同一个坑），旧写法导致 native 分支永远不执行，WSL 纯
        # Raku ≥0.8s、Windows 冷扫 ≥10s。要求 require 本身成功，再用 try
        # 包住调用（动态符号解析失败也降级）。
        $native-ok = (try {
            require Rakuish::REPL::Shell::PathNative;
            True;
        }) // False;
        $native-tried = True;
    }
    if $native-ok {
        my $native = try { Rakuish::REPL::Shell::PathNative::path-scan-native($path) };
        return $native.List if $native.defined;
    }

    my Str $sep = $*DISTRO.is-win ?? ';' !! ':';
    my Bool $is-win = $*DISTRO.is-win;
    my @lists;
    my @dirs = $path.split($sep).grep(*.chars).List;
    for @dirs.rotor(4, :partial) -> @chunk {
        @lists.append(await @chunk.map(-> $dir {
            start {
                my @n;
                for (try { $dir.IO.dir } // ()) -> $e {
                    next unless is-executable($e);
                    my Str $n = $e.basename;
                    if $is-win {
                        # Windows 下 `! raku` 就能跑（CreateProcess 会补 .exe），
                        # 所以候选去掉后缀、避免 `raku` / `raku.exe` 两条噪声。
                        my Str $ext = $e.extension;
                        $n = $n.substr(0, $n.chars - $ext.chars - 1) if $ext.chars;
                    }
                    @n.push($n) if $n.chars;
                }
                @n.List
            }
        }));
    }
    my %seen;
    my @names;
    for @lists -> @dir-names {
        for @dir-names -> $n {
            next if %seen{$n.lc}++;
            @names.push($n);
        }
    }
    my @sorted = @names.sort({ $^a.lc cmp $^b.lc });
    @sorted.List;
}

# 只给测试 / 诊断用：丢掉进程内缓存（不动磁盘缓存）。
our sub forget-path-cache(--> Nil) is export {
    %PATH-EXE-CACHE = %();
    %PATH-REFRESHING = %();
    %PATH-COLD = %();
}

our sub path-executables(--> List) is export {
    # 0.129.1：不能写 `%*ENV<PATH>`——Windows 上进程环境里这个键叫 `Path`，
    # `%*ENV` 又是大小写敏感的 Hash，直接索引会得到 Nil，于是整张表为空。
    my Str $path = env-var('PATH');
    return %PATH-EXE-CACHE{$path}.List if %PATH-EXE-CACHE{$path}:exists;
    my Str $key = path-cache-key($path);
    my IO::Path $cf = path-cache-path();
    my %hit = path-cache-load($cf, $key);
    if %hit<names> {
        my @names = %hit<names>.List;
        %PATH-EXE-CACHE{$path} = @names.List;
        # 过期就先给旧表，后台补一次；%PATH-REFRESHING 保证一轮只补一次。
        if (now.Int - (%hit<saved-at> // 0)) > PATH-CACHE-TTL && !%PATH-REFRESHING{$path} {
            %PATH-REFRESHING{$path} = True;
            start {
                try {
                    my @fresh = path-scan($path);
                    %PATH-EXE-CACHE{$path} = @fresh.List;
                    path-cache-save($cf, $key, @fresh);
                }
                %PATH-REFRESHING{$path}:delete;
            }
        }
        return @names;
    }
    my @sorted = path-scan($path);
    %PATH-EXE-CACHE{$path} = @sorted.List;
    path-cache-save($cf, $key, @sorted);
    @sorted.List;
}

# 1.40.0 / ADR-0095：非阻塞快路径。只读内存/磁盘缓存，**绝不现扫**。
# 错误标记（Highlight.error-marks → Session.!known-name → Session.!path-names）
# 每按一键都要问「这个命令名存在吗」；以前那里自己扫 25 个 PATH 目录、6000 个
# 条目，实测 1.7–1.8 s **同步**卡在按键上（假死）。现在：缓存命中即答；
# 缓存冷则后台扫一轮、本次返回空表，调用方立刻走。
our sub path-executables-cached(--> List) is export {
    my Str $path = env-var('PATH');
    return %PATH-EXE-CACHE{$path}.List if %PATH-EXE-CACHE{$path}:exists;
    return ().List if %PATH-COLD{$path};          # 后台已在扫：别再读盘
    my Str $key = path-cache-key($path);
    my IO::Path $cf = path-cache-path();
    my %hit = path-cache-load($cf, $key);
    if %hit<names> {
        my @names = %hit<names>.List;
        %PATH-EXE-CACHE{$path} = @names.List;
        if (now.Int - (%hit<saved-at> // 0)) > PATH-CACHE-TTL && !%PATH-REFRESHING{$path} {
            %PATH-REFRESHING{$path} = True;
            start {
                try {
                    my @fresh = path-scan($path);
                    %PATH-EXE-CACHE{$path} = @fresh.List;
                    path-cache-save($cf, $key, @fresh);
                }
                %PATH-REFRESHING{$path}:delete;
            }
        }
        return @names;
    }
    %PATH-COLD{$path} = True;
    start {
        sleep 0.4;               # 让开刚按下的这一波键（冷缓存通常发生在第一键）
        try {
            my @fresh = path-scan($path);
            %PATH-EXE-CACHE{$path} = @fresh.List;
            path-cache-save($cf, $key, @fresh);
        }
        %PATH-COLD{$path}:delete;
    }
    ().List;
}

# 0.130.0 / ADR-0049：Windows 的 `cmd.exe` 内建（echo / dir / type / …）**没有
# 同名 .exe**，CreateProcess 必然 ENOENT，于是 `! echo hi` 只能拿到一句
# 「Failed to spawn process echo」。白名单里的名字在 PATH/当前目录找不到
# 同名可执行文件时，改写成 `cmd.exe /d /c <转义后的一行>`。
#
# 关键：这不等于「引入 shell」。argv 已经分好，这里只把每个 token 里的 cmd
# 元字符（& | < > ^ ( ) %）逐个用 `^` 转义再拼成一行，所以 `|` `>` `&`
# 传过去仍是**字面参数**；`%VAR%` 也不展开（转义后 cmd 不再认）。V-123 的
# 「`!` 完全 argv-only、无 shell 解释」因此仍然成立。
# 不给 `"` / 换行做「尽力转义」：cmd 对它们的转义没有可靠口径，宁可退回
# 原来的 spawn 失败，也不静默改变语义。
my constant WIN-CMD-BUILTINS = <
    echo ver vol cls title color date time chcp
    dir type copy move del erase md rd ren set path mklink
>;

my constant CMD-META = ('&', '|', '<', '>', '^', '(', ')', '%').Set;

sub cmd-line-escape(Str $s --> Str) {
    $s.comb.map({ CMD-META{$_} ?? '^' ~ $_ !! ~$_ }).join;
}

# 只认「原样」与 `.exe`：CreateProcess 在没有扩展名时也只补 `.exe`，
# `.bat` / `.cmd` 需要显式写全名，所以它们不算「同名可执行文件」。
sub win-exe-exists(Str $name --> Bool) {
    my @dirs = '', |env-var('PATH').split(';');
    for @dirs -> $d {
        my $base = $d.chars ?? IO::Path.new($d) !! $*CWD;
        return True if $base.add($name).f;
        return True if $base.add($name ~ '.exe').f;
    }
    False;
}

# 返回完整 argv（`cmd.exe /d /c <line>`）；不适用时返回空 List，调用方照旧。
our sub win-cmd-builtin-argv(Str $exe, @args --> List) is export {
    return () unless $*DISTRO.is-win;
    return () if $exe.contains('/') || $exe.contains('\\');
    return () unless $exe.lc (elem) WIN-CMD-BUILTINS;
    return () if win-exe-exists($exe);
    my Str @a = @args.map(*.Str);
    return () if @a.first({ $_.contains('"') || $_.contains(/<[\r\n\x[0]]>/) });
    my Str $line = ($exe, |@a).map({ cmd-line-escape($_) }).join(' ');
    # Windows 命令行：token 以反斜杠结尾时，Rakudo 加的收尾引号会被它「吃掉」
    # （`dir C:\` 实测变「The filename, directory name, or volume label syntax
    # is incorrect」）。补一个空格让 cmd 能正常剥引号；代价是 echo 这类输出
    # 多一个尾随空格，比直接语法错误好。
    $line ~= ' ' if $line.ends-with('\\');
    ('cmd.exe', '/d', '/c', $line).List;
}

method completions(Str $line, Int $pos --> List) {
    require Rakuish::REPL::Complete;
    require Rakuish::REPL::UnicodeInput;
    require Rakuish::REPL::OptTable;
    # 1.40.0 / ADR-0095：后台 --help 扫描只在用户停手的空档推进（见 OptTable.wait-idle）
    Rakuish::REPL::OptTable::note-activity();
    my Int $at = $pos min $line.chars;
    my Str $prefix = $line.substr(0, $at);

    # 0.102.0：`!` 模式也要补全。以前这里直接 `return ()`，于是
    # `! ls tmp/fi<Tab>` / `! raku script/<Tab>` 什么都不会发生。
    # 现在剥掉感叹号（连同其后的空白，原样记在 $bang 里），走同一套
    # argv 补全；返回值是「完整替换行」，所以每处结果都要把 $bang 加回。
    my Str $bang = '';
    my Str $keep = '';           # 完整行前缀：! + 前面各段 + 分隔符 + 空白
    my Bool $path-only = False;  # 当前段在重定向目标位，只可能是路径
    if $prefix.starts-with('!') {
        my Str $rest = $prefix.substr(1);
        my Str $lead = $rest ~~ /^(\s+)/ ?? ~$0 !! '';
        $bang = '!' ~ $lead;
        $rest = $rest.substr($lead.chars);
        # 1.5.2 / V-395：`!!命令` 是 `! --tty 命令` 的简写，第二个 `!` 也归入
        # 前缀（只认紧挨着的第一种形态，`! !cmd` 仍是程序名 `!cmd`）。
        if !$lead.chars && $rest.starts-with('!') {
            $rest = $rest.substr(1);
            $lead = $rest ~~ /^(\s+)/ ?? ~$0 !! '';
            $bang = '!!' ~ $lead;
            $rest = $rest.substr($lead.chars);
        }
        # 1.0.2：按 `|` / `>` / `<` 把光标前的部分切段，只补最后一段；
        # 前面各段原样保留在 $keep 里。以前这里的 `|<>` 守卫会把整行
        # 直接判空，于是 0.162 的管道 / 重定向后面按 Tab 毫无反应。
        my ($head, $seg, $op) = self!bang-split($rest);
        $keep = $bang ~ $head;
        $prefix = $seg;
        $path-only = $op eq '>' || $op eq '<';
        if !$prefix.chars {
            # 只有 `!`：不猜，等用户继续敲。`! `（带空格）则补 PATH 里的
            # 外部程序 —— 这是「下一词是命令」的位置，列文件没有意义
            # （0.161.4：以前这里两种情况都返回空，`! <Tab>` 看起来像坏了）。
            return () unless $keep.contains(' ');
            # 重定向目标位（`! ls > <Tab>`）补路径；管道后补命令名。
            return $path-only
                ?? self!path-candidates($keep, '', '', :word).List
                !! path-executables().map({ $keep ~ $_ ~ ' ' }).List;
        }
    }

    # 非 `!` 行保持旧口径：Raku 代码里的标点不该触发文件补全。
    return () if !$keep.chars && $prefix ~~ /<[$@%&()\[\]{};|<>]>/;

    # 命令名补全：还没输入空格，或刚输入 help。
    # 前缀优先（排序不变），零前缀命中时子序列回退（V-282）。
    if $prefix !~~ /\s/ {
        # 重定向目标位（`! ls >a.t`）只可能是路径，不列 PATH 里的程序名。
        return self!path-candidates($keep, '', $prefix, :word).List
            if $path-only;
        # 1.0.2：首词在引号里（`! "C:\Program Files\...`）也补路径，
        # 候选要带上收尾引号，否则替换整行后引号不配对。
        my Str $close = '';
        my Str $word = $prefix;
        my Str $c0 = $word.substr(0, 1);
        if $word.chars && ($c0 eq '"' || $c0 eq q{'} ) {
            $close = $c0;
            $word = $word.substr(1);
        }
        # 0.154.0 / V-358：首词已经是路径形态（`./x`、`../`、
        # `~/`、`dir/`）时，直接按路径补，不拿命令名去模糊匹配 —— 否则
        # `./s<Tab>` 会先跟 `sql`、`stat` 之类较劲，零命中才落回文件。
        if $close.chars || $word.contains('/') || $word.contains('\\')
           || $word.starts-with('.') || $word.starts-with('~') {
            return self!path-candidates($keep, $close, $word, :word, :$close).List;
        }
        # 0.103.0：`!` 的首词是外部程序，只补 PATH 可执行文件（不再混入
        # Rakuish 内置命令 —— `! recall` / `! return` 这类候选不可执行，
        # 也与 `! <Tab>` 空片段的 PATH-only 口径不一致）。
        # 0.100.x 起 `fuzzy-words` 负责去重与零前缀子序列回退。
        my @words = $keep.chars
            ?? path-executables().List
            !! COMMANDS.List;
        my @raw-hits = Rakuish::REPL::Complete::fuzzy-words($word, @words);
        # 1.58.0 / ADR-0112：前缀命中时 `fuzzy-words` 会按字母序返回，把
        # COMMANDS 的声明顺序（cd/clear/ls/cat…）丢掉。只在「全部前缀命中」
        # 时按源顺序重排；模糊回退（零前缀命中）保留 rank 排序。
        my Str $wl = $word.lc;
        if @raw-hits.elems > 1
           && !@raw-hits.first({ !.lc.starts-with($wl) }).defined {
            my Int %ord;
            my Int $oi = 0;
            for @words -> $w {
                next if %ord{$w.lc}:exists;
                %ord{$w.lc} = $oi++;
            }
            @raw-hits = @raw-hits.sort({
                (%ord{$^a.lc} // 1_000_000) <=> (%ord{$^b.lc} // 1_000_000)
            }).List;
        }
        my @hits = @raw-hits.map({ $keep ~ $_ ~ ' ' }).List;
        # 当前目录的文件名也进候选表（0.154.0 / V-358）：命令在前、
        # 文件在后，各限 50。只做「命令位零命中才回退」的话，`s<Tab>` 会被
        # `set`/`source`/`store` 吃掉，用户 cd 进项目再敲 `src/` 就永远出不来。
        # 目录读的是当前 cwd，切目录后立刻生效（文件名侧没有任何缓存）。
        my @files = self!path-candidates($keep, '', $word, :word).head(50);
        my @all = (|@hits, |@files).unique;
        return @all.List if @all.elems;
        return ();
    }

    my Str $cmd = ($prefix.split(/\s+/))[0] // '';
    # `!` 模式下首词是任意外部程序（或 `--tty` 这类元选项），不要求是内置
    # 命令；参数位置照常补路径。
    return () unless $bang.chars || $cmd (elem) COMMANDS;

    if $cmd eq 'help' && $prefix ~~ /^ 'help' \s+ ('unicode' | 'unicode-input') \s+ (\S*)$/ {
        my Str $frag = ~$1;
        return Rakuish::REPL::UnicodeInput::symbol-names().grep({ .starts-with($frag) }).sort
            .map({ $keep ~ 'help unicode ' ~ $_ ~ ' ' }).List;
    }
    if $cmd eq 'help' && $prefix ~~ /^ 'help' \s+ (\S*)$/ {
        my Str $frag = ~$0;
        my @names = (|COMMANDS, 'unicode').unique;
        return @names.grep({ .starts-with($frag) })
            .sort.map({ $keep ~ 'help ' ~ $_ ~ ' ' }).List;
    }

    my Int $start = $prefix.chars;
    while $start > 0 && $prefix.substr($start - 1, 1) !~~ /\s/ {
        $start--;
    }
    my Str $before = $prefix.substr(0, $start);
    my Str $frag = $prefix.substr($start);
    # 1.0.2：引号里的路径（`! cat "t/10<Tab>`）。Session 的字符串补全只认
    # 单引号，双引号在 `!` 行里以前没有任何候选；这里剥掉开引号扫描，
    # 命中文件时把收尾引号补回去。
    my Str $close = '';
    if $frag.chars {
        my Str $c0 = $frag.substr(0, 1);
        if $c0 eq '"' || $c0 eq q{'} {
            $close = $c0;
            $before = $before ~ $close;
            $frag = $frag.substr(1);
        }
    }
    return () if $frag.contains('$');

    # 0.103.0：`! --tty <Tab>` / `! -t <Tab>` 的第二词也是外部程序名，
    # 不是文件路径；带 / 或 \ 时才当作路径片段交给下面的路径补全。
    # 0.161.4：`$frag` 为空时也要补 —— `! --tty <Tab>` 的下一词是程序名，
    # 以前 `$frag.chars` 的门槛把它挡掉，落到下面的路径补全，列出一堆文件。
    # 1.13.2：只有紧跟在 `-t` / `--tty` 后的那一词是程序名。再往后的词是
    # 子进程的参数，必须按路径补全 —— 以前 `! -t python t/1<Tab>` 也去补
    # PATH 里的程序名，当前目录的文件一个都不出。
    my Bool $meta-word = $cmd eq '--tty' || $cmd eq '-t';
    my Int $seen = $before.trim.chars ?? $before.trim.split(/\s+/).elems !! 0;
    if $bang.chars && !$close.chars && $meta-word && $seen <= 1
       && !$frag.contains('/') && !$frag.contains('\\')
       && !$frag.starts-with('-') {
        return Rakuish::REPL::Complete::fuzzy-words($frag, path-executables())
            .map({ $keep ~ $before ~ $_ ~ ' ' }).List;
    }

    # 1.58.1 / ADR-0102 补记：`!!cmd <Tab>` / `!cmd <Tab>` 在第一参数位补
    # 子命令（raku-pm publish / git stash …）。内置命令仍走各自路径补全；
    # 表未命中时按需探测一次（会话内 %!sub-cache 缓存，空结果也记）。
    # `! --tty raku-pm <Tab>` 同样按真正的程序名（第二词）查表。
    if $bang.chars && !$close.chars && !$frag.starts-with('-') {
        my Str $sub-cmd = $cmd;
        my Int $arg-pos = $seen;
        if $meta-word {
            my @mw = $before.trim.split(/\s+/);
            $sub-cmd = @mw.elems > 1 ?? @mw[1].Str !! '';
            $arg-pos = $seen - 1;
        }
        if $sub-cmd.chars && $arg-pos <= 1 && !(OPTIONS{$sub-cmd}:exists) {
            my @subs;
            if %!sub-cache{$sub-cmd}:exists {
                @subs = %!sub-cache{$sub-cmd}.List;
            }
            else {
                my %t = Rakuish::REPL::OptTable::lookup($sub-cmd);
                @subs = (%t<subcommands> // ()).List;
                if !@subs.elems {
                    my $r = Rakuish::REPL::OptTable::resolve-executable($sub-cmd);
                    if $r.defined {
                        my %e = Rakuish::REPL::OptTable::probe-command(
                            $sub-cmd, :budget(1.5e0));
                        if %e.elems {
                            %e<probed-at> = now.Int;
                            Rakuish::REPL::OptTable::update($sub-cmd, %e, :resolved($r));
                            Rakuish::REPL::OptTable::save;
                            @subs = (%e<subcommands> // ()).List;
                        }
                    }
                }
                %!sub-cache{$sub-cmd} = @subs.List;
            }
            if @subs.elems {
                my @hit = $frag.chars
                    ?? Rakuish::REPL::Complete::fuzzy-words($frag, @subs).List
                    !! @subs.List;
                return @hit.map({ $keep ~ $before ~ $_ ~ ' ' }).List if @hit.elems;
            }
        }
    }

    # 0.75.0 / ADR-0012 §2：`-` / `--` 前缀补该命令的选项，别拿去当文件名找。
    # 返回「完整替换行」，与路径补全的约定一致。
    # 1.32.0：内置命令走静态 OPTIONS 表；`!` 模式里 PATH 的外部程序（git /
    # python 之类）不在表里，改查参数结构表（OptTable，后台扫描铺满）→
    # 未命中才 on-demand 探测 --help/-h//?。
    if $frag.starts-with('-') {
        my Str $target = $cmd;
        my Str $sub = '';
        my @w = $prefix.split(/\s+/);
        # `! -t prog -<Tab>`：`-t`/`--tty` 是元选项，真正要补的是第二词的
        # 程序选项（1.13.2 的程序名补全只覆盖程序位本身）。
        if $cmd eq '--tty' || $cmd eq '-t' {
            $target = @w[1] if @w.elems > 1;
            $sub = @w[2] if @w.elems > 2;
        }
        elsif @w.elems > 2 {
            # `!git stash -`：第二个词是子命令，选项优先查表里的 opts-of
            $sub = @w[1];
        }
        my @opts;
        if OPTIONS{$target}:exists {
            @opts = OPTIONS{$target}.list;
        }
        elsif $bang.chars {
            # 1.32.0：表驱动 —— 子命令选项（git stash -）→ 命令选项 → on-demand
            # 1.58.1：raku-pm 这类工具顶层没有选项、子命令选项在 `help <sub>`，
            # 而且顶层与子命令探测都要 1s 级启动时间；按需探测路径单独放宽
            # 到 1.5s，并把 `help` 子命令线索传给 probe-subcommand。
            my %t = Rakuish::REPL::OptTable::lookup($target);
            if $sub.chars {
                if !%t.elems && !(%!sub-cache{$target}:exists) {
                    my $r0 = Rakuish::REPL::OptTable::resolve-executable($target);
                    if $r0.defined {
                        my %e = Rakuish::REPL::OptTable::probe-command(
                            $target, :budget(1.5e0));
                        %!sub-cache{$target} = (%e<subcommands> // ()).List;
                        if %e.elems {
                            %e<probed-at> = now.Int;
                            Rakuish::REPL::OptTable::update($target, %e, :resolved($r0));
                            Rakuish::REPL::OptTable::save;
                            %t = %e;
                        }
                    }
                }
                if %t.elems && (%t<opts-of>:exists) && (%t<opts-of>{$sub}:exists) {
                    @opts = %t<opts-of>{$sub}.List;
                }
                elsif %t.elems {
                    # 表里有该命令、用户在子命令位（git stash -）→ on-demand
                    # 探测并写回；超时不写空结果，成功但无选项才缓存空表。
                    my $r = Rakuish::REPL::OptTable::resolve-executable($target);
                    if $r.defined {
                        my Bool $help-sub = so (%t<subcommands> // ()).List.grep(* eq 'help');
                        my ($t2, $timed) = Rakuish::REPL::OptTable::probe-subcommand(
                            $r, $sub, :budget(1.5e0), :$help-sub);
                        @opts = Rakuish::REPL::OptTable::extract-opts($t2) unless $timed;
                        unless $timed {
                            %t<opts-of> = %() unless %t<opts-of>:exists;
                            %t<opts-of>{$sub} = @opts;
                            Rakuish::REPL::OptTable::update($target, %t, :resolved($r));
                            Rakuish::REPL::OptTable::save;
                        }
                    }
                    @opts = self!probe-options($target) unless @opts.elems;
                }
                else {
                    @opts = self!probe-options($target);
                }
            }
            else {
                @opts = self!probe-options($target);
            }
            # 首次 `!` 模式选项补全：后台启动扫描（每进程一轮），把整张表铺起来
            Rakuish::REPL::OptTable::kick-scan;
        }
        @opts.push('--help', '-?');
        return @opts.grep({ .Str.starts-with($frag) }).map(*.Str).sort.unique
                   .map({ $keep ~ $before ~ $_ ~ ' ' }).List;
    }

    # 路径补全只剩一次调用：`. / ..`、`~/`、隐藏文件三条规则都在
    # !path-candidates 里（0.154.0 / V-358）。
    self!path-candidates($keep, $before, $frag, :$close).List;
}

# 1.32.0：PATH 外部命令的 `-` 选项。
# 三级：会话缓存（%!opt-cache）→ 持久参数结构表（OptTable，指纹新鲜零 spawn）
# → on-demand 探测并写回表（下次启动直接读）。
# 1.58.1 / ADR-0102 补记：on-demand 不再用 Proc::Async 直接 spawn 裸命令名
# （Windows `.bat` 包装如 raku-pm 会异步裸抛把引擎带走），统一走 OptTable
# 的 `run` 线程 + try 探测；`resolve-executable` 先定位到真实 `.bat` 路径。
method !probe-options(Str $cmd --> List) {
    # 注意：哈希值读出来是 item（Scalar 包着 Array），直接赋给 @ 会变成
    # 单元素嵌套（[ [ ... ] ]），必须 .flat 展开。
    return %!opt-cache{$cmd}.flat.List if %!opt-cache{$cmd}:exists;
    my @opts;
    my %t = Rakuish::REPL::OptTable::lookup($cmd);
    if !%t.elems {
        my $r = Rakuish::REPL::OptTable::resolve-executable($cmd);
        if $r.defined {
            # 1.5s 而非后台扫描的 0.7s：raku-pm 这类 Raku 脚本包装冷启动
            # 约 1s，0.7s 会把首次 Tab 误判成挂起。
            my %e = Rakuish::REPL::OptTable::probe-command($cmd, :budget(1.5e0));
            if %e.elems {
                %e<probed-at> = now.Int;
                Rakuish::REPL::OptTable::update($cmd, %e, :resolved($r));
                Rakuish::REPL::OptTable::save;
                %t = %e;
                %!sub-cache{$cmd} = (%e<subcommands> // ()).List;
            }
        }
    }
    @opts = (%t<options> // ()).List if %t.elems;
    %!opt-cache{$cmd} = @opts;
    @opts;
}

# 1.0.2：把 `!` 行光标前的部分按 shell 分隔符切段。
# 返回 (前面各段原文, 当前段, 分隔符)。分隔符 ∈ '' / '|' / '>' / '<'；
# 重定向（>/<）的分隔符用来判断当前词只可能是路径，管道（|）后则是命令位。
# 引号内的分隔符不算数（`! echo "a | b"`）。
method !bang-split(Str $s --> List) {
    my @c = $s.comb;
    my Str $quote = '';
    my Int $head = 0;
    my Str $op = '';
    my Int $i = 0;
    while $i < @c.elems {
        my Str $ch = @c[$i];
        if $quote.chars {
            $quote = '' if $ch eq $quote;
            $i++;
            next;
        }
        if $ch eq '"' || $ch eq q{'} {
            $quote = $ch;
            $i++;
            next;
        }
        if $ch eq '|' || $ch eq '>' || $ch eq '<' {
            $op = $ch;
            $i++;
            # `>>` / `<<` 是同一个运算符，别把第二个当成新的空段
            $i++ if $op ne '|' && $i < @c.elems && @c[$i] eq $ch;
            $head = $i;
            next;
        }
        $i++;
    }
    my Str $seg = $s.substr($head);
    # 分隔符后的空白归前段，当前段从第一个非空白字符开始
    if $seg ~~ /^(\s+)/ {
        my Int $n = $0.chars;
        $head += $n;
        $seg = $seg.substr($n);
    }
    ($s.substr(0, $head), $seg, $op)
}

# 0.156.0 / V-364：给「字符串字面量里的路径」用的公开入口。
# `open-data('tmp/` 这种前缀不是 shell 词，走不到 completions 的参数位分支；
# Session 的补全 role 需要在字符串上下文里单独要一次路径候选。$before 是
# 引号之前（含引号）的原文，候选要把它原样拼回去，用户输入框里才是一条完整行。
method path-completions(Str $frag, Str :$before = '' --> List) {
    self!path-candidates('', $before, $frag).List;
}

# 路径候选：`cmd <Tab>` 与命令位的文件名回退共用这一处。
# 三个历史缺口都是这里补的：
#   1. `.` / `..` —— Rakudo 的 dir 不返回这两个条目，于是 `cd ..<Tab>`、
#      `ls .<Tab>` 永远零候选；
#   2. `~/...` —— 扫描目录换成 $*HOME，但候选里保留用户敲的 `~/` 前缀
#      （不把用户名下的绝对路径吐回输入框）；
#   3. 只有 base 以 `.` 开头才列隐藏文件，`ls <Tab>` 不该冒出 .hidden。
# :word 表示命令位（零命令命中时）：文件候选取尾随空格、目录仍取 '/'。
# :close 是用户已经敲下的开引号（`"` / `'`）：命中文件时把收尾引号补回去，
# 否则替换整行后引号不配对（`! cat "a.t` → `! cat "a.txt"`）。目录仍只补 '/'。
# 1.40.0 / ADR-0095：补全专用的目录清单短缓存。`$!sys.ls` 会对每个条目
# stat 一遍，本机 28 条目的仓库根实测 ~20 ms/次 —— 正好卡在每一键的补全
# RPC 上。连续敲键 1.5 s 内只列一次目录；Shell 命令一执行（handle 入口）
# 整表清空，所以 cd / mkdir / rm 之后立刻看到新状态。
method !completion-entries(Str $scan, Bool $all --> List) {
    my Str $key = $!sys.cwd.Str ~ "\x1f" ~ $scan ~ "\x1f" ~ ($all ?? 'a' !! 'n');
    my $now = now;
    # 只用短 TTL（不 stat 判旧：Windows 上 `$!sys.stat` 一次 6 ms，比省下的还多）。
    # 目录真被 Shell 命令改过时 handle 入口已经整表清空；Raku 代码里 spurt 的文件
    # 最多晚 COMP-DIR-TTL 出现 —— 用户敲完 `cat x<Tab>` 通常早过这个窗口。
    if %comp-dir-cache{$key}:exists {
        my %hit = %comp-dir-cache{$key};
        return %hit<entries>.List if ($now - %hit<at>) < COMP-DIR-TTL;
    }
    # 1.54.0：补全只读名称 + is-dir，改为优先调用 native rakuish_list_dir —
    # Rakudo 2026.11/Windows 上 IO::Path.basename / .d 首次特化开销极高
    # （151 条目冷态 65+83 ms，稳态才 ~1 ms），native 单次枚举压到 ~1 ms。
    # 仍走 $!sys.resolve 保留 ~ 展开与 root 沙箱校验；native 不可用退回 IO.dir。
    my IO::Path $dir = try { $!sys.resolve($scan) };
    my @cand;
    if $dir.defined && $dir.d {
        # 1.57.1：require 后用**静态全限定名**调用。1.56.0 的
        # `::('Rakuish::Search::Native::list-dir')` 查不到子例程（::() 只解析
        # 类型/包，子例程要 & 或静态名），每次都静默走 fallback；安装态的
        # Installation 仓库下还会报 No such symbol 警告。
        my $flat = (try {
            require Rakuish::Search::Native;
            Rakuish::Search::Native::list-dir($dir.Str, $all);
        });
        if $flat.defined {
            my Int $half = $flat.elems div 2;
            for ^$half -> $i {
                @cand.push([$flat[$i * 2].Str, $flat[$i * 2 + 1] eq 'd']);
            }
        }
        else {
            for (try { $dir.dir } // ()) -> $child {
                my Str $name = try { $child.basename.Str } // '';
                next unless $name.chars;
                next if !$all && $name.starts-with('.');
                my Bool $is-dir = ?(try { $child.d } // False);
                @cand.push([$name, $is-dir]);
            }
        }
    }
    %comp-dir-cache{$key} = %( at => $now, entries => @cand.List );
    @cand.List;
}

method !path-candidates(Str $bang, Str $before, Str $frag,
                        Bool :$word = False, Str :$close = '' --> List) {
    my Str $dir = '';
    my Str $base = $frag;
    if $frag.contains('/') || $frag.contains('\\') {
        my Int $slash = max($frag.rindex('/') // -1, $frag.rindex('\\') // -1);
        $dir = $frag.substr(0, $slash + 1);
        $base = $frag.substr($slash + 1);
    }

    my Str $scan = $dir.chars ?? $dir !! '.';
    # 光敲 `~` 的人想补的是 `~/`，不是 HOME 下名字以 `~` 开头的文件。
    if $base eq '~' && !$dir.chars {
        return ($bang ~ $before ~ '~/').List;
    }
    if $scan.starts-with('~') && $*HOME.defined {
        my Str $rest = $scan.substr(1);
        $rest = $rest.substr(1) if $rest.starts-with('/') || $rest.starts-with('\\');
        # 与 !expand-home 同口径：用 IO::Path.add 按段拼接，避免 Windows 上
        # `C:\Users\x` 与 '/' 混拼（`$*HOME.Str ~ '/' ~ $rest` 旧写法）。
        $scan = $rest.chars ?? $*HOME.add($rest).Str !! $*HOME.Str;
    }
    # HOME 语义特殊：`.ssh` / `.config` / `.local` 是 HOME 的正常内容，
    # 只列非隐藏条目会让 `~/<Tab>` 在容器/CI 里经常零候选。普通目录
    # （`ls <Tab>`）仍只在用户敲了 `.` 前缀时才列隐藏文件。
    my Bool $in-home = $scan eq ($*HOME.defined ?? $*HOME.Str !! '');

    my @cand;
    for self!completion-entries($scan, $in-home || $base.starts-with('.')) -> $e {
        @cand.push([$e[0], $e[1]]);
    }
    if $base.chars && $base.starts-with('.') {
        @cand.push(['.', True], ['..', True]);
    }

    my @out;
    for @cand -> $c {
        my Str $name = $c[0];
        # 命令位按大小写不敏感筛（命令名都是小写，用户敲 `c<Tab>` 时
        # 想看到 CHANGELOG.md）；参数位保持文件系统语义，区分大小写。
        my Bool $hit = $word ?? $name.lc.starts-with($base.lc)
                              !! $name.starts-with($base);
        next unless $hit;
        my Str $tail = $c[1] ?? '/' !! ($close.chars ?? $close !! ($word ?? ' ' !! ''));
        @out.push($bang ~ $before ~ $dir ~ $name ~ $tail);
    }
    @out.sort.List;
}

method !cmd-jobs(@args --> Result) {
    my $t = $!sys.jobs;
    my Str $out = $t.elems ?? $t.to-text !! '没有后台任务';
    self!ok('jobs', $t, :$out);
}

method !has-unquoted-meta(Str $s, Bool :$braces = False --> Bool) {
    my Str $quote = '';
    my Bool $esc = False;
    for $s.comb -> $c {
        if $esc { $esc = False; next }
        if $quote ne '' {
            if $quote eq '"' && $c eq '\\' { $esc = True }
            elsif $c eq $quote { $quote = '' }
            next;
        }
        if $c eq q{'} || $c eq q{"} { $quote = $c; next }
        if $c eq '\\' { $esc = True; next }
        return True if $c ~~ /<[%@&();|<>]>/;
        return True if $braces && $c ~~ /<[\[\]{}]>/;
    }
    False;
}

method handle(Str $line --> Result) {
    my Str $trim = $line.trim;
    return Nil unless $trim.chars;
    %comp-dir-cache = %();           # 1.40.0：真有命令在跑 → 补全目录缓存作废
    my @args = self!split($trim);
    return Nil unless @args.elems;

    my Str $cmd = @args.shift.Str;
    @args = @args.map({ self!expand-home(.Str) }).List;
    @args = self!expand-env(@args);

    return Nil unless $cmd (elem) COMMANDS;

    # 未展开的 $NAME 仍是 Raku 变量，交回 Raku；已由会话 env 展开的没有 $。
    # `set -o noexpand` 是用户显式要求「别展开」，此时字面 $ 必须当参数传下去。
    return Nil if !$!noexpand && @args.elems
                  && @args.grep({ .Str.contains('$') }).elems;

    if @args.grep({ .Str eq '--help' || .Str eq '-?' }).elems {
        my Str $usage = self.usage($cmd);
        return self!ok('help', $cmd, :out($usage)) if $usage.chars;
    }

    # 只处理真正实现的 Shell 命令；其余（write/append/exec/...）是 Raku API，
    # 保留 help/补全条目，但执行时交回 Raku。
    return Nil unless $cmd (elem) SHELL-COMMANDS;

    # 1.21.0 / ADR-0086：功能包关闭时给出明确提示，不静默交回 Raku。
    my Str $feat = (SHELL-FEATURES{$cmd} // '').Str;
    if $feat.chars && !(%.features{$feat} // True).Bool {
        return self!err('feature', "功能 {$feat} 未启用: {$cmd}（用 enable {$feat} 打开）");
    }

    if @args.grep({ $_ eq '|' || $_ eq '>' || $_ eq '>>' || $_ eq '<' }).elems {
        return self!err('shell', '不支持管道/重定向；用 ! 交给外部 argv 程序');
    }

    # 只看引号外的元字符。`echo "a;b"`、`cat "file(1).txt"` 是字面参数，
    # 不应因为引号内的标点被误交给 Raku。
    if $cmd ne 'export' && $cmd ne 'grep' && $cmd ne 'doc'
       && self!has-unquoted-meta($line) {
        return Nil;
    }
    if $cmd ne 'glob' && $cmd ne 'export' && $cmd ne 'grep' && $cmd ne 'doc'
       && self!has-unquoted-meta($line, :braces) {
        return Nil;
    }

    given $cmd {
        when 'cd'    { self!cmd-cd(@args) }
        when 'pwd'   { self!cmd-pwd(@args) }
        when 'clear' { self!cmd-clear(@args) }
        when 'ls'    { self!cmd-ls(@args) }
        when 'cat'   { self!cmd-cat(@args) }
        when 'read'  { self!cmd-read(@args) }
        when 'rm'    { self!cmd-rm(@args) }
        when 'mkdir' { self!cmd-mkdir(@args) }
        when 'cp'    { self!cmd-cp(@args) }
        when 'mv'    { self!cmd-mv(@args) }
        when 'stat'  { self!cmd-stat(@args) }
        when 'echo'  { self!cmd-echo(@args) }
        when 'head'  { self!cmd-head-tail('head', @args) }
        when 'tail'  { self!cmd-head-tail('tail', @args) }
        when 'export' { self!cmd-export(@args) }
        when 'unset'  { self!cmd-unset(@args) }
        when 'touch'  { self!cmd-touch(@args) }
        when 'glob'   { self!cmd-glob(@args) }
        when 'grep'   { self!cmd-grep(@args) }
        when 'wc'     { self!cmd-wc(@args) }
        when 'help'   { self!cmd-help(@args) }
        when 'jobs'   { self!cmd-jobs(@args) }
        when 'which'  { self!cmd-which(@args) }
        when 'version' { self!cmd-version }
        when 'open'   { self!cmd-open(@args) }
        when 'chart'  { self!cmd-chart(@args) }
        when 'doc'      { self!cmd-doc(@args) }
        when 'pushd'    { self!cmd-pushd(@args) }
        when 'popd'     { self!cmd-popd(@args) }
        when 'dirs'     { self!cmd-dirs(@args) }
        when 'bookmark' { self!cmd-bookmark(@args) }
        default       { Nil }
    }
}
