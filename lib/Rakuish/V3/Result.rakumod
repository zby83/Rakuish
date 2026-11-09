unit module Rakuish::V3::Result;

# Rakuish::V3::Result —— API v3 的类型化结果（ADR-0001）。
#
# 约定：
#   · 读 / 写 / 列目录 / stat 这类文件 API **抛异常**（Raku 风格）；
#   · rm / cp / mv 等破坏性或带 dry-run 的操作直接返回 Result；
#   · Agent 边界一律用 Sys.try-op 把异常收敛成 Result，再序列化。
#   · 这里没有 $? / $$ / $0：退出码只作为 Result.code。
#
# 与 v2 的 Rakuish::Result 完全无关：那个类吃 shell 字符串，本模块只吃 Raku 值。

# ── 异常族 ────────────────────────────────────────────────────────────
class X::Rakuish::V3 is Exception is export {
    has Str $.detail is required;
    method message(--> Str) { $!detail }
}

class X::Rakuish::V3::NotFound is X::Rakuish::V3 is export { }
class X::Rakuish::V3::Path    is X::Rakuish::V3 is export { }
class X::Rakuish::V3::Limit   is X::Rakuish::V3 is export { }
class X::Rakuish::V3::Sandbox is X::Rakuish::V3 is export { }
class X::Rakuish::V3::Exists  is X::Rakuish::V3 is export { }
class X::Rakuish::V3::Unsupported is X::Rakuish::V3 is export { }

# ── 文件元数据 ────────────────────────────────────────────────────────
class Stat is export {
    has IO::Path $.path is required;
    has Int  $.size       = 0;
    has Bool $.is-file    = False;
    has Bool $.is-dir     = False;
    has Bool $.is-symlink = False;
    has Bool $.readable   = False;
    has Bool $.writable   = False;
    has Bool $.executable = False;
    has Int  $.mode       = 0;
    has Instant $.modified;          # 取不到时保持未定义，绝不编 1970 年假值

    method type(--> Str) {
        return 'symlink' if $!is-symlink;
        return 'dir'     if $!is-dir;
        return 'file'    if $!is-file;
        'other'
    }

    method to-hash(--> Hash) {
        my %h = path       => $!path.Str,
                size       => $!size,
                type       => self.type,
                is-file    => $!is-file,
                is-dir     => $!is-dir,
                is-symlink => $!is-symlink,
                readable   => $!readable,
                writable   => $!writable,
                executable => $!executable,
                mode       => $!mode;
        %h<modified> = ~$!modified if $!modified.defined;
        %h
    }
}

# ── 写入结果 ──────────────────────────────────────────────────────────
class WriteResult is export {
    has IO::Path $.path is required;
    has Int  $.bytes  = 0;
    has Bool $.atomic = False;   # 是否真的走了 rename；Windows 覆盖降级时为 False
    has Str  $.backup = '';

    method to-hash(--> Hash) {
        my %h = path => $!path.Str, bytes => $!bytes, atomic => $!atomic;
        %h<backup> = $!backup if $!backup.chars;
        %h
    }
}

# ── 统一结果 ──────────────────────────────────────────────────────────
class Result is export {
    has Bool $.ok is required;
    has Int  $.code = 0;
    has Any  $.value;
    has Str  $.out  = '';
    has Str  $.err  = '';
    has Str  $.op   = '';
    has Duration $.elapsed;

    method Bool(--> Bool) { $!ok }                 # Raku 的 && / || 直接可用
    method lines(--> List) { $!out.lines.List }

    method to-hash(--> Hash) {
        my %h = ok => $!ok, code => $!code, out => $!out, err => $!err;
        %h<value>   = $!value   if $!value.defined;
        %h<op>      = $!op      if $!op.chars;
        %h<elapsed> = ~$!elapsed if $!elapsed.defined;
        %h
    }
}
