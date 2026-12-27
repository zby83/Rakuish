use v6.d;
use Test;
use lib 'lib';

use Rakuish::REPL::Keymap;
use Rakuish::REPL::Chrome;

# t/143 —— 1.46.0 / ADR-0101（P3-③）：首次 Ctrl-D 根因修复的单元与驱动契约守卫
#   · RawInputHandle：read(1) 字节精确（含多字节 UTF-8 跨字节序列不被拆错）、t/native-descriptor
#     委托内层句柄；stop-reader 后（包括阻塞在 50ms poll 循环中的 read）快速返回空 Buf；
#   · make-cli：POSIX 下注入 RawInputHandle，Windows 下保持 $*IN；leave-raw-mode 幂等不卡；
#   · tools/session-driver.raku：只发一次 Ctrl-D，带「首次发送即退出（未补发）」检查，
#     不再保留二次补发兜底掩盖首次失败（真 PTY 动态验收由 t/133-driver-pty.t 负责）。
# 仓库约定：平铺断言、不用 subtest、done-testing。

my Str $HANDLE-CLASS = 'Rakuish::REPL::Keymap::RawInputHandle';

# ── 1. make-cli 的输入句柄接线 ──────────────────────────────────────────
{
    my $c-em = make-cli(:style<emacs>);
    ok $c-em.defined, 'emacs make-cli 构造成功';
    if $*DISTRO.is-win {
        ok $c-em.input.WHICH eq $*IN.WHICH, 'Windows 下 make-cli 保持默认 $*IN（不走 POSIX poll）';
        skip '非 Windows POSIX RawInputHandle 用例', 9;
    }
    else {
        ok $c-em.input.^name eq $HANDLE-CLASS, "POSIX emacs 行编辑器输入句柄是 RawInputHandle（实测 {$c-em.input.^name}）";
        ok $c-em.input.inner.WHICH eq $*IN.WHICH, 'RawInputHandle 包装的是 $*IN';
        is $c-em.input.native-descriptor, $*IN.native-descriptor, 'native-descriptor 与 $*IN 一致';
        is $c-em.input.t, $*IN.t, 't（isatty）委托给 $*IN';

        for <vi helix> -> $style {
            my $c = make-cli(:style($style));
            ok $c.defined && $c.input.^name eq $HANDLE-CLASS, "POSIX $style 行编辑器同样注入 RawInputHandle";
        }

        # leave-raw-mode 在未进入 raw 模式时调用安全且立即返回（幂等）。
        my $t0 = now;
        $c-em.leave-raw-mode;
        ok now - $t0 < 1, 'leave-raw-mode 在未进入 raw 时立即返回不阻塞';

        # 已停止的句柄 read 立即返回空 Buf（不进入 poll 等待）。
        my $h-stopped = Rakuish::REPL::Keymap::RawInputHandle.new(:inner($*IN));
        $h-stopped.stop-reader;
        my $ts = now;
        my $bs = $h-stopped.read(1);
        is $bs.elems, 0, 'stop-reader 后 read(1) 返回空 Buf（上游 or last LOOP 据此退出）';
        ok now - $ts < 0.2, 'stop-reader 后 read(1) 立即返回不阻塞';
    }
}

# ── 2. 文件字节精确读取与阻塞中停止（仅 POSIX）──────────────────────────
if $*DISTRO.is-win {
    skip 'POSIX 文件/管道字节与停止唤醒断言', 9;
}
else {
    my Str $text = "héllo, Raku!\n第二行\n";
    my Blob $raw = $text.encode('utf-8');
    my IO::Path $tmpf = $*TMPDIR.add("rk143-bytes-{$*PID}.bin");
    my $w = $tmpf.open(:w, :bin);
    $w.write($raw);
    $w.close;

    my $fh = $tmpf.open(:r, :bin);
    {
        my $h = Rakuish::REPL::Keymap::RawInputHandle.new(:inner($fh));
        my $out = Buf.new;
        for ^($raw.elems + 10) {
            my $b = $h.read(1);
            last unless $b.elems;
            $out.push($b);
        }
        is $out.elems, $raw.elems, '逐字节 read(1) 收齐全部原始字节（无丢字节、无多字节）';
        is $out.decode('utf-8'), $text, '多字节 UTF-8 字节流经逐字节 read(1) 后完整还原字符串';
    }
    $fh.close;

    # 测试多字节一次读取 $want 参数：read(5) 返回 5 字节且内容正确
    my $fh5 = $tmpf.open(:r, :bin);
    {
        my $h5 = Rakuish::REPL::Keymap::RawInputHandle.new(:inner($fh5));
        my $b5 = $h5.read(5);
        is $b5.elems, 5, 'read(5) 返回 5 个字节';
        is $b5.decode('utf-8'), 'héll', 'read(5) 读到的前 5 字节解码为 héll（é 占 2 字节）';
    }
    $fh5.close;

    # 跨 parser 轮次保留已预读余字节（上游每行重新 start-parser；粘贴多行紧跟在 \r 后
    # 的字节已被读进 @!q，begin-reader 不得丢弃，否则粘贴的第二行凭空消失）。
    my $fh3 = $tmpf.open(:r, :bin);
    {
        my $h3 = Rakuish::REPL::Keymap::RawInputHandle.new(:inner($fh3));
        $h3.begin-reader;
        my $first = $h3.read(1);
        is $first.decode('utf-8'), 'h', '跨轮测试首轮 read(1) 只交出第 1 字节';
        $h3.stop-reader;
        $h3.begin-reader;
        my $rest = Buf.new;
        for ^($raw.elems + 4) {
            my $b = $h3.read(1);
            last unless $b.elems;
            $rest.push($b);
        }
        is $rest.decode('utf-8'), $text.substr(1),
           'begin-reader 保留上轮已预读余字节，两轮 read(1) 拼回完整文件文本';
    }
    $fh3.close;

    # 阻塞中的 read 在 stop-reader 后 ≤50ms（poll 周期）醒来退出，不等任何字节到达：
    # 这是旧版 IO::Handle.read 卡在内核 read 里攥死句柄锁的核心对照实验。
    my $proc = run('sleep', '5', :out);
    LEAVE {
        try { $proc.kill };
        try { $proc.out.close };
    }
    my $pipe-in = $proc.out;
    my $hp = Rakuish::REPL::Keymap::RawInputHandle.new(:inner($pipe-in));
    my $reader = start { $hp.read(1) };
    sleep 0.12;   # 让读取线程进入 poll 阻塞循环（管道里没有任何字节）
    my $tstop = now;
    $hp.stop-reader;
    await Promise.anyof($reader, Promise.in(2));
    my Num $dt = (now - $tstop).Num;
    ok $reader.so, '空闲管道上阻塞中的 read 在 stop-reader 后成功完成（未卡死）';
    is $reader.status == Kept ?? $reader.result.elems !! -1, 0,
       '被停止的 read 返回空 Buf 通知上游退出循环';
    cmp-ok $dt, '<', 0.5, "停止信号在 poll 周期内被响应（实测 {$dt.Num} 秒 < 0.5 秒）";

    $tmpf.unlink if $tmpf.e;
}

# ── 3. session-driver.raku 单次 Ctrl-D 契约（静态防回归）─────────────────
my Str $drv-src = 'tools/session-driver.raku'.IO.slurp;
my Int $cd-prints = $drv-src.split('$proc.print("\x04")').elems - 1;
is $cd-prints, 1, 'session-driver 的 PTY 流程里只存在 1 处 Ctrl-D 发送点';
ok $drv-src.contains('Ctrl-D 首次发送即退出（未补发）'),
   'session-driver 钉住「Ctrl-D 首次发送即退出（未补发）」检查项';
nok $drv-src.contains('await-exit($started, 10)'),
   'session-driver 不再保留 5s 后补发第二次 Ctrl-D 再等 10s 的绕过逻辑';

done-testing;
