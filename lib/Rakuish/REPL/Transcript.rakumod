unit module Rakuish::REPL::Transcript;

# ==================================================================
# 会话记录 / replay / 历史 / 词法上色（设计文档 §8.4 / §14）
# ==================================================================
#
# 0.27.2 起本模块**持有实现**（原先只是往 Rakuish::Loop 转发的门面）。
#
# "会话记录"在这里有三层含义，别混：
#   .repl 文件  —— 每条输入/输出追加落盘，%replay 能重放（本模块 replay-* 族）
#   历史行表    —— readline 的上下键（$HISTORY-LINES + hist-* 族）
#   %hist 搜索  —— 在历史里找（hist-search / hist-nearest / edit-distance）
#
# 上色（highlight-*）也放这里：它唯一的消费者是记录与回显，且必须保证
# "写进 .repl 的是纯文本、打印到终端的是彩色"，两件事必须在一处对齐，
# 否则 SMOKE 比对会随机挂。
#
# 依赖方向：Transcript -> {Platform(out-line), Eval}，**不依赖 Loop**。

use Rakuish::Platform;   # out-line
use Rakuish::Eval;       # %STORE（%hist 里补东西时用）
use Rakuish::REPL::Dispatcher;   # scan-string / scan-bracket / strip-prefix（上色复用其词法扫描）

our Str $C-RESET is export = "\e[0m";

our Str $C-CYAN is export  = "\e[36m";

our Str $C-BCYAN is export = "\e[1m\e[36m";   # 加粗青：提示符与 Out[n] 标签

our Str $C-DIM is export   = "\e[90m";

our Str $C-YELLOW is export= "\e[33m";

our Str $C-RED is export   = "\e[31m";

our Str $C-BRED is export  = "\e[1m\e[31m";   # 加粗红：错误类型 + 退出码提示

our Str $C-GREEN is export = "\e[32m";

our Str $C-BGREEN is export= "\e[1m\e[32m";   # 加粗绿：成功标记

our Str $C-BOLD is export  = "\e[1m";

our Str $C-MAGENTA is export = "\e[35m";

# Raku 源码按词法上色（逐字符状态机：注释/字符串优先整块吃掉，避免内部被误染）
our sub highlight-raku(Str $src, Bool :$color = False --> Str) is export {
    return $src unless $color;
    my $kw = set <my our let constant state temp has sub method multi proto
        macro rule token regex grammar if unless for while until loop repeat
        given when default with return next last redo exit die warn try catch
        CONTROL BEGIN END unit enum role class module package use require
        gather take react supply sink but does as also augment supersede
        trust hides unsafe submethod>;
    my @c = $src.comb;
    my Int $n = @c.elems;
    my Str $out = '';
    my Int $i = 0;
    while $i < $n {
        my Str $ch = @c[$i];
        if $ch eq '#' {                                   # 注释
            my Int $j = $i;
            while $j < $n && @c[$j] ne "\n" { $j++ }
            $out ~= $C-DIM ~ @c[$i..$j - 1].join('') ~ $C-RESET;
            $i = $j; next;
        }
        if $ch eq q['] {                                   # 单引号串
            my ($str, $ni) = scan-string(@c, $i, q[']);
            $out ~= $C-GREEN ~ $str ~ $C-RESET; $i = $ni; next;
        }
        if $ch eq q["] {                                   # 双引号串
            my ($str, $ni) = scan-string(@c, $i, q["]);
            $out ~= $C-GREEN ~ $str ~ $C-RESET; $i = $ni; next;
        }
        if $ch eq 'q' || $ch eq 'Q' {                      # q[...] / qq[...] / qx[...]
            my %pair = '[' => ']', '(' => ')', '{' => '}';
            my Int $j = $i + 1;
            my Str $open = $j < $n ?? @c[$j] !! '';
            if %pair{$open}:exists {
                my ($str, $ni) = scan-bracket(@c, $j, %pair{$open});
                $out ~= $C-GREEN ~ 'q' ~ $str ~ $C-RESET; $i = $ni; next;
            }
            if $open ~~ /<[a..z]>/ {                       # 带 adverb：qx[ ... ]
                my Int $k = $j;
                while $k < $n && @c[$k] ~~ /<[a..z]>/ { $k++ }
                my Str $op2 = $k < $n ?? @c[$k] !! '';
                if %pair{$op2}:exists {
                    my ($str, $ni) = scan-bracket(@c, $k, %pair{$op2});
                    $out ~= $C-GREEN ~ @c[$i..$k - 1].join('') ~ $str ~ $C-RESET;
                    $i = $ni; next;
                }
            }
            # 不是引号构造：落到下面的标识符分支
        }
        if $ch eq '$' || $ch eq '@' || $ch eq '%' || $ch eq '&' {   # 变量 / 具名形参
            my Int $j = $i + 1;
            if $j < $n && (@c[$j] eq '!' || @c[$j] eq '^' || @c[$j] eq ':'
                       || @c[$j] eq '*' || @c[$j] eq '?' || @c[$j] eq '.'
                       || @c[$j] eq '=' || @c[$j] eq '~') { $j++; }
            while $j < $n && @c[$j] ~~ /<[A..Za..z0..9_]>/ { $j++ }
            if $j < $n && (@c[$j] eq '[' || @c[$j] eq '{' || @c[$j] eq '<') {
                my Str $close = @c[$j] eq '[' ?? ']' !! @c[$j] eq '{' ?? '}' !! '>';
                my Int $depth = 1; my Int $k = $j + 1;
                while $k < $n && $depth > 0 {
                    if @c[$k] eq @c[$j] { $depth++ }
                    elsif @c[$k] eq $close { $depth-- }
                    $k++;
                }
                $j = $k;
            }
            $out ~= $C-YELLOW ~ @c[$i..$j - 1].join('') ~ $C-RESET; $i = $j; next;
        }
        if $ch ~~ /<[0..9]>/ {                              # 数字
            my Int $j = $i;
            while $j < $n && @c[$j] ~~ /<[0..9._a..zA..Z]>/ { $j++ }
            $out ~= $C-CYAN ~ @c[$i..$j - 1].join('') ~ $C-RESET; $i = $j; next;
        }
        if $ch ~~ /<[A..Za..z_]>/ {                         # 标识符 / 关键字
            my Int $j = $i;
            while $j < $n && @c[$j] ~~ /<[A..Za..z0..9_]>/ { $j++ }
            my Str $word = @c[$i..$j - 1].join('');
            if $word (elem) $kw {
                $out ~= $C-BOLD ~ $C-MAGENTA ~ $word ~ $C-RESET;
            }
            else {
                $out ~= $word;
            }
            $i = $j; next;
        }
        $out ~= $ch; $i++;                                  # 标点 / 空白 / 换行
    }
    $out
}

# shell 行（!cmd 或 `cmd`）按"命令名 / flag / 字符串"上色
our sub highlight-shell(Str $body, Bool :$color = False --> Str) is export {
    return $body unless $color;
    my @c = $body.comb;
    my Int $n = @c.elems;
    my Str $out = '';
    my Int $i = 0;
    while $i < $n && @c[$i] eq ' ' { $i++ }
    my Int $start = $i;
    while $i < $n && @c[$i] ne ' ' { $i++ }
    my Str $cmd = @c[$start..$i - 1].join('');
    $out ~= ' ' x $start if $start > 0;
    $out ~= $C-BOLD ~ $C-GREEN ~ $cmd ~ $C-RESET;
    while $i < $n {
        my Str $ch = @c[$i];
        if $ch eq q['] || $ch eq q["] {
            my ($str, $ni) = scan-string(@c, $i, $ch);
            $out ~= $C-GREEN ~ $str ~ $C-RESET; $i = $ni; next;
        }
        if $ch eq ' ' { $out ~= ' '; $i++; next; }
        if $ch eq '-' {                                     # flag：-x / --long
            my Int $j = $i;
            while $j < $n && @c[$j] ne ' ' { $j++ }
            $out ~= $C-CYAN ~ @c[$i..$j - 1].join('') ~ $C-RESET; $i = $j; next;
        }
        $out ~= $ch; $i++;
    }
    $out
}

# magic 行：% 后的命令名加粗青
our sub highlight-magic(Str $body, Bool :$color = False --> Str) is export {
    return $body unless $color;
    my @c = $body.comb;
    my Int $n = @c.elems;
    my Int $i = 0;
    while $i < $n && @c[$i] eq ' ' { $i++ }
    my Int $start = $i;
    while $i < $n && @c[$i] ne ' ' { $i++ }
    my Str $name = @c[$start..$i - 1].join('');
    my Str $rest = $i < $n ?? @c[$i..$n - 1].join('') !! '';
    $C-BCYAN ~ $name ~ $C-RESET ~ $rest
}

# 按前缀把一行派发给对应上色器（与 kind-of 同源但独立，显示更准）
our sub highlight-command(Str $src, Bool :$color = False --> Str) is export {
    return $src unless $color;
    my Str $t = $src.trim;
    if $t.starts-with(chr(96))     { return highlight-shell(strip-backticks($src), :$color); }
    if $t.starts-with('!')         { return highlight-shell(strip-prefix($src),   :$color); }
    if $t.starts-with('%')         { return highlight-magic(strip-prefix($src),    :$color); }
    highlight-raku($src, :$color)
}

# 命令记录：In[n] 前缀 + 上色后的命令体（仅在开启颜色时由 drive 打印）
our sub command-record(Int $index, Str $src, Bool :$color = False --> Str) is export {
    my Str $prefix = $color ?? ($C-DIM ~ 'In[' ~ $index ~ '] ' ~ $C-RESET)
                        !! ('In[' ~ $index ~ '] ');
    $prefix ~ highlight-command($src, :$color)
}

# 把"会改变 workspace 状态的输入"追加进一个 transcript 文件；下次启动
# 重放它来恢复 %STORE 等跨 cell 状态。`%run`/`%quit`/`%exit`/`%help`/
# `%repl` 不记录（脚本重跑有副作用、退出/帮助无意义、%repl 是自指的元命令）。
# 文件路径可用环境变量 RAKUISH_REPL 覆盖（测试与多 workspace 用）。
our $REPLAY-FILE is export ;        # IO::Path（open-replay 后有效）

our $REPLAY-HANDLE is export ;      # 追加写的打开句柄

our $REPLAYING is export   = False;# 重放阶段置位：暂停记录，避免回环

our $REPL-ON is export     = True; # 记录总开关（%repl off/on 改它）

our sub replay-file-path(--> IO::Path) is export {
    if %*ENV<RAKUISH_REPL> {
        return %*ENV<RAKUISH_REPL>.IO;
    }
    my $dir = $*HOME.Str.IO.add('.rakuish');
    try { $dir.mkdir unless $dir.e; }
    $dir.add('repl.raku')
}

our sub open-replay(--> Nil) is export {
    my $p = replay-file-path();
    $REPLAY-FILE = $p;
    try { $REPLAY-HANDLE = open($p, :a, :create); }
    Nil
}

our sub close-replay(--> Nil) is export {
    try { $REPLAY-HANDLE.close } if $REPLAY-HANDLE;
    $REPLAY-HANDLE = Nil;
    Nil
}

our sub replay-lines(--> List) is export {
    my $p = $REPLAY-FILE // replay-file-path();
    return () unless $p.e;
    my $t = try { slurp($p) };
    return () if $! or !defined $t;
    my @ls = $t.lines.grep(*.trim ne q{});
    @ls.List
}

our sub should-log(Str $line --> Bool) is export {
    return False unless $REPL-ON;
    my $t = $line.trim;
    return False if $t.starts-with('%quit') || $t.starts-with('%exit')
                 || $t.starts-with('%help') || $t.starts-with('%run')
                 || $t.starts-with('%repl')
                 || $t.starts-with('%hist');
    True
}

our sub log-parts(*@parts --> Nil) is export {
    return if $REPLAYING;                  # 重放阶段不回写
    return unless $REPLAY-HANDLE;
    for @parts -> $p {
        next unless should-log($p);
        try { $REPLAY-HANDLE.print($p ~ "\n"); }
    }
    Nil
}

our sub replay-status(--> Hash) is export {
    my $n = 0;
    my $p = $REPLAY-FILE // replay-file-path();
    if $p.e {
        my $t = try { slurp($p) };
        $n = $t ?? $t.lines.grep(*.trim ne q{}).elems !! 0 if !$!;
    }
    %( path => ($REPLAY-FILE ?? $REPLAY-FILE.Str !! q{}), lines => $n, enabled => $REPL-ON )
}

our sub repl-magic(Str $line) is export {
    my @w = $line.words;
    @w.shift if @w && @w[0] eq 'repl';
    my $cmd = @w.elems ?? @w[0] !! q{};
    if $cmd eq 'off' {
        $REPL-ON = False;
        out-line("记录已关闭（本会话不再写入 .repl；%repl on 恢复）");
        return;
    }
    if $cmd eq 'on' {
        $REPL-ON = True;
        out-line("记录已开启");
        return;
    }
    if $cmd eq 'clear' {
        try {
            if $REPLAY-FILE && $REPLAY-FILE.e {
                $REPLAY-FILE.spurt(q{});
                try { $REPLAY-HANDLE.close } if $REPLAY-HANDLE;
                $REPLAY-HANDLE = open($REPLAY-FILE, :a, :create);
            }
        }
        out-line("已清空 .repl 记录");
        return;
    }
    my $st = replay-status();
    out-line("会话记录: " ~ ($st<enabled> ?? "开启" !! "关闭"));
    out-line("  路径: " ~ $st<path>);
    out-line("  已记录: " ~ $st<lines> ~ " 条输入");
    out-line("  %repl off 关闭 · %repl on 开启 · %repl clear 清空");
    Nil
}

our $HISTORY-LINES is export ;      # run-loop 每次读行前同步进来

our sub history-sync(*@lines) is export {
    $HISTORY-LINES = @lines;
    Nil
}

# 纯函数：过滤历史。最新在前（倒序），子串大小写不敏感。
# 返回 List 而非容器拷贝 —— 这两个后端里 `my @a = $some-list` 不摊平。
our sub hist-search(*@lines, Str :$needle!, Int :$limit = 20 --> List) is export {
    # 无论有没有 needle，一律「最新在前」—— 无参数时也要倒序。
    if $needle eq q{} {
        return @lines.reverse.List;
    }
    my $lc-needle = $needle.lc;
    my @hits = @lines.reverse.grep({ $_.lc.contains($lc-needle) });
    # 注意：不要写成 `@hits.elems > $limit ?? @hits[0..$limit-1] !! @hits` ——
    # 三元表达式里放数组会把它当**单个元素**，返回的List 里就套了一层
    # Array（下游 `@h[$i]` 于是拿到整个数组，报 expected Str but got Array）。
    # 显式分支最稳。
    if @hits.elems > $limit {
        return @hits[0 .. $limit - 1].List;
    }
    @hits.List
}

# 编辑距离（Levenshtein），用于"你是不是想找…"的近似提示。
our sub edit-distance(Str $a, Str $b --> Int) is export {
    my @prev = (0 .. $a.chars).List;
    my @cur;
    for 1 .. $b.chars -> $j {
        @cur = ($j);
        for 1 .. $a.chars -> $i {
            my $cost = $a.substr($i - 1, 1) eq $b.substr($j - 1, 1) ?? 0 !! 1;
            @cur.push: min(@prev[$i] + 1, @cur[$i - 1] + 1, @prev[$i - 1] + $cost);
        }
        @prev = @cur;
    }
    @prev[$a.chars]
}

# 近似匹配：子串没命中时找编辑距离最小的一条。
# 刻意用标量循环而不是 map/sort 出嵌套结构 —— 这两个后端遍历嵌套容器
# 的语义不一致（`for $list-of-list` 只迭代一次），本项目已踩过多次。
our sub hist-nearest(*@lines, Str :$needle! --> Str) is export {
    return q{} if $needle eq q{} || !@lines;
    my $target = $needle.lc;
    # 距离上限：与搜索词长度同阶即可。
    # 实测过几个方案：
    #   ceil(len/2)     → `stauts` → `git status`（距离 6）找不到提示，太紧
    #   夹在 [2,4]      → 同上，还是太紧
    #   固定 3          → 长词完全不给提示
    #   len             → 搜 10 字符词时距离 8 的无关行也被提示
    # 取「与词长同阶、但不超词长」这个折中：短词自然严、长词自然松，
    # 且不会给完全无关的行（距离上限=词长本身）。
    # 上限 6：再长的搜索词，编辑距离超过 6 基本就是无关内容，
    # 提示出来反而是噪声（实测搜10 字符词时距离 8 的行也会被捞出来）。
    my $thresh = $target.chars < 2 ?? 1 !! ($target.chars > 6 ?? 6 !! $target.chars);
    my Int $best = 9999;
    my Str $winner = q{};
    # 注意：写成 `$l.lc.edit-distance(...)` 会把 `.lc` 解析到 slurpy 的
    # **整个 @lines** 上（实测报 "No such method 'edit-distance' for string
    # '<全部历史拼起来>'"）。必须先用中间变量把 Str 落到标量。
    for @lines -> $l {
        my Str $lc-line = $l.lc;
        my $d = edit-distance($lc-line, $target);
        next if $d > $thresh;
        if $d < $best {
            $best = $d;
            $winner = $l;
        }
    }
    $winner
}

# 渲染一条历史（过长截断）
our sub hist-truncate(Str $line, Int $width = 96 --> Str) is export {
    return $line if $line.chars <= $width;
    $line.substr(0, $width) ~ q{ ...}
}
