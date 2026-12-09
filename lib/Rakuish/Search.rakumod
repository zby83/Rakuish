# Rakuish::Search —— `rak` 的搜索后端（1.22.0 / ADR-0087 / V-412）。
#
# 三个层次，按可用性从外到内退回：
#   1. `App::Rak` 模块：若它导出 `&rak-search` / `&search`，直接调用（自动探测）；
#   2. PATH 上的 `rak` 可执行文件：自动使用，但**带超时与输出上限**；
#   3. 内置：glob 遍历 + 文本匹配 / 文件名模糊（永远可用，兜底层）。
#
# 外部层是性能首选（遍历与匹配交给外部工具），但同名工具遍历规则不可控：
# 在 `~` 这类大目录下可能长时间无输出，所以用 Proc::Async 加超时
# （默认 8 秒，`RAKUISH_RAK_TIMEOUT` 可调），超时 / 启动失败 / 空输出都回落内置。
# `RAKUISH_RAK_ENGINE=builtin|rak|App::Rak` 可强制任意一层。`RAKUISH_RAK_BIN`
# 可指定外部可执行文件路径（测试与自定义安装用）。
#
# 本模块**不** `use` 任何可选依赖：`require App::Rak` 发生在首次探测时，
# 因此 `t/52` 的裸加载约束照旧。内置层只做两件可预期的事：
#   · 文本：大小写不敏感的子串（`r:xxx` / `/xxx/` 走正则）；
#   · 文件名：子序列模糊匹配（连续与词首加分，短路径优先）。
unit module Rakuish::Search;

our constant DEFAULT-MAX-FILES is export = 20_000;
our constant DEFAULT-MAX-BYTES is export = 1_048_576;
our constant DEFAULT-LIMIT     is export = 200;

my constant SKIP-DIRS    = < .git .hg .svn .bzr node_modules .rakuish .venv __pycache__ .idea .vscode >;
my constant BINARY-SNIFF = 512;
my constant TEXT-CLIP    = 160;
my constant RAK-TIMEOUT  = 8;
my constant RAK-MAX-BUF  = 8_388_608;

my $engine-cache;

our sub skipped-dir(Str $name --> Bool) is export {
    SKIP-DIRS.first({ $_ eq $name }).defined;
}

# 子序列匹配：needle 的字符按顺序出现在 hay 里即命中。
# 返回 0 表示不命中；命中时分数越大越靠前（连续 +3、词首 +2、基础 +1，
# 再按路径长度做一点衰减）。
our sub fuzzy-score(Str $needle is copy, Str $hay is copy --> Real) is export {
    my Str $n = $needle.lc;
    my Str $h = $hay.lc;
    return 0 unless $n.chars;
    return 0 if $n.chars > $h.chars;
    my Int $at-hi = 0;
    my Int $prev  = -2;
    my Real $score = 0;
    for $n.comb -> $c {
        my $at = $h.index($c, $at-hi);
        return 0 unless $at.defined;
        $score += 1;
        $score += 3 if $at == $prev + 1;
        $score += 2 if $at == 0 || $h.substr($at - 1, 1) ~~ /<[\/ _ \- . ]>/;
        $prev = $at;
        $at-hi = $at + 1;
    }
    $score - $h.chars / 1000;
}

# 遍历：深度优先、目录名排序，跳过 SKIP-DIRS 与符号链接目录。
# 只返回常规文件；数量到上限即停（不保证全序，调用方需要时自行排序）。
our sub walk-files(IO::Path $root, Int :$max = DEFAULT-MAX-FILES --> List) is export {
    my @out;
    my @stack = ($root,);
    while @stack.elems && @out.elems < $max {
        my $dir = @stack.pop;
        my @kids = try { $dir.dir.sort({ .basename }) } // ();
        for @kids -> $p {
            if $p.d {
                next if $p.l;
                next if skipped-dir($p.basename.Str);
                @stack.push($p);
            }
            elsif $p.f {
                @out.push($p);
                last if @out.elems >= $max;
            }
        }
    }
    @out.List;
}

our sub is-binary(IO::Path $p --> Bool) is export {
    my $h = try { $p.open(:bin) };
    return False unless $h.defined;
    my $buf = try { $h.read(BINARY-SNIFF) };
    try { $h.close };
    return False unless $buf.defined;
    $buf.list.first({ $_ == 0 }).defined;
}

# 单行展示文本：压平首尾空白，过长截断。
our sub clip(Str $s, Int :$width = TEXT-CLIP --> Str) is export {
    my Str $t = $s.subst(/^\s+/, '').subst(/\s+$/, '');
    $t.chars > $width ?? $t.substr(0, $width - 3) ~ '...' !! $t;
}

# 动态正则：Raku 没有公开的 Regex.new，只能把源码交给 EVAL 编译一次。
# 只转义 `/`（它会提前结束定界符）；反斜杠是用户正则的一部分，必须原样保留。
# 用 `:s`（sigspace）：搜索里的空格按「一个或多个空白」解释，既符合直觉，
# 也避免 Rakudo 对「模式里出现空格」打编译期告警。
our sub compile-regex(Str $src --> Any) is export {
    my Str $q = $src.subst('/', { '\\/' }, :g);
    try { quietly { EVAL "rx:i:s/ {$q} /" } };
}

# 文本搜索：逐文件逐行；命中行带上行号与截断后的原文。
our sub find-text(IO::Path $root, Str $query,
                  Int :$limit = DEFAULT-LIMIT,
                  Int :$max-files = DEFAULT-MAX-FILES,
                  Int :$max-bytes = DEFAULT-MAX-BYTES --> List) is export {
    my Str $q = $query.trim;
    return ().List unless $q.chars;
    my Bool $regex = $q.chars > 2 && $q.starts-with('/') && $q.ends-with('/');
    my Str $src = $regex ?? $q.substr(1, $q.chars - 2) !! $q;
    return ().List unless $src.chars;
    my $rx = $regex ?? compile-regex($src) !! Any;
    return ().List if $regex && !$rx.defined;
    my Str $low = $src.lc;

    my @rows;
    for walk-files($root, :max($max-files)) -> $p {
        last if @rows.elems >= $limit;
        my Int $size = try { $p.s } // 0;
        next if $size == 0 || $size > $max-bytes;
        next if is-binary($p);
        my Str $text = try { $p.slurp } // '';
        next unless $text.chars;
        my Str $rel = $p.relative($root).Str.subst('\\', '/', :g);
        for $text.lines.kv -> $i, $ln {
            my Bool $hit = $regex ?? ($ln ~~ $rx).Bool !! $ln.lc.contains($low);
            next unless $hit;
            @rows.push: %(path => $rel, line => $i + 1, text => clip($ln));
            last if @rows.elems >= $limit;
        }
    }
    @rows.List;
}

# 文件名模糊搜索：按分数降序，路径短的优先。
our sub find-files(IO::Path $root, Str $query,
                   Int :$limit = DEFAULT-LIMIT,
                   Int :$max-files = DEFAULT-MAX-FILES --> List) is export {
    my Str $q = $query.trim;
    return ().List unless $q.chars;
    my @scored;
    for walk-files($root, :max($max-files)) -> $p {
        my Str $rel = $p.relative($root).Str.subst('\\', '/', :g);
        my Real $s = fuzzy-score($q, $rel);
        next unless $s > 0;
        @scored.push: %(path => $rel, line => 0, text => '', score => $s);
    }
    @scored.sort({ -.<score> }).head($limit)
        .map({ %(path => .<path>, line => 0, text => '') }).List;
}

# ── 外部引擎 ─────────────────────────────────────────────────────────
sub env-int(Str $name, Int $default --> Int) {
    my Str $v = (%*ENV{$name} // '').Str.trim;
    $v ~~ /^ \d+ $/ ?? $v.Int !! $default;
}

# PATH 上的 `rak`（或 RAKUISH_RAK_BIN 指定的路径）；找不到返回 Nil。
our sub rak-executable() is export {
    my Str $bin = (%*ENV<RAKUISH_RAK_BIN> // '').Str.trim;
    return IO::Path.new($bin) if $bin.chars;

    my Str $sep  = $*DISTRO.is-win ?? ';' !! ':';
    my Str $name = $*DISTRO.is-win ?? 'rak.exe' !! 'rak';
    for (%*ENV<PATH> // '').split($sep) -> $d {
        next unless $d.Str.chars;
        my $p = IO::Path.new($d.Str).add($name);
        # Windows 没有执行位，且 `.x` 在 %PATHEXT% 缺失时会抛错，只看存在性。
        return $p if (try { $p.e && ($*DISTRO.is-win || $p.x) });
    }
    Nil;
}

our sub detect-engine(--> Str) is export {
    my Str $forced = (%*ENV<RAKUISH_RAK_ENGINE> // '').Str.trim;
    return $forced if $forced (elem) <builtin rak App::Rak>;

    return $engine-cache if $engine-cache.defined;

    # 模块层最可控，优先；PATH 上的 `rak` 也自动采用（性能优先），
    # 但 external-find 有超时与输出上限，绝不会无限等待。
    my $mod = try { require App::Rak };
    if $mod.defined {
        my $who := $mod.WHO;
        $engine-cache = 'App::Rak'
            if ($who<&rak-search>:exists) || ($who<&search>:exists);
    }

    $engine-cache //= 'rak' if rak-executable().defined;
    $engine-cache //= 'builtin';
    $engine-cache;
}

our sub module-find(IO::Path $root, Str $query, Str $mode,
                    Int :$limit = DEFAULT-LIMIT --> List) is export {
    my $mod = try { require App::Rak };
    return ().List unless $mod.defined;
    my $who := $mod.WHO;
    my $fn = $who<&rak-search> // $who<&search>;
    return ().List unless $fn.defined && $fn ~~ Callable;

    my $got = try { $fn($query, :root($root), :$mode, :$limit) };
    return ().List unless $got.defined;

    my @out;
    for $got.list -> $r {
        last if @out.elems >= $limit;
        if $r ~~ Hash {
            @out.push: %(
                path => ($r<path> // '').Str,
                line => ($r<line> // 0).Int,
                text => clip(($r<text> // '').Str),
            );
        }
        elsif $r ~~ Str {
            @out.push: %(path => $r, line => 0, text => '');
        }
    }
    @out.List;
}

our sub external-find(IO::Path $root, Str $query,
                      Int :$limit = DEFAULT-LIMIT --> List) is export {
    my $bin = rak-executable();
    return ().List unless $bin.defined && $bin.e;

    my $proc = try { Proc::Async.new(~$bin, $query, :cwd($root)) };
    return ().List unless $proc.defined;

    my $buf = Buf.new;
    my $pump = start {
        react {
            whenever $proc.stdout(:bin) -> $chunk {
                $buf.append($chunk)
                    if $buf.elems + $chunk.elems <= RAK-MAX-BUF;
            }
            whenever $proc.stderr(:bin) -> $chunk { }
        }
    };

    my $run = try { $proc.start };
    return ().List unless $run.defined;

    # 外部 `rak` 可能是别的工具，也可能被信号杀掉（SIGHUP 等）。这时
    # Proc::Async 的 start Promise 会以 X::Proc::Async::Failed 破碎，
    # 而 1.23.2 实测该异常会绕过 try 把整个引擎进程带走（Linux，signal 1）。
    # 所以这里**不 await $run** —— 只等 stdout/stderr 关闭（$pump），
    # 拿不到结果就当外部层为空，由 search() 回落内置。
    my Bool $finished = False;
    try {
        await Promise.anyof($pump, Promise.in(env-int('RAKUISH_RAK_TIMEOUT', RAK-TIMEOUT)));
        $finished = $pump.status ~~ Kept;
    }
    unless $finished {
        try $proc.kill;
        try await Promise.anyof($pump, Promise.in(2));
    }

    # 任何漏网的异常都只代表「外部层没结果」，绝不能穿进引擎。
    CATCH { default { return ().List } }

    return ().List unless $finished;

    my Str $out = $buf.decode('utf-8');
    my @out;
    for $out.lines -> $ln {
        last if @out.elems >= $limit;
        next unless $ln.trim.chars;
        if $ln ~~ /^ (.*?) ':' (\d+) ':' (.*) $/ {
            @out.push: %(path => ~$0, line => +$1, text => clip(~$2));
        }
        else {
            @out.push: %(path => $ln.trim, line => 0, text => '');
        }
    }
    @out.List;
}

# 统一入口：外部引擎优先，失败或空结果时退回内置（内置永远可用）。
our sub search(IO::Path $root, Str $query, Str :$mode = 'text',
               Str :$engine = 'builtin', Int :$limit = DEFAULT-LIMIT --> List) is export {
    my Str $q = $query.trim;
    return ().List unless $q.chars;

    if $engine ne 'builtin' {
        my @ext = $engine eq 'App::Rak'
            ?? module-find($root, $q, $mode, :$limit)
            !! external-find($root, $q, :$limit);
        return @ext if @ext.elems;
    }

    $mode eq 'files' ?? find-files($root, $q, :$limit) !! find-text($root, $q, :$limit);
}
