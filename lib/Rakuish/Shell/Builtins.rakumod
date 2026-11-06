unit module Rakuish::Shell::Builtins;

# ── Rakuish::Shell::Builtins —— 纯 Raku 内建工具集 ────────────────────
# Phase 2 核心：AI agent 友好 —— 不依赖任何外部二进制
# 跨平台（Linux / macOS / Windows），Raku IO 原生实现

# ── 工具注册表（给 Exec 路由用） ───────────────────────────────────
our @BUILTIN-TOOLS is export = <
    cat echo mkdir rmdir cp mv rm ls head tail wc grep find which env pwd sleep true false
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
        when 'sleep' { ($code, $err) = builtin-sleep(@args) }
        when 'true'  { $code = 0 }
        when 'false' { $code = 1 }
        default      { $code = 1; $err = "unknown builtin: $name" }
    }

    # Output: 捕获模式返回字符串，非捕获模式直接 say
    if !$capture {
        $out.say if $out.chars;
        $*ERR.say($err) if $err.chars;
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
sub builtin-ls(@args) {
    my @rest = @args.grep({ !$_.Str.starts-with('-') || $_.Str eq '-' });
    my Str $dir = @rest.elems > 0 ?? @rest[0].Str !! $*CWD.Str;
    if !$dir.IO.e { return (1, "ls: $dir: No such directory\n") }
    if !$dir.IO.d { return (1, "ls: $dir: Not a directory\n") }
    my @entries = $dir.IO.dir.sort(*.basename);
    my $out = @entries.map(*.basename).join("\n");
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
sub builtin-head(@args) {
    my Int $n = 10;
    my @files = @args;
    for @args.kv -> $i, $a {
        if $a eq '-n' && $i + 1 < @args.elems {
            $n = +@args[$i+1];
            @files = @args[*+1..*];
            last;
        }
    }
    return (1, "head: need file\n") unless @files.elems > 0;
    my $out = q{};
    for @files -> $f {
        my @lines = $f.IO.slurp.lines;
        $out ~= @lines[^min($n, @lines.elems)].join("\n") ~ "\n";
    }
    return (0, $out);
}

# ── tail ─────────────────────────────────────────────────────────
sub builtin-tail(@args) {
    my Int $n = 10;
    my @files = @args;
    for @args.kv -> $i, $a {
        if $a eq '-n' && $i + 1 < @args.elems {
            $n = +@args[$i+1];
            @files = @args[*+1..*];
            last;
        }
    }
    return (1, "tail: need file\n") unless @files.elems > 0;
    my $out = q{};
    for @files -> $f {
        my @lines = $f.IO.slurp.lines;
        my $from = max(0, @lines.elems - $n);
        $out ~= @lines[$from..*].join("\n") ~ "\n";
    }
    return (0, $out);
}

# ── wc ───────────────────────────────────────────────────────────
sub builtin-wc(@args) {
    my @files = @args.grep(*.IO.e);
    my ($lines, $words, $chars) = (0, 0, 0);
    for @files -> $f {
        my $content = $f.IO.slurp;
        my @l = $content.lines;
        $lines += @l.elems;
        $words += $content.words.elems;
        $chars += $content.chars;
    }
    return (0, "$lines  $words  $chars\n");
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

# ── sleep ─────────────────────────────────────────────────────────
sub builtin-sleep(@args) {
    return (1, "sleep: need number\n") unless @args.elems > 0;
    try { sleep +@args[0]; return (0, q{}) }
    return (1, "sleep: invalid number\n");
}
