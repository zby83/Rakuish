# Rakuish::Debug::Grammar::Runner —— grammar / regex 调试的子进程执行器
# （1.17.0 / ADR-0082）
#
# 只做进程编排：spawn、stdout/stderr 中继、写 stdin、超时与 kill。
# 不解释任何调试语义 —— gprof / gdebug / rxdebug 各自在
# Rakuish::REPL::Session::GrammarDebug 里决定怎么用。
#
# 约束（来自 docs/DESIGN-DEBUGGER.md §11）：
#   · 全部跑在**独立子进程**里，父进程的求值引擎不参与；
#   · stdout / stderr 都是纯文本，不经 Rakuish::Display、不进 Out[n]；
#   · 父进程退出前必须收掉子进程（调用方用 LEAVE 调 stop）。
#
# 实测踩坑（Rakudo 2026.11 / Windows）：
#   · Proc::Async 的 :cwd 被忽略，子进程仍用父进程 cwd —— 需要切目录时由
#     Rakuish::Debug::Grammar::Chdir（-M 预载）在脚本 mainline 之前 chdir；
#   · Proc::Async 的 :env 同样不生效，故本类通过临时改 %*ENV 注入变量，
#     spawn 之后立刻删掉（子进程已在 spawn 时拿到环境快照）。
unit class Rakuish::Debug::Grammar::Runner;

has Str  $.exe = $*EXECUTABLE.Str;
has      @.args;
has Str  $.cwd;
has Real $.timeout;
has      %.env;
has      &.on-output is rw;

# 子进程输出（有上限，避免 gdebug 的大段 trace 撑爆内存）。
has Str $.output is rw = '';
has Int $.exit-code is rw = -1;
has Bool $.finished is rw = False;

my constant CAPTURE-LIMIT = 4 * 1024 * 1024;

has $!proc;
has $!code-promise;

method start(--> Nil) {
    my Str @keys = %!env.keys;
    for @keys -> $k { %*ENV{$k} = %!env{$k} }
    LEAVE { for @keys -> $k { %*ENV{$k}:delete } }

    $!proc = Proc::Async.new($!exe, |@!args, :w);
    $!proc.stdout.tap(-> $chunk { self!emit($chunk) });
    $!proc.stderr.tap(-> $chunk { self!emit($chunk) });
    $!code-promise = $!proc.start.then({
        $!exit-code = .status == Kept ?? .result.exitcode.Int !! -1;
        $!finished = True;
        $!exit-code;
    });
    Nil;
}

method write-line(Str $line --> Nil) {
    return unless $!proc.defined && !$!finished;
    # 同一 anyof 让「子进程已经退出、写 stdin 失败」不会留下未处理的 Promise。
    try { Promise.anyof($!proc.print($line ~ "\n"), Promise.in(0)).then({ Nil }) };
    Nil;
}

method close-stdin(--> Nil) {
    return unless $!proc.defined;
    try { $!proc.close-stdin };
    Nil;
}

# 非交互路径：写完 @input 就关 stdin，等子进程退出。
# 给了 timeout（秒）时最多等这么久，之后 kill 并把退出码记为 -1。
method run(:@input, :$timeout is copy --> Int) {
    self.start;
    for (@input // ()) -> $l { self.write-line($l.Str) }
    self.close-stdin;

    my $t = $timeout // $!timeout;
    if $t.defined && $t > 0 {
        await Promise.anyof($!code-promise, Promise.in($t.Real));
        self.stop unless $!finished;
    }
    self!settle;
    $!exit-code;
}

# 交互路径用：等子进程结束（最多 $seconds 秒，默认 10），超时则 kill。
method wait(Real :$seconds = 10 --> Int) {
    self!settle(:$seconds);
    $!exit-code;
}

method stop(--> Nil) {
    return unless $!proc.defined;
    return if $!finished;
    try { $!proc.kill };
    self!settle(:seconds(2));
    Nil;
}

method !settle(Real :$seconds --> Nil) {
    return unless $!code-promise.defined;
    if $!finished {
        try { await $!code-promise };
        return;
    }
    try { await Promise.anyof($!code-promise, Promise.in($seconds)) };
    Nil;
}

method !emit($chunk --> Nil) {
    my Str $s = $chunk.Str;
    $!output ~= $s if $!output.chars < CAPTURE-LIMIT;
    my $cb = &!on-output;
    $cb($s) if $cb.defined;
    Nil;
}
