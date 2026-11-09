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

    # ── S1（设计文档 §3.5）：盘符当前目录的简化模型 ───────────────────
    # Windows 每个盘符各有独立 CWD，若照搬就会得到「cd D: 后 pwd 还是 C 盘某处」
    # 这种上层无法解释的行为。这里选**简化模型**：`cd C:` ⇒ `C:\`。
    # 该策略只存在于本方法内，上层 `cd` 内建完全不知情（P2 原则）。
    method set-cwd(Str $p --> Bool) {
        my Str $target = $p;
        if $target ~~ /^ \s* (<[A..Z a..z]>) ':' \s* $/ {
            $target = $0.uc ~ ':\\';
        }
        my $ok = try { chdir($target); True };
        return False if $!;
        $ok ?? True !! False;
    }

    # 归一化：`C:` 补成 `C:\`，其余交给通用实现
    method normalize(Str $p --> Path) {
        my Str $fixed = $p;
        if $fixed ~~ /^ \s* (<[A..Z a..z]>) ':' \s* $/ { $fixed = $0.uc ~ ':\\' }
        callwith($fixed)
    }

    # ── 可执行判定：扩展名 ∈ PATHEXT（无执行位概念）───────────────────
    method is-executable(Str $p --> Bool) {
        return False unless $p.chars && $p.IO.e && !$p.IO.d;
        my Str $ext = $p.IO.extension;
        return False unless $ext.chars;
        my Str $want = '.' ~ $ext.lc;
        for self.exec-extensions -> $e {
            return True if $e.lc eq $want;
        }
        False;
    }

    # ANSI 转义需要 SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING)。
    # v0.2 暂不注入原生调用，返回 False，由 Builtin 决定是否降级为纯文本输出。
    method enable-vt(--> Bool) { False }

    # Windows 的 stderr 在重定向场景下不是 tty；判断交给 handle 自身
    method term-width(--> Int) {
        my $c = %*ENV<COLUMNS>;
        return $c.Int if $c.defined && $c ~~ /^\d+$/ && $c.Int > 20;
        self.default-term-width;
    }

    # ── 中断（S-1102）─────────────────────────────────────────────
    # MoarVM 的 Proc 没有 kill 方法，Windows 上也没有 SIGTERM；
    # 唯一可靠的整组终止手段是 taskkill /T（连子进程一起）。
    method terminate-pid(Int $pid --> Bool) {
        return False unless $pid.defined && $pid > 0;
        my $o = try { run('taskkill', '/PID', $pid.Str, '/T', '/F', :out, :err) };
        return False if $!;
        $o.defined ?? ($o.exitcode == 0) !! False;
    }

    # ── 平台默认值出口（SPEC S-1104）─────────────────────────────
    # Windows 控制台的"标准宽度"是 120 列（cmd/PowerShell 默认窗口），
    # POSIX 传统是 80，因此两者兜底值不同；差异只在这里出现。
    method default-term-width(--> Int) { 120 }

    # notepad 是每台 Windows 都有的兜底编辑器；vim 不保证存在
    method default-editor(--> Str) { 'notepad' }

    # 没有 nohup / `&` / /dev/null / kill（SIGINT）这套原语
    method daemon-supported(--> Bool) { False }

    # 本机 rakupp 的常规安装位置（C:\rakupp，由安装脚本决定，不是 PATH 上的东西）
    method rakupp-candidates(--> List) {
        (
            'C:\\rakupp\\bin\\rakupp.exe',
            'C:\\rakupp\\rakupp.exe',
        ).List;
    }
}
