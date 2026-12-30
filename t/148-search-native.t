use v6.d;
use Test;
use lib 'lib';

use Rakuish::Search;
use Rakuish::Search::Native;
use Rakuish::REPL::Complete;

# 148-search-native.t —— 内置搜索 native 加速库（1.53.0 / ADR-0107）
# 验证：native 可用性与开关、目录遍历、字面量扫描语义（CRLF / UTF-8 /
# 二进制 / word / ignore-case / max-bytes），以及 native 与纯 Raku 降级
# 的结果逐条一致。

%*ENV<RAKUISH_SEEK_ENGINE> = 'builtin';

my $base = $*TMPDIR.IO.add("rakuish-search-native-{$*PID}");
sub recursive-rmdir(IO::Path $d) {
    return unless $d.d;
    for $d.dir -> $f {
        if $f.d { recursive-rmdir($f) } else { try { $f.unlink } }
    }
    try { $d.rmdir }
}
recursive-rmdir($base);
$base.mkdir;
$base.add('sub').mkdir;
$base.add('.git').mkdir;

# CRLF + 中文 + 一行多次命中 + 正则元字符
$base.add('sub/crlf.md').spurt("alpha\r\nNeedle one Needle two\r\n中文 needle 行\r\n");
$base.add('utf8.txt').spurt("a.b (c) [d]\nÜBER straight\n");
$base.add('bin.dat').spurt("needle\0needle\n");
$base.add('badutf8.txt').spurt("\xff\xfe needle\n", :enc<latin1>);
$base.add('.git/config').spurt("needle in git\n");
$base.add('.hidden.md').spurt("needle in hidden\n");

END { recursive-rmdir($base) }

# ── 1. 可用性与开关 ───────────────────────────────────────────────
{
    ok Rakuish::Search::Native::enabled(), '默认允许 native';
    ok Rakuish::Search::Native::available(), 'native 库可加载';

    my %s = normalize-spec(%(text => 'needle'));
    my @hits = find-text($base, %s);
    ok @hits.elems > 0, '默认走 native 找到命中';

    my $old = %*ENV<RAKUISH_SEEK_NATIVE>;
    %*ENV<RAKUISH_SEEK_NATIVE> = '0';
    nok Rakuish::Search::Native::enabled(), 'RAKUISH_SEEK_NATIVE=0 关闭开关';
    nok Rakuish::Search::Native::available(), '关闭后 available 为 False';
    my @fallback = find-text($base, %s);
    is @fallback.elems, @hits.elems, '纯 Raku 降级命中数一致';
    is @fallback.map({ .<path> ~ ':' ~ .<line> ~ ':' ~ .<text> }).List,
       @hits.map({ .<path> ~ ':' ~ .<line> ~ ':' ~ .<text> }).List,
       'native 与纯 Raku 降级逐条结果一致';
    %*ENV<RAKUISH_SEEK_NATIVE> = $old // '';
}

# ── 2. walk-rel-paths / walk-files ────────────────────────────────
{
    my @rel = Rakuish::Search::Native::walk-rel-paths($base.Str, 100, False);
    ok @rel.defined, 'native walk-rel-paths 有结果';
    ok @rel.elems >= 4, '目录枚举找到文件';
    nok @rel.first({ .contains('.git/') }).defined, '跳过 .git';
    nok @rel.first({ .starts-with('.') }).defined, '跳过隐藏文件';
    nok @rel.first({ .contains('\\') }).defined, '相对路径统一正斜杠';

    my @all = Rakuish::Search::Native::walk-rel-paths($base.Str, 100, True);
    ok @all.first({ $_ eq '.hidden.md' }).defined, 'hidden=True 纳入隐藏文件';

    my @walked = walk-files($base, :max(100));
    is @walked.elems, @rel.elems, 'walk-files 门面与 native 枚举数量一致';
}

# ── 3. scan-file 语义 ─────────────────────────────────────────────
{
    my $f = $base.add('sub/crlf.md');
    my @flat = Rakuish::Search::Native::scan-file($f.Str, 'needle', :ignore-case);
    ok @flat.defined && @flat.elems > 0, 'CRLF 文件命中';
    my @lines = (0, 2, 4).grep({ $_ < @flat.elems }).map({ @flat[$_] });
    is @lines.join(','), '2,3', 'CRLF 行号正确，同一行多次命中只出一行';

    my @ci = Rakuish::Search::Native::scan-file($f.Str, 'needle');
    is @ci.elems, 2, '区分大小写只命中含小写 needle 的行';

    my @word = Rakuish::Search::Native::scan-file($f.Str, 'need', :ignore-case, :word);
    is @word.elems, 0, 'word 模式不命中 needle 的子串';

    my @zh = Rakuish::Search::Native::scan-file($f.Str, '中文');
    is @zh.elems, 2, '中文 needle 命中';
    is @zh[0], 3, '中文所在行号正确';

    my @large = Rakuish::Search::Native::scan-file($f.Str, 'needle', :max-bytes(4));
    is @large.elems, 0, '超过 max-bytes 的文件跳过';

    my @bin = Rakuish::Search::Native::scan-file($base.add('bin.dat').Str, 'needle');
    is @bin.elems, 0, '含 NUL 的二进制文件跳过';

    my @bad = Rakuish::Search::Native::scan-file($base.add('badutf8.txt').Str, 'needle');
    is @bad.elems, 0, '非法 UTF-8 文件跳过';
}

# ── 4. find-text / find-files / find-text-stream 全路径一致性 ─────
{
    my @specs = (
        %(text => 'needle'),
        %(text => 'needle', 'ignore-case' => False),
        %(text => 'needle', word => True),
        %(text => 'needle', exts => <md>),
        %(text => 'needle', hidden => True),
        %(text => 'needle', path => 'sub/'),
        %(text => 'needle', limit => 1),
        %(text => 'a.b (c) [d]'),
        %(text => 'needle\s+one', 'text-regex' => True),
        %(text => 'ÜBER', 'ignore-case' => False),
        %(text => 'ÜBER', 'ignore-case' => True),
    );
    my $old = %*ENV<RAKUISH_SEEK_NATIVE>;
    for @specs -> %spec {
        my %s = normalize-spec(%spec);
        %*ENV<RAKUISH_SEEK_NATIVE> = '0';
        my @expect = find-text($base, %s);
        %*ENV<RAKUISH_SEEK_NATIVE> = '';
        my @got = find-text($base, %s);
        is @got.map({ .<path> ~ ':' ~ .<line> ~ ':' ~ .<text> }).List,
           @expect.map({ .<path> ~ ':' ~ .<line> ~ ':' ~ .<text> }).List,
           'find-text native/降级一致: ' ~ (%spec<text> // '') ~
           (%spec<word> ?? ' :word' !! '') ~
           (%spec<'ignore-case'>:exists ?? ' :ic=' ~ %spec<'ignore-case'> !! '');
    }
    %*ENV<RAKUISH_SEEK_NATIVE> = $old // '';

    my @emitted;
    my @stream = find-text-stream($base, normalize-spec(%(text => 'needle')), -> %r { @emitted.push(%r) });
    is @emitted.elems, @stream.elems, 'find-text-stream emit 数与结果数一致';

    my @files = find-files($base, normalize-spec(%(exts => <md txt>)));
    ok @files.elems >= 3, 'find-files 走 native 枚举正常';
}

# ── 5. list-dir（1.54.0：补全单层目录枚举） ──────────────────────────
{
    my @flat = Rakuish::Search::Native::list-dir($base.Str, False);
    ok @flat.defined && @flat.elems %% 2, 'list-dir 返回扁平 (名称, d|f) 列表';
    my %entries = (^(@flat.elems div 2)).map({
        @flat[$_ * 2] => (@flat[$_ * 2 + 1] eq 'd')
    });
    ok %entries<sub>:exists && %entries<sub>, '子目录标记为 d';
    ok %entries<utf8.txt>:exists && !%entries<utf8.txt>, '普通文件标记为 f';
    nok %entries<bin.dat>:defined, '默认不返回隐藏/点开头文件';
    nok %entries<.hidden.md>:defined, '默认不返回隐藏文件';
    nok %entries<.git>:defined, '默认不返回隐藏目录';

    my @all = Rakuish::Search::Native::list-dir($base.Str, True);
    my %all-e = (^(@all.elems div 2)).map({ @all[$_ * 2] => True });
    ok %all-e<.hidden.md>:exists, 'all=True 纳入隐藏文件';
    ok %all-e<.git>:exists, 'all=True 纳入隐藏目录';

    my @missing = Rakuish::Search::Native::list-dir($base.add('no-such-dir').Str, False);
    is @missing.elems, 0, '不存在的目录返回空 List';

    my $old = %*ENV<RAKUISH_SEEK_NATIVE>;
    %*ENV<RAKUISH_SEEK_NATIVE> = '0';
    my @off = Rakuish::Search::Native::list-dir($base.Str, False);
    nok Rakuish::Search::Native::list-dir($base.Str, False).defined,
        '开关关闭时 list-dir 返回 Nil（未定义）';
    %*ENV<RAKUISH_SEEK_NATIVE> = $old // '';
}

# ── 6. fuzzy-words（1.55.0：模糊补全批量打分 native 化） ──────────────
{
    my @cands = <Rakuish::REPL::Complete Feature.rakumod docs/guide.md
                 FooBarBaz a_b_c.txt Rakuish::REPL::Shell>;
    my $old = %*ENV<RAKUISH_SEEK_NATIVE>;
    for <rpl fbm abc zzzq Feature> -> $frag {
        %*ENV<RAKUISH_SEEK_NATIVE> = '0';
        my @raku = Rakuish::REPL::Complete::fuzzy-words($frag, @cands);
        %*ENV<RAKUISH_SEEK_NATIVE> = '';
        my @nat = Rakuish::REPL::Complete::fuzzy-words($frag, @cands);
        is @nat.List, @raku.List, "fuzzy-words native/降级一致: $frag";
    }

    # 真实规模候选池（重复拼接放大）+ 前缀分支与 limit
    my @big = |@cands, |(@cands.map({ "Item{$_}" }) xx 100).flat;
    %*ENV<RAKUISH_SEEK_NATIVE> = '0';
    my @raku-big = Rakuish::REPL::Complete::fuzzy-words('rpl', @big, :limit(5));
    %*ENV<RAKUISH_SEEK_NATIVE> = '';
    my @nat-big = Rakuish::REPL::Complete::fuzzy-words('rpl', @big, :limit(5));
    is @nat-big.List, @raku-big.List, '大规模重复候选 + limit 一致';
    is @nat-big.elems, @big.unique.grep({ Rakuish::REPL::Complete::subsequence-rank('rpl', $_).defined }).elems min 5,
        'limit 截断结果数正确';

    my @prefix = Rakuish::REPL::Complete::fuzzy-words('ra', @cands);
    ok @prefix.elems > 0, '前缀分支不受影响';

    # 非 ASCII needle 退回纯 Raku，语义一致
    my @uni = <ÜBER straight 中文测试>;
    %*ENV<RAKUISH_SEEK_NATIVE> = '0';
    my @u1 = Rakuish::REPL::Complete::fuzzy-words('ÜB', @uni);
    %*ENV<RAKUISH_SEEK_NATIVE> = '';
    my @u2 = Rakuish::REPL::Complete::fuzzy-words('ÜB', @uni);
    is @u2.List, @u1.List, '非 ASCII needle 降级一致';

    %*ENV<RAKUISH_SEEK_NATIVE> = '0';
    nok Rakuish::Search::Native::fuzzy-words('rpl', @cands).defined,
        '开关关闭时 fuzzy-words 返回未定义';
    %*ENV<RAKUISH_SEEK_NATIVE> = $old // '';
}

done-testing;
