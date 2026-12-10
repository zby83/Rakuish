# Rakuish::REPL::Session::Diagnostics —— 诊断 / 渲染层（0.147.0 / V-351 / ADR-0061）
#
# 本 role 承载 7 条 `!` 命令及其辅助：
#   explore（含分页）/ perf / tb（含 debug）/ audit / log / hint / who（含 whos）
# 以及入口与 Server 需要的公开入口：
#   perf-report / collect-traceback / log-line / hint-text / next-hint
#
# 属性归属规则（ADR-0060 §3.2）：属性全部留在 Session，这里只经公开访问器
# 读写（$.sys / $.shell / $.bt / @.decls / @.perf-hist / %.state / %.hinted …）。
# log-active 仍在 Session（读 $!log-on，名字与属性 log-on 不同）；
# log-path / log-lines 由 Session 的 `is rw` 属性访问器直接提供 —— 手写同名
# 只读方法会自递归或遮蔽写访问器（ADR-0061 §3）。

unit role Rakuish::REPL::Session::Diagnostics;

use Rakuish::Result;
use Rakuish::Data::Table;
use Rakuish::Data::Pager;
need Rakuish::Data;            # open-data / tableify：只加载不导入（同 Session）
use Rakuish::REPL::Hints;      # hint-for / result-hint
use Rakuish::REPL::Chrome;     # paint / %CLR / path-color（!render-path-list）

# ── !explore：把上一格结果或文件放进分页器 ─────────────────────────────
method !cmd-explore(Str $raw --> Result) {
    my Str $arg = $raw.trim.substr(7).trim;
    my $value;
    if $arg.chars {
        my $path = try { $.sys.resolve($arg) };
        return Result.new(:!ok, :code(1), :op<explore>,
                          :err("路径不存在: {$arg.subst(:g, '\\', '/')}")) unless $path.defined;
        my $loaded = try {
            $path.d
                ?? $.sys.ls-table($arg)
                !! Rakuish::Data::open-data($.sys, $arg)
        };
        return Result.new(:!ok, :code(1), :op<explore>,
                          :err($!.message)) unless $loaded.defined;
        $value = $loaded;
    }
    else {
        $value = @.out.elems ?? @.out[*-1] !! Nil;
        return Result.new(:!ok, :code(1), :op<explore>,
                          :err('没有可探索的上一格结果')) unless $value.defined;
    }

    $value = Rakuish::Data::tableify($value)
        if $value ~~ Hash | Positional && $value !~~ Rakuish::Data::Table;
    return Result.new(:!ok, :code(1), :op<explore>,
                      :err('explore 需要 Table / 可表格化的数据'))
        unless $value ~~ Rakuish::Data::Table | Str;

    # 每页行数按终端高度算（留 2 行给提示符与 "-- more --"）。
    # 高度未知时退回 Pager 的默认 20 —— 这就是 height 的执行点，
    # 没有它 `height` 只是一个被存起来的数字（V-211 的同一把尺子）。
    my $pager = Rakuish::Data::Pager.new(:page-size(self.pager-page-size));
    # 这里要的是 live-out 而不是 tty：分页要往**真 stdout** 写、再读**真 stdin**。
    my Bool $tty = $.live-out;
    $tty = False if (%*ENV<RAKUISH_PAGER> // '') eq 'never';
    my Str $text = $pager.page($value, :interactive($tty));
    Result.new(:ok, :op<explore>, :value($value),
               :out($tty ?? '' !! $text));
}

method perf-report(Int :$limit = 10 --> Str) {
    return '还没有计时记录。' unless @.perf-hist.elems;
    my @rows = @.perf-hist.tail($limit max 1);
    my @lines;
    for @rows -> $row {
        my ($idx, $ms, $src, $ok) = @$row;
        my Str $text = $src.subst(:g, "\n", ' ');
        $text = $text.substr(0, 42) ~ '...' if $text.chars > 43;
        my Str $flag = $ok ?? 'ok' !! 'ERR';
        @lines.push(sprintf('#%-4d %8d ms  %-3s %s', $idx, $ms, $flag, $text));
    }
    my @all = @.perf-hist.map({ .[1] });
    my Str $avg = @all.elems ?? sprintf('%.1f', @all.sum / @all.elems) !! '0';
    my Int  $max = @all.elems ?? @all.max !! 0;
    @lines.push("共 {@.perf-hist.elems} 格 · 平均 {$avg} ms · 最慢 {$max} ms");
    @lines.join("\n")
}

method !cmd-perf(Str $raw --> Result) {
    my @args = $raw.trim.split(/\s+/).skip(1);
    if @args.grep({ .Str eq '--help' || .Str eq '-?' }).elems {
        return Result.new(:ok, :op<help>, :value('perf'),
                          :out($.shell.usage('perf')));
    }
    my Int $n = @args.elems ?? ((try { @args[0].Int }) // 10) !! 10;
    $n = 1   if $n < 1;
    $n = 200 if $n > 200;
    Result.new(:ok, :op<perf>, :value(@.perf-hist.List),
               :out(self.perf-report(:limit($n))))
}

# ── 0.132.0 / §4.9i：post-mortem lite（tb / debug / backtrace）──────────
# 只回放**上一格失败**的异常：异常族、消息、backtrace 帧与源码行。
# 刻意不做帧内求值：Raku 的 EVAL 没有可持久化的调试帧，假装能 pdb-next
# 才是撒谎。IPython 的 `%tb` 就是这个层次。
method !cmd-tb(Str $raw --> Result) {
    my Str $cmd = $raw.trim;
    my Str $usage = $.shell.usage($cmd);
    my Str $text;
    if !$.bt {
        $text = '异常回放已关闭（repl.bt = False）；打开后下一格失败才会记录。';
    }
    elsif !self.last-error().defined {
        $text = '还没有异常可回放：先让一格求值失败。';
    }
    else {
        $text = self!render-trace;
    }
    $text ~= "\n\n" ~ $usage if $cmd eq 'debug';
    Result.new(:ok, :op<tb>, :value($text), :out($text));
}

method !render-trace(--> Str) {
    my @lines = self.collect-traceback;
    @lines.join("\n");
}

# 0.132.0 / P2.5：返回帧列表（Jupyter error.traceback 要的形状）。
# 与 !render-trace 共享同一套帧过滤/源码行逻辑，只是返回数组不 join。
# Server 侧需要调它，所以是 public 方法。
method collect-traceback(--> List) {
    my $ex = self.last-error();
    return () unless $ex.defined;
    my @lines;
    @lines.push("异常: {$ex.^name}");
    if self.last-error-text().chars && self.last-error-text() ne $ex.^name {
        @lines.push("消息: {self.last-error-text()}");
    }
    my $bt = try { $ex.backtrace };
    my @frames = $bt.defined ?? $bt.list.List !! ();
    my Int $shown = 0;
    my %src-cache;
    for @frames -> $f {
        next if (try { $f.is-hidden }) // False;
        my Str $file = (try { $f.file } // '').Str;
        next if $file.starts-with('SETTING::');
        last if $shown >= 12;
        $shown++;
        my Str $sub  = (try { $f.subname } // '').Str;
        my Int $line = (try { $f.line } // 0).Int;
        my Str $shown-file = $file.subst(:g, '\\', '/');
        my Str $loc = $shown-file.chars
            ?? ($line > 0 ?? "{$shown-file}:{$line}" !! $shown-file)
            !! ($line > 0 ?? "行 {$line}" !! '?');
        @lines.push($sub.chars ?? "  at {$sub} ({$loc})" !! "  at {$loc}");
        my Str $src = self!source-line($file, $line, %src-cache);
        @lines.push("     {$src}") if $src.chars;
    }
    @lines.push('  （没有可显示的帧）') unless $shown;
    @lines.List;
}

# 帧的源码行：只读本地真实文件，读不到就静默跳过（EVAL 帧的 file 是伪路径）。
method !source-line(Str $file, Int $line, %cache --> Str) {
    return '' unless $file.chars && $line > 0;
    my $cached = %cache{$file};
    unless $cached.defined {
        my $io = $file.IO;
        $cached = $io.e && $io.f && $io.s < 2_000_000
            ?? ((try { $io.lines.List }) // False)
            !! False;
        %cache{$file} = $cached;
    }
    return '' unless $cached && $cached.elems >= $line;
    my Str $s = $cached[$line - 1].trim;
    $s.chars > 160 ?? $s.substr(0, 157) ~ '...' !! $s;
}

# ── 0.75.0 / ADR-0012 §5：会话日志 ─────────────────────────────────

# 入口主循环每格调一次：那是唯一同时拿得到「输入行 + Result + 渲染文本」的地方。
# Session.render 在 TTY 下会加 ANSI，日志必须纯文本，所以先剥掉 SGR 序列。
method log-line(Str $line, Result $r, Str $rendered --> Nil) {
    # 0.115.0：格记录要的是「终端看到的东西」，与日志开关无关。
    if @.cells.elems {
        @.cells[*-1]<rendered> = $rendered.subst(/ \e \[ <[0..9;]>* m /, :g, '');
    }
    return unless $.log-on;
    my Str $plain = $rendered.subst(/ \e \[ <[0..9;]>* m /, :g, '');
    ++$.log-seq;
    my Str $mark = $r.ok ?? '=' !! '!';
    my Str $entry = "[{$.log-seq}] > $line\n[{$.log-seq}] $mark $plain";
    @.log-lines.push($entry);
    if $.log-path.chars {
        try { $.sys.append($.log-path, $entry ~ "\n") };
    }
}

# 0.112.0 / V-303：按来源分账。和 `log` 的区别是这里查结构化审计记录，
# 不是给人看的会话抄本；账本可能跨进程，所以走 Audit.by-origin / origin-summary。
method !cmd-audit(Str $raw --> Result) {
    my @args = $raw.trim.split(/\s+/).skip(1);
    if @args.grep({ .Str eq '--help' || .Str eq '-?' }).elems {
        return Result.new(:ok, :op<help>, :value('audit'),
                          :out($.shell.usage('audit')));
    }
    my $audit = $.audit;
    unless $audit.defined {
        return Result.new(:!ok, :code(1), :op<audit>,
                          :err('本会话没有审计账本（Kernel 未注入）'));
    }

    my Str $arg = @args.elems ?? @args[0].Str !! '';
    my Bool $flag = $arg.starts-with('--origin');
    if $flag && @args.elems < 2 {
        return Result.new(:!ok, :code(2), :op<audit>,
                          :err('用法: audit --origin ORIGIN'));
    }
    my Str $origin = $flag ?? @args[1].Str
                   !! ($arg eq 'summary' ?? '' !! $arg);

    unless $origin.chars {
        my %s = $audit.origin-summary;
        my Str $out = '（审计账本为空）';
        if %s.elems {
            my @rows = %s.keys.sort.map(-> Str $o {
                my %v = %s{$o};
                sprintf '%-8s %5d %4d %6d', $o, %v<total>, %v<ok>, %v<failed>;
            });
            $out = ("origin     total   ok  failed",
                    '-------  ------  --  ------', |@rows).join("\n");
        }
        return Result.new(:ok, :op<audit>, :value(%s), :out($out));
    }

    my @rows = $audit.by-origin($origin);
    unless @rows.elems {
        return Result.new(:ok, :op<audit>, :value([].List),
                          :out("origin={$origin} 没有记录"));
    }
    my @lines = "origin={$origin}（{@rows.elems} 条）";
    for @rows -> %e {
        my Str $detail = (%e<detail> // '').Str;
        $detail = $detail.substr(0, 37) ~ '…' if $detail.chars > 38;
        @lines.push(sprintf '%4s  %-19s %-10s %-2s %3s  %s',
            %e<seq> // '?', (%e<ts> // '').Str.substr(0, 19),
            (%e<op> // '').Str, ?%e<ok> ?? 'ok' !! 'NO',
            (%e<code> // '?').Str, $detail);
    }
    Result.new(:ok, :op<audit>, :value(@rows.List), :out(@lines.join("\n")));
}

method !cmd-log(Str $raw --> Result) {
    my @args = $raw.trim.split(/\s+/).skip(1);
    if @args.grep({ .Str eq '--help' || .Str eq '-?' }).elems {
        return Result.new(:ok, :op<help>, :value('log'),
                          :out($.shell.usage('log')));
    }
    my Str $sub = @args.elems ?? @args[0].Str !! 'status';
    given $sub {
        when 'start' {
            if @args.elems > 2 {
                return Result.new(:!ok, :code(2), :op<log>,
                                  :err('用法: log start [路径]'));
            }
            my Str $path = @args.elems == 2
                ?? @args[1].Str
                !! ((try { $*HOME.add('.rakuish-session.log').Str })
                    // '.rakuish-session.log');
            my $resolved = try { $.sys.resolve($path) };
            unless $resolved.defined {
                return Result.new(:!ok, :code(1), :op<log>,
                                  :err("路径不可用: $path"));
            }
            my Str $header = '# Rakuish 会话日志 · ' ~ DateTime.now.Str ~ "\n";
            my $w = try { $.sys.write($path, $header, :mkdir) };
            unless $w.defined {
                return Result.new(:!ok, :code(1), :op<log>,
                                  :err("无法写日志: $path"));
            }
            $.log-on = True;
            $.log-path = $path;
            $.log-seq = 0;
            @.log-lines = ();
            return Result.new(:ok, :op<log>, :value($path),
                              :out("日志已开启: $path"));
        }
        when 'stop' {
            if @args.elems > 1 {
                return Result.new(:!ok, :code(2), :op<log>,
                                  :err('用法: log stop'));
            }
            $.log-on = False;
            my Int $n = @.log-lines.elems;
            my Str $where = $.log-path.chars ?? "（$.log-path）" !! '';
            return Result.new(:ok, :op<log>, :value($n),
                              :out("日志已关闭；共 $n 格$where"));
        }
        when 'show' {
            if @args.elems > 1 {
                return Result.new(:!ok, :code(2), :op<log>,
                                  :err('用法: log show'));
            }
            my Str $text = @.log-lines.elems
                ?? @.log-lines.join("\n") !! '（没有记录）';
            return Result.new(:ok, :op<log>, :value(@.log-lines.List),
                              :out($text));
        }
        when 'status' {
            my Str $state = $.log-on
                ?? "日志开启：$.log-path（" ~ @.log-lines.elems ~ ' 格）'
                !! '日志未开启（log start [路径]）';
            return Result.new(:ok, :op<log>, :value($.log-on), :out($state));
        }
        default {
            return Result.new(:!ok, :code(2), :op<log>,
                              :err('用法: log [start [路径]|stop|show]'));
        }
    }
}
method hint-text(Str $line = '' --> Str) {
    my Str $t = $line.chars ?? $line
              !! (@.history.elems ?? @.history[*-1] !! '');
    hint-for($t, :shell($.shell), :registry($.commands))
}

# 入口每格调用：失败优先给下一步建议；成功时给一次性的命令用法提示。
method next-hint(Str $line, Result $r --> Str) {
    unless $r.ok {
        my Str $advice = result-hint($r, $line);
        return $advice if $advice.chars;
    }
    my Str $ctx = hint-for($line, :shell($.shell), :registry($.commands));
    return '' unless $ctx.chars;
    my Str $key = $line.trim.words[0] // '';
    return '' if %.hinted{$key}:exists;
    %.hinted{$key} = True;
    $ctx
}

method !cmd-hint(Str $raw --> Result) {
    my @p = $raw.trim.split(/\s+/, 2);
    my Str $h = self.hint-text(@p[1] // '');
    Result.new(:ok, :op<hint>, :value($h),
               :out($h.chars ?? $h !! '（该输入没有上下文提示）'))
}

# ── who / whos / rerun / `名字?`（0.108.0 / V-299）──────────────────────
# 数据源只有三处：%.state（变量）、@.decls（sub/class/use）、@.history（输入序）。
# 这一层不 EVAL、不碰 Sys —— 与 history / perf 同级，属于会话自省。
# 显示只用「名字（ASCII）+ 类型（ASCII）+ 大小（可能在行尾）」三列，
# 不对齐 CJK 表头：宽字符按 chars 算宽度必然错位，宁可不做那半列。
method !sigil-rank(Str $name --> Int) {
    given $name.substr(0, 1) {
        when '$' { 0 }
        when '@' { 1 }
        when '%' { 2 }
        default  { 3 }
    }
}

method !value-type($v --> Str) {
    # 类型对象本身 `.defined` 为假，但类型名仍是有效信息，不能丢。
    my $t = try { $v.WHAT.^name };
    my Str $name = ($t.defined ?? $t.Str !! 'Any');
    $v.defined ?? $name !! $name ~ '（未赋值）';
}

method !value-size($v --> Str) {
    return '—' unless $v.defined;
    # `elems` 不是所有类型都有；一个怪对象不该让 whos 整条崩掉。
    my $s = try {
        if    $v ~~ Str         { "{$v.chars} 字符" }
        elsif $v ~~ Associative { "{$v.elems} 键" }
        elsif $v ~~ Positional  { "{$v.elems} 项" }
        else                    { '—' }
    };
    ($s.defined ?? $s.Str !! '—');
}

method !cmd-who(Str $raw --> Result) {
    my @p = $raw.trim.split(/\s+/, 2);
    my Str $flag = (@p[1] // '').trim;
    my Str $usage = '用法: who [-l]'
        ~ "\n  不带参数：列出变量名（带 sigil）"
        ~ "\n  -l（= whos）：变量类型/大小 + 可见的 sub/class/use";
    if $flag.chars && $flag ne '-l' && $flag ne '--long' {
        return Result.new(:!ok, :code(2), :op<who>, :err($usage));
    }

    my @names = %.state.keys.sort(
        { (self!sigil-rank($^a), $^a) cmp (self!sigil-rank($^b), $^b) });

    if !$flag.chars {
        my Str $text = @names.elems
            ?? @names.join('  ')
            !! '（本会话还没有变量；`my $x = 1` 之后再看）';
        return Result.new(:ok, :op<who>, :value(@names.List), :out($text));
    }

    my @var-rows;
    my Int $w-name = 0;
    my Int $w-type = 0;
    for @names -> $name {
        my Str $type = self!value-type(%.state{$name});
        my Str $size = self!value-size(%.state{$name});
        $w-name = $name.chars if $name.chars > $w-name;
        $w-type = $type.chars if $type.chars > $w-type;
        @var-rows.push([$name, $type, $size]);
    }

    my @decl-rows;
    for @.decls -> $d {
        my Str $key = ($d<key> // '').Str;
        next unless $key.chars;
        if $key ~~ /^ 'use:' $<src>=(.+) $/ {
            my Str $mod = $<src>.Str
                .subst(/^ 'use' \s+ /, '')
                .subst(/\s* ';' \s* $/, '').trim;
            @decl-rows.push(['use', $mod]);
        }
        elsif $key ~~ /^ $<kind>=(\w+) ':' $<name>=(.+) $/ {
            @decl-rows.push([$<kind>.Str, $<name>.Str]);
        }
    }

    my @lines;
    @lines.push("变量（{@var-rows.elems}）:");
    if @var-rows.elems {
        for @var-rows -> $r {
            @lines.push('  ' ~ $r[0] ~ (' ' x ($w-name - $r[0].chars + 2))
                             ~ $r[1] ~ (' ' x ($w-type - $r[1].chars + 2))
                             ~ $r[2]);
        }
    }
    else {
        @lines.push('  （无）');
    }
    if @decl-rows.elems {
        @lines.push('', "声明（{@decl-rows.elems}）:");
        for @decl-rows -> $r {
            @lines.push('  ' ~ $r[0] ~ (' ' x (8 - $r[0].chars)) ~ $r[1]);
        }
    }
    Result.new(:ok, :op<who>, :value(@names.List), :out(@lines.join("\n")));
}

# 1.24.6 / V-418：删除跨格变量。
#
# 跨格变量底层是 `%.state`，`forget` 删键之后，下一格的 prelude 不再注入别名，
# `$x` 就回到「未声明」。删除必须**立即折叠一次快照**：增量快照只记录存在的
# 键（`capture-keys` 会跳过缺失项），不折叠的话重启后变量会从旧底稿复活。
#
# 不自动清声明：被 `sub f { $x }` 引用的变量删掉后，声明重放会编译失败；
# 这里只提示，让用户自己决定是保留变量还是清声明。
method !cmd-forget(Str $raw --> Result) {
    my Str $usage = '用法: forget [--all] 变量...'
        ~ "\n  删除跨格变量：\$x / \@a / \%h（带不带 sigil 都行）"
        ~ "\n  --all  清空全部变量（不动声明、Out、history、环境变量）";
    my Str $arg-str = $raw.trim.subst(/^ 'forget' \s*/, '');
    my @args = $arg-str.split(/\s+/, :skip-empty);
    return Result.new(:!ok, :code(2), :op<forget>, :err($usage)) unless @args.elems;

    my Bool $all = @args.first({ $_ eq '--all' }).defined;
    if $all && @args.elems > 1 {
        return Result.new(:!ok, :code(2), :op<forget>,
            :err("--all 不能和变量名一起用\n{$usage}"));
    }

    if $all {
        my Int $n = %.state.elems;
        %.state = %();
        try { self.save-snapshot(:force) };
        return Result.new(:ok, :op<forget>, :value(().List),
            :out($n ?? "已清空 {$n} 个变量" !! '（本会话没有变量）'));
    }

    my Str @names;
    for @args -> $a {
        my Str $n = $a.trim;
        if $n ~~ /^ <[$@%&]> / {
            unless $n ~~ /^ <[$@%&]> <[A..Za..z_]> <[A..Za..z0..9_-]>* $/ {
                return Result.new(:!ok, :code(2), :op<forget>,
                    :err("变量名不合法: {$a}\n{$usage}"));
            }
        }
        else {
            unless $n ~~ /^ <[A..Za..z_]> <[A..Za..z0..9_-]>* $/ {
                return Result.new(:!ok, :code(2), :op<forget>,
                    :err("变量名不合法: {$a}\n{$usage}"));
            }
            # 裸名按会话里实际存在的 sigil 解析；多个同名（$a / @a）时要求显式写 sigil。
            my Str @cand = %.state.keys.grep({ $_.substr(1) eq $n });
            if @cand.elems > 1 {
                return Result.new(:!ok, :code(1), :op<forget>,
                    :err("变量名有歧义: {@cand.sort.join(' / ')}（请带 sigil）"));
            }
            $n = @cand.elems ?? @cand[0] !! '$' ~ $n;
        }
        @names.push($n);
    }
    @names = @names.unique.List;

    my Str @missing = @names.grep({ not %.state{$_}:exists });
    if @missing.elems {
        return Result.new(:!ok, :code(1), :op<forget>,
            :err("没有这个变量: {@missing.join(' ')}（who 查看）"));
    }

    my Str @warn;
    for @names -> $n {
        for @.decls -> $d {
            my Str $src = ($d<src> // '').Str;
            next unless $src.chars;
            @warn.push(($d<key> // '').Str) if $src.contains($n);
        }
        %.state{$n}:delete;
    }
    try { self.save-snapshot(:force) };

    my Str $out = '已删除 ' ~ @names.elems ~ ' 个变量: ' ~ @names.join(' ');
    if @warn.elems {
        $out ~= "\n注意: " ~ @warn.unique.join(' / ') ~ ' 引用了被删变量，'
              ~ '后续重放可能报未声明；需要时先 repl.decls = () 再 forget';
    }
    Result.new(:ok, :op<forget>, :value(@names.List), :out($out));
}

# ── 表格 / Duckula Frame 的默认展示（1.2.2 / V-385）────────────────────
# Table 走 `to-text(:box, :shape)`；Duckula::Frame 先经 Rakuish::Data::Duck
# 转成 Table —— Frame 自己的 `.gist` 是三线表（`---+---`、
# `[N rows x M columns]`），按 `.chars` 算宽度，中文列在终端里会错位。
# 大结果只物化前 N 行：转换要遍历全表，不能为了显示把百万行都搬进来；
# 整表行数仍由 shape 行报出。
my constant FRAME-MAX-ROWS = 50;
my constant FRAME-HEAD-ROWS = 25;
my constant FRAME-TAIL-ROWS = 25;

# 1.2.5 / V-388：表格必须落在终端宽度里。magnet 链接、长 URL 这类单元格
# 能有几百列宽，一张 4 列的表就能把屏幕撑爆 —— WSL / Windows Terminal 会
# 硬折行，边框散架。`:max-col-width` 只截断不补宽，窄列不受影响。
my constant MIN-COL-WIDTH = 6;

# 宽表补充（V-388）：列太多时「平均分配再每列截断」会把每列压成 `08424…`，
# 编号 / 姓名全都分不出来（18 列挤进 200 列终端时每列只有 6 列宽）。低于这个
# 可读宽度就不再压所有列，改为与 DuckDB 一样折叠中间列、保留头尾列，并提示
# 用 select 收窄 —— 仍然遵守 V-388：TTY 下不超出终端宽度。
my constant MIN-READABLE-CAP = 10;

method !fits-width(Str $text --> Bool) {
    return True unless $.tty && $.width > 0;
    # 顶框全是宽度 1 的制表符，`.chars` 就是整张表的显示宽度。
    my $first = $text.lines.head;
    ($first.defined ?? $first.chars !! 0) <= $.width;
}

method !col-cap(Int $cols --> Int) {
    return 0 unless $cols > 0;
    # 左右边框 2 + 列间分隔 3×(n-1) + 每列左右各 1 个内边距 2n
    my Int $overhead = 2 + 3 * ($cols - 1) + 2 * $cols;
    (($.width - $overhead) / $cols).floor max MIN-COL-WIDTH;
}

# 折叠中间列也救不了的兜底（单列本身就比终端宽）：按列截断时必须用**真正
# 放得下的宽度**，不能再套 MIN-COL-WIDTH —— 10 列 × 6 + 边框 49 = 109，
# 比折叠前还宽，直接违反 V-388。最少 1（`:cap(0)` 等于不截断）。
method !fit-cap(Int $cols --> Int) {
    return 0 unless $cols > 0 && $.width > 0;
    my Int $overhead = 2 + 3 * ($cols - 1) + 2 * $cols;
    ((($.width - $overhead) / $cols).floor) max 1;
}

method !table-text($t, Int :$cap = 0, Int :$fit-width = 0 --> Str) {
    my %opts = :box, :shape;
    if $t.elems > FRAME-MAX-ROWS {
        %opts<max-rows>  = FRAME-HEAD-ROWS;
        %opts<tail-rows> = FRAME-TAIL-ROWS;
    }
    %opts<max-col-width> = $cap if $cap > 0;
    # 1.2.6：按内容分配宽度，而不是每列平均分。
    %opts<fit-width> = $fit-width if $fit-width > 0;
    $t.to-text(|%opts);
}

# 列太多、每列可读宽度不足时的展示：只保留放得下的前若干列，整列不截断。
# 表体只物化「头 25 + 尾 25」行（与 V-387 同一套头尾策略），否则把 2.5 万行
# 逐个 select 一遍太贵；行数仍在 footer 里报原表总数。
method !render-wide-table($t, Int :$total = 0, Bool :$trim = True --> Str) {
    my @names = $t.columns.map(*.Str);
    my Int $cols = @names.elems;
    my Int $rows = $total > 0 ?? $total !! $t.elems;
    my Bool $cut = $trim && $t.elems > FRAME-MAX-ROWS;
    my @shown = $cut
        ?? (|$t.rows.head(FRAME-HEAD-ROWS),
            do { my %ell = @names.map({ $_ => '…' }); %ell },
            |$t.rows.tail(FRAME-TAIL-ROWS)).List
        !! $t.rows.List;

    # 与 DuckDB 一致：放不下的**中间列**折叠成一列 `...`，表头与结尾的列保留。
    # 保留 k 列（k < cols）时前 ⌈k/2⌉ 列从左侧取，其余从右侧取。
    my &pick = -> Int $k {
        my Int $left  = ($k + 1) div 2;
        my Int $right = $k - $left;
        my @head = @names[^$left].List;
        my @tail = $right > 0 ?? @names[*-$right .. *].List !! ();
        my @keep = (|@head, '...', |@tail).List;
        my @rows = @shown.map(-> $row {
            my %r;
            %r{$_} = $row{$_} for @head;
            %r{'...'} = '...';
            %r{$_} = $row{$_} for @tail;
            %r;
        }).List;
        my %types = $t.types;
        %types{'...'} = 'str';
        Rakuish::Data::Table.new(:columns(@keep), :rows(@rows), :types(%types));
    };
    # 宽度随保留列数单调递增，二分找「放得下的最多保留列数」。
    my Int $best = 0;
    my Int $lo = 1;
    my Int $hi = $cols - 1;
    while $lo <= $hi {
        my Int $mid = ($lo + $hi) div 2;
        if self!fits-width(pick($mid).to-text(:box)) { $best = $mid; $lo = $mid + 1 }
        else { $hi = $mid - 1 }
    }
    # 单列本身就超宽（magnet 链接）时折叠救不了，退回按列截断。
    return self!table-text($t, :cap(self!fit-cap($cols))) if $best < 1;

    my Str $note = "… 中间省略 {$cols - $best} 列"
                 ~ "（用 select('列名', …) 或 SQL 只取需要的列）";
    pick($best).to-text(:box) ~ "\n" ~ $note ~ "\n({$rows} rows × {$cols} cols)";
}

method !render-table-value($v --> Str) {
    if $v ~~ Rakuish::Data::Table {
        my Str $full = self!table-text($v);
        return $full if self!fits-width($full);
        my Int $cols = $v.columns.elems;
        my Int $cap = self!col-cap($cols);
        # 每列只剩几列宽时，截断让 ID / 姓名彼此不可分辨；改为少显示几列、
        # 每列保持完整（V-388 的「不超宽」仍然成立）。
        return self!render-wide-table($v) if $cols > 1 && $cap < MIN-READABLE-CAP;
        return self!table-text($v, :fit-width($.width));
    }
    my Int $total = (try { $v.shape.head.Int }) // 0;
    my Bool $truncated = $total > FRAME-MAX-ROWS;
    unless $truncated {
        my $table = try {
            require Rakuish::Data::Duck;
            Rakuish::Data::Duck::table-from-frame($v);
        };
        return self!fmt($v) unless $table.defined;
        my Str $full = $table.to-text(:box, :shape);
        return $full if self!fits-width($full);
        my Int $cap = self!col-cap($table.columns.elems);
        return self!render-wide-table($table)
            if $table.columns.elems > 1 && $cap < MIN-READABLE-CAP;
        return $table.to-text(:box, :shape, :fit-width($.width));
    }
    # 1.2.4 / V-387：pandas 式「头 + … + 尾」。只显示开头看不出数据长什么
    # 样、结尾对不对；头尾各取 25 行，中间插一行省略，底部用 shape 报总数。
    my $head = try {
        require Rakuish::Data::Duck;
        Rakuish::Data::Duck::table-from-frame($v.head(FRAME-HEAD-ROWS));
    };
    my $tail = try {
        Rakuish::Data::Duck::table-from-frame($v.tail(FRAME-TAIL-ROWS));
    };
    if $head.defined && $tail.defined {
        my @cols = $head.columns;
        my %ell = @cols.map({ $_.Str => '…' });
        my $merged = Rakuish::Data::Table.new(
            :columns(@cols),
            :rows((|$head.rows, %ell, |$tail.rows)),
            :types($head.types),
        );
        # 合并后的视图只有 51 行（25 + 省略 + 25），shape 必须报**原 Frame**
        # 的总行数，否则 footer 会说谎。
        my Str $footer = "\n({$total} rows × {@cols.elems} cols)";
        my Str $full = $merged.to-text(:box) ~ $footer;
        return $full if self!fits-width($full);
        my Int $cap = self!col-cap(@cols.elems);
        return self!render-wide-table($merged, :total($total), :!trim)
            if @cols.elems > 1 && $cap < MIN-READABLE-CAP;
        return $merged.to-text(:box, :fit-width($.width)) ~ $footer;
    }
    # Frame 若没有 tail / head，退回 1.2.3 的「只显示前 50 行」。
    my $table = try {
        require Rakuish::Data::Duck;
        Rakuish::Data::Duck::table-from-frame($v.head(FRAME-MAX-ROWS));
    };
    return self!fmt($v) unless $table.defined;
    my Str $suffix = "\n... 共 {$total} 行，只显示前 {FRAME-MAX-ROWS} 行"
                   ~ "\n({$total} rows × {$table.columns.elems} cols)";
    my Str $body = $table.to-text(:box);
    return $body ~ $suffix if self!fits-width($body ~ $suffix);
    my Int $cap = self!col-cap($table.columns.elems);
    if $table.columns.elems > 1 && $cap < MIN-READABLE-CAP {
        return self!render-wide-table($table, :total($total))
            ~ "\n... 共 {$total} 行，只显示前 {FRAME-MAX-ROWS} 行";
    }
    $table.to-text(:box, :fit-width($.width)) ~ $suffix;
}

# ── 渲染：值用 .gist（自动截断）+ 输出预算 ───────────────────────
# 1.2.3：本块从 Session 搬来（释放行数冻结余量），只经公开访问器读
# $.sys / $.tty / $.width；`!color-on` 仍在 Session，role 方法调类私有
# 方法是允许的（实测通过）。
# 0.125.0 / §4.9c/d：把 .raku 全量 dump 换成 .gist（Raku 自动截断容器），
# 再套一层预算（~4000 字符硬上限）。之前 5000 元素 Seq.raku = 28909 字符，
# 一格把屏幕刷爆，cells 记录也存不住。
my constant MAX-RENDER-CHARS = 4000;
method !fmt($v --> Str) {
    my $x = $v<>;
    # 二进制必须单独处理：Buf 的 `.raku` 是**完整元素列表**（4000 字节 ≈ 14k
    # 字符），一格 `slurp(:bin)` 就能把屏幕刷掉，还会被写进 cells 记录。
    return self!render-bytes($x) if $x ~~ Blob;

    # IO::Path 列表有专门的渲染（basename 或相对 cwd）。
    return self!render-path-list($x) if $x ~~ Positional && $x.elems && $x.all ~~ IO::Path;

    my Str $s;
    if $x ~~ Junction {
        $s = $x.raku;         # junction 没有 .gist
    } elsif $x.WHAT.^name eq 'Type' || (!$x.defined && $x.gist.chars) {
        # 类型对象（Int.WHAT 之类，defined=False 但 gist 有值）
        $s = $x.gist;
    } else {
        # Positional/Hash/Scalar 统一 .gist — Raku 自动截断长容器
        $s = try { $x.gist } // try { $x.Str } // '';
    }

    # 硬预算兜底
    if $s.chars > MAX-RENDER-CHARS {
        $s = $s.substr(0, MAX-RENDER-CHARS) ~ "\n…（截断 {$s.chars - MAX-RENDER-CHARS} 字符）";
    }
    return $s;
}

# 预览多少个字节。16 足够看出格式，又不至于把提示符挤走。
my constant BUF-PREVIEW = 16;

# `Buf[uint8] 4000 字节 · Arrow IPC 文件  0x<41 52 52 4F 57 31 …>`
# 只认 magic、**不做完整解析**：渲染是每格都要走的路，必须 O(1)；
# 真要读内容让用户 `open-data` / `decode-ipc`，那是显式动作。
method !render-bytes(Blob $b --> Str) {
    my Str $type = $b.WHAT.^name;
    # `'x'.encode` 的 WHAT 是 `utf8` / `utf16` 这种裸别名，直接印出来像在报
    # 编码名而不是容器；补成 `Buf[utf8]` 才和 `Buf[uint8]` 一个读法。
    $type = "Buf[$type]" unless $type ~~ /^ ['Buf' | 'Blob'] /;
    my Int $n = $b.elems;
    return "$type 空" if $n == 0;
    my @head = $b.list.head(BUF-PREVIEW).map(* +& 0xFF);
    my Str $hex = @head.map({ sprintf('%02X', $_) }).join(' ');
    my Str $more = $n > BUF-PREVIEW ?? ' …' !! '';
    my Str $tag = '';
    my Str $magic = (try { $b.subbuf(0, 6).decode('ascii') }) // '';
    $tag = ' · Arrow IPC 文件（open-data 读，save-data 写）'
        if $n >= 6 && $magic eq 'ARROW1';
    "$type $n 字节$tag  0x<$hex$more>";
}

# `ls` / `glob` / `recent` 返回的是 List[IO::Path]，不能按默认 .raku 展示成
# `$(IO::Path.new(...), ...)`。这里给一个 shell `ls` 风格的展示：
#   · 只显示 basename，按名字排序；
#   · 非 TTY / 管道下每行一个（与 ls 管道行为一致）；
#   · TTY 下按 COLUMNS 排成多列（与 ls 默认视觉一致）。
method !render-path-list(@paths --> Str) {
    # 递归 ls 的条目来自不同目录时，只显示 basename 会丢上下文；
    # 这种情况改用相对 cwd 的路径。单目录列表仍保持 shell ls 的 basename。
    my @parents = @paths.map({ .parent.Str }).unique;
    my Str $cwd = $.sys.cwd.Str;
    my Bool $multi = @parents.elems > 1 || @parents.first({ $_ ne $cwd }).defined;

    # 0.74.0 / ADR-0011：每个条目同时保留「纯文本」与「路径」。
    # 列宽、列数、padding 一律按纯文本算 —— 着色只插入零宽转义，
    # 一旦把它算进宽度，多列就会错位。
    my @items = @paths.map(-> $p {
        my Str $plain = $multi
            ?? do {
                my Str $rel = $p.relative($.sys.cwd).Str.subst(:g, '\\', '/');
                $rel.starts-with('..') ?? $p.Str.subst(:g, '\\', '/') !! $rel;
            }
            !! $p.basename;
        %( plain => $plain, path => $p );
    }).sort({ .<plain>.lc });

    return '' unless @items.elems;

    my Bool $tty = $.tty;
    my Bool $color = $tty && self!color-on;

    my &shown = -> $it { paint($it<plain>, path-color($it<path>), $color) };

    return @items.map(&shown).join("\n") unless $tty && @items.elems > 1;

    # 0.88.0：尺寸来自入口查到的真实终端（V-227）。以前读 `%*ENV<COLUMNS>`，
    # 而它不是终端属性：bash 只在交互 shell 里赋值、默认不导出，`resize`
    # 之后还会变陈旧 —— 40 列终端里按 80 列排，输出直接乱序换行。
    my Int $width = $.width > 0 ?? $.width !! 80;
    my Int $max = @items.map({ .<plain>.chars }).max;
    my Int $cols = (($width + 2) div ($max + 2)) max 1;
    return @items.map(&shown).join("\n") if $cols <= 1;

    my Int $rows = (@items.elems + $cols - 1) div $cols;
    my @lines;
    for ^$rows -> $r {
        my @cells;
        for ^$cols -> $c {
            my $i = $r * $cols + $c;
            last if $i >= @items.elems;
            my Str $plain = @items[$i]<plain>;
            @cells.push(shown(@items[$i]) ~ (' ' x ($max - $plain.chars)));
        }
        # 尾部填充是纯空格，替换不会碰到中间的转义序列。
        @lines.push(@cells.join('  ').subst(/\s+$/, ''));
    }
    @lines.join("\n");
}
