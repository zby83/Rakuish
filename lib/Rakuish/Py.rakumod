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

#| 常驻 worker。`call` 可以反复调，命名空间在 Python 侧累积。
class Worker is export {
    has Proc $.proc is rw;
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

our sub py-close() is export {
    $DEFAULT.close if $DEFAULT.defined;
    $DEFAULT = Nil;
}

END { py-close() }
