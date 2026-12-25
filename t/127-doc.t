use Test;
use Rakuish::DSL;
use Rakuish::Doc;

# ════════════════════════════════════════════════════════════════════
# t/127 — DSL API 文档目录 + `rakuish doc` 命令行手册
#
# 钉住四件事：
#   ① Rakuish::Doc 的目录与 Rakuish::DSL 的实际导出面逐一对应；
#   ② docs/MANUAL.md §15 与目录同源（标记之间必须逐字一致）；
#   ③ `rakuish doc` 子命令能查 DSL / Shell 命令 / 模块类型与单个方法；
#   ④ 未知名字明确失败。
# ════════════════════════════════════════════════════════════════════

sub repo-root(--> IO::Path) {
    my $d = $*CWD.IO.absolute.IO;
    loop {
        return $d if $d.add('META6.json').e;
        my $up = $d.parent;
        return $d if $up.absolute.Str eq $d.absolute.Str;
        $d = $up;
    }
}

my $root = repo-root();
my $BIN  = $root.add('bin/rakuish');
my $raku = $*EXECUTABLE.Str;

# ── ① 目录完整性与字段 ───────────────────────────────────────────────
my @catalog = Rakuish::Doc::dsl-catalog();
my @names   = Rakuish::Doc::dsl-names();
my @exports = Rakuish::DSL::EXPORT::DEFAULT::.keys
    .map(-> $k { $k.Str.subst(/^ '&'/, '') })
    .sort.unique.List;

is @names.elems, 57, 'DSL 目录 57 个导出名（50 sub + 7 class）';
is-deeply @names.sort.unique.List, @exports.List,
    'DSL 目录与 Rakuish::DSL 实际导出面完全一致（不能漏、不能多）';
is @names.unique.elems, @names.elems, '目录里没有重名';

my @bad;
for @catalog -> %e {
    for <name category kind signature summary> -> $k {
        @bad.push("%e<name>.$k 为空") unless %e{$k}.defined && %e{$k}.Str.chars;
    }
    @bad.push("%e<name>.kind 非法: %e<kind>") unless %e<kind> (elem) <sub class>;
	if %e<kind> eq 'sub' && !%e<signature>.contains('(') {
        @bad.push("%e<name> 的 signature 不像可调用签名");
    }
}
is @bad.elems, 0, '目录每项都有 name/category/kind/signature/summary' or diag @bad.join('; ');

my $seek = Rakuish::Doc::dsl-entry('seek');
ok $seek.defined, 'dsl-entry 找到 seek';
like $seek<signature>, /'seek(IO::Path(Str) $root, %spec, Str :$engine'/, 'seek 签名包含 root/%spec/:engine';
my $seek-text = Rakuish::Doc::render-dsl-entry($seek);
like $seek-text, /'max-files'/, 'seek 文档列出 max-files 选项';
like $seek-text, /'text-regex'/, 'seek 文档列出 text-regex 选项';
like $seek-text, /'read(seek(...))'/, 'seek 文档给出 ==> read() 用法';

# ── ② MANUAL.md §15 与目录同源 ──────────────────────────────────────
my Str $manual = $root.add('docs/MANUAL.md').slurp(:enc<utf8>);
my Int $b = $manual.index('<!-- DSL-API:BEGIN -->') // -1;
my Int $e = $manual.index('<!-- DSL-API:END -->') // -1;
ok $b >= 0 && $e > $b, 'MANUAL 含 DSL-API 标记';
my Str $block = $b >= 0 && $e > $b
    ?? $manual.substr($b, $e - $b + '<!-- DSL-API:END -->'.chars)
    !! '';
is $block.trim, Rakuish::Doc::manual-section().trim,
    'MANUAL §15 与 Rakuish::Doc::manual-section() 逐字一致（改目录要重新生成）';
for @names -> $n {
    ok $block.contains("#### `{$n}`"), "MANUAL §15 有 `{$n}` 条目";
}
ok $manual.contains('## 15. DSL API 完整参考'), 'MANUAL 有第 15 节';
ok $manual.contains('[DSL API 完整参考](#15-dsl-api-完整参考)'), 'MANUAL 目录指向第 15 节';
ok $manual.contains('rakuish doc dsl'), 'MANUAL 提到 rakuish doc dsl';

# ── ③ 子进程：rakuish doc ───────────────────────────────────────────
my $seq = 0;
sub invoke(*@args --> Hash) {
    my $p = run($raku, $BIN.Str, 'doc', |@args, :out, :err);
    my Str $out = $p.out.slurp(:close);
    my Str $err = $p.err.slurp(:close);
    my Int $rc  = $p.exitcode;
    { :$out, :$err, :$rc };
}

my %h = invoke('--help');
is %h<rc>, 0, 'doc --help rc=0';
like %h<out>, /'rakuish doc dsl'/, 'doc --help 说明 dsl 入口';
like %h<out>, /'rakuish doc cmd'/, 'doc --help 说明 cmd 入口';

my %all = invoke('dsl');
is %all<rc>, 0, 'doc dsl rc=0';
like %all<out>, /'DSL 导出总览（57 项'/, 'doc dsl 标明总数 57';
ok %all<out>.contains('seek') && %all<out>.contains('open-data') && %all<out>.contains('HTML'),
    'doc dsl 列出各种形态的导出（函数/数据/包装类）';

my %filt = invoke('dsl', '文件');
is %filt<rc>, 0, 'doc dsl 文件 rc=0';
like %filt<out>, /'【文件与目录】'/, '分类过滤只列文件与目录';
like %filt<out>, /'15 项'/, '文件与目录 15 项';

my %dsl-seek = invoke('dsl', 'seek');
is %dsl-seek<rc>, 0, 'doc dsl seek rc=0';
ok %dsl-seek<out>.contains('seek(IO::Path(Str) $root, %spec'), 'doc dsl seek 显示完整签名';
like %dsl-seek<out>, /'max-files'/, 'doc dsl seek 含 %spec 键说明';

my %seek-plain = invoke('seek');
is %seek-plain<rc>, 0, 'doc seek rc=0';
like %seek-plain<out>, /'名称: seek'/, 'doc seek 显示名称';
like %seek-plain<out>, /'同名 Shell 命令用法见'/, '同名命令给出 cmd 提示';

my %html = invoke('HTML');
is %html<rc>, 0, 'doc HTML rc=0';
like %html<out>, /'类型: class'/, 'doc HTML 标识为 class';
like %html<out>, /'to-mime'/, 'doc HTML 带 to-mime 返回说明';

my %cmd = invoke('cmd', 'read');
is %cmd<rc>, 0, 'doc cmd read rc=0';
like %cmd<out>, /'用法: read'/, 'doc cmd read 输出 Shell 用法';

my %method = invoke('Rakuish::Data::Table.where');
is %method<rc>, 0, 'doc Rakuish::Data::Table.where rc=0';
like %method<out>, /'签名:'/, 'doc Type.method 输出了签名';
like %method<out>, /'where'/, 'doc Type.method 指向 where';

my %type = invoke('Rakuish::Data::Table');
is %type<rc>, 0, 'doc Rakuish::Data::Table rc=0';
like %type<out>, /'类型: Rakuish::Data::Table'/, 'doc 模块/类型显示类型名';

my %mods = invoke('modules');
is %mods<rc>, 0, 'doc modules rc=0';
like %mods<out>, /'Rakuish::Doc'/, 'doc modules 列出新模块 Rakuish::Doc';

my %list = invoke('-l');
is %list<rc>, 0, 'doc -l rc=0';
ok %list<out>.contains('open-data') && %list<out>.contains('seek'), 'doc -l 列内置命令名';

my %bad = invoke('definitely-not-a-doc-topic');
is %bad<rc>, 1, 'doc 未找到主题 rc=1';
like %bad<err>, /'未找到文档'/, '未知主题给出明确错误';

my %bad-filter = invoke('dsl', 'definitely-no-such-category');
is %bad-filter<rc>, 1, 'doc dsl 过滤无匹配 rc=1';
like %bad-filter<err>, /'未找到匹配'/, '无匹配给出明确错误';

# ── ④ REPL 内的 doc 也接入 DSL 目录（1.38.8）────────────────────────
require Rakuish::Sys;
require Rakuish::REPL::Shell;
my $sh = ::('Rakuish::REPL::Shell').new(:sys(::('Rakuish::Sys').new()));

my $r-dsl = $sh.handle('doc dsl');
ok $r-dsl.ok, 'REPL doc dsl 成功';
like $r-dsl.out, /'DSL 导出总览（57 项'/, 'REPL doc dsl 输出总览';

my $r-ls = $sh.handle('doc ls');
like $r-ls.out, /'名称: ls'/, 'REPL doc ls 显示 DSL 条目（不再只剩命令用法）';
like $r-ls.out, /'用法: ls'/, 'REPL doc ls 仍保留同名 Shell 命令用法';

my $r-bs = $sh.handle('doc bind-session');
like $r-bs.out, /'签名: bind-session'/, 'REPL doc 支持带连字符的 DSL 名字';

my $r-cmd = $sh.handle('doc cmd ls');
like $r-cmd.out, /'用法: ls'/, 'REPL doc cmd ls 只给 Shell 用法';
nok $r-cmd.out.contains('名称: ls'), 'REPL doc cmd 不带 DSL 条目';

my $r-who = $sh.handle('doc who');
like $r-who.out, /'who [-l]'/, 'REPL doc 无同名 DSL 时仍走 usage()';

nok $sh.handle('doc dsl no-such-xyz-qq').ok, 'REPL doc dsl 无匹配失败';
nok $sh.handle('doc bind-session-no-such').ok, 'REPL doc 未知名字失败';

done-testing;
