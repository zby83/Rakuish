use Test;
use Rakuish::Sys;
use Rakuish::REPL::Session;
use Rakuish::REPL::Shell;
use Rakuish::REPL::OptTable;

# t/135 —— REPL 手感（1.40.0 / ADR-0095）
#
# 用户反馈：按 Tab / 敲第一键会「假死」，后台还在扫 PATH；补全每一键都要列
# 一次当前目录（~20 ms）、还撞上 8 路并发的 --help 探测。这里钉住三件事：
#   1. 冷 PATH 缓存不再同步扫：快路径立刻给空表，后台补；盘缓存热了立刻命中；
#   2. 补全用的目录清单有短缓存，但切目录 / Shell 命令后立刻作废；
#   3. OptTable 有交互活动时钟，后台扫描让路（wait-idle 只在 kick 时启用）。

my $win = $*DISTRO.is-win;
my $base = $*TMPDIR.IO.add("rakuish-smooth-{$*PID}");
$base.mkdir;
my $old-cache = %*ENV<RAKUISH_PATH_CACHE> // '';
my $path-key  = $win ?? 'Path' !! 'PATH';
my $old-path  = %*ENV{$path-key} // '';
my @cleanup;
LEAVE {
    %*ENV<RAKUISH_PATH_CACHE> = $old-cache;
    %*ENV{$path-key} = $old-path;
    Rakuish::REPL::Shell::forget-path-cache;
    try { $base.dir>>.unlink; $base.rmdir }
}

my $bin = $base.add('bin');
$bin.mkdir;
my $fake = $win ?? $bin.add('rakfast.cmd') !! $bin.add('rakfast');
$fake.spurt($win ?? "@echo off\r\necho usage: rakfast [--go]\r\n"
                  !! "#!/bin/sh\necho usage: rakfast [--go]\n");
$fake.chmod(0o755) unless $win;

# ── 1. path-executables-cached：冷缓存不阻塞，后台补 ───────────────────
sub set-path(Str $v) {
    # Windows 上进程环境里既可能有 `Path` 也有 `PATH`（git-bash 导出大写），
    # `env-var('PATH')` 找到哪个取决于大小写兼容查找 —— 两个都设，测试才稳。
    %*ENV<PATH> = $v;
    %*ENV<Path> = $v if $win;
}
{
    my $cf = $base.add('pe-cold.json');
    %*ENV<RAKUISH_PATH_CACHE> = $cf.Str;
    set-path($bin.Str);
    Rakuish::REPL::Shell::forget-path-cache;

    my $t0 = now;
    my @cold = Rakuish::REPL::Shell::path-executables-cached();
    my $ms = ((now - $t0) * 1000).round(1);
    is @cold.elems, 0, '冷缓存：快路径先给空表（不现扫）';
    ok $ms < 300, "冷缓存快路径不阻塞（{$ms}ms < 300ms）";

    # 后台扫描（延迟 0.4 s 后分批扫）应该把表铺起来并写盘。
    # 等待窗 15s（150 × 0.1s）：zef install 全量并发测试时机器被抢，
    # 10s 窗偶发超时（1.50.1 起放宽）。
    my @names;
    for 1..150 {
        @names = Rakuish::REPL::Shell::path-executables-cached();
        last if @names.grep({ .lc eq 'rakfast' });
        sleep 0.1;
    }
    ok @names.grep({ .lc eq 'rakfast' }).elems, '后台扫描完成后快路径命中 rakfast';
    # 1.50.9：#4 之前立刻检查 $cf.e，后台 start 块的 path-cache-save 可能
    # 比 path-executables-cached 返回 rakfast 晚一点点落盘 → 偶发假失败
    # （zef install 全量并发时机器被抢更明显）。等一下盘缓存文件出现。
    my $saved = (try { $cf.e }) // False;
    for 1..50 {
        last if $saved;
        sleep 0.1;
        $saved = (try { $cf.e }) // False;
    }
    ok $saved, '后台扫描把 PATH 缓存落盘了';
}

# ── 2. error-marks 的真实调用链：冷/热 PATH 都不阻塞 ──────────────────
{
    my $s = Rakuish::REPL::Session.new(:minimal(True));
    # 换一个「新 PATH 字符串」以拿到未被进程内缓存的冷态（再删掉盘缓存）
    my $cf = $base.add('pe-marks.json');
    %*ENV<RAKUISH_PATH_CACHE> = $cf.Str;
    set-path($bin.Str ~ ($win ?? ';' !! ':') ~ $base.add('nope').Str);
    Rakuish::REPL::Shell::forget-path-cache;
    try { $cf.unlink };

    my $t0 = now;
    my @m = $s.error-marks('nosuchcmd arg');
    my $ms = ((now - $t0) * 1000).round(1);
    ok $ms < 500, "冷 PATH 表下 error-marks 不卡（{$ms}ms < 500ms）";
    is (@m.map({ .<kind> // '' }).grep({ $_ eq 'command' }).elems), 1,
        '冷表时未知命令仍按旧口径标 command（t/60 语义不变）';

    # 等后台表铺好，新 PATH 缓存键下再来一次：rakfast 在 PATH 里 → 不标
    my Bool $warm = False;
    for 1..100 {
        if Rakuish::REPL::Shell::path-executables-cached().grep({ .lc eq 'rakfast' }) {
            $warm = True;
            last;
        }
        sleep 0.1;
    }
    ok $warm, '后台把第二条 PATH 的表也铺起来了';
    my $s2 = Rakuish::REPL::Session.new(:minimal(True));
    my @m2 = $s2.error-marks('rakfast arg');
    is @m2.grep({ .<kind> // '' eq 'command' }).elems, 0,
        '热 PATH 表：PATH 里有的命令不标红';
}

# ── 3. 补全目录清单短缓存：结果一致 / 切目录立刻生效 ───────────────────
{
    my $root = $base.add('proj');
    $root.mkdir;
    $root.add('alpha.txt').spurt('a');
    my $sub = $root.add('sub');
    $sub.mkdir;
    $sub.add('beta.txt').spurt('b');

    my $sys = Rakuish::Sys.new(:root($root), :cwd($root));
    my $s = Rakuish::REPL::Session.new(:sys($sys));

    my @c1 = $s.completions('cat al', 6);
    my @c2 = $s.completions('cat al', 6);
    ok @c1.grep(* eq 'cat alpha.txt').elems, '首次补全列出 alpha.txt';
    is-deeply @c2.List, @c1.List, '短缓存命中：两次结果完全一致';

    ok $s.eval-line('cd sub').ok, 'cd sub 成功';
    my @c3 = $s.completions('cat be', 6);
    ok @c3.grep(* eq 'cat beta.txt').elems, '切目录后缓存不串（key 含 cwd）';

    ok $s.eval-line('cd ..').ok, 'cd 回来';
    $root.add('zeta.txt').spurt('z');
    my @c4 = $s.completions('cat ze', 6);
    ok @c4.grep(* eq 'cat zeta.txt').elems, '新建文件后补全能看见 zeta.txt';
}

# ── 4. OptTable：交互活动时钟 + kick 扫描让路 ───────────────────────────
{
    Rakuish::REPL::OptTable::note-activity;
    ok Rakuish::REPL::OptTable::secs-since-activity() < 5,
        'note-activity 记录活动时间（secs-since-activity 很小）';
    # 显式 scan（默认 :yield False）不睡；:yield 在空预算下也立即返回
    my $t0 = now;
    Rakuish::REPL::OptTable::scan(:budget(0), :concurrency(2), :yield);
    ok ((now - $t0) < 1.0), 'scan(:budget(0)) 立即返回（wait-idle 只在批前、0 批不睡）';
}

done-testing;
