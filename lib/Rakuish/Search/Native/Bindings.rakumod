# Rakuish::Search::Native::Bindings — 搜索 native 库 NativeCall 绑定（1.53.0）
#
# 设计同 PathNative::Bindings：
#   - is native() 必须编译期字面量 → 用 $?FILE 相对定位生成常量路径
#   - 仓库布局与 raku-pm store 布局同构（根/lib/... + 根/resources/...），
#     从本模块源文件往上 5 层到根，两个位置都命中：
#       开发期：仓库根/resources/ext/native/search/
#       安装期：~/.raku-pm/store/Rakuish/<ver>/resources/ext/native/search/
#   - 库名 basename 不带 lib 前缀：NativeCall 在 Linux 自动拼 lib 前缀 + .so
#     后缀，Windows 自动补 .dll。
#   - 输出写入 Raku 侧 Buf（调用方提供容量），C 不跨 DLL 返回堆内存。
#   - 库找不到时首次调用抛错，主模块 Rakuish::Search::Native 捕获后返回 Nil，
#     调用方自动降级纯 Raku。

unit module Rakuish::Search::Native::Bindings;

use NativeCall;
use Rakuish::Roots;

# 本模块在 lib/Rakuish/Search/Native/Bindings.rakumod
# 1.57.0 / ADR-0111：布局感知的根（源码树往上 5 层；dev Installation site 也正确）。
constant $ROOT = Rakuish::Roots::project-root($?FILE, 5);
constant $LIB  = $ROOT.add('resources').add('ext').add('native')
    .add('search').add('rakuish_search').Str;

sub rakuish_walk_files(Str $root, int64 $max, int64 $hidden,
                       Blob $out, int64 $cap --> int64)
    is native($LIB) { * }

sub rakuish_scan_file(Str $path, Str $needle, int64 $needle_len,
                      int64 $flags, int64 $max_bytes,
                      Blob $out, int64 $cap --> int64)
    is native($LIB) { * }

sub rakuish_list_dir(Str $path, int64 $all,
                     Blob $out, int64 $cap --> int64)
    is native($LIB) { * }

sub rakuish_fuzzy_words(Str $needle, int64 $needle_len,
                        Blob $cands_blob, int64 $blob_len,
                        Blob $out, int64 $cap --> int64)
    is native($LIB) { * }

our sub walk-files(Str $root, int64 $max, int64 $hidden,
                   Blob $out, int64 $cap --> int64) {
    rakuish_walk_files($root, $max, $hidden, $out, $cap);
}

our sub scan-file(Str $path, Str $needle, int64 $needle_len,
                  int64 $flags, int64 $max_bytes,
                  Blob $out, int64 $cap --> int64) {
    rakuish_scan_file($path, $needle, $needle_len, $flags, $max_bytes, $out, $cap);
}

our sub list-dir(Str $path, int64 $all,
                 Blob $out, int64 $cap --> int64) {
    rakuish_list_dir($path, $all, $out, $cap);
}

our sub fuzzy-words(Str $needle, int64 $needle_len,
                    Blob $cands_blob, int64 $blob_len,
                    Blob $out, int64 $cap --> int64) {
    rakuish_fuzzy_words($needle, $needle_len, $cands_blob, $blob_len,
                        $out, $cap);
}
