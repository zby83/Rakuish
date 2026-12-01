#!/usr/bin/env raku
use lib 'lib';
use Test;
use Rakuish::Py;
use Rakuish::Result;
use Rakuish::Display;
use Rakuish::Data::Table;

# 99-py-tables-images.t —— 表格直传与图像回流（0.159.0 / V-368 / ADR-0074）
#
# 这份测试钉的是"数据栈的两种货币怎么过桥"，不是"能不能跑 pandas"：
#   ① 表格：列式传输 + 类型不丢（int 回来还是 int，不是 "1"）；
#   ② 图像：base64 过桥，`Image.to-mime` 让展示层多出 image/png 档，
#      终端只给摘要（零 ANSI 一条，不把 base64 喷到 tty）；
#   ③ 两者都守"只传数据"：不是表格就返回 Nil，不是图像就返回 Nil ——
#      绝不把对象句柄包一层糊过去。
#
# 没有 Python 3 / 没有 pandas 时按需 skip，绝不红（干净机器上 CI 要能过）。

unless py-available() {
    skip '本机没有可用的 Python 3（设 RAKUISH_PY 指向解释器），跳过表格 / 图像直传', 18;
    done-testing;
    exit 0;
}

my $w = Worker.new;
LEAVE { $w.close }

# 探测 pandas（表格直传的硬前提）。判据用"跑一条 table-in"而不是猜安装。
my $probe-table = Rakuish::Data::Table.from-rows([{ a => 1 }]);
my Str $put-err = $w.table-error('__probe__', $probe-table);
my Bool $have-pandas = $put-err.elems == 0;
unless $have-pandas {
    skip "Python 侧没有 pandas（{$put-err}），跳过表格直传断言", 11;
}

# ── ① 表格：去 + 回，类型不丢 ───────────────────────────────────────
if $have-pandas {
    my $t = Rakuish::Data::Table.from-rows(
        [{ a => 1, b => 'x' }, { a => 2, b => 'y' }, { a => 3, b => 'z' }]);

    my $put = $w.put-table('df', $t);
    ok $put.ok, 'put-table 成功';
    is $put.value, 3, '回传送进去的行数';

    ok $w.exec("df['c'] = df['a'] * 10").ok, 'Python 侧能改这张表';

    my $back = $w.get-table('df');
    ok $back.defined, 'get-table 拿回一张表';
    is $back.columns.raku, '("a", "b", "c")'.raku, '列名与顺序保留';
    is $back.rows.elems, 3, '行数一致';
    is $back.types<a>, 'int', 'int 列回来还是 int（没有被拍成 str）';
    is $back.types<c>, 'int', 'Python 新增的计算列也是 int';
    is $back.types<b>, 'str', 'str 列仍是 str';
    is $back.rows[2]<c>, 30, '值真的算过（3 * 10）';

    is $w.get-table('42'), Nil, '不是表格就返回 Nil，不包句柄';
}

# ── ② 图像：base64 过桥 + 展示层多一档 ──────────────────────────────
my Str $png-hex = '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000a49444154789c6300010000050001';
my $img = $w.get-image("bytes.fromhex('{$png-hex}')");

ok $img.defined, 'get-image 拿回一幅图';
is $img.mime, 'image/png', '按魔数识别出 image/png（不看扩展名）';
is $img.bytes, 51, '字节数如实回传';
ok $img.data.chars > 0, 'base64 载荷非空';

# 终端只给摘要：零 ANSI，也不把 base64 喷到 tty（一条可读行）。
ok $img.Str.starts-with('py-image image/png'), 'Str 是摘要（终端可读）';
nok $img.Str.contains("\e["), '摘要里没有 ANSI 转义';

# 展示协议：Image.to-mime 直接给出 image/png，bundle 就有了额外档。
my %mime = $img.to-mime;
ok %mime{'image/png'}.defined, 'to-mime 里有 image/png';
is %mime{'image/png'}, $img.data, 'image/png 的载荷就是 base64 原文（Jupyter 要 base64 字符串）';
ok %mime{'text/plain'}.chars > 0, 'to-mime 同时给 text/plain（没有富前端时也有话说）';

my $r = Result.new(:ok, :op<py>, :value($img));
my %wire = bundle-from($r).to-hash(:mime);
ok %wire<mime>{'image/png'}.defined, '走完 bundle → wire，mime 字典里仍有 image/png';
is %wire<content>, $img.Str, '终端那条 content 仍是摘要';

is $w.get-image('42'), Nil, '不是图像就返回 Nil（不猜）';
is $w.get-image("b'not-an-image'"), Nil, '不像图片的字节返回 Nil（魔数不匹配）';

done-testing;
