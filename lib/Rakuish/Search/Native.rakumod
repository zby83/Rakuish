# Rakuish::Search::Native — 搜索 native 库入口（1.53.0 / ADR-0107）
#
# 包装 ext/native/search/librakuish_search（C 库）：
#   · walk-rel-paths —— 目录遍历，返回相对路径（正斜杠分隔）List[Str]
#   · scan-file      —— 单文件字面量扫描，返回扁平的 (行号, 行文本) 列表
#   · list-dir       —— 单层目录枚举，返回扁平的 (名称, 'd'|'f') 列表
#   · fuzzy-words    —— 批量模糊词筛选（打分+去重+排序+截断）
#
# C 输出写入 Raku 侧 Buf（NUL 分隔、UTF-8），不跨 DLL 返回需释放的堆内存。
# 加载失败 / 被 RAKUISH_SEEK_NATIVE=0 关闭 / 调用抛错时返回 Nil，
# 调用方（Search.rakumod）见 Nil 走纯 Raku 原逻辑，行为不变。

unit module Rakuish::Search::Native;

use NativeCall;

my $LOADED = False;
my $LOADING = False;   # require 期间二次进入（递归加载）直接报未就绪，避免死锁

sub _ensure-loaded(--> Bool) {
    return True if $LOADED;
    return False if $LOADING;
    $LOADING = True;
    try {
        require Rakuish::Search::Native::Bindings;
        CATCH { $LOADING = False; return False; }
    }
    $LOADING = False;
    $LOADED = True;
    True;
}

our sub enabled(--> Bool) {
    my Str $v = (%*ENV<RAKUISH_SEEK_NATIVE> // '').Str.trim.lc;
    return False if $v ~~ /^ [ '0' | 'off' | 'false' | 'no' ] $/;
    True;
}

our sub available(--> Bool) {
    enabled() && _ensure-loaded();
}

# 解码 C 写入 Buf 的 NUL 分隔 UTF-8 字符串列表（末尾 NUL 产生的空项丢弃）。
sub decode-nul-list(Buf $buf, Int $n --> List) {
    return ().List unless $n > 0;
    my Str $s = $buf.subbuf(0, $n).decode('utf-8');
    my @parts = $s.split("\0");
    @parts.pop if @parts && @parts[*-1] eq '';
    @parts.List;
}

# 批量模糊词筛选（与 Complete.fuzzy-words 的子序列分支对齐）：
# 返回按 (rank, 字典序) 排序、去重、截断 50 条的候选 List；
# native 不可用 / 调用失败返回 Nil。
our sub fuzzy-words(Str $needle, @cands, Int :$limit = 50,
                    Bool :$ready = False --> Any) {
    return Nil unless $ready || available();
    return ().List unless $needle.chars && @cands.elems;

    my $blob = Buf.allocate(0);
    for @cands -> $c {
        $blob.append($c.Str.encode('utf-8'));
        $blob.append(0);
    }
    my int64 $nlen = $needle.encode('utf-8').elems;
    my int64 $need;
    try {
        $need = Rakuish::Search::Native::Bindings::fuzzy-words(
            $needle, $nlen, $blob, $blob.elems, Buf.allocate(0), 0);
        CATCH { default { return Nil; } }
    }
    return ().List if $need <= 0;

    my Int $cap = $need.Int;
    my Buf $buf = Buf.allocate($cap);
    my int64 $got;
    for ^3 {
        try {
            $got = Rakuish::Search::Native::Bindings::fuzzy-words(
                $needle, $nlen, $blob, $blob.elems, $buf, $cap);
            CATCH { default { return Nil; } }
        }
        last if $got <= $cap;
        $cap = $got.Int;
        $buf = Buf.allocate($cap);
    }
    return ().List if $got <= 0;
    decode-nul-list($buf, $got.Int).head($limit).List;
}

# 目录遍历：root 为字符串路径；成功返回相对路径 List[Str]（可能为空），
# native 不可用 / 失败返回 Nil。
our sub walk-rel-paths(Str $root, Int $max, Bool $hidden,
                       Bool :$ready = False --> Any) {
    return Nil unless $ready || available();

    my int64 $need;
    try {
        $need = Rakuish::Search::Native::Bindings::walk-files(
            $root, $max.Int, ($hidden ?? 1 !! 0), Buf.allocate(0), 0);
        CATCH { default { return Nil; } }
    }
    return ().List if $need <= 0;

    # 两阶段：先问所需字节数，再填 Buf；目录在两阶段间变化导致变大时重试。
    my Int $cap = $need.Int;
    my Buf $buf = Buf.allocate($cap);
    my int64 $got;
    loop (my Int $attempt = 0; $attempt < 3; $attempt++) {
        try {
            $got = Rakuish::Search::Native::Bindings::walk-files(
                $root, $max.Int, ($hidden ?? 1 !! 0), $buf, $cap);
            CATCH { default { return Nil; } }
        }
        last if $got <= $cap;
        $cap = $got.Int;
        $buf = Buf.allocate($cap);
    }
    return ().List if $got <= 0;
    decode-nul-list($buf, $got.Int);
}

# 单文件字面量扫描：返回扁平 List (line1, text1, line2, text2, ...)；
# 文件无命中 / 过大 / 二进制 / 非法 UTF-8 返回空 List；
# native 不可用 / 失败返回 Nil（调用方降级纯 Raku）。
our sub scan-file(
    Str $path,
    Str $needle,
    Bool :$ignore-case = False,
    Bool :$word = False,
    Int :$max-bytes = 1_048_576,
    Bool :$ready = False,
    --> Any
) {
    return Nil unless $ready || available();
    return Nil unless $needle.chars;

    my int64 $nlen  = $needle.encode('utf-8').elems;
    my int64 $flags = ($ignore-case ?? 1 !! 0) + ($word ?? 2 !! 0);
    my int64 $need;
    try {
        $need = Rakuish::Search::Native::Bindings::scan-file(
            $path, $needle, $nlen, $flags, $max-bytes.Int, Buf.allocate(0), 0);
        CATCH { default { return Nil; } }
    }
    return ().List if $need <= 0;

    my Int $cap = $need.Int;
    my Buf $buf = Buf.allocate($cap);
    my int64 $got;
    loop (my Int $attempt = 0; $attempt < 3; $attempt++) {
        try {
            $got = Rakuish::Search::Native::Bindings::scan-file(
                $path, $needle, $nlen, $flags, $max-bytes.Int, $buf, $cap);
            CATCH { default { return Nil; } }
        }
        last if $got <= $cap;
        $cap = $got.Int;
        $buf = Buf.allocate($cap);
    }
    return ().List if $got <= 0;

    my @parts = decode-nul-list($buf, $got.Int);
    my @out;
    my Int $half = @parts.elems div 2;
    for ^$half -> $i {
        @out.push(@parts[$i * 2].Int, @parts[$i * 2 + 1].Str);
    }
    @out.List;
}

# 单层目录枚举：返回扁平 List (name1, 'd'|'f', name2, ...)；
# 目录不可打开 / native 不可用时返回 Nil（调用方降级纯 Raku）。
our sub list-dir(Str $path, Bool $all = False, Bool :$ready = False --> Any) {
    return Nil unless $ready || available();

    my int64 $flag = $all ?? 1 !! 0;
    my int64 $need;
    try {
        $need = Rakuish::Search::Native::Bindings::list-dir(
            $path, $flag, Buf.allocate(0), 0);
        CATCH { default { return Nil; } }
    }
    return ().List if $need <= 0;

    my Int $cap = $need.Int;
    my Buf $buf = Buf.allocate($cap);
    my int64 $got;
    for ^3 {
        try {
            $got = Rakuish::Search::Native::Bindings::list-dir(
                $path, $flag, $buf, $cap);
            CATCH { default { return Nil; } }
        }
        last if $got <= $cap;
        $cap = $got.Int;
        $buf = Buf.allocate($cap);
    }
    return ().List if $got <= 0;

    my @parts = decode-nul-list($buf, $got.Int);
    return ().List unless @parts.elems %% 2;
    @parts.List;
}
