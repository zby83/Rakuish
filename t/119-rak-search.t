use v6.d;
use Test;
use lib 'lib';

use Rakuish::Result;
use Rakuish::Search;
use Rakuish::Search::Backend;
use Rakuish::REPL::Session;

# 1.26.0 / 砍掉小窗 / 砍掉 -d/--root/--engine / 位置参数当搜索范围路径 /
# Search::Panel 已删除（历史见 1.24.3-1.24.10 的 seek 小窗实现与 1.26.0 简化决策）。
# 搜索后端角色化、auto 降级、normalize-rows 统一字段契约保留。
%*ENV<RAKUISH_SEEK_ENGINE> = 'builtin';

# ── 每次跑测试前清掉所有历史残留 rakuish-seek-* 目录 ───────────
# 原因：Windows 上 PID 可能复用；测试崩溃时 END block 不执行；
#       Windows 上 Raku 没有 IO::Path.rmtree，必须手动递归删。
sub recursive-rmdir(IO::Path $d) {
    return unless $d.d;
    for $d.dir -> $f {
        if $f.d { recursive-rmdir($f) }
        else { try { $f.unlink } }
    }
    try { $d.rmdir }
}
{
    my $tmp = $*TMPDIR.IO;
    for $tmp.dir.grep({ .d && .basename.Str.starts-with('rakuish-seek-') }) -> $d {
        recursive-rmdir($d);
    }
}

my $base = $*TMPDIR.IO.add("rakuish-seek-{$*PID}");
$base.mkdir unless $base.d;
$base.add('lib').mkdir       unless $base.add('lib').d;
$base.add('docs').mkdir      unless $base.add('docs').d;
$base.add('.other').mkdir    unless $base.add('.other').d;
$base.add('.git').mkdir      unless $base.add('.git').d;
$base.add('node_modules').mkdir unless $base.add('node_modules').d;

$base.add('lib/Feature.rakumod').spurt("unit module Feature;\n# feature pack table\n");
$base.add('lib/Other.rakumod').spurt("unit module Other;\n");
$base.add('docs/guide.md').spurt("alpha\nNeedle one\nbeta needle two\n");
$base.add('.other/notes.md').spurt("alpha note here\nsecond line\n");
$base.add('.hidden.md').spurt("needle in hidden\n");
$base.add('.git/config').spurt("needle in git\n");
$base.add('node_modules/dep.js').spurt("needle in deps\n");
$base.add('blob.bin').spurt("needle\0needle");

END {
    try {
        for $base.dir -> $p {
            $p.d ?? (try { $p.dir>>.unlink; $p.rmdir }) !! $p.unlink;
        }
        $base.rmdir;
    }
}

# ── 1. 基础纯函数 ─────────────────────────────────────────────────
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

{
    my $f = $base.add('docs/guide.md');
    is snippet($f, 2, :context(0)), "     2\tNeedle one", 'snippet 只取指定行并带行号';
    is snippet($f, 2, 3, :context(0)), "     2\tNeedle one\n     3\tbeta needle two",
        'snippet 支持起-止区间';
    like snippet($f, 1, :context(0)), /^ '     1' \t 'alpha' $/, 'snippet 从 1 起';
    like snippet($f, 2), /'     1' \t 'alpha'/, '默认带前后各 5 行上下文';
    is snippet($f, 99, :context(0)), '', '超出文件末尾返回空串（不报错）';
}

# ── 2. 查询语法 ───────────────────────────────────────────────────
{
    my %s = parse-args(<t:TODO>);
    is %s<text>, 'TODO', 't: 是内容字面量';
    nok %s<text-regex>, 't: 不启用正则';

    my %tr = parse-args(<tr:needle.one>);
    is %tr<text>, 'needle.one', 'tr: 是内容正则';
    ok %tr<text-regex>, 'tr: 启用正则';

    my %f = parse-args(<f:guide>);
    is %f<name>, 'guide', 'f: 是文件名（basename）字面量';
    nok %f<name-regex>, 'f: 不启用正则';

    my %fr = parse-args(<fr:^guide>);
    is %fr<name>, '^guide', 'fr: 是文件名正则';
    ok %fr<name-regex>, 'fr: 启用正则';

    my %e = parse-args(<e:raku,rakumod>);
    is-deeply %e<exts>.List, <raku rakumod>, 'e: 是扩展名列表（OR）';

    my %p = parse-args(<p:docs>);
    is %p<path>, 'docs', 'p: 是路径子串';
    ok %fr<name-regex> && !%p<path-regex>, 'p: 与 fr: 的正则开关互不影响';

    my %pr = parse-args(<pr:'^docs/'>);
    ok %pr<path-regex>, 'pr: 是路径正则';

    my %g = parse-args(<g:**/*.md>);
    is %g<glob>, '**/*.md', 'g: 是路径 glob';

    my %z = parse-args(<z:featr>);
    is %z<fuzzy>, 'featr', 'z: 是模糊路径';

    my %mix = parse-args(<e:md t:needle f:guide>);
    is %mix<text>, 'needle', '组合：内容';
    is %mix<name>, 'guide', '组合：文件名';
    is-deeply %mix<exts>.List, ('md',), '组合：扩展名';

    my %slashed = normalize-spec(%(text => '/needle\s+two/'));
    ok %slashed<text-regex>, '/…/ 自动转为正则';
    is %slashed<text>, 'needle\s+two', '/…/ 去掉定界符';

    # 1.27.0：/…/ 定界符对 name / path 一致生效（f:/p: 也认，fr:/pr: 显式
    # 正则同样剥掉）—— `seek fr:/token/` 不再把斜杠当字面量而永远无结果。
    my %f-slashed = normalize-spec(%(name => '/token/'));
    ok %f-slashed<name-regex>, 'f:/token/ 自动转文件名正则';
    is %f-slashed<name>, 'token', 'f:/token/ 去掉定界符';
    my %fr-slashed = normalize-spec(%(name => '/token/', 'name-regex' => True));
    is %fr-slashed<name>, 'token', 'fr:/token/ 显式正则同样剥定界符';
    my %p-slashed = normalize-spec(%(path => '/sub/'));
    ok %p-slashed<path-regex>, 'p:/sub/ 自动转路径正则';
    is %p-slashed<path>, 'sub', 'p:/sub/ 去掉定界符';

    is mode-of(%(text => 'x')), 'text', 'mode-of 内容';
    is mode-of(%(name => 'x')), 'name', 'mode-of 文件名';
    is mode-of(%(exts => <md>)), 'ext', 'mode-of 扩展名';
    is mode-of(%(path => 'x')), 'path', 'mode-of 路径';
    is mode-of(%(glob => '*.md')), 'glob', 'mode-of glob';
    is mode-of(%(fuzzy => 'x')), 'fuzzy', 'mode-of 模糊';
    is mode-of(%()), 'files', 'mode-of 空过滤器';
    ok has-query(%(exts => <md>)), '只有扩展名也算查询';
    nok has-query(%()), '空查询不算查询';
}

# 1.26.0：位置参数 = 搜索范围路径（砍掉 -d/--root/--dir）
{
    my %dir = parse-args(<t:needle .other>);
    is %dir<path-pos>, '.other', '位置参数落到 path-pos 字段';
    is %dir<text>, 'needle', '过滤器正常消费';

    my %multi = parse-args(<e:md t:needle lib/docs>);
    is %multi<path-pos>, 'lib/docs', '过滤器优先消费剩下的非 flag token';

    my %onlypath = parse-args(<lib>);
    is %onlypath<path-pos>, 'lib', '纯路径 token 落到 path-pos';
    is %onlypath<text>, '', '不再把裸词当内容文本（v1.26.0 改）';

    my %noflag = parse-args(<t:needle>);
    nok %noflag<path-pos>.defined, '没有路径 token 时 path-pos 不存在（Session 层默认 .）';

    # -d/--root/--dir 全部砍成未知选项
    like parse-args(<-d other>)<error>, /'未知选项'/, '-d 变成未知选项';
    like parse-args(<--root=other>)<error>, /'未知选项'/, '--root 变成未知选项';
}

# 1.26.0：--engine 选项砍掉（引擎选择对用户透明，内部自动降级）
{
    like parse-args(<--engine rak t:x>)<error>, /'未知选项'/, '--engine 变成未知选项';
    like parse-args(<--engine=rak>)<error>, /'未知选项'/, '--engine= 形式也被拒';
}

# 选项与错误
{
    my %opt = parse-args(<--limit=5 -s -w -a t:needle>);
    is %opt<limit>, 5, '--limit=N 生效';
    nok %opt<ignore-case>, '-s 区分大小写';
    ok %opt<word>, '-w 整词';
    ok %opt<hidden>, '-a 含隐藏';

    my %dash = parse-args(<-l 3 -t needle>);
    is %dash<limit>, 3, '-l 取下一个参数';
    is %dash<text>, 'needle', '-t 取下一个参数';

    my %bad-opt = parse-args(<--bogus>);
    ok %bad-opt<error>.defined, '未知选项报错';
    like spec-error(%bad-opt), /'未知选项'/,
        'parse-args 的报错能经 spec-error 浮出（不再被 normalize-spec 吞掉）';

    my %bad-num = parse-args(<-l 0>);
    like %bad-num<error>, /'正整数'/, '-l 0 报错';

    my %bad-rx = parse-args(<tr:[>);
    ok spec-error(%bad-rx).chars > 0, '坏正则被 spec-error 拦下';

    my %conflict = parse-args(<z:featr t:needle>);
    like spec-error(%conflict), /'不能和内容搜索同时使用'/, 'z: 不能与内容搜索组合';
}

# ── 3. 内容搜索（内置）────────────────────────────────────────────
{
    my @hits = find-text($base, %(text => 'needle'));
    is @hits.elems, 2, '内容搜索命中两行（跳过 .git / node_modules / 隐藏 / 二进制）';
    is @hits[0]<line>, 2, '命中行号是 1 起的真实行号';
    like @hits[0]<text>, /'Needle one'/, '大小写不敏感';

    my @rx = find-text($base, %(text => 'needle\s+two', text-regex => True));
    is @rx.elems, 1, '正则内容命中一行';
    is @rx[0]<line>, 3, '正则内容行号正确';

    my @cs = find-text($base, %(text => 'needle', ignore-case => False));
    is @cs.elems, 1, '区分大小写时只命中 beta needle two';

    my @word = find-text($base, %(text => 'need', word => True));
    is @word.elems, 0, '-w 整词：need 不命中 needle';

    my @md = find-text($base, %(text => 'needle', exts => <md>));
    is @md.elems, 2, 'e:md 只搜 markdown（guide.md 两行）';
    is @md.map(*.<path>).unique.elems, 1, '扩展名过滤后只剩 guide.md';
    like @md[0]<path>, /'guide.md'/, '扩展名过滤命中 guide.md';

    my @hidden = find-text($base, %(text => 'needle', exts => <md>, hidden => True));
    is @hidden.elems, 3, '-a 纳入隐藏文件（.hidden.md）';

    my @name = find-text($base, %(text => 'needle', name => 'guide'));
    is @name.elems, 2, 'f:guide 先按 basename 过滤（guide.md 两行）';
    is @name.map(*.<path>).unique.elems, 1, 'f:guide 只剩 guide.md';

    my @glob = find-text($base, %(text => 'needle', glob => '**/*.md'));
    is @glob.elems, 2, 'g:**/*.md 路径 glob 过滤';

    my @pathed = find-text($base, %(text => 'needle', path => 'docs'));
    is @pathed.elems, 2, 'p:docs 路径子串过滤';

    my @prx = find-text($base, %(text => 'needle', path => '^docs/', path-regex => True));
    is @prx.elems, 2, 'pr:^docs/ 路径正则过滤';

    is find-text($base, %(text => 'needle', limit => 1)).elems, 1, 'limit 生效';
    is find-text($base, %(text => '')).elems, 0, '空查询不返回结果';
    is find-text($base, %(text => 'no-such-text-xyz')).elems, 0, '无匹配时为空';
}

# ── 3b. 流式搜索：边搜边回调（1.31.0）────────────────────────────
{
    my @emitted;
    my @rows = search-each($base, %(text => 'needle'),
        -> %r { @emitted.push(%r) }, :engine<builtin>);
    is @emitted.elems, @rows.elems, 'search-each 的 emit 次数等于结果数';
    is @emitted.map({ .<path> ~ ':' ~ .<line> }).join('|'),
       @rows.map({ .<path> ~ ':' ~ .<line> }).join('|'),
       'emit 顺序与最终结果一致';
    is @rows.elems, find-text($base, %(text => 'needle')).elems,
       '流式与一次性结果数一致';
    is @rows.map({ .<engine> }).unique.join(','), 'builtin',
       '流式行同样装配 engine 字段';

    my @file-emits;
    my @fl = search-each($base, %(name => 'Feature'),
        -> %r { @file-emits.push(%r) }, :engine<builtin>);
    is @file-emits.elems, @fl.elems, '文件查询也逐条 emit（排序后）';
}

# ── 4. 文件搜索（1.26.0：空过滤器也合法——列出全部文件）────────────
{
    my @named = find-files($base, %(name => 'Feature'));
    is @named.elems, 1, 'f:Feature 命中一个文件';
    like @named[0]<path>, /'lib/Feature.rakumod'/, '命中 lib/Feature.rakumod';

    my @glob = find-files($base, %(name => '*.md'));
    is @glob.elems, 1, 'f:*.md 按 glob 匹配 basename';
    like @glob[0]<path>, /'docs/guide.md'/, 'glob 命中 docs/guide.md';

    my @exts = find-files($base, %(exts => <rakumod md>));
    is @exts.elems, 3, 'e:rakumod,md 是 OR';
    nok @exts.first({ .<path>.contains('dep.js') }).defined, '不匹配未列出的扩展名';

    my @path = find-files($base, %(path => 'lib/'));
    is @path.elems, 2, 'p:lib/ 只留 lib 下文件';

    my @fuzzy = find-files($base, %(fuzzy => 'featr'));
    ok @fuzzy.elems >= 1, 'z: 模糊命中';
    like @fuzzy[0]<path>, /'Feature'/, '模糊结果最相关的是 Feature';

    is find-files($base, %(fuzzy => 'zzzzz')).elems, 0, '模糊无匹配时为空';
    is find-files($base, %(name => 'Feature', limit => 1)).elems, 1, '文件搜索 limit 生效';

    # 1.26.0：空过滤器 → 列出全部文件（默认 root 下 200 条上限）
    ok find-files($base, %()).elems > 0, '空过滤器 = 列出 root 下文件（不再被 has-query 拦下）';
}

# ── 5. 引擎探测与 rg 参数翻译 ────────────────────────────────────
{
    ok detect-engine() (elem) <rg rak builtin>, '引擎探测结果落在 rg / rak / builtin';
    is detect-engine(), 'builtin', 'RAKUISH_SEEK_ENGINE=builtin 可强制内置层';

    my @a = rg-args(%(text => 'needle'));
    ok '--vimgrep' (elem) @a, 'rg 使用 --vimgrep 便于解析';
    ok '-F' (elem) @a, '字面量内容传 -F';
    ok '--glob-case-insensitive' (elem) @a, '忽略大小写时 glob 也忽略';

    my @r = rg-args(%(text => 'needle.one', text-regex => True));
    nok '-F' (elem) @r, '正则内容不传 -F';

    my @cs = rg-args(%(text => 'x', ignore-case => False));
    ok '-s' (elem) @cs, '区分大小写传 -s';

    my @w = rg-args(%(text => 'x', word => True));
    ok '-w' (elem) @w, '整词传 -w';

    my @ext = rg-args(%(text => 'x', exts => <md raku>));
    is @ext.grep({ $_ eq '--glob' }).elems, 2, '两个扩展名生成两个 --glob';
    ok '*.md' (elem) @ext, '扩展名翻译为 *.md';
    ok '*.raku' (elem) @ext, '扩展名翻译为 *.raku';

    my @nm = rg-args(%(text => 'x', name => 'guide'));
    ok '*guide*' (elem) @nm, '字面文件名翻译为 *guide*';

    my @ng = rg-args(%(text => 'x', name => '*.md'));
    ok '*.md' (elem) @ng, 'glob 文件名原样传给 rg';

    # 强制指定一个不存在的 rg：必须安静回落内置层。
    {
        temp %*ENV<RAKUISH_SEEK_RG> = $base.add('no-such-rg').Str;
        my @fallback = search($base, %(text => 'needle'), :engine<rg>);
        ok @fallback.elems > 0, 'rg 不可用时回落内置引擎';
    }

    # rg 的 stdout 解析。
    my $scratch = $*TMPDIR.add('rakuish-t119-' ~ $*PID);
    $scratch.mkdir unless $scratch.d;
    END { try { $scratch.rmtree } }
    unless $*DISTRO.is-win {
        my $fake = $scratch.add('fake-rg');
        $fake.spurt("#!/bin/sh\nprintf '%s\\n' './docs/guide.md:2:1:Needle one'\n");
        run('chmod', '+x', $fake.Str);
        temp %*ENV<RAKUISH_SEEK_RG> = $fake.Str;
        my @rows = search($base, %(text => 'Needle'), :engine<rg>);
        is @rows.elems, 1, 'rg 输出解析为一行';
        is @rows[0]<path>, 'docs/guide.md', 'rg 路径去掉开头的 ./';
        is @rows[0]<line>, 2, 'rg 行号保留';
        is @rows[0]<text>, 'Needle one', 'rg 行文本保留';

        my @em;
        my @stream-rows = search-each($base, %(text => 'Needle'),
            -> %r { @em.push(%r) }, :engine<rg>);
        is @em.elems, 1, 'rg 流式同样逐行回调';
        is @em[0]<path>, 'docs/guide.md', 'rg 流式路径解析与 rg-find 一致';
        is @stream-rows.elems, 1, 'rg 流式返回完整行记录';
    }

    if $*DISTRO.is-win {
        $scratch.add('rg.exe').spurt('');
        temp %*ENV<RAKUISH_SEEK_RG> = '';
        temp %*ENV<Path> = $scratch.Str;
        my $got = rg-executable();
        ok $got.defined, 'Windows 下按 `Path`（非 PATH）也能找到 rg';
        is $got.Str, $scratch.add('rg.exe').Str, '找到的是 Path 里的 rg.exe';
    }
}

# ── 5b. compile-regex 子串语义 + f:/fr: 定界符（1.27.0）────────────────
# 回归：`:s` sigspace 曾把「字面 + 尾随空格」当整词边界 —— `rx:i:s/ token /`
# 匹配不了 token2.txt / Tokens.md，`fr:token` 静默漏结果。
{
    my $td = $*TMPDIR.add("rakuish-seek-rx-{$*PID}");
    $td.mkdir unless $td.d;
    END { try { $td.rmtree } }
    $td.add('token.txt').spurt('x');
    $td.add('token2.txt').spurt('x');
    $td.add('Tokens.md').spurt('x');
    $td.add('other.txt').spurt('x');

    my @rx1 = find-files($td, %(name => 'token', 'name-regex' => True));
    is @rx1.elems, 3, 'fr:token 命中 token.txt / token2.txt / Tokens.md';
    ok @rx1.first({ .<path> eq 'token2.txt' }).defined,
        'fr:token 子串命中 token2.txt（整词边界回归）';

    my @rx2 = find-files($td, %(name => '/token/'));
    is @rx2.elems, 3, 'f:/token/ 定界符写法同样命中三个';

    my @rx3 = find-files($td, %(name => '/token/', 'name-regex' => True));
    is @rx3.elems, 3, 'fr:/token/ 剥定界符后命中三个';

    my @rx4 = find-files($td, %(name => '^token2', 'name-regex' => True));
    is @rx4.elems, 1, 'fr:^token2 锚定命中 token2.txt';
    is @rx4[0]<path>, 'token2.txt', '锚定结果正确';

    my @rx5 = find-files($td, %(name => '/token2/', 'name-regex' => True));
    is @rx5.elems, 1, 'fr:/token2/ 命中 token2.txt';
}

# ── 6. Session 命令路径（纯命令式，无小窗）───────────────────────
{
    my $here = $*CWD;
    chdir $base;
    LEAVE { chdir $here }

    temp %*ENV<RAKUISH_FEATURES> = '+seek';
    my $s = Rakuish::REPL::Session.new;

    my $help = $s.eval-line('seek --help');
    ok $help.ok, 'seek --help 成功';
    like $help.out, /'用法'/, '--help 输出用法';
    is $help.op // '', 'seek', 'op 为 seek';

    # 默认路径是当前 cwd（即 $base）
    my $text = $s.eval-line('seek t:needle');
    ok $text.ok, 'seek t:needle 成功';
    is $text.op // '', 'seek', 'op 为 seek';
    is $text.value.elems, 2, '命中两处（value 是行记录 List）';
    like $text.out, /'docs/guide.md:2'/, '输出 path:line:text';
    # value 永远是 List，不再因是否选中而切换类型（v1.26.0）
    ok $text.value ~~ Positional, 'value 永远是 Positional（不再有单 Hash 路径）';
    # 1.24.3：value 是结构化行记录，`_` 因此能直接喂 stream。
    my $piped = $s.eval-line('stream(_).count');
    ok $piped.ok, 'seek 之后 stream(_) 可求值';
    is $piped.value, 2, 'stream(_) 拿到同一批 2 行';

    # 1.31.0：终端（stream-out）里内容搜索边搜边写出，Result 不再重放 out。
    my @chunks;
    $s.set-stream-out(True);
    $s.chunk-handler = -> Str $ch, Str $txt { @chunks.push($txt) if $ch eq 'out' };
    my $live = $s.eval-line('seek t:needle');
    ok $live.ok, '流式 seek 成功';
    ok $live.streamed, '流式结果标 streamed';
    is $live.out, '', '流式结果不重复携带 out';
    like @chunks.join, /'docs/guide.md:2'/, '命中行在搜索过程中已写出';
    is $live.value.elems, 2, '流式结果 value 仍完整';
    $s.set-stream-out(False);

    # 1.26.0：路径改位置参数
    my $other = $s.eval-line('seek t:second .other');
    ok $other.ok, 'seek + 位置参数路径成功';
    is $other.value.elems, 1, '在 .other 目录里命中';
    is $other.value[0]<path>, '.other/notes.md',
       '结果路径按当前目录给出（可直接 cat）';
    ok $other.out.contains('.other/notes.md:2'), '输出 path:line 与当前目录一致';

    # 文件级路径：只搜这一个文件
    my $single = $s.eval-line('seek t:Needle docs/guide.md');
    ok $single.ok, 'seek + 文件路径成功';
    is $single.value.elems, 2, '单文件里命中两行';
    is $single.value[0]<path>, 'docs/guide.md', '单文件路径正确';

    # 纯文件列表（空过滤器 + 文件路径）
    my $filelist = $s.eval-line('seek lib/Feature.rakumod');
    ok $filelist.ok, '空过滤器 + 文件路径 成功';
    is $filelist.value.elems, 1, '只返回这一个文件的文件级记录';
    is $filelist.value[0]<line>, 0, '文件级记录 line=0';

    my $combo = $s.eval-line('seek e:md t:needle');
    is $combo.value.elems, 2, '扩展名 + 内容组合只命中 guide.md 的两行';
    like $combo.out, /'docs/guide.md:2'/, '组合过滤输出正确';

    my $by-files = $s.eval-line('seek f:guide');
    ok $by-files.value.elems >= 1, 'f: 走文件名过滤';
    like $by-files.out, /'docs/guide.md'/, '文件名过滤输出文件路径';

    my $glob = $s.eval-line('seek g:**/*.md');
    ok $glob.value.elems >= 1, 'g: 路径 glob 过滤';

    my $rx = $s.eval-line('seek tr:needle.one');
    is $rx.value.elems, 1, 'tr: 正则内容搜索';

    # 1.27.0：`fr:/token/` 定界符写法端到端可用（用户原命令形态）
    {
        my $td = $*TMPDIR.add("rakuish-seek-e2e-{$*PID}");
        $td.mkdir unless $td.d;
        END { try { $td.rmtree } }
        my $dl = $td.add('Downloads');
        $dl.mkdir unless $dl.d;
        $dl.add('token.txt').spurt('token here');
        $dl.add('sub').mkdir unless $dl.add('sub').d;
        $dl.add('sub/token2.txt').spurt('x');
        my $s2 = Rakuish::REPL::Session.new(
            sys => Rakuish::Sys.new(:root($td), :cwd($td)));
        my $e1 = $s2.eval-line('seek fr:/token/ e:txt ./Downloads');
        ok $e1.ok, 'fr:/token/ e:txt ./Downloads 成功';
        is $e1.value.elems, 2, '定界符正则命中 token.txt 与 sub/token2.txt';
        my $e2 = $s2.eval-line('seek f:token e:txt ./Downloads');
        is $e2.value.elems, 2, 'f: 字面同样命中两个';
    }

    my $limit = $s.eval-line('seek -l 1 t:needle');
    is $limit.value.elems, 1, '-l 限制条数';

    # v1.26.0 砍掉 -d/--root/--engine
    my $bad-d = $s.eval-line('seek -d .other t:second');
    is $bad-d.code, 2, '砍掉 -d → code 2（未知选项）';

    my $bad-eng = $s.eval-line('seek --engine rak t:needle');
    is $bad-eng.code, 2, '砍掉 --engine → code 2';

    # 路径不存在 / 不是文件或目录
    my $nod = $s.eval-line('seek t:x no-such-dir-zzz');
    is $nod.code, 1, '路径不存在返回 code 1';
    like $nod.err, /'路径不存在'/, '错误说明路径不存在';

    my $bad = $s.eval-line('seek --bogus');
    is $bad.code, 2, '未知选项返回 code 2';
    nok $bad.ok, '未知选项不算成功';
    like $bad.err, /'未知选项'/, '错误信息点名未知选项';

    # 1.26.0：空查询不再被 has-query 拦下 → 默认 .，空过滤器 → 列出文件
    my $empty = $s.eval-line('seek');
    ok $empty.ok, '空查询（默认 . + 空过滤器）成功 —— 列出文件（v1.26.0 改）';
    ok $empty.value.elems > 0, '空查询（默认 .）返回 root 下若干文件';
    ok $empty.out.contains('lib/Feature.rakumod'), '空查询输出是文件路径列表（line=0 只出 path）';
}

# ── 5b. 1.29.1：单文件 root + 大文件 max-bytes + CRLF 行起始 ──────────
{
    my $td = $*TMPDIR.add("rakuish-seek-single-{$*PID}");
    $td.mkdir unless $td.d;
    END { try { $td.rmtree } }

    # 单文件 root（DSL seek 直接传文件）：应自动转父目录 + name 过滤
    {
        $td.add('one.log').spurt("alpha\nbeta TVB gamma\n");
        my $s = Rakuish::REPL::Session.new(
            sys => Rakuish::Sys.new(:root($td), :cwd($td)));
        my $r = $s.eval-line('seek t:TVB one.log');
        ok $r.ok, 'seek t:TVB one.log（单文件 root）成功';
        is $r.value.elems, 1, '单文件 root 命中 1 行';
        like $r.out, /'one.log:2'/, '单文件 root 输出 path:line';
    }

    # 大文件（> 默认 1 MiB max-bytes）：单文件 root 自动抬上限
    {
        my $big = $td.add('big.log');
        my $fh = $big.open(:w);
        for ^30000 { $fh.print("line {$_} TVB data\n") }
        $fh.close;
        my $s = Rakuish::REPL::Session.new(
            sys => Rakuish::Sys.new(:root($td), :cwd($td)));
        my $r = $s.eval-line('seek t:TVB big.log');
        ok $r.ok, 'seek t:TVB big.log（>1MiB）成功';
        ok $r.value.elems >= 1, '大文件单文件 root 不再被 max-bytes 拦下';
        like $r.out, /'big.log:1'/, '大文件命中输出 path:line';
    }

    # CRLF 文件（Windows 文本模式写入）：内置引擎行起始不被 NFG 吞掉
    {
        my $crlf = $td.add('crlf.log');
        my $fh = $crlf.open(:w);
        for ^10 { $fh.print("line {$_} TVB data\n") }
        $fh.close;
        my $s = Rakuish::REPL::Session.new(
            sys => Rakuish::Sys.new(:root($td), :cwd($td)));
        %*ENV<RAKUISH_SEEK_ENGINE> = 'builtin';
        my $r = $s.eval-line('seek t:TVB crlf.log');
        ok $r.ok, 'seek t:TVB crlf.log（CRLF）成功';
        ok $r.value.elems >= 10, "CRLF 文件命中 {$r.value.elems} 行（不应全归第 1 行）";
        like $r.out, /'crlf.log:10'/, 'CRLF 行号正确到第 10 行';
        %*ENV<RAKUISH_SEEK_ENGINE>:delete;
    }
}

# ── 6. 功能门：关闭时被拦截 ──────────────────────────────────────
{
    temp %*ENV<RAKUISH_FEATURES> = '-seek';
    my $s = Rakuish::REPL::Session.new;
    my $r = $s.eval-line('seek t:x');
    is $r.code, 2, '功能关闭时返回 code 2';
    nok $r.ok, '功能关闭时不是成功';
    is $r.op // '', 'feature', 'op 为 feature（被功能门拦下）';
    like $r.err, /'未启用'/, '错误信息说明未启用';
}

# ── 7. 后端角色化（保留 v1.25.0 / ADR-0090）────────────────────────
{
    my $bi = backend-for('builtin');
    ok $bi.defined, 'backend-for(builtin) 返回后端对象';
    ok $bi.does(Rakuish::Search::Backend), 'Builtin 实现 Backend role';
    is $bi.name, 'builtin', 'Builtin 的引擎名';

    my $rg = backend-for('rg');
    ok $rg.defined, 'backend-for(rg) 返回后端对象';
    ok $rg.does(Rakuish::Search::Backend), 'Ripgrep 实现 Backend role';
    ok $rg.supports(%(text => 'x')), 'rg 后端接管内容搜索';
    nok $rg.supports(%(name => 'x')), 'rg 后端不接管纯文件名搜索（回落内置）';

    is normalize-spec(%(engine => 'rak'))<engine>, 'rak', 'engine 白名单接受 rak';
    is normalize-spec(%(engine => 'bogus'))<engine>, 'auto', '未知 engine 归一为 auto';

    temp %*ENV<RAKUISH_SEEK_ENGINE> = 'rak';
    is detect-engine(), 'rak', 'RAKUISH_SEEK_ENGINE=rak 可强制 rak 后端';
    temp %*ENV<RAKUISH_SEEK_ENGINE> = 'builtin';
    is detect-engine(), 'builtin', '强制 builtin 不受 rak 模块影响';
}

# ── 8. rak 模块后端（可选依赖）───────────────────────────────────
{
    my $rakbase = $*TMPDIR.add("rakuish-seek-rak-{$*PID}");
    $rakbase.mkdir unless $rakbase.d;
    $rakbase.add('sub').mkdir unless $rakbase.add('sub').d;
    $rakbase.add('node_modules').mkdir unless $rakbase.add('node_modules').d;

    $rakbase.add('a.txt').spurt("Needle here\nplain line\n");
    $rakbase.add('words.txt').spurt("needles plural\nneedle alone\n");
    $rakbase.add('b.raku').spurt("nothing\n");
    $rakbase.add('c.md').spurt("needle again\nneedle twice\n");
    $rakbase.add('sub/d.raku').spurt("path needle\n");
    $rakbase.add('special.txt').spurt("a.b (c) [d]\n");
    $rakbase.add('.hid.txt').spurt("needle hidden\n");
    $rakbase.add('node_modules/dep.js').spurt("needle deps\n");
    $rakbase.add('bin.dat').spurt("needle\0needle");
    END { try { $rakbase.rmtree } }

    my $be = backend-for('rak');
    ok $be.defined, 'backend-for(rak) 返回后端对象';

    if !$be.available {
        # done-testing 下没有 plan，skip-rest 会直接抛
        # 「A plan is required in order to use skip-rest」；
        # 改成跳过 else 分支的 30 条断言。
        skip 'rak 模块未安装（可选依赖），跳过 rak 后端用例', 30;
    }
    else {
        ok $be.does(Rakuish::Search::Backend), 'Rak 实现 Backend role';
        ok $be.supports(%(text => 'x')), 'Rak 后端接管内容搜索';
        nok $be.supports(%(name => 'x')), 'Rak 后端不接管纯文件名搜索';

        my @ci = $be.search($rakbase, %(text => 'needle'));
        is @ci.grep({ .<path> eq 'a.txt' }).elems, 1, '字面量默认忽略大小写';
        is @ci.grep({ .<path> eq 'a.txt' })[0]<line>, 1, '行号从 1 起';
        is @ci.grep({ .<path> eq 'a.txt' })[0]<text>, 'Needle here', '行文本完整（1.26.0：后端返回完整行，门面统一截断）';
        is @ci.grep({ .<path> eq 'c.md' }).elems, 2, '同一文件多行各一条';
        is @ci.grep({ .<path> eq 'sub/d.raku' }).elems, 1, '相对路径保留子目录';
        is @ci.grep({ .<path>.contains('node_modules') }).elems, 0, '跳过 node_modules';
        is @ci.grep({ .<path> eq 'bin.dat' }).elems, 0, '跳过二进制文件';
        is @ci.grep({ .<path> eq '.hid.txt' }).elems, 0, '默认跳过隐藏文件';

        my @cs = $be.search($rakbase, %(text => 'needle', 'ignore-case' => False));
        is @cs.grep({ .<path> eq 'a.txt' }).elems, 0, '-s 区分大小写';

        my @w = $be.search($rakbase, %(text => 'needle', word => True));
        is @w.grep({ .<path> eq 'words.txt' }).elems, 1, '-w 整词不命中 needles';
        is @w.grep({ .<path> eq 'words.txt' })[0]<line>, 2, '-w 只命中 needle alone';

        my @ext = $be.search($rakbase, %(text => 'needle', exts => ('md',)));
        is @ext.elems, 2, '扩展名过滤';
        is @ext.map({ .<path> }).unique.join(','), 'c.md', '扩展名过滤只留 .md';

        is $be.search($rakbase, %(text => 'needle', name => 'a.txt')).elems, 1,
            '文件名过滤';
        my @pf = $be.search($rakbase, %(text => 'needle', path => 'sub'));
        is @pf.elems, 1, '路径过滤';
        is @pf[0]<path>, 'sub/d.raku', '路径过滤命中 sub/ 下文件';

        my @lit = $be.search($rakbase, %(text => 'a.b (c) [d]'));
        is @lit.elems, 1, '正则元字符按字面量处理';
        is @lit[0]<path>, 'special.txt', '字面量命中特殊字符文件';

        is $be.search($rakbase, %(text => 'needle', limit => 1)).elems, 1,
            'limit 生效';
        is $be.search($rakbase, %(text => 'needle', hidden => True))
            .grep({ .<path> eq '.hid.txt' }).elems, 1, 'hidden 含隐藏文件';

        # 1.26.0：search() 门面自动填 engine + score
        my @facade = search($rakbase, %(text => 'needle'), :engine<rak>);
        is @facade.elems, @ci.elems, '门面与后端直调命中数一致';
        ok @facade[0]<engine>.chars > 0, '门面自动填 engine 字段';
        ok defined(@facade[0]<score>), '门面自动填 score 字段（零值或 fuzzy 计算值）';
        # .sort 是惰性 Seq，不能在 grep 的 eqv 里复用（第二次迭代抛
        # 「iterator already in use」）；先 .list 物化，两侧同型 List 再 eqv。
        my $expect-k = <engine line path score text>.sort.list;
        ok @facade.grep({ .keys.sort.list eqv $expect-k }).elems == @facade.elems,
            '每条 Hash 字段一致（path/line/text/engine/score 五字段）';

        # 纯文件名查询回落内置
        my @files = search($rakbase, %(name => 'a.txt'), :engine<rak>);
        is @files.elems, 1, '纯文件名查询回落内置';
        is @files[0]<line>, 0, '回落内置返回文件级记录';
        ok @files[0]<engine> ne 'rak', '回落内置时 engine 字段是 builtin（不是 rak）';
    }
}

done-testing;
