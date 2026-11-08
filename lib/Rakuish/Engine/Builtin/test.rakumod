unit module Rakuish::Engine::Builtin::test;

# 包名用小写，与文件名（设计文档 §14 的 test.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# test 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

class Test does Command is export {
    method name(--> Str) { 'test' }

    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);
        @a.pop if @a.elems && @a.tail eq ']';

        return (False, bad()) unless @a.elems;
        my Str $flag = @a[0];
        my Str $path = @a.elems > 1 ?? @a[1] !! '';
        my Bool $r;

        given $flag {
            when '-e' { $r = $plat.exists($path) }
            when '-f' { $r = $plat.exists($path) && !$plat.is-dir($path) }
            when '-d' { $r = $plat.is-dir($path) }
            when '-s' { $r = $plat.stat($path).size > 0 }
            when '-z' { $r = !$plat.exists($path) || $plat.read-file($path).chars == 0 }
            when '-n' { $r = $plat.exists($path) && $plat.read-file($path).chars > 0 }
            when '-r' { $r = $plat.exists($path) }
            when '-w' { $r = $plat.exists($path) }
            when '-x' { $r = $plat.is-executable($path) }
            # §7.3 字段缺失策略：`-u <id> <path>` / `-g <id> <path>`。
            # uid/gid 在 Windows 恒未定义 ⇒ 直接 False，**不崩**、也不写平台分支。
            when '-u' { $r = test-id($plat.stat(@a[2] // ''), @a[1], 'uid') }
            when '-g' { $r = test-id($plat.stat(@a[2] // ''), @a[1], 'gid') }
            when '-L' | '-h' { $r = $plat.stat($path).is-symlink }
            default {
                # 双参数形态：test A = B
                if @a.elems >= 3 && @a[1] eq '=' { $r = @a[0] eq @a[2] }
                elsif @a.elems >= 3 && @a[1] eq '!=' { $r = @a[0] ne @a[2] }
                else { $r = $plat.exists($flag) }
            }
        }
        ($r, $r ?? ok() !! ExitStatus.new(:exit-code(1)));
    }
}
