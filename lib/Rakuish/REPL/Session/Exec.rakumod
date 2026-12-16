# Rakuish::REPL::Session::Exec —— `!` 命令行分发（0.152.0 / ADR-0066 / V-356）
#
# 这里只做一件事：把以 `!` 开头的一行解释成一次外部命令 / 管道 / 透传，并返回
# Result。会话命令、shell 习惯命令、Raku 求值都留在 Session 的 !eval-line-body。
#
# 退出语义：**返回 Result = 已处理**；返回 Nil = 这一行不是 `!` 命令（`!=` / `!~~`
# 是 Raku 运算符，必须落回 Raku 求值），由调用方继续往下分流。
#
# 元选项（只认第 1 段开头的 token，作用在整条管道上）：
#   --tty / -t        把终端借给交互式程序（ADR-0007；0.144.0 起可与管道共存）
#   !!命令            同上（1.5.2 / V-395）：`!!vim` ≡ `! --tty vim`
#   --capture         强制捕获（关掉流式）
#   --pipe / -P       末段输出直写终端，不攒进 Result（透传，V-349）
#   --pipefail        退出码取最右非零段
#   --stdin FILE      首段 stdin 从文件流式接入
#   --timeout-ms N / --no-timeout
#   --                之后全部按字面 argv
#
# 状态一律经公开访问器读写（ADR-0060 §3.2）：$.sys / $.index / $.stream-out /
# &.tty-handler / &.pipe-handler。依赖的 !split-argv / !split-pipeline /
# !unclosed-quote / !remember / !strict-result / !emit-chunk 留在 Session，
# role 方法按名字调用它们（ADR-0060 §2 实测可行）。

unit role Rakuish::REPL::Session::Exec;

use Rakuish::Result;
use Rakuish::REPL::Shell;      # win-cmd-builtin-argv
# 1.33.4 / Phase 3：删掉未使用的 use Rakuish::REPL::Highlight（Exec 不引用任何
# Highlight 符号；set-continuation 已由 Rakuish::REPL::Continuation 提供）。

# 0.162.0：把一段 `!` 命令里的重定向摘出来（顶层、引号外）。
#
# 只认六个运算符：`>` `>>` `<` `2>` `2>>` `2>&1`。规则刻意跟 bash 对齐，
# 但有一处故意不同：`2>&1` 与 `2>` 的书写顺序**不影响**结果 —— 它统一表示
# 「stderr 跟随 stdout 的目标」，不做 fd 级的顺序语义（本实现根本没有 fd）。
#
# 边界：
#   · 引号内的 `>` 是字面量（`! grep "a>b" f` 照旧）；
#   · `2>` 只在 token 起点识别（`! echo hi2>f` 是 stdout 重定向到 f，
#     与 bash 一致）；`>` / `<` 不要求 token 起点（`! cmd a>b` 也重定向）；
#   · 目标可紧贴（`>f.txt`）也可分开（`> f.txt`），带引号则按引号内容取；
#   · 没有反斜杠转义 —— 要传字面量运算符就加引号，或整行用 `! --`。
#
# 返回 Hash：
#   cmd   => 去掉重定向后的命令文本（仍然要过 !split-argv）
#   out   => %(path, append) 或 %()；err 同形
#   in    => %(path) 或 %()
#   merge => Bool（出现过 `2>&1`）
#   error => Str（空串表示没出错）
# 同一路出现多次时**后者覆盖前者**（bash 的 last-wins）。
method !split-redirect(Str $s --> Hash) {
    my Str $cmd   = '';
    my Str $quote = '';
    my Bool $token-start = True;
    my %out;
    my %err;
    my %in;
    my Bool $merge = False;
    my Str $error  = '';
    my Int $n = $s.chars;
    my Int $i = 0;

    # 读一个重定向目标：跳过空白；引号整体取内容，否则读到空白 / `>` / `<`。
    my &take-target = sub (Int $from --> List) {
        my Int $j = $from;
        $j++ while $j < $n && $s.substr($j, 1) ~~ /\s/;
        return ('', $j, '重定向缺少目标文件') if $j >= $n;
        my Str $first = $s.substr($j, 1);
        my Str $path  = '';
        if $first eq "'" || $first eq '"' {
            my Str $q = $first;
            $j++;
            while $j < $n {
                my Str $c = $s.substr($j, 1);
                $j++;
                last if $c eq $q;
                $path ~= $c;
            }
            return ('', $j, '重定向目标为空') unless $path.chars;
            return ($path, $j, '');
        }
        while $j < $n {
            my Str $c = $s.substr($j, 1);
            last if $c ~~ /\s/ || $c eq '>' || $c eq '<';
            $path ~= $c;
            $j++;
        }
        return ('', $j, '重定向目标为空') unless $path.chars;
        # `1>&2` / `2>&2` 这类 fd 级重定向不在支持范围，明确拒绝，
        # 否则会把 `&2` 当成文件名静默落盘。
        return ('', $j, '不支持 fd 级重定向，只支持 2>&1') if $path.starts-with('&');
        ($path, $j, '');
    };

    while $i < $n {
        my Str $ch = $s.substr($i, 1);
        if $quote ne '' {
            $cmd ~= $ch;
            $quote = '' if $ch eq $quote;
            $i++;
            next;
        }
        if $ch eq "'" || $ch eq '"' {
            $quote = $ch;
            $cmd ~= $ch;
            $token-start = False;
            $i++;
            next;
        }
        if $ch ~~ /\s/ {
            $cmd ~= $ch;
            $token-start = True;
            $i++;
            next;
        }
        # 2> / 2>> / 2>&1（只在 token 起点）
        if $token-start && $ch eq '2'
           && $i + 1 < $n && $s.substr($i + 1, 1) eq '>' {
            my Bool $append = $i + 2 < $n && $s.substr($i + 2, 1) eq '>';
            my Int  $j = $i + 2 + ($append ?? 1 !! 0);
            if !$append && $j + 1 < $n && $s.substr($j, 2) eq '&1' {
                $merge = True;
                $i = $j + 2;
                $token-start = True;
                next;
            }
            my ($p, $ni, $e) = take-target($j);
            if $e.chars { $error = $e; last }
            %err = path => $p, append => $append;
            $i = $ni;
            $token-start = True;
            next;
        }
        if $ch eq '>' {
            my Bool $append = $i + 1 < $n && $s.substr($i + 1, 1) eq '>';
            my Int  $j = $i + 1 + ($append ?? 1 !! 0);
            my ($p, $ni, $e) = take-target($j);
            if $e.chars { $error = $e; last }
            %out = path => $p, append => $append;
            $i = $ni;
            $token-start = True;
            next;
        }
        if $ch eq '<' {
            my ($p, $ni, $e) = take-target($i + 1);
            if $e.chars { $error = $e; last }
            %in = path => $p;
            $i = $ni;
            $token-start = True;
            next;
        }
        $cmd ~= $ch;
        $token-start = False;
        $i++;
    }

    my %res;
    %res<cmd>   = $cmd.trim;
    # 显式赋值，别用 `%( out => %out )` —— 哈希变量在列表上下文会摊平，
    # 究竟落成「一个 Hash 值」还是「path/append 两个键」取决于版本。
    %res<out>   = %out;
    %res<err>   = %err;
    %res<in>    = %in;
    %res<merge> = $merge;
    %res<error> = $error;
    %res
}

method !dispatch-bang(Str $t --> Any) {
    my Str $next = $t.chars > 1 ?? $t.substr(1, 1) !! '';
    if $next ne '=' && $next ne '~' {
        my Str $next = $t.chars > 1 ?? $t.substr(1, 1) !! '';
        if $next ne '=' && $next ne '~' {
            # 1.5.2 / V-395：`!!命令` 是 `! --tty 命令` 的简写（连写或留空格都行）。
            my Bool $bang-tty = $t.starts-with('!!');
            my Str $cmdline = $t.substr($bang-tty ?? 2 !! 1).trim;
            if $.parse.unclosed-quote($cmdline) {
                return self!strict-result(
                    Result.new(:!ok, :code(127), :op<exec>,
                               :err('! 命令的引号未闭合')));
            }
            # 0.143.0 / V-347：先按顶层 `|` 切段，再解析第 1 段的 argv。
            # 0.162.0：每段再摘出顶层重定向（`>` `>>` `<` `2>` `2>>` `2>&1`）。
            # `! -- ...` 整行不解析重定向 —— 与元选项 `--` 的「之后全字面」
            # 保持一致，也给「真的要传字面量 >」留了唯一逃生口。
            my @raw-segs  = $.parse.split-pipeline($cmdline);
            my @head-argv = $.parse.split-argv(@raw-segs[0].Str);
            my Bool $bare = so (@head-argv.elems && @head-argv[0].Str eq '--');
            my @specs = @raw-segs.map: -> $seg {
                $bare
                    ?? %( cmd => $seg.Str, out => %(), err => %(), in => %(),
                          merge => False, error => '' )
                    !! self!split-redirect($seg.Str)
            };
            for @specs -> $sp {
                if $sp<error>.Str.chars {
                    return self!strict-result(Result.new(
                        :!ok, :code(127), :op<exec>,
                        :err('! 重定向: ' ~ $sp<error>.Str)));
                }
            }
            my @argv = $.parse.split-argv(@specs[0]<cmd>.Str);
            # 0.70 / ADR-0007：`! --tty` / `! -t` 是显式 TTY 直通的元选项，
            # 只认首个 token；`! -- ...` 之后全部按字面 argv，不再解析元选项。
            # 0.90.0 / ADR-0024：同一层新增 `--capture` / `--timeout-ms` /
            # `--no-timeout`。它们仍属于 rakuish 的分发层，子进程只收到 argv。
            my Bool $tty-mode = $bang-tty;
            my Bool $capture  = False;
            # 0.145.0 / V-349：P1/P2 的三个元选项，与上面几个一样只作用于整条
            # 管道（都只认第 1 段开头的 token）。
            #   --pipe      末段输出不捕获，直写终端（透传）
            #   --pipefail  退出码取最右非零段
            #   --stdin F   首段 stdin 从文件流式接入
            my Bool $pipe-mode  = False;
            my Bool $pipefail   = False;
            my Str  $stdin-file = '';          # 已按会话 cwd / root 解析成绝对路径
            my Int  $timeout-ms = -1;          # -1 = 用 Sys 的默认（30s）
            while @argv.elems {
                my Str $head = @argv[0].Str;
                if $head eq '--' { @argv.shift; last }
                if $head eq '--tty' || $head eq '-t' {
                    $tty-mode = True; @argv.shift; next;
                }
                if $head eq '--pipe' || $head eq '-P' {
                    $pipe-mode = True; @argv.shift; next;
                }
                if $head eq '--pipefail' {
                    $pipefail = True; @argv.shift; next;
                }
                if $head eq '--capture' {
                    $capture = True; @argv.shift; next;
                }
                if $head eq '--stdin' {
                    @argv.shift;
                    my $raw = @argv.shift;
                    unless $raw.defined && $raw.Str.chars {
                        return self!strict-result(Result.new(
                            :!ok, :code(127), :op<exec>,
                            :err('! --stdin 需要一个文件路径')));
                    }
                    # 路径解析交给 Sys（root 沙箱 + 会话 cwd）；解析结果必须是
                    # **绝对路径**：worker 模式下真正读文件的是父进程。
                    my $path;
                    my Str $perr = '';
                    {
                        CATCH { default { $perr = .message } }
                        $path = $.sys.resolve($raw.Str);
                    }
                    unless $path.defined {
                        return self!strict-result(Result.new(
                            :!ok, :code(127), :op<exec>,
                            :err('! --stdin 的路径无效: '
                                 ~ ($perr.chars ?? $perr !! $raw.Str))));
                    }
                    unless $path.e && $path.f {
                        return self!strict-result(Result.new(
                            :!ok, :code(127), :op<exec>,
                            :err('! --stdin 的文件不存在: ' ~ $path.Str.subst(:g, '\\', '/'))));
                    }
                    $stdin-file = $path.Str;
                    next;
                }
                if $head eq '--no-timeout' {
                    $timeout-ms = 0; @argv.shift; next;
                }
                if $head eq '--timeout-ms' {
                    @argv.shift;
                    my $raw = @argv.shift;
                    my $n = $raw.defined ?? (try { $raw.Str.Int }) !! Nil;
                    unless $n.defined && $n >= 0 {
                        return self!strict-result(Result.new(
                            :!ok, :code(127), :op<exec>,
                            :err('! --timeout-ms 需要一个非负整数（毫秒；0 = 不超时）')));
                    }
                    $timeout-ms = $n.Int;
                    next;
                }
                last;
            }
            if $pipe-mode && $capture {
                return self!strict-result(Result.new(
                    :!ok, :code(127), :op<exec>,
                    :err('! --pipe 与 --capture 互斥（透传就是不捕获）')));
            }
            return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                              :err('! 后面没有命令'))) unless @argv.elems;
            my $exe = @argv.shift;
            # 0.130.0 / ADR-0049：Windows cmd 内建（echo / dir / …）没有同名
            # exe。只重写 argv，不引入 shell 语法 —— 细节（白名单 / 转义 /
            # `%VAR%` 不展开）在 Shell::win-cmd-builtin-argv。
            # `--tty` 是「把终端借给交互式程序」，不经过这层（ADR §3）。
            # 0.144.0 / V-348：`--tty` + 管道例外 —— 第 0 段不再独占终端，
            # 只是接上 stdin，仍要按 cmd 内建重写（`! --tty dir | findstr x`）。
            if $*DISTRO.is-win && (!$tty-mode || @specs.elems > 1) {
                my @cmd = Rakuish::REPL::Shell::win-cmd-builtin-argv($exe.Str, @argv);
                if @cmd.elems {
                    $exe = @cmd.shift;
                    @argv = @cmd;
                }
            }
            # 0.162.0：重定向的适用范围与落盘句柄。
            #   · `--tty` 把终端整个交给子进程，没有「重定向」可言；
            #   · `<` 只对首段有意义（后面的 stdin 已接上一段）；
            #   · `>` / `2>` / `2>&1` 只写在末段（`2>` 作用在整条管道的
            #     stderr，与 Result.err 现有口径一致）。
            my Bool $has-redir = @specs.grep({ $_.<out>.elems || $_.<err>.elems
                                               || $_.<in>.elems || $_.<merge> }).elems > 0;
            my $out-spec  = @specs[*-1]<out>;
            my $err-spec  = @specs[*-1]<err>;
            my Bool $merge-err = so @specs[*-1]<merge>;
            if $has-redir {
                if $tty-mode {
                    return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                        :err('! --tty 把终端交给子进程，不能再重定向')));
                }
                my Int $last-i = @specs.end;
                for @specs.kv -> $i, $sp {
                    if $sp<in>.elems && $i > 0 {
                        return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                            :err("! < 只能写在首段（第 {$i + 1} 段的 stdin 已接上一段）")));
                    }
                    if ($sp<out>.elems || $sp<err>.elems || $sp<merge>) && $i != $last-i {
                        return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                            :err("! 重定向只能写在末段（第 {$i + 1} 段不是末段）")));
                    }
                }
                if @specs[0]<in>.elems && $stdin-file.chars {
                    return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                        :err('! < 与 --stdin 只能给一个（都是首段 stdin）')));
                }
                if @specs[0]<in>.elems {
                    my $path;
                    my Str $perr = '';
                    {
                        CATCH { default { $perr = .message } }
                        $path = $.sys.resolve(@specs[0]<in><path>.Str);
                    }
                    unless $path.defined {
                        return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                            :err('! < 的路径无效: '
                                 ~ ($perr.chars ?? $perr !! @specs[0]<in><path>.Str))));
                    }
                    unless $path.e && $path.f {
                        return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                            :err('! < 的文件不存在: ' ~ $path.Str.subst(:g, '\\', '/'))));
                    }
                    $stdin-file = $path.Str;
                }
            }

            # 落盘句柄：路径按会话 cwd / root 解析成绝对路径（worker 模式下
            # 写文件的是本进程，相对路径会随引擎 cwd 漂移）。
            my $fh-out;
            my $fh-err;
            LEAVE {
                try { $fh-out.close } if $fh-out.defined;
                try { $fh-err.close } if $fh-err.defined;
            }
            my &open-sink = sub (Hash $spec, Str $label --> List) {
                my $path;
                my Str $perr = '';
                {
                    CATCH { default { $perr = .message } }
                    $path = $.sys.resolve($spec<path>.Str);
                }
                unless $path.defined {
                    return (Nil, "{$label}: 路径无效: "
                                 ~ ($perr.chars ?? $perr !! $spec<path>.Str));
                }
                unless (try { $path.parent.e }) // False {
                    return (Nil, "{$label}: 目录不存在: {$path.parent.Str.subst(:g, '\\', '/')}");
                }
                my $fh = $spec<append>
                    ?? (try { open $path, :a })
                    !! (try { open $path, :w });
                return (Nil, "{$label}: 无法写入 {$path.Str.subst(:g, '\\', '/')}") unless $fh.defined;
                ($fh, '');
            };
            if $out-spec.elems {
                my ($fh, $e) = open-sink($out-spec, '! >');
                if $e.chars {
                    return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                        :err($e)));
                }
                $fh-out = $fh;
            }
            if $err-spec.elems {
                my ($fh, $e) = open-sink($err-spec, '! 2>');
                if $e.chars {
                    return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                        :err($e)));
                }
                $fh-err = $fh;
            }

            $.index = $.index + 1;
            my $r;
            # 0.143.0 / V-347：顶层 `|` → 引擎内管道（ADR-0056）。
            # 0.144.0 / V-348：`--tty` + 管道 → 父进程执行（ADR-0057）。
            # 元选项仍只认第 1 段开头的 token，作用在整条管道上。
            # `--tty` 不再与管道互斥 —— 那正是本版新增的入口。
            if @specs.elems > 1 {
                my @stages = ([$exe.Str, |@argv.map(*.Str)],);
                for @specs[1 .. *] -> $spec {
                    my @a = $.parse.split-argv($spec<cmd>.Str);
                    unless @a.elems {
                        return self!strict-result(Result.new(
                            :!ok, :code(127), :op<exec>,
                            :err('管道里有空段：不支持 || 与行尾多余的 |')));
                    }
                    my Str $x = @a.shift.Str;
                    # 每段都要过 Windows cmd 内建重写（`! dir | findstr x`）。
                    if $*DISTRO.is-win {
                        my @cmd = Rakuish::REPL::Shell::win-cmd-builtin-argv($x, @a);
                        if @cmd.elems {
                            $x = @cmd.shift.Str;
                            @a = @cmd;
                        }
                    }
                    @stages.push([$x, |@a.map(*.Str)]);
                }
                my %popt = :no-capture, :pipefail($pipefail);
                %popt<stdin-file> = $stdin-file if $stdin-file.chars;
                if $pipe-mode {
                    # 0.145.0 / V-349（P1）：透传 —— 末段输出直写终端、不攒进
                    # Result、默认不设总超时。worker 模式必须交父进程（只有它的
                    # stdout 是真终端）；单进程模式在本进程跑，$*OUT 就是 stdout。
                    # worker 里没有执行器时明确 127，**绝不**把原始输出写进协议
                    # 管道（那会把 REPL 的 NDJSON 流冲垮）。
                    %popt<timeout-ms> = $timeout-ms >= 0 ?? $timeout-ms !! 0;
                    # 0.162.0：有 `>` / `2>` 落盘时在本进程执行 —— 文件句柄
                    # 在本进程，没必要把路径跨协议交给父进程。
                    # 例外：只重定向 stderr 时 stdout 仍要写终端，而 worker 的
                    # `$*OUT` 是协议管道，必须由父进程写；没有相应协议帧，明确拒绝。
                    my $parent-hook = self.pipe-handler;
                    if $fh-err.defined && !$fh-out.defined && $parent-hook.defined {
                        return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                            :err('! --pipe 只重定向 stderr 需要父进程写 stdout；'
                                 ~ '请同时给 `> 文件`，或去掉 --pipe')));
                    }
                    my $hook = ($fh-out.defined || $fh-err.defined)
                        ?? Any !! $parent-hook;
                    my $sink-out = $fh-out.defined
                        ?? -> Str $t { try { $fh-out.print($t); $fh-out.flush } }
                        !! -> Str $t { try { $*OUT.print($t); $*OUT.flush } };
                    my $sink-err = $fh-err.defined
                        ?? -> Str $t { try { $fh-err.print($t); $fh-err.flush } }
                        !! ($merge-err ?? $sink-out
                                       !! -> Str $t { try { $*ERR.print($t); $*ERR.flush } });
                    if $hook.defined {
                        my $got = try { $hook(@stages.List, |%popt) };
                        $r = ($got.defined && $got ~~ Result)
                            ?? $got
                            !! Result.new(:!ok, :code(127), :op<exec>,
                                    :err('管道执行器返回了非 Result: '
                                         ~ ($got // 'Any').raku));
                    }
                    else {
                        $r = $.sys.pipe-exec(@stages, |%popt,
                                             :on-out($sink-out), :on-err($sink-err));
                    }
                    # 输出已在跑的时候写掉了；out/err 留空，避免 render 重放。
                    # 启动失败是例外 —— 那时没有任何输出，err 必须留给 render。
                    my %v = ($r.value ~~ Hash) ?? %($r.value) !! %();
                    unless ?(%v<start-failed> // False) {
                        $r = Result.new(:ok($r.ok), :code($r.code), :op($r.op),
                                        :out(''), :err(''),
                                        :value($r.value), :elapsed($r.elapsed),
                                        :streamed(True));
                    }
                    self!remember($r);
                    return self!strict-result($r);
                }
                if $tty-mode {
                    # 0.144.0 / V-348：只有父进程的 stdin 是真终端 —— 把整条
                    # 管道交给它，首段继承终端、段间照旧泵、末段输出捕获回来
                    # （Out[n] 可用）。无 handler 时明确 127，**绝不**回退引擎
                    # 内：第 0 段会把协议 stdin 吃掉，REPL 当场错位。
                    my $hook = self.pipe-handler;
                    unless $hook.defined {
                        return self!strict-result(Result.new(
                            :!ok, :code(127), :op<exec>,
                            :err('交互式管道需要父进程执行器，但当前没有注册'
                                 ~ '（引擎内不能把终端交给首段）')));
                    }
                    my %topts;
                    %topts<pipefail> = True if $pipefail;
                    %topts<stdin-file> = $stdin-file if $stdin-file.chars;
                    %topts<timeout-ms> = $timeout-ms if $timeout-ms >= 0;
                    # 无附加选项时仍按老签名调用 —— 旧的 hook 闭包没有 slurpy。
                    my $got = %topts.elems
                        ?? (try { $hook(@stages.List, |%topts) })
                        !! (try { $hook(@stages.List) });
                    $r = $got.defined && $got ~~ Result
                        ?? $got
                        !! Result.new(:!ok, :code(127), :op<exec>,
                                :err('管道执行器返回了非 Result: '
                                     ~ ($got // 'Any').raku));
                    # v1 不做父→引擎的块流式：末段输出一次性随结果回来，
                    # 结果必须是非 streamed，否则 render 不会重放 Out[n]。
                    if $r.streamed {
                        $r = Result.new(:ok($r.ok), :code($r.code), :op($r.op),
                                        :out($r.out), :err($r.err),
                                        :value($r.value), :elapsed($r.elapsed),
                                        :streamed(False));
                    }
                    self!remember($r);
                    return self!strict-result($r);
                }
                my %pto = $timeout-ms >= 0 ?? ('timeout-ms' => $timeout-ms) !! %();
                # 0.145.0 / V-349：另两个开关对「捕获式管道」同样生效。
                %pto<pipefail> = True if $pipefail;
                %pto<stdin-file> = $stdin-file if $stdin-file.chars;
                my Bool $pstream = $.stream-out && !$capture;
                # 0.162.0：重定向在引擎内完成（文件句柄本进程持有）。
                # `2>&1` 没有落盘目标时：捕获路径把 err 拼进 out，流式路径
                # 直接把 err 块交给 out 的同一个 sink。
                my Str @merged-chunks;
                my $sink-out = $fh-out.defined
                    ?? -> Str $t { try { $fh-out.print($t); $fh-out.flush } }
                    !! ($pstream ?? -> Str $t { self!emit-chunk('out', $t) } !! Any);
                my $sink-err = $fh-err.defined
                    ?? -> Str $t { try { $fh-err.print($t); $fh-err.flush } }
                    !! ($merge-err
                            ?? ($sink-out.defined
                                    ?? $sink-out
                                    !! -> Str $t { @merged-chunks.push($t) })
                            !! ($pstream ?? -> Str $t { self!emit-chunk('err', $t) } !! Any));
                my %sinkopts;
                %sinkopts<on-out> = $sink-out if $sink-out.defined;
                %sinkopts<on-err> = $sink-err if $sink-err.defined;
                $r = $.sys.pipe-exec(@stages, |%pto, |%sinkopts);
                my %v = ($r.value ~~ Hash) ?? %($r.value) !! %();
                unless ?(%v<start-failed> // False) {
                    my Str $o = $r.out;
                    my Str $e = $r.err;
                    $o = '' if $fh-out.defined;
                    $e = '' if $fh-err.defined;
                    if $merge-err && !$fh-out.defined && !$fh-err.defined && !$pstream {
                        $o = $o ~ @merged-chunks.join;
                        $e = '';
                    }
                    elsif $merge-err { $e = '' }
                    # 流式输出已经实时发过，不能由 render 再放一遍。
                    if $pstream { $o = ''; $e = '' }
                    if $pstream || $fh-out.defined || $fh-err.defined || $merge-err {
                        $r = Result.new(:ok($r.ok), :code($r.code), :op($r.op),
                                        :out($o), :err($e),
                                        :value($r.value), :elapsed($r.elapsed),
                                        :streamed($pstream));
                    }
                }
                self!remember($r);
                return self!strict-result($r);
            }
            if $pipe-mode {
                # 0.145.0 / V-349（P1）：单条命令也按「一段的管道」透传 ——
                # 走同一个 pipe-exec 执行器，语义与 `a | b` 完全一致，不必
                # 为一条命令再写一套直写逻辑。
                my @stages = ([$exe.Str, |@argv.map(*.Str)],);
                my %popt = :no-capture, :pipefail($pipefail);
                %popt<stdin-file> = $stdin-file if $stdin-file.chars;
                %popt<timeout-ms> = $timeout-ms >= 0 ?? $timeout-ms !! 0;
                # 0.162.0：`>` / `2>` 由本进程落盘，不走父进程执行器；
                # 只重定向 stderr 时 worker 的 stdout 仍在协议管道上，拒绝。
                my $parent-hook = self.pipe-handler;
                if $fh-err.defined && !$fh-out.defined && $parent-hook.defined {
                    return self!strict-result(Result.new(:!ok, :code(127), :op<exec>,
                        :err('! --pipe 只重定向 stderr 需要父进程写 stdout；'
                             ~ '请同时给 `> 文件`，或去掉 --pipe')));
                }
                my $hook = ($fh-out.defined || $fh-err.defined)
                    ?? Any !! $parent-hook;
                my $sink-out = $fh-out.defined
                    ?? -> Str $t { try { $fh-out.print($t); $fh-out.flush } }
                    !! -> Str $t { try { $*OUT.print($t); $*OUT.flush } };
                my $sink-err = $fh-err.defined
                    ?? -> Str $t { try { $fh-err.print($t); $fh-err.flush } }
                    !! ($merge-err ?? $sink-out
                                   !! -> Str $t { try { $*ERR.print($t); $*ERR.flush } });
                if $hook.defined {
                    my $got = try { $hook(@stages.List, |%popt) };
                    $r = ($got.defined && $got ~~ Result)
                        ?? $got
                        !! Result.new(:!ok, :code(127), :op<exec>,
                                :err('管道执行器返回了非 Result: '
                                     ~ ($got // 'Any').raku));
                }
                else {
                    $r = $.sys.pipe-exec(@stages, |%popt,
                                         :on-out($sink-out), :on-err($sink-err));
                }
                my %v = ($r.value ~~ Hash) ?? %($r.value) !! %();
                unless ?(%v<start-failed> // False) {
                    $r = Result.new(:ok($r.ok), :code($r.code), :op($r.op),
                                    :out(''), :err(''),
                                    :value($r.value), :elapsed($r.elapsed),
                                    :streamed(True));
                }
            }
            elsif $tty-mode {
                my $hook = self.tty-handler;
                if $hook.defined {
                    # worker 模式：交回父进程执行（ADR-0021 §4）。
                    # hook 自己不抛：它把父进程的结果包装成 Result。
                    $r = $hook($exe, @argv);
                }
                else {
                    # 非 TTY 时 Sys 会抛 X::Rakuish::Unsupported；收敛成失败 Result，
                    # 不让异常穿透 eval-line（管道/脚本必须保持干净）。
                    my Str $start-err = '';
                    {
                        CATCH { default { $start-err = .message } }
                        $r = $.sys.tty-exec($exe, |@argv);
                    }
                    $r = Result.new(:!ok, :code(127), :op<tty-exec>,
                                    :err($start-err)) unless $r.defined;
                }
            }
            else {
                my %to = $timeout-ms >= 0 ?? ('timeout-ms' => $timeout-ms) !! %();
                # 0.145.0 / V-349（P2）：单条命令的 stdin 也可以从文件来。
                %to<stdin-file> = $stdin-file if $stdin-file.chars;
                my Bool $want-stream = $.stream-out && !$capture;
                # 0.162.0：`>` / `2>` / `2>&1` 的 sink。落盘优先于流式显示；
                # `2>&1` 没有文件目标时，捕获路径把 err 拼进 out。
                my Str $merged = '';
                my $sink-out = $fh-out.defined
                    ?? -> Str $t { try { $fh-out.print($t); $fh-out.flush } }
                    !! ($want-stream ?? -> Str $t { self!emit-chunk('out', $t) } !! Any);
                my $sink-err = $fh-err.defined
                    ?? -> Str $t { try { $fh-err.print($t); $fh-err.flush } }
                    !! ($merge-err
                            ?? ($sink-out.defined
                                    ?? $sink-out
                                    !! -> Str $t { $merged ~= $t })
                            !! ($want-stream ?? -> Str $t { self!emit-chunk('err', $t) } !! Any));
                my %sinkopts;
                %sinkopts<on-out> = $sink-out if $sink-out.defined;
                %sinkopts<on-err> = $sink-err if $sink-err.defined;
                $r = $.sys.exec($exe, |@argv, |%to, |%sinkopts);
                my %v = ($r.value ~~ Hash) ?? %($r.value) !! %();
                unless ?(%v<start-failed> // False) {
                    my Str $o = $r.out;
                    my Str $e = $r.err;
                    $o = '' if $fh-out.defined;
                    $e = '' if $fh-err.defined;
                    if $merge-err && !$fh-out.defined && !$fh-err.defined && !$want-stream {
                        $o = $o ~ $merged;
                        $e = '';
                    }
                    elsif $merge-err { $e = '' }
                    # 流式输出已经实时发过，不能由 render 再放一遍。
                    if $want-stream { $o = ''; $e = '' }
                    if $want-stream || $fh-out.defined || $fh-err.defined || $merge-err {
                        $r = Result.new(:ok($r.ok), :code($r.code), :op($r.op),
                                        :out($o), :err($e),
                                        :value($r.value), :elapsed($r.elapsed),
                                        :streamed($want-stream));
                    }
                }
            }
            self!remember($r);
            return self!strict-result($r);
        }
    }
    Nil
}