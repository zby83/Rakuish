unit module Rakuish::Py;

# Rakuish::Py —— 借 Python 生态的**值级 + 常驻**通路（0.158.0 / V-367 / ADR-0073）
#
# 三层借用里，前两层早就有：
#   L1 进程级：`! python x.py` / `stream().exec('python', …)`
#   L2 格式级：CSV / Parquet / Arrow IPC 换手（DuckDB + Arrow::IPC）
#   L3 值级 + 常驻：Raku 里直接拿到 Python 算出来的值，且 Python 侧**进程常驻**
# 本模块补的是 L3。
#
# 三条设计约束（都来自踩过的坑，见 ADR-0073）：
#   1. **常驻 worker**：每次调用起一个 python 进程的话，`import numpy` 要重付一遍，
#      L3 就退化成 L2 —— 所以是一个长驻进程，一行 JSON 一问一答。
#   2. **只传数据，不传对象句柄**：返回值必须能 JSON 化，不能就报错。PyCall /
#      reticulate 那种"包一层句柄交给宿主语言"会把生命周期、GC、跨语言可变性
#      全拖进来；本项目不需要，也明确不做。
#   3. **失败是一等公民**：Python 侧任何异常都折成 `{ok:false, err:…}` 回来，
#      Raku 侧落成 `Result`（`ok` / `err` / `op<py>`），与其它命令同一套语义。
#
# 解释器选择：`RAKUISH_PY` 环境变量 > 平台默认（Windows `python`，其余 `python3`）。

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Data::Table;

# worker 脚本的位置：`RAKUISH_PY_WORKER` 优先，其次按源码树相对路径找。
# 注意这里是**三个** parent：$?FILE = lib/Rakuish/Py.rakumod
#   → lib/Rakuish → lib → 仓库根。多写一个 parent 就跑到仓库外面去了（踩过）。
our sub worker-script(--> IO::Path) is export {
    my Str $env = (%*ENV<RAKUISH_PY_WORKER> // '').trim;
    return $env.IO if $env.chars;
    $?FILE.IO.parent.parent.parent.add('tools/py/rakuish_py_worker.py');
}

our sub worker-script-found(--> Bool) is export { worker-script().e }

#| 用哪个解释器。空串表示"没配"。
our sub py-exe(--> Str) is export {
    my Str $env = (%*ENV<RAKUISH_PY> // '').trim;
    return $env if $env.chars;
    $*DISTRO.is-win ?? 'python' !! 'python3';
}

#| 本机有没有能用的 Python 3。**真跑一次**再回答，不看文件在不在。
our sub py-available(--> Bool) is export {
    my Str $exe = py-exe();
    my $p = try { run($exe, '-c', 'import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)', :out, :err) };
    return False without $p;
    $p.exitcode == 0;
}

# ── 表格与图像（0.159.0 / V-368 / ADR-0074）───────────────────────────
#
# 只传 JSON 值时，表格得逐行转 dict、图像根本回不来。这两条专线补上
# "数据栈的两种主要货币"，各有自己的调制方式：
#
#   · 表格走**列式** JSON（columns + columns-data），与 pandas / Arrow 的布局
#     一致，省一次转置；Python 侧要 pandas —— 直传的意义就是进数据栈，
#     没有 pandas 时给一句能照做的报错，比给半个实现有用。
#   · 图像走 **base64**（Jupyter 对 image/* 就要求 base64 字符串），
#     Raku 侧包成 `Image`，它的 `to-mime` 让展示层直接多出 image/png 档；
#     终端只显示摘要（零 ANSI 一条）。
#
# 两者都守同一条底线：**只传数据**。图像不传"绘图对象"，表格不传"DataFrame
# 句柄" —— 对象留在 Python 侧，跨语言只过字节与单元格。

#| Python 侧回传的一幅图。`to-mime` 让它直接参与 Display 协议（ADR-0048 P1）。
class Image is export {
    has Str $.mime is required;     # image/png | image/jpeg | image/gif | image/svg+xml
    has Str $.data is required;     # base64（Jupyter 对 image/* 的线格式）
    has Int $.bytes = 0;

    method Str(--> Str) {
        my Str $size = $!bytes >= 1024
            ?? "{(($!bytes / 1024) * 10).round / 10} KB"
            !! "{$!bytes} B";
        "py-image {$!mime}（{$size}；终端不显示，notebook / html 里可见）";
    }

    #| 展示协议：text/plain 给终端，image/* 给富前端。
    method to-mime(--> Hash) {
        my %m;
        %m{'text/plain'} = self.Str;
        %m{$!mime} = $!data;
        %m;
    }
}

#| 表格（pandas DataFrame）→ 列式 JSON。
sub table-payload($table --> Hash) {
    my @cols = $table.columns.List;
    my @data = @cols.map(-> $c { $table.rows.map({ .{$c} }).List }).List;
    %(columns => @cols.map(*.Str).List, columns-data => @data);
}

#| 列式 JSON → Table（类型由值推断：JSON 数字本来就是 Int / Num，不必猜）。
sub table-from-payload(%p, $class) {
    my @cols = (%p<columns> // []).List.map(*.Str);
    my @data = (%p<columns-data> // []).List;
    my @rows;
    my Int $n = @cols.elems ?? @data[0].List.elems !! 0;
    for ^$n -> $i {
        my %row;
        for @cols.kv -> $j, $c { %row{$c} = @data[$j].List[$i]; }
        @rows.push(%row);
    }
    $class.from-rows(@rows.List, :@cols);
}

#| 常驻 worker。`call` 可以反复调，命名空间在 Python 侧累积。
class Worker is export {    has Proc $.proc is rw;
    has Bool $.started = False;
    has Bool $.closed = False;
    has Str $.exe = py-exe();

    method !ensure(--> Bool) {
        return True if $!started && !$!closed;
        my $script = worker-script().Str;
        unless $script.IO.e {
            return False;
        }
        my $p = try {
            run($!exe, $script, :in, :out, :err);
        };
        return False without $p;
        $!proc = $p;
        $!started = True;
        $!closed = False;
        True;
    }

    #| 发一条请求，读一行响应。协议见 tools/py/rakuish_py_worker.py。
    method !exchange(Str $json --> Hash) {
        my $proc = $!proc;
        $proc.in.say($json);
        $proc.in.flush;
        my Str $line = $proc.out.get // '';
        return %(ok => False, err => 'Python worker 没有响应（进程已退出？）') unless $line.chars;
        my $h = try { from-json($line) };
        return %(ok => False, err => "Python worker 回了非 JSON：{$line.substr(0, 120)}") unless $h ~~ Hash;
        $h;
    }

    method !run(Str $code, Str $mode --> Result) {
        return Result.new(:!ok, :op<py>, :code(127), :err("找不到 Python 解释器（{$!exe}）")) unless self!ensure();
        my %resp = self!exchange(to-json(%(:$code, :$mode), :!pretty));
        my Bool $ok = (%resp<ok> // False) ?? True !! False;
        if $ok {
            return Result.new(:ok, :op<py>, :value(%resp<value>));
        }
        Result.new(:!ok, :op<py>, :code(1), :err((%resp<err> // '未知错误').Str));
    }

    #| 求一个表达式：`$w.eval('1 + 1')` → 2，`$w.eval('[i*i for i in range(3)]')` → [0,1,4]
    method eval(Str $code --> Result) { self!run($code, 'eval') }

    #| 执行语句（不取值）：`$w.exec('x = 41')`
    method exec(Str $code --> Result) { self!run($code, 'exec') }

    #| 一条 `op` 请求（table-in / table-out / image-out）。响应原样返回 Hash，
    #| 由调用方解释 —— 这三条专线的成功载荷形状各不相同，硬塞进 Result.value
    #| 只会让调用方再拆一层。
    method !op(%req --> Hash) {
        return %(ok => False, err => "找不到 Python 解释器（{$!exe}）") unless self!ensure();
        self!exchange(to-json(%req.Hash, :!pretty));
    }

    #| 把一张 Rakuish Table 送进 Python，命名空间里多出 `$name`（pandas DataFrame）。
    method put-table(Str $name, $table --> Result) {
        my %payload = table-payload($table);
        my %resp = self!op(%(op => 'table-in', :$name, |%payload));
        return Result.new(:!ok, :op<py>, :code(1), :err((%resp<err> // '未知错误').Str))
            unless (%resp<ok> // False);
        Result.new(:ok, :op<py>, :value(%resp<rows> // 0));
    }

    #| 求一个表达式，把表格结果拿回 Raku。
    method get-table(Str $code --> Rakuish::Data::Table) {
        my %resp = self!op(%(op => 'table-out', :$code));
        return Nil unless (%resp<ok> // False);
        table-from-payload(%resp, Rakuish::Data::Table);
    }

    #| 求一个表达式，把图像结果拿回 Raku（`Image`，自带 `to-mime`）。
    method get-image(Str $code --> Image) {
        my %resp = self!op(%(op => 'image-out', :$code));
        return Nil unless (%resp<ok> // False);
        Image.new(mime => (%resp<mime> // 'application/octet-stream').Str,
                  data => (%resp<base64> // '').Str,
                  bytes => (%resp<bytes> // 0).Int);
    }

    #| 只要错误文本（表格 / 图像的诊断用）：成功返回空串。
    method table-error(Str $name, $table --> Str) {
        my %resp = self!op(%(op => 'table-in', :$name, |table-payload($table)));
        (%resp<ok> // False) ?? '' !! (%resp<err> // '未知错误').Str;
    }

    #| 关掉 worker。幂等；进程已经不在了也算成功。
    method close() {
        return if $!closed;
        $!closed = True;
        my $proc = $!proc;
        return without $proc;
        try { $proc.in.say(to-json(%(op => 'quit'), :!pretty)); $proc.in.flush };
        try { $proc.in.close };
        try { $proc.out.close };
        try { $proc.err.close };
        try { $proc.finish };
        Nil;
    }
}

#| 进程级单例：REPL / notebook / 脚本共用一条到 Python 的管线。
#| 显式 `py-close` 或进程退出时收掉（`END` 兜底，避免留下孤儿 python）。
my $DEFAULT;

#| 取默认 worker（第一次调用时启动）。启动失败返回 Nil。
our sub py-worker(--> Worker) is export {
    $DEFAULT = Worker.new unless $DEFAULT.defined;
    $DEFAULT;
}

our sub py-eval(Str $code --> Result) is export { py-worker().eval($code) }
our sub py-exec(Str $code --> Result) is export { py-worker().exec($code) }

#| 表格直传：`py-put-table('df', $t)` 之后 Python 侧就有 `df`（pandas DataFrame）。
our sub py-put-table(Str $name, $table --> Result) is export {
    py-worker().put-table($name, $table);
}

#| 表格回传：`py-get-table('df[df.a > 1]')` → Rakuish Table（失败返回 Nil）。
our sub py-get-table(Str $code) is export { py-worker().get-table($code) }

#| 图像回传：`py-get-image('fig')` → `Image`（失败返回 Nil）。
our sub py-get-image(Str $code) is export { py-worker().get-image($code) }

our sub py-close() is export {
    $DEFAULT.close if $DEFAULT.defined;
    $DEFAULT = Nil;
}

END { py-close() }
