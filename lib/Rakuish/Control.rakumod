unit module Rakuish::Control;

# ── 控制流异常 + 语法/不支持构造异常（设计文档 §5.6、§7.1）──────────
#
# 退出码约定（脚本模式同样遵守）：
#   0   成功
#   1   命令执行失败（外部程序非 0）
#   2   语法错误 / 不支持构造
#   126 找到但不可执行
#   127 命令未找到

our constant EXIT-OK         is export = 0;
our constant EXIT-FAIL       is export = 1;
our constant EXIT-SYNTAX     is export = 2;
our constant EXIT-NOEXEC     is export = 126;
our constant EXIT-NOTFOUND   is export = 127;

class X::Rakuish::Control::Exit is Exception {
    has Int $.code = 0;
    method message(--> Str) { "exit {$!code}" }
}

class X::Rakuish::Control::Return is Exception {
    has Any $.value;
    method message(--> Str) { 'return' }
}

class X::Rakuish::Syntax is Exception {
    has Str $.source = '';
    has Int $.line = 1;
    has Int $.col = 1;
    has Str $.reason = 'syntax error';

    method message(--> Str) {
        my Int $c = $!col > 0 ?? $!col !! 1;
        my Str $caret = (' ' x ($c - 1)) ~ '^';
        my Str $head = "rakuish: syntax error at line {$!line}, col {$c}: {$!reason}";
        return $head unless $!source.chars;
        $head ~ "\n  " ~ $!source ~ "\n  " ~ $caret
    }
}

class X::Rakuish::Unsupported is Exception {
    has Str $.source = '';
    has Int $.line = 1;
    has Int $.col = 1;
    has Str $.construct = '';
    has Str $.hint = '';

    method message(--> Str) {
        my Int $c = $!col > 0 ?? $!col !! 1;
        my Str $caret = (' ' x ($c - 1)) ~ '^';
        my Str $head = "rakuish: unsupported construct at line {$!line}, col {$c}: {$!construct} is not supported";
        $head ~= "（{$!hint}）" if $!hint.chars;
        return $head unless $!source.chars;
        $head ~ "\n  " ~ $!source ~ "\n  " ~ $caret
    }
}

class X::Rakuish::VarUndefined is Exception {
    has Str $.name = '';
    has Int $.line = 1;
    has Int $.col = 1;

    method message(--> Str) {
        "rakuish: undefined variable {$!name} at line {$!line}, col {$!col}（裸词位置不做 bash 式静默为空）"
    }
}
