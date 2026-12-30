unit module Rakuish::Roots;

# Rakuish::Roots —— 布局感知的「我在哪」（1.57.0 / ADR-0111）
#
# 库里有多处用 `$?FILE.IO.parent.parent(...)` 推导项目根 / lib / resources。
# 那只在**源码树布局**下成立：
#   · 源码树（FileSystem 仓库 / raku-pm store 源码布局）：
#       <root>/lib/Rakuish/....rakumod      → lib = …/lib, root = …/
#   · dev Installation site（ADR-0111 的 lib/.rakuish-site）：
#       Installation 仓库把模块源文件放在 <site>/sources/<内容哈希>，
#       所以 $?FILE = <root>/lib/.rakuish-site/sources/<hash>（无扩展名），
#       「往上数 N 层」全部错位。
#
# 这里不做「数层数」，而是**沿父目录往上找锚点**：
#   · 遇到名为 `.rakuish-site` 的目录 → 它是 Installation site，lib = 它的父目录；
#   · 遇到名为 `lib` 的目录（且它下面有 Rakuish/）→ lib = 它本身。
# 找不到（例如装进 ~/.raku 的 Installation 仓库）时退回 `$file` 的固定层数结果。
#
# 所有函数都接受调用方的 `$?FILE`（Str）——常量（`constant $ROOT = …`）里也能用
# （传字面量 `$?FILE`，编译期求值）。

# 沿路径往上找 lib 目录；失败时按 $fallback-depth 从 $file 往上数。
our sub lib-dir(Str $file, Int $fallback-depth = 2 --> IO::Path) {
    my IO::Path $d = $file.IO.parent;
    loop {
        my Str $base = $d.basename.Str;
        return $d.parent if $base eq '.rakuish-site';
        return $d if $base eq 'lib' && $d.add('Rakuish').d;
        last unless $d.parent.defined && $d.parent.Str ne $d.Str;
        $d = $d.parent;
    }
    my IO::Path $f = $file.IO;
    $f = $f.parent for ^$fallback-depth;
    $f;
}

# lib 的父目录（项目根 / store 根）。$fallback-depth 是源码树布局下从 $file 到根的层数。
our sub project-root(Str $file, Int $fallback-depth = 3 --> IO::Path) {
    lib-dir($file, $fallback-depth - 1).parent;
}
