unit module Rakuish::Parser::AST;

use Rakuish::Control;

# ── AST（设计文档 §5.3）──────────────────────────────────────────────
# 硬性要求：位置信息贯穿每个节点；解析是纯函数；不做部分执行。

role Node is export {
    has Int $.line = 1;
    has Int $.col  = 1;
}

role WordPart is export { }

class LiteralPart does WordPart is export {
    has Str $.text = '';
}

class VarPart does WordPart is export {
    has Str  $.name = '';
    has Str  $.env-key;
    # 双引号内未定义变量 → 空串；裸词位置 → 报错退出码 2（§4.2）
    has Bool $.tolerant = False;
}

class GlobPart does WordPart is export {
    has Str $.pattern = '';
}

class Word does Node is export {
    has List $.parts  = ();
    has Bool $.quoted = False;   # 任一段处于引号上下文
    has Bool $.opaque = False;   # 花括号组：整段字面量，不切词、不重定向

    method literal(--> Str) {
        $!parts.map({ $_.isa(LiteralPart) ?? .text !! '' }).join;
    }

    method var-parts(--> List) {
        $!parts.grep({ $_.isa(VarPart) }).List;
    }

    method is-bare(--> Bool) {
        $!parts.elems == 1 && $!parts[0].isa(LiteralPart);
    }
}

class RedirectSpec does Node is export {
    has Str  $.type = 'out';     # out|append|in|err|both|err-append
    has Word $.target;
}

class SimpleCommand does Node is export {
    has List $.words = ();
    has Hash $.redirects = {};   # in|out|append|err|both|err-append => RedirectSpec

    method argv0(--> Word) { $!words.elems ?? $!words[0] !! Word.new; }
}

class Pipeline does Node is export {
    has List $.commands = ();
}

class CommandLine does Node is export {
    has List $.pipelines  = ();
    has List $.connectors = ();   # 与 pipelines 等长：semi|and|or|end

    method connector(--> Str) { $!connectors.elems ?? $!connectors.tail.Str !! 'end' }
}

# ── 展开：Word → Str ────────────────────────────────────────────────
#
# %vars 是 REPL 会话变量快照（name => value），%env 是环境变量。
# 环境变量键名大小写不敏感（Windows 上键是 'Path' 而非 'PATH'）。
our sub resolve-word(Word $w, %vars, %env, Bool :$strict = True --> Str) is export {
    my Str $out = '';
    for $w.parts -> $p {
        if $p.isa(LiteralPart) { $out ~= $p.text; next }
        if $p.isa(GlobPart)   { $out ~= $p.pattern; next }
        next unless $p.isa(VarPart);

        my Str $v = '';
        my Bool $found = False;

        if defined $p.env-key {
            my Str $key = $p.env-key;
            for %env.kv -> $k, $val {
                if $k.Str.uc eq $key.uc {
                    $v = (defined $val) ?? $val.Str !! '';
                    $found = True;
                    last;
                }
            }
        }
        elsif %vars{$p.name}:exists {
            my $val = %vars{$p.name};
            $v = (defined $val) ?? $val.Str !! '';
            $found = True;
        }

        if !$found {
            if $p.tolerant { next }
            if $strict {
                # 注意：必须给 (defined …) 加括号，否则 ?? !! 的优先级会把
                # defined 当成条件的一部分，$disp 变成 Bool 直接赋值报错。
                my Str $disp = (defined $p.env-key)
                    ?? ('$ENV{' ~ $p.env-key ~ '}')
                    !! ('$' ~ $p.name);
                X::Rakuish::VarUndefined.new(:name($disp), :line($w.line), :col($w.col)).throw;
            }
            next;
        }
        $out ~= $v;
    }
    $out;
}

# 该 word 是否需要在调用前自行展开（opaque 的块参数不展开）
our sub expandable(Word $w --> Bool) is export { !$w.opaque }
