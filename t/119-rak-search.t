use v6.d;
use Test;
use lib 'lib';

use Rakuish::Result;
use Rakuish::Search;
use Rakuish::Search::Panel;
use Rakuish::REPL::Session;

# 1.22.0 / ADR-0087 / V-412：`rak` 的搜索后端与小窗。
#
# 三层引擎（App::Rak 模块 → PATH 上的 rak（超时兜底）→ 内置）里，本机只保证
# 内置层可用；因此这里把内置层的每个函数都单独测一遍，再用 Session 走一次完整
# 命令路径。外部引擎只断言探测规则与失败回落，不假设装了 App::Rak。
#
# 外部引擎的遍历规则与内置层不同（机器上若装了 `rak`，命中行和 node_modules
# 都会变），所以命令路径固定用内置层。
%*ENV<RAKUISH_RAK_ENGINE> = 'builtin';

my $base = $*TMPDIR.IO.add("rakuish-rak-{$*PID}");
$base.mkdir unless $base.d;
$base.add('lib').mkdir       unless $base.add('lib').d;
$base.add('docs').mkdir      unless $base.add('docs').d;
$base.add('.git').mkdir      unless $base.add('.git').d;
$base.add('node_modules').mkdir unless $base.add('node_modules').d;

$base.add('lib/Feature.rakumod').spurt("unit module Feature;\n# feature pack table\n");
$base.add('lib/Other.rakumod').spurt("unit module Other;\n");
$base.add('docs/guide.md').spurt("alpha\nNeedle one\nbeta needle two\n");
$base.add('.git/config').spurt("needle in git\n");
$base.add('node_modules/dep.js').spurt("needle in deps\n");
$base.add('blob.bin').spurt("needle\0needle");

END {
    try { $base.dir>>.unlink; $base.rmdir };
}

# ── 1. 内置层的纯函数 ─────────────────────────────────────────────
ok fuzzy-score('ftr', 'lib/Rakuish/Feature.rakumod') > 0, '子序列模糊匹配命中';
is fuzzy-score('zzz', 'Feature.rakumod'), 0, '字符不全时分数为 0';
ok fuzzy-score('feat', 'lib/Feature.rakumod') > fuzzy-score('feat', 'docs/a/b/c/Feature-x.rakumod'),
   '短路径 / 连续命中排在前面';

ok skipped-dir('.git'), '跳过 .git';
ok skipped-dir('node_modules'), '跳过 node_modules';
nok skipped-dir('src'), '普通目录不跳过';

my @walked = walk-files($base);
ok @walked.elems >= 4, 'walk-files 找到文件';
nok @walked.first({ .relative($base).Str.contains('node_modules') }).defined,
   'walk-files 跳过 node_modules';
nok @walked.first({ .relative($base).Str.contains('.git') }).defined,
   'walk-files 跳过 .git';

ok is-binary($base.add('blob.bin')), '二进制嗅探（NUL 字节）';
nok is-binary($base.add('docs/guide.md')), '文本文件不是二进制';

# ── 2. 文本搜索 ───────────────────────────────────────────────────
my @hits = find-text($base, 'needle');
is @hits.elems, 2, '文本搜索命中两行（跳过 .git / node_modules / 二进制）';
is @hits[0]<line>, 2, '命中行号是 1 起的真实行号';
like @hits[0]<text>, /'Needle one'/, '大小写不敏感';

my @rx = find-text($base, '/needle\s+two/');
is @rx.elems, 1, '正则查询命中一行';
is @rx[0]<line>, 3, '正则查询的行号正确';

is find-text($base, 'needle', :limit(1)).elems, 1, 'limit 生效';
is find-text($base, '').elems, 0, '空查询不返回结果';
is find-text($base, '/unclosed').elems, 0, '/ 未闭合按字面量处理（找不到）';

# ── 3. 文件名模糊 ─────────────────────────────────────────────────
my @files = find-files($base, 'featr');
ok @files.elems >= 1, '文件名模糊命中';
like @files[0]<path>, /'Feature'/, '最相关的是 Feature.rakumod';
is find-files($base, 'zzzzz').elems, 0, '无匹配时为空';

# ── 4. 引擎探测 ───────────────────────────────────────────────────
ok detect-engine() (elem) <App::Rak rak builtin>, '引擎探测结果落在三选一';
is detect-engine(), 'builtin', 'RAKUISH_RAK_ENGINE 可强制内置层';

# 1.23.1 起 PATH 上的同名 `rak` 不再自动采用：只自动探测 App::Rak 模块，
# 外部可执行文件要 RAKUISH_RAK_ENGINE=rak 显式指定。
my $fakebin = $base.add('fakebin');
$fakebin.mkdir unless $fakebin.d;
my $fakerak = $fakebin.add($*DISTRO.is-win ?? 'rak.exe' !! 'rak');
$fakerak.spurt("#!/bin/sh\nexit 1\n");
try { chmod 0o755, $fakerak };

{
    my Str $sep = $*DISTRO.is-win ?? ';' !! ':';
    temp %*ENV<PATH> = $fakebin.Str ~ $sep ~ (%*ENV<PATH> // '');
    temp %*ENV<RAKUISH_RAK_ENGINE> = '';
    is detect-engine(), 'rak', 'PATH 上的 rak 自动采用（运行有超时兜底）';
}
{
    temp %*ENV<RAKUISH_RAK_ENGINE> = 'builtin';
    is detect-engine(), 'builtin', 'RAKUISH_RAK_ENGINE=builtin 可强制内置层';
}
{
    temp %*ENV<RAKUISH_RAK_ENGINE> = 'rak';
    is detect-engine(), 'rak', 'RAKUISH_RAK_ENGINE=rak 可强制外部层';
}

# 外部可执行文件启动失败时返回空，`search` 应回落内置层。
{
    temp %*ENV<RAKUISH_RAK_BIN> = $base.add('no-such-rak').Str;
    my @fallback = search($base, 'needle', :engine<rak>);
    ok @fallback.elems > 0, '外部 rak 不可用时回落内置层';
}

# 1.23.3：外部进程起不来 / 被信号杀掉时，任何异常都不能穿进引擎
# （1.23.2 实测 Proc::Async 的 X::Proc::Async::Failed 会让引擎退出）。
{
    temp %*ENV<RAKUISH_RAK_BIN> = $base.add('docs').Str;   # 存在，但是目录
    my @fallback = search($base, 'needle', :engine<rak>);
    ok @fallback.elems > 0, '外部 rak 启动失败时回落内置层且不抛异常';
}

# ── 5. 小窗（离屏渲染）───────────────────────────────────────────
my @rows;
@rows.push: %(path => 'docs/guide.md', line => 2, text => 'Needle one');
@rows.push: %(path => 'lib/Feature.rakumod', line => 0, text => '');
my $panel = Rakuish::Search::Panel.new(
    :paint(False), :rows(14), :cols(70),
    :query('needle'), :results(@rows), :engine('builtin'),
);
ok $panel.usable, '14×70 的小窗可用';
my Str $screen = $panel.render;
like $screen, /'rak'/, '标题里有 rak';
like $screen, /'Needle one'/, '结果行进入画面';
like $screen, /'docs/guide.md:2'/, '带行号的定位';
ok $screen.contains('(rak) needle'), '底部提示符带当前查询';

my $tiny = Rakuish::Search::Panel.new(:paint(False), :rows(4), :cols(20));
nok $tiny.usable, '过小的窗口不可用（调用方退回普通输出）';

my $reader-panel = Rakuish::Search::Panel.new(:paint(False), :reader(-> { 'q' }));
is $reader-panel.read-line, 'q', 'read-line 走注入的读行器';

# 可调用输出：引擎模式把画面转成 chunk 帧交给父进程，不再要求进程 stdout 是终端。
{
    my @painted;
    my $p = Rakuish::Search::Panel.new(
        :paint(True), :rows(14), :cols(70),
        :out(-> Str $text { @painted.push($text) }),
        :query('needle'), :results(@rows), :engine('builtin'),
    );
    $p.start;
    $p.render;
    $p.teardown;
    my Str $paint = @painted.join;
    ok $paint.contains("\e[?1049h"), '可调用输出：进入备用屏';
    ok $paint.contains('(rak) needle'), '可调用输出：渲染出画面';
    ok $paint.contains("\e[?1049l"), '可调用输出：退出并恢复屏幕';
}

# ── 6. Session 命令路径（非交互）─────────────────────────────────
{
    my $here = $*CWD;
    chdir $base;
    LEAVE { chdir $here }

    temp %*ENV<RAKUISH_FEATURES> = '+rak';
    my $s = Rakuish::REPL::Session.new;

    my $help = $s.eval-line('rak --help');
    ok $help.ok, 'rak --help 成功';
    like $help.out, /'用法'/, '--help 输出用法';
    is $help.op // '', 'rak', 'op 为 rak';

    my $text = $s.eval-line('rak needle');
    ok $text.ok, 'rak needle 成功';
    is $text.op // '', 'rak', 'op 为 rak';
    is $text.value, 2, '命中两处';
    like $text.out, /'docs/guide.md:2'/, '非交互输出 path:line:text';

    my $by-files = $s.eval-line('rak -f featr');
    ok $by-files.value >= 1, '-f 走文件名模糊';
    is $by-files.op // '', 'rak', '-f 的 op 仍为 rak';

    my $prefix = $s.eval-line('rak f:other');
    ok $prefix.value >= 1, 'f: 前缀等价于文件名模糊';

    my $rx = $s.eval-line('rak r:needle.one');
    is $rx.value, 1, 'r: 前缀等价于正则文本搜索';

    my $tprefix = $s.eval-line('rak t:needle');
    is $tprefix.value, 2, 't: 前缀等价于文本搜索';

    my $empty = $s.eval-line('rak');
    is $empty.code, 2, '空查询（非交互）返回 code 2';
    nok $empty.ok, '空查询不算成功';
    like $empty.err, /'用法'/, '空查询给出用法';
}

# ── 6b. 引擎模式（tty + chunk + input-handler）同样能进小窗 ──────
{
    my $here = $*CWD;
    chdir $base;
    LEAVE { chdir $here }

    temp %*ENV<RAKUISH_FEATURES> = '+rak';
    my $s = Rakuish::REPL::Session.new;
    $s.set-tty(True);
    $s.set-size(:width(70), :height(14));
    my @chunks;
    $s.chunk-handler = -> Str $ch, Str $text { @chunks.push($text) };
    my Int $prompted = 0;
    $s.input-handler = -> Str $p = '' { $prompted++; 'q' };
    my $r = $s.eval-line('rak');
    ok $r.ok, '引擎模式空查询进小窗而不是报用法';
    is $r.op // '', 'rak', '引擎模式 op 为 rak';
    ok @chunks.join.contains("\e[?1049h"), '画面经 chunk 帧送到父进程';
    is $prompted, 1, '输入经 input-handler 向用户要一行';
}

# ── 7. 功能门：未启用时被拦截 ────────────────────────────────────
{
    temp %*ENV<RAKUISH_FEATURES> = '-rak';
    my $s = Rakuish::REPL::Session.new;
    my $r = $s.eval-line('rak needle');
    is $r.code, 2, '功能关闭时返回 code 2';
    nok $r.ok, '功能关闭时不是成功';
    is $r.op // '', 'feature', 'op 为 feature（被功能门拦下）';
    like $r.err, /'未启用'/, '错误信息说明未启用';
}

done-testing;
