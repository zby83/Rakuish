unit module Rakuish::Shell::Builtins;

# ── Rakuish::Shell::Builtins —— 纯 Raku 内建工具集 ────────────────────
# Phase 2 核心：AI agent 友好 —— 不依赖任何外部二进制
# 跨平台（Linux / macOS / Windows），Raku IO 原生实现

# ── 工具注册表（给 Exec 路由用） ───────────────────────────────────
our @BUILTIN-TOOLS is export = <
    cat echo mkdir rmdir cp mv rm ls head tail wc grep find which env printenv
    tr pwd sleep true false
>;

our sub is-builtin-tool(Str $name --> Bool) is export {
    state %builtins = %( @BUILTIN-TOOLS.map({ $_ => True }) );
    return %builtins{$name}:exists;
}

our sub run-builtin-tool(Str $name, @args, Hash :$env = Hash.new,
                         Bool :$capture = False --> Hash) is export {
    my $code = 0;
    my $out  = q{};
    my $err  = q{};

    # ⚠ `:$env` 以前是**死参数** —— 调用方传进来，这里一个字节都没用。
    #   而 printenv / env 读的是 `%*ENV`，会话变量（export X=v）根本不在
    #   `%*ENV` 里 ⇒ 「会话变量能不能传给子进程」这条断言永远红。
    #   这里用动态变量影子把环境注入本作用域，`%*ENV` 天然跟着变。
    my %*ENV = $env.keys.elems ?? $env !! %*ENV;

    given $name {
        when 'cat'   { ($code, $out) = builtin-cat(@args) }
        when 'echo'  { ($code, $out) = builtin-echo(@args) }
        when 'pwd'   { ($code, $out) = builtin-pwd() }
        when 'ls' | 'll' | 'dir' { ($code, $out) = builtin-ls(@args) }
        when 'mkdir' { ($code, $err) = builtin-mkdir(@args) }
        when 'rmdir' { ($code, $err) = builtin-rmdir(@args) }
        when 'rm'    { ($code, $err) = builtin-rm(@args) }
        when 'cp'    { ($code, $err) = builtin-cp(@args) }
        when 'mv'    { ($code, $err) = builtin-mv(@args) }
        when 'head'  { ($code, $out) = builtin-head(@args) }
        when 'tail'  { ($code, $out) = builtin-tail(@args) }
        when 'wc'    { ($code, $out) = builtin-wc(@args) }
        when 'grep'  { ($code, $out) = builtin-grep(@args) }
        when 'find'  { ($code, $out) = builtin-find(@args) }
        when 'which' | 'where' { ($code, $out) = builtin-which(@args) }
        when 'env'   { ($code, $out) = builtin-env() }
        when 'printenv' { ($code, $out, $err) = builtin-printenv(@args) }
        when 'tr'    { ($code, $out, $err) = builtin-tr(@args) }
        when 'sleep' { ($code, $err) = builtin-sleep(@args) }
        when 'true'  { $code = 0 }
        when 'false' { $code = 1 }
        default      { $code = 1; $err = "unknown builtin: $name" }
    }

    # Output: 捕获模式返回字符串，非捕获模式直接打到终端
    #
    # ⚠ 直通模式必须用 `print`，**不能**用 `say`：所有 builtin 返回的 `$out`
    #   已经自带结尾换行（echo/pwd/ls/cat 一律 `~ "\n"`），`say` 会再补一个
    #   ⇒ 每条内建命令都多一个空行。t/43 第 13 项「!shell 行输出直通」
    #   expected `"hi-shell\n"` got `"hi-shell\n\n"` 就是这个。
    if !$capture {
        $*OUT.print($out) if $out.chars;
        $*ERR.print($err) if $err.chars;
    }
    return %(code => $code, stdout => $out, stderr => $err);
}

# ═══════════════════════════════════════════════════════════════════════
# 以下每个工具返回 ($exit-code, $output-or-error)
# ═══════════════════════════════════════════════════════════════════════

# ── cat ───────────────────────────────────────────────────────────
sub builtin-cat(@files) {
    my $out = q{};
    if @files.elems == 0 { return (0, $*IN.slurp(:close).Str) }
    for @files -> $f {
        my $path = $f.Str;
        if !$path.IO.e { return (1, "cat: $path: No such file\n") }
        if $path.IO.d  { return (1, "cat: $path: Is a directory\n") }
        try { $out ~= $path.IO.slurp; CATCH { return (1, "cat: $path: $_.message\n") } }
    }
    return (0, $out);
}

# ── echo ──────────────────────────────────────────────────────────
sub builtin-echo(@args) {
    # 处理 -n（无换行）和变量展开
    my $no-newline = @args.first(* eq '-n', :k).defined;
    my @content = @args.grep(* ne '-n');
    return (0, @content.join(' ') ~ ($no-newline ?? q{} !! "\n"));
}

# ── pwd ──────────────────────────────────────────────────────────
sub builtin-pwd() {
    return (0, $*CWD.Str ~ "\n");
}

# ── ls / ll ───────────────────────────────────────────────────────
# ⚠ 必须吃掉 `--color=…` 这类选项：REPL 在支持彩色的终端上会给 ls 注入
#   `--color=always`（见 bin/rakuish 的着色包装），以前 builtin-ls 把
#   第一个参数无条件当目录 ⇒ `ls: --color=always: No such directory`、
#   退出码 1。Windows 上尤其明显，因为 ls 没有外部实现可回退。
#
# ⚠ 但**只吃掉选项、不实现上色也是 bug**（t/22 第 28 项锁的就是这条）：
#   `! --numbers ls` 在 Windows 上走 native 后端 ⇒ 命中这里的内建 ls
#   ⇒ 选项被无声丢弃 ⇒ 整行纯白。POSIX 上同一个命令交给 GNU ls 是带色的，
#   两平台行为分叉。所以这里必须真的把 `--color=always` 兑现：
#   按 LS_COLORS 的常用几类给条目套 ANSI（目录 / 可执行 / 符号链接）。
my constant C-RESET = "\e[0m";
my constant C-DIR   = "\e[1;34m";   # di=01;34 目录：加粗蓝
my constant C-EXEC  = "\e[1;32m";   # ex=01;32 可执行：加粗绿
my constant C-LINK  = "\e[1;36m";   # ln=01;36 符号链接：加粗青

# `--color` 解析成三态：True=强制开 / False=强制关 / Any=看 TTY（auto）。
# 认 `--color`、`--color=auto|always|never`，以及 GNU 的 `force`/`none` 别名。
sub parse-color-opt(@args --> Mu) {
    for @args -> $a {
        my Str $s = $a.Str;
        next unless $s eq '--color' || $s.starts-with('--color=');
        my Str $v = $s.contains('=') ?? $s.split('=', 2)[1] !! 'auto';
        return False if $v eq 'never' || $v eq 'none';
        return True  if $v eq 'always' || $v eq 'force' || $v eq 'yes';
        return Any;   # auto / tty / 无值
    }
    Any
}

# 该条目是什么颜色。符号链接优先判定（与 GNU ls 一致：链接不跟随后再看类型）。
# ⚠ `.l` / `.d` 在 Windows 上都是纯 stat，不 spawn 进程，安全；
#   执行位必须 `try` 包住 —— Windows 上 `.x`/`.mode` 的语义与 POSIX 不同。
sub entry-color(IO::Path:D $p --> Str) {
    return C-LINK if (try { $p.l } // False);
    return C-DIR  if $p.d;
    if $*DISTRO.is-win {
        # Windows 没有执行位，看扩展名（PATHEXT 的常见集合）
        my Str $e = $p.extension.lc;
        return C-EXEC if $e eq 'exe' || $e eq 'bat' || $e eq 'cmd'
                     || $e eq 'com' || $e eq 'ps1';
        return q{};
    }
    my $mode = try { $p.mode };
    return q{} unless $mode.defined;
    ($mode.Int +& 0o111) ?? C-EXEC !! q{}
}

sub builtin-ls(@args) {
    my $color-opt = parse-color-opt(@args);
    my @rest = @args.grep({ !$_.Str.starts-with('-') || $_.Str eq '-' });
    my Str $dir = @rest.elems > 0 ?? @rest[0].Str !! $*CWD.Str;
    if !$dir.IO.e { return (1, "ls: $dir: No such directory\n") }
    if !$dir.IO.d { return (1, "ls: $dir: Not a directory\n") }
    my @entries = $dir.IO.dir.sort(*.basename);

    # 三态 → 布尔：未显式指定时看 stdout 是不是终端（重定向到文件/管道不该带 ANSI）。
    my Bool $color = $color-opt.defined
        ?? $color-opt.Bool
        !! (try { so $*OUT.t } // False);

    my @names = @entries.map({
        my Str $n = .basename;
        if $color {
            my Str $c = entry-color($_);
            $c.chars ?? $c ~ $n ~ C-RESET !! $n
        }
        else { $n }
    });

    my $out = @names.join("\n");
    return (0, $out ~ (@entries.elems > 0 ?? "\n" !! q{}));
}

# ── mkdir ─────────────────────────────────────────────────────────
sub builtin-mkdir(@args) {
    if @args.elems == 0 { return (1, "mkdir: missing operand\n") }
    my $err = q{};
    for @args -> $d {
        my $p = $d.Str;
        next if $p.IO.d;   # already exists = OK
        try { $p.IO.mkdir; CATCH { $err ~= "mkdir: $p: $_.message\n" } }
    }
    return ($err.chars ?? 1 !! 0, $err);
}

# ── rmdir ─────────────────────────────────────────────────────────
sub builtin-rmdir(@args) {
    if @args.elems == 0 { return (1, "rmdir: missing operand\n") }
    my $err = q{};
    for @args -> $d {
        my $p = $d.Str;
        if !$p.IO.d { $err ~= "rmdir: $p: Not a directory or doesn't exist\n"; next }
        try { $p.IO.rmdir; CATCH { $err ~= "rmdir: $p: $_.message\n" } }
    }
    return ($err.chars ?? 1 !! 0, $err);
}

# ── rm ────────────────────────────────────────────────────────────
sub builtin-rm(@args) {
    if @args.elems == 0 { return (1, "rm: missing operand\n") }
    my $err = q{};
    my $recursive = @args.first(* eq '-r' | * eq '-rf' | * eq '-fr', :k).defined;
    my @paths = @args.grep({ $_ ne '-r' && $_ ne '-rf' && $_ ne '-fr' && $_ ne '-f' });
    for @paths -> $p {
        my $path = $p.Str;
        if !$path.IO.e { next }   # -f behavior: silently ignore missing
        if $path.IO.f {
            try { $path.IO.unlink; CATCH { $err ~= "rm: $path: $_.message\n" } }
        } elsif $path.IO.d {
            if $recursive {
                try { rmtree($path.IO); CATCH { $err ~= "rm: $path: $_.message\n" } }
            } else {
                $err ~= "rm: $path: Is a directory (use -r)\n";
            }
        }
    }
    return ($err.chars ?? 1 !! 0, $err);
}

sub rmtree(IO::Path $p) {
    for $p.dir -> $child {
        if $child.d { rmtree($child) } else { try { $child.unlink } }
    }
    try { $p.rmdir };
}

# ── cp ────────────────────────────────────────────────────────────
sub builtin-cp(@args) {
    if @args.elems < 2 { return (1, "cp: need source and dest\n") }
    my $err = q{};
    my $dest = @args[*-1].Str;
    for @args[0..*] -> $src {
        my $s = $src.Str;
        next if $s eq $dest;
        if !$s.IO.e { $err ~= "cp: $s: No such file\n"; next }
        try {
            if $dest.IO.d {
                $s.IO.copy($dest.IO.add($s.IO.basename));
            } else {
                $s.IO.copy($dest.IO);
            }
            CATCH { $err ~= "cp: $s → $dest: $_.message\n" }
        }
    }
    return ($err.chars ?? 1 !! 0, $err);
}

# ── mv ────────────────────────────────────────────────────────────
sub builtin-mv(@args) {
    if @args.elems < 2 { return (1, "mv: need source and dest\n") }
    my $err = q{};
    my $dest = @args[*-1].Str;
    for @args[0..*] -> $src {
        my $s = $src.Str;
        next if $s eq $dest;
        if !$s.IO.e { $err ~= "mv: $s: No such file\n"; next }
        try {
            my $target = $dest.IO.d ?? $dest.IO.add($s.IO.basename) !! $dest.IO;
            $s.IO.rename($target);
            CATCH {
                # rename 失败 → copy + rm
                $s.IO.copy($target);
                $s.IO.unlink;
            }
        }
    }
    return ($err.chars ?? 1 !! 0, $err);
}

# ── head ─────────────────────────────────────────────────────────
# ── head / tail 的公共前半段：解析 `-n N` / `-N`，取出要读的文本 ──────
#
# ⚠ 两个 Windows 上踩到的真 bug（2026-11-06）：
#   1) 只认 `-n 2`，不认 GNU 的 `head -2` ⇒ `ls | head -2` 把 `-2` 当成
#      **文件名**（报 "Failed to open file …\-2"）。
#   2) 没有文件参数时直接报 "need file" ⇒ 管道里的 `ls | head` 完全没用
#      （bash 语义：没有文件就**读 stdin**）。
#   管道能跑起来之后这两条立刻暴露出来，所以一并修。
sub head-tail-source(@args --> List) {
    my Int $n = 10;
    my @files;
    my $i = 0;
    while $i < @args.elems {
        my Str $a = @args[$i].Str;
        if $a eq '-n' and $i + 1 < @args.elems {
            my Str $v = @args[$i + 1].Str;
            $n = +$v if $v ~~ /^ '-'? \d+ $/;
            $i += 2;
            next;
        }
        # `-5` / `-0` 这种「数字紧贴减号」是 GNU 的简写
        if $a ~~ /^ '-' \d+ $/ { $n = +$a.substr(1); $i++; next }
        @files.push: @args[$i];
        $i++;
    }
    my Str $text = @files.elems
        ?? @files.map({ (try { $_.IO.slurp } // q{}) }).join("\n")
        !! (try { $*IN.slurp(:close) } // q{}).Str;
    ($n, $text)
}

sub builtin-head(@args) {
    my ($n, $text) = head-tail-source(@args);
    my @lines = $text.lines;
    return (0, q{}) if @lines.elems == 0;
    return (0, @lines[^min($n, @lines.elems)].join("\n") ~ "\n");
}

# ── tail ─────────────────────────────────────────────────────────
sub builtin-tail(@args) {
    my ($n, $text) = head-tail-source(@args);
    my @lines = $text.lines;
    return (0, q{}) if @lines.elems == 0;
    my $from = max(0, @lines.elems - $n);
    return (0, @lines[$from .. *].join("\n") ~ "\n");
}

# ── wc ───────────────────────────────────────────────────────────
# ⚠ 以前 `@args.grep(*.IO.e)` 把所有非文件参数**静默丢掉**（`wc -l` 里的 `-l`
#   就这么没了，管道里没有文件参数时干脆统计 0 行）⇒ 现在按 bash 语义：
#   有文件读文件，没文件读 stdin；`-l/-w/-c` 只选一个字段输出。
sub builtin-wc(@args) {
    my Bool $only-lines = False;
    my Bool $only-words = False;
    my Bool $only-chars = False;
    my @files;
    for @args -> $a {
        my Str $s = $a.Str;
        given $s {
            when '-l' { $only-lines = True }
            when '-w' { $only-words = True }
            when '-c' | '-m' { $only-chars = True }
            default {
                # 只是「以 - 开头」的未知开关就忽略；其余当文件
                @files.push: $s unless $s.starts-with('-');
            }
        }
    }
    my Str $text = @files.elems
        ?? @files.map({ (try { $_.IO.slurp } // q{}) }).join("\n")
        !! (try { $*IN.slurp(:close) } // q{}).Str;
    my $lines = $text.lines.elems;
    my $words = $text.words.elems;
    my $chars = $text.chars;
    my @picked;
    @picked.push($lines) if $only-lines;
    @picked.push($words) if $only-words;
    @picked.push($chars) if $only-chars;
    @picked = ($lines, $words, $chars) unless @picked.elems;
    return (0, @picked.join('  ') ~ "\n");
}

# ── grep ──────────────────────────────────────────────────────────
sub builtin-grep(@args) {
    my Bool $invert = False;
    my @files; my $pattern = q{};
    # -v invert support
    for @args.kv -> $i, $a {
        if $a eq '-v' { $invert = True }
        elsif $a eq '-E' | $a eq '-i' { }   # ignore flags
        elsif $pattern eq q{} { $pattern = $a }
        else { @files.push: $a }
    }
    return (1, "grep: need pattern and file\n") unless $pattern.chars;
    my $re = try { /$pattern/ };
    if $re ~~ Failure { return (1, "grep: invalid regex: $pattern\n") }
    my $out = q{};
    # ⚠ 没有文件参数 ⇒ 读 stdin（bash 语义）。以前这里直接返回空输出，
    #   于是 `echo hi | grep h` 在管道里永远没有结果。
    my @lines-from;
    if @files.elems == 0 {
        @lines-from = (try { $*IN.slurp(:close) } // q{}).Str.lines;
        for @lines-from -> $line {
            my $hit = so $line ~~ $re;
            next if $hit == $invert;
            $out ~= $line ~ "\n";
        }
        return (0, $out);
    }
    for @files -> $f {
        next unless $f.IO.e;
        for $f.IO.slurp.lines -> $line {
            my $hit = so $line ~~ $re;
            next if $hit == $invert;
            $out ~= $line ~ "\n";
        }
    }
    return (0, $out);
}

# ── find ──────────────────────────────────────────────────────────
sub builtin-find(@args) {
    my $root = @args.elems > 0 ?? @args[0].Str !! $*CWD.Str;
    my $name-pat = q{};
    for @args -> $a {
        if $a eq '-name' { next }     # skip -name flag, take next as pattern
        elsif $name-pat eq q{} && $a ne $root { $name-pat = $a.Str }
    }
    my $out = q{};
    try {
        $root.IO.dir(:recursive).grep({
            $name-pat eq q{} ?? True
            !! .basename ~~ / <like($name-pat)> /
        }).sort(*.Str).for({ $out ~= .Str ~ "\n" });
    }
    return (0, $out);
}

# ── which ─────────────────────────────────────────────────────────
sub builtin-which(@args) {
    return (1, "which: need command name\n") unless @args.elems > 0;
    my @path-dirs = (%*ENV<PATH> // q{}).split($*SPEC.path-sep).grep(*.IO.e);
    my $out = q{};
    my $found-any = False;
    for @args -> $cmd {
        my $name = $cmd.Str;
        for @path-dirs -> $dir {
            my $p = $dir.IO.add($name);
            if $p.IO.x | $p.IO.e {   # executable or exists (Windows .exe)
                $out ~= $p.Str ~ "\n";
                $found-any = True;
                last;
            }
        }
        # Windows: also try .exe / .cmd
        if !$found-any && $*DISTRO.is-win {
            for @path-dirs -> $dir {
                for $name ~ '.exe', $name ~ '.cmd', $name ~ '.bat' -> $n {
                    my $p = $dir.IO.add($n);
                    if $p.IO.e { $out ~= $p.Str ~ "\n"; $found-any = True; last }
                }
                last if $found-any;
            }
        }
    }
    return ($out.chars ?? 0 !! 1, $out);
}

# ── env ──────────────────────────────────────────────────────────
sub builtin-env() {
    my $out = q{};
    for %*ENV.sort.kv -> $k, $v {
        $out ~= "$k=$v\n";
    }
    return (0, $out);
}


# ── tr ────────────────────────────────────────────────────────────
# ⚠ Windows 上**没有 tr**（coreutils 才有）⇒ `echo hi | tr a-z A-Z`
#   在 native 后端直接 127（t/42 的「管道」断言就是这么红的）。
#   这里实现 REPL 里真正会用到的部分：
#     `tr SET1 SET2`  逐字符映射（支持 `a-z` 区间）
#     `tr -d SET1`    删除字符
#     `tr -s SET1`    压缩重复（顺带支持，成本几乎为零）
#   不支持：`-c`、字节区间 `[:upper:]`（够用即可，不支持时给明确报错）。
sub tr-expand(Str $set --> List) {
    my @chars;
    my @cs = $set.comb;
    my $i = 0;
    while $i < @cs.elems {
        my Str $c = @cs[$i];
        # `a-z`：区间展开（`-` 只在**两个字符之间**才算区间，行首/行尾是字面量，
        # 与 coreutils 一致）
        if $i + 2 < @cs.elems and @cs[$i + 1] eq '-' {
            my $lo = $c.ord;
            my $hi = @cs[$i + 2].ord;
            if $lo <= $hi {
                for $lo .. $hi -> $o { @chars.push: $o.chr }
                $i += 3;
                next;
            }
        }
        @chars.push: $c;
        $i++;
    }
    @chars
}

sub builtin-tr(@args) {
    my Bool $del = False;
    my Bool $squeeze = False;
    my @sets;
    for @args -> $a {
        my Str $s = $a.Str;
        if $s eq '-d' { $del = True }
        elsif $s eq '-s' { $squeeze = True }
        elsif $s eq '-c' or $s eq '-C' {
            return (1, q{}, "tr: -c（取补集）还没实现\n");
        }
        elsif $s.starts-with('-') and $s.chars > 1 { }   # 其它开关忽略
        else { @sets.push: $s }
    }
    return (1, q{}, "tr: 缺少参数\n") unless @sets.elems > 0;

    my @from = tr-expand(@sets[0]);
    my @to   = @sets.elems > 1 ?? tr-expand(@sets[1]) !! ();
    my %map;
    if !$del and @to.elems {
        # coreutils：SET2 比 SET1 短 ⇒ 用 SET2 的**最后一个**字符补齐
        my Str $pad = @to[*-1];
        for @from.kv -> $i, $c {
            %map{$c} = $i < @to.elems ?? @to[$i] !! $pad;
        }
    }
    my %drop = $del ?? %(@from.map({ $_ => True })) !! %();

    my Str $in = (try { $*IN.slurp(:close) } // q{}).Str;
    my $out = q{};
    my Str $prev = q{};
    for $in.comb -> $c {
        next if $del and %drop{$c}:exists;
        my Str $m = %map{$c}:exists ?? %map{$c}.Str !! $c;
        if $squeeze and @from.elems and (%drop{$m}:exists or %map{$m}:exists)
           and $m eq $prev {
            next;
        }
        $out ~= $m;
        $prev = $m;
    }
    (0, $out, q{})
}

# ── printenv ──────────────────────────────────────────────────────
# ⚠ Windows 上**没有** printenv.exe（POSIX 才有）⇒ 以前
#   `printenv X` 在 native 后端只会 127。而「会话变量能不能传给子进程」
#   这件事恰好只能用它验证（t/42 第 7 项）⇒ 做成内建，两端行为一致。
#   语义：有参数打印该变量的值（不存在 → 退出码 1），无参数打印全部。
sub builtin-printenv(@args) {
    my @env = %*ENV.keys.sort;
    if @args.elems == 0 {
        my $out = q{};
        for @env -> $k { $out ~= $k ~ '=' ~ (%*ENV{$k} // q{}) ~ "\n" }
        return (0, $out, q{});
    }
    my $out = q{};
    my $code = 0;
    for @args -> $a {
        my Str $k = $a.Str;
        if %*ENV{$k}:exists {
            $out ~= (%*ENV{$k} // q{}) ~ "\n";
        }
        else {
            $code = 1;
        }
    }
    ($code, $out, q{})
}

# ── sleep ─────────────────────────────────────────────────────────
sub builtin-sleep(@args) {
    return (1, "sleep: need number\n") unless @args.elems > 0;
    try { sleep +@args[0]; return (0, q{}) }
    return (1, "sleep: invalid number\n");
}
