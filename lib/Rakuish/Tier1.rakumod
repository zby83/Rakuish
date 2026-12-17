unit module Rakuish::Tier1;

# Rakuish::Tier1 —— `-e '<简单表达式>'` 的 Tier 1 快路径（1.35.0 / M6）。
#
# 目标（DESIGN §13 M6）：Tier 1 路径模块数 ≤ 12、冷启更快。`-e` 日常用法是
# 一行 Raku 表达式；这条路径只加载本模块 + Rakuish::Audit + Rakuish::Startup
# （3 个本地模块），不碰 CLI / Session / Parse / Render / Shell / Kernel。
#
# 边界（保证行为与完整 CLI 路径一致）：
#   · 只接非交互（stdin/stdout 都不是 tty）的单行、无分号、非声明/use 开头的
#     源码；交互终端（颜色/控制台码页）或文件里出现声明/分号/换行 → 返回 Nil，
#     由 bin/rakuish 落回完整 Rakuish::CLI / Session（字节级行为原样保留）。
#   · 编译错误同样落回完整路径：这样 `ls` / `set ...` / `! ...` 这些 Rakuish
#     命令语义、以及错误提示格式都由 Session 给出（编译失败无副作用，重跑安全）。
#   · 运行期错误由本模块按 Session 的同一文案形状输出（错误: 运行错误: ...）。
#   · 输出捕获、Out[1] = 值、Hash 的 k=v 列表、Str 原样、Bool::True 不追加
#     Out 行等与 CLI -e 的渲染规则一致；审计记录与 Kernel 同字段（t/40）。

use Rakuish::Audit;
use Rakuish::Startup;

my class Cap {
    has Str $.text is rw = '';
    method print(*@x) { $!text ~= @x.map(*.Str).join; True }
    method say(*@x)   { $!text ~= @x.map(*.Str).join ~ "\n"; True }
    method put(*@x)   { $!text ~= @x.map(*.Str).join("\n") ~ "\n"; True }
    method flush()    { Nil }
    method nl-out()   { "\n" }
    method t(--> Bool) { False }
}

my sub simple-src(Str $src --> Bool) {
    my Str $t = $src.trim;
    return False unless $t.chars;
    return False if $src.contains("\n") || $src.contains(';');
    # 声明 / use / 模块级语句走完整 Session（纯声明不渲染、声明记录等语义）。
    return False if $t ~~ /^ [ [ my | our | multi | proto | unit ] \s+ ]?
                            [ sub | class | role | grammar | module | package
                            | enum | subset | constant | use | need ] <|w>/;
    True;
}

my sub fmt($v --> Str) {
    my Str $s = '';
    try { $s = $v.gist; CATCH { default { Nil } } };
    $s = (try { $v.Str }) // '' unless $s.chars;
    $s;
}

my sub error-kind($ex --> Str) {
    my Str $name = $ex.^name;
    return '编译错误'
        if ((try { $ex ~~ X::Comp }) // False)
           || $name ~~ /^ 'X::' [ 'Comp' | 'Syntax' | 'Undeclared'
                                | 'Obsolete' | 'Redeclaration'
                                | 'Declaration' | 'Attribute' ] /;
    '运行错误';
}

my sub record-audit(Str $src, Bool $ok, Int $code, Instant $t0 --> Nil) {
    my Str $p = (%*ENV<RAKUISH_AUDIT> // '').Str;
    unless $p.chars {
        my $home = try { $*HOME };
        if $home.defined {
            my $d = $home.add('.rakuish');
            try { $d.mkdir unless $d.e };
            $p = $d.add('audit.jsonl').Str;
        }
    }
    my Bool $enabled = !(%*ENV<RAKUISH_NO_AUDIT> // '').Str.chars;
    my $audit = Rakuish::Audit.new(:path($p), :default-origin<human>, :$enabled);
    my Blob $bytes = $src.encode('utf-8');
    try {
        $audit.record(%(
            origin        => 'human',
            kind          => 'source',
            action        => 'source',
            session       => 'local',
            policy        => 'local',
            root          => '',
            ok            => $ok,
            code          => $code,
            'elapsed-ms'  => ((now - $t0) * 1000).Int,
            'source-hash' => fingerprint-buf($bytes),
            'source-bytes' => $bytes.elems,
        ));
    };
    Nil;
}

#| 处理 `-e <src>`。返回退出码（0/1）；返回 Nil 表示「请落回完整 CLI 路径」。
our sub run-e(Str $src --> Any) {
    # stdout 是终端时（颜色 / Windows 控制台码页 / 交互输出）走完整路径，状态与旧行为
    # 完全一致；stdin 是否终端不影响纯表达式求值（只有 stdout 决定样式）。
    return Nil if (try { $*OUT.t });
    return Nil unless simple-src($src);

    startup-mark('cli.enter');
    startup-mark('session.minimal');

    my $cap = Cap.new;
    my $t0 = now;
    my Bool $ok = True;
    my Bool $is-compile = False;
    my Str $emsg = '';
    my $value;
    {
        CATCH { default {
                $ok = False;
                my $ex = $_;
                $is-compile = error-kind($ex) eq '编译错误';
                my Str $m = '';
                try { $m = ~($ex.message // '') };
                $m = (try { ~$ex.gist }) // $ex.^name unless $m.chars;
                $emsg = $m;
            } }
        temp $*OUT = $cap;
        $value = EVAL $src;
    }

    # 编译错误：无副作用，交给完整 CLI（`ls` / `!` / 会话命令 / 错误格式原样）。
    return Nil if !$ok && $is-compile && !$cap.text.chars;

    startup-mark('cli.e-execute');

    if !$ok {
        my Str $out = $cap.text;
        my Str $text = $out.chars ?? $out.chomp ~ "\n" !! '';
        $text ~= '错误: 运行错误: ' ~ $emsg.trim ~ '（第 1 格第 1 行）';
        say $text;
        startup-mark('cli.e-render');
        record-audit($src, False, 1, $t0);
        return 1;
    }

    # Bool::True（例如 say / print 的返回值）：只吐捕获的输出，不追加 Out 行。
    if $value ~~ Bool && $value {
        print $cap.text if $cap.text.chars;
        startup-mark('cli.e-render');
        record-audit($src, True, 0, $t0);
        return 0;
    }

    my Str $text = $cap.text.chars ?? $cap.text.chomp !! '';
    my Bool $vdef = (try { $value.defined }) // False;
    my Str $extra = '';
    if $value.WHAT === Junction {
        $extra = 'Out[1] = ' ~ $value.raku;
    }
    elsif $vdef {
        given $value {
            when Str { $extra = $value }
            when Hash {
                $extra = $value.keys.sort({ .Str }).map({
                    $_.Str ~ '=' ~ $value{$_}.Str
                }).join("\n");
            }
            when Positional {
                if $value.elems && $value.all ~~ Str {
                    $extra = $value.join("\n");
                }
                else {
                    $extra = 'Out[1] = ' ~ fmt($value);
                }
            }
            default { $extra = 'Out[1] = ' ~ fmt($value); }
        }
    }
    else {
        my Str $name = $value.^name;
        my Str $g = ($name eq 'Any' || $name eq 'Nil') ?? 'Nil' !! '(' ~ $name ~ ')';
        $extra = 'Out[1] = ' ~ $g;
    }
    $text ~= "\n" if $text.chars && $extra.chars;
    $text ~= $extra if $extra.chars;
    say $text if $text.chars;

    startup-mark('cli.e-render');
    record-audit($src, True, 0, $t0);
    0;
}
