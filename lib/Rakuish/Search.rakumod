# Rakuish::Search —— `seek` 的搜索后端（1.24.0 / ADR-0089）。
#
# 设计要点：
#   · 查询是**过滤器组合**，不是一个模糊的模式字符串：
#       内容（字面 / 正则） + 文件名（字面 / glob / 正则） + 扩展名 + 路径 / glob；
#   · 有内容模式时返回 `path:line:text`，只有文件名 / 路径 / 扩展名时返回文件列表；
#   · 内容搜索优先用 ripgrep（若 PATH 上有 `rg`），参数由本模块显式拼出并解析
#     `--vimgrep` 输出；rg 缺失、超时或失败时自动回落内置引擎；
#   · 内置引擎按文件一次读入、一次扫描，不再逐行 `lc`；二进制 / 超大文件 / 忽略目录
#     的规则与旧版一致，但去掉了目录排序与重复打开。
#
# 本模块不 `use` 任何可选依赖，`t/52` 的裸加载约束照旧；`rg` 只是一次 PATH 查找。
unit module Rakuish::Search;

# 动态正则（compile-regex）用 EVAL 编译一次 `rx:…/…/`；某些发行版 Rakudo
# （Fedora 2026.06 实测）默认拒绝任何 EVAL 使用，必须显式授权。输入经
# parse-args 白名单收窄 + try/quietly 守卫，这里只是放行 EVAL 语法本身。
use MONKEY-SEE-NO-EVAL;
use Rakuish::Search::Native;

our constant DEFAULT-MAX-FILES is export = 20_000;
our constant DEFAULT-MAX-BYTES is export = 1_048_576;
our constant DEFAULT-LIMIT     is export = 200;

my constant SKIP-DIRS    = < .git .hg .svn .bzr node_modules .rakuish .venv __pycache__ .idea .vscode >;
my constant BINARY-SNIFF = 512;
my constant TEXT-CLIP    = 160;
my constant SEEK-TIMEOUT = 8;
my constant RG-MAX-BUF   = 8_388_608;
my constant GLOB-ESC     = '\\';
my constant META-CHARS   = set('\\', '.', '^', '$', '*', '+', '?', '{', '}', '[', ']', '(', ')', '|', '/', '-');

my constant RACE-BATCH = do {
    my Int $c = (try { $*KERNEL.cpu-cores.Int }) // 2;
    $c = 2 if $c < 2;
    $c = 8 if $c > 8;
    $c;
};
my constant RACE-ENABLED = do {
    my Str $v = (%*ENV<RAKUISH_SEEK_NORACE> // '').Str;
    $v ne '1';
};

our sub skipped-dir(Str $name --> Bool) is export {
    SKIP-DIRS.first({ $_ eq $name }).defined;
}

# ── 查询模型 ─────────────────────────────────────────────────────────

our sub default-spec(--> Hash) is export {
    %(
        text          => '',
        'text-regex'  => False,
        name          => '',
        'name-regex'  => False,
        path          => '',
        'path-regex'  => False,
        glob          => '',
        exts          => (),
        fuzzy         => '',
        'ignore-case' => True,
        word          => False,
        hidden        => False,
        limit         => DEFAULT-LIMIT,
        'max-files'   => DEFAULT-MAX-FILES,
        'max-bytes'   => DEFAULT-MAX-BYTES,
        engine        => 'auto',
    );
}

our sub normalize-spec(%spec --> Hash) is export {
    my %s = default-spec();
    for %spec.kv -> $k, $v {
        next unless %s{$k}:exists;
        %s{$k} = $v;
    }

    for <text name path glob fuzzy> -> $k {
        %s{$k} = (%s{$k} // '').Str;
    }
    # `/…/` 写法表示正则，对 text / name / path 一致生效（v1.27.0 起 f:/p:
    # 也认，fr:/pr:/tr: 显式正则同样剥掉定界符）。长度 > 2 排除空对 `//`。
    for <text name path> -> $k {
        my Str $v = %s{$k};
        if $v.chars > 2 && $v.starts-with('/') && $v.ends-with('/') {
            %s{$k} = $v.substr(1, $v.chars - 2);
            %s{$k ~ '-regex'} = True;
        }
    }

    %s<exts> = @(%s<exts> // ())
        .map({ .Str.trim.subst(/^ '.'/, '').lc })
        .grep(*.chars)
        .unique
        .List;
    %s<limit>     = (%s<limit>     // DEFAULT-LIMIT).Int max 1;
    %s<max-files> = (%s<max-files> // DEFAULT-MAX-FILES).Int max 1;
    %s<max-bytes> = (%s<max-bytes> // DEFAULT-MAX-BYTES).Int max 1;
    %s<ignore-case> = %s<ignore-case> ?? True !! False;
    %s<word>        = %s<word>        ?? True !! False;
    %s<hidden>      = %s<hidden>      ?? True !! False;
    %s<engine>      = (%s<engine> // 'auto').Str.trim.lc;
    %s<engine>      = 'auto' unless %s<engine> (elem) < auto rg rak builtin >;
    %s;
}

our sub mode-of(%spec --> Str) is export {
    my %s = normalize-spec(%spec);
    return 'fuzzy' if %s<fuzzy>.chars;
    return 'text'  if %s<text>.chars;
    return 'name'  if %s<name>.chars;
    return 'path'  if %s<path>.chars;
    return 'glob'  if %s<glob>.chars;
    return 'ext'   if @(%s<exts>).elems;
    'files';
}

our sub has-query(%spec --> Bool) is export {
    my %s = normalize-spec(%spec);
    so %s<text>.chars || %s<name>.chars || %s<path>.chars ||
       %s<glob>.chars || %s<fuzzy>.chars || @(%s<exts>).elems;
}

# 解析 shell 分词后的 argv。返回 Hash；出错时带 `error`，`--help` 时带 `help`。
our sub parse-args(*@args --> Hash) is export {
    my %s = default-spec();
    my Str $regex-mode = '';
    my @pos;
    my @a = @args.map(*.Str).List;
    my Int $i = 0;

    while $i < @a.elems {
        my Str $tok = @a[$i];
        my Str $val = '';
        my Bool $eq = False;
        if $tok.starts-with('--') && $tok.contains('=') {
            my Int $at = $tok.index('=');
            $val = $tok.substr($at + 1);
            $tok = $tok.substr(0, $at);
            $eq = True;
        }

        if $tok eq '-h' || $tok eq '--help' {
            %s<help> = True;
            $i++;
        }
        elsif $tok eq '-i' || $tok eq '--ignore-case' {
            %s<ignore-case> = True;
            $i++;
        }
        elsif $tok eq '-s' || $tok eq '--case-sensitive' {
            %s<ignore-case> = False;
            $i++;
        }
        elsif $tok eq '-w' || $tok eq '--word' {
            %s<word> = True;
            $i++;
        }
        elsif $tok eq '-a' || $tok eq '--hidden' {
            %s<hidden> = True;
            $i++;
        }
        elsif $tok eq '-r' || $tok eq '--regex' {
            $regex-mode = 'r';
            $i++;
        }
        elsif $tok eq '-F' || $tok eq '--literal' {
            $regex-mode = 'F';
            $i++;
        }
        elsif $tok eq '-l' || $tok eq '--limit' || $tok eq '--max-files' || $tok eq '--max-bytes' {
            my Str $v = '';
            if $eq {
                $v = $val;
                $i++;
            }
            elsif $i + 1 < @a.elems {
                $v = @a[$i + 1];
                $i += 2;
            }
            else {
                %s<error> = "选项 {$tok} 缺少数值";
                $i++;
            }
            if $v.chars && !%s<error> {
                if $v !~~ /^ \d+ $/ || $v.Int < 1 {
                    %s<error> = "{$tok} 需要正整数，收到 {$v}";
                }
                else {
                    given $tok {
                        when '-l' | '--limit' { %s<limit> = $v.Int }
                        when '--max-files'    { %s<max-files> = $v.Int }
                        when '--max-bytes'    { %s<max-bytes> = $v.Int }
                    }
                }
            }
        }
        elsif $tok eq '-t' || $tok eq '--text' || $tok eq '-f' || $tok eq '--file' ||
              $tok eq '-e' || $tok eq '--ext'  || $tok eq '-g' || $tok eq '--glob' ||
              $tok eq '-p' || $tok eq '--path' || $tok eq '-z' || $tok eq '--fuzzy' {
            my Str $v = '';
            if $eq {
                $v = $val;
                $i++;
            }
            elsif $i + 1 < @a.elems {
                $v = @a[$i + 1];
                $i += 2;
            }
            else {
                %s<error> = "选项 {$tok} 缺少参数";
                $i++;
            }
            if $v.chars && !%s<error> {
                given $tok {
                    when '-t' | '--text'  { %s<text> = $v; %s<text-regex> = $regex-mode eq 'r' }
                    when '-f' | '--file'  { %s<name> = $v; %s<name-regex> = $regex-mode eq 'r' }
                    when '-e' | '--ext'   { %s<exts> = split-exts($v) }
                    when '-g' | '--glob'  { %s<glob> = $v }
                    when '-p' | '--path'  { %s<path> = $v; %s<path-regex> = $regex-mode eq 'r' }
                    when '-z' | '--fuzzy' { %s<fuzzy> = $v }
                }
            }
        }
        elsif $tok.starts-with('-') {
            %s<error> = "未知选项 {$tok}（seek --help 看用法）";
            $i++;
        }
        elsif apply-prefix(%s, $tok) {
            $i++;
        }
        else {
            @pos.push($tok);
            $i++;
        }
    }

    # 非 flag、非前缀的第一个 token 作为搜索范围路径；其余忽略
    %s<path-pos> = @pos[0].Str if @pos.elems;
    %s;
}

sub split-exts(Str $v --> List) {
    $v.split(/<[\s,]>+/).map({ .trim.subst(/^ '.'/, '').lc }).grep(*.chars).unique.List;
}

sub apply-prefix(%s, Str $tok --> Bool) {
    return False unless $tok ~~ /^ (tr|fr|pr|t|f|e|g|p|r|z) ':' (.*) $/;
    my Str $k = ~$0;
    my Str $v = ~$1;
    given $k {
        when 't'  { %s<text> = $v; %s<text-regex> = False }
        when 'tr' { %s<text> = $v; %s<text-regex> = True }
        when 'r'  { %s<text> = $v; %s<text-regex> = True }
        when 'f'  { %s<name> = $v; %s<name-regex> = False }
        when 'fr' { %s<name> = $v; %s<name-regex> = True }
        when 'e'  { %s<exts> = split-exts($v) }
        when 'g'  { %s<glob> = $v }
        when 'p'  { %s<path> = $v; %s<path-regex> = False }
        when 'pr' { %s<path> = $v; %s<path-regex> = True }
        when 'z'  { %s<fuzzy> = $v }
    }
    True;
}

# 校验正则字段；返回空串表示通过。
our sub spec-error(%spec --> Str) is export {
    # `error` / `help` 不是 spec 字段，`normalize-spec` 只保留已知键：
    # 必须先查原始输入，否则 parse-args 的报错会被静默吞掉。
    return "选项错误：{%spec<error>}" if %spec<error>;
    my %s = normalize-spec(%spec);
    return "选项错误：{%s<error>}" if %s<error>;
    if %s<fuzzy>.chars && %s<text>.chars {
        return 'z: 是路径模糊列表，不能和内容搜索同时使用';
    }
    for <text name path> -> $k {
        my Str $v = %s{$k};
        next unless $v.chars;
        next unless %s{$k ~ '-regex'};
        my $rx = compile-regex($v, :ignore-case(%s<ignore-case>));
        return "正则无效：{$v}" unless $rx.defined;
    }
    '';
}

# ── 基础工具 ─────────────────────────────────────────────────────────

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

our sub clip(Str $s, Int :$width = TEXT-CLIP --> Str) is export {
    my Str $t = $s.subst(/^\s+/, '').subst(/\s+$/, '');
    $t.chars > $width ?? $t.substr(0, $width - 3) ~ '...' !! $t;
}

# 动态正则：Raku 没有公开的 Regex.new，只能把源码交给 EVAL 编译一次。
# 只转义 `/`（它会提前结束定界符）；反斜杠是用户正则的一部分，必须原样保留。
# 加 `:s`（sigspace）：否则 Raku 默认忽略正则里的空白，`t:foo bar` 会变成
# 匹配 "foobar"，同时还刷一条编译警告。
# 默认忽略大小写；`-s` 时传 False。
our sub compile-regex(Str $src, Bool :$ignore-case = True --> Any) is export {
    my Str $q = $src.subst('/', { '\\/' }, :g);
    my Str $flag = $ignore-case ?? ':i:s' !! ':s';
    # 1.27.0：模板里不再给模式两侧垫空格。`:s` sigspace 会把「字面量 + 尾随
    # 空格」当成整词边界 —— `rx:i:s/ token /` 匹配不了 token2.txt / Tokens.md。
    # 模式**内部**的空格仍走 sigspace（`\s*`），多词模式（tr:foo bar）语义不变。
    try { quietly { EVAL "rx{$flag}/{$q}/" } };
}

sub regex-escape(Str $s --> Str) is export {
    $s.comb.map({ META-CHARS{$_} ?? '\\' ~ $_ !! $_ }).join;
}

# 内部：返回相对路径 List[Str]（正斜杠分隔）。优先 native walk；native 不可用
# 时退回纯 Raku 遍历再转相对路径。`serial` 用于需要稳定遍历顺序的流式搜索。
sub walk-rel-paths(
    IO::Path $root,
    Int $max = DEFAULT-MAX-FILES,
    Bool $hidden = False,
    Bool :$serial = False,
    --> List
) {
    my $nat = Rakuish::Search::Native::walk-rel-paths($root.Str, $max, $hidden);
    if $nat.defined {
        my @out = |$nat;
        return @out.List;
    }
    my $fs = $serial
        ?? walk-files-serial($root, :$max, :$hidden)
        !! (RACE-ENABLED ?? walk-files-parallel($root, :$max, :$hidden)
                         !! walk-files-serial($root, :$max, :$hidden));
    $fs.map({ rel-path($_, $root) }).List;
}

# ── walk-files 门面：优先 native 目录枚举；根据 RACE-ENABLED 选择并行或串行 ──
our sub walk-files(
    IO::Path $root,
    Int :$max = DEFAULT-MAX-FILES,
    Bool :$hidden = False,
    --> List
) is export {
    my $nat = Rakuish::Search::Native::walk-rel-paths($root.Str, $max, $hidden);
    if $nat.defined {
        my @rel = |$nat;
        return @rel.map({ $root.add($_) }).List;
    }
    return walk-files-parallel($root, :$max, :$hidden) if RACE-ENABLED;
    walk-files-serial($root, :$max, :$hidden);
}

# 并行遍历：BFS + 层内 hyper（自适应阈值：本层目录 ≥ 16 才启用 hyper）
sub walk-files-parallel(
    IO::Path $root,
    Int :$max = DEFAULT-MAX-FILES,
    Bool :$hidden = False,
    --> List
) {
    my @out;
    my @queue = ($root,);
    while @queue.elems && @out.elems < $max {
        my @dirs = @queue;
        @queue = ();
        my @kids = do if @dirs.elems >= 16 {
            @dirs.hyper(batch => RACE-BATCH).map({ |walk-one-dir($_, $hidden) }).flat
        } else {
            @dirs.map({ |walk-one-dir($_, $hidden) }).flat
        };
        for @kids -> $p {
            if $p.d {
                next if $p.l;
                @queue.push($p);
            }
            elsif $p.f {
                @out.push($p);
                last if @out.elems >= $max;
            }
        }
    }
    @out.List;
}

sub walk-one-dir(IO::Path $dir, Bool $hidden --> List) {
    my @kids = try { $dir.dir } // ();
    @kids.grep({
        my Str $b = $_.basename.Str;
        my Bool $keep = True;
        if !$hidden && $b.starts-with('.') { $keep = False }
        elsif $_.d && $_.l { $keep = False }
        elsif $_.d && skipped-dir($b) { $keep = False }
        $keep;
    }).List;
}

# 串行遍历：深度优先、跳过 SKIP-DIRS 与符号链接目录；默认不遍历隐藏项。
# 数量到上限即停（不保证全序，调用方需要时自行排序）。
sub walk-files-serial(
    IO::Path $root,
    Int :$max = DEFAULT-MAX-FILES,
    Bool :$hidden = False,
    --> List
) {
    my @out;
    my @stack = ($root,);
    while @stack.elems && @out.elems < $max {
        my $dir = @stack.pop;
        my @kids = try { $dir.dir } // ();
        for @kids -> $p {
            my Str $base = $p.basename.Str;
            next if !$hidden && $base.starts-with('.');
            if $p.d {
                next if $p.l;
                next if skipped-dir($base);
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

# ── 路径 / glob 匹配 ─────────────────────────────────────────────────

sub glob-class-match(Str $ch, Str $inside --> Bool) {
    my Bool $neg = $inside.starts-with('!') || $inside.starts-with('^');
    my Str $body = ($neg ?? $inside.substr(1) !! $inside);
    my Bool $hit = False;
    my @c = $body.comb;
    my Int $n = @c.elems;
    my Int $i = 0;
    while $i < $n {
        my Bool $esc = @c[$i] eq GLOB-ESC;
        my Str $lo = $esc ?? ($i + 1 < $n ?? @c[$i + 1] !! '') !! @c[$i];
        my Int $step = $esc ?? 2 !! 1;
        if $lo eq '' { $i += $step; next }
        my Int $dash = $i + $step;
        if $dash + 1 < $n && @c[$dash] eq '-' {
            my Int $k = $dash + 1;
            my Bool $hi-esc = @c[$k] eq GLOB-ESC;
            my Str $hi = $hi-esc ?? ($k + 1 < $n ?? @c[$k + 1] !! '') !! @c[$k];
            $hit = True if $hi.chars && $ch.ord >= $lo.ord && $ch.ord <= $hi.ord;
            $i = $k + ($hi-esc ?? 2 !! 1);
        }
        else {
            $hit = True if $ch eq $lo;
            $i += $step;
        }
    }
    $neg ?? !$hit !! $hit;
}

sub glob-match-core(Str $s, Str $pat --> Bool) {
    if $pat eq '**' { return True }
    if $pat.starts-with('**/') {
        my Str $rest = $pat.substr(3);
        return True if glob-match-core($s, $rest);
        my Int $at = -1;
        loop {
            my $slash = $s.index('/', $at + 1);
            last unless $slash.defined;
            $at = $slash;
            return True if glob-match-core($s.substr($at + 1), $rest);
        }
        return False;
    }
    if $pat.contains('/**/') {
        my Int $at = $pat.index('/**/');
        my Str $left = $pat.substr(0, $at);
        my Str $right = $pat.substr($at + 4);
        return False unless $s.starts-with($left ~ '/');
        return glob-match-core($s.substr($left.chars + 1), '**/' ~ $right);
    }
    if $pat.ends-with('/**') {
        my Str $left = $pat.substr(0, $pat.chars - 3);
        return $s.starts-with($left ~ '/');
    }

    my @s = $s.comb;
    my @p = $pat.comb;
    my Int $i = 0;
    my Int $j = 0;
    my Int $star = -1;
    my Int $mark = 0;

    while $i < @s.elems {
        if $j < @p.elems && @p[$j] eq GLOB-ESC {
            return False if $j + 1 >= @p.elems || @s[$i] ne @p[$j + 1];
            $i++; $j += 2;
        }
        elsif $j < @p.elems && @p[$j] eq '?' {
            return False if @s[$i] eq '/';
            $i++; $j++;
        }
        elsif $j < @p.elems && @p[$j] eq '[' {
            my Int $end = $j + 1;
            while $end < @p.elems && @p[$end] ne ']' {
                $end += (@p[$end] eq GLOB-ESC ?? 2 !! 1);
            }
            return False if $end >= @p.elems;
            return False if @s[$i] eq '/';
            my Str $inside = @p[($j + 1) ..^ $end].join('');
            return False unless glob-class-match(@s[$i], $inside);
            $i++; $j = $end + 1;
        }
        elsif $j < @p.elems && @p[$j] eq @s[$i] {
            $i++; $j++;
        }
        elsif $j < @p.elems && @p[$j] eq '*' {
            $star = $j;
            $mark = $i;
            $j++;
        }
        elsif $star >= 0 {
            return False if $mark >= @s.elems || @s[$mark] eq '/';
            $mark++;
            $i = $mark;
            $j = $star + 1;
        }
        else {
            return False;
        }
    }
    $j++ while $j < @p.elems && @p[$j] eq '*';
    $j == @p.elems;
}

sub expand-braces(Str $pat --> List) {
    my @c = $pat.comb;
    my Int $n = @c.elems;
    my Int $open = -1;
    my Int $i = 0;
    while $i < $n {
        if @c[$i] eq GLOB-ESC { $i += 2; next }
        if @c[$i] eq '{' { $open = $i; last }
        $i++;
    }
    return ($pat,) if $open < 0;

    my Int $depth = 1;
    my Int $j = $open + 1;
    my Int $start = $j;
    my @alts;
    while $j < $n {
        if @c[$j] eq GLOB-ESC { $j += 2; next }
        if @c[$j] eq '{' { $depth++ }
        elsif @c[$j] eq '}' {
            $depth--;
            last if $depth == 0;
        }
        elsif @c[$j] eq ',' && $depth == 1 {
            @alts.push(@c[$start ..^ $j].join(''));
            $start = $j + 1;
        }
        $j++;
    }
    return ($pat,) if $depth != 0;

    @alts.push(@c[$start ..^ $j].join(''));
    my Str $pre  = @c[0 ..^ $open].join('');
    my Str $post = @c[$j + 1 ..^ $n].join('');
    my @out;
    for @alts -> $alt {
        @out.append(expand-braces($pre ~ $alt ~ $post));
    }
    @out.unique.List;
}

our sub glob-match(
    Str $s is copy,
    Str $pat is copy,
    Bool :$ignore-case = True,
    --> Bool
) is export {
    $s = $s.subst('\\', '/', :g);
    $pat = $pat.subst('\\', '/', :g);
    if $ignore-case {
        $s = $s.lc;
        $pat = $pat.lc;
    }
    so expand-braces($pat).first({ glob-match-core($s, $_) });
}

# ── 内置引擎 ─────────────────────────────────────────────────────────

our sub rel-path(IO::Path $p, IO::Path $root --> Str) is export {
    $p.relative($root).Str.subst('\\', '/', :g);
}

our sub name-has-glob(Str $pat --> Bool) is export {
    so $pat.contains(any('*', '?', '[', ']', '{', '}'));
}

sub ext-match(Str $base, Str $ext --> Bool) {
    $base.IO.extension.Str.lc eq $ext;
}

# 相对路径的 basename（不构造 IO::Path，native 路径热路径常用）。
sub rel-base(Str $rel --> Str) {
    my $at = $rel.rindex('/');
    $at.defined ?? $rel.substr($at + 1) !! $rel;
}

# 文件过滤（相对路径版）：扩展名（OR）、文件名、完整路径、路径 glob。
# 返回 Bool —— rel 已由调用方持有（native walk 直接给相对路径字符串）。
# v1.26.0-L0：glob 粗筛 —— 简单扩展名 glob（如 `*.md`、`**/*.md`）先按 basename 的
# extension 过滤，省掉回溯版 glob-match 被每个文件跑一遍。
sub file-match-strings(Str $rel, Str $base, %s, $rx-name, $rx-path --> Bool) {
    my @exts = @(%s<exts>);
    if @exts.elems && !@exts.first({ ext-match($base, $_) }) {
        return False;
    }

    if %s<name>.chars {
        my Str $n = %s<name>;
        if %s<name-regex> {
            return False unless $rx-name.defined && ($base ~~ $rx-name);
        }
        elsif name-has-glob($n) {
            return False unless glob-match($base, $n, :ignore-case(%s<ignore-case>));
        }
        else {
            return False unless %s<ignore-case> ?? $base.lc.contains($n.lc) !! $base.contains($n);
        }
    }

    if %s<glob>.chars {
        my Str $g = %s<glob>;
        # 粗筛：glob 只含扩展名时（`*.xxx`、`**/*.xxx`、`dir/*.xxx`），
        # 直接 basename extension 过滤，跳过回溯 glob-match。
        # 识别规则：前缀 `**/` 或任意不含 `/` 的 `xxx/` 或无前缀，后跟 `*.xxx`。
        if $g ~~ /^ ( '**/' || (<-[\/]>+) '/' )? '*.' (\w+) $/ {
            my Str $want = $1.Str.lc;
            my Str $have = $base.IO.extension.Str.lc;
            return False unless $have eq $want;
        }
        # 复杂 glob（含 ? / [ / { 或非扩展名）老老实实跑 glob-match。
        my Str $target = $g.contains('/') ?? $rel !! $base;
        return False unless glob-match($target, $g, :ignore-case(%s<ignore-case>));
    }

    if %s<path>.chars {
        my Str $v = %s<path>;
        if %s<path-regex> {
            return False unless $rx-path.defined && ($rel ~~ $rx-path);
        }
        else {
            return False unless %s<ignore-case> ?? $rel.lc.contains($v.lc) !! $rel.contains($v);
        }
    }
    True;
}

# 文件过滤：返回 `(Bool $ok, Str $rel)` —— rel-path 只算一次，调用方直接拿。
sub file-match(IO::Path $p, IO::Path $root, %s, $rx-name, $rx-path --> List) {
    my Str $rel  = rel-path($p, $root);
    my Str $base = $p.basename.Str;
    file-match-strings($rel, $base, %s, $rx-name, $rx-path), $rel;
}

# 返回命中区间列表；`word` 只保留两侧都不是词字符的命中。
sub content-hits(Str $text, %s, $rx --> List) {
    my @hits;
    my Bool $regex = %s<text-regex>;
    my Str $needle = %s<text>;
    my Bool $word = %s<word>;

    if !$regex && !%s<ignore-case> {
        my Int $pos = 0;
        loop {
            my $at = $text.index($needle, $pos);
            last unless $at.defined;
            my Int $from = $at;
            my Int $to = $at + $needle.chars;
            @hits.push(%(:$from, :$to)) if !$word || word-ok($text, $from, $to);
            $pos = $to > $from ?? $to !! $from + 1;
            last if $pos > $text.chars;
        }
        return @hits;
    }

    return @hits unless $rx.defined;
    # `:pos` 在 Raku 里是**锚定**在该位置，不是从该位置继续搜索；
    # 找全部命中用 `:g`（单次扫描），再按需按词边界过滤。
    my @ms = $text.match($rx, :g);
    for @ms -> $m {
        my Int $from = $m.from;
        my Int $to   = $m.to;
        @hits.push(%(:$from, :$to)) if !$word || word-ok($text, $from, $to);
    }
    @hits;
}

sub word-ok(Str $text, Int $from, Int $to --> Bool) {
    return False if $from > 0 && $text.substr($from - 1, 1) ~~ /\w/;
    return False if $to < $text.chars && $text.substr($to, 1) ~~ /\w/;
    True;
}

sub line-of(@starts, Int $at --> Int) {
    my Int $lo = 0;
    my Int $hi = @starts.elems - 1;
    while $lo < $hi {
        my Int $mid = ($lo + $hi + 1) div 2;
        if @starts[$mid] <= $at { $lo = $mid } else { $hi = $mid - 1 }
    }
    $lo + 1;
}

sub line-text(Str $text, @starts, Int $line --> Str) {
    my Int $idx = $line - 1;
    return '' if $idx < 0 || $idx >= @starts.elems;
    my Int $ls = @starts[$idx];
    my Int $le = $idx + 1 < @starts.elems ?? @starts[$idx + 1] - 1 !! $text.chars;
    my Str $out = $le > $ls ?? $text.substr($ls, $le - $ls) !! '';
    $out.subst(/\r$/, '');
}

sub read-text(IO::Path $p, Int $max-bytes --> Hash) {
    my $h = try { $p.open(:bin) };
    return %() unless $h.defined;
    my $buf = try { $h.read($max-bytes + 1) };
    try { $h.close };
    return %() unless $buf.defined;
    return %() unless $buf.elems;
    return %() if $buf.elems > $max-bytes;
    my $head = $buf.head(BINARY-SNIFF);
    return %() if $head.list.first({ $_ == 0 }).defined;
    my Str $text = try { $buf.decode('utf-8') } // '';
    return %() unless $text.chars;
    %(text => $text);
}

# per-file worker for find-text：返回该文件的命中行 List（空 List = 不匹配）。
sub process-text-file(
    IO::Path $p,
    IO::Path $root,
    %s,
    $rx,
    $rx-name,
    $rx-path,
    --> List
) {
    my ($ok, Str $rel) = file-match($p, $root, %s, $rx-name, $rx-path);
    return ().List unless $ok;
    my %read = read-text($p, %s<max-bytes>);
    return ().List unless %read<text>:exists;
    my Str $text = %read<text>;
    # 1.53.0：先匹配再建行表 —— 未命中文件（绝大多数）不必为整份文本
    # 扫一遍 `\n` 建 @starts；以前每个文件都先建表，纯浪费。
    my @hits = content-hits($text, %s, $rx);
    return ().List unless @hits.elems;
    # 1.29.1：行起始不能用 `indices("\n")` —— NFG 把 `\r\n` 组合成单个
    # grapheme，CRLF 文件（Windows 常见）里 `indices("\n")` 漏掉 CRLF 的行
    # 分隔，所有命中归到第 1 行（rows=1）。`match(/\n/, :g)` 能匹配组合里
    # 的 \n，`.from` 与 `index()` 同是 grapheme 坐标，+1 即下一行起始。
    my @starts = (0, |$text.match(/ \n /, :g).map({ $_.from + 1 }));
    my %seen;
    my @out;
    for @hits -> %hit {
        my Int $line = line-of(@starts, %hit<from>).Int;
        next if %seen{$line}++;
        @out.push: %(
            path => $rel,
            line => $line,
            text => line-text($text, @starts, $line),
        );
    }
    @out.List;
}

# 1.53.0 / ADR-0107：native 字面量扫描资格。
# 正则 / 含换行的字面量 / 可能触发 Unicode 大小写折叠的非 ASCII 字符都退回
# Raku 引擎，保证语义与旧实现一致；ASCII 与无大小写变体的字符（中文等）走 C。
sub needle-native-ok(%s --> Bool) {
    return False if %s<text-regex>;
    my Str $needle = %s<text>;
    return False unless $needle.chars;
    return False if $needle.contains(/<[\r\n]>/);
    return False if $needle.contains("\0");
    if %s<ignore-case> {
        for $needle.comb -> $c {
            return False if $c.ord >= 128 && $c.lc ne $c.uc;
        }
    }
    True;
}

# native 单文件扫描 → 行记录 List；native 失败返回 Nil（调用方降级纯 Raku）。
sub process-text-native(Str $rootstr, Str $rel, %s, Bool $ready --> Any) {
    my $flat = Rakuish::Search::Native::scan-file(
        $rootstr ~ '/' ~ $rel, %s<text>,
        :ignore-case(%s<ignore-case>), :word(%s<word>),
        :max-bytes(%s<max-bytes>), :ready($ready));
    return Nil unless $flat.defined;
    my @out;
    my Int $half = $flat.elems div 2;
    for ^$half -> $i {
        @out.push: %(
            path => $rel,
            line => $flat[$i * 2].Int,
            text => $flat[$i * 2 + 1].Str,
        );
    }
    @out.List;
}

# 单个相对路径的内容搜索：先按相对路径做文件过滤；native 可用时走 C 扫描，
# 不可用 / 调用失败则回退原 process-text-file。
sub process-text-rel(
    IO::Path $root,
    Str $rel,
    %s,
    $rx,
    $rx-name,
    $rx-path,
    Bool $native-text,
    --> List
) {
    my Str $base = rel-base($rel);
    return ().List unless file-match-strings($rel, $base, %s, $rx-name, $rx-path);
    if $native-text {
        my $rows = process-text-native($root.Str, $rel, %s, True);
        if $rows.defined {
            my @out = |$rows;
            return @out.List;
        }
    }
    process-text-file($root.add($rel), $root, %s, $rx, $rx-name, $rx-path);
}

# per-file worker for find-files（相对路径版）：返回该文件的匹配 List。
sub process-file-match-rel(Str $rel, Str $base, %s, $rx-name, $rx-path,
                           Bool $fuzzy --> List) {
    return ().List unless file-match-strings($rel, $base, %s, $rx-name, $rx-path);
    # 1.27.0：不能 `(%(...)).List` —— 那会把 Hash 拆成 Pair 列表
    # （`(%(a=>1)).List` 是 `(:a(1),)` 不是含一个 Hash 的 List）。
    # 先 push 进数组容器，再取 List，行 Hash 保持完整。
    my @row;
    if $fuzzy {
        my Real $score = fuzzy-score(%s<fuzzy>, $rel);
        return ().List unless $score > 0;
        @row.push: %(path => $rel, line => 0, text => '', score => $score);
    }
    else {
        @row.push: %(path => $rel, line => 0, text => '');
    }
    @row.List;
}

# per-file worker for find-files：返回该文件的匹配 List（空 List = 不匹配）。
sub process-file-match(IO::Path $p, IO::Path $root, %s, $rx-name, $rx-path,
                       Bool $fuzzy --> List) {
    my ($ok, Str $rel) = file-match($p, $root, %s, $rx-name, $rx-path);
    return ().List unless $ok;
    process-file-match-rel($rel, $p.basename.Str, %s, $rx-name, $rx-path, $fuzzy);
}

multi sub find-text(IO::Path $root, %spec --> List) is export {
    my %s = normalize-spec(%spec);
    return ().List unless %s<text>.chars;

    my $rx = do {
        if %s<text-regex> {
            compile-regex(%s<text>, :ignore-case(%s<ignore-case>));
        }
        elsif %s<ignore-case> {
            compile-regex(regex-escape(%s<text>), :ignore-case(True));
        }
        else {
            Any;
        }
    };
    return ().List if (%s<text-regex> || %s<ignore-case>) && !$rx.defined;

    my $rx-name = %s<name-regex> && %s<name>.chars
        ?? compile-regex(%s<name>, :ignore-case(%s<ignore-case>)) !! Any;
    my $rx-path = %s<path-regex> && %s<path>.chars
        ?? compile-regex(%s<path>, :ignore-case(%s<ignore-case>)) !! Any;
    return ().List if %s<name-regex> && %s<name>.chars && !$rx-name.defined;
    return ().List if %s<path-regex> && %s<path>.chars && !$rx-path.defined;

    my Bool $native-text = needle-native-ok(%s) && Rakuish::Search::Native::available();
    my @rels = walk-rel-paths($root, %s<max-files>, %s<hidden>);

    if RACE-ENABLED {
        # L1 并发：race 不支持提前 last，所以合并后统一 head(limit)。
        # 1.27.0：不能 `.flat` —— flat 会把每条行 Hash 拆成 Pair（map 产出的
        # 裸值不被容器包裹，flat 会继续下钻；Array 元素才会被当成原子）。
        # 双层 for + push 让 Hash 落进 Array 容器，保持完整（t/119 行记录
        # 曾因此字段散落、出 Nil 警告）。
        my @all;
        for @rels.race(batch => RACE-BATCH) -> $rel {
            for process-text-rel($root, $rel, %s, $rx, $rx-name, $rx-path, $native-text) -> %row {
                @all.push(%row);
            }
        }
        return @all.head(%s<limit>).List;
    }
    # 串行回退：原始 for 循环，保留 limit 提前停能力
    my @rows;
    for @rels -> $rel {
        last if @rows.elems >= %s<limit>;
        for process-text-rel($root, $rel, %s, $rx, $rx-name, $rx-path, $native-text) -> %row {
            @rows.push(%row);
            last if @rows.elems >= %s<limit>;
        }
    }
    @rows.List;
}

multi sub find-text(IO::Path $root, Str $query,
                        Int :$limit = DEFAULT-LIMIT,
                        Int :$max-files = DEFAULT-MAX-FILES,
                        Int :$max-bytes = DEFAULT-MAX-BYTES --> List) is export {
    find-text($root, %(
        text => $query,
        limit => $limit,
        'max-files' => $max-files,
        'max-bytes' => $max-bytes,
    ));
}

# 内容搜索的流式版本：串行遍历（并行 race 无法保证产出顺序，也做不了
# 逐步显示），每命中一行立刻交给 `&emit`；行记录与 find-text 同构。
# 只处理内容查询；文件名 / 路径 / 模糊查询依赖全量排序，仍走 find-files。
our sub find-text-stream(IO::Path $root, %spec, &emit --> List) is export {
    my %s = normalize-spec(%spec);
    return ().List unless %s<text>.chars;

    my $rx = do {
        if %s<text-regex> {
            compile-regex(%s<text>, :ignore-case(%s<ignore-case>));
        }
        elsif %s<ignore-case> {
            compile-regex(regex-escape(%s<text>), :ignore-case(True));
        }
        else {
            Any;
        }
    };
    return ().List if (%s<text-regex> || %s<ignore-case>) && !$rx.defined;

    my $rx-name = %s<name-regex> && %s<name>.chars
        ?? compile-regex(%s<name>, :ignore-case(%s<ignore-case>)) !! Any;
    my $rx-path = %s<path-regex> && %s<path>.chars
        ?? compile-regex(%s<path>, :ignore-case(%s<ignore-case>)) !! Any;
    return ().List if %s<name-regex> && %s<name>.chars && !$rx-name.defined;
    return ().List if %s<path-regex> && %s<path>.chars && !$rx-path.defined;

    my Bool $native-text = needle-native-ok(%s) && Rakuish::Search::Native::available();
    my @rows;
    for walk-rel-paths($root, %s<max-files>, %s<hidden>, :serial) -> $rel {
        last if @rows.elems >= %s<limit>;
        for process-text-rel($root, $rel, %s, $rx, $rx-name, $rx-path, $native-text) -> %r {
            last if @rows.elems >= %s<limit>;
            @rows.push(%r);
            try { &emit(%r) };
        }
    }
    @rows.List;
}

multi sub find-files(IO::Path $root, %spec --> List) is export {
    my %s = normalize-spec(%spec);
    return ().List if %s<text>.chars;   # 有 text 字段时走 find-text

    my $rx-name = %s<name-regex> && %s<name>.chars
        ?? compile-regex(%s<name>, :ignore-case(%s<ignore-case>)) !! Any;
    my $rx-path = %s<path-regex> && %s<path>.chars
        ?? compile-regex(%s<path>, :ignore-case(%s<ignore-case>)) !! Any;
    return ().List if %s<name-regex> && %s<name>.chars && !$rx-name.defined;
    return ().List if %s<path-regex> && %s<path>.chars && !$rx-path.defined;

    my Bool $fuzzy = %s<fuzzy>.chars > 0;

    # race batch：find-files 不读文件，纯 glob 过滤，batch 可以更大
    my Int $fbatch = RACE-ENABLED ?? (RACE-BATCH * 2) !! 0;
    my @rels = walk-rel-paths($root, %s<max-files>, %s<hidden>);

    my @out = do {
        if RACE-ENABLED {
            # 1.27.0：同 find-text —— `.flat` 会把每条行 Hash 拆成 Pair，
            # 改用双层 for + push 保持行记录完整。
            my @par;
            for @rels.race(batch => $fbatch) -> $rel {
                for process-file-match-rel($rel, rel-base($rel), %s, $rx-name, $rx-path, $fuzzy) -> %row {
                    @par.push(%row);
                }
            }
            @par
        }
        else {
            my @serial;
            for @rels -> $rel {
                for process-file-match-rel($rel, rel-base($rel), %s, $rx-name, $rx-path, $fuzzy) -> %row {
                    @serial.push(%row);
                }
            }
            @serial
        }
    };

    my @sorted = $fuzzy
        ?? @out.sort({ -.<score> })
        !! @out.sort({ .<path> });
    @sorted.head(%s<limit>).List;
}

multi sub find-files(IO::Path $root, Str $query,
                         Int :$limit = DEFAULT-LIMIT,
                         Int :$max-files = DEFAULT-MAX-FILES --> List) is export {
    find-files($root, %(fuzzy => $query, limit => $limit, 'max-files' => $max-files));
}

# ── ripgrep 引擎 ─────────────────────────────────────────────────────

# 1.24.9：Windows 上环境变量的键是 `Path`（Rakudo 的 `%*ENV` 大小写敏感，
# `%*ENV<PATH>` 返回 Nil），原来直接读 PATH 会让 rg 探测恒为空——装了
# ripgrep 也只会走内置引擎。与 `Rakuish::Sys.env-var` 同一处理；本模块
# 不 use Sys（t/52 裸加载约束），自带最小实现。
my sub env-var(Str $name --> Str) {
    my $v = %*ENV{$name};
    return $v.Str if $v.defined;
    return '' unless $*DISTRO.is-win;
    my Str $want = $name.lc;
    for %*ENV.keys -> $k {
        next unless $k.Str.lc eq $want;
        my $x = %*ENV{$k};
        return $x.Str if $x.defined;
    }
    '';
}

our sub rg-executable() is export {
    my Str $bin = env-var('RAKUISH_SEEK_RG').trim;
    if $bin.chars {
        my $p = IO::Path.new($bin);
        return $p if (try { $p.e && ($*DISTRO.is-win || $p.x) });
        return Nil;
    }

    my Str $sep  = $*DISTRO.is-win ?? ';' !! ':';
    my Str $name = $*DISTRO.is-win ?? 'rg.exe' !! 'rg';
    for env-var('PATH').split($sep) -> $d {
        next unless $d.Str.chars;
        my $p = IO::Path.new($d.Str).add($name);
        return $p if (try { $p.e && ($*DISTRO.is-win || $p.x) });
    }
    Nil;
}

# ── 后端注册表（1.25.0 / ADR-0090）────────────────────────────────────

# 后端模块一律**运行时** `require`：`Rakuish::Search` 不 `use` 任何后端，
# 装没装 ripgrep / rak 都不影响本模块被加载（t/52 的裸加载约束）。
my %BACKENDS;

our sub backend-for(Str $name --> Any) is export {
    return %BACKENDS{$name} if %BACKENDS{$name}:exists;
    # 1.34.0 / M6：静态字面量 require 分支（Reku 静态可达集可解析，不产生 unresolved）。
    my $be = try {
        given $name {
            when 'rg' {
                require Rakuish::Search::Ripgrep;
                ::("Rakuish::Search::Ripgrep").new;
            }
            when 'rak' {
                require Rakuish::Search::Rak;
                ::("Rakuish::Search::Rak").new;
            }
            default {
                require Rakuish::Search::Builtin;
                ::("Rakuish::Search::Builtin").new;
            }
        }
    };
    %BACKENDS{$name} = $be // Nil;
    $be;
}

our sub detect-engine(--> Str) is export {
    my Str $forced = env-var('RAKUISH_SEEK_ENGINE').trim.lc;
    return $forced if $forced (elem) < builtin rg rak >;
    return 'rg' if rg-executable().defined;
    # `rak` 是纯 Raku 的可选模块（zef:lizmat），没有可执行文件可查：
    # 只有真的能加载它时才认。探测本身是惰性的、失败后不会重试。
    my $rak-be = backend-for('rak');
    return 'rak' if $rak-be.defined && $rak-be.available;
    'builtin';
}

# 供测试断言：把 spec 翻译成 rg 参数（不启动进程）。
our sub rg-args(%spec --> List) is export {
    my %s = normalize-spec(%spec);
    my @a = (
        '--vimgrep', '--no-heading', '--color', 'never',
        '--max-filesize', %s<max-bytes>.Str, '--no-messages',
    );
    @a.push(%s<ignore-case> ?? '-i' !! '-s');
    @a.push('--glob-case-insensitive') if %s<ignore-case>;
    @a.push('-w') if %s<word>;
    @a.push('--hidden') if %s<hidden>;
    @a.push('-F') unless %s<text-regex>;
    @a.push('-e', %s<text>);
    for @(%s<exts>) -> $e {
        @a.push('--glob', '*.' ~ $e);
    }
    if %s<name>.chars && !%s<name-regex> {
        my Str $n = %s<name>;
        @a.push('--glob', name-has-glob($n) ?? $n !! '*' ~ $n ~ '*');
    }
    @a.push('--glob', %s<glob>) if %s<glob>.chars;
    @a.push('--', '.');
    @a.List;
}

sub rg-row-allowed(Str $path, %s, $rx-name, $rx-path --> Bool) {
    my Str $base = $path.IO.basename.Str;
    if %s<name>.chars && %s<name-regex> {
        return False unless $rx-name.defined && ($base ~~ $rx-name);
    }
    if %s<path>.chars {
        if %s<path-regex> {
            return False unless $rx-path.defined && ($path ~~ $rx-path);
        }
        else {
            return False unless %s<ignore-case> ?? $path.lc.contains(%s<path>.lc) !! $path.contains(%s<path>);
        }
    }
    True;
}

# 单行 `--vimgrep` 输出 → 行记录；格式不符或被过滤时返回空 Hash。
# rg-find（收完再解析）与 rg-stream（边收边解析）共用，避免两套解析漂移。
sub rg-row(Str $ln, %s, $rx-name, $rx-path --> Hash) {
    return %() unless $ln ~~ /^ (.*?) ':' (\d+) ':' (\d+) ':' (.*) $/;
    # 1.24.9：先把捕获存下来再动字符串。原来在 `subst`（内部又一次匹配）
    # 之后才读 `$1` / `$3`，此时 `$/` 已被替换，捕获全成 Nil——每行都退化成
    # `line => 0, text => ''`，等于只剩文件路径。
    my Str $raw  = ~$0;
    my Int $no   = +$1;
    my Str $body = ~$3;
    my Str $path = $raw.subst(/^ '.' <[\\\/]>/, '').subst('\\', '/', :g);
    return %() unless rg-row-allowed($path, %s, $rx-name, $rx-path);
    %(path => $path, line => $no, text => clip($body));
}

our sub rg-find(IO::Path $root, %spec --> Any) is export {
    my %s = normalize-spec(%spec);
    my $bin = rg-executable();
    return Any unless $bin.defined;

    # 1.27.0：Windows 上 Proc::Async 的 `:cwd` 失效——子进程落在**进程 cwd**，
    # rg 的 `-- .` 会搜错目录、返回项目文件的行记录（t/119 的 fake-rg 测试
    # 在 Windows 被跳过，没拦住）。用 `temp $*CWD` 兜底：子进程继承启动时
    # 的 $*CWD，动态作用域只在 rg-find 内，返回即恢复；POSIX 上 `:cwd` 正常，
    # 双保险无副作用。
    temp $*CWD = $root;
    my $proc = try { Proc::Async.new(~$bin, |rg-args(%s), :cwd($root)) };
    return Any unless $proc.defined;

    # 1.24.9：tap 必须在 `start` **之前**同步完成。原来把 stdout/stderr 的
    # 读取放在 `start { react { ... } }` 里，与 `$proc.start` 竞争；Rakudo
    # 会抛「you must tap stdout before running the process」，Windows 上异步块
    # 先起跑就命中——rg 输出漏到终端、rg-find 返回 Any 并静默回落内置引擎。
    my Buf $buf = Buf.new;
    my Bool $full = False;
    my $drained = Promise.new;
    $proc.stdout(:bin).tap(
        -> $chunk {
        if !$full && $buf.elems + $chunk.elems <= RG-MAX-BUF {
            $buf.append($chunk);
        }
        else {
            $full = True;
            try { $proc.kill };
        }
    },
        done => { $drained.keep },
        quit => { $drained.keep },
    );
    # 1.29.1：quit 回调必须收异常参数——Supply 的 quit 会带异常进来，
    # 0 参块 `quit => -> { }` 在 rg 启动失败（如 root 是单文件、rg 报错）时
    # 抛「Too many positionals passed; expected 0 arguments but got 1」，
    # 异步线程崩溃导致整个 seek 炸掉（DSL `seek('test.log', ...)` 必现）。
    $proc.stderr(:bin).tap(-> $chunk { }, done => -> { }, quit => -> $e { });

    my $run = try { $proc.start };
    return Any unless $run.defined;

    my Bool $finished = False;
    try {
        await Promise.anyof($drained, Promise.in(SEEK-TIMEOUT));
        $finished = $drained.status ~~ Kept;
    }
    unless $finished {
        try { $proc.kill };
        try { await Promise.anyof($drained, Promise.in(2)) };
        return Any;
    }

    # 1.24.9：`$run.result` 在 Rakudo 2025.12+ 里是 `Proc` 对象，不是 Int
    # （旧写法 `.result.Int` 会抛错 → `$done` 变 Broken → 恒判失败并回落内置
    # 引擎，用户看到的就是「装了 rg 也没走 rg」）。退出码从 `.exitcode` 取；
    # 1 表示「无匹配」，照常按空结果返回，不当失败。
    my $done = $run.then({
        if .status == Kept {
            my $r = .result;
            $r.defined
                ?? (($r.^can('exitcode') ?? $r.exitcode !! $r.Int) // 2)
                !! 2;
        }
        else { 2 }
    });
    try { await Promise.anyof($done, Promise.in(1)) };
    my Int $code = $done.status ~~ Kept ?? $done.result.Int !! 2;
    return Any if $code > 1;

    my Str $out = try { $buf.decode('utf-8') } // '';
    my $rx-name = %s<name-regex> && %s<name>.chars
        ?? compile-regex(%s<name>, :ignore-case(%s<ignore-case>)) !! Any;
    my $rx-path = %s<path-regex> && %s<path>.chars
        ?? compile-regex(%s<path>, :ignore-case(%s<ignore-case>)) !! Any;

    my @rows;
    for $out.lines -> $ln {
        last if @rows.elems >= %s<limit>;
        my %row = rg-row($ln, %s, $rx-name, $rx-path);
        next unless %row;
        @rows.push(%row);
    }
    @rows.List;
}

# 流式 rg：边收 stdout 边解析，命中一行就交给 `&emit`（终端逐行显示）。
# 返回已产出的行记录；rg 起不来 / 超时 / 报错且**一行都没出**时返回 Any，
# 让门面回落内置引擎（已经出过行就不回退，避免重复显示）。
our sub rg-stream(IO::Path $root, %spec, &emit --> Any) is export {
    my %s = normalize-spec(%spec);
    my $bin = rg-executable();
    return Any unless $bin.defined;

    # 与 rg-find 同一套 Windows `:cwd` 兜底。
    temp $*CWD = $root;
    my $proc = try { Proc::Async.new(~$bin, |rg-args(%s), :cwd($root)) };
    return Any unless $proc.defined;

    my $rx-name = %s<name-regex> && %s<name>.chars
        ?? compile-regex(%s<name>, :ignore-case(%s<ignore-case>)) !! Any;
    my $rx-path = %s<path-regex> && %s<path>.chars
        ?? compile-regex(%s<path>, :ignore-case(%s<ignore-case>)) !! Any;
    return Any if %s<name-regex> && %s<name>.chars && !$rx-name.defined;
    return Any if %s<path-regex> && %s<path>.chars && !$rx-path.defined;

    # 异步 tap 只负责把行塞进 Channel，解析 / 显示都在主线程做：
    # 直接在线程里写终端（尤其经 chunk 协议帧）容易与主线程输出交错。
    my $ch = Channel.new;
    my Bool $closed = False;
    $proc.stdout.tap(
        -> Str $ln { $ch.send($ln) },
        done => { $closed = True; $ch.close },
        quit => -> $e { $closed = True; $ch.close },
    );
    $proc.stderr.tap(-> $c { }, done => -> { }, quit => -> $e { });

    my $run = try { $proc.start };
    return Any unless $run.defined;

    my @rows;
    my Bool $timed-out = False;
    my Instant $t0 = now;
    loop {
        if @rows.elems >= %s<limit> {
            try { $proc.kill };
            last;
        }
        my $ln = $ch.poll;
        if $ln.defined {
            my %row = rg-row($ln.Str, %s, $rx-name, $rx-path);
            if %row {
                @rows.push(%row);
                try { &emit(%row) };
            }
            next;
        }
        last if $closed;
        if (now - $t0) > SEEK-TIMEOUT {
            $timed-out = True;
            try { $proc.kill };
            last;
        }
        sleep 0.01;
    }
    # kill 之后 Channel 里可能还剩几行，排空（不多于 limit）。
    while @rows.elems < %s<limit> {
        my $ln = $ch.poll;
        last unless $ln.defined;
        my %row = rg-row($ln.Str, %s, $rx-name, $rx-path);
        next unless %row;
        @rows.push(%row);
        try { &emit(%row) };
    }

    my Int $code = 0;
    try {
        await Promise.anyof($run, Promise.in(2));
        if $run.status ~~ Kept {
            my $r = $run.result;
            $code = $r.defined
                ?? (($r.^can('exitcode') ?? $r.exitcode !! $r.Int) // 2)
                !! 2;
        }
    }
    return Any if ($timed-out || $code > 1) && @rows.elems == 0;
    @rows.List;
}

# ── 统一入口 ─────────────────────────────────────────────────────────

our sub search(IO::Path $root, %spec, Str :$engine = '' --> List) is export {
    my %s = normalize-spec(%spec);
    %s<engine> = $engine if $engine.chars;

    # 1.29.1：单文件 root 统一转父目录 + 隐式 name 过滤（与命令层 !cmd-seek
    # 同口径）。之前只在命令层做：`seek t:TVB test.log` 由 Session::Search
    # 转成 root=父目录+name，而 DSL `seek('test.log', %(...))` 直接传文件，
    # rg-find / 内置引擎的 walk-files 都不认单文件 → 0 结果（且 rg 报错触发
    # stderr quit）。这里门面统一处理，两个入口行为一致。
    # 同时把 max-bytes 抬到文件大小：用户显式指定单个文件，1 MiB 的
    # max-bytes 防的是目录遍历吞大文件，单文件场景不适用——否则 21 MB 的
    # test.log 被 rg --max-filesize 1MiB 静默跳过，`seek t:TVB test.log`
    # 0 结果而 `! rg TVB test.log`（显式文件参数绕过限制）能搜到。
    my IO::Path $r = $root;
    if $root.f {
        $r = $root.parent // $*CWD.IO;
        unless %s<name>.chars || %s<glob>.chars {
            %s<name> = $root.basename.Str;
            %s<name-regex> = False;
        }
        my Int $sz = try { $root.s.Int } // 0;
        %s<max-bytes> = $sz max %s<max-bytes>;
    }

    my Str $use = %s<engine> eq 'auto' ?? detect-engine() !! %s<engine>;
    my $be = backend-for($use);
    if $be.defined && $be.available && $be.supports(%s) {
        my $rows = try { $be.search($r, %s) };
        if $rows.defined {
            return normalize-rows($rows, $use);
        }
    }
    # 后端不可用 / 不支持这组过滤条件 / 运行失败：静默回落内置引擎
    # （与 1.24.x 的 rg 口径一致；--engine flag 已砍掉，内部自动降级）。
    my @rows = %s<text>.chars ?? find-text($r, %s) !! find-files($r, %s);
    # 1.30.1：回落时 engine 字段标 `builtin`，不标 detect-engine()。
    # 原写法在装有 rak / rg 的环境会把「实际跑内置」标成 rak/rg —— engine
    # 字段撒谎（t/119 在 WSL 实测：装了 rak 后 detect-engine()=rak，回落
    # 行 engine='rak'）。builtin 是这段代码真正执行的内置 find-*。
    normalize-rows(@rows, 'builtin');
}

# 流式搜索门面：与 search 同口径的引擎选择 / 单文件归一，但命中行边搜边
# 交给 `&emit`（终端逐行显示）。返回完整行记录（与 search 结果一致），
# 调用方拿它构造 Result.value。非内容查询无法边排队边排序，仍等全量后
# 逐条 emit。
our sub search-each(
    IO::Path $root,
    %spec,
    &emit,
    Str :$engine = '',
    --> List
) is export {
    my %s = normalize-spec(%spec);
    %s<engine> = $engine if $engine.chars;

    my IO::Path $r = $root;
    if $root.f {
        $r = $root.parent // $*CWD.IO;
        unless %s<name>.chars || %s<glob>.chars {
            %s<name> = $root.basename.Str;
            %s<name-regex> = False;
        }
        my Int $sz = try { $root.s.Int } // 0;
        %s<max-bytes> = $sz max %s<max-bytes>;
    }

    if %s<text>.chars {
        my Str $use = %s<engine> eq 'auto' ?? detect-engine() !! %s<engine>;
        if $use eq 'rg' {
            my $rows = rg-stream($r, %s, &emit);
            return normalize-rows($rows, 'rg') if $rows.defined;
        }
        elsif $use eq 'rak' {
            my $be = backend-for('rak');
            if $be.defined && $be.available && $be.supports(%s) {
                my $rows = try { $be.search($r, %s) };
                if $rows.defined {
                    my @n = normalize-rows($rows, 'rak');
                    for @n -> %row { try { &emit(%row) } }
                    return @n.List;
                }
            }
        }
        # rg 起不来 / rak 不可用 / 指定 builtin：串行内置引擎边搜边出。
        my @rows = find-text-stream($r, %s, &emit);
        return normalize-rows(@rows, 'builtin');
    }

    # 文件名 / 路径 / 模糊：排序依赖全集，先算完再逐条 emit。
    my @rows = search($r, %s);
    for @rows -> %row { try { &emit(%row) } }
    @rows.List;
}

# 统一字段装配：门面层是唯一出口，保证所有后端 / 所有查询模式
# 返回的每条 Hash 都有相同字段（path / line / text / engine / score）。
# 三个内置 find-* 函数只负责搜，不塞 score；后端返回不保证完整。
sub normalize-rows(@raw, Str $engine --> List) {
    @raw.map(-> %r {
        %(
            path   => (%r<path> // '').Str,
            line   => (%r<line> // 0).Int,
            text   => (%r<text> // '').Str,
            engine => $engine,
            score  => (%r<score> // 0).Num,
        )
    }).List;
}

# 1.27.0：返回 Result 而不是裸 List。方便放进 Rakuish stream 链：
#   stream(seek($root, %(text => 'Needle')).value).sort-by('path').table
# Result 类不依赖 Search（循环已破），所以这里顶层 use 安全。
# $root 用 IO::Path(Str) 收窄：REPL 里 `seek(".", %(...))` 直接可用。
use Rakuish::Result;
our sub seek(
    IO::Path(Str) $root,
    %spec,
    Str :$engine = '',
    --> Rakuish::Result::Result
) is export {
    my @rows = search($root, %spec, :engine($engine));
    Rakuish::Result::Result.new(:ok, :op<seek>, :value(@rows.List));
}

# 1.29.0：`文件:行:列` 定位规格解析（从 Shell 的私有方法提升为公共函数，
# REPL 命令层与 DSL 层共用同一套语法）。`$sys` 只用来 resolve 验证左侧
# 是真实普通文件——不引入 Rakuish::Sys 依赖，参数无类型标注（t/52 裸加载）。
# 返回五元组 (file, from-line, to-line, col-from, col-to)；0 = 未指定；
# 左侧解析不出真实普通文件时返回空列表（调用方回退整份读取）。
# Windows 盘符自带冒号，所以**从右侧**解析；只有左侧能解析成真实的普通文件
# 时才按定位处理，否则整体仍当路径（保持原来的报错）。
our sub split-loc($sys, Str $arg --> List) is export {
    if $arg ~~ /^ (.*) ':' (\d+) ':' (\d+) '-' (\d+) ':' (\d+) $/ {
        my $p = try { $sys.resolve(~$0) };
        return () unless $p.defined && $p.f;
        return ($p, $1.Int, $3.Int, $2.Int, $4.Int);
    }
    if $arg ~~ /^ (.*) ':' (\d+) ':' (\d+) '-' (\d+) $/ {
        my $p = try { $sys.resolve(~$0) };
        return () unless $p.defined && $p.f;
        return ($p, $1.Int, $1.Int, $2.Int, $3.Int);
    }
    if $arg ~~ /^ (.*) ':' (\d+) ':' (\d+) $/ {
        my $p = try { $sys.resolve(~$0) };
        return () unless $p.defined && $p.f;
        return ($p, $1.Int, $1.Int, $2.Int, 0);
    }
    if $arg ~~ /^ (.*) ':' (\d+) [ '-' (\d+) ]? $/ {
        my Str $left = ~$0;
        return () unless $left.chars;
        my $p = try { $sys.resolve($left) };
        return () unless $p.defined && $p.f;
        my Int $from = $1.Int;
        my Int $to   = $2.defined ?? $2.Int !! $from;
        return ($p, $from, $to, 0, 0);
    }
    return ();
}

# 1.24.2：`path:line` 定位片段。`from` / `to` 行号从 1 起；默认上下各 5 行。
# 直接按行号惰性读，不受 `read()` 的 1 MiB 上限影响（定位大文件里的某一行
# 不应该先整份读进来）。输出带行号，便于和 `seek` 的 `path:line` 对齐。
our sub snippet(IO::Path $file, Int $from, Int $to = 0, Int :$context = 5,
                Str :$enc = 'utf-8',
                Int :$col-from = 1, Int :$col-to = 0 --> Str) is export {
    my Int $a = $from < 1 ?? 1 !! $from;
    my Int $b = $to < 1 ?? $a !! $to;
    my Int $lo = max(1, min($a, $b) - $context);
    my Int $hi = max($a, $b) + $context;
    my Int $cf = $col-from < 1 ?? 1 !! $col-from;
    my Int $ct = $col-to   < 1 ?? 0 !! $col-to;

    my Str $e = $enc.lc.trim;
    $e = 'gb18030'
        if $e eq 'gbk' | 'gbk-18030' | 'cp936' | 'windows-936' | 'ms936';
    $e = 'utf-8' unless $e.chars;

    my @out;
    my Int $i = 0;
    for $file.lines(:enc($e)) -> Str $l {
        $i++;
        last if $i > $hi;
        if $i >= $lo {
            # 列切片（1-based 码点）只作用于定位行（from..to），上下文行
            # （±context）保持整行 —— `read('a.txt:2:2')` 应精确取第 2 行
            # 第 2 列，而不是把第 1/3 行也切成第 2 列（1.29.0 修正）。
            # $col-from=1, $col-to=0 → 保留整行。
            my Str $line = $l;
            if ($cf > 1 || $ct > 0) && $i >= min($a, $b) && $i <= max($a, $b) {
                my Int $lenc = $l.codes;
                my Int $end;
                if $ct == 0 { $end = $cf }
                elsif $ct < $cf { $end = $lenc }
                else { $end = min($ct, $lenc) }
                $line = $l.substr($cf - 1, max(0, $end - $cf + 1));
            }
            @out.push("{$i.fmt('%6d')}\t{$line}");
        }
    }
    @out.join("\n");
}
