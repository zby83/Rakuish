# Rakuish::REPL::Session::Debug —— `debug` 命令入口（1.16.0 / ADR-0081）
#
# 只做三件事：
#   · 判环境（引擎 / notebook 模式没有可交互终端，拒绝）；
#   · 解析脚本路径，组装 Protocol + 前端（Tui / Plain），跑 Debug::Session；
#   · 收尾（Kill debuggee、不占 Out[n] / history / cell）。
#
# 边界：本 role 不碰求值路径（!eval-line / !eval-raku / Eval::Server）。
# debuggee 是**独立进程**，调试期间的引擎只是空闲。
#
# 空参数保持旧行为：等价 `tb`（回放上一格失败）。这是命令别名层面唯一的
# 变化 —— `debug` 从 `tb` 的别名升格为独立命令，但单独使用输出不变。

unit role Rakuish::REPL::Session::Debug;

use Rakuish::Result;
use Rakuish::Debug::Protocol;
use Rakuish::Debug::Session;
use Rakuish::Debug::Frontend::Plain;
use Rakuish::Debug::Frontend::Tui;

method !cmd-debug(Str $raw --> Result) {
    my @argv = self!split-argv($raw.trim).map(*.Str).List;
    @argv.shift if @argv.elems && @argv[0] eq 'debug';

    # 没有脚本参数：回放模式（与 1.15.0 的 debug 完全一致）。
    unless @argv.elems {
        return self!cmd-tb('debug');
    }

    # 引擎子进程 / notebook 的 stdin 是协议流，不是终端。
    if self.input-handler.defined {
        return Result.new(:!ok, :code(1), :op<debug>,
            :err("debug 不能在引擎 / notebook 模式里启动：那里没有可交互的终端。\n"
               ~ "  请退出该模式，在普通会话窗口里运行。"));
    }

    my Str $script = @argv[0];
    my $path = try { $.sys.resolve($script) };
    unless $path.defined && $path.f {
        return Result.new(:!ok, :code(1), :op<debug>,
            :err("脚本不存在：{$script}"));
    }

    my Str $abs = $path.absolute.Str;
    my Str $cwd = $.sys.cwd.absolute.Str;

    my $proto = Rakuish::Debug::Protocol.new(
        :script($abs), :args(@argv.skip(1).List), :cwd($cwd));

    my $out = $*OUT;

    my $rl = $.read-line;
    my &reader = $rl.defined ?? (-> { $rl() }) !! (-> { $*IN.get });

    # 前端选择：Anolis + 真终端 + 尺寸够 → 分屏；否则 Plain（并说明原因）。
    my $front;
    my Str $fallback = '';
    my $tui = Rakuish::Debug::Frontend::Tui.new(:reader(&reader), :out($out));
    if $tui.usable {
        $front = $tui;
    }
    else {
        $front = Rakuish::Debug::Frontend::Plain.new(:reader(&reader), :out($out));
        $fallback = $tui.fallback-note;
    }
    $front.note($fallback) if $fallback.chars;

    $proto.on-output = -> Str $chunk { $front.render-output($chunk) };

    LEAVE {
        try { $front.teardown if $front.can('teardown') };
        try { $proto.stop };
        self!mark-recorded;   # debug 不占 Out[n] / history / cell
    }

    my $ran = try {
        $proto.start;
        Rakuish::Debug::Session.new(
            :protocol($proto),
            :frontend($front),
            :script($abs),
            :cwd($cwd),
        ).run;
    };

    if $ran.defined {
        return Result.new(:ok, :op<debug>, :out(''), :value($ran));
    }

    my $ex = $!;
    my Str $msg = $ex.defined ?? ($ex.message // $ex.Str) !! '未知错误';
    Result.new(:!ok, :code(1), :op<debug>, :err($msg));
}
