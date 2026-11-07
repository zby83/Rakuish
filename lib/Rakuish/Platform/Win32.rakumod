unit module Rakuish::Platform::Win32;

use Rakuish::Platform;
use Rakuish::Platform::Base;
use Rakuish::Control;

# Win32 后端：只覆盖与通用实现不同的部分
our class Win32 is export is Base {
    method path-sep(--> Str)  { '\\' }
    method list-sep(--> Str)  { ';' }
    method exec-extensions(--> List) { ('.exe', '.bat', '.cmd', '.com') }
    method is-windows(--> Bool) { True }

    # Rakudo 在 Windows 上把 IO::Handle 传给 run(:in(...)) 会以 STATUS -16 退出，
    # 无法靠 run 做进程间管道直连；本后端声明不支持，由 Executor 降级为临时文件中转。
    method supports-native-pipe(--> Bool) { False }
    method is-case-insensitive(--> Bool) { True }

    method home-dir(--> Path) {
        my $h = %*ENV<USERPROFILE> // %*ENV<HOME> // '.';
        Path.new(str => $h);
    }

    method temp-dir(--> Path) {
        my $t = %*ENV<TEMP> // %*ENV<TMP> // '.';
        Path.new(str => $t);
    }

    # Win32 无 chmod 语义：显式空操作，而不是让调用方 try/catch
    method chmod(Str $p, Int $mode) { Nil }

    # ANSI 转义需要 SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING)。
    # v0.2 暂不注入原生调用，返回 False，由 Builtin 决定是否降级为纯文本输出。
    method enable-vt(--> Bool) { False }

    # Windows 的 stderr 在重定向场景下不是 tty；判断交给 handle 自身
    method term-width(--> Int) {
        my $c = %*ENV<COLUMNS>;
        return $c.Int if $c.defined && $c ~~ /^\d+$/ && $c.Int > 20;
        80;
    }
}
