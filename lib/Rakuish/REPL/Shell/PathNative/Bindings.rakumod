# Rakuish::REPL::Shell::PathNative::Bindings — C 库 NativeCall 绑定
#
# 设计（1.51.3）：
#   - is native() 必须编译期字面量 → 用 $?FILE 相对定位生成常量路径
#   - 仓库布局与 raku-pm store 布局同构（根/lib/... + 根/resources/...），
#     从本模块源文件往上 6 层到根，两个位置都命中：
#       开发期：仓库根/resources/ext/native/pathscan/
#       安装期：~/.raku-pm/store/Rakuish/<ver>/resources/ext/native/pathscan/
#   - 库名 basename 不带 lib 前缀：NativeCall 在 Linux 自动拼 lib 前缀 + .so
#     后缀（传 librakuish_pathscan 会变成 liblibrakuish_pathscan.so 找不到），
#     Windows 自动补 .dll。
#   - 库找不到时 NativeCall 首次调用抛错，主模块 PathNative 用 try require
#     捕获，自动降级纯 Raku（不崩，回到慢速扫描）
#   - 注意：改本模块后若 Windows 出现 segfault，先清 lib/.precomp 再测
#     （precomp 缓存的旧库路径与新源码不一致会崩）

unit module Rakuish::REPL::Shell::PathNative::Bindings;

use NativeCall;
use Rakuish::Roots;

# 本模块在 lib/Rakuish/REPL/Shell/PathNative/Bindings.rakumod
# 1.57.0 / ADR-0111：布局感知的根（源码树往上 6 层；dev Installation site 也正确）。
constant $ROOT = Rakuish::Roots::project-root($?FILE, 6);
constant $LIB  = $ROOT.add('resources').add('ext').add('native')
    .add('pathscan').add('rakuish_pathscan').Str;

sub rakuish_path_scan(Str $path, int64 $count is rw --> CArray[Str])
    is native($LIB) { * }

sub rakuish_path_free(CArray[Str] $arr, int64 $count)
    is native($LIB) { * }

our sub scan(Str $path, int64 $count is rw --> CArray[Str]) is export {
    rakuish_path_scan($path, $count);
}

our sub free(CArray[Str] $arr, int64 $count) is export {
    rakuish_path_free($arr, $count);
}
