unit module Rakuish::Engine::Redirect;

# ══════════════════════════════════════════════════════════════════
# 重定向翻译（设计文档 §6.3 / SPEC 第 5 章）
# ══════════════════════════════════════════════════════════════════
#
# 职责只有一件：把 AST 里的 `redirects` 翻译成 Platform 认识的 IoSpec，
# 以及把内建返回的 value 落到重定向目标。**不 spawn、不解析、不打印。**
#
# 参数里的 `$ex` 是 Engine::Executor 实例（鸭子类型）：
# 需要它的 resolve(Word) 把目标词展开成字符串。

use Rakuish::Platform;
use Rakuish::Parser::AST;

our sub has-stdout-redirect(SimpleCommand $sc --> Bool) is export {
    my %r = $sc.redirects;
    so ((%r<out>:exists) || (%r<append>:exists)
        || (%r<both>:exists) || (%r<both-append>:exists));
}

# 内建输出落到重定向目标：List → 逐行文本；单值 → 一行（SPEC R-101/R-102）
our sub write-redirect($ex, SimpleCommand $sc, $value) is export {
    my %r = $sc.redirects;
    my $spec = %r<both>:exists ?? %r<both>
            !! (%r<both-append>:exists ?? %r<both-append>
            !! (%r<out>:exists ?? %r<out>
            !! (%r<append>:exists ?? %r<append> !! Nil)));
    return unless $spec.defined;

    my Str $target = $ex.resolve($spec.target);
    my Bool $append = $spec.type eq 'append';
    $append = True if %r<both-append>:exists;

    my $w = try { $target.IO.spurt(value-text($value), :append($append)) };
    $ex.note("rakuish: 重定向写入失败 {$target}: {$!.message}") unless $w.defined;
    Nil;
}

# 值 → 文本（对象流序列化的唯一规则，SPEC P-103）
our sub value-text($value --> Str) is export {
    return '' unless $value.defined;
    return $value.map({ .Str }).join("\n") ~ "\n" if $value ~~ Positional;
    $value.Str ~ "\n";
}

# 值 → **给人看**的文本。与 value-text 只差一处：Path 给名字，不给全路径。
#   · 序列化（管道喂给外部程序 / 重定向写文件）必须全路径 —— 下游还要拿它干活，
#     所以 value-text 保持 `.Str`；
#   · 终端显示只给名字 —— 一屏绝对路径把同一个目录前缀重复 N 遍，没信息量。
# 要看全路径：`.Str` / `.absolute`。
our sub display-text($value --> Str) is export {
    return '' unless $value.defined;
    return $value.map({ display-text($_) }).join("\n") if $value ~~ Positional;
    return $value.basename if $value.^name eq 'Rakuish::Platform::Path';
    $value.Str;
}

# 外部程序用的 IoSpec 三件套（SPEC R-103..R-106）
our sub build-io($ex, SimpleCommand $sc --> Hash) is export {
    my %r = $sc.redirects;
    my %io;

    if %r<in>:exists {
        my $target = $ex.resolve(%r<in>.target);
        %io<in> = IoSpec.read(Path.new(str => $target));
    } else {
        %io<in> = IoSpec.inherit;
    }

    # &> 优先：同一句柄 dup 到两个 fd（R-106）
    my Bool $has-both = (%r<both>:exists) || (%r<both-append>:exists);
    if $has-both {
        my $spec = %r<both>:exists ?? %r<both> !! %r<both-append>;
        my Str $target = $ex.resolve($spec.target);
        my $o = $spec.type eq 'append' ?? IoSpec.append(Path.new(str => $target))
                                        !! IoSpec.write(Path.new(str => $target));
        %io<out> = $o;
        %io<err> = IoSpec.dup-out();
    } else {
        # ⚠ RedirectSpec 的 key 由 Lexer 决定：out / append / err / err-append / both / both-append
        my $out-spec = %r<out>:exists ?? %r<out> !! (%r<append>:exists ?? %r<append> !! Nil);
        if $out-spec.defined {
            %io<out> = $out-spec.type eq 'append'
                ?? IoSpec.append(Path.new(str => $ex.resolve($out-spec.target)))
                !! IoSpec.write(Path.new(str => $ex.resolve($out-spec.target)));
        } else {
            %io<out> = IoSpec.inherit;
        }
        my $err-spec = %r<err>:exists ?? %r<err> !! (%r<err-append>:exists ?? %r<err-append> !! Nil);
        if $err-spec.defined {
            %io<err> = $err-spec.type eq 'err-append'
                ?? IoSpec.append(Path.new(str => $ex.resolve($err-spec.target)))
                !! IoSpec.write(Path.new(str => $ex.resolve($err-spec.target)));
        } else {
            %io<err> = IoSpec.inherit;
        }
    }
    %io;
}
