unit module Rakuish::REPL::OptTable;

# Rakuish::REPL::OptTable —— PATH 命令参数结构表（1.32.0）。
#
# 与 Shell 的「Tab 时现跑 --help」不同，这里把探测结果**持久化**，形成一份
# 参数结构表，让补全从「每次现算」变成「先扫后补」：
#
#   结构：每命令一条 entry —— options（命令级选项）/ subcommands（子命令名）/
#         opts-of（子命令级选项）+ 可执行文件指纹（mtime+size）。
#   维护：REPL 第一次 `!` 补全时懒启动后台扫描（kick-scan，每进程一轮），
#         并发探测 PATH 内可执行命令与子命令，增量落盘、断点续扫
#         （每会话探测预算上限，跨会话铺满）。
#   消费：Shell 的 !probe-options 先查表 —— 指纹新鲜直接命中，**零 spawn**；
#         未命中才退回 on-demand 探测，并把结果写回表。
#
# 性能口径（用户反馈「太慢体验不好」，全部落在这一版）：
#   · 并发探测（SCAN-CONCURRENCY 路并行）：spawn 是 IO 密集，并行≈线性提速；
#   · 单次探测限时（OPT-BUDGET-SECS = 0.5s）：不响应 --help 的命令快速跳过；
#   · 指纹跳过：命令文件没变就不重扫（连 spawn 都不发生）；
#   · 表命中零 spawn：交互 Tab 直接读内存表（git 这类常见命令完全无延迟）。
#
# 与 path-executables 磁盘缓存（0.142.0 / V-346）同口径：
#   · key = 平台 + PATH + PATHEXT，PATH 一变整表失效；
#   · `RAKUISH_OPT_CACHE=off`（或 none / 0）整体关闭；值给路径则用自定义
#     文件（测试专用）。
#
# 关键安全约束：探测一律用 `run`（同步；spawn 失败是普通异常，try 能兜住），
# **绝不用 Proc::Async** —— Rakudo 2026.11 里 Proc::Async 的 spawn 失败会在
# 事件循环线程异步裸抛，CATCH / UNHANDLED 都拦不住，整个 REPL 直接崩。
# 超时的命令：线程继续阻塞在 run，放弃即可（挂起型命令罕见；下一会话凭
# 指纹跳过已完成的、续扫未完成的）。

use JSON::Fast;
use Rakuish::Sys;           # env-var（PATH / PATHEXT 大小写兼容）
use Rakuish::Sys::FS;       # mtime-instant（2026.11 的 IO::Path.modified 有伪值 bug）
use Rakuish::REPL::Chrome;  # is-executable

my constant OPT-TABLE-VERSION = 2;
my constant OPT-BUDGET-SECS   = 0.7e0;  # 单次探测限时（秒）。java/ruby/perl 这类冷启动
                                         # 要 0.4-0.7s，预算太紧会把它们误判成「挂起」，
                                         # 泄漏计数提前触顶、后面的命令轮不到。
# 1.40.0 / ADR-0095：并发 8 → 2、预算 1200 → 300，并且每批探测前先等用户
# 停手（SCAN-IDLE-GAP）。实测 8 路并发跑 1200 个 --help 探测时，用户正在敲
# 的每一键都要和 8 个子进程抢 CPU → 输入发涩。工具表是慢慢铺的资产，不该
# 用交互手感换；现在它在后台「看用户空档再挪一步」，一次最多 2 个进程。
my constant SCAN-CONCURRENCY  = 2;     # 并发探测路数
my constant SCAN-PROBE-BUDGET = 300;   # 每会话探测次数上限（命令级 + 子命令级）
my constant SCAN-IDLE-GAP     = 0.8e0; # 距最近一次交互补全至少这么久才开下一批
my constant SCAN-WAIT-CAP     = 6.0e0; # 每批最多等这么久（用户一直在敲也往前走）
my constant SCAN-LEAK-CAP     = 24;    # 挂起命令占住的线程上限。实测 MoarVM 线程池
                                         # 上限约 52（本机），泄漏 48 + 扫描自身线程就
                                         # 超了，进程退出会等队列排空而挂死；24 留足余量。
my constant OPT-EMPTY-TTL     = 604_800; # 空条目（无 help）的重扫间隔：7 天

# 挂起（超时被放弃）的探测数：`run` 无法 kill，超时线程继续阻塞在子进程上，
# 只能放弃。这个计数用来限制每会话泄漏的线程数（否则 GUI 应用一多就把线程池占满）。
my Int $ABANDONED-PROBES = 0;

# 测试 / 诊断用：当前会话已放弃（泄漏）的探测数。
our sub abandoned-count(--> Int) { $ABANDONED-PROBES }

# ── 路径 / 开关 / key（与 path-executables 缓存同口径）──────────────
our sub opt-cache-disabled(--> Bool) {
    my Str $v = env-var('RAKUISH_OPT_CACHE').trim.lc;
    $v eq 'off' || $v eq 'none' || $v eq '0';
}

our sub opt-cache-path(--> IO::Path) {
    my Str $v = env-var('RAKUISH_OPT_CACHE').trim;
    return $v.IO if $v.chars && !opt-cache-disabled;
    my $home = $*HOME;
    return $home.add('.rakuish').add('opt-table.json') if $home.defined;
    'rakuish-opt-table.json'.IO;
}

our sub opt-cache-key(--> Str) {
    my Str $plat = $*DISTRO.is-win ?? 'win' !! 'posix';
    $plat ~ "\x1f" ~ env-var('PATH') ~ "\x1f" ~ env-var('PATHEXT');
}

# ── 内存表：惰性加载一次；Lock 保护并发读写（扫描线程写、交互 Tab 读）──
my %OPT-TABLE;
my $OPT-KEY;                  # 当前 key；Nil = 还没加载过
my Lock $OPT-LOCK .= new;
my Bool $SCAN-KICKED = False;

# 交互活动时钟（1.40.0 / ADR-0095）：Shell 每受理一次交互补全就戳一下，
# 后台扫描据此让路（见 wait-idle）。初值 0 = 「很久没动过」，直接放行。
my $LAST-ACTIVITY = 0;
our sub note-activity(--> Nil) { $LAST-ACTIVITY = now }
our sub secs-since-activity(--> Num) { (now - $LAST-ACTIVITY).Num }

# 等用户停手：最近 SCAN-IDLE-GAP 秒内有过补全请求就先睡（每批前调用一次）。
sub wait-idle(--> Nil) {
    my $t0 = now;
    while (now - $LAST-ACTIVITY) < SCAN-IDLE-GAP
          && (now - $t0) < SCAN-WAIT-CAP {
        sleep 0.15;
    }
}

our sub load(--> Nil) {
    return if opt-cache-disabled;
    my Str $key = opt-cache-key;
    return if $OPT-KEY.defined && $OPT-KEY eq $key;
    my %commands = %();
    my IO::Path $f = opt-cache-path;
    my Str $txt = (try { $f.slurp }) // '';
    if $txt.chars {
        my $h = (try { from-json($txt) }) // Nil;
        if $h ~~ Hash
           && (($h<cache-version> // 0) + 0) == OPT-TABLE-VERSION
           && (($h<key> // '')).Str eq $key {
            my $c = $h<commands>;
            %commands = $c ~~ Hash ?? $c.Hash !! %();
        }
    }
    $OPT-LOCK.protect: { %OPT-TABLE = %commands; $OPT-KEY = $key; }
}

our sub save(--> Nil) {
    return if opt-cache-disabled;
    my Bool $ready = False;
    my %out;
    $OPT-LOCK.protect: {
        if $OPT-KEY.defined {
            %out = %(
                'cache-version' => OPT-TABLE-VERSION,
                key             => $OPT-KEY,
                'saved-at'      => now.Int,
                commands        => %OPT-TABLE,
            );
            $ready = True;
        }
    }
    return unless $ready;
    try {
        my IO::Path $f = opt-cache-path;
        my $parent = $f.parent;
        $parent.mkdir unless $parent.e;
        spurt $f, to-json %out;
    }
}

# 测试 / 诊断用：丢掉进程内表与扫描状态（不动磁盘）。
our sub forget(--> Nil) {
    $OPT-LOCK.protect: { %OPT-TABLE = %(); $OPT-KEY = Nil; }
    $SCAN-KICKED = False;
}

# ── 命令解析与指纹 ─────────────────────────────────────────────────
# 命令名 → 可执行文件（路径形态直接看文件；裸名扫 PATH + Windows 后缀）。
# 与 Shell.!executable 同口径，但返回路径（指纹要用）。
our sub resolve-executable(Str $cmd --> IO::Path) {
    if $cmd.contains('/') || $cmd.contains('\\') {
        return $cmd.IO if $cmd.IO.e && is-executable($cmd.IO);
        return Nil;
    }
    my Bool $win = $*DISTRO.is-win;
    my @exts = $win ?? < exe bat cmd com ps1 msi > !! ();
    for env-var('PATH').split($win ?? ';' !! ':') -> $d {
        next unless $d.chars;
        my IO::Path $base = $d.IO.add($cmd);
        # is-executable 在 Windows 只查扩展名白名单、不查存在性，必须先确认 .e
        return $base if $base.e && is-executable($base);
        for @exts -> $e {
            my IO::Path $cand = ($base.Str ~ '.' ~ $e).IO;
            return $cand if $cand.e && is-executable($cand);
        }
    }
    Nil;
}

# 查表：命令可解析 + 有条目 + 指纹（mtime+size）与当前文件一致 → 命中。
# 未命中返回空 Hash（调用方转 on-demand 探测并 update 写回）。
our sub lookup(Str $cmd --> Hash) {
    return %() if opt-cache-disabled;
    load;
    my IO::Path $r = resolve-executable($cmd);
    return %() unless $r.defined;
    my ($mtime, $size) = fingerprint($r);
    return %() if $mtime == 0 && $size == 0;
    my %entry;
    $OPT-LOCK.protect: { %entry = (%OPT-TABLE{$cmd} // %()).Hash; }
    return %() unless %entry.elems;
    return %() unless (%entry<file> // '') eq $r.Str
        && (%entry<mtime> // 0) == $mtime
        && (%entry<size>  // 0) == $size;
    %entry;
}

# 只读内存表当前条目（不校验指纹；扫描阶段二读子命令列表用）。
our sub entry-of(Str $cmd --> Hash) {
    my %entry;
    $OPT-LOCK.protect: { %entry = (%OPT-TABLE{$cmd} // %()).Hash; }
    %entry;
}

# 写回（内存 + 指纹）。落盘由调用方负责（交互写回 / 扫描批量各一次 save）。
our sub update(Str $cmd, %entry, IO::Path :$resolved --> Nil) {
    return if opt-cache-disabled;
    load;
    my IO::Path $r = $resolved // resolve-executable($cmd);
    return unless $r.defined;
    my ($mtime, $size) = fingerprint($r);
    return if $mtime == 0 && $size == 0;   # stat 拿不到 → 不写
    my %store = %entry;
    %store<file>  = $r.Str;
    %store<mtime> = $mtime;
    %store<size>  = $size;
    $OPT-LOCK.protect: { %OPT-TABLE{$cmd} = %store; }
}

# 可执行文件的指纹（mtime 秒 + size）。mtime 走 Rakuish::Sys::FS::mtime-instant
# —— Rakudo 2026.11 / Windows 的 IO::Path.modified 对存在的文件会返回 -0.27
# 伪 Instant（1969），这里必须兜底到 nqp::stat；size 用 IO::Path.s。
our sub fingerprint(IO::Path $f --> List) {
    my $inst = try { mtime-instant($f) };
    my Int $mtime = $inst.defined
        ?? (try { $inst.DateTime.posix.Int }) // 0
        !! 0;
    my Int $size = (try { $f.s }) // 0;
    ($mtime, $size);
}

# ── 探测（run 系，失败安全）─────────────────────────────────────────
# 跑 `exe args...` 并限时返回 (输出文本, 是否超时)。超时返回 ('', True)。
# 超时的子进程线程继续阻塞在 run 上——只能放弃（线程泄漏由 SCAN-LEAK-CAP 兜底，
# 挂起命令的占位条目保证下次会话不会重试）。
our sub probe-args(
    IO::Path $exe,
    @args,
    Num :$budget = OPT-BUDGET-SECS,
    --> List
) {
    my $fut = start {
        try {
            # :enc('latin1')：中文 Windows 上 java/pip 等的帮助是 GBK 编码，
            # 默认 UTF-8 解码会抛异常吞掉全部输出；选项都是 ASCII，latin1 无损。
            my $p = run($exe.Str, |@args, :in, :out, :err, :merge, :enc('latin1'));
            # 命令以非零码退出时 `$p.in.close` 会抛 X::Proc::Unsuccessful；
            # 帮助文本常常仍已写到 stdout（如 `help` 子命令），不能因此丢掉。
            try { $p.in.close };
            my Str $raw = $p.out.slurp-rest;
            # latin1 把 >=0x80 的字节映射到 U+0080..U+00FF；其中 U+0085（NEL）
            # 会被 Str.lines 当换行、U+00A0 会被正则当空白，UTF-8/GBK 中文
            # 帮助会被切碎导致子命令提取失败。统一替换成非 ASCII 占位符，
            # 只保留 ASCII 词与真实换行（选项/子命令名都是 ASCII）。
            $raw.subst(:g, / <[\x80..\xFF]> /, '¤');
        }
    };
    try { await Promise.anyof($fut, Promise.in($budget)) }
    if $fut.status == Kept {
        ((($fut.result // '').Str), False)
    }
    else {
        $ABANDONED-PROBES++;
        ((''), True);
    }
}

# 探测子命令的选项：`-h` 优先；命令有 `help` 子命令时试 `help <sub>`；
# 最后才 `--help` 兜底。
# 关键：git 这类工具的 `子命令 --help` 会走 man 分页器直接挂住（`git stash --help`
# 实测超时），而 `-h` 是直接打 usage。raku-pm 这类工具则把子命令帮助放在
# `raku-pm help publish`，`publish -h` 无效、`publish --help` 只回顶层用法。
# 任何一次探测超时就不再叠加下一个：run 线程仍在阻塞，继续 spawn 只会更快
# 撞上线程泄漏上限；返回 timed=True 让调用方不把超时空结果写进缓存。
our sub probe-subcommand(
    IO::Path $exe,
    Str $sub,
    Num :$budget = OPT-BUDGET-SECS,
    Bool :$help-sub = False,
    --> List
) {
    my Str $fallback = '';
    my Bool $saw-timeout = False;
    # 命令自己暴露了 `help` 子命令时，先试 `help <sub>`：raku-pm 这类工具
    # 的子命令帮助就在这里，而 `publish -h` 每次白起一个 ~1s 的进程且报错。
    # 英文 git/docker/cargo 风格的 help 已在 %noise 里滤掉，不会误入这里。
    my @variants = $help-sub
        ?? (['help', $sub], [$sub, '-h'], [$sub, '--help'])
        !! ([$sub, '-h'], [$sub, '--help']);
    for @variants -> @args {
        my ($t, $timed) = probe-args($exe, @args.List, :$budget);
        if $timed {
            $saw-timeout = True;
            last;
        }
        if $t.chars {
            $fallback = $t unless $fallback.chars;
            return ($t, False) if extract-opts($t).elems;
        }
    }
    ($fallback, $saw-timeout && !$fallback.chars);
}

# 探测一个命令的完整结构：--help → -h → /? 级联，返回不含指纹的 entry。
# 有输出就停；`--help` 超时（挂起型命令）就不再试别的 flag。
our sub probe-command(Str $cmd, Num :$budget = OPT-BUDGET-SECS --> Hash) {
    my IO::Path $r = resolve-executable($cmd);
    return %() unless $r.defined;
    my Str $text = '';
    for <--help -h /?> -> $flag {
        my ($t, $timed) = probe-args($r, [$flag], :$budget);
        $text = $t;
        last if $text.chars || $timed;
    }
    return %() unless $text.chars;
    %(
        options      => extract-opts($text),
        subcommands  => extract-subcommands($text),
    );
}

# 从帮助文本提取选项 token：`--long` / `-x`（与 Shell.!extract-opts 同口径）。
our sub extract-opts(Str $text --> List) {
    my @found = $text.comb(
        / '--' <[a..zA..Z]> <[a..zA..Z0..9-]>*
        | <!after <[a..zA..Z0..9-]>> '-' <[a..zA..Z]> /
    );
    @found.map(*.Str).grep({ $_ ne '--help' }).sort.unique.List;
}

# 从帮助文本尽力提取子命令名（git / docker / cargo / pip 这类）。
# 格式差异大（git 每行一个 + 描述、cargo 一行逗号分隔、docker 分组），统一
# 口径：定位「以 : 结尾且含 command(s) 字样的段头」，往后按行收集 ——
# git / docker 风格认「行首词 + ≥2 空格 + 描述」（组标题是单空格句子不误配）；
# cargo 风格认含逗号的行。段内空行跳过不终止；"See 'git help" 收尾句才结束。
# 提取错了最多浪费几个探测（探测无输出即空条目），预算兜底。
our sub extract-subcommands(Str $text --> List) {
    my @tokens;
    my Bool $in = False;
    for $text.lines -> $line {
        if !$in && $line ~~ / (:i ^ \s* [ \w+ \s+ ]* [ sub ]? command s? [ \s+ \w+ ]* \s* ':' ) / {
            $in = True;
            next;
        }
        if $in {
            next if $line.trim eq '';                             # git 段内空行很多，跳过不终止
            last if $line.lc ~~ /^ \s* ( 'see ' | 'git help' )/;  # git 收尾句
            if $line ~~ /^ \s* \S+ ( ',' \s* \S+ )+ ','? \s* $/ {
                # cargo 风格：整行纯逗号分隔的词表（git 的组标题如
                # "grow, mark and tweak..." 含 " and "，过不了这关，不会误配）
                @tokens.append($line.comb(/ <[a..zA..Z]> <[a..zA..Z0..9-]>* /).map(*.lc));
                next;
            }
            my @words = $line.comb(/ <[a..zA..Z]> <[a..zA..Z0..9-]>* /);
            next unless @words.elems;
            if $line ~~ /^\s* (\S+) \s\s+ / {
                @tokens.push(~$0);                          # git / docker 风格：行首词 + ≥2 空格 + 描述
            }
        }
    }
    my %noise = %(
        help => 1, version => 1, usage => 1, synopsis => 1, options => 1,
        name => 1, description => 1, examples => 1, exit => 1, status => 1,
        see => 1, also => 1, 'git' => 1, default => 1, global => 1, local => 1,
    );
    my @ok = @tokens.map(*.Str)
        .grep({ .chars > 1 && !%noise{$_} && $_ !~~ /^<[0..9]>/ })
        .sort.unique;
    return @ok.head(200).List if @ok.elems;

    # 分组式本地化帮助（raku-pm 等）：
    #   包管理   autoremove  browse  depends ...
    #            locate  look ...
    #   仓库     repos  update
    #   开发门禁 build  fmt  lint ...
    # 段头是「非 ASCII 标签 + 空白 + ASCII 命令词」，续行只有缩进与 ASCII 词；
    # 到空行结束。只在英文 Commands: 解析零命中时启用，且不套用 %noise
    # （help / version 在这里是真实子命令）。描述/注释行（含非 ASCII）跳过。
    my @gt;
    my Bool $in-group = False;
    for $text.lines -> $line {
        my Str $trimmed = $line.trim;
        # 分组头：非 ASCII 标签 + 空白 + ASCII 命令词（整行只有命令词）。
        # 标签 token 不能含 ASCII 字母（否则 `…raku-pm help <…>` 这种本地化
        # 用法行会误判成分组头），但允许中文/占位符与标点、数字混排。
        my Bool $group-head = False;
        if $trimmed ~~ /^ (<-[\x00..\x20 a..zA..Z]>+) \s+
                <[a..zA..Z]> <[a..zA..Z0..9-]>*
                [ \s+ <[a..zA..Z]> <[a..zA..Z0..9-]>* ]* $/ {
            $group-head = so ~$0 ~~ /<-[\x00..\x7F]>/;
        }
        if !$in-group {
            if $group-head {
                $in-group = True;
            }
            else {
                next;
            }
        }
        last if $trimmed eq '';
        my Bool $ascii-cmds = so $trimmed ~~ /^ <[a..zA..Z]> <[a..zA..Z0..9-]>*
            [ \s+ <[a..zA..Z]> <[a..zA..Z0..9-]>* ]* $/;
        next unless $ascii-cmds || $group-head;
        for $line.comb(/ <[a..zA..Z]> <[a..zA..Z0..9-]>* /) -> $w {
            @gt.push(~$w);
        }
    }
    @gt.grep({ .chars > 1 && $_ !~~ /^<[0..9]>/ }).sort.unique.head(200).List;
}

# ── 后台扫描 ────────────────────────────────────────────────────────
# 判断 Windows GUI 子系统可执行文件（PE Subsystem == 2）。
# 这类程序（VS Code / electron / 各种安装器）不响应 --help，spawn 后就挂住
# 消息循环——探测它们只会耗尽超时预算和线程池。扫描前过滤掉。
# PE 布局：DOS 头的 e_lfanew（0x3C 处）指向 PE 头；PE 头 +24 是可选头；
# 可选头里 Subsystem 字段在偏移 68（PE32 与 PE32+ 一致）。GUI = 2。
# 注意 WindowsApps 的应用别名桩（7z.exe 之类）是 0 字节文件，open 直接失败
# 且 Failure 要显式消费（`// Nil`），否则会在 DESTROY 里裸报。
our sub is-gui-exe(IO::Path $f --> Bool) {
    return False unless $*DISTRO.is-win && $f.extension.lc eq 'exe';
    my $fh;
    LEAVE { try { $fh.close // Nil } }
    my $r = try {
        # 断链 symlink（WindowsApps 别名桩在目标被更新后会断链）的 .s / .e
        # 抛 Failure，try 兜不住 return 前的求值（return 不消费 Failure）。
        # 统一先走存在性检查，不实际读 size。
        return False unless $f.e;
        $fh = $f.open(:r, :bin);
        my $magic = $fh.read(2).decode('latin1');
        return False unless $magic eq 'MZ';
        $fh.seek(0x3C);
        my $pe-buf = $fh.read(4);
        return False unless $pe-buf.elems == 4;   # Buf 用 .elems，不是 .chars
        # 手工小端解析（unpack 是 experimental，还得开 pragma，不值得）
        my Int $pe-off = $pe-buf[0] + $pe-buf[1] * 0x100
                      + $pe-buf[2] * 0x10000 + $pe-buf[3] * 0x1000000;
        $fh.seek($pe-off);
        return False unless $fh.read(4).decode('latin1').starts-with('PE');  # 签名是 "PE\0\0"，不能 eq 'PE'
        $fh.seek($pe-off + 24 + 68);                                         # 可选头里 Subsystem 在偏移 68（PE32/PE32+ 一致）
        my $sub-buf = $fh.read(2);
        return False unless $sub-buf.elems == 2;
        my Int $sub = $sub-buf[0] + $sub-buf[1] * 0x100;
        $sub == 2;                     # 2 = Windows GUI
    };
    $r ~~ Bool ?? $r !! False;
}

# PATH 内可执行命令名（去重按小写、PATH 顺序优先 —— 先出现的目录更可能被用）。
# 与 Shell.path-scan 同口径；这里复制一份是为了不引入 Shell→OptTable 循环依赖。
# 性能：跳过 Windows 系统目录（system32 / SysWOW64 / System）与 GUI 子系统
# 程序——本机光 system32 就有 4667 条，绝大多数是 GUI 工具，不响应 --help，
# 探测纯属浪费（真实扫描里它们占了全部超时预算）。要用这类命令时，
# `!find -` 的 on-demand 探测照样兜底。
our sub path-names(--> List) {
    my Bool $win = $*DISTRO.is-win;
    my Str $sep = $win ?? ';' !! ':';
    my @lists = await env-var('PATH').split($sep).grep(*.chars).map(-> $dir {
        start {
            my @n;
            my Bool $skip = False;
            if $win {
                my $b = $dir.IO.basename.lc;
                my $parent = $dir.IO.parent.basename.lc;
                $skip = $b eq 'system32' || $b eq 'syswow64'
                    || ($b eq 'system' && $parent eq 'windows');
            }
            unless $skip {
                for (try { $dir.IO.dir } // ()) -> $e {
                    next unless is-executable($e);
                    next if is-gui-exe($e);
                    my Str $n = $e.basename;
                    if $win {
                        my Str $ext = $e.extension;
                        $n = $n.substr(0, $n.chars - $ext.chars - 1) if $ext.chars;
                    }
                    @n.push($n) if $n.chars;
                }
            }
            @n.List
        }
    });
    my %seen;
    my @names;
    for @lists -> @dir-names {
        for @dir-names -> $n {
            next if %seen{$n.lc}++;
            @names.push($n);
        }
    }
    @names.List;
}

# 扫描（阶段一命令级 → 阶段二子命令级，均并发、预算内、每批落盘）。
# 防泄漏三件套：探测前先占位（挂起也不下次重试）、空条目按 TTL 才重扫、
# 挂起线程数超 SCAN-LEAK-CAP 就停止本轮（run 无法 kill 挂起的子进程）。
our sub scan(Int :$budget = SCAN-PROBE-BUDGET, Int :$concurrency = SCAN-CONCURRENCY,
             Num :$probe-budget = OPT-BUDGET-SECS, Bool :$yield = False --> Nil) {
    return if opt-cache-disabled;
    load;
    my @names = path-names();
    my Int $left = $budget;
    my @subq;

    # 阶段一：命令级选项
    while @names.elems && $left > 0 && $ABANDONED-PROBES < SCAN-LEAK-CAP {
        wait-idle() if $yield;
        my @batch = @names.splice(0, min($concurrency, @names.elems));
        my @todo;
        for @batch -> $n {
            my %e = lookup($n);
            if %e.elems {
                my $has-content = (%e<options> // ()).elems || (%e<subcommands> // ()).elems;
                my $recent = (now.Int - (%e<probed-at> // 0)) < OPT-EMPTY-TTL;
                if $has-content || $recent {
                    @subq.push($n) if (%e<subcommands> // ()).elems && !(%e<opts-of>:exists);
                    next;   # 指纹新鲜：跳过探测
                }
            }
            @todo.push($n);
        }
        $left -= @todo.elems;
        next unless @todo.elems;
        # 探测前先占位：就算探测挂起，下次会话也会按指纹跳过，不会重试
        for @todo -> $n {
            update($n, %( options => (), subcommands => (), 'probed-at' => now.Int ));
        }
        my @res = await @todo.map(-> $n { start { probe-command($n, :budget($probe-budget)) } });
        for @todo.kv -> $i, $n {
            my %e = @res[$i];
            next unless %e.elems;
            %e<probed-at> = now.Int;
            update($n, %e);
            @subq.push($n) if %e<subcommands>.elems;
        }
        save;                                       # 每批落一次盘，中断不丢进度
    }

    # 阶段二：子命令级选项（`git stash -` 补 stash 的 --all 等）
    for @subq -> $n {
        last if $left <= 0 || $ABANDONED-PROBES >= SCAN-LEAK-CAP;
        my IO::Path $r = resolve-executable($n);
        next unless $r.defined;
        my %e = entry-of($n);
        my @subs = (%e<subcommands> // ()).List;
        next unless @subs.elems;
        my Bool $help-sub = so @subs.grep(* eq 'help');
        my %of;
        while @subs.elems && $left > 0 && $ABANDONED-PROBES < SCAN-LEAK-CAP {
            wait-idle() if $yield;
            my @batch = @subs.splice(0, min($concurrency, @subs.elems));
            $left -= @batch.elems;
            my @res = await @batch.map(-> $s { start {
                    my ($t, $timed) = probe-subcommand($r, $s, :budget($probe-budget), :$help-sub);
                    $timed ?? %() !! %( $s => extract-opts($t) );
                } });
            for @res -> %x {
                %of = %of, |%x if %x.elems;
            }
        }
        if %of.elems {
            %e<opts-of> = %of;
            update($n, %e);
            save;
        }
    }
}

# REPL 第一次 `!` 补全时调用：每进程只启动一轮后台扫描。
our sub kick-scan(
    Int :$budget = SCAN-PROBE-BUDGET,
    Int :$concurrency = SCAN-CONCURRENCY,
    --> Nil
) {
    return if opt-cache-disabled;
    return if $SCAN-KICKED;
    $SCAN-KICKED = True;
    start { try { scan(:$budget, :$concurrency, :yield) } }
    Nil;
}
