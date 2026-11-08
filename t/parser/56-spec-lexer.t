use v6.d;
use Test;
use lib 'lib';
use Rakuish::Parser;
use Rakuish::Parser::Lexer;
use Rakuish::Parser::AST;

# ══════════════════════════════════════════════════════════════
# t/56 — SPEC 第 1 章（词法）与第 8 章（报错定位）
# ══════════════════════════════════════════════════════════════
# L1 层：纯字符串进、AST 出，不碰文件系统、不展开变量。
# 这里钉的都是"最长匹配"与"位置信息"这类容易悄悄退化的东西。

plan 16;

# ── S-101/102/103 词切分与引号 ───────────────────────────────
my $ast = parse-ast(q{echo 'a b' "c d" e});
my $cmd = $ast.pipelines[0].commands[0];
is $cmd.words.elems, 4, 'S-102/S-103：引号内的空格不切词';
is $cmd.words[1].quoted, True, 'S-102：单引号词标记 quoted';
is $cmd.words[1].literal, 'a b', 'S-102：单引号内容完全字面';
is $cmd.words[2].literal, 'c d', 'S-103：双引号内容整体成一个词';

# ── S-105 注释 ───────────────────────────────────────────────
my $with-comment = parse-ast(q{echo hi # not-args});
is $with-comment.pipelines[0].commands[0].words.elems, 2, 'S-105：# 之后不算参数';

my $hash-in-quote = parse-ast(q{echo '#hashtag'});
is $hash-in-quote.pipelines[0].commands[0].words[1].literal, '#hashtag',
    'S-105：引号内的 # 不是注释';

# ── S-106 续行 ───────────────────────────────────────────────
my $cont = parse-ast("echo a \\\n b");
my @w = $cont.pipelines[0].commands[0].words;
is @w.elems, 3, 'S-106：续行把两行拼成一条命令';

# ── 最长匹配：&> / && / 2>> / 2> / >> / | / ; ────────────────
my $both = parse-ast(q{echo x &> out.txt});
my %both-r = $both.pipelines[0].commands[0].redirects;
is %both-r.keys.elems, 1, '&> 被识别为单个重定向而非 && + >';
ok %both-r<both>:exists, '&> 落到 both 这个槽位';

my $err-append = parse-ast(q{echo x 2>> log.txt});
ok $err-append.pipelines[0].commands[0].redirects<err-append>:exists,
    '2>> 不被拆成 2> + >';

my $andand = parse-ast(q{echo a && echo b});
is $andand.pipelines.elems, 2, '&& 切出两段 pipeline';

my $two-cmds = parse-ast(q{echo a; echo b});
is $two-cmds.pipelines.elems, 2, '; 切成两条 pipeline';

my $pipe-ast = parse-ast(q{ls | sort | head});
is $pipe-ast.pipelines[0].commands.elems, 3, '| 切成三段 command';

# ── S-107 位置信息 ───────────────────────────────────────────
my $loc = parse-ast(q{echo ok});
is $loc.pipelines[0].commands[0].line, 1, 'S-107：命令行号 1-based';

# ── S-108 纯函数：不展开变量、不做 glob ──────────────────────
my $pure = parse-ast(q{echo $HOME *.md});
my @pw = $pure.pipelines[0].commands[0].words;
is @pw[1].var-parts[0].name, 'HOME', 'S-108：解析期只记录变量名，不读值不展开';
is @pw[2].literal, '*.md', 'S-301：解析期不做 glob（默认不展开）';

done-testing;
