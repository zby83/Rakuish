use v6.d;
use Test;
use lib 'lib';
use Rakuish::Config;
use Rakuish::Parser;
use Rakuish::Executor;
require ::('Rakuish::Builtin::Core');   # class Test 与 Test 模块撞名，用 require 不导符号

# ══════════════════════════════════════════════════════════════
# t/59 — SPEC 第 3 章：自动 glob（默认关闭，可开关）
# ══════════════════════════════════════════════════════════════
# 这章的全部意义是：**默认不展开**。
# 任何"顺手把 * 展开掉"的改动都必须在这里红灯，
# 因为它会悄悄改变 "参数里想传字面量 *" 的语义。

my $ex = Rakuish::Executor::Executor.new;
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }

my $env-saved  = %*ENV<RAKUISH_AUTO_GLOB>;
my $cfg-saved  = %config<auto-glob>;
LEAVE {
    with $env-saved { %*ENV<RAKUISH_AUTO_GLOB> = $_ } else { %*ENV<RAKUISH_AUTO_GLOB>:delete }
    %config<auto-glob> = $cfg-saved;
}

%*ENV<RAKUISH_AUTO_GLOB>:delete;
%config<auto-glob> = False;

sub expand(Str $line --> List) {
    my $cl = Rakuish::Parser::parse-ast($line);
    $ex.expand-args($cl.pipelines[0].commands[0].words.tail(*-1).List);
}

# ── S-301 默认关闭 ──────────────────────────────────────────
nok $ex.glob-enabled, 'S-301：默认不启用自动 glob';
my @off = expand('echo *.md');
is @off.List, ('*.md',), 'S-301：关闭时 * 原样作为字面量参数';

# ── S-303 运行时开关 ────────────────────────────────────────
%*ENV<RAKUISH_AUTO_GLOB> = '1';
ok $ex.glob-enabled, 'S-303：RAKUISH_AUTO_GLOB=1 打开';
my @on = expand('echo *.md');
ok @on.elems > 0, 'S-303：打开后 * 有匹配';
ok @on.grep({ $_.ends-with('.md') }).elems == @on.elems, 'S-303：展开结果都匹配 *.md';
ok @on.grep({ $_.contains('*') }).elems == 0, 'S-303：展开后不再残留通配符';

# ── S-304 只对裸词生效 ─────────────────────────────────────
my @quoted = expand(q{echo "*.md"});
is @quoted.List, ('*.md',), 'S-304：引号里的 * 不展开';

# 裸词里引用未定义变量：SPEC 第 6 章规定直接报错，不做 bash 式静默为空
# （所以"含插值的词不参与 glob"这条要用能解析成功的方式验证，见下一例）
my Bool $died = False;
{
    my $r = try { expand('echo $ENV{RAKUISH_NO_SUCH_VAR}*.md'); 1 };
    $died = True unless $r.defined;
}
ok $died, '§6：裸词引用未定义变量直接报错（不静默为空）';
%*ENV<RAKUISH_NO_SUCH_VAR> = 'zzz';
my @interp = expand('echo $ENV{RAKUISH_NO_SUCH_VAR}*.md');
is @interp.List, ('zzz*.md',), 'S-304：含插值的词不展开（插值后当字面量）';
%*ENV<RAKUISH_NO_SUCH_VAR>:delete;

# ── S-305 `[` 不是通配符 ───────────────────────────────────
my @br = expand('echo [ab]*.md');
ok @br.grep({ $_.contains('[') }).elems > 0 || @br.elems == 1,
    'S-305：`[` 不参与 glob（原样保留或按字面匹配）';

# ── S-306 无匹配保留字面量 ─────────────────────────────────
my @none = expand('echo zzz-no-such-*.zzz');
is @none.List, ('zzz-no-such-*.zzz',), 'S-306：无匹配时保留字面量，绝不静默丢参数';

# ── S-307 `?` 也支持；结果排序 ─────────────────────────────
my @q = expand('echo README.m?');
ok @q.elems == 1 && @q[0] eq 'README.md', 'S-307：? 匹配单字符';
ok @on.List eqv @on.sort.List, 'S-307：展开结果已排序';

# ── 配置层开关（%config<auto-glob>）────────────────────────
%*ENV<RAKUISH_AUTO_GLOB>:delete;
%config<auto-glob> = True;
ok $ex.glob-enabled, '%config<auto-glob> = True 也能开';

%*ENV<RAKUISH_AUTO_GLOB> = '0';
nok $ex.glob-enabled, '显式 0 覆盖 %config（环境变量优先）';

%*ENV<RAKUISH_AUTO_GLOB>:delete;
%config<auto-glob> = False;

done-testing;
