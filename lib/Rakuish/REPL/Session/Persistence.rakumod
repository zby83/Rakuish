# Rakuish::REPL::Session::Persistence —— 快照 + store（0.148.0 / ADR-0062 / V-352）
#
# 两个功能都是「跨会话保存 / 恢复」。区别在触发方式与值格式：
#   · 快照：每格成功后自动写，按 cwd 分文件，只存声明 + 白名单纯值；
#     恢复时按数据构造，不 EVAL 快照文本（ADR-0022 §12）；
#   · store：用户点名的显式导出，跨目录共用一份，拒绝要带理由；
#     载荷仍是 `.raku`，recall 时把声明拼成 prelude 再 EVAL。
#
# 状态归属（ADR-0061 §3.2 的规矩）：属性都在 Session 类上，本 role 只经
# 公开访问器读写 —— $.snapshot-on / $.snapshot-path / $.store-path /
# $.index / $.sys / %.state / @.decls / %.restored-info / @.restore-failed。
#
# EVAL 不在本文件里做：EVAL 的词法包决定用户 `my class Foo` 的命名空间，
# 在 role 里 EVAL 会得到 `…::Persistence::Foo`。快照恢复已改为白名单解码；
# 仍需 EVAL 的只剩 store 的 `.raku` 载荷，统一走 Session 的
# !eval-in-session（ADR-0062 §3）。

unit role Rakuish::REPL::Session::Persistence;

use Rakuish::Result;
use Rakuish::Audit;  # 快照路径用同一个 FNV 指纹（ADR-0022）
use JSON::Fast;      # 冻结数据（frozen 记录）用的是 JSON 文本
# Rakuish::Snapshot / Rakuish::Store 从 1.31.2 起延迟加载（方法内 require）：
# 这两个模块合计 ~220ms 编译期加载，而大多数会话从不用 store、快照也只在
# 第一次保存前需要 —— 移到方法里后，`-e` / 普通启动省掉这笔开销。
# 调用点全部是 `Rakuish::Snapshot::…` / `Rakuish::Store::…` 全限定形式，
# 与 require 兼容，不需要改调用语法。

# ── 会话快照（0.84.0 / ADR-0022）─────────────────────────────────────
# 路径：RAKUISH_SNAPSHOT 显式指定 → $*HOME/.rakuish/session-<cwd指纹>.json
# → 空（纯内存）。按 cwd 分文件是为了让不同项目的会话互不覆盖。
method init-snapshot(--> Nil) {
    $.snapshot-on = !(%*ENV<RAKUISH_NO_SNAPSHOT> // '').Str.chars;
    my Str $p = (%*ENV<RAKUISH_SNAPSHOT> // '').Str;
    my IO::Path $dir;
    unless $p.chars {
        my $home = try { $*HOME };
        if $home.defined {
            my $d = $home.add('.rakuish');
            my Str $key = Rakuish::Audit::fingerprint($.sys.cwd.Str).substr(0, 12);
            $p = $d.add("session-{$key}.json").Str;
            $dir = $d;
        }
    }
    $.snapshot-path = $p;
    # T1：只在默认目录、且用户没关清理时跑一次。显式 RAKUISH_SNAPSHOT 不参与
    # （那是用户点名的文件 / 目录，不归清理管）。失败只提示一次，绝不影响求值。
    # 1.31.1：目录可能堆上千份快照，Windows 上逐个 open/stat 要 1.5s+，
    # 改为每 6 小时最多扫一次；`-e` 由 CLI 传 `:!snapshot-prune` 完全跳过。
    # 1.31.2：require 只在真正要清理时才加载 Rakuish::Snapshot —— 这个模块
    # 编译期约 164ms，而路径计算本身不需要它。
    if $dir.defined && $.snapshot-prune
            && !(%*ENV<RAKUISH_NO_SNAPSHOT_PRUNE> // '').Str.chars {
        require Rakuish::Snapshot;
        if Rakuish::Snapshot::prune-due($dir) {
            my %pr;
            try { %pr = Rakuish::Snapshot::prune-snapshots($dir, :keep-path($p)) };
            Rakuish::Snapshot::mark-prune($dir);
            note "! 快照清理：{%pr<errors>} 个文件无法删除（不影响求值）"
                if (%pr<errors> // 0) > 0;
        }
    }
    Nil
}

# 每格成功后调用。计数在 Session 的 `$.snapshot-delta-count` 上
# （role 不持有类状态，ADR-0060 §3.2）。任何失败都吞掉：快照是**附加价值**，
# 不能因为它写不出去就让求值失败。
#
# 按 key 增量写（ADR-0022 §10）。一格只可能改动它点名的变量
# （`@names`，由 !eval-raku 的别名循环收集），所以只把这几个变量的
# 新记录追加到 `.jsonl`，底稿保持不动。没有变化就不写盘。
# `:force` = 折叠成完整底稿（优雅退出 / 首次创建 / 达到阈值）。
# `:decls-changed` = 本格动了声明缓存，增量记录里要带上完整声明列表。
method save-snapshot(:@names = (), Bool :$decls-changed = False,
                     Bool :$force = False --> List) {
    # 1.33.0 / Phase 1：守卫提到 require 之前 —— minimal（-e）快照关闭时
    # 连 Rakuish::Snapshot（编译期 ~164ms）都不加载。行为不变（同一返回值）。
    return ().List unless $.snapshot-on && $.snapshot-path.chars;
    require Rakuish::Snapshot;
    my IO::Path $path = $.snapshot-path.IO;

    my Bool $base-exists = $path.e;
    my Bool $need-full = $force || !$base-exists;
    if !$need-full && !@names.elems && !$decls-changed {
        return ().List;                 # 这一格没有可持久的变化
    }

    if $need-full {
        my %snap = Rakuish::Snapshot::capture(
            %.state, @.decls,
            :cwd($.sys.cwd.Str),
            :session('local'),
            :rakuish(($?DISTRIBUTION.meta<version> // '').Str),
        );
        $.snapshot-delta-count = 0;
        try { Rakuish::Snapshot::compact(%snap, $path) };
        return Rakuish::Snapshot::limit-skipped(%snap);
    }

    my %part = Rakuish::Snapshot::capture-keys(%.state, @names);
    my @skips = Rakuish::Snapshot::limit-skipped(%part);
    my %entry = (
        'saved-at' => DateTime.now.Str,
        state      => %part<state>,
    );
    %entry<decls> = @.decls.map({
        %( key     => (.<key>  // '').Str,
           src     => (.<src>  // '').Str,
           name    => (.<name> // '').Str,
           'is-type' => ?(.<is-type>) )
    }).List if $decls-changed;

    my Bool $ok = False;
    try { $ok = Rakuish::Snapshot::save-delta(%entry, $path) };
    return ().List unless $ok;

    $.snapshot-delta-count = $.snapshot-delta-count + 1;
    my Int $every = Rakuish::Snapshot::compact-every();
    if $.snapshot-delta-count >= $every {
        my %snap = Rakuish::Snapshot::capture(
            %.state, @.decls,
            :cwd($.sys.cwd.Str),
            :session('local'),
            :rakuish(($?DISTRIBUTION.meta<version> // '').Str),
        );
        $.snapshot-delta-count = 0;
        try { Rakuish::Snapshot::compact(%snap, $path) };
        @skips = Rakuish::Snapshot::limit-skipped(%snap);
    }
    @skips.List;
}

# T4：只读的 `snapshot` 会话命令。回答「启动后变量为什么少了一半」：
# 快照开没开、底稿在哪、有没有未折叠增量、增量坏了几行、待折叠计数多少。
# 硬约束：不折叠、不写盘、不改 $.snapshot-delta-count；坏行必须宽容跳过。
method cmd-snapshot(--> Result) {
    require Rakuish::Snapshot;
    my @lines;
    my Str $path = $.snapshot-path;
    @lines.push("快照: on={$.snapshot-on ?? 'true' !! 'false'}");
    unless $path.chars {
        @lines.push('  路径: （未设置：纯内存会话）');
        return Result.new(:ok, :op<snapshot>, :out(@lines.join("\n")));
    }
    @lines.push("  路径: {$path.subst(:g, '\\', '/')}");

    my IO::Path $p = $path.IO;
    my IO::Path $bak = $p.parent.add($p.basename ~ '.bak');
    my Str $base = '缺失';
    my IO::Path $read = $p;
    $read = $bak if !$p.e && $bak.e;
    if $read.e {
        my $text = try { $read.slurp(:enc<utf-8>) };
        if $text.defined && $text ~~ Str && $text.chars {
            my $h = try { from-json($text) };
            if $h.defined && $h ~~ Hash {
                my %s = $h.Hash;
                my Int $nv = (%s<state> // %{}).elems;
                my Str $ver = (%s{'snapshot-version'} // '?').Str;
                my Str $at = (%s{'saved-at'} // '').Str;
                $base = "v{$ver} / {$at} / {$nv} 变量";
            }
            else {
                $base = '无法解析（坏 JSON）';
            }
        }
    }
    # 只读统计：文件可能在 .e 与 .s 之间被别的进程删掉，失败一律按 0 计。
    my sub safe-size(IO::Path $f --> Int) {
        return 0 unless $f.e;
        my $s = try { $f.s };
        return 0 unless $s.defined;      # .defined 同时把 Failure 标记为已处理
        $s.Int
    }

    my Str $src = ($read.e && $read ne $p) ?? '（底稿缺失，回退 .bak）' !! '';
    @lines.push("  底稿: {$base}（{safe-size($read)} 字节）{$src}");

    my IO::Path $dp = Rakuish::Snapshot::delta-path($p);
    if $dp.e {
        my Int $good = 0;
        my Int $bad = 0;
        my $text = try { $dp.slurp(:enc<utf-8>) };
        if $text.defined && $text ~~ Str {
            for $text.lines -> $line {
                next unless $line.trim.chars;
                my $e = try { from-json($line) };
                ($e.defined && $e ~~ Hash) ?? ++$good !! ++$bad;
            }
        }
        @lines.push("  增量: {$good} 行有效 / {$bad} 行坏（{safe-size($dp)} 字节）");
    }
    else {
        @lines.push('  增量: 无（全部已折叠）');
    }

    my Int $every = Rakuish::Snapshot::compact-every();
    @lines.push("  待折叠: {$.snapshot-delta-count} / {$every}");
    my %contract = Rakuish::Snapshot::contract();
    @lines.push("  契约: {%contract<schema>}（声明重放 + 纯值白名单解码；不执行快照文本）");
    @lines.push("  可恢复类型: {(%contract<value-types> // []).join(' / ')} + freeze/thaw");
    @lines.push("  不恢复: 闭包 / 资源句柄 / 超限值 / 未注册自定义对象（恢复为 Any 并记入 lost-reasons）");

    if $.snapshot-on && $read.e {
        my %loaded = Rakuish::Snapshot::load($p);
        my %st = (%loaded<state> // %{}).Hash;
        my Int $invalid = 0;
        for %st.values -> %c {
            ++$invalid if (%c<kind> // '').Str eq 'invalid';
        }
        my Int $n = %st.elems;
        @lines.push("  变量: {$n} 个（其中 {$n - $invalid} 可恢复 / {$invalid} 失效）");
    }
    Result.new(:ok, :op<snapshot>, :out(@lines.join("\n")));
}

# 1.37.0 / P2：显式检查点。立刻把当前声明与纯值折叠写入快照（不等阈值/退出），
# 可选同时导出可重放脚本（复用 cells --text）。用户/Agent 在关键节点主动调用，
# 比每格全量重放便宜、也比崩溃后的自动恢复更可控。
method cmd-checkpoint(Str $raw --> Result) {
    LEAVE { $.skip-cell = True }
    require Rakuish::Snapshot;
    my Str $usage = '用法: checkpoint [--script <文件>] [--json]'
        ~ "\n  立即把当前声明与纯值折叠写入快照（user-invoked checkpoint）"
        ~ "\n  --script <文件>  同时导出可重放脚本（只含输入，可直接 rakuish 文件）"
        ~ "\n  --json           输出结构化回执";

    my Str $trimmed = $raw.trim;
    my Str $body = $trimmed.chars > 10 ?? $trimmed.substr(10).trim !! '';
    my @argv = $body.chars ?? $.parse.split-argv($body) !! ();
    my Str $script = '';
    my Bool $json = False;
    my Bool $help = False;
    my Str $bad = '';
    my Int $i = 0;
    while $i < @argv.elems {
        my Str $a = @argv[$i].Str;
        if $a eq '--help' || $a eq '-h' { $help = True }
        elsif $a eq '--json' { $json = True }
        elsif $a eq '--script' {
            ++$i;
            if $i < @argv.elems { $script = @argv[$i].Str }
            else { $bad = 'checkpoint: --script 后面要给文件路径' }
        }
        elsif $a.starts-with('--script=') { $script = $a.substr(9) }
        elsif $a.starts-with('-') { $bad = "checkpoint: 未知选项 {$a}" }
        elsif !$script.chars { $script = $a }
        else { $bad = "checkpoint: 多余的参数 {$a}" }
        last if $bad.chars;
        ++$i;
    }
    return Result.new(:ok, :op<checkpoint>, :out($usage)) if $help;
    if $bad.chars {
        return Result.new(:!ok, :code(2), :op<checkpoint>,
                          :err($bad ~ "\n" ~ $usage));
    }
    unless $.snapshot-on && $.snapshot-path.chars {
        return Result.new(:!ok, :code(1), :op<checkpoint>,
            :err('checkpoint: 快照已关闭或没有快照路径（RAKUISH_NO_SNAPSHOT / RAKUISH_SNAPSHOT）'));
    }

    my @skips = self.save-snapshot(:force);
    my IO::Path $spath = $.snapshot-path.IO;
    unless $spath.e {
        return Result.new(:!ok, :code(1), :op<checkpoint>,
            :err("checkpoint: 快照写入失败（{$spath}）"));
    }
    my %loaded = Rakuish::Snapshot::load($spath);
    my Int $nd = (%loaded<decls> // []).List.elems;
    my %st = (%loaded<state> // %{}).Hash;
    my Int $ninv = (%loaded<invalid> // []).List.elems;

    my Str $script-path = '';
    my Int $ncells = 0;
    if $script.chars {
        my Str $q = $script ~~ /\s/ ?? '"' ~ $script ~ '"' !! $script;
        my $sr = self.cmd-cells('cells --text ' ~ $q);
        unless $sr.ok {
            return Result.new(:!ok, :code(($sr.code || 1).Int), :op<checkpoint>,
                :err('checkpoint: 脚本导出失败：' ~ $sr.err));
        }
        $script-path = ($sr.value<path> // $script).Str;
        $ncells = ($sr.value<cells> // 0).Int;
    }

    my %receipt = %(
        schema   => Rakuish::Snapshot::schema-id(),
        snapshot => $spath.Str.subst(:g, '\\', '/'),
        decls    => $nd,
        vars     => %st.elems,
        invalid  => $ninv,
        skipped  => @skips.List,
    );
    if $script-path.chars {
        %receipt<script> = $script-path.subst(:g, '\\', '/');
        %receipt<cells>  = $ncells;
    }
    my @lines;
    @lines.push('检查点已保存（' ~ Rakuish::Snapshot::schema-id() ~ '）');
    @lines.push("  快照: {$spath.Str.subst(:g, '\\', '/')}"
        ~ "（{$nd} 条声明 / {%st.elems} 个变量 / {$ninv} 项未保存）");
    if $script-path.chars {
        @lines.push("  脚本: {$script-path.subst(:g, '\\', '/')}"
            ~ "（{$ncells} 格；重放: rakuish 文件 或 source 文件）");
    }
    if @skips.elems {
        @lines.push('  提示: ' ~ @skips.map({ .<name> ~ '（' ~ .<reason> ~ '）' }).join('、'));
    }
    if $json {
        return Result.new(:ok, :op<checkpoint>,
            :out(to-json(%receipt, :pretty)), :value(%receipt));
    }
    Result.new(:ok, :op<checkpoint>, :out(@lines.join("\n")), :value(%receipt));
}

# 从快照恢复。只做两件事：把声明填回缓存、把纯值灌回 %.state。
# 返回摘要 %( decls, vars, failed, lost-reasons, schema, saved-at )。
#
# 值必须**带着 prelude 一起 EVAL**：Raku 的 `EVAL` 定义的类型不会跨 EVAL
# 存活（实测），所以 `Foo.new(...)` 单独求值只会得到「Undeclared routine」。
method restore-snapshot(%snap --> Hash) {
    require Rakuish::Snapshot;
    my @decls = (%snap<decls> // []).List;
    my %values = (%snap<state> // %{}).Hash;
    return %( decls => 0, vars => 0, failed => ().List, 'saved-at' => '' )
        unless @decls.elems || %values.elems;

    my @srcs;
    for @decls -> %d {
        my Str $src = (%d<src> // '').Str;
        next unless $src.chars;
        @srcs.push($src);
        @.decls.push(%(
            key       => (%d<key>  // '').Str,
            src       => $src,
            name      => (%d<name> // '').Str,
            'is-type' => ?(%d{'is-type'} // False),
        ));
    }
    self.mark-symbols-dirty if @decls.elems;

    my Int $ok-vars = 0;
    my @failed;
    my %lost-reasons;
    my @data;    # (name, 编码数据：v3 是 Hash{'v'}，v2 是 JSON 字符串)
    my @frozen;  # (name, type, json)
    %.pending-thaw = %{};
    for %values.kv -> $k, %c {
        given (%c<kind> // '').Str {
            when 'data'  { @data.push(($k, %c<data>)) }
            when 'nil'   { %.state{$k} = Any; ++$ok-vars }
            when 'frozen' {
                @frozen.push(($k, (%c<type> // '').Str, (%c<data> // '').Str));
            }
            # 旧版（1.5.3 及更早）把值存成 `.raku` 文本，恢复时靠 EVAL。
            # 那正是本次改掉的做法：不执行快照文本，如实记入失败列表。
            when 'value' {
                %.state{$k} = Any; @failed.push($k);
                %lost-reasons{$k} = 'legacy `.raku` 文本记录：按契约不执行快照文本';
            }
            default {
                %.state{$k} = Any; @failed.push($k);
                my Str $why = (%c<reason> // '').Str;
                %lost-reasons{$k} = $why.chars ?? $why !! '无效记录（类型不在白名单或数据损坏）';
            }
        }
    }

    # 数据记录：只按白名单重建（Rakuish::Snapshot::decode），不执行任何文本。
    # 一条坏记录不影响其它变量：逐条 try，失败的进 failed（ADR-0022 §12）。
    # v3 起 `data` 是内嵌结构 `%( 'v' => 编码结果 )`，直接解；v2 底稿里
    # 它是 JSON 字符串，仍要先 `from-json` 一次（旧快照要能读）。
    for @data -> $d {
        my Str $k = $d[0];
        my $raw = $d[1];
        my $v;
        my Bool $ok2 = False;
        my Bool $v3 = False;
        if $raw ~~ Hash { $v3 = $raw{'v'}:exists }
        if $v3 {
            try {
                $v = Rakuish::Snapshot::decode($raw{'v'});
                $ok2 = True;
            }
        }
        elsif $raw ~~ Str && $raw.chars {
            try {
                $v = Rakuish::Snapshot::decode(from-json($raw));
                $ok2 = True;
            }
        }
        if $ok2 {
            %.state{$k} = $v;
            ++$ok-vars;
        }
        else {
            %.state{$k} = Any;
            @failed.push($k);
            %lost-reasons{$k} = '纯值解码失败（数据损坏或类型标签未知）';
        }
    }

    # frozen 记录：看 thaw 注册了没有。恢复时重放的声明里若有 `use`，
    # 模块自己的 register 会在上面那次 EVAL 里生效；rc 里的注册晚于此，
    # 所以拿不到 thaw 的先记成 pending，等 rc 跑完再试（ADR-0022 §11）。
    for @frozen -> $f {
        my Str $k    = $f[0];
        my Str $type = $f[1];
        my Str $json = $f[2];
        my Bool $thawed = False;
        my $v;
        if $json.chars && Rakuish::Snapshot::thawable($type) {
            try {
                $v = Rakuish::Snapshot::thaw($type, from-json($json));
                $thawed = True;
            }
        }
        if $thawed {
            %.state{$k} = $v;
            ++$ok-vars;
        }
        else {
            # 变量先占位成 Any：后面任何一格引用它都不至于 Undeclared。
            %.state{$k} = Any;
            @failed.push($k);
            %lost-reasons{$k} = $type.chars
                ?? "尚未注册 {$type} 的 thaw（rc 注册后可再试 thaw-pending）"
                !! 'frozen 记录缺少类型名';
            %.pending-thaw{$k} = %( type => $type, data => $json );
        }
    }

    # 旧版底稿（v1 / v2）恢复成功后立刻重写为当前版本：
    #   · v1 没有增量日志的概念，load 对 v1 原样返回、不回放；若不升级，
    #     之后追加的 `.jsonl` 会在下次 load 因版本早退被丢掉；
    #   · v2 的 `data` 是 JSON 字符串，重写成 v3 的内嵌结构后，
    #     下次恢复不必再逐条 `from-json`。
    self.save-snapshot(:force)
        if ((%snap{'snapshot-version'} // 0).Int < Rakuish::Snapshot::snapshot-version());

    $.index = 0;
    %.restored-info = %(
        decls    => @srcs.elems,
        vars     => $ok-vars,
        failed   => @failed.List,
        'lost-reasons' => %lost-reasons,
        schema   => (%snap<schema> // Rakuish::Snapshot::schema-id()).Str,
        'saved-at' => (%snap{'saved-at'} // '').Str,
    );
    @.restore-failed = @failed.List;
    %.restored-info;
}

method restored(--> Hash) { %.restored-info }

# 重试还没解冻的变量（ADR-0022 §11）。恢复发生在 rc 之前，而 rc 正是
# 注册 thaw 的地方，所以第一次恢复时多半拿不到 thaw —— 这个方法是
# 「注册之后补一次」。返回本次新救回来的个数。
#
# 每次调用都遍历全部 pending：数量等于「快照里 frozen 且当前无 thaw 的变量」，
# 正常是个位数；反复失败也不会写盘，只更新摘要。
method thaw-pending(--> Int) {
    require Rakuish::Snapshot;
    return 0 unless %.pending-thaw.elems;
    my Int $n = 0;
    my @restored;
    for %.pending-thaw.keys.sort -> $k {
        my %p = %.pending-thaw{$k};
        my Str $type = (%p<type> // '').Str;
        my Str $json = (%p<data> // '').Str;
        next unless $type.chars && $json.chars;
        next unless Rakuish::Snapshot::thawable($type);
        my Bool $ok = False;
        my $v;
        try {
            $v = Rakuish::Snapshot::thaw($type, from-json($json));
            $ok = True;
        }
        next unless $ok;
        %.state{$k} = $v;
        %.pending-thaw{$k}:delete;
        @restored.push($k);
        ++$n;
    }
    if $n && %.restored-info.elems {
        %.restored-info<vars> = (%.restored-info<vars> // 0).Int + $n;
        my %done = @restored.map({ $_ => True });
        my @left = (%.restored-info<failed> // []).List.grep({ !%done{$_} });
        %.restored-info<failed> = @left.List;
        if %.restored-info<lost-reasons> ~~ Hash {
            my %lr = %.restored-info<lost-reasons>.Hash;
            %lr{$_}:delete for @restored;
            %.restored-info<lost-reasons> = %lr;
        }
        @.restore-failed = @left.List;
    }
    $n;
}

# ── store：跨会话变量库（0.139.0 / V-343，评审 P2.6）────────────────────
# IPython 的 `%store`：点名保存几个变量，换个会话 `store -r` 拿回来。
# 判定复用 Rakuish::Snapshot::classify —— 闭包 / 资源 / 超限一律拒绝并给理由。
# 快照里「标记失效、恢复成 Any」是对的（它每格自动跑，不能因为一个闭包就
# 让整次快照失败）；这里反过来：用户点了名，静默跳过等于骗他，必须说清楚
# 为什么存不下。
#
# 为什么不直接复用快照：快照是整个 %.state 的自动镜像、按 cwd 分文件、每次
# 成功格都重写；`store` 是显式导出，跨目录共用一份，只写用户点名的那几个。
#
# 名字解析（`$x` / `x` 都认）：IPython 没有 sigil，Raku 有。用户不带 sigil 时
# 按 $ @ % & 找唯一匹配；两个都命中就报「名字不唯一」，而不是替他挑一个。
method cmd-store(Str $raw --> Result) {
    require Rakuish::Snapshot;
    require Rakuish::Store;
    my Str $usage = '用法: store [-r|-d|-l] [--clear] [-f 文件] [名字...]'
        ~ "\n  不带模式：把变量存进库（跨会话、跨目录；默认 \$*HOME/.rakuish/store.json）"
        ~ "\n  -r（--recall）：从库里读回变量    -d（--delete）：从库里删掉"
        ~ "\n  -l（--list）：库里有什么          --clear：清空库"
        ~ "\n  名字可带 sigil（\$x / @rows / %cfg）；不带 sigil 时自动找唯一匹配";

    my @tok = $raw.trim.split(/\s+/);
    my @names;
    my Str $mode = 'save';
    my Str $file = '';
    my Bool $clear = False;
    my Bool $help = False;
    my Str $bad = '';
    my Int $i = 1;
    while $i < @tok.elems {
        my Str $a = @tok[$i];
        if $a eq '--help' || $a eq '-h' {
            $help = True;
        }
        elsif $a eq '-r' || $a eq '--recall' {
            if $mode ne 'save' && $mode ne 'recall' { $bad = 'store: 一次只能用一个模式（-r / -d / -l）'; }
            else { $mode = 'recall'; }
        }
        elsif $a eq '-d' || $a eq '--delete' {
            if $mode ne 'save' && $mode ne 'delete' { $bad = 'store: 一次只能用一个模式（-r / -d / -l）'; }
            else { $mode = 'delete'; }
        }
        elsif $a eq '-l' || $a eq '--list' {
            if $mode ne 'save' && $mode ne 'list' { $bad = 'store: 一次只能用一个模式（-r / -d / -l）'; }
            else { $mode = 'list'; }
        }
        elsif $a eq '--clear' {
            $clear = True;
        }
        elsif $a eq '-f' || $a eq '--file' {
            ++$i;
            if $i < @tok.elems { $file = @tok[$i] }
            else { $bad = 'store: -f 后面要给文件路径'; }
        }
        elsif $a.starts-with('-') {
            $bad = "store: 未知选项 {$a}";
        }
        else {
            @names.push($a);
        }
        last if $bad.chars;
        ++$i;
    }
    return Result.new(:ok, :op<store>, :out($usage)) if $help;
    if $bad.chars {
        return Result.new(:!ok, :code(2), :op<store>, :err($bad ~ "\n" ~ $usage));
    }
    if $clear && $mode ne 'save' {
        return Result.new(:!ok, :code(2), :op<store>,
            :err('store: --clear 不跟 -r / -d / -l 一起用' ~ "\n" ~ $usage));
    }

    my $path = $file.chars ?? $file.IO
             !! ($.store-path.chars ?? $.store-path.IO !! Rakuish::Store::store-path);
    my Str $where = $path.Str;
    my %data = Rakuish::Store::load($path);
    my %vars = (%data<vars> // %{}).Hash;

    # --clear：清空库里所有变量（文件本身留着，只是 vars 变空）。
    if $clear {
        my Int $before = %vars.keys.elems;
        my Bool $ok2 = Rakuish::Store::save(Rakuish::Store::empty-store(), $path);
        return $ok2
            ?? Result.new(:ok, :op<store>, :value(().List),
                          :out("store: 已清空 {$where}（原来 {$before} 个变量）"))
            !! Result.new(:!ok, :code(1), :op<store>, :err("store: 写不进去: {$where}"));
    }

    # -l：只读，一行一个变量（名字 / 类型 / 长度的量级 / 保存时间）。
    if $mode eq 'list' {
        if @names.elems {
            return Result.new(:!ok, :code(2), :op<store>,
                :err("store: -l 不接受名字（{@names.join(' ')}）" ~ "\n" ~ $usage));
        }
        unless %vars.elems {
            return Result.new(:ok, :op<store>, :value(().List),
                              :out("库是空的（{$where}）"));
        }
        my @rows;
        my Int $wn = 0;
        my Int $wt = 0;
        for %vars.keys.sort -> $k {
            my %e = (%vars{$k} // %{}).Hash;
            my Str $tp = (%e<type> // 'Any').Str;
            my Str $rk = (%e<raku> // '').Str;
            my Str $at = (%e<saved-at> // '').Str;
            $wn = $k.chars if $k.chars > $wn;
            $wt = $tp.chars if $tp.chars > $wt;
            @rows.push([$k, $tp, $rk.chars, $at]);
        }
        my @lines = ("库: {$where}（{%vars.keys.elems} 个变量）",);
        for @rows -> $r {
            @lines.push('  ' ~ $r[0] ~ (' ' x ($wn - $r[0].chars + 2))
                             ~ $r[1] ~ (' ' x ($wt - $r[1].chars + 2))
                             ~ "{$r[2]} 字符  {$r[3]}");
        }
        return Result.new(:ok, :op<store>, :value(%vars.keys.List), :out(@lines.join("\n")));
    }

    # -d：从库里删掉点名的变量。库里没有的名字照常报出来（删不到 ≠ 成功）。
    if $mode eq 'delete' {
        unless @names.elems {
            return Result.new(:!ok, :code(2), :op<store>,
                :err('store: 要删哪些变量？' ~ "\n" ~ $usage));
        }
        my @gone;
        my @miss;
        for @names -> $given {
            my @cand = self!store-candidates($given, %vars.keys.List);
            if !@cand.elems { @miss.push($given); }
            elsif @cand.elems > 1 { @miss.push("{$given}（名字不唯一: {@cand.join(' / ')}）"); }
            else { %vars{@cand.head}:delete; @gone.push(@cand.head); }
        }
        my Bool $ok2 = Rakuish::Store::save(%( vars => %vars ), $path);
        my Str $msg = $ok2
            ?? "store: 从 {$where} 删了 {@gone.elems} 个变量" ~ (@gone.elems ?? ": {@gone.join(' ')}" !! '')
            !! "store: 写不进去: {$where}";
        my Str $err = @miss.elems ?? "库里没有: {@miss.join(', ')}（store -l 看有什么）" !! '';
        return Result.new(:ok($ok2 && !@miss.elems), :code($ok2 && !@miss.elems ?? 0 !! 1),
                          :op<store>, :value(@gone.List), :out($msg), :err($err));
    }

    # -r：读回。值带着 prelude 一起 EVAL —— Raku 的 EVAL 定义的类型不跨 EVAL
    # 存活（快照恢复踩过这个坑，ADR-0022 §4）。prelude = 本会话声明 + 条目里
    # 存的声明（条目声明让「换个会话」也能还原用户类实例）。
    if $mode eq 'recall' {
        unless @names.elems {
            return Result.new(:!ok, :code(2), :op<store>,
                :err('store: 要读回哪些变量？（store -l 看有什么）' ~ "\n" ~ $usage));
        }
        my Int $n = 0;
        my @err;
        my @restored;
        my Str $pkg = self.WHAT.^name ~ '::';
        for @names -> $given {
            my @cand = self!store-candidates($given, %vars.keys.List);
            if !@cand.elems {
                @err.push("库里没有: {$given}（store -l 看有什么）");
                next;
            }
            if @cand.elems > 1 {
                @err.push("{$given} 名字不唯一: {@cand.join(' / ')}（请带 sigil）");
                next;
            }
            my Str $key = @cand.head;
            my %e = (%vars{$key} // %{}).Hash;
            my Str $raku = (%e<raku> // '').Str;
            if !$raku.chars {
                @err.push("{$key} 的条目是空的（store -d 删掉重存）");
                next;
            }
            my @srcs;
            for @.decls -> $d {
                my Str $s = self!store-decl-src($d);
                @srcs.push($s) if $s.chars;
            }
            for (%e<decls> // []).List -> $d {
                my Str $s = self!store-decl-src($d);
                @srcs.push($s) if $s.chars;
            }
            my Str $pre = @srcs.join("\n");
            my $v;
            my Str $why = '';
            {
                CATCH { default { $why = .message } }
                $v = self!eval-in-session("no worries; do \{ $pre \n { $raku.subst($pkg, '', :g) } }");
            }
            if $v.defined || $raku eq 'Any' {
                %.state{$key} = $v;
                @restored.push($key);
                ++$n;
            }
            else {
                @err.push("{$key} 读不回来" ~ ($why.chars ?? "：{$why}" !! '（依赖的声明 / 模块不在本会话？）'));
            }
        }
        my Str $msg = "store: 从 {$where} 读回 {$n} 个变量";
        return Result.new(:ok($n > 0 && !@err.elems), :code($n > 0 && !@err.elems ?? 0 !! 1),
                          :op<store>, :value(@restored.List), :out($msg), :err(@err.join("\n")));
    }

    # 默认：保存。先判可序列化，拒绝的带理由；然后一次性落盘。
    unless @names.elems {
        return Result.new(:!ok, :code(2), :op<store>,
            :err('store: 要保存哪些变量？' ~ "\n" ~ $usage));
    }
    my Int $saved = 0;
    my @err;
    my @saved-lines;
    my Int $max = Rakuish::Snapshot::max-value-chars();
    for @names -> $given {
        my @cand = self!store-candidates($given, %.state.keys.List);
        if !@cand.elems {
            @err.push("本会话没有变量: {$given}");
            next;
        }
        if @cand.elems > 1 {
            @err.push("{$given} 名字不唯一: {@cand.join(' / ')}（请带 sigil）");
            next;
        }
        my Str $key = @cand.head;
        # store 的文件格式与读回路径仍是 `.raku`（V-343），所以显式要回
        # 旧形态；快照的默认形态已是白名单数据（ADR-0022 §12）。
        my %c = Rakuish::Snapshot::classify(%.state{$key}, :max($max), :with-raku);
        if (%c<kind> // '').Str eq 'invalid' {
            @err.push("{$key} 不能保存: {(%c<reason> // '不可序列化').Str}");
            next;
        }
        if (%c<kind> // '').Str eq 'frozen' {
            # store 的文件格式只有 `.raku` 一种载荷；frozen 数据没处放。
            # 与其写一个空条目，不如让用户知道「快照会自动存它」。
            @err.push("{$key} 是注册了 freeze/thaw 的类型，store 暂不支持（快照会保存它）");
            next;
        }
        my Str $type = (%c<type> // 'Any').Str;
        my Str $raku = (%c<raku> // 'Any').Str;
        my Str $short = $type.split('::').tail;
        my @dep = @.decls.grep(-> $d {
            my Str $n = ($d<name> // '').Str;
            $n.chars && ($n eq $short || $raku.contains('::' ~ $n ~ '.'));
        }).List;
        %vars{$key} = Rakuish::Store::entry(%c, $.sys.cwd.Str, @dep);
        @saved-lines.push("{$key} ({$type}, {$raku.chars} 字符)");
        ++$saved;
    }
    my Bool $ok2 = $saved > 0 ?? Rakuish::Store::save(%( vars => %vars ), $path) !! False;
    my Str $msg = $ok2
        ?? "store: 保存 {$saved} 个变量到 {$where}"
        !! ($saved > 0 ?? "store: 写不进去: {$where}" !! '');
    my @out;
    @out.push($msg) if $msg.chars;
    for @saved-lines -> $l { @out.push("  {$l}") }
    return Result.new(:ok($ok2 && !@err.elems), :code($ok2 && !@err.elems ?? 0 !! 1),
                      :op<store>, :value(%vars.keys.List), :out(@out.join("\n")),
                      :err(@err.join("\n")));
}

# 名字 → 库 / 会话里的键：带 sigil 就原样比对，不带就按 $ @ % & 找候选。
# 返回候选列表而不是一个答案 —— 「不唯一」是必须报出来的情况，不是选择题。
method !store-candidates(Str $given, @keys --> List) {
    my Str $c0 = $given.substr(0, 1);
    my @out;
    if $c0 ~~ /^ <[ $ @ % & ]> $/ {
        @out.push($given) if @keys.first(-> $k { $k eq $given }).defined;
        return @out.List;
    }
    for <$ @ % &> -> $sig {
        my Str $k = $sig ~ $given;
        @out.push($k) if @keys.first(-> $x { $x eq $k }).defined;
    }
    @out.List;
}

# 重放声明前的归一化：与 !eval-raku / 快照恢复同一套（0.132.1 / V-334）。
# 不给 `my` 的 enum / subset 会装进 GLOBAL，第二次 EVAL 直接
# 「Redeclaration of symbol」把会话锁死 —— 对旧快照和别的会话的条目同样适用。
method !store-decl-src($d --> Str) {
    my Str $s = ($d<src> // '').Str;
    return '' unless $s.chars;
    if $s ~~ /^ (class|role|grammar|subset|enum|constant) \s / {
        'my ' ~ $s;
    }
    else {
        $s;
    }
}
