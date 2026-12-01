#!/usr/bin/env raku
use lib 'lib';
use Test;
use JSON::Fast;
use Rakuish::Result;
use Rakuish::Py;

# 98-py-bridge.t —— 借 Python 生态的 L3（值级 + 常驻）（0.158.0 / V-367 / ADR-0073）
#
# 这份测试钉的是三条设计约束，不是"能不能跑 python"：
#   ① 常驻：两次调用之间 Python 侧的命名空间累积（否则每次重付 import，L3 退化成 L2）；
#   ② 只传数据：返回值必须能 JSON 化，对象/句柄要**明确拒绝**并说明理由；
#   ③ 失败是一等公民：Python 异常折成 Result(:!ok)，不是抛到 Raku 侧。
#
# 0.161.1：worker 脚本必须作为 resource 安装（`zef install` 的 Testing 阶段
# `$?FILE` 不再指向仓库，按 parent 数路径会跑到仓库外，t/100 会在安装时红）。

my %meta = from-json('META6.json'.IO.slurp);
ok (%meta<resources> // []).first({ $_ eq 'tools/py/rakuish_py_worker.py' }).defined,
    'META6 的 resources 声明了 worker 脚本（安装后才有稳定锚点）';
ok worker-script-found(), 'worker 脚本在源码树或安装后的 resources 里找得到';
ok worker-script().Str.contains('resources'), 'worker 脚本位于 resources/ 下';

unless py-available() {
    skip '本机没有可用的 Python 3（设 RAKUISH_PY 指向解释器），跳过 L3 桥', 22;
    done-testing;
    exit 0;
}

my $w = Worker.new;
LEAVE { $w.close }
LEAVE { $w.close }

# ── ① 值级：基本类型的往返 ────────────────────────────────────────
{
    my $r = $w.eval('1 + 1');
    ok $r.ok, 'eval 一个表达式成功';
    is $r.value, 2, 'int 原样回来';
    is $r.op, 'py', 'Result 的 op 是 py';

    is $w.eval('"你好" + " python"').value, '你好 python', 'str 原样回来（非 ASCII 也不乱码）';
    is-deeply $w.eval('[i * i for i in range(3)]').value, [0, 1, 4], 'list 原样回来（JSON 数组 → Array）';
    is-deeply $w.eval('{"a": 1, "b": [2, 3]}').value, %(a => 1, b => [2, 3]), 'dict 变成 Hash';
    ok $w.eval('None').value === Any, 'None 变成 undef';
    ok $w.eval('True').value, 'True 变成真值';
}

# ── ② 常驻：命名空间在两问之间累积 ────────────────────────────────
{
    ok $w.exec('x = 41').ok, 'exec 一条语句成功';
    is $w.eval('x + 1').value, 42, '下一次 eval 看得到上一次 exec 设的变量（常驻）';
    ok $w.exec('import math').ok, 'exec 可以 import';
    is $w.eval('round(math.pi, 4)').value, 3.1416, 'import 进来的模块也在同一命名空间里';
}

# ── ③ 只传数据：不能 JSON 化就拒绝，不给句柄 ──────────────────────
{
    my $r = $w.eval('object()');
    nok $r.ok, '对象不 JSON 化 → 拒绝，而不是包成句柄';
    like $r.err, /'不传对象句柄'/, '拒绝理由点明契约（只说"不行"等于没说）';
    like $r.err, /'object'/, '拒绝理由带上实际类型';
}

# ── ④ 失败是一等公民 ──────────────────────────────────────────────
{
    my $r = $w.eval('1 / 0');
    nok $r.ok, 'Python 异常不抛到 Raku 侧';
    like $r.err, /'ZeroDivisionError'/, '错误里保留 Python 的异常类名';
    is $r.code, 1, '失败落成非零 code';

    my $syntax = $w.eval('x = 1');
    nok $syntax.ok, 'eval 里写语句会失败（不是静默吞掉）';
    like $syntax.err, /'exec'/, '提示里给出路：语句用 exec';

    # 一次失败之后 worker 还活着 —— 这是"常驻"的反面证明。
    is $w.eval('2 + 2').value, 4, '失败之后同一个 worker 仍然可用';
}

$w.close;
ok True, 'close 幂等（LEAVE 再关一次也不炸）';

done-testing;
