use Test;
use lib 'lib';

use Rakuish::REPL::Complete;
use Rakuish::REPL::Keymap;
use Rakuish::REPL::Session;
use Rakuish::Sys;

# 149-completion-feel.t —— 1.58.0 / ADR-0112 补全与输入手感打磨
#
# 1. suggest-suffix：大历史从尾部倒扫（不再整表 reverse / 逐条 lines），结果口径不变；
# 2. Session 裸标识符补全按来源优先级保序（say/print 等常用名在前）；
# 3. Session 补全是 RPC 边界：候选封顶 200（! PATH / 大目录 / 字符串路径），
#    公共前缀仍在完整候选集上计算；
# 4. Keymap 暴露 live-complete-refresh，CLI 的 LiveComplete repaint 已接到它；
#    无编辑器/字段时安全返回（后台线程不能抛）。

%*ENV<RAKUISH_NO_SNAPSHOT> = '1';
%*ENV<RAKUISH_NO_RC> = '1';

# ── 1. suggest-suffix：尾部命中（验证倒扫到最新一条）────────────────────
{
    my @hist = |(^1999).map({ "noise-command-$_" }), 'target-answer',
               'target-older', 'target-newer';
    is suggest-suffix('target', @hist, ()), '-newer',
        '大历史里仍取最近一条匹配（倒扫不丢尾部）';
    is suggest-suffix('target-newer', @hist, ()), '',
        '候选必须比当前行更长（等长不给空后缀）';
    is suggest-suffix('zzz-no-such-entry', @hist, ()), '',
        '不匹配任何条目时返回空串';
    is suggest-suffix('say', ("say 1\nsay 2",), ()), ' 1',
        '多行历史仍只取首行后缀（口径不变）';
    is suggest-suffix('say', (), ('say "x"', 'say "y"')), ' "x"',
        '历史无命中时回退补全候选';
    is suggest-suffix('target', @hist, ('target-from-comp',)), '-newer',
        '历史优先于补全候选（口径不变）';
}

# ── 2. Session 裸标识符补全：来源优先级保序 ────────────────────────────
{
    my $s = Rakuish::REPL::Session.new(:snapshot-on(False));
    is $s.completions('s', 1).List.head(1), 'say',
        's 首位是 say（不再被 samecase/samemark 字母序压住）';
    is $s.completions('p', 1).List.head(1), 'print',
        'p 首位是 print（旧排序是 pairs）';
    nok $s.completions('c', 1).List.head(1) eq 'categorize',
        'c 首位不再是冷门 alphabetize 结果 categorize';
    is $s.completions('cd', 2).List.head(1), 'cd ',
        '精确命令名仍在首位（基线回归）';
}

# ── 3. 候选封顶：RPC 边界最多 200；公共前缀仍按完整集算 ────────────────
{
    my $base = $*TMPDIR.IO.add("rakuish-feel149-{$*PID}");
    $base.mkdir;
    LEAVE { try { $base.dir>>.unlink; $base.rmdir } }
    # 230 个同前缀文件 + 一个异前缀文件：完整集公共前缀只有目录前缀，
    # 不能因截断前 200 个 a* 就误把公共前缀算长。
    for ^230 -> $i {
        $base.add('a' ~ $i.fmt('%03d') ~ '.txt').spurt('x');
    }
    $base.add('b.txt').spurt('x');

    my $sys = Rakuish::Sys.new(:root($base), :cwd($base));
    my $s = Rakuish::REPL::Session.new(:sys($sys), :snapshot-on(False));

    my @cd = $s.completions('cd ', 3).List;
    ok @cd.elems <= 200, "大目录参数位补全封顶 200（实际 {@cd.elems}）";
    ok @cd.elems > 0, '大目录仍返回候选（截断后非空）';
    ok @cd.all.starts-with('cd '), '截断后候选仍是完整替换行';

    my @sp = $s.completions("open-data('", "open-data('".chars).List;
    ok @sp.elems <= 200, "字符串路径补全同样封顶 200（实际 {@sp.elems}）";

    my @bang = $s.completions('! ', 2).List;
    ok @bang.elems <= 200, "! PATH 程序名补全封顶 200（实际 {@bang.elems}）";
}

# ── 4. 首次 `!` 预热：分片异步，不阻塞 ready / 乐观 prompt ─────────────
{
    my Str $src = 'lib/Rakuish/Eval/Server.rakumod'.IO.slurp;
    ok $src.contains('try { require Rakuish::Sys::Proc; }'),
        '预热任务包含 Rakuish::Sys::Proc（首次 ! 不现场编译）';
    ok $src.contains('RAKUISH_NO_HEAVY_PREWARM'),
        'Sys::Proc 预热保留 RAKUISH_NO_HEAVY_PREWARM 开关';
    my Int $ready-at = $src.index("event => 'ready'");
    my Int $warm-completion-at = $src.index('prewarm-completion();');
    my Int $warm-heavy-at = $src.index('prewarm-heavy();');
    ok $warm-completion-at.defined && $ready-at < $warm-completion-at,
        'prewarm-completion 任务在 ready 帧之后才建/跑（不拖 ready）';
    ok $warm-heavy-at.defined && $ready-at < $warm-heavy-at,
        'prewarm-heavy 任务在 ready 帧之后才建/跑（不拖 ready）';
    ok $src.contains('$req-ch.poll') && $src.contains('try { $task<run>.() }'),
        '主循环每片之前先 poll 协议请求（请求优先，分片让路）';
    ok $src.contains('$activity-at = now'),
        '每次请求后重置空闲门槛（用户活动期间不跑预热）';
    ok $src.contains('Thread.start({') && $src.contains('$wake-lock.protect'),
        '协议输入由独立读线程投递，主线程只在分片间隙等待唤醒';
    my Str $cli-src = 'lib/Rakuish/CLI.rakumod'.IO.slurp;
    ok $cli-src.contains('$optimistic') && $cli-src.contains('unless $optimistic'),
        'CLI 恢复 ready 前的乐观 prompt（提示符不等引擎预热）';
}

# ── 5. Keymap / CLI 的后台灰字建议重绘接线 ─────────────────────────────
{
    ok &live-complete-refresh.defined, 'Keymap 导出 live-complete-refresh';
    lives-ok { live-complete-refresh('say', 3, ()) },
        '无编辑器时 live-complete-refresh 安全返回';
    lives-ok { live-marks-refresh('lss') },
        '无编辑器时 live-marks-refresh 安全返回';

    my $cli = make-cli(:get-completions(-> $l, $p { () }),
                       :get-marks(-> $l { () }));
    ok $cli.defined, 'make-cli 构造成功';
    lives-ok { live-complete-refresh('say', 3, ('say hello',)) },
        '编辑器已就绪但无活动输入字段时 live-complete-refresh 安全返回';

    my Str $cli-src = 'lib/Rakuish/CLI.rakumod'.IO.slurp;
    ok $cli-src.contains('Keymap::live-complete-refresh'),
        'CLI 的 LiveComplete repaint 已接到 live-complete-refresh';
    nok $cli-src.contains('Keymap::live-menu-show($l, $p, @c)'),
        'CLI 不再把后台重绘接到 no-op 的 live-menu-show';
}

done-testing;
