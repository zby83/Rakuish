unit module Rakuish::REPL::Magic;

# ==================================================================
# 反斜杠魔法命令（设计文档 §8.3 / §14）
# ==================================================================
#
# 0.27.2 从 Rakuish::Loop 迁出：\edit / \hist / \run / \load / \time
# / \inspect / \trace / \watch / \perf / \bt / \config 等全部在这里。
#
# 依赖方向：Magic -> {Platform, Eval, Slow, Shell::*, Config,
# REPL::{Transcript,LineEditor,Printer,ShellDispatch}}；
# **不反向依赖 REPL::Loop**。会话状态（历史 / 配置）通过各模块导出符号访问。

use Rakuish::Platform;
use Rakuish::Eval;               # eval-cell / render-error / store-set / out-at
use Rakuish::Slow;               # time-box / summary-box / count-lines / run-shell / sh-quote
use Rakuish::Shell::Platform;    # default-tmpdir / env-path
use Rakuish::Shell::Engine;      # 后端枚举
use Rakuish::Config;             # %RC / rc-write / known-config-key / coerce-bool
use Rakuish::REPL::Transcript;   # hist-* / repl-magic / 记录与上色
use Rakuish::REPL::LineEditor;   # prompt-for / $LAST-SH-RC
use Rakuish::REPL::Printer;      # 渲染辅助
use Rakuish::REPL::Dispatcher;   # $IN-EDIT-SESSION：续行编辑态
use Rakuish::REPL::ShellDispatch;  # shell-dispatch / shell-quote / expand-path
use Rakuish::Script;             # select-source / 脚本装载
use Rakuish::Text;               # levenshtein：Did you mean 拼写建议
use Terminal::ANSIColor;
# Commands 类：%commit 等 magic 要实例化它（同 Loop 头部注释的 precomp 教训，必须模块级 use）
use Commands;

# ---- 会话级状态（迁出时上移到头部，保证使用点在声明之后）----
our $CURRENT-SESSION is export;
our $WATCH-ON is export = False;
our %WATCH-PREV is export = Hash.new;
our @PERF-HIST is export;                             # 每格 [index, elapsed-ms, src-preview]
our $PERF-ON is export = True;                        # 默认开！每格自动计时
our $PERF-TOTAL-MS is export = 0;
our $BT-ON is export = False;                         # 默认关（精简错误更好读）
our $TRACE-ON is export = False;
our @EDIT-BUFFER is export = [];                      # 编辑会话内的行缓存（无类型，避免 List vs Seq 塞坑）
our $EDIT-FILE is export = Nil;                       # 可选：正在编辑的文件（%edit foo.rakuish 加载）

our sub magic-handler($name --> Nil) is export {
    # `&sub` 作为 Callable 被 `变量target(@words)` 调用时，**收到的是一个 List**
    # （不是平铺的位置参数）—— 实测：签名写 `Str 变量name` 会报
    # `expected Str but got List (("help",))`。
    # 要判断命令名就取第一个元素；要整行用 `$*INPUT`。
    my $n = @($name) ?? @($name)[0] !! q{};
    # 这里是 Commands 的 handler（命名 sub：规避匿名 sub + slurpy 的 caller 解析问题）
    given $n {
        when 'help'  { magic-help() }
        when 'time'  { time-magic($*INPUT) }
        when 'load' { load-magic($*INPUT) }
        when 'quit'  { $*OUT.say(q{bye}) }
        when 'exit'  { $*OUT.say(q{bye}) }
        when 'run'   { run-magic($*INPUT) }
        when 'repl'  { repl-magic($*INPUT) }
        when 'cd'    { my $a = ($*INPUT ~~ /^ \s* 'cd' \s+ (.*?) \s* $/ ?? ~$0 !! q{}); out-line(change-dir($a)); }
        when 'hist'  { hist-magic($*INPUT) }
        when 'shell'  { shell-magic($*INPUT) }
        when 'engine'  { out-line('`%engine` 已改名为 `%shell`（后端 bash / native）；`raku` 后端已改名 `native`。') }
        when 'inspect' { inspect-magic($*INPUT) }
        when 'trace'   { trace-magic($*INPUT) }
        when 'watch'   { watch-magic($*INPUT) }
        when 'perf'      { perf-magic($*INPUT) }
        when 'bt'        { bt-magic($*INPUT) }
        when 'eval-engine' { eval-engine-magic($*INPUT) }
        when 'config'      { config-magic($*INPUT) }
        when 'edit'        { edit-magic($*INPUT) }
        when 'commit'      { commit-magic() }
        when 'cancel'      { cancel-magic() }
        default        {
            my $unknown = @($name) ?? @($name)[0] !! q{};
            $*OUT.say(q{未知 magic: } ~ $*INPUT);
            # Did you mean —— Levenshtein 距离 ≤ 2 的魔法命令
            if $unknown.chars {
                my @known = <help time load run quit repl exit hist shell engine inspect trace watch perf bt eval-engine config edit commit cancel cd>;
                my @suggest = @known.grep({ levenshtein($unknown, $_) ≤ 2 && $_ ne $unknown });
                if @suggest {
                    $*OUT.say(q{Did you mean: } ~ @suggest.join(q{, }) ~ q{?});
                }
            }
            # 未知 magic → 设 LAST-* 为失败
            $LAST-OK = False; $LAST-EXIT = 1; $LAST-ELAPSED-MS = 0;
        }
    }
    # 已知 magic 执行成功 → 重置 LAST-*（它没走 eval-cell 主分支）
    $LAST-OK = True; $LAST-EXIT = 0;
    Nil
}


our sub magic-dispatch(Str $line, :$session) is export {
    $CURRENT-SESSION = $session;

    # Commands 需要 `%*COMMANDS` 动态变量（源码里 `temp $*COMMANDS := self`），
    # 所以每次现建一个对象 —— REPL 的一行输入本来就不是热路径。
    #
    # 注意**不能写成 `Commands.new(...).process(变量line)` 的链式**：
    # 那样 `.process` 拿到的是 Any（`new` 在同类链里返回值传播有坑）。
    # 拆成两步。
    my $c = Commands.new(
        :commands( help => &magic-handler, time => &magic-handler,
                   load => &magic-handler, quit => &magic-handler, run => &magic-handler, repl => &magic-handler,
                   cd => &magic-handler, exit => &magic-handler, hist => &magic-handler,
                   inspect => &magic-handler, trace => &magic-handler,
                   watch => &magic-handler,
                   perf => &magic-handler, bt => &magic-handler,
                   eval-engine => &magic-handler,
                   config => &magic-handler,
                   edit => &magic-handler, commit => &magic-handler, cancel => &magic-handler ),
        :default(&magic-handler),
        :out($*OUT), :err($*ERR),
    );
    $c.process($line);
    Nil
}

our sub shell-magic(Str $line --> Nil) is export {
    my $arg = q{};
    if $line ~~ /^ \s* 'shell' \s+ (.*?) \s* $/ {
        $arg = ~$0;
    }
    $arg = $arg.trim;
    if $arg eq q{} {
        out-line('当前 shell 后端: ' ~ $SHELL-BACKEND
                 ~ '（可选: ' ~ @SHELL-BACKENDS.join(' / ') ~ '；不影响裸输入的 Raku 求值）');
        return;
    }
    unless $arg (elem) @SHELL-BACKENDS {
        out-line('未知 shell 后端: ' ~ $arg
                 ~ '（可选: ' ~ @SHELL-BACKENDS.join(' / ') ~ '）');
        return;
    }
    $SHELL-BACKEND = $arg;
    out-line('shell 后端已切换: ' ~ $arg ~ '（Raku 求值不受影响）');
    Nil
}

our sub eval-engine-magic(Str $line --> Nil) is export {
    my $arg = q{};
    if $line ~~ /^ \s* 'eval-engine' \s+ (.*?) \s* $/ {
        $arg = ~$0;
    }
    $arg = $arg.trim;
    if $arg eq q{} {
        out-line('当前 EVAL 后端: ' ~ $Rakuish::Eval::EVAL-ENGINE
                 ~ '（可选: rakudo / rakupp）');
        return;
    }
    unless $arg eq 'rakudo' || $arg eq 'rakupp' {
        out-line('未知 EVAL 后端: ' ~ $arg ~ '（可选: rakudo / rakupp）');
        return;
    }
    if $arg eq 'rakupp' {
        my $p = Rakuish::Eval::rakupp-path();
        unless $p.chars {
            out-line('rakupp 未找到（设置 RAKUPP 环境变量或安装到 ~/.rakupp/bin/rakupp）');
            return;
        }
        out-line('EVAL 后端已切换: rakupp（' ~ $p ~ '；纯 Raku，无 DSL/run/%STORE）');
    }
    else {
        out-line('EVAL 后端已切换: rakudo（进程内 EVAL，支持完整 DSL）');
    }
    $Rakuish::Eval::EVAL-ENGINE = $arg;
    Nil
}

our sub resolve-editor(--> Str) is export {
    # 1. rc 配置（用户显式设了就用）
    if known-config-key('editor') && %RC<editor>.defined && %RC<editor>.Str.chars {
        my $rc-ed = %RC<editor>.Str.trim;
        return $rc-ed if $rc-ed.chars;
    }
    # 2. 环境变量 $EDITOR
    my $ed = (%*ENV<EDITOR> // q{}).Str.trim;
    return $ed if $ed.chars;
    # 3. 环境变量 $VISUAL（有些系统用这个）
    my $v = (%*ENV<VISUAL> // q{}).Str.trim;
    return $v if $v.chars;
    # 4. 平台默认（Windows: notepad / POSIX: vim —— 差异只在 Platform 后端里）
    platform().default-editor
}

our sub edit-magic(Str $input --> Nil) is export {
    my $body = $input.trim;
    # 剥前缀
    if $body eq '%edit' { $body = q{} }
    elsif $body.starts-with('%edit ') { $body = $body.substr(6).trim }
    elsif $body eq 'edit' { $body = q{} }
    elsif $body.starts-with('edit ')  { $body = $body.substr(5).trim }

    # 没参数 → 提示用法
    unless $body.chars {
        my $ed = resolve-editor();
        out-line('用法: %edit <file>  → 用 ' ~ $ed ~ ' 打开文件');
        out-line('提示: 改默认编辑器 → %config set editor <name> --persist');
        return;
    }

    # 参数当文件名 → resolve-editor() + shell-dispatch
    # shell-dispatch 走 REPL 原生 shell 通道，完整 TTY —— 跟用户直接敲 nano 完全一样
    my $ed = resolve-editor();
    my $file = expand-path($body);   # ~/http.raku → /home/zby/http.raku
    out-line('启动外部编辑器: ' ~ $ed ~ ' ' ~ $file);
    my $cmd = $ed ~ ' ' ~ shell-quote($file);
    shell-dispatch($cmd);
    out-line('编辑器已退出');
    Nil
}

our sub commit-magic(--> Nil) is export {
    unless $IN-EDIT-SESSION {
        out-line('不在编辑会话内。输入 %edit 开始编辑。');
        return;
    }
    # 直接调用 %commit：空 buffer 或用户单独调
    if @EDIT-BUFFER.elems == 0 {
        out-line('buffer 是空的，没有可提交内容。');
    }
    else {
        out-line('已提交 ' ~ @EDIT-BUFFER.elems ~ ' 行（注意：需在编辑会话内随多行一起 %commit 才会执行）');
    }
    $IN-EDIT-SESSION = False;
    @EDIT-BUFFER = [];
    $EDIT-FILE = Nil;
    Nil
}

our sub cancel-magic(--> Nil) is export {
    unless $IN-EDIT-SESSION {
        out-line('不在编辑会话内。');
        return;
    }
    out-line('放弃编辑 buffer (' ~ @EDIT-BUFFER.elems ~ ' 行)');
    $IN-EDIT-SESSION = False;
    @EDIT-BUFFER = [];
    $EDIT-FILE = Nil;
    Nil
}

our sub config-magic(Str $input --> Nil) is export {
    my $body = $input.trim;
    if $body.starts-with('%config') { $body = $body.substr(7).trim }
    elsif $body.starts-with('config') { $body = $body.substr(6).trim }

    # %config / %config list → 打印全部
    if $body eq q{} || $body eq 'list' {
        out-line('Rakuish 配置 (~/.rakuishrc)');
        out-line('═════════════════════════════════════');
        for known-config-key() -> Str $k {
            my $v = %RC{$k} // q{};
            out-line('  ' ~ $k ~ ' = ' ~ $v);
        }
        return;
    }

    # %config get <key>
    if $body.starts-with('get ') {
        my $key = $body.substr(4).trim;
        unless known-config-key($key) {
            out-line('未知配置项: ' ~ $key ~ '（可用: ' ~ known-config-key().join(', ') ~ '）');
            return;
        }
        out-line($key ~ ' = ' ~ (%RC{$key} // q{}));
        return;
    }

    # %config set <key> <value> [--persist]
    if $body.starts-with('set ') {
        my $rest = $body.substr(4).trim;
        # 可选 --persist
        my Bool $persist = False;
        if $rest.ends-with(' --persist') {
            $persist = True;
            $rest = $rest.substr(0, $rest.chars - 10).trim;
        }
        elsif $rest.ends-with('-p') {
            $persist = True;
            $rest = $rest.substr(0, $rest.chars - 2).trim;
        }
        # split key value
        my $key = $rest.words[0] // q{};
        my $val = $rest.elems ?? $rest.words[1..*].join(' ') !! q{};
        unless known-config-key($key) {
            out-line('未知配置项: ' ~ $key ~ '（可用: ' ~ known-config-key().join(', ') ~ '）');
            return;
        }
        # 剥引号：用户输入 %config set editor "nano" 时引号会被当值存
        $val = strip-string-quotes($val);
        # 类型化处理
        if $key eq 'color' || $key eq 'replay' || $key eq 'auto-shell' {
            %RC{$key} = coerce-bool($val);
        }
        else {
            %RC{$key} = $val;
        }
        out-line($key ~ ' = ' ~ %RC{$key} ~ ($persist ?? ' （已写入 ~/.rakuishrc）' !! ' （仅本次会话）'));
        if $persist {
            rc-write(%RC);
        }
        return;
    }

    # 兜底：提示用法
    out-line('用法: %config [list | get <key> | set <key> <value> [--persist]]');
    out-line('可用配置项: ' ~ known-config-key().join(', '));
    Nil
}

our sub magic-help(--> Nil) is export {
    my @lines = (
        'Rakuish · 命令总览',
        '═════════════════════════════════════════════════════════════',
        '',
        '输入模式（按行首第一个非空白字符判定）',
        '  %命令    魔法命令（见下）',
        '  !命令    shell：直通报文，流式输出、保留 ANSI 颜色',
        '  `命令`   反引号 shell：捕获 stdout 作为本格的值',
        '            （显示在 Out[n]，并存入 %STORE<_>）',
        '  其它     当 Raku 求值（my 变量跨行、跨格持久）',
        '            求值失败且首个词是 PATH 里的命令时，自动转交 shell',
        '            （所以 `git status` 直接打就行；关掉见 ~/.rakuishrc 的 auto-shell）',
        '',
        '魔法命令（% 后跟完整命令名；不支持缩写，以免 %h<k> 这类哈希被误判）',
        '  %help    显示本总览',
        '  %time    计时求值：%time 表达式 → Out[n] + 耗时',
        '  %load    载入文件进当前工作区：%load 文件 [-r A-B] [-s 名称]',
        '  %run     运行脚本：%run [--numbers|-n] 脚本.sh',
        '  %repl    会话记录开关：%repl [off|on|clear]',
        '  %hist    历史反查：%hist [子串] [--put] [--pick N] [--all]',
        '  %cd      切换目录：%cd [目录]（默认回家）',
        '  %shell  切换 shell 后端：%shell [bash|native]（默认 bash；不影响 Raku 求值）',
        '  %eval-engine  切换 Raku EVAL 后端：%eval-engine [rakudo|rakupp]（默认 rakudo；rakupp 为子进程 EVAL）',
        '  %quit    退出（别名 %exit）',
        '',
        '内建命令（直接写，不经 %）',
        '  cd       切换目录（裸 cd / !cd / %cd 三种写法等价）',
        '  ls       彩色列出当前目录（!ls 则走真实 shell 并补 --color）',
        '  ll       彩色长列表（含类型字符与大小）',
        '  export   设会话变量（跨格存活）：!export NAME=值',
        '  unset    删会话变量：!unset NAME',
        '',
        '会话状态',
        '  shell 变量跨格存活：!export FOO=bar 之后 !echo $FOO → bar',
        '  同一格内也有效：!export FOO=1 && !echo $FOO',
        '  Raku 侧同名可见：%*ENV<FOO>（shell 变量会镜像过去）',
        '  export 不带参数 → 列出全部会话变量',
        '',
        '管道 / 重定向 / 顺序执行 / 命令替换（原生实现，不经 sh）',
        '  !ls | wc -l          管道',
        '  !cmd > f 2>&1       重定向（< > >> 2> 2>&1 &> 都支持）',
        '  !a && !b            a 成功才跑 b；!a || !b 是 a 失败才跑 b',
        '  !echo $(pwd)        命令替换（反引号也行）；裸位置的结果会分词',
        '  !echo *.txt         通配（含 [abc] / [a-z]）；引号内不展开',
        '  !cat <<EOF          heredoc：接着输入正文，以 EOF 行结束',
        '                      （<<\'EOF\' 不展开正文；<<-EOF 去掉行首制表符）',
        '  !echo ~user         家目录展开（查 /etc/passwd）',
        '  !echo {a,b}         brace 展开（{1..5} 区间也行；引号内不展开）',
        '  !echo $?            上一条命令的退出码（每条 pipeline 都更新）',
        '  !echo $$            本 shell 的 PID（会话内恒定）',
        '',
        '跨格状态 / 特殊变量',
        '  %STORE       跨格共享哈希（our %STORE）；%STORE<_> 是最近一次反引号捕获',
        '  store-set/get/keys   访问 %STORE 的例程',
        '  Out[n] / In[n]   第 n 格的求值结果 / 输入（仅成功才编号）',
        '  my $x        在会话内持久，后续格可直接引用',
        '',
        '配置文件',
        '  ~/.rakuishrc   key = value（# 注释）。可用：color / replay / history',
        '                / auto-shell（关掉「Raku 失败自动转交 shell」）',
        '                优先级：默认值 < 配置文件 < 环境变量（NO_COLOR 强制关颜色）',
        '',
        '快捷键',
        '  Tab       补全：路径 / 已声明的 $@%变量 / Raku 关键字 / 自定义 sub',
        '  块续行    括号 ()/[]/{} 未闭合，或行尾停在运算符上时自动续行（提示符 ....1> ）',
        '  ↑ / ↓     历史翻查（跨会话持久，~/.rakuish-history）',
        '  Ctrl-C    中断当前 cell',
        '  Ctrl-D    续行途中按 = 取消这一块回到主提示符；空闲时按 = 退出（也可 %quit）',
    );
    $*OUT.say(@lines.join("\n"));
}

our sub hist-magic(Str $line) is export {
    # 剥掉命令词：`%hist` / `hist` 都可能（magic 分发传的是原始整行，
    # 而直接调hist-magic 时可能不带 %），顺带容忍中间的空白。
    # `my @w = $line.words` 之后 `@w[0]` 会拿到整个 List（不摊平），
    # 所以一律用 List 型变量 + 下标。
    # 这两个后端里，对「由 List 构造出来的容器」做 `$w[$i]` 下标访问不可靠
    # （实测 `$a` 拿到的是整个数组，于是 `$a eq '--put'` 永远 False）。
    # 唯一在所有情形都验证正确的顺序消费方式是**逐个 shift**，
    # 所以整个 flag 解析写成 shift 循环。
    my $w = Array.new;
    for $line.words -> $one { $w.push: $one }

    my Bool $put  = False;   # 取出到 %STORE
    my Bool $all  = False;   # 列全部
    my Int  $pick = 0;       # 指定第几条（1 起）
    my $rest = Array.new;
    my Bool $first = True;
    while $w.elems {
        my $a = $w.shift;
        if $first {
            $first = False;
            next if $a eq 'hist' || $a eq '%hist';
        }
        if $a eq '--put' {
            $put = True;
        }
        elsif $a eq '--all' {
            $all = True;
        }
        elsif $a eq '--pick' {
            # 下一个词是序号：直接取出来消费掉
            if $w.elems {
                my $nx = $w.shift;
                $pick = $nx.Int;
            }
        }
        elsif $pick < 1 && $a.chars && $a ~~ /^ <[0..9]> + $ / {
            # 也允许裸序号（`%hist 3`）
            $pick = $a.Int;
        }
        else {
            $rest.push: $a;
        }
    }

    # 不要写 `my @h = $HISTORY-LINES // ();` —— 这两个后端里
    # 「List 赋给数组变量」不摊平，整个 List 会变成**单个元素**，
    # 于是后面每个 $l 都是整段历史字符串（静默出错，不报类型错）。
    # 直接把 List 展开成位置参数传给 slurpy 形参。
    my $hl = $HISTORY-LINES // ();
    unless $hl.elems {
        out-line(q{（历史为空）});
        out-line(q{提示: 历史在每次回车后落盘到 ~/.rakuish-history});
        return;
    }

    my $needle = $rest.join(q{ });
    my Int $limit = $all ?? 1000 !! 20;
    # 直接用 List 型变量 + 下标，**不要**写 `my @hits = hist-search(...)` ——
    # List 赋给数组变量在这两个后端不摊平，整个 List 会变成单个元素。
    # **必须**用 `$hl.List`：把一个 List 对象直接传给 `*@lines` slurpy
    # 在这两个后端上**不摊平**（@lines.elems == 1，拿到的是整个 List），
    # 于是下游每个"元素"都是嵌套 List。这是本项目最隐蔽的一个变体，
    # 测法：sub f(*@x){ @x.elems };  f(List(1,2,3)) # => 1（不是 3）
    my $hits = hist-search($hl.List, :$needle, :$limit);

    unless $hits.elems {
        out-line(q{没有匹配的历史: } ~ $needle);
        my $near = hist-nearest($hl.List, :$needle);
        if $near ne q{} {
            out-line(q{  最接近的: } ~ hist-truncate($near, 80));
            out-line(q{  试试 %hist --put } ~ hist-truncate($near, 40));
        }
        return;
    }

    # --pick N / --put：取出到 %STORE，并提示用 ↑ 调回输入行
    my Int $which = 0;
    if $pick > 0 {
        unless $pick <= $hits.elems {
            out-line(q{%hist --pick } ~ $pick ~ q{: 越界（只有 } ~ $hits.elems ~ q{ 条匹配）});
            return;
        }
        $which = $pick;
    }
    elsif $put {
        $which = 1;
    }

    if $which {
        my $got = $hits[$which - 1];
        store-set(q{<last-hist>}, $got);
        out-line(q{→ } ~ hist-truncate($got, 88));
        out-line(q{  已存入 %STORE<last-hist> · 按 ↑ 调回输入行});
        return;
    }

    # 列表模式。
    # 注意：不能写 `for @hits -> $h, $i` —— 这两个后端会只迭代一次并把
    # 整个数组塞给第一个占位符（报 "Too few positionals"，实测踩过）。
    # 用 C: 前缀显式 enumerate。
    my $n = $hits.elems;
    # enumerate 的几种写法在这两个后端都踩过：
    #   `for @h -> $x, $i`  -> 只迭代一次，$x 拿到整个数组（Too few positionals）
    #   `for @h -> C: $i, $x` -> Invalid typename 'C'
    #   `@h.C -> $i, $x { }` -> Unexpected block in infix position
    # 所以用最保守的：显式下标 for 循环（语法是老Raku 就有的，必然可用）。
    # `rjust` 在 MoarVM/rakupp 上都没有，用 sprintf 的宽度格式。
    my Int $li = 0;
    while $li < $hits.elems {
        my $entry = $hits[$li];
        out-line(sprintf(q{  %3d%s%s}, $li + 1, q{  }, hist-truncate($entry)));
        $li = $li + 1;
    }
    out-line(q{共 } ~ $n ~ q{ 条} ~ ($needle ~~ q{} ?? q{} !! q{（匹配 } ~ $needle ~ q{）}));
    out-line(q{%hist --put <子串> 取出最近一条 · --pick <序号> 取指定条});
    Nil
}

our sub run-magic(Str $line) is export {
    my @parts = $line.words;
    @parts.shift if @parts && @parts[0] eq 'run';

    my $want-numbers = False;
    my @paths;
    for @parts -> $p {
        if $p eq '--numbers' || $p eq '-n' {
            $want-numbers = True;
        }
        else {
            @paths.push: $p;
        }
    }

    if !@paths {
        out-line(q{用法: %run [--numbers|-n] 脚本.sh});
        out-line(summary-box(q{run}, 2, :stdout-lines(0), :stderr-lines(0)));
        return;
    }

    my $arg = @paths[0];
    my @script-args = @paths[1..*].grep(*.defined);
    my $f = $arg.IO;
    unless $f.e {
        out-line(qq{rakuish: 找不到脚本：{$arg}});
        out-line(summary-box($arg, 127, :stdout-lines(0), :stderr-lines(0)));
        return;
    }

    my $t0 = now;
    # ⚠ 解释器由 **shebang / 后缀**决定（见 Slow::script-interpreter）：
    #   `.sh` 走 **bash**（不是 dash！dash 没有 brace 展开、没有 [[ ]]）。
    my $arg-str = @script-args.map({ sh-quote($_) }).join(' ');
    my $cmd = script-interpreter($f.Str) ~ ' ' ~ sh-quote($f.Str)
              ~ ($arg-str ?? ' ' ~ $arg-str !! '');
    my $res = run-shell($cmd, :capture(True));
    my $dt = (now - $t0).Real;

    if $res.stdout.trim ne q{} {
        if $want-numbers {
            out-line(number-lines($res.stdout, :numbers(True)));
        }
        else {
            out-line($res.stdout);
        }
    }
    if $res.stderr.trim ne q{} {
        out-line($res.stderr);
    }

    my $so = count-lines($res.stdout);
    my $se = count-lines($res.stderr);
    out-line(summary-box($arg, $res.code, :duration($dt),
                         :stdout-lines($so), :stderr-lines($se)));
    Nil
}

our sub time-magic(Str $line) is export {
    my @parts = $line.words;
    @parts.shift if @parts && @parts[0] eq 'time';

    my $expr = @parts.join(' ');
    if $expr.trim eq q{} {
        out-line(q{用法: %time 表达式});
        out-line(time-box(:duration(0), :status(2)));
        return;
    }

    my $index = $CURRENT-SESSION.defined ?? $CURRENT-SESSION.next-index !! 1;
    my $t0 = now;
    my $r = eval-cell($expr, :index($index));
    my $dt = (now - $t0).Real;

    if $r.ok {
        $CURRENT-SESSION.record($expr, True, $r.value, q{}) if $CURRENT-SESSION.defined;
        out-line(render-out($index, $r.value));
    }
    else {
        my $msg = render-error($r);
        $CURRENT-SESSION.record($expr, False, Nil, $msg) if $CURRENT-SESSION.defined;
        out-line($msg);
    }

    out-line(time-box(:duration($dt), :status($r.ok ?? 0 !! 1)));
    Nil
}

our sub load-magic(Str $line) is export {
    my @parts = $line.words;
    @parts.shift if @parts && @parts[0] eq 'load';

    my $range; my $symbol; my @paths;
    my $i = 0;
    while $i < @parts.elems {
        my $t = @parts[$i];
        if $t eq '-r' || $t eq '--range' {
            $i++; $range = @parts[$i] if $i < @parts.elems;
        }
        elsif $t.starts-with('--range=') || $t.starts-with('-r=') {
            $range = $t.substr($t.index('=') + 1);
        }
        elsif $t eq '-s' || $t eq '--symbol' {
            $i++; $symbol = @parts[$i] if $i < @parts.elems;
        }
        elsif $t.starts-with('--symbol=') || $t.starts-with('-s=') {
            $symbol = $t.substr($t.index('=') + 1);
        }
        else {
            @paths.push: $t;
        }
        $i++;
    }

    if !@paths {
        out-line(q{用法: %load 文件 [-r A-B | --range A-B] [-s 名称 | --symbol 名称]});
        out-line(load-box(:status(2)));
        return;
    }

    my $arg = @paths[0];
    my $f = $arg.IO;
    unless $f.e {
        out-line(qq{rakuish: 找不到文件：{$arg}});
        out-line(load-box($arg, :lines(0), :total(0), :status(1)));
        return;
    }

    my $ext = $f.extension // q{};
    my $first = try { $f.slurp.lines[0] // q{} };
    my $is-shell = $ext eq 'sh'
        || ($first.defined && $first.starts-with('#!')
            && ($first.contains('/sh') || $first.contains('bash')));
    if $is-shell {
        out-line(qq{rakuish: {$arg} 看起来是 shell 脚本，请用 %run 运行});
        out-line(load-box($arg, :lines(0), :total(0), :status(1)));
        return;
    }

    my $content = try { slurp($f) };
    if $! {
        out-line(qq{rakuish: 读取失败：{$arg}});
        out-line(load-box($arg, :lines(0), :total(0), :status(1)));
        return;
    }

    my ($src, $sel, $total) = select-source($content, $range, $symbol);
    if $sel == 0 {
        my $reason = ($range.defined || $symbol.defined) ?? '范围/符号无效' !! '文件为空';
        out-line(qq{rakuish: 选取为空（{$reason}）：{$arg}});
        out-line(load-box($arg, :lines(0), :total($total), :status(1)));
        return;
    }

    my $index = $CURRENT-SESSION.defined ?? $CURRENT-SESSION.next-index !! 1;
    my $r = eval-cell($src, :index($index));

    if $r.ok {
        $CURRENT-SESSION.record($src, True, $r.value, q{}) if $CURRENT-SESSION.defined;
        out-line(render-out($index, $r.value));
    }
    else {
        my $msg = render-error($r);
        $CURRENT-SESSION.record($src, False, Nil, $msg) if $CURRENT-SESSION.defined;
        out-line($msg);
    }

    out-line(load-box($arg, :lines($sel), :total($total), :status($r.ok ?? 0 !! 1)));
    Nil
}

our sub inspect-magic(Str $line --> Nil) is export {


    my $arg = q{};
    if $line ~~ /^ \s* 'inspect' \s+ (.*?) \s* $/ { $arg = ~$0 }
    $arg = $arg.trim;
    my $what = $arg eq q{} ?? 'all' !! $arg;

    my $session = $CURRENT-SESSION;
    my $lex-state = $session.lex-state if $session.defined;

    if $what eq 'all' or $what eq 'store' {
        out-line("── %STORE (" ~ store-keys().elems ~ " keys) ──");
        my @keys = store-keys();
        if @keys {
            for @keys -> $k {
                my $v = store{$k};
                my $vs = $v.defined ?? $v.Str !! 'Nil';
                out-line("  store{$k} = $vs");
            }
        }
        else {
            out-line("  (empty)");
        }
    }

    if $what eq 'all' or $what eq 'env' {
        out-line("── %*ENV (non-noise) ──");
        my @noise = <PATH HOME PWD SHELL USER LOGNAME TERM RAKUSH RAKU RAKUPATH PERL6LIB RAKULIB>;
        my @env-keys = %*ENV.keys.sort.grep({ $_ ne any(@noise) });
        if @env-keys {
            for @env-keys -> $k {
                out-line("  $k = {%*ENV{$k} // ''}");
            }
        }
        else {
            out-line("  (only noise vars)");
        }
    }

    if $what eq 'all' or $what eq 'session' {
        out-line("── Session ──");
        if $session.defined {
            out-line("  In count : " ~ $session.in-count);
            out-line("  Out count: " ~ $session.out-count);
            out-line("  _ (last) : " ~ ($session.last-value // 'Nil'));
            if $session.out-count > 0 {
                my $n = $session.out-count;
                out-line("  Out[$n]  : " ~ ($session.out-at($n) // 'Nil'));
            }
        }
        else {
            out-line("  (no session)");
        }
    }

    if $what eq 'all' or $what eq 'lex' or $what eq 'src' {
        out-line("── LexState 累积源码 ──");
        if $lex-state.defined and $lex-state.accum.chars > 0 {
            my @ls = $lex-state.accum.split("\n");
            my $n = @ls.elems;
            out-line("  ($n lines total)");
            # 显示最后 20 行
            my @show = @ls[*-20 .. *];
            if @show.elems > 20 { @show = @ls }
            for @show.kv -> $idx, $ln {
                my $real-line = $n - @show.elems + $idx + 1;
                out-line("  [$real-line] $ln");
            }
        }
        else {
            out-line("  (empty -- first cell yet)");
        }
    }

    if $what eq 'all' or $what eq 'daemon' {
        out-line("── Daemon / Shell ──");
        out-line("  backend  : $SHELL-BACKEND");
        out-line("  daemon?  : " ~ (try { daemon-running } // 'unknown'));
        my $pid-file = (default-tmpdir() ~ "/rakuish.pid");
        if $pid-file.IO.e {
            out-line("  PID file : $pid-file");
            out-line("  PID      : {$pid-file.IO.slurp.chomp}");
        }
        else {
            out-line("  PID file : (none)");
        }
    }

    if $what eq 'all' or $what eq 'help' {
        out-line("── %inspect 用法 ──");
        out-line("  %inspect [store|env|session|lex|daemon|all]");
    }

    Nil
}

our sub trace-magic(Str $line --> Nil) is export {
    my $arg = q{};
    if $line ~~ /^ \s* 'trace' \s+ (.*?) \s* $/ { $arg = ~$0 }
    $arg = $arg.trim;

    if $arg eq 'on' or $arg eq '1' or $arg eq 'true' {
        $TRACE-ON = True;
        out-line('TRACE ON -- 每格 EVAL 前会打印完整源码');
    }
    elsif $arg eq 'off' or $arg eq '0' or $arg eq 'false' {
        $TRACE-ON = False;
        out-line('TRACE OFF');
    }
    else {
        out-line('TRACE is ' ~ ($TRACE-ON ?? 'ON' !! 'OFF') ~ '（用法: %trace on/off）');
    }
    Nil
}

our sub watch-magic(Str $line --> Nil) is export {
    my $arg = q{};
    if $line ~~ /^ \s* 'watch' \s+ (.*?) \s* $/ { $arg = ~$0 }
    $arg = $arg.trim;

    if $arg eq 'on' or $arg eq '1' or $arg eq 'true' {
        $WATCH-ON = True;
        %WATCH-PREV = Hash.new;  # 重置历史，下一格开始跟踪
        out-line('WATCH ON -- 每格 eval 后对比变量变化');
    }
    elsif $arg eq 'off' or $arg eq '0' or $arg eq 'false' {
        $WATCH-ON = False;
        %WATCH-PREV = Hash.new;
        out-line('WATCH OFF (历史已清空)');
    }
    elsif $arg eq 'reset' {
        %WATCH-PREV = Hash.new;
        out-line('WATCH 历史已重置');
    }
    else {
        my $status = $WATCH-ON ?? 'ON' !! 'OFF';
        out-line("WATCH is $status");
        out-line('  用法: %watch [on|off|reset]');
    }
    Nil
}

our sub perf-magic(Str $line --> Nil) is export {
    my $arg = q{};
    if $line ~~ /^ \s* 'perf' \s+ (.*?) \s* $/ { $arg = ~$0 }
    $arg = $arg.trim;

    if $arg eq 'on' or $arg eq '1' or $arg eq 'true' {
        $PERF-ON = True;
        out-line('PERF ON -- 每格自动计时，%perf 查看');
    }
    elsif $arg eq 'off' or $arg eq '0' or $arg eq 'false' {
        $PERF-ON = False;
        out-line('PERF OFF');
    }
    elsif $arg eq 'reset' {
        @PERF-HIST = ();
        $PERF-TOTAL-MS = 0;
        out-line('PERF 历史已重置');
    }
    elsif $arg eq 'top' {
        my @sorted = @PERF-HIST.sort({ -$_[1] });
        my $n = min(@sorted.elems, 10);
        out-line("── PERF Top $n (共 {@PERF-HIST.elems} 格，总计 {$PERF-TOTAL-MS}ms) ──");
        for @sorted[0 .. $n-1] -> $r {
            my ($idx, $ms, $preview) = @$r;
            out-line("  [$idx] {$ms}ms — $preview");
        }
    }
    elsif $arg eq 'all' {
        out-line("── PERF 全部 {@PERF-HIST.elems} 格 (总计 {$PERF-TOTAL-MS}ms) ──");
        for @PERF-HIST -> $r {
            my ($idx, $ms, $preview) = @$r;
            out-line("  [$idx] {$ms}ms — $preview");
        }
    }
    else {
        my $total = $PERF-TOTAL-MS;
        my $count = @PERF-HIST.elems;
        my $avg = $count > 0 ?? ($total / $count).Int !! 0;
        out-line("PERF: {$PERF-ON ?? 'ON' !! 'OFF'}");
        out-line("  已记录 $count 格，总计 {$total}ms，平均 {$avg}ms/格");
        out-line('  用法: %perf [on|off|reset|top|all]');
    }
    Nil
}

our sub bt-magic(Str $line --> Nil) is export {
    my $arg = q{};
    if $line ~~ /^ \s* 'bt' \s+ (.*?) \s* $/ { $arg = ~$0 }
    $arg = $arg.trim;

    if $arg eq 'on' or $arg eq '1' or $arg eq 'true' {
        $BT-ON = True;
        out-line('BT ON -- 失败时打印完整 backtrace');
    }
    elsif $arg eq 'off' or $arg eq '0' or $arg eq 'false' {
        $BT-ON = False;
        out-line('BT OFF (默认)');
    }
    else {
        my $status = $BT-ON ?? 'ON' !! 'OFF';
        out-line("BT is $status");
        out-line('  用法: %bt [on|off]');
    }
    Nil
}

our sub maybe-trace-eval(Str $cell-src, LexState $lex-state, Int $index --> Nil) is export {
    return unless $TRACE-ON;
    my $accum = $lex-state.defined ?? $lex-state.accum !! q{};
    my $full = $accum.chars ?? $accum ~ ";\n" ~ $cell-src !! $cell-src;
    out-line("── TRACE In[$index] ──");
    for $full.split("\n").kv -> $i, $ln {
        out-line("  " ~ ($i + 1).fmt('%3d') ~ ": $ln");
    }
    Nil
}

our sub maybe-watch-diff(Hash $snap, Int $index --> Nil) is export {
    return unless $WATCH-ON;
    return unless $snap.elems;

    out-line("── WATCH[$index] ──");

    my %cur = $snap;
    my %prev = %WATCH-PREV;

    # 新增：在 current 里有但 prev 里没有
    my @added = %cur.keys.grep({ %prev{$_}:!exists }).sort;
    for @added -> $k {
        out-line("  + $k = %cur{$k}");
    }

    # 删除：在 prev 里有但 current 里没有
    my @removed = %prev.keys.grep({ %cur{$_}:!exists }).sort;
    for @removed -> $k {
        out-line("  - $k (不再声明)");
    }

    # 修改：两边都有但值不同
    my @changed = %cur.keys.grep({ %prev{$_}:exists && %prev{$_} ne %cur{$_} }).sort;
    for @changed -> $k {
        out-line("  ~ $k: %prev{$k} → %cur{$k}");
    }

    unless @added || @removed || @changed {
        out-line('  (无变化)');
    }

    # 更新快照
    %WATCH-PREV = %cur;
    Nil
}









