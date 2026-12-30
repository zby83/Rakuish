unit module Rakuish::Script;

# Rakuish::Script —— 普通 Raku 脚本的唯一执行器（1.3.0）。
#
# 脚本**不是** REPL 的一格：把它塞进 `do { }` 里 EVAL 会丢掉 `use v6`
# （语言版本切换太晚）、让 `$*PROGRAM` 变成 Str、并让 `=finish` 无法工作。
# 这里的做法是最小的一层包装：
#
#     raku -I<lib> -M Rakuish::DSL::Script <脚本> [参数...]
#
# 语言版本、`=finish`、MAIN 分派、exit / 信号 / 退出码全部交给 Rakudo
# mainline —— 与 `raku 文件` 的区别只剩「预加载了 DSL」。
#
# 调用方：
#   · bin/rakuish 在 require CLI 之前分流（不装载 Session / Kernel / 前端）
#   · CLI 的 `run` 子命令与裸脚本分支
#   · REPL 的 `run(...)` / `run 脚本` 命令（走 capture，把输出留在会话里）

use Rakuish::Result;
use Rakuish::Incomplete;
use Rakuish::Roots;

# 1.57.0 / ADR-0111：布局感知的 lib（源码树 = …/lib；dev Installation site 也正确）。
our sub lib-dir(--> Str) is export { Rakuish::Roots::lib-dir($?FILE, 2).Str }

# 子进程命令行。`-M` 在脚本 mainline 之前加载 DSL 门面
# （Rakuish::DSL::Script，1.5.1），脚本里可直接用 pwd() / read() /
# open-data() 等短命令；与脚本自身声明同名的短命令会被剔除。
our sub command(Str $file, *@args --> List) is export {
    [$*EXECUTABLE, '-I' ~ lib-dir(), '-M', 'Rakuish::DSL::Script', $file, |@args]
}

# 1.5.1：脚本顶层声明名 —— 与 DSL 导出撞名时由 Rakuish::DSL 的 EXPORT 剔除，
# 脚本自己的 `sub cat` 优先，其余短命令照旧。多给名字无妨：EXPORT 只剔除它
# 真有的符号。sub / class / role / grammar / module 都算（短命令里既有 sub，
# 也有 HTML / JSON 这类包装类型）。
# 只认行首声明：缩进声明在块内，与 mainline 的导入不冲突。
our sub dsl-skip(Str $file --> Str) is export {
    my IO::Path $p = IO::Path.new($file);
    return '' unless $p.e && $p.f;
    my Str $src = (try { $p.slurp }) // '';
    my %names;
    for $src.lines -> $line {
        next unless $line ~~ /^ \h*
            ['my'|'our'|'multi'|'proto'|'only'|'augment']* \h*
            ['sub'|'class'|'role'|'grammar'|'module'|'package'] \h+
            $<name>=[\w+ ['-' \w+]*]/;
        %names{~$<name>} = True;
    }
    %names.keys.sort.join(',')
}

# 子进程环境：没有撞名时不传 :env，保持默认（完全继承父进程）。
my sub env-args(Str $file --> Hash) {
    my Str $skip = dsl-skip($file);
    return %() unless $skip.chars;
    my %env = %*ENV;
    %env<RAKUISH_DSL_SKIP> = $skip;
    { env => %env }
}

# 执行前的静态检查（不装载 Session）。返回 (ok, 消息)。
#   · 文件不存在 → 直接拒绝
#   · 未闭合结构 → 拒绝静默不执行（与 REPL 的续行判据同一个 is-incomplete）
our sub precheck(Str $file --> List) is export {
    my IO::Path $p = IO::Path.new($file);
    my Str $shown = $p.Str.subst(:g, '\\', '/');
    return (False, "找不到脚本 {$shown}") unless $p.e;
    return (False, "不是脚本文件: {$shown}") unless $p.f;
    my Str $src = (try { $p.slurp }) // '';
    return (False, "脚本 {$shown} 存在未闭合结构，拒绝静默不执行")
        if is-incomplete($src);
    (True, '')
}

# 前台执行：stdin / stdout / stderr 原样继承（脚本里 prompt / say / 进度条
# 都按终端语义工作），返回退出码。注意 Rakudo 的 run 只认**句柄**：
# `:out` 为 True 是捕获成管道，不是继承 —— 实测传 $*OUT / $*ERR 才透传。
our sub exec-inherit(Str $file, *@args, :$cwd --> Int) is export {
    my %cwd = $cwd.defined ?? (cwd => $cwd,) !! ();
    my $p = run(|command($file, |@args),
                :in($*IN), :out($*OUT), :err($*ERR), |env-args($file), |%cwd);
    $p.exitcode;
}

# 捕获执行：REPL 的 run 命令用。stdout / stderr 收成 Result，供会话渲染；
# 两个管道同时开始收，避免其中一个写满缓冲区后互相等待。
our sub capture(Str $file, *@args, :$cwd --> Result) is export {
    my %cwd = $cwd.defined ?? (cwd => $cwd,) !! ();
    my $p = run(|command($file, |@args), :out, :err, |env-args($file), |%cwd);
    my $out = start $p.out.slurp(:close);
    my $err = start $p.err.slurp(:close);
    my Str $o = (await $out) // '';
    my Str $e = (await $err) // '';
    my Int $code = $p.exitcode;
    Result.new(:ok($code == 0), :code($code), :op<run>,
               :value($file), :out($o), :err($e));
}
