# Rakuish::REPL::Shell::PathNative — PATH 扫描 native 绑定入口
#
# 1.51.0：把 Shell.rakumod 的 path-scan() 从纯 Raku 实现改为优先调用
# ext/native/pathscan/librakuish_pathscan（C 库），加载失败自动降级到纯 Raku。
#
# 架构：
#   - 本模块不直接写 is native()（那是编译期绑定，无法动态降级）
#   - C 绑定在独立模块 PathNative::Bindings（库路径硬编码，is native 字面量）
#   - 本模块用 try require PathNative::Bindings，失败则 path-scan-native() 返回 Nil
#   - 调用方（Shell.rakumod）见 Nil 走纯 Raku path-scan 原逻辑
#
# 收益（Windows 原生实测）：
#   Raku 原版：8956 条（含噪声），冷启动 11.6s
#   C 库：     1677 条（纯 .exe/.bat/.cmd/.ps1/.com），冷启动 1.3s

unit module Rakuish::REPL::Shell::PathNative;

my $LOADED = False;

# 惰性 require 绑定模块；失败返回 False
sub _ensure-loaded(--> Bool) {
    return True if $LOADED;
    try {
        require Rakuish::REPL::Shell::PathNative::Bindings;
        CATCH { default { return False; } }
    }
    $LOADED = True;
    True;
}

# Raku 包装：扫 PATH 返回 List[Str]；任何失败返回 Nil（调用方降级纯 Raku）
#
# 1.51.4：WSL 也启用 native——前提是调用方（Shell.path-scan）已过滤 /mnt/
# 条目（DrvFs 9P 慢的根源）。过滤后 C 库扫 23 个本地目录 117ms，比纯 Raku
# 4 路并发还快。加载失败仍自动降级。
our sub path-scan-native(Str $path --> List) is export {
    return Nil unless _ensure-loaded();

    my int64 $count = 0;
    my $arr;
    try {
        $arr = Rakuish::REPL::Shell::PathNative::Bindings::scan($path, $count);
        CATCH { default { return Nil; } }
    }
    return Nil unless $arr.defined && $count > 0;

    my @names;
    for ^$count -> $i {
        my Str $n = $arr[$i];
        @names.push($n) if $n.defined && $n.chars;
    }
    try { Rakuish::REPL::Shell::PathNative::Bindings::free($arr, $count); CATCH { default {} } }

    @names.List;
}
