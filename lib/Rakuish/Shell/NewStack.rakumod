unit module Rakuish::Shell::NewStack;

# ══════════════════════════════════════════════════════════════
# v0.2 新栈的「延迟加载壳」
# ══════════════════════════════════════════════════════════════
# 为什么需要这一层：
#   1. 新栈（Parser → AST → Executor → Builtin）里的 Builtin 模块是
#      `is export` 一大堆符号的，若在 Rakuish::Shell::Exec 里静态 use，
#      导出的 run()/parse() 会压到旧栈包上，把 legacy 路径搞坏（实测 7 个测试转红）。
#   2. 在 `unit module` 里裸写 `require Rakuish::Executor` 会按当前包前缀解析，
#      变成 Rakuish::Shell::Exec::Rakuish::Executor，永远加载不到。
#   3. 静态写类名 `Rakuish::Executor.new` 需要编译期符号，运行时 require 拿不到。
#
# 所以：把「静态 use」集中放在本模块，Exec 侧只在显式开关下 require 本模块，
#       再通过包对象取 &run-line 调用（$pkg::run-line(...)），旧栈零污染。
# ══════════════════════════════════════════════════════════════

use Rakuish::Executor;
use Rakuish::Builtin::Core;
use Rakuish::Builtin::Objects;
use Rakuish::Parser;
use Rakuish::Slow;

my $EXECUTOR;

# 常驻 Executor：内建注册一次，之后复用（避免每条命令重建）
our sub executor(--> Rakuish::Executor::Executor) is export {
    unless $EXECUTOR.defined {
        my $ex = Rakuish::Executor::Executor.new;
        for Rakuish::Builtin::Core::core-builtins().values -> $b { $ex.register($b) }
        for Rakuish::Builtin::Objects::object-builtins().values -> $b { $ex.register($b) }
        $EXECUTOR = $ex;
    }
    $EXECUTOR;
}

# ── alias 展开（设计文档 §4.5）───────────────────────────────────
#
# 为什么要自己做：`alias ll=ls` 只是往 executor.alias 里塞了个键，**没有任何
# 地方消费它** —— 敲 `ll` 会一路走到 external 分支变成 command not found 127。
# 这里在执行前做一次词法级展开，规则贴近 bash：
#   · 只展开**命令首词**（行首，或 `|` / `;` / `&&` / `||` 之后）；
#   · 引号内的内容不参与切分，所以 `echo "a | b"` 不会被误拆；
#   · 只展开一层（不做递归），避免 `alias a=b` + `alias b=a` 转圈。
my sub command-starts(Str $line --> List) {
    my @starts = 0;
    my Str $q = q{};
    my Int $i = 0;
    my Int $n = $line.chars;
    while $i < $n {
        my Str $c = $line.substr($i, 1);
        if $q ne q{} {
            $q = q{} if $c eq $q;
        }
        elsif $c eq '"' || $c eq "'" {
            $q = $c;
        }
        elsif $c eq '|' || $c eq ';' {
            # `||` 与 `|` 都算分隔；下一个非空白字符就是新命令首词
            my Int $j = $i + 1;
            $j++ if $c eq '|' && $j < $n && $line.substr($j, 1) eq '|';
            $j++ while $j < $n && $line.substr($j, 1) ~~ /\s/;
            @starts.push: $j if $j < $n;
            $i = $j;
            next;
        }
        elsif $c eq '&' && $i + 1 < $n && $line.substr($i + 1, 1) eq '&' {
            my Int $j = $i + 2;
            $j++ while $j < $n && $line.substr($j, 1) ~~ /\s/;
            @starts.push: $j if $j < $n;
            $i = $j;
            next;
        }
        $i++;
    }
    @starts.List;
}

my sub expand-aliases(Str $line, %alias --> Str) {
    return $line unless %alias.elems;
    my Str $out = $line;
    # 从右往左替换，保证前面算好的下标不被后续改动带偏
    for command-starts($line).reverse -> $pos {
        my $rest = $out.substr($pos);
        my $m = $rest ~~ /^ (<[\w\-\d]>+)/;
        next unless $m;
        my Str $word = $m[0].Str;
        next unless %alias{$word}:exists;
        my Str $repl = %alias{$word}.Str;
        $out = $out.substr(0, $pos) ~ $repl ~ $out.substr($pos + $word.chars);
    }
    $out;
}

# 一行 shell 文本 → 解析 → 执行 → SlowResult（与旧栈 run-shell-line 同形）
our sub run-line(Str $line, Bool :$capture = False --> SlowResult) is export {
    my $trimmed = $line.trim;
    return SlowResult.new(:code(0), :found(True), :passed($capture)) if $trimmed eq q{};

    my $ex = executor();
    my Str $src = expand-aliases($trimmed, $ex.alias);
    my $r = try {
        my $cl = Rakuish::Parser::parse-ast($src);
        $ex.capture-mode($capture);
        $ex.run($cl);
    };

    unless $r.defined {
        my $e = $!;
        $! = Nil;
        # exit：不是错误，是宿主该照办的控制流
        if $e ~~ X::Rakuish::Control::Exit {
            my Str $out = $ex.out-buffer;
            my Str $err = $ex.err-buffer;
            $ex.capture-mode(False);
            return SlowResult.new(:code($e.code.Int), :found(True), :passed($capture),
                :out($capture ?? $out !! q{}), :stdout($out), :stderr($err));
        }
        # 其余解析/执行异常：按 shell 语义报错，不吞细节
        my Str $msg = $e.defined ?? $e.message !! 'unknown error';
        my Str $out-buf = $ex.out-buffer;
        my Str $err-buf = $ex.err-buffer;
        $ex.capture-mode(False);
        return SlowResult.new(:code(2), :passed(False),
            :stderr($err-buf ~ "rakuish(new): {$msg}\n"),
            :stdout($out-buf),
            :out($capture ?? ($out-buf ~ "rakuish(new): {$msg}\n") !! q{}));
    }

    my Int $code = $r.exit-code.Int;
    my Str $out = $ex.out-buffer;
    my Str $err = $ex.err-buffer;
    $ex.capture-mode(False);
    SlowResult.new(
        :code($code),
        :found(True),
        :passed($capture),
        :out($capture ?? $out !! q{}),
        :stdout($out),
        :stderr($err),
    );
}
