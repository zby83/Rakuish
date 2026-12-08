# Rakuish::Debug::Session —— 调试会话编排（1.16.0 / ADR-0081）
#
# 只依赖 Rakuish::Debug::Protocol（协议）与 Rakuish::Debug::Frontend（界面），
# 不知道 Rakuish::REPL::Session 的存在：反向适配由 REPL::Session::Debug 完成。
#
# 状态机：starting → suspended(入口) → running ⇄ suspended → stopped。
# 因为调试会话是**阻塞**的（与 paste 一样占住输入循环），「running 时只接受
# Ctrl-C」在 Plain 里退化为「等下一个停止事件」；debuggee 的输出仍由协议层
# 的回调即时打印。
#
# p 的能力边界：MoarVM 调试协议没有表达式求值。原生 int/num/str 直接带 value；
# 对象类只有 handle/type，容器再按需 decontainerize + object-metadata 展开，
# 元素级内容只展示句柄 / 类型（与 App::MoarVM::Debug 一致）。

unit class Rakuish::Debug::Session;

has $.protocol is required;
has $.frontend is required;
has Str $.script = '';
has Str $.cwd;
has Int $.context = 5;

has Int $!thread = 0;
has Str $!file = '';
has Int $!line = 0;
has Str $!state = 'suspended';
has Str $!last-command = '';
has @!frames;
has @!breakpoints;          # 列表顺序即显示编号：%(id, file, line)
has %!lex;
has Bool $!lex-loaded = False;
has Bool $!done = False;
has Int $!exit-code = 0;

method run(--> Hash) {
    $!thread = $!protocol.main-thread;
    $!file = $!script;
    $!line = 0;

    $!frontend.note("[debug] 已挂起 {$!script}（pid {$!protocol.pid}，端口 {$!protocol.port}）");
    $!frontend.note('[debug] 断点：无。用 b <行号> 设置，c 继续。')
        unless @!breakpoints.elems;
    $!frontend.render-stop(%(
        reason  => 'entry',
        file    => $!file,
        line    => 0,
        thread  => $!thread,
        message => '程序已挂起，等待命令。',
        |self!view-extra,
    ));

    while !$!done {
        my Str $cmd = $!frontend.read-command;
        if $cmd.trim.chars == 0 {
            $cmd = $!last-command;
            next unless $cmd.trim.chars;
        }
        $!last-command = $cmd;

        my ($name, $rest) = self!split-command($cmd);
        try {
            self!dispatch($name, $rest);
            CATCH {
                default {
                    self!note('调试请求失败：' ~ (.message // .Str));
                }
            }
        }
    }

    %(:ok(True), :code($!exit-code), :out(''));
}

# ── 命令解释 ─────────────────────────────────────────────────────────

method !split-command(Str $cmd --> List) {
    my Str $t = $cmd.trim;
    return ('', '') unless $t.chars;
    my @p = $t.split(/\s+/, 2);
    (@p[0] // '').Str, (@p[1] // '').Str;
}

method !dispatch(Str $name, Str $rest --> Nil) {
    given $name {
        when ''                { self!note('输入 help 查看调试命令'); }
        when 'q' | 'quit'      { self!finish }
        when 's' | 'step'      { self!do-step('into') }
        when 'n' | 'next'      { self!do-step('over') }
        when 'f' | 'finish'    { self!do-step('out') }
        when 'c' | 'continue'  { self!do-continue }
        when 'b' | 'break'     { self!do-break($rest) }
        when 'd' | 'delete'    { self!do-delete($rest) }
        when 'bl' | 'breakpoints' { self!do-breakpoints }
        when 'p' | 'print'     { self!do-print($rest) }
        when 'l' | 'locals'    { self!do-locals }
        when 'bt' | 'backtrace' { self!do-backtrace }
        when 'ls' | 'list'     { self!do-list($rest) }
        when 'threads'         { self!do-threads }
        when 'h' | 'help' | '?' { self!note(self!help-text) }
        default                { self!note("未知命令：{$name}（输入 help 查看）"); }
    }
    Nil;
}

method !do-step(Str $kind --> Nil) {
    $!protocol.step($!thread, $kind);
    $!state = 'running';
    self!wait();
}

method !do-continue(--> Nil) {
    $!protocol.resume-all;
    $!state = 'running';
    self!wait();
}

method !wait(--> Nil) {
    my $ev = $!protocol.next-event(:seconds(86400));
    unless $ev.defined {
        $!state = 'running';
        self!note('长时间没有停止事件：程序可能仍在运行。');
        return;
    }
    given ($ev<kind> // '').Str {
        when 'stopped'   { self!on-stopped($ev) }
        when 'exception' { self!on-exception($ev) }
        when 'exited'    { self!on-exited($ev<code> // 0) }
        default          { self!note("收到未知事件：{$ev<kind>}") }
    }
    Nil;
}

method !on-stopped($ev --> Nil) {
    $!thread = (($ev<thread> // $!thread) // 0).Int;
    $!file   = (($ev<file> // $!file) // '').Str;
    $!line   = (($ev<line> // 0) // 0).Int;
    @!frames = ($ev<frames> // ()).list;
    %!lex = ();
    $!lex-loaded = False;
    $!state = 'suspended';

    my Str $reason = ($ev<reason> // 'stop').Str;
    my Int $bp-id = (($ev<bp-id> // -1) // -1).Int;
    my $idx = $bp-id >= 0
        ?? @!breakpoints.first({ ($_<id> // -1) == $bp-id }, :k)
        !! Nil;
    my Int $bp-num = $idx.defined ?? $idx.Int + 1 !! -1;

    $!frontend.render-stop(%(
        reason  => $reason,
        file    => $!file,
        line    => $!line,
        thread  => $!thread,
        bp-id   => $bp-num,
        source  => self!source-window($!file, $!line, $!context),
        |self!view-extra,
    ));
    Nil;
}

method !on-exception($ev --> Nil) {
    $!thread = (($ev<thread> // $!thread) // 0).Int;
    $!file   = (($ev<file> // $!file) // '').Str;
    $!line   = (($ev<line> // 0) // 0).Int;
    @!frames = ($ev<frames> // ()).list;
    %!lex = ();
    $!lex-loaded = False;
    $!state = 'suspended';
    $!frontend.render-stop(%(
        reason    => 'exception',
        file      => $!file,
        line      => $!line,
        thread    => $!thread,
        exception => ($ev<message> // '').Str,
        source    => self!source-window($!file, $!line, $!context),
        |self!view-extra,
    ));
    self!note('程序因未处理异常停下。可用 bt / locals 查看，q 结束。');
    Nil;
}

method !on-exited(Int $code --> Nil) {
    $!exit-code = $code;
    $!state = 'stopped';
    self!note("debuggee 已退出（退出码 {$code}）。");
    $!done = True;
    Nil;
}

method !finish(--> Nil) {
    $!state = 'stopped';
    $!done = True;
    self!note('已结束调试，debuggee 已退出。');
    Nil;
}

# ── 断点 ─────────────────────────────────────────────────────────────

method !do-break(Str $rest --> Nil) {
    my Str $arg = $rest.trim;
    unless $arg.chars {
        self!note('用法：b <行号> 或 b <文件>:<行号>');
        return;
    }

    my Str $file;
    my Int $line;
    if $arg ~~ /^ (.*) ':' (\d+) $/ {
        $file = $0.Str;
        $line = $1.Int;
    }
    elsif $arg ~~ /^ (\d+) $/ {
        $line = $0.Int;
        $file = $!file;
        unless $file.chars {
            self!note('当前不在任何文件里，请用 b <文件>:<行号>');
            return;
        }
    }
    else {
        self!note('无法解析断点：' ~ $arg);
        return;
    }

    $file = self!norm-path($file);
    my $io = $file.IO;
    if $io.f {
        my Int $n = $io.lines.elems;
        if $line < 1 || $line > $n {
            self!note("{$file}:{$line} 超出范围（1–{$n}）");
            return;
        }
    }

    my Int $id = $!protocol.set-breakpoint($file, $line);
    @!breakpoints.push(%(:$id, :$file, :$line));
    self!note('断点 ' ~ @!breakpoints.elems ~ "：{$file}:{$line}");
    Nil;
}

method !do-delete(Str $rest --> Nil) {
    my Int $n = (try { $rest.trim.Int }) // 0;
    if $n < 1 || $n > @!breakpoints.elems {
        self!note('用法：d <断点编号>（bl 查看编号）');
        return;
    }
    my %b = @!breakpoints[$n - 1];
    $!protocol.clear-breakpoints(%b<file>, %b<line>);
    @!breakpoints.splice($n - 1, 1);
    self!note("已删除断点 {$n}");
    Nil;
}

method !do-breakpoints(--> Nil) {
    unless @!breakpoints.elems {
        self!note('没有断点。');
        return;
    }
    my @lines = '断点：';
    for @!breakpoints.kv -> $i, %b {
        @lines.push('  ' ~ ($i + 1) ~ '. ' ~ %b<file> ~ ':' ~ %b<line>);
    }
    self!note(@lines.join("\n"));
    Nil;
}

# ── 查看 ─────────────────────────────────────────────────────────────

method !ensure-lex(--> Hash) {
    unless $!lex-loaded {
        %!lex = $!protocol.lexicals($!thread, 0);
        $!lex-loaded = True;
    }
    %!lex;
}

method !find-lex(%lex, Str $want) {
    for %lex.kv -> $k, $v {
        return $v if self!lex-name-match($k.Str, $want);
    }
    Nil;
}

method !lex-name-match(Str $key, Str $want --> Bool) {
    my Str $k = $key.subst(/^ <[$@%&]>/, '');
    my Str $w = $want.subst(/^ <[$@%&]>/, '');
    $k eq $w;
}

method !do-print(Str $rest --> Nil) {
    my Str $name = $rest.trim;
    unless $name.chars {
        self!note('用法：p <变量名>（只支持变量名，不支持表达式）');
        return;
    }
    if $name ~~ /<[ + * \/ ( ) ]>/ {
        self!note('p 只支持变量名：MoarVM 调试协议没有表达式求值能力');
        return;
    }

    my %lex = self!ensure-lex;
    my $entry = self!find-lex(%lex, $name);
    unless $entry.defined {
        self!note("当前帧没有变量 {$name}");
        return;
    }
    self!note(self!describe-lex($entry, $name));
    Nil;
}

method !do-locals(--> Nil) {
    my %lex = self!ensure-lex;
    unless %lex.elems {
        self!note('当前帧没有词法变量。');
        return;
    }
    my @lines = '词法变量：';
    for %lex.keys.sort -> $k {
        @lines.push('  ' ~ self!describe-lex(%lex{$k}, $k.Str));
    }
    self!note(@lines.join("\n"));
    Nil;
}

method !describe-lex($entry, Str $name --> Str) {
    my %e = $entry ~~ Hash ?? $entry !! %();
    if %e<value>:exists {
        my $v = %e<value>;
        my Str $shown = $v ~~ Str ?? '"' ~ $v ~ '"' !! $v.raku;
        my Str $type = (%e<type> // %e<kind> // '').Str;
        return $name ~ ' = ' ~ $shown ~ ($type.chars ?? "（{$type}）" !! '');
    }

    my Str $type = (%e<type> // %e<kind> // '?').Str;
    my $handle = %e<handle>;
    return "{$name} = <无值>（{$type}）" unless $handle.defined;

    my Str $text = "{$name} = <{$type}>（handle {$handle}）";
    if (%e<container> // False) {
        my $inner = try { $!protocol.decontainerize($!thread, $handle.Int) };
        if $inner.defined {
            my %md = (try { $!protocol.object-metadata($inner.Int) }) // %();
            my Str $vt = (%md<type> // %md<name> // '').Str;
            $text ~= ' → ' ~ ($vt.chars ?? $vt !! "值 handle {$inner}");
        }
    }
    $text;
}

method !do-backtrace(--> Nil) {
    my @frames = @!frames.elems ?? @!frames !! $!protocol.frames($!thread);
    unless @frames.elems {
        self!note('没有可用的调用栈。');
        return;
    }
    my @lines = '调用栈：';
    for @frames.kv -> $i, %f {
        my Str $name = (%f<name> // '<anon>').Str;
        my Str $file = (%f<file> // '').Str;
        my Int $line = (%f<line> // 0).Int;
        @lines.push("  #{$i} {$name} at {$file}:{$line}");
    }
    self!note(@lines.join("\n"));
    Nil;
}

method !do-list(Str $rest --> Nil) {
    my Int $n = (try { $rest.trim.Int }) // $!context;
    $n = 1   if $n < 1;
    $n = 200 if $n > 200;
    $!frontend.render-stop(%(
        reason => 'list',
        file   => $!file,
        line   => $!line,
        thread => $!thread,
        source => self!source-window($!file, $!line, $n),
        |self!view-extra,
    ));
    Nil;
}

method !do-threads(--> Nil) {
    my @threads = $!protocol.threads;
    unless @threads.elems {
        self!note('没有线程信息。');
        return;
    }
    my @lines = '线程：';
    for @threads -> %t {
        my Int $id = (%t<thread> // 0).Int;
        my Str $name = (%t<name> // '').Str;
        my Str $mark = $id == $!thread ?? '*' !! ' ';
        my Str $state = (%t<suspended> // False) ?? 'suspended' !! 'running';
        @lines.push("  {$mark} #{$id} {$name}（{$state}）");
    }
    self!note(@lines.join("\n"));
    Nil;
}

# ── 视图模型（Tui 用；Plain 忽略） ───────────────────────────────────

method !view-extra(--> Hash) {
    %(
        script          => $!script,
        breakpoints     => self!bp-view,
        frames          => self!frame-view,
        locals          => $!lex-loaded ?? self!local-view !! (),
        'locals-loaded' => $!lex-loaded,
    );
}

method !bp-view(--> List) {
    my @out;
    for @!breakpoints.kv -> $i, %b {
        @out.push(($i + 1) ~ '. ' ~ %b<file> ~ ':' ~ %b<line>);
    }
    @out;
}

method !frame-view(--> List) {
    my @out;
    for @!frames.kv -> $i, %f {
        my Str $name = (%f<name> // '<anon>').Str;
        my Str $file = (%f<file> // '').Str;
        my Int $line = (%f<line> // 0).Int;
        @out.push("#{$i} {$name} {$file}:{$line}".trim);
    }
    @out;
}

method !local-view(--> List) {
    my @out;
    for %!lex.keys.sort -> $k {
        @out.push(self!describe-lex(%!lex{$k}, $k.Str));
    }
    @out;
}

method !source-window(Str $file, Int $line, Int $ctx --> List) {
    my @out;
    return @out unless $file.chars && $line > 0;
    my $io = $file.IO;
    return @out unless $io.f;
    my @all = try { $io.lines };
    return @out unless @all.elems;
    my Int $from = ($line - $ctx) max 1;
    my Int $to   = ($line + $ctx) min @all.elems;
    for $from..$to -> $n {
        @out.push(%(:n($n), :text(@all[$n - 1]), :current($n == $line)));
    }
    @out;
}

# ── 工具 ─────────────────────────────────────────────────────────────

method !note(Str $text --> Nil) {
    $!frontend.note($text);
    Nil;
}

method !norm-path(Str $path --> Str) {
    my Str $p = $path.trim.subst(:g, '\\', '/');
    my $io = $p.IO;
    my $abs = $io.is-absolute ?? $io !! (($!cwd // $*CWD.Str).IO.add($p));
    $abs.absolute.subst(:g, '\\', '/');
}

method !help-text(--> Str) {
    q:to/HELP/.trim-trailing;
调试命令：
  s, step          单步进入（进入被调用者）
  n, next          单步跳过（不进入被调用者）
  f, finish        跑到当前帧返回
  c, continue      继续运行到下一个断点 / 结束
  b <行号>         在当前文件设断点
  b <文件>:<行号>  在指定文件设断点
  d <编号>         删除断点（bl 查看编号）
  bl               列出断点
  p <变量名>       读取当前帧的词法变量（不支持表达式）
  l, locals        列出当前帧全部词法变量
  bt               调用栈
  ls [n]           源码窗口（默认前后 5 行）
  threads          列出 MoarVM 线程
  q, quit          结束调试并杀掉 debuggee
  h, help, ?       显示本帮助
HELP
}
