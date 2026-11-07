unit module Rakuish::Shell::Exec;

# 跨平台通用依赖
use Rakuish::Shell::Lexer;
use Rakuish::Shell::Parser;
use Rakuish::Shell::Expand;
use Rakuish::Shell::Session;
use Rakuish::Shell::Platform;
use Rakuish::Shell::Heredoc;
use Rakuish::Shell::Builtins;
use Rakuish::Slow;
use Rakuish::Config;
# v0.2 新栈：`need` 只加载模块不导入符号 —— Builtin::Core 的 run()/parse() 等
# 就不会压到本包把 legacy 路径搞坏；新栈符号在本包内以全名调用。
need Rakuish::Shell::NewStack;

# ══════════════════════════════════════════════════════════════
# 跨平台通用状态 + 类（不在 Posix 里）
# ══════════════════════════════════════════════════════════════

class Plan is export {
    has List $.argv;      # List of Str（已展开）
    has List $.redirs;    # List of Redirect
}

# ── 我们**不实现**的 shell 内建 ───────────────────────────────────
# 这些命令的语义依赖**会话状态**（cd 改进程目录、export 改环境、
# read 读 stdin、exit 退出会话）。自己实现一半比交给 sh 更糟，
# 所以整段交 sh —— 行为与改造前完全一致（改造前也是 `sh -c`）。
#
# ⚠ `export` / `unset` **不在表里**了 —— 它们由本模块自己处理
#   （见 `run-session-builtin`），因为它们要改的是**跨行存活**的
#   会话状态，交给 `sh -c` 的话进程一退出就没了。
# 内层命令（命令替换）的 stderr 暂存处。
# ⚠ 模块级变量：Rakuish 是单线程顺序执行 REPL，一行一行来 ⇒ 安全。
our Str $INNER-ERR = q{};

# 「这一行 native 后端跑不了」的退出码。0 = 没中止；2 = bash 的语法错误码。
#
# 为什么需要它（2026-11-05）：**命令替换的内层**不支持时，
# 错误发生在**内层**，而外层（`echo $( (echo a) )`）只是把内层的
# stdout 当替换结果 —— 内层的退出码/错误被**丢掉**了 ⇒
# 外层 echo 照跑、退出码 0（错！bash 这里是语法错误，退出码 2）。
#
# ⇒ 内层中止时把这个标记**传回外层**，外层在展开之后、执行之前中止。
our Int $ABORT-CODE = 0;

our $SH-BUILTINS = <cd alias source . eval exec trap ulimit
                    local readonly declare jobs fg bg wait umask shopt type
                    command builtin hash let times return exit break continue
                    shift getopts read enable>;
# 注意 `echo` / `printf` / `test` / `[` / `true` / `false` **不在表里**：
# 它们都有真正的可执行文件（/bin/echo、/usr/bin/printf …），
# 直接 exec 即可，行为与 sh 内建一致（连 `-e` / `-n` 都支持）。

# ── 小工具 ────────────────────────────────────────────────────────

# 冲掉缓冲。**spawn 之前必须做**：子进程继承了父进程的输出缓冲，
# 退出时再刷一次就会**输出重复**（实测 rakupp 上会重复）。
sub flush-stdio() {
    try { $*OUT.flush };
    try { $*ERR.flush };
    Nil
}

# 子进程该拿到的环境：引擎自己的 %*ENV + **会话变量**。
#
# ⚠ 为什么必须有（2026-11-06 Windows 验证发现）：
#   `export X=v` / `X=v` 落到的是**会话表**（Rakuish::Shell::Session），
#   不在 %*ENV 里。以前 exec-fast / exec-native-windows 直接
#   `run(@$argv)`（不传 :env）⇒ 子进程只看到引擎启动时的环境，
#   `printenv X`、`git` 读 GIT_* 之类全部看不到用户设的值
#   （t/42「会话变量能传到子进程」就是这条红的）。
sub session-env(--> Hash) {
    my %env = %*ENV;
    for var-names() -> $n {
        my $v = get-var($n);
        %env{$n} = $v if $v.defined;
    }
    %env
}

# 捕获用的临时文件序号（同进程内递增，避免同名）
our $CAP-SEQ = 0;
our $HD-SEQ = 0;

# 读一个文件的内容（可能不是合法 UTF-8 → 失败时给空串而不是炸掉）


# ── Phase 1: 条件加载 POSIX 层 ──
# Windows 上没有 libc posix_spawnp 等符号，不加载 Posix 模块
# exec-native 在 Windows 上由 exec-native-windows 兜底（外包 shell）
if !$*DISTRO.is-win {
    require Rakuish::Shell::Posix;
}

# ── Phase 1: Windows 跨平台 fallback ──
# 只有 POSIX 平台 import Posix 模块提供真 exec-native
# Windows 上这两个函数定义跨平台版本

# exec-native 必须有 Windows 版本 —— POSIX posix_spawnp 不能用。
#
# ⚠ 以前这里是「把整条流水线拼成一行字符串，外包给 cmd/bash」——
#   那条路在 Windows 上是**死的**：`default-shell-backend()` 在 Windows 返回
#   `native`，`shell-binary('native')` 返回空列表 ⇒ 直接 127
#   （"native 后端在 Windows 上需要 shell 外包"）。于是带着重定向的
#   `echo oops >&2`、任何管道 `ls | head`、heredoc `cat <<EOF` 在 Windows 上
#   全都不工作（t/42 的第 4/13/14 项）。
#
# ⚠ 而且「外包给 cmd.exe」这条思路本身就不对：cmd 里没有 cat/head/grep，
#   也没有 bash 的语义 ⇒ 拼出来的命令在 cmd 下只会 127。
#
# ⇒ 现在改成**纯 Raku 实现**：逐段跑（内建用 run-builtin-tool，外部命令用 run），
#   段间用字符串做管道（REPL 场景下数据量小，够用且不会死锁 —— POSIX 版用
#   临时文件收 stdout 也是同样的取舍），重定向按 bash 语义落地。
sub exec-native-windows(List $plans, Bool $negated, Bool $capture,
                        Hash :$envover = Hash.new --> SlowResult) {
    my $n = $plans.elems;
    return SlowResult.new(:code(0), :found(True)) if $n == 0;

    # 环境：引擎自己的 + 调用方给的覆盖（会话变量由调用方拼进 $envover）
    # ⚠ `%hash.kv` 返回的是**平铺的 (k, v, k, v …)**，不是 Pair 列表 ——
    #   以前写成 `for $envover.kv { %env{$_.key} = ... }` 会直接炸
    #   （No such method 'key' for string 'HOMEPATH'）⇒ 必须走 `.pairs`。
    my %env = %*ENV;
    for $envover.pairs -> $p { %env{$p.key} = $p.value }

    my $stdin-str = Any;      # Any = 没有上游数据（继承 / 来自重定向文件）
    my $acc-out   = q{};
    my $acc-err   = q{};
    my $code      = 0;
    my $found     = False;

    for (0 ..^ $n) -> $i {
        my $plan = $plans[$i];
        my @argv = @($plan.argv);
        my $is-last = ($i == $n - 1);

        # ── 重定向分类 ─────────────────────────────────────────
        my $in-target = Any;
        my @out-redirs;    # 每项：(fd, target, append)
        my $merge-err = False;   # `2>&1`：stderr 并进 stdout
        my $out-to-err = False;  # `>&2`：stdout 并进 stderr
        for @($plan.redirs) -> $r {
            my Str $k = $r.kind;
            if $k eq 'in' {
                $in-target = $r.target;
            }
            elsif $k eq 'out' or $k eq 'append' {
                @out-redirs.push: ($r.fd, $r.target, ($k eq 'append'));
            }
            elsif $k eq 'dup' {
                # ⚠ 两个方向都得认：`2>&1`（stderr→stdout）与 `>&2`（stdout→stderr）。
                #   以前只判了 `2>&1` ⇒ `echo oops >&2` 的 oops 跑到 stdout 去了
                #   （t/42 第 4 项「stderr 拿到了」就是这么红的）。
                $merge-err  = True if $r.fd == 2 and $r.dup-fd == 1;
                $out-to-err = True if $r.fd == 1 and $r.dup-fd == 2;
            }
        }

        # stdin：重定向文件优先，其次上游管道
        my $input = $in-target.defined
            ?? (try { $in-target.IO.slurp } // q{})
            !! $stdin-str;

        # ── 执行这一段 ─────────────────────────────────────────
        my ($c, $out, $err);
        my Str $name = @argv.elems ?? @argv[0].Str !! q{};
        if @argv.elems == 0 {
            ($c, $out, $err) = (0, q{}, q{});
        }
        elsif $name eq 'exit' {
            # 与 exec-fast 的 exit 分支一致：只回传退出码，不杀进程
            my Str $arg = @argv.elems > 1 ?? @argv[1].Str.trim !! '0';
            if $arg ~~ /^ '-'? \d+ $/ {
                ($c, $out, $err) = ($arg.Int % 256, q{}, q{});
            }
            else {
                ($c, $out, $err) = (2, q{}, "exit: {$arg}：需要数字参数\n");
            }
        }
        elsif is-builtin-tool($name) {
            # 内建：stdin 用**局部 `$*IN` 影子**喂进去 —— builtin-cat 无参数时
            # 读的就是 `$*IN`，这样不用改 Builtins 的签名。
            my %r;
            my $tmp = q{};
            if $input.defined and $input.chars {
                $tmp = write-temp-text($input);
            }
            if $tmp ne q{} and $tmp.IO.e {
                my $*IN = $tmp.IO.open(:r);
                %r = run-builtin-tool($name, @argv[1 .. *], :env(%env), :capture(True));
                try { $*IN.close };
                try { $tmp.IO.unlink };
            }
            else {
                %r = run-builtin-tool($name, @argv[1 .. *], :env(%env), :capture(True));
            }
            ($c, $out, $err) = (%r<code> // 0, %r<stdout> // q{}, %r<stderr> // q{});
        }
        else {
            my $proc;
            my $ok = True;
            try {
                CATCH { default { $ok = False } }
                $proc = $input.defined
                    ?? run(@argv, :in($input.Str), :out, :err, :env(%env), :cwd($*CWD.Str))
                    !! run(@argv, :out, :err, :env(%env), :cwd($*CWD.Str));
            }
            if !$ok or !$proc.defined {
                $c = 127; $out = q{}; $err = $name ~ ": command not found\n";
            }
            else {
                # ⚠ 先 slurp err 再 out（同 exec-fast：防管道缓冲区写满阻塞）
                $err = (try { $proc.err.slurp(:close) } // q{}).Str;
                $out = (try { $proc.out.slurp(:close) } // q{}).Str;
                $c = norm-exitcode($proc.exitcode // 0);
            }
        }

        # `2>&1` ⇒ stderr 并进 stdout；`>&2` ⇒ stdout 并进 stderr。
        # 顺序：先 2>&1 再 >&2（与 bash 左到右生效一致）。
        if $merge-err {
            $out = $out ~ $err;
            $err = q{};
        }
        if $out-to-err {
            $err = $err ~ $out;
            $out = q{};
        }

        # ── 重定向落地（后者覆盖前者，与 bash 一致）─────────────
        for @out-redirs -> $red {
            my ($fd, $tg, $ap) = @($red);
            my Str $payload = $fd == 2 ?? $err !! $out;
            if $fd == 2 { $err = q{} } else { $out = q{} }
            try {
                # ⚠ 0.26.x 修真 bug：`IO::Path` **没有** `append` 方法
                #   （`append` 是 `IO::Handle` 的）。以前写 `$tg.IO.append($payload)`
                #   会抛 "Cannot resolve caller append(IO::Path:D: Str:D)"，被这一层
                #   的 try 吞掉 ⇒ `>>` 重定向**从来没生效过**：目标文件不建、内容不写，
                #   而且一个字都不报（stdout 在那之前就被清空了）。
                #   改用 `spurt(:append)`：文件不存在时自动创建，存在时追加。
                if $ap { $tg.IO.spurt($payload, :append) } else { $tg.IO.spurt($payload) }
            }
            CATCH { default { $err = $err ~ "rakuish: 重定向失败：{$tg}\n" } }
        }

        # ── 收尾：末段进结果，中间段进下一段的 stdin ─────────────
        $found = True if $c != 127;
        if $is-last {
            $acc-out = $acc-out ~ $out;
            $acc-err = $acc-err ~ $err;
            $code = $c;
        }
        else {
            # ⚠ 中间段的 stderr **不进管道**（bash 语义：管道只传 stdout），
            #   直接并进收集到的 stderr。
            $acc-err = $acc-err ~ $err;
            $stdin-str = $out;
        }
    }

    # `!cmd` ⇒ 退出码取反（bash 语义）
    if $negated { $code = $code == 0 ?? 1 !! 0 }

    # 直通模式：由本函数自己把输出写到终端（调用方只拿退出码）
    if !$capture {
        try { $*OUT.print($acc-out) } if $acc-out.chars;
        try { $*ERR.print($acc-err) } if $acc-err.chars;
        return SlowResult.new(:code($code), :found($found));
    }
    return SlowResult.new(:code($code), :found($found),
                          :stdout($acc-out), :stderr($acc-err));
}

# 简化版 shell-quote（Exec 里没有 —— 简单处理）
sub shell-quote(Str $s --> Str) {
    my $safe = so $s ~~ /^ <[A..Z a..z 0..9 _ @ % + = : , . / -]>+ $/;
    return $s if $safe;
    my $esc = $s.subst(/[quote:s \\]/, { '\\' ~ ~$0 }, :g);
    return '"' ~ $esc ~ '"';
}


sub write-temp-text(Str $text --> Str) {
    my $path = (default-tmpdir() ~ "/rakuish-hd-") ~ $*PID ~ '-' ~ ($HD-SEQ++);
    try { spurt($path, $text) };
    $path
}

# 去掉每行开头的制表符（`<<-` 用）
#
# ⚠ 不用正则（两后端正则语义可能不一致，见 HANDOFF §4.1）——
#   逐字符扫，记住「当前是不是行首」。
sub strip-leading-tabs(Str $s --> Str) {
    my $out = q{};
    my $at-start = True;
    for $s.comb -> $c {
        next if $at-start and $c eq "\t";
        $out ~= $c;
        $at-start = ($c eq "\n");
    }
    $out
}

# ── 「这个后端不支持」⇒ **明确报错**，不偷偷交给 bash/sh ─────────────
#
# ⚠⚠ **这里曾经是 `fall-back-to-sh`**（整行交 `sh -c`）——
#   那是「**在一个后端里干另一个后端的活**」：
#   · native 后端于是永远只是「近似 bash」（bash 的特性要一个个自己补）；
#   · 更糟的是**静默**：本机 `/bin/sh` 是 **dash**，它与 bash 的差异
#     （没有 brace 展开、没有 `[[ ]]`、数组行为不同…）会**悄悄泄漏**进来
#     —— 用户写的是 bash 语法，跑出来的却是另一种结果。
#
# → 现在：**明确报错 + 告诉用户怎么委托**（`!@bash ...` 或 `%shell bash`）。
#
# 退出码取 **2**（bash 的语法错误码就是 2）。
our sub fail-unsupported(Str $why, Bool :$capture = False --> SlowResult) is export {
    # ⚠ **中止标记**要在这里置上（不只是返回退出码）：
    #   这一行可能是**命令替换的内层** ⇒ 外层要跟着中止
    #   （否则外层 echo 照跑、退出码 0 —— 错）。
    $ABORT-CODE = 2;
    my $msg = "native 后端不支持这一行：$why\n"
             ~ "  这一行要的是 bash 的语义 —— 用 `!@bash ...` **委托**给 bash 后端，\n"
             ~ "  或 `%shell bash` 把默认 shell 后端切过去。\n";
    if $capture {
        return SlowResult.new(:code(2), :found(True), :passed(True),
                              :out($msg), :stdout(q{}), :stderr($msg));
    }
    try { $*ERR.print($msg) };
    SlowResult.new(:code(2), :found(True))
}

# ── 命令替换的求值 ────────────────────────────────────────────────
#
# bash 语义：
#   · 只捕获 **stdout**（stderr 透传到终端）
#   · 结果的**尾部换行被去掉**（`$(printf 'a\n\n')` → `a`）
#   · 内层命令在**子 shell** 里跑（内层的 export 不影响当前会话）
our sub subst-cmd(Str $inner, Hash $envover = Hash.new --> Str) is export {
    # ⚠⚠ 内层命令走**原生路径**（`run-shell-line(..., :inner(True))`），
    #   **不再** `sh -c` —— 那也是「在一个引擎里干另一个引擎的活」：
    #   dash 与 bash 的差异会静默泄漏进来。
    #
    #   bash 的命令替换是在**子 shell** 里跑的，所以：
    #   · 内层的 `export` **不该**影响当前会话（子 shell 的改动随进程消失）
    #     → `:inner(True)` 让内层**不走会话内建**那条路 ✓
    #   · 内层的引号/转义由**我们自己的词法层**解析（不是提前展开 ——
    #     提前展开会把 `printf 'a\n\n'` 的引号剥掉，
    #     `\n` 就被当成转义而不是 printf 的格式串了）
    my $res = run-shell-line($inner, :inner(True), :capture(True));
    my $out = ($res.stdout // q{}).Str;
    # 尾部换行去掉（bash：命令替换的结果 strip 掉所有尾随换行）
    my $t = $out;
    $t = $t.substr(0, $t.chars - 1) while $t.ends-with("\n");
    # ⚠ stderr **不属于替换的结果**（bash 语义：只取 stdout），
    #   但它**要透传出去**（不能吞掉）——
    #   收集起来交给调用方（捕获模式下并进结果的 stderr，直通模式下写终端）✓
    $INNER-ERR ~= $res.stderr;
    $t
}


# ── 这一行能不能原生跑？──────────────────────────────────────────
# 返回 False 表示「有我们不实现的语法」。
#
# ⚠ 这只是**静态**判断（不执行任何东西）。真正的判断在
#   `run-shell-line` 的预扫描里做（那里还要模拟 export 的效果）。
#   这个函数给外部/测试用。
#
# ⚠⚠ **现在没有「交 sh」这条路了**（2026-11-05 引擎纯化）——
#   返回 False 的后果是**明确报错 + 退出码 2**（`fail-unsupported`）。
our sub native-supported(Str $line --> Bool) is export {
    my $trimmed = $line.trim;
    return True if $trimmed eq q{};
    my $lexed = lex($trimmed, :cmdsub(True));
    return False if $lexed.unsupported ne q{};
    my $parsed = parse($lexed.tokens);
    return False if $parsed.unsupported ne q{};
    my %shadow;
    for @($parsed.pipelines) -> $pl {
        my @cmds = @($pl.commands);
        for @cmds -> $cmd {
            my @raws = @($cmd.args);
            # 会话内建：单条 command 时原生支持；管道里则要交 sh
            # （bash 里它在子进程里跑，不影响当前 shell）。
            if is-session-command(@raws) {
                return True if @cmds.elems == 1;
                return False;
            }
            for @raws -> $raw {
                for @(word-frags($raw, %shadow)) -> $w {
                    next unless frag-has-meta($w);
                    return False unless glob-supportable(frag-pattern($w));
                }
            }
            # 内建：命令名要看**展开后**的（`$CMD` 也可能是内建）
            my $name = first-word(@raws, %shadow, &default-subst);
            # ⚠ `exit` 是**已经实现**的内建（exec-fast 里的 exit 分支：
            #   只回传退出码，不杀进程）⇒ 单条命令时必须放行。以前它躺在
            #   $SH-BUILTINS 里被一律判"没实现内建"⇒ native 后端连
            #   `exit 3` 都报不支持退 2，而这是最基础的 shell 语义，
            #   不该逼用户切 bash（t/42 run-engine 的退出码那条就是这么红的）。
            #   管道里的 `exit` 仍算不支持 —— bash 里它只结束管道子进程。
            return True if $name eq 'exit' and @cmds.elems == 1;
            return False if $name (elem) $SH-BUILTINS;
        }
    }
    True
}

# ── 展开辅助：词 → 片段列表 ───────────────────────────────────────
#
# 展开的**完整前半段**：展开变量 → 命令替换求值 → 分词。
# 返回的是「词」的列表，每个词是一个片段列表。
# （glob 展开放在最后一步，因为 glob 要按**模式**而不是按结果做。）
sub word-frags(Str $raw, Hash $ovr, &subst = &default-subst) {
    my @frags = expand-frags($raw, $ovr);
    @frags = subst-frags(@frags, &subst);
    split-frags(@frags)
}

# 第一条命令的**命令名**（展开 + 分词后的第一个词）。
#
# ⚠ `$raws` 用**标量**形参而不是 `@raws`：Raku 里 `@` 形参会**吞掉后面
#   所有位置实参**（ slurpy ），放在中间会把 `&subst` 也吞掉。
sub first-word($raws, Hash $ovr, &subst = &default-subst --> Str) {
    for @($raws) -> $raw {
        my @words = word-frags($raw, $ovr, &subst);
        return q{} if @words.elems == 0;
        return frag-text(@words[0]);
    }
    q{}
}

# ── 会话内建：export / unset / VAR=value ─────────────────────────
#
# 这些命令改的是**会话状态**（跨行存活的变量表），
# 交给 `sh -c` 的话进程一退出就没了 —— 改造前 `!export FOO=bar` 之后
# `!echo $FOO` 是空的，正是这个原因。
#
# 返回 Nil 表示「不是会话内建，交给正常执行路径」。
#
# ⚠ **不要写返回类型标注** `--> SlowResult`：这里要返回 Nil 表示
#   「不是内建」，标了类型就等于把 Nil 判成类型错误
#   （两个后端都会报 "expected SlowResult but got Nil"）。
our sub run-session-builtin(List $args, Hash $ovr = Hash.new,
                             &subst = &default-subst, Bool :$dry = False) is export {
    return Nil if $args.elems == 0;

    my $name = expand-arg-sub($args[0], $ovr, &subst);

    # ── export ──────────────────────────────────────────────────
    if $name eq 'export' {
        my @rest = @($args)[1..$args.elems - 1];
        if @rest.elems == 0 {
            # `export` 不带参数 → 列出（bash 是 `declare -x` 格式）
            my $text = q{};
            for var-names() -> $k {
                $text ~= q{export } ~ $k ~ q{=} ~ get-var($k) ~ "\n";
            }
            return SlowResult.new(:code(0), :found(True), :passed(True),
                                  :out($text), :stdout($text));
        }
        for @rest -> $a {
            my $w = expand-arg-sub($a, $ovr, &subst);
            my $parts = assignment-parts($w);
            if $parts.defined {
                my ($k, $v) = $parts;
                # value 部分**单独展开**：`FOO="a b"` 的值是 `a b`。
                set-var($k, expand-arg-sub($v, $ovr, &subst)) unless $dry;
            }
            else {
                # `export NAME` —— 导出已有变量（没有就当空）
                set-var($w, get-var($w)) unless $dry;
            }
        }
        return SlowResult.new(:code(0), :found(True));
    }

    # ── unset ───────────────────────────────────────────────────
    if $name eq 'unset' {
        for @($args)[1..$args.elems - 1] -> $a {
            unset-var(expand-arg-sub($a, $ovr, &subst)) unless $dry;
        }
        return SlowResult.new(:code(0), :found(True));
    }

    # ── 纯赋值：NAME=VALUE（整行只有一个词）──────────────────────
    if $args.elems == 1 {
        my $parts = assignment-parts($args[0]);
        if $parts.defined {
            my ($k, $v) = $parts;
            set-var($k, expand-arg-sub($v, $ovr, &subst)) unless $dry;
            return SlowResult.new(:code(0), :found(True));
        }
    }

    Nil
}

# ── 模拟一条会话内建对变量表的影响（**只改影子表**）───────────────
#
# 预扫描时用：判断「后面那条命令展开后会是什么」时，需要知道
# 前面的 export 设了什么，但**不能**真的改真表（那会让 export 跑两次）。
#
# `$shadow` 是普通的 Hash（名字 → 值）。
our sub simulate-session-command(List $args, Hash $shadow,
                                 &subst = &default-subst) is export {
    return if $args.elems == 0;
    my $name = expand-arg-sub($args[0], $shadow, &subst);

    if $name eq 'export' {
        for @($args)[1..$args.elems - 1] -> $a {
            my $w = expand-arg-sub($a, $shadow, &subst);
            my $parts = assignment-parts($w);
            if $parts.defined {
                my ($k, $v) = $parts;
                $shadow{$k} = expand-arg-sub($v, $shadow, &subst);
            }
            else {
                # `export NAME` —— 导出已有变量（没有就当空）
                $shadow{$w} = get-var($w);
            }
        }
        return;
    }

    if $name eq 'unset' {
        for @($args)[1..$args.elems - 1] -> $a {
            my $w = expand-arg-sub($a, $shadow, &subst);
            $shadow{$w} = q{} if $shadow.EXISTS-KEY($w);
            $shadow{$w} = q{};
        }
        return;
    }

    # 纯赋值 NAME=VALUE
    if $args.elems == 1 {
        my $parts = assignment-parts($args[0]);
        if $parts.defined {
            my ($k, $v) = $parts;
            $shadow{$k} = expand-arg-sub($v, $shadow, &subst);
        }
    }
}

# ── 这一条 pipeline 是不是「纯会话内建」？─────────────────────────
#
# 判据：**只有一条 command**，且它是 `export` / `unset` / `NAME=VALUE`。
#
# ⚠ 为什么要求「只有一条 command」：
#   `export X=1 && echo $X` —— 这里 export 是**一条 pipeline 里的一条
#   command**，整条 pipeline 还有别的 command ⇒ **不是**纯内建。
#   bash 的语义：`export` 在**当前 shell** 里执行（不是子 shell），
#   所以 `export X=1 && echo $X` 里 echo 能看到 X。
#   → 这条路径由「按 pipeline 逐条执行」处理（见 run-shell-line），
#     而不是在这里整行拦下来。
#
# 反过来，`export X=1 | cat` 里 export 在**管道子进程**里跑，
# 不会影响当前 shell ⇒ 那种情况**不该**进会话表。
our sub is-session-command(List $args, &subst = &default-subst --> Bool) is export {
    return False if $args.elems == 0;
    my $name = expand-arg-sub($args[0], Hash.new, &subst);
    return True if $name eq 'export' or $name eq 'unset';
    # `NAME=VALUE`（单词）
    if $args.elems == 1 {
        return True if is-assignment($args[0]);
    }
    False
}

# ── 顶层：跑一行 shell ───────────────────────────────────────────
#
# 路由：
#   · 能原生跑 → 原生执行（管道 / 重定向 / argv 全部自己实现）
#   · 不能原生跑（`{...}` 复合命令、`( … )` 子 shell、shell 内建 …）
#     → **明确报错 + 退出码 2 + 委托提示**（`fail-unsupported`）
#
# ⚠⚠ **不再有「交 sh」这条路**（2026-11-05 引擎纯化，见 §5.8.7）：
#   偷偷交给 `sh -c` 会让 **dash** 的语义泄漏进来
#   （本机 `/bin/sh` 是 dash：没有 brace 展开、没有 `[[ ]]`…）——
#   用户写的是 bash 语法，跑出来的却是另一种结果。


# ── Phase 1: 平台分发 wrapper ──
# 让 call site 统一调 exec-native / exec-fast，内部按平台分发
sub exec-native(List $plans, Bool $negated, Bool $capture,
                Hash :$envover = Hash.new --> SlowResult) {
    if $*DISTRO.is-win {
        return exec-native-windows($plans, $negated, $capture, :envover(%$envover));
    }
    return Rakuish::Shell::Posix::exec-native($plans, $negated, $capture, :envover(%$envover));
}

# exec-fast: 单命令、无重定向的快路径
# 先走 builtin 拦截（跨平台零依赖），再走 run()（外部命令）
#
# ⚠ `:$capture` 必须支持（2026-11-06 Windows 接管时补）：脚本模式 /
#   REPL 捕获分支以前**不进快路径**（见 run-shell-line 的条件），一路落到
#   exec-native → Windows 上 native 后端没有 shell 外包 ⇒ 连 `echo hi`
#   都返回 127「native 后端在 Windows 上需要 shell 外包」。
#   builtin 本来就是进程内纯 Raku 计算，捕获与否只影响输出去处，不影响语义。
sub exec-fast(List $argv, Bool :$capture = False --> SlowResult) {
    if $argv.elems == 0 {
        return SlowResult.new(:code(0), :found(True));
    }

    # ── 先查 builtin（echo/pwd/ls/cat/head...）──
    my $name = $argv[0];
    my @bargs = $argv[1..*];
    if is-builtin-tool($name) {
        # ⚠ 必须带 :env(session-env())：内建 printenv/env 读 %*ENV，
        #   会话变量不在里面 ⇒ `export X=v` 之后 `printenv X` 看不到。
        my %r = run-builtin-tool($name, @bargs, :$capture, :env(session-env()));
        my $code = %r<code> // 0;
        # run-builtin-tool 在非捕获模式自己 say/stderr 输出；
        # 捕获模式把正文带回去，交给调用方拼进 acc-out
        return $capture
            ?? SlowResult.new(:code($code), :found(True),
                              :stdout(%r<stdout> // q{}),
                              :stderr(%r<stderr> // q{}))
            !! SlowResult.new(:code($code), :found(True));
    }

    # ── exit 内建 ────────────────────────────────────────────────────
    # ⚠ 这里**绝不能**调 `exit` 函数。以前就是这么写的（注释还写着"不杀进程"，
    #   实现却直接 `exit $ec`，注释与代码自相矛盾）：
    #   引擎是**常驻进程**，会话变量、cwd、$? 全活在它里面；为了一条
    #   `!exit 3` 把引擎杀掉，等于会话整个丢光。而且在 JSON 协议下更糟 ——
    #   引擎连 `{"rakuish":"done","exit":N}` 都来不及回，客户端只能判失败，
    #   实测 `run-engine('exit 7')` 拿到的是 **2**（t/42 就是这么红的）。
    #   正确做法：**只回传退出码**，收不收摊由 REPL / 脚本层自己决定。
    #   参数校验与报错措辞跟 REPL 侧的 `finish-exit`（Rakuish::Builtins）逐字一致。
    if $name eq 'exit' {
        my Str $arg = @bargs.elems ?? @bargs[0].Str.trim !! '0';
        unless $arg ~~ /^ '-'? \d+ $/ {
            return SlowResult.new(:code(2), :found(True),
                                  :stderr("exit: {$arg}：需要数字参数\n"));
        }
        return SlowResult.new(:code($arg.Int % 256), :found(True));
    }

    # ── 外部命令：run() 执行 ──
    # ⚠ 必须显式 :env(session-env())：不传就只继承引擎自己的环境，
    #   会话变量（export / NAME=VALUE）子进程一个都看不到。
    my %env = session-env();
    my $p;
    my $code = try {
        $p = $capture ?? run(@$argv, :out, :err, :env(%env))
                       !! run(@$argv, :env(%env));
        # Windows 的退出码是 32 位无符号（不存在命令 → 4294967280），
        # 必须归一化，否则 REPL 里显示的退出码完全看不懂。
        norm-exitcode($p.exitcode // 0);
    };
    if $! {
        try { $*ERR.print($argv[0] ~ ": command not found\n") };
        return SlowResult.new(:code(127), :found(False));
    }
    return SlowResult.new(:code($code), :found(True)) unless $capture;
    # ⚠ slurp 顺序：先 err 后 out（同 run-engine，防写满管道阻塞）
    my $err = $p.err.slurp(:close);
    my $out = $p.out.slurp(:close);
    SlowResult.new(:code($code), :found(True), :stdout($out), :stderr($err));
}

# ══════════════════════════════════════════════════════════════
# v0.2 新栈适配层（设计文档 §6）：Parser → AST → Executor
# ══════════════════════════════════════════════════════════════
#
# 开关：%config<parser> = 'new'（环境变量 RAKUISH_PARSER=new）。
# 默认 'legacy' 时完全不碰这里，旧栈一行都不变 —— 保证可回退。
#
# 适配层职责只有三件：
#   1. 把一行源码交给新 Parser（不再走旧 Lexer/Parser）
#   2. 让新 Executor 常驻（跨行保留 cwd / 变量 / alias —— 会话语义）
#   3. 把结果翻译成旧栈要的 SlowResult（code / stdout / stderr / found）
# 新栈的静态依赖全放在 Rakuish::Shell::NewStack 里（见该文件顶部注释），
# 这里只留一层薄转发，保证旧栈符号不被污染。
sub new-stack-run(Str $line, Bool :$capture = False) {
    Rakuish::Shell::NewStack::run-line($line, :$capture);
}

our sub run-shell-line-new(Str $line, Hash $bodies = Hash.new,
                           Bool :$capture = False --> SlowResult) is export {
    my $trimmed = $line.trim;
    return SlowResult.new(:code(0), :found(True), :passed($capture)) if $trimmed eq q{};

    my $r = try { new-stack-run($trimmed, :$capture) };
    return $r if $r.defined;

    # 新栈模块本身加载/执行失败：不静默、不伪装成功
    my Str $msg = $!.defined ?? $!.message !! 'unknown error';
    SlowResult.new(:code(2), :passed(False),
        :stderr("rakuish(new): {$msg}\n"),
        :out($capture ?? "rakuish(new): {$msg}\n" !! q{}));
}

our sub run-shell-line(Str $line, Hash $bodies = Hash.new,
                       Bool :$capture = False,
                       Bool :$inner = False --> SlowResult) is export {

    # ── 新栈网关（§11.1 开关）──────────────────────────────────
    # 只有显式 RAKUISH_PARSER=new 才走新栈；默认 legacy 行为完全不变。
    if Rakuish::Config::new-engine() && !$inner {
        return run-shell-line-new($line, $bodies, :$capture);
    }

    my $trimmed = $line.trim;
    return SlowResult.new(:code(0), :found(True)) if $trimmed eq q{};
    # 内层命令的 stderr 暂存（这一行开始重新收集）
    $INNER-ERR = q{};
    # ⚠ **中止标记重置**（这一行开始重新算）。
    #   命令替换的**内层**也会调 `run-shell-line` ⇒ 内层会把标记清零 ——
    #   所以内层失败时要**重新置上**（`fail-unsupported` 负责），
    #   内层成功时清零才是对的（外层继续跑）✓
    $ABORT-CODE = 0;

    # 这一行的 heredoc（分隔符 + 开关）。
    my @hd-specs = heredoc-specs($trimmed);

    my $lexed = lex($trimmed, :cmdsub(True));
    if $lexed.unsupported ne q{} {
        return fail-unsupported($lexed.unsupported, :capture($capture));
    }
    my $parsed = parse($lexed.tokens);
    if $parsed.unsupported ne q{} {
        return fail-unsupported($parsed.unsupported, :capture($capture));
    }
    if $parsed.pipelines.elems == 0 {
        return SlowResult.new(:code(0), :found(True));
    }

    # ══════════════════════════════════════════════════════════════
    # 命令替换的求值器（每行一个）
    # ══════════════════════════════════════════════════════════════
    #
    # `$(cmd)` 要**真的跑一条命令**。放在哪里跑？放在这里 —— 执行层
    # （Expand 层不该有进程副作用）。
    #
    # ⚠ **缓存**为什么必须有：
    #   这一行会被扫**两遍**（预扫描 + 执行遍）。如果每遍都求值一次，
    #   `$(rm -f x)` 就会**跑两次** —— 而 bash 只跑一次。
    #
    #   缓存键 = **原始**内层文本（不能是展开后的：展开会剥掉引号，
    #   而展开后的文本不能拿去执行 —— 见 subst-cmd 的注释）。
    #   「预扫描用影子表、执行遍用真表」这件事由 **envp** 解决：
    #   内层命令拿到的环境 = base + 会话变量 + 当前覆盖表（见 make-envp）。
    #
    # ⚠ 内层命令的 **stderr 不属于结果**（bash 语义）→ 直接透传出去。
    my %subst-cache;
    # 覆盖表：预扫描阶段是**影子表**，执行阶段清空（用真表 %VARS）。
    # 一个 Hash 复用两段 —— 免得闭包捕获的「当前表」指针换不掉。
    my %ovr;
    my &subst = sub (Str $inner, Str $whole) {
        # 缓存键 = **原始**内层文本。
        #   为什么不展开后再当键：展开会剥掉引号（`printf 'a\n'` → `printf a\n`），
        #   而展开后的文本**不能**拿去执行（sh 需要原样解析引号）。
        #   原始文本当键 → 预扫描与执行遍命中同一个条目 ⇒ 命令只跑一次。
        if %subst-cache.EXISTS-KEY($inner) {
            my $e = %subst-cache{$inner};
            # ⚠ 缓存命中也要**恢复中止标记** ——
            #   「预扫描里就失败」的那次会被下面的重置清掉标记，
            #   命中缓存时必须把它**带回来**，否则外层不中止 ⇒ 退出码错。
            $ABORT-CODE = 2 if $e<abort>;
            return $e<v>;
        }
        my $v = subst-cmd($inner, %ovr);
        # 缓存条目存**值 + 是否中止**（中止也要缓存，否则会跑两次）
        %subst-cache{$inner} = { v => $v, abort => ($ABORT-CODE != 0) };
        $v
    };

    # ══════════════════════════════════════════════════════════════
    # 两遍扫描
    # ══════════════════════════════════════════════════════════════
    #
    # **第一遍（预扫描）**：判断这一行能不能**整行**原生跑。
    # 只要有**任何一条** pipeline 需要交 sh（内建、不可处理的 glob、
    # 管道里的会话内建），整行就原样交给 sh ——
    # 半原生半 sh 的混合执行会让语义变得不可预测。
    #
    # **第二遍（执行）**：按 pipeline 顺序逐条执行。
    #
    # ⚠ 为什么预扫描要带「影子表」`%ovr`：
    #   判断「这条命令能不能原生跑」需要**展开**参数（看命令名、看 glob），
    #   而展开结果取决于**同一条命令里更早的 export 设了什么**：
    #     `export CMD=ls && $CMD`  →  `$CMD` 要展开成 `ls`（不是空）
    #   → 预扫描时用影子表模拟 export 的效果，真跑的时候用真表。
    #   这也是为什么第一遍不能直接改真表（那会让 export 跑两次）。

    # 第一遍：预扫描（只判断，不执行、不改真表）
    #
    # ⚠ 这一遍的结论叫「need-sh」，但**现在没有 sh 了** ——
    #   它变成「这一行 native 后端跑不了」⇒ 明确报错（fail-unsupported）。
    #   `$need-sh-why` 记下**原因**（报错要说人话）。
    my $need-sh = False;
    my $need-sh-why = q{这一行需要 bash 的语义};
    for @($parsed.pipelines) -> $pl {
        my @cmds = @($pl.commands);
        for @cmds -> $cmd {
            my @raws = @($cmd.args);

            # 会话内建（export / unset / NAME=VALUE）
            if is-session-command(@raws, &subst) {
                # ⚠ 只有**单条 command** 的 pipeline 才算会话内建。
                # `export X=1 | cat` 里 export 跑在**管道子进程**里，
                # 不影响当前 shell ⇒ 那种情况交给 sh（语义才对）。
                if @cmds.elems == 1 {
                    # 模拟它对变量的影响（不碰真表）
                    # ⚠ `:inner`（命令替换的内层）**不模拟** ——
                    #   bash 的命令替换跑在**子 shell** 里，它的 export 带不回来 ✓
                    simulate-session-command(@raws, %ovr, &subst) unless $inner;
                    last;
                }
                $need-sh = True;
                $need-sh-why = '会话内建（export / unset / 赋值）出现在管道里 —— '
                             ~ 'bash 里它跑在**管道子进程**里，我们还没实现这个语义';
                last;
            }

            # 展开 + 预检（不可处理的 glob）
            #
            # ⚠ **含命令替换的参数不做 glob 预检**：
            #   预检要按**展开后**的模式判断，而展开命令替换 = **真的跑一条命令**。
            #   预扫描跑一遍、执行遍再跑一遍 ⇒ 命令被执行两次（bash 只跑一次）。
            #   → 含命令替换的参数**跳过预检**（宁可少判，也不多跑命令）。
            for @raws -> $raw {
                my @frags = expand-frags($raw, %ovr);   # 不求值
                my $has-cmdsub = False;
                for @frags -> $f { $has-cmdsub = True if $f.is-cmdsub }
                next if $has-cmdsub;
                for @(split-frags(@frags)) -> $w {
                    next unless frag-has-meta($w);
                    if not glob-supportable(frag-pattern($w)) {
                        $need-sh = True;
                        $need-sh-why = '这个 glob 模式我们处理不了（' ~ frag-pattern($w) ~ '）';
                        last;
                    }
                }
            }
            last if $need-sh;

            # 内建：命令名要看**展开后**的（`$CMD` 也可能是内建）
            my $name = first-word(@raws, %ovr, &subst);
            if $name (elem) $SH-BUILTINS {
                # ⚠ `exit` 已实现（exec-fast 的 exit 分支）⇒ 单条命令放行，
                #   别把最基础的 shell 语义判成"不支持"（同 native-supported
                #   里的那段注释）。管道里的 exit 仍交 bash 语义。
                if $name eq 'exit' and @cmds.elems == 1 {
                    next;
                }
                $need-sh = True;
                $need-sh-why = 'shell 内建命令 `' ~ $name ~ '`（我们还没实现内建）';
                last;
            }
        }
        last if $need-sh;
    }
    if $need-sh {
        return fail-unsupported($need-sh-why, :capture($capture));
    }

    # ⚠ **清掉预扫描阶段留下的「致命」标记**（消息留着 —— 靠文本去重）。
    #
    # 为什么必须清：预扫描也做展开（要判断这条命令能不能原生跑），
    # 于是 `${V:?msg}` / `$((1/0))` 在预扫描阶段就置了致命标记。
    # 如果不清，执行遍会在**第一条** pipeline 就中止 ——
    # 但错误其实在第三条（bash 的语义是：前两条照跑，第三条报错中止）。
    # → 清掉后，执行遍的展开会**重新**置上标记，位置就准了 ✓
    diag-fatal-reset();

    # ⚠ **清掉预扫描阶段的「中止」标记**（理由同上）。
    #
    # 预扫描也会做展开（要判断命令名、glob），于是命令替换的**内层**
    # 可能在那里就失败了。预扫描的位置**不准**（bash 是「前面的照跑、
    # 出错那条中止」）⇒ 清掉标记，让执行遍重新判定。
    #
    # ⚠ 清掉不会丢信息：命令替换的**缓存条目里记着「中止」**，
    #   执行遍命中缓存时会把标记**带回来** ✓（见上面 `&subst` 的注释）。
    $ABORT-CODE = 0;

    # ── 第二遍：逐条执行 ────────────────────────────────────────
    #
    # 三种连接符，语义各不相同（bash）：
    #   `;`   无条件执行下一条
    #   `&&`  上一条**成功**（退出码 0）才执行下一条
    #   `||`  上一条**失败**（退出码 ≠ 0）才执行下一条
    #
    # `&&` 与 `||` **同优先级、左结合** ⇒ 从左往右顺序扫描即可：
    # `a && b || c` = `(a && b) || c`
    #   a 失败 → 跳过 b → 因为 a 失败，`||` 触发 → 跑 c
    #   a 成功 → 跑 b → b 成功 → `||` 不触发 → 不跑 c
    #
    # ⚠ 跳过的流水线**不产生输出、也不改退出码**（退出码保留上一条的）。
    #   bash 里 `false && echo NO` 的退出码是 1（false 的），不是 0。
    #
    # 捕获模式下要**累加**各条流水线的输出：`echo one ; echo two` 的
    # 完整输出是 "one\ntwo\n"。只留最后一条的话前半段就丢了
    # （V 版有这个同样的 bug：run_line 里 `last = run_pipeline(...)` 覆盖）。
    my $code = 0;
    my $found = True;
    my $acc-out = q{};
    my $acc-err = q{};

    # ⚠ 覆盖表清空：执行阶段用**真表**（%VARS + %*ENV），
    #   影子表只在预扫描阶段有效（它模拟的是「假如这条命令跑完会怎样」）。
    for %ovr.keys -> Str $k { %ovr{$k}:delete }

    for @($parsed.pipelines) -> $pl {
        my $op = $pl.op;

        # ── 短路判断 ────────────────────────────────────────────
        # 连接符决定「这一条要不要跑」，依据是**上一条的退出码**。
        if $op eq '&&' and $code != 0 {
            next;         # 跳过：不改 $code、不产生输出
        }
        if $op eq '||' and $code == 0 {
            next;         # 跳过
        }

        my @cmds = @($pl.commands);

        # ── 会话内建：不 spawn，直接改会话状态 ──────────────────
        if @cmds.elems == 1 {
            my @raws = @(@cmds[0].args);
            if is-session-command(@raws, &subst) {
                # ⚠ `:inner`（命令替换的内层）**不走会话内建** ——
                #   bash 的命令替换跑在**子 shell** 里：内层的 export
                #   **不该**影响当前会话（改动随进程消失）✓
                my $sr = $inner ?? Nil !! run-session-builtin(@raws, %ovr, &subst);
                if $sr.defined {
                    $code = $sr.code;
                    $found = $sr.found;
                    # 会话退出码：每条 pipeline 执行完就更新（bash 语义）
                    set-last-status($code);
                    if $capture {
                        $acc-out ~= $sr.stdout;
                        $acc-err ~= $sr.stderr;
                    }
                    next;
                }
            }
        }

        # ── 普通命令：展开 + 执行 ──────────────────────────────
        my @plans;
        my @hd-files;      # 本条流水线的 heredoc 临时文件（执行完删）
        for @cmds -> $cmd {
            # 展开 → 分词 → glob（bash 的顺序）
            my @argv = expand-words(@($cmd.args), %ovr, &subst);
            # 重定向目标在**解析阶段**就展开好
            my @redirs;
            for @($cmd.redirs) -> $r {
                if $r.kind eq 'heredoc' {
                    # 正文 → 临时文件 → 当 **stdin** 重定向
                    # （bash：heredoc 就是命令的 stdin）
                    my $body = $bodies{$r.target};
                    $body = q{} unless $body.defined;
                    my $text = $body;
                    # 分隔符**没加引号** → 正文要展开（bash 语义）
                    if not $r.literal {
                        $text = expand-arg-sub($body, %ovr, &subst, :heredoc(True));
                    }
                    # `<<-` → 去掉行首制表符
                    $text = strip-leading-tabs($text) if $r.strip;
                    my $path = write-temp-text($text);
                    @hd-files.push: $path;
                    @redirs.push: Redirect.new(:kind('in'), :target($path), :fd(0));
                }
                elsif $r.kind eq 'dup' {
                    @redirs.push: Redirect.new(:kind('dup'), :target(q{}),
                                               :fd($r.fd), :dup-fd($r.dup-fd));
                }
                else {
                    @redirs.push: Redirect.new(:kind($r.kind),
                                               :target(expand-arg-sub($r.target, %ovr, &subst)),
                                               :fd($r.fd));
                }
            }
            # ⚠ 先拷贝再传：命名实参里的数组是**后期绑定**的
            # （`:argv(@argv)` 保存的是变量而不是值）——
            # 不拷贝的话所有 Plan 都会拿到最后一条命令的参数。
            my @argv-snap = @argv;
            my @redirs-snap = @redirs;
            @plans.push: Plan.new(:argv(@argv-snap), :redirs(@redirs-snap));
        }

        # ── 「native 后端跑不了这一行」⇒ **中止这一行** ─────────────
        #
        # ⚠ 什么时候会置上这个标记？
        #   · **命令替换的内层**不支持（`echo $( (echo a) )`）——
        #     内层的错误**不能被丢掉**：bash 里这是语法错误（退出码 2），
        #     外层的 echo **根本不执行**。以前内层报完错、外层照跑 ⇒ 退出码 0（错）。
        #   · 这一行本身不支持（但那种情况预扫描就 `return` 了）。
        #
        # ⚠ 放在**展开之后、执行之前**（与下面的致命诊断并列）。
        # ⚠ 退出码取 `$ABORT-CODE`（2 = bash 的语法错误码）。
        if $ABORT-CODE != 0 {
            $code = $ABORT-CODE;
            $found = True;
            set-last-status($code);
            last;          # 中止整行（后面的 pipeline 都不跑）
        }

        # ── 致命诊断 ⇒ **中止这一行**（bash 语义）──────────────
        #
        # 两种情况：`${V:?msg}`（V 未设置或为空）与 `$((1/0))`（除零）。
        # bash 的做法是：报错 + **这一条命令不执行** + 退出码非 0
        # （交互式 shell 报错后回到提示符，shell 本身还活着）。
        #
        # ⚠ 放在**展开之后、执行之前**：错误是展开阶段发现的
        #   （bash 也是这样：`echo ${V:?msg}` 里 echo 根本不跑）。
        # ⚠ 退出码取 1（bash 里参数展开失败是 1）。
        if diag-has-fatal() {
            $code = 1;
            $found = True;
            set-last-status($code);
            last;          # 中止整行（后面的 pipeline 都不跑）
        }

        # 快路径：单命令、无重定向（捕获 / 不捕获都走）
        # ⚠ 捕获也必须进快路径：脚本模式与 `:capture(True)` 的调用方
        #   以前全落到 exec-native，Windows 上 native 后端直接 127。
        if @plans.elems == 1 and @plans[0].redirs.elems == 0 {
            my $r = exec-fast(@plans[0].argv, :$capture);
            $code = $r.code;
            $found = $r.found;
            # 会话退出码：每条 pipeline 执行完就更新（bash 语义）
            set-last-status($code);
            if $capture {
                $acc-out ~= ($r.stdout // q{});
                $acc-err ~= ($r.stderr // q{});
            }
            next;
        }
        my $r = exec-native(@plans, $pl.negated, $capture, :envover(session-env()));
        $code = $r.code;
        $found = $r.found;
        # 会话退出码：每条 pipeline 执行完就更新（bash 语义）
        set-last-status($code);
        if $capture {
            $acc-out ~= $r.stdout;
            $acc-err ~= $r.stderr;
        }
        # heredoc 的临时文件用完就删
        for @hd-files -> $f { try { unlink $f } }
    }


    # 诊断信息（`${V:?msg}` / 除零的报错）在这里统一取走 ——
    # 展开阶段只**收集**不打印（一行会扫两遍，直接打印会打两遍）。
    #
    # ⚠ 捕获模式 ⇒ 进 `stderr`（而不是直接写 `$*ERR`）：
    #   这样 `!cmd --numbers` 的行数统计、以及 REPL 里 stdout/stderr
    #   的相对顺序都对（bash 也是两条流分开）。
    # 内层命令的 stderr ⇒ 并进结果（捕获模式）或写终端（直通模式）
    if $INNER-ERR.chars {
        if $capture { $acc-err ~= $INNER-ERR }
        else { try { $*ERR.print($INNER-ERR) } }
        $INNER-ERR = q{};
    }

    my $diag-text = diag-flush();
    if $diag-text.chars {
        if $capture {
            $acc-err ~= $diag-text ~ "\n";
        }
        else {
            try { $*ERR.print($diag-text ~ "\n") };
        }
    }

    if $capture {
        return SlowResult.new(
            :code($code),
            :found($found),
            :passed(True),
            :out($acc-out ~ $acc-err),
            :stdout($acc-out),
            :stderr($acc-err),
        );
    }
    SlowResult.new(:code($code), :found($found))
}