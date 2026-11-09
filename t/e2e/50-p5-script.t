use v6;
sub repo-root(--> IO::Path) {
    # 从当前工作目录往上找 META6.json（测试与工具都从仓库根启动）。
    # 不用 $?FILE：Win32 上它常丢盘符（形如 \Users\...），拼出来的路径
    # 会被当成"当前盘根相对"，导致 lib / bin 都找错地方（实测）。
    my IO::Path $d = $*CWD.IO.absolute.IO;
    loop {
        return $d if $d.add('META6.json').e;
        my IO::Path $up = $d.parent;
        return $d if $up.absolute.Str eq $d.absolute.Str;
        $d = $up;
    }
}

use Test;

# 脚本模式（C 方案 P5-1）：**整文件一次编译、一次执行**
#
# 这一组保护的是 G3 的修法本身：以前每个 cell 都把「前面所有源码」重新
# EVAL 一遍，副作用（spurt / rename / mkdir / 追加写文件）因此每格重跑
# 一次，靠文件系统状态判定的脚本会在终态上"假失败"，耗时还是 O(n²)。
# 现在脚本模式把整份文件拼成一个编译单元，格子只负责"渲染成一次调用"。
#
# 这些断言全部走真实子进程 + 真实文件系统：副作用重复执行这种 bug 只在
# 进程真跑过之后才看得见，进程内断言一律看不出。

plan 12;

# ── 跨平台递归删目录 ────────────────────────────────────────────────
# 原来这里直接 `shell("rm -rf ...")` —— Windows 上没有 rm，`shell` 拿到的是一条
# 跑不起来的命令（还连带刷 "uninitialized value @!args / $!path" 告警），临时
# 目录永远删不掉。按平台挑命令。
# 用纯 Raku 递归删（不 shell 出去）：`shell` 在 Windows 上照样按 `/bin/sh` 去找
# 解释器，实测直接 "Failed to spawn process" —— 干脆不依赖任何外部命令。
sub clean-dir(IO::Path $d) {
    return unless $d.e;
    if $d.d {
        for $d.dir -> $e { clean-dir($e) }
        try { $d.rmdir }
    }
    else {
        try { $d.unlink }
    }
}

my $root = repo-root();
my @base = ($*EXECUTABLE.Str, '-I', $root.add('lib').Str,
            $root.add('bin/rakuish-v2').Str);

sub run-file(Str $src, *@args) {
    my $f = $*TMPDIR.add("rk-p51-{$*PID}-{(1000..9999).pick}.rakuish");
    $f.spurt($src);
    my $p = run(|@base, $f.Str, |@args, :out, :err);
    my $out = $p.out.slurp(:close);
    my $err = $p.err.slurp(:close);
    $f.unlink;
    %( code => $p.exitcode, out => $out, err => $err );
}

sub fresh-dir(--> IO::Path) {
    my $d = $*TMPDIR.add("rk-p51-d-{$*PID}-{(1000..9999).pick}");
    $d.mkdir;
    $d;
}

# ── 1. 副作用只执行一次：5 格各追加一行，日志就必须正好 5 行 ──
{
    my $d = fresh-dir();
    my $log = $d.add('sfx.log');
    my @lines = (1..5).map: -> $i {
        "!echo l$i >> {$log.Str}\n"
    };
    my %r = run-file(@lines.join ~ 'say "done";' ~ "\n");
    is %r<code>, 0, '追加写脚本正常结束';
    is $log.IO.lines.elems, 5, '5 格副作用只落 5 行（不再 1+2+…+n 重放）';
    clean-dir($d);
}

# ── 2. 幂等：mkdir 出来的目录不会被后续格重放覆盖/重建 ──
{
    my $d = fresh-dir();
    my $t = $d.add('target');
    my %r = run-file(
        "mkdir '{$t.Str}';\n" ~
        # 探针命令要跨平台：原来写 `!touch`，Windows 上没有 touch
        # （exit -16），文件建不出来，断言就永远是 no。用 `echo` + 重定向 ——
        # 落盘这一步不依赖任何外部程序，两边语义一致。
        "!echo x > {$t.Str}/x\n" ~
        "my \$ok = ('{$t.Str}/x'.IO.e) ?? 'yes' !! 'no';\n" ~
        "say \$ok;\n"
    );
    is %r<out>, "yes\n", 'mkdir 之后 touch 的文件仍在（无重放）';
    is %r<code>, 0, 'rc 0';
    clean-dir($d);
}

# ── 3. 显式 rename 场景（G3 当初卡住的那类）：先建后改名，终态只要一个文件 ──
{
    my $d = fresh-dir();
    my $a = $d.add('a.txt');
    my $b = $d.add('b.txt');
    my %r = run-file(
        "spurt '{$a.Str}', 'hi';\n" ~
        "!mv {$a.Str} {$b.Str}\n" ~
        "say '{$a.Str}'.IO.e ?? 'a-still' !! 'a-gone';\n" ~
        "say '{$b.Str}'.IO.e ?? 'b-here' !! 'b-missing';\n"
    );
    is %r<out>, "a-gone\nb-here\n", 'rename 之后 a 不再被重建';
    is $d.add('a.txt').e, False, '磁盘上确实没有 a.txt';
    clean-dir($d);
}

# ── 4. O(n) 而不是 O(n²)：40 格追加，正好 40 行 ──
{
    my $d = fresh-dir();
    my $log = $d.add('many.log');
    my @cells = (1..40).map: -> $i { "!echo {$i} >> {$log.Str}\n" };
    my %r = run-file(@cells.join);
    is $log.IO.lines.elems, 40, '40 格追加正好 40 行';
    is %r<code>, 0, 'rc 0';
    clean-dir($d);
}

# ── 5. 文件级语义：use v6.d / heredoc / END ──
{
    # ⚠ 双引号里的 { ... } 是 Raku 的闭包插值（会当场执行并按值插进去），
    # 所以带花括号的源码行一律用 q{} 拼，别再踩这个坑。
    my %r = run-file(
        "use v6.d;\n" ~
        'my $t = q:to/EOT/;' ~ "\n" ~
        "line-one\nline-two\nEOT\n" ~
        q{END { say 'end-once' }} ~ "\n" ~
        'say $t.lines.elems;' ~ "\n"
    );
    is %r<code>, 0, 'use v6.d + heredoc 可跑';
    is %r<out>, "2\nend-once\n", 'heredoc 两行、END 只跑一次';
}

# ── 6. 编译期错误：整份文件不执行（与 raku 一致）──
{
    my %r = run-file("say 1;\nfoo bar baz;\n");
    is %r<out>, '', '编译期错误不留下部分输出';
    isnt %r<code>, 0, '编译期错误非 0 退出';
}
