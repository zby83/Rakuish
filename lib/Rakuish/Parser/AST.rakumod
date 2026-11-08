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

# ── 特殊参数（设计文档 §4.4）─────────────────────────────────────
# `$?` / `$$` / `$0` 不是普通变量，值来自 shell 自身状态：
#   $? 上一条命令的退出码   $$ 本 shell 的 pid    $0  shell 名（rakuish）
# 取值靠 %specials（%vars 里塞进去会污染用户的 export 命名空间）。
class SpecialPart does WordPart is export {
    has Str $.tag = '';       # status|pid|name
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
# 按名字取环境变量值（键名在 Windows 上大小写不敏感）；不存在返回 Nil
our sub env-value(%env, Str $name) is export {
    return Nil unless $name.defined && $name.chars;
    for %env.kv -> $k, $val {
        return ((defined $val) ?? $val.Str !! '') if $k.Str.uc eq $name.uc;
    }
    Nil;
}

our sub resolve-word(Word $w, %vars, %env, %specials = %(), Bool :$strict = True --> Str) is export {
    my Str $out = '';
    for $w.parts -> $p {
        if $p.isa(LiteralPart) { $out ~= $p.text; next }
        if $p.isa(GlobPart)   { $out ~= $p.pattern; next }
        if $p.isa(SpecialPart) {
            # 缺省值按「没有上一条命令」处理：$? 给 0、$$ 给当前进程、$0 给 rakuish
            my Str $tag = $p.tag;
            my $val = %specials{$tag};
            $out ~= $val.defined ?? $val.Str !! ($tag eq 'pid' ?? $*PID.Str !! ($tag eq 'name' ?? 'rakuish' !! '0'));
            next;
        }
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
        else {
            # `export A=1` 之后 `$A` 要能读到（SPEC S-210）：
            # 会话变量命中优先，未命中再回退环境变量。没有这一步，
            # 用户 export 完再 `$A` 会得到「未定义变量」报错，与 README 说法矛盾。
            my $ev = env-value(%env, $p.name);
            if $ev.defined { $v = $ev; $found = True }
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
    # `~` / `~/x` → home（SPEC S-209）。放在 resolve-word 而不是 Executor：
    # 内建（echo/cd/ls…）走的是 resolve 快路径，不经 expand-args，
    # 只在 Executor 侧做会让 `! echo ~` 与 `! ls ~` 行为不一致。
    if !$w.quoted && $w.is-bare && $out.chars && $out.starts-with('~')
       && ($out eq '~' || $out.starts-with('~/') || $out.starts-with('~\\')) {
        my $home = $*HOME;
        if $home.defined && $home.Str.chars {
            if $out eq '~' {
                $out = $home.Str;
            } else {
                # `~/x` 的第二个字符是 `/`；在 Win32 上要换成 `\`，
                # 否则会拼出 `C:\Users\Admin/x` 这种混用分隔符（能跑但难看）。
                # AST 层不引 Platform（保持纯函数），按 home 自身风格判断分隔符。
                my Str $sep = $home.Str.contains('\\') ?? '\\' !! '/';
                $out = $home.Str ~ $sep ~ $out.substr(2);
            }
        }
    }
    $out;
}

# 该 word 是否需要在调用前自行展开（opaque 的块参数不展开）
our sub expandable(Word $w --> Bool) is export { !$w.opaque }
