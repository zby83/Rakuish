unit module Rakuish::Precache;

# Rakuish × Precache 语义 profile 适配层（Precache `profiles.tier1-eval` 的 adapter）。
#
# 仅在 Precache profile worker 编译期被 `use`（bootstrap 绑定），之后每个请求直接调用
# 已绑定的 Rakuish::Tier1::run-e；不走每次 EVAL 里的 require/use。
# 语义自足：自己捕获 $*OUT/$*ERR，返回结构化结果：
#   %( fallback => False, exit => 0|1, out => Str, err => Str )
#   %( fallback => True, reason => Str )
# 不接的输入（Tier1 返回 Nil）/ tty 客户端一律回退直跑，保持与 bin/rakuish -e 一致。

use Rakuish::Tier1;

my class Capture {
    has Str $!text = '';
    method text(--> Str:D) { $!text }
    method print(*@a) { $!text ~= @a.map(*.Str).join; True }
    method put(*@a)   { $!text ~= @a.map(*.Str).join("\n") ~ "\n"; True }
    method say(*@a)   { $!text ~= @a.map(*.Str).join ~ "\n"; True }
    method flush(--> Bool:D) { True }
    method t(--> Bool:D) { False }
    method nl-out(--> Str:D) { "\n" }
}

our sub exec-profile(%req --> Hash) is export {
    # 与 Tier1::run-e 的 tty 守卫一致：真实终端下直跑完整 CLI（颜色/分页等语义）
    return %( fallback => True, reason => 'tty_fallback' )
        if (%req<client_tty> // False);
    my Str $code = (%req<binds><code> // '').Str;
    # 进程级退出（exit/quit）在直跑里只结束那个短命进程；常驻 worker 里执行会杀死
    # worker 进程，因此保守回退直跑（含字符串里出现该词的极端情况，正确优先）。
    return %( fallback => True, reason => 'process_exit_fallback' )
        if $code ~~ / <|w> [ exit | quit ] <|w> /;
    my $out = Capture.new;
    my $err = Capture.new;
    my $rc;
    {
        temp $*OUT = $out;
        temp $*ERR = $err;
        try {
            $rc = Rakuish::Tier1::run-e($code);
            CATCH { default { return %( fallback => True, reason => 'adapter_exception' ) } }
        }
    }
    return %( fallback => True, reason => 'tier1_unsupported' ) unless $rc.defined;
    %( fallback => False, exit => $rc.Int, out => $out.text, err => $err.text );
}
