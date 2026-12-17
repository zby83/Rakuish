# `rak` 模块后端（1.25.0 / ADR-0090）。
#
# zef:lizmat 的 `rak` 是 App::Rak 的搜索内核（纯 Raku，无外部可执行文件），
# 与本项目内置引擎的语义最接近：`path => (line => text)` 的结果形状正好能
# 直接映射成 `seek` 的行记录。
#
# 载入方式是**运行时**的：`Rakuish::Search` 只用 `require` 加载本模块，
# 而本模块不在编译期 `use rak` —— 否则没装 rak 的机器连 Rakuish 都装不上。
# `rak` 的导出子程序只能通过一次 `EVAL 'use rak; …'` 拿到，结果缓存复用。
#
# 能力边界：只承担**内容搜索**（与 rg 后端一致）；纯文件名 / 扩展名 / 路径
# 查询由内置引擎处理，`supports` 直接返回 False 让门面回落。
use Rakuish::Search;
use Rakuish::Search::Backend;

unit class Rakuish::Search::Rak does Rakuish::Search::Backend;

my Bool $TRIED = False;
my Mu $RAK-FN = Nil;

# 取 `rak` 子程序的包装：`(pattern, args-hash) -> Rak 对象`。
sub rak-fn(--> Mu) {
    unless $TRIED {
        $TRIED = True;
        $RAK-FN = (try {
                quietly {
                    EVAL 'use rak; sub (&pattern, *%args) { rak(&pattern, |%args) }';
                }
            }) // Nil;
    }
    $RAK-FN;
}

method name(--> Str) { 'rak' }

method available(--> Bool) { rak-fn().defined }

method supports(%spec --> Bool) { normalize-spec(%spec)<text>.chars > 0 }

# 内容模式：字面量先转义；整词用 `«»` 边界（`:s` 下不能加空格）。
method !content-regex(%s --> Any) {
    my Str $src = %s<text-regex> ?? %s<text> !! regex-escape(%s<text>);
    $src = '«' ~ $src ~ '»' if %s<word>;
    compile-regex($src, :ignore-case(%s<ignore-case>));
}

# 文件 / 路径过滤：与内置引擎的 `file-match` 同一套规则（扩展名 OR、文件名
# 字面 / glob / 正则、路径子串 / 正则 / glob、模糊子序列），外加隐藏项、
# 跳过目录、单文件大小与文件数上限。
method !accept-callable(IO::Path $root, %s, $rx-name, $rx-path --> Callable) {
    my Str $name      = %s<name>;
    my Bool $name-re  = %s<name-regex>;
    my Str $glob      = %s<glob>;
    my Str $path      = %s<path>;
    my Bool $path-re  = %s<path-regex>;
    my Str $fuzzy     = %s<fuzzy>;
    my Bool $ic       = %s<ignore-case>;
    my Bool $hidden   = %s<hidden>;
    my @exts          = @(%s<exts>);
    my Int $max-files = %s<max-files>;
    my Int $max-bytes = %s<max-bytes>;

    my Lock $lock .= new;
    my Int $accepted = 0;

    # 1.25.0：这里必须是 `sub` 而不是 `-> { }`。点状块是 Block，不是 Routine，
    # 里面的 `return` 会返回到词法上最近的 Routine（`accept-callable` 本身，
    # 而那时它已经返回了）——现象是 rak 每个源都判失败、结果恒为空。
    sub (IO::Path $p --> Bool) {
        my Str $rel  = rel-path($p, $root);
        my Str $base = $p.basename.Str;

        return False if !$hidden && $base.starts-with('.');
        my @parts = $rel.split('/');
        if @parts.elems > 1 {
            for @parts[0 ..^ @parts.elems - 1] -> $d {
                return False if skipped-dir($d);
                return False if !$hidden && $d.starts-with('.');
            }
        }

        my Int $size = (try { $p.s }) // 0;
        return False if $size > $max-bytes;

        if @exts.elems {
            my Str $ext = $base.IO.extension.Str.lc;
            return False unless @exts.first({ $_ eq $ext }).defined;
        }

        if $name.chars {
            if $name-re {
                return False unless $rx-name.defined && ($base ~~ $rx-name);
            }
            elsif name-has-glob($name) {
                return False unless glob-match($base, $name, :ignore-case($ic));
            }
            else {
                return False unless $ic ?? $base.lc.contains($name.lc) !! $base.contains($name);
            }
        }

        if $glob.chars {
            my Str $target = $glob.contains('/') ?? $rel !! $base;
            return False unless glob-match($target, $glob, :ignore-case($ic));
        }

        if $path.chars {
            if $path-re {
                return False unless $rx-path.defined && ($rel ~~ $rx-path);
            }
            else {
                return False unless $ic ?? $rel.lc.contains($path.lc) !! $rel.contains($path);
            }
        }

        return False if $fuzzy.chars && fuzzy-score($fuzzy, $rel) <= 0;

        $lock.protect: { $accepted++; $accepted <= $max-files };
    };
}

method search(IO::Path $root, %spec --> Any) {
    my %s = normalize-spec(%spec);
    return Any unless %s<text>.chars;

    my $fn = rak-fn();
    return Any unless $fn.defined;

    my $rx = self!content-regex(%s);
    return Any unless $rx.defined;

    my $rx-name = %s<name-regex> && %s<name>.chars
        ?? compile-regex(%s<name>, :ignore-case(%s<ignore-case>)) !! Any;
    my $rx-path = %s<path-regex> && %s<path>.chars
        ?? compile-regex(%s<path>, :ignore-case(%s<ignore-case>)) !! Any;
    return Any if %s<name-regex> && %s<name>.chars && !$rx-name.defined;
    return Any if %s<path-regex> && %s<path>.chars && !$rx-path.defined;

    my Int $limit = %s<limit>;
    my &accept = self!accept-callable($root, %s, $rx-name, $rx-path);

    my $r = try {
        $fn($rx,
            :paths($root),
            :encoding<utf-8>,
            :is-text,
            :accept(&accept),
            :max-matches-per-source($limit));
    };
    return Any unless $r.defined;
    return Any if $r.exception.defined;

    my @rows;
    try {
        for $r.result -> $pair {
            last if @rows.elems >= $limit;
            my $src = $pair.key;
            for $pair.value.list -> $it {
                last if @rows.elems >= $limit;
                my Int $line = ($it ~~ Pair ?? $it.key !! 0).Int;
                my Str $text = ($it ~~ Pair ?? $it.value !! $it).Str;
                @rows.push: %(
                    path => rel-path($src.IO, $root),
                    line => $line,
                    text => $text,
                );
            }
        }
    }
    # 惰性序列在消费时才可能抛；出错就当本后端失败，门面回落内置。
    return Any if $r.exception.defined;

    @rows.List;
}
