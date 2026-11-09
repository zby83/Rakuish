unit class Rakuish::V3::Sys::FS;

# Rakuish::V3::Sys::FS —— API v3 的文件系统 API（ADR-0001 / Phase 1）。
#
# 铁律：
#   · 全部基于 IO::Path，不再自建 Rakuish::Platform::Path；
#   · 路径一律先过 resolver（Sys 会做 root 沙箱校验），本类不自己拼 cwd；
#   · 读 / 写 / 列目录 / stat 抛异常；rm / cp / mv / mkdir 返回 Result；
#   · 不接受任何 shell 字符串，不解析 flag，不 spawn 进程。

use Rakuish::V3::Result;

has Callable $.resolver = -> $p { $p ~~ IO::Path ?? $p !! $p.Str.IO };
has Int $.max-bytes = 1024 * 1024;

method !resolve($p --> IO::Path) {
    my $r = $!resolver.($p);
    X::Rakuish::V3::Path.new(:detail("resolver 必须返回 IO::Path，实际 {$r.^name}")).throw
        unless $r ~~ IO::Path;
    $r
}

method !bytes($data, Str $enc --> Blob) {
    return $data if $data ~~ Blob;
    return $data.encode($enc) if $data ~~ Str;
    $data.Str.encode($enc)
}

# ── read ───────────────────────────────────────────────────────────────
# Phase 1 用「大小上限 + 明确异常」兜住大文件，不做静默截断；
# 流式 / :lines 留给 Phase 2（ADR-0001 §3）。
method read($p, Str :$enc = 'utf-8', Bool :$bin = False,
            Int :$max-bytes, Int :$offset, Int :$limit) {
    my IO::Path $f = self!resolve($p);
    X::Rakuish::V3::NotFound.new(:detail("文件不存在: {$f.Str}")).throw
        unless $f.e || $f.l;
    X::Rakuish::V3::Path.new(:detail("不是普通文件: {$f.Str}")).throw
        unless $f.f;

    my Int $cap = $max-bytes // $!max-bytes;
    my Int $sz  = (try { $f.s } // 0);
    X::Rakuish::V3::Limit.new(:detail("读取超限: {$sz} > {$cap} 字节 ({$f.Str})")).throw
        if $cap > 0 && $sz > $cap;

    my Int $start = ($offset // 0) max 0;

    if $bin {
        my $blob = $f.slurp(:bin);
        return $blob unless $offset.defined || $limit.defined;
        my Int $len = ($limit // ($blob.elems - $start)) max 0;
        return $blob.subbuf($start, $len min ($blob.elems - $start));
    }

    my Str $text = $f.slurp(:enc($enc));
    return $text unless $offset.defined || $limit.defined;
    my Int $len = ($limit // ($text.chars - $start)) max 0;
    $text.substr($start, $len min ($text.chars - $start))
}

# ── write / append ────────────────────────────────────────────────────
# :atomic 走「同目录临时文件 + rename」；Windows 上目标已存在时 rename 无法覆盖，
# 会降级为先 unlink 再 rename，并把 WriteResult.atomic 如实标成 False —— 不撒谎。
method write($p, $data, Bool :$append = False, Bool :$atomic = True,
             Bool :$mkdir = False, Bool :$backup = False,
             Bool :$bin = False, Str :$enc = 'utf-8' --> WriteResult) {

    my IO::Path $f = self!resolve($p);
    my $bytes = self!bytes($data, $enc);
    my Int $n = $bytes.elems;

    X::Rakuish::V3::Limit.new(:detail("写入超限: {$n} > {$!max-bytes} 字节 ({$f.Str})")).throw
        if $!max-bytes > 0 && $n > $!max-bytes;

    self!ensure-parent($f.parent) if $mkdir;
    X::Rakuish::V3::NotFound.new(:detail("父目录不存在: {$f.parent.Str}（需要 :mkdir）")).throw
        unless $f.parent.d;

    # 追加是流式的，与「整体替换」的原子写语义互斥
    if $append {
        my Bool $ok = so try { $f.spurt($bytes, :bin, :append); True };
        unless $ok {
            my $fh = $f.open(:a, :bin);
            LEAVE { try $fh.close }
            $fh.write($bytes);
        }
        return WriteResult.new(:path($f), :bytes($n), :atomic(False));
    }

    my Str $backup-path = '';
    if $backup && $f.e {
        my IO::Path $bak = IO::Path.new($f.Str ~ '.bak');
        $bak.spurt($f.slurp(:bin), :bin);
        $backup-path = $bak.Str;
    }

    return WriteResult.new(:path($f), :bytes($n), :atomic(False),
                           :backup($backup-path))
        unless $atomic;

    my Str $tmp-name = $f.Str ~ ".rakuish-v3-{$*PID}-{(now * 1e6).Int}.tmp";
    my IO::Path $tmp = IO::Path.new($tmp-name);
    LEAVE { try $tmp.unlink if $tmp.e }

    $tmp.spurt($bytes, :bin);

    my Bool $did-atomic = False;
    if $f.e {
        # POSIX 的 rename(2) 可覆盖；Windows 的 MoveFileEx 不行，需要显式降级
        $did-atomic = so try { $tmp.rename($f); True };
        unless $did-atomic {
            $f.unlink;
            $tmp.rename($f);
        }
    }
    else {
        $tmp.rename($f);
        $did-atomic = True;
    }

    WriteResult.new(:path($f), :bytes($n), :atomic($did-atomic),
                    :backup($backup-path))
}

method append($p, $data, Bool :$mkdir = False, Str :$enc = 'utf-8' --> WriteResult) {
    self.write($p, $data, :append, :$mkdir, :$enc)
}

# ── ls / stat ─────────────────────────────────────────────────────────
method ls($p = '.', Bool :$all = False, Bool :$recursive = False,
          Int :$max-depth, Bool :$follow-symlinks = False --> List) {
    my IO::Path $d = self!resolve($p);
    X::Rakuish::V3::NotFound.new(:detail("目录不存在: {$d.Str}")).throw unless $d.d;
    my $limit = $max-depth // ($recursive ?? Inf !! 1);
    self!walk($d, 1, $limit, :$all, :$follow-symlinks)
}

method !walk(IO::Path $d, Int $depth, $limit,
             Bool :$all, Bool :$follow-symlinks --> List) {
    my @out;
    for (try { $d.dir } // ()) -> $child {
        next if !$all && $child.basename.starts-with('.');
        @out.push($child);
        if $depth < $limit && $child.d && (!$child.l || $follow-symlinks) {
            @out.append(self!walk($child, $depth + 1, $limit,
                                  :$all, :$follow-symlinks));
        }
    }
    @out.List
}

method stat($p --> Stat) {
    my IO::Path $f = self!resolve($p);
    X::Rakuish::V3::NotFound.new(:detail("路径不存在: {$f.Str}")).throw
        unless $f.e || $f.l;
    Stat.new(
        path       => $f,
        size       => (($f.f ?? (try { $f.s } // 0) !! 0)),
        is-file    => so($f.f),
        is-dir     => so($f.d),
        is-symlink => so($f.l),
        readable   => so(try { $f.r }),
        writable   => so(try { $f.w }),
        executable => so(try { $f.x }),
        mode       => ((try { $f.mode.Int } // 0)),
        modified   => (try { $f.modified } // Instant),
    )
}

# ── rm ────────────────────────────────────────────────────────────────
# 不跟随符号链接：链接只 unlink，绝不递归进目标；拒绝删文件系统根。
# dry-run 返回计划（路径列表），一个字节都不动。
method rm($p, Bool :$recursive = False, Bool :$force = False,
          Bool :$dry-run = False --> Result) {
    my IO::Path $f = self!resolve($p);
    X::Rakuish::V3::Sandbox.new(:detail("拒绝删除文件系统根: {$f.Str}")).throw
        if $f.parent.Str eq $f.Str;

    unless $f.e || $f.l {
        return Result.new(:ok, :op<rm>, :out('no-op: 不存在')) if $force;
        X::Rakuish::V3::NotFound.new(:detail("不存在: {$f.Str}")).throw;
    }

    my @plan = self!rm-plan($f, :$recursive);
    return Result.new(:ok, :op<rm>, :value(@plan.map(*.[1].Str).List),
                      :out("dry-run: {@plan.elems} 项")) if $dry-run;

    # plan 本身已是后序（子项在前、父目录在后），按原序执行即可。
    # ⚠ 不要 reverse：reverse 会先 rmdir 非空父目录，再删子项 —— 父目录
    #   永远删不掉，而 try 会把失败吞掉，返回一个 ok=True 的假绿结果。
    my Str @errs;
    for @plan -> $e {
        my IO::Path $target = $e[1];
        my Bool $done = so try {
            $e[0] eq 'dir' ?? $target.rmdir !! $target.unlink;
            True
        };
        @errs.push("{$e[0]}: {$target.Str}") unless $done;
    }
    my Bool $gone = !($f.e || $f.l);
    @errs.push("目标仍存在: {$f.Str}") unless $gone;

    my Bool $ok = !@errs.elems;
    Result.new(:ok($ok), :code($ok ?? 0 !! 1), :op<rm>,
               :value(@plan.elems), :out("removed {@plan.elems} 项"),
               :err(@errs.join('; ')))
}

method !rm-plan(IO::Path $f, Bool :$recursive --> List) {
    my @out;
    if $f.l {
        @out.push(['link', $f]);                    # 关键：只看链接本身
    }
    elsif $f.d {
        X::Rakuish::V3::Path.new(:detail("目录需要 :recursive: {$f.Str}")).throw
            unless $recursive;
        for (try { $f.dir } // ()) -> $c {
            @out.append(self!rm-plan($c, :recursive));
        }
        @out.push(['dir', $f]);                     # 子项在前，父目录在后
    }
    else {
        @out.push(['file', $f]);
    }
    @out.List
}

# ── cp / mv / mkdir ───────────────────────────────────────────────────
method cp($from, $to, Bool :$recursive = False,
          Bool :$overwrite = False --> Result) {
    my IO::Path $a = self!resolve($from);
    my IO::Path $b = self!resolve($to);
    X::Rakuish::V3::NotFound.new(:detail("源不存在: {$a.Str}")).throw unless $a.e || $a.l;
    X::Rakuish::V3::Exists.new(:detail("目标已存在: {$b.Str}（需要 :overwrite）")).throw
        if $b.e && !$overwrite;
    X::Rakuish::V3::Unsupported.new(:detail("Phase 1 不复制符号链接: {$a.Str}")).throw
        if $a.l;
    my Int $n = self!copy-one($a, $b, :$recursive);
    Result.new(:ok, :op<cp>, :value($n))
}

method !copy-one(IO::Path $a, IO::Path $b, Bool :$recursive --> Int) {
    if $a.d {
        X::Rakuish::V3::Path.new(:detail("目录需要 :recursive: {$a.Str}")).throw
            unless $recursive;
        $b.mkdir unless $b.d;
        my Int $n = 0;
        for (try { $a.dir } // ()) -> $c {
            $n += self!copy-one($c, $b.add($c.basename), :recursive);
        }
        $n
    }
    else {
        X::Rakuish::V3::Limit.new(:detail("复制超限: {$a.s} 字节")).throw
            if $!max-bytes > 0 && (try { $a.s } // 0) > $!max-bytes;
        $b.spurt($a.slurp(:bin), :bin);
        1
    }
}

method mv($from, $to, Bool :$overwrite = False --> Result) {
    my IO::Path $a = self!resolve($from);
    my IO::Path $b = self!resolve($to);
    X::Rakuish::V3::NotFound.new(:detail("源不存在: {$a.Str}")).throw unless $a.e || $a.l;
    if $b.e {
        X::Rakuish::V3::Exists.new(:detail("目标已存在: {$b.Str}（需要 :overwrite）")).throw
            unless $overwrite;
        X::Rakuish::V3::Unsupported.new(:detail("Phase 1 不支持覆盖目录: {$b.Str}")).throw
            if $b.d;
        $b.unlink;
    }
    my Bool $renamed = so try { $a.rename($b); True };
    unless $renamed {
        self.cp($from, $to, :recursive($a.d), :overwrite);
        self.rm($from, :recursive($a.d), :force);
    }
    Result.new(:ok, :op<mv>, :value($b.Str))
}

method mkdir($p, Bool :$parents = True --> Result) {
    my IO::Path $d = self!resolve($p);
    return Result.new(:ok, :op<mkdir>, :out('已存在')) if $d.d;
    self!ensure-parent($d.parent) if $parents;
    $d.mkdir;
    Result.new(:ok, :op<mkdir>, :value($d.Str))
}

method !ensure-parent(IO::Path $d) {
    return if $d.d;
    my @chain;
    my IO::Path $cur = $d;
    while !$cur.d {
        @chain.push($cur);
        my $p = $cur.parent;
        last if $p.Str eq $cur.Str;
        $cur = $p;
    }
    for @chain.reverse -> $x { try $x.mkdir }
}

# ── glob（Phase 1 基础版：* 与 ?；** / 字符集 / brace 留给 Phase 2）────
# 模式匹配的是**相对 root 的路径**，且 * 不跨目录分隔符（标准 glob 语义）。
#
# 刻意不用动态正则：Raku 的 rx/<$rx-str>/ 会把插值文本当正则代码解析，
# 模式里的 `/` 和 `.` 都会变成元字符（实测 `/` 直接编译失败）。
# 这里用经典双指针回溯，行为确定、无注入面。
method !glob-match(Str $s, Str $pat --> Bool) {
    my @s = $s.comb;
    my @p = $pat.comb;
    my Int $i = 0;
    my Int $j = 0;
    my Int $star = -1;
    my Int $mark = 0;

    while $i < @s.elems {
        if $j < @p.elems && (@p[$j] eq '?' || @p[$j] eq @s[$i]) {
            $i++; $j++;
        }
        elsif $j < @p.elems && @p[$j] eq '*' {
            $star = $j;
            $mark = $i;
            $j++;
        }
        elsif $star >= 0 {
            # * 每回溯一次多吞一个字符，但绝不能吞掉 '/'
            return False if $mark >= @s.elems || @s[$mark] eq '/';
            $mark++;
            $i = $mark;
            $j = $star + 1;
        }
        else {
            return False;
        }
    }
    $j++ while $j < @p.elems && @p[$j] eq '*';
    $j == @p.elems
}

method glob(Str $pattern, $root = '.', Bool :$all = False --> List) {
    my IO::Path $r = self!resolve($root);
    my Str $prefix = $r.Str.subst(:g, '\\', '/');
    $prefix ~= '/' unless $prefix.ends-with('/');
    my Str $pat = $pattern.subst(:g, '\\', '/');

    self.ls($root, :$all, :recursive).grep({
        my Str $s = .Str.subst(:g, '\\', '/');
        my Str $rel = $s.starts-with($prefix) ?? $s.substr($prefix.chars) !! $s;
        self!glob-match($rel, $pat)
    }).List
}
