# Rakuish::REPL::Shell::PathNative::Bindings — C 库 NativeCall 绑定
#
# 设计（1.51.0）：
#   - is native() 必须编译期字面量，库路径硬编码开发目录
#   - 安装期（raku-pm install 后）DLL/so 不在开发目录 → NativeCall 首次调用抛错
#   - 主模块 PathNative 用 try require 加载本模块，失败自动降级纯 Raku
#   - 开发期跑通即可；安装期享受不到加速但不会崩（降级到 11.6s 纯 Raku）
#
# 后续改进方向：
#   - 用 ExtUtils::Library 探测 site 前缀的 resources 目录
#   - 或用 Rust + cbindgen 编 C ABI 兼容库，避免 NativeCall 路径限制

unit module Rakuish::REPL::Shell::PathNative::Bindings;

use NativeCall;

# 开发期库路径（硬编码；安装期找不到则降级）
# 仓库根 = 本模块往上 5 层（PathNative → Shell → REPL → Rakuish → lib → 根）
# native 库在仓库根的 resources/ext/native/pathscan/
constant $LIB = $*DISTRO.is-win
    ?? 'C:\Users\Administrator\rakuish\resources\ext\native\pathscan\rakuish_pathscan'
    !! 'C:\Users\Administrator\rakuish\resources\ext\native\pathscan\librakuish_pathscan';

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
