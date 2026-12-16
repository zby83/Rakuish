use Test;
use Rakuish::Py;
use Rakuish::REPL::Session;

# 100-py-command.t —— `py` 会话命令（0.160.0 / V-369 / ADR-0075）
#
# 两种形态都要钉住：
#   · 命令行行为：表达式 / 隐式 exec / 表格 / 图像 / 关闭 / 用法
#   · 结构不变量：命令表里有它、实现只在 Session 里一处、不新增展示分支
#
# 没有 Python 3 时整份 skip 并 exit 0（CI 干净机器不因缺 Python 变红）。

unless py-available() {
    skip '找不到 Python 3（RAKUISH_PY 可指定解释器），跳过 py 命令测试', 30;
    done-testing;
    exit 0;
}

my $s = Rakuish::REPL::Session.new(:!tty);

sub run(Str $line) { $s.eval-line($line) }

# ── 1. 用法 / 未知子命令 ───────────────────────────────────────────
{
    my $h = run('py --help');
    ok $h.ok, 'py --help 成功';
    like $h.out, /'用法: py'/, 'py --help 给用法';
    like $h.out, /'py --table'/, '用法里写了 --table';
    like $h.out, /'py --image'/, '用法里写了 --image';
    like $h.out, /'py --mime'/, '用法里写了 --mime（图表生态的通用出口）';
    like $h.out, /'rakuish_py_worker.py'/, '用法里指明了 worker 脚本（可诊断）';

    my $bare = run('py');
    ok $bare.ok, '裸 py 也给用法（不算错误）';
    like $bare.out, /'用法: py'/, '裸 py 输出用法';

    my $bad = run('py --bogus 1');
    nok $bad.ok, '认不出的 --flag 是错误';
    is $bad.code, 2, '用法级错误用 code 2（与执行失败区分）';
    like $bad.err, /'用法: py'/, '错误里带用法，而不是 SyntaxError';
}

# ── 2. 表达式 / 语句（隐式 exec 回退）──────────────────────────────
{
    my $r = run('py 1 + 1');
    ok $r.ok, 'py 1 + 1 成功';
    is $r.value, 2, '值拿回 Raku';
    is $r.op, 'py', 'op 标记为 py';
    is $r.out.trim, '2', '成功时把值回显出来（否则看起来像没执行，0.161.2）';

    my $st = run('py py_x = 41');
    ok $st.ok, '赋值语句也成功（eval 失败 → 自动改 exec）';
    nok $st.value.defined, '语句没有值（值为空）';

    my $n = run('py py_x + 1');
    is $n.value, 42, '变量跨命令累积（常驻）';

    # 0.163.0：`print(...)` 以前直接写到 worker 的协议通道上，把 JSON 应答冲掉，
    # 得到「Python worker 回了非 JSON：hello」。现在收进 stdout 字段随响应回来。
    my $pr = run("py print('hello-py')");
    ok $pr.ok, 'py print(...) 成功（不再冲掉协议）';
    like $pr.out, /'hello-py'/, 'print 的内容当普通输出显示';

    my $pr2 = run("py print(chr(97))");
    ok $pr2.ok, 'print 后 worker 仍可用';

    my $obj = run('py object()');
    nok $obj.ok, '不可 JSON 化的对象被拒绝';
    like $obj.err, /'不可 JSON 化'/, '拒绝理由点明契约';
    like $obj.err, /'object'/, '拒绝理由带实际类型';
}

# ── 3. 表格（需要 pandas）──────────────────────────────────────────
my Bool $have-pandas = run('py import pandas as pd').ok;

# 回归（1.0.1）：exec 回退以前吞掉失败 —— `py import 不存在的模块` 会「成功」，
# 于是下面这种依赖探测全部失真（WSL 上 t/100、t/101 因此变红）。
{
    my $missing = run('py import definitely_not_a_module_1_0_1');
    nok $missing.ok, '导入不存在的模块必须失败（exec 回退不吞错）';
    like $missing.err, /'ModuleNotFoundError'/, '错误里保留 Python 异常名';
}

if !$have-pandas {
    skip '没有 pandas，跳过 --table 部分', 8;
}
else {
    run('py py_df = pd.DataFrame({"a": [1, 2, 3], "b": ["x", "y", "z"]})');
    my $t = run('py --table py_df[py_df.a > 1]');
    ok $t.ok, 'py --table 成功';
    if $t.ok {
        is $t.value.rows.elems, 2, '行数对';
        is $t.value.columns.raku, '("a", "b")', '列名与顺序保留';
        is $t.value.types<a>, 'int', 'int 回来还是 int（列式 / Arrow 都不降级）';
        is $t.value.rows[0]<a>, 2, '值对';
        like $t.out, /'行 × '/, '输出里写明行 / 列';
    }
    else {
        skip 'py --table 没成功，跳过值断言', 5;
    }

    my $bad = run('py --table 42');
    nok $bad.ok, '拿不回表格时明确报错（不给半张表）';
    like $bad.err, /'py --table'/, '错误里带子命令名（可诊断）';
}

# ── 4. 图像（构造 1×1 PNG 字节，不依赖 matplotlib / PIL）───────────
{
    my $png = run('py --image bytes([137,80,78,71,13,10,26,10]) + b"\\x00" * 30');
    ok $png.ok, 'py --image 成功';
    is $png.value.mime, 'image/png', '按魔数认出 PNG';
    my %m = $png.value.to-mime;
    is %m.keys.sort.join(','), 'image/png,text/plain', 'to-mime 给两档（线上 mime 协议）';
    ok %m<image/png>.chars > 0, 'mime 载荷非空（base64）';

    my $bad = run('py --image 42');
    nok $bad.ok, '拿不回图像时明确报错';
    like $bad.err, /'py --image'/, '错误里带子命令名';
}

# ── 5. 关闭 + 重启 ─────────────────────────────────────────────────
{
    my $c = run('py --close');
    ok $c.ok, 'py --close 成功';
    my $again = run('py --close');
    ok $again.ok, 'py --close 幂等（第二次也不报错）';
    my $r = run('py 2 + 2');
    is $r.value, 4, '关闭后再用会自动重启';
    run('py --close');
}

# ── 6. 结构不变量 ──────────────────────────────────────────────────
{
    my Str $sess = $*CWD.add('lib/Rakuish/REPL/Session.rakumod').slurp;
    ok $sess.contains(q{name => 'py'}), '命令表里有 py（数据驱动，加一条是一行）';
    ok $sess.contains('method cmd-py'), 'cmd-py 在 Session 里（1.34.0 命令表公开派发）';
    ok $sess.contains('py-get-table-auto'), '表格走自适应 （大表 Arrow，小表列式）';
    nok $sess.contains('display-image'), '没有新增展示分支（图走 Image.to-mime）';
}

done-testing;
