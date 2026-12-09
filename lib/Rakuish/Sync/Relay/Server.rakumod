unit class Rakuish::Sync::Relay::Server;

use JSON::Fast;
use Rakuish::Result;
use Rakuish::Sync::Relay;

# 哑 HTTP 中继的服务端（docs/DESIGN-SYNC.md §13.2 / §13.3）。
#
# 存储布局（$!dir 下）：
#   meta/<key>.json         origin 注册表：origin / last_seq / compacted_through
#   log/<key>.jsonl         该 origin 的追加日志，一行一个 op，按 seq 递增
#   snapshots/<key>.json    该 origin 的最新快照（二传，不解释内容）
#
# <key> 是 origin 的 UTF-8 字节十六进制，避免 Windows 路径非法字符。
# 每个 origin 只由它自己的设备追加，所以这里不需要 CAS / 事务 / 租约。

my %STATUS = (
    200 => 'OK', 201 => 'Created', 400 => 'Bad Request',
    404 => 'Not Found', 405 => 'Method Not Allowed',
    409 => 'Conflict', 413 => 'Payload Too Large',
    500 => 'Internal Server Error',
);

my regex IDENT { ^ <[A..Z a..z]> <[A..Z a..z 0..9 _]>* $ }

has Str $.dir is required;
has Str $.host = '127.0.0.1';
has Int $.port = 8787;
has Bool $!running = False;
has $!listener;
has $!thread;
has %!meta-cache;

submethod TWEAK() {
    $!dir.IO.mkdir unless $!dir.IO.d;
    for <meta log snapshots> -> $sub {
        my $d = $!dir.IO.add($sub);
        $d.mkdir unless $d.d;
    }
}

sub origin-key(Str $origin --> Str) {
    $origin.encode('utf-8').list.map({ sprintf('%02x', $_) }).join;
}

method !check-origin(Str $origin) {
    X::Rakuish::Sync.new(
        :kind<relay>, :detail('origin 不能为空')
    ).throw unless $origin.chars;
}

method !meta-path(Str $origin --> IO::Path) {
    $!dir.IO.add('meta').add(origin-key($origin) ~ '.json');
}

method !log-path(Str $origin --> IO::Path) {
    $!dir.IO.add('log').add(origin-key($origin) ~ '.jsonl');
}

method !snapshot-path(Str $origin --> IO::Path) {
    $!dir.IO.add('snapshots').add(origin-key($origin) ~ '.json');
}

method !write-atomic(IO::Path $path, Str $text) {
    my IO::Path $tmp = $path.parent.add(
        $path.basename ~ '.tmp-' ~ $*PID ~ '-' ~ (^1_000_000).pick
    );
    $tmp.spurt($text, :enc<utf-8>);
    try $path.unlink;
    $tmp.rename($path);
    Nil;
}

# 日志文件最后一行的 seq；用于进程重启后与 meta 对账。
method !scan-last-seq(Str $origin --> Int) {
    my IO::Path $path = self!log-path($origin);
    return 0 unless $path.e;
    my Str $last = '';
    my $handle = $path.open(:r, :enc<utf-8>);
    for $handle.lines -> Str $line {
        $last = $line if $line.trim.chars;
    }
    $handle.close;
    return 0 unless $last.chars;
    my $op = try from-json($last);
    ($op.defined && $op ~~ Hash) ?? ($op<seq> // 0).Int !! 0;
}

method !meta(Str $origin --> Hash) {
    self!check-origin($origin);
    return %!meta-cache{$origin} if %!meta-cache{$origin}:exists;

    my %meta = %( origin => $origin, last_seq => 0, compacted_through => 0 );
    my IO::Path $path = self!meta-path($origin);
    if $path.e {
        my $got = try from-json($path.slurp);
        if $got.defined && $got ~~ Hash {
            %meta<last_seq> = ($got<last_seq> // 0).Int;
            %meta<compacted_through> = ($got<compacted_through> // 0).Int;
        }
    }
    my Int $log-last = self!scan-last-seq($origin);
    %meta<last_seq> = $log-last if $log-last > %meta<last_seq>.Int;

    %!meta-cache{$origin} = %meta;
    %meta;
}

method !save-meta(Str $origin, %meta --> Nil) {
    %!meta-cache{$origin} = %meta;
    self!write-atomic(self!meta-path($origin), to-json(%meta));
    Nil;
}

method last-seq(Str $origin --> Int) {
    self!meta($origin)<last_seq>.Int;
}

method compacted-through(Str $origin --> Int) {
    self!meta($origin)<compacted_through>.Int;
}

method !check-op(Str $origin, $op --> Hash) {
    X::Rakuish::Sync.new(
        :kind<relay>, :detail('ops 的每一项都必须是 JSON 对象')
    ).throw unless $op ~~ Hash;

    my Str $op-origin = ($op<origin> // '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail("op 的 origin={$op-origin} 与路径 {$origin} 不一致")
    ).throw unless $op-origin eq $origin;

    my $seq = $op<seq>;
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("op 的 seq 必须是正整数：{($seq // 'null').raku()}")
    ).throw unless $seq ~~ Int && $seq > 0;

    my Str $tbl = ($op<tbl> // '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("非法业务表名：{$tbl.raku()}")
    ).throw unless $tbl ~~ &IDENT;

    my Str $pk = ($op<pk> // '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>, :detail('op 缺少 pk')
    ).throw unless $pk.chars;

    my Str $hlc = ($op<hlc> // '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("非法 HLC：{$hlc.raku()}")
    ).throw unless $hlc ~~ /^ <[0..9]> ** 18 $/;

    my Str $kind = ($op<kind> // '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("未知 op kind：{$kind.raku()}")
    ).throw unless $kind eq 'insert' || $kind eq 'update' || $kind eq 'delete';

    if $kind ne 'delete' {
        my Str $field = ($op<field> // '').Str;
        X::Rakuish::Sync.new(
            :kind<relay>, :detail("非法字段名：{$field.raku()}")
        ).throw unless $field ~~ &IDENT;
    }
    $op;
}

# 追加一批 op。重复（seq <= 已存 last_seq）直接忽略；新 op 必须从
# last_seq + 1 起连续，先整批校验再落盘，避免半个批次带来空洞。
method append(Str $origin, @ops --> Hash) {
    self!check-origin($origin);
    my %meta = self!meta($origin);
    my Int $last = %meta<last_seq>.Int;

    my @checked = @ops.map({ self!check-op($origin, $_) });
    my @fresh = @checked.grep({ .<seq>.Int > $last }).sort({ .<seq>.Int });
    my Int $ignored = @checked.elems - @fresh.elems;

    my Int $expect = $last;
    for @fresh -> %op {
        my Int $seq = %op<seq>.Int;
        X::Rakuish::Sync.new(
            :kind<relay>, :detail("批次内 seq 重复：{$seq}")
        ).throw if $seq <= $expect;
        X::Rakuish::Sync.new(
            :kind<relay>,
            :detail("seq 不连续：期望 {$expect + 1}，收到 {$seq}")
        ).throw if $seq != $expect + 1;
        $expect = $seq;
    }

    if @fresh.elems {
        my IO::Path $path = self!log-path($origin);
        my $handle = $path.open(:a, :enc<utf-8>);
        for @fresh -> %op {
            $handle.print(to-json(%op, :!pretty) ~ "\n");
        }
        $handle.close;

        %meta<last_seq> = $expect;
        self!save-meta($origin, %meta);
    }
    elsif !self!meta-path($origin).e {
        # 空批次也登记 origin，便于 /origins 发现。
        self!save-meta($origin, %meta);
    }

    %(
        origin => $origin, last_seq => $expect,
        appended => @fresh.elems, ignored => $ignored,
    );
}

method read(Str $origin, Int :$after = 0, Int :$limit = 0 --> Hash) {
    self!check-origin($origin);
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("after 不能为负：{$after}")
    ).throw if $after < 0;
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("limit 不能为负：{$limit}")
    ).throw if $limit < 0;

    my @ops;
    my IO::Path $path = self!log-path($origin);
    if $path.e {
        my $handle = $path.open(:r, :enc<utf-8>);
        for $handle.lines -> Str $line {
            next unless $line.trim.chars;
            my $op = try from-json($line);
            next unless $op.defined && $op ~~ Hash;
            next unless $op<seq>.Int > $after;
            @ops.push: $op;
            last if $limit > 0 && @ops.elems >= $limit;
        }
        $handle.close;
    }

    %(
        origin            => $origin,
        ops               => @ops.List,
        last_seq          => self.last-seq($origin),
        compacted_through => self.compacted-through($origin),
        has_snapshot      => self!snapshot-path($origin).e,
    );
}

method origins(--> List) {
    my @out;
    my IO::Path $dir = $!dir.IO.add('meta');
    for $dir.dir.grep(*.f).grep({ .extension eq 'json' }) -> IO::Path $file {
        my $got = try from-json($file.slurp);
        next unless $got.defined && $got ~~ Hash;
        my Str $origin = ($got<origin> // '').Str;
        next unless $origin.chars;
        my %meta = self!meta($origin);
        @out.push: %(
            origin            => $origin,
            last_seq          => %meta<last_seq>.Int,
            compacted_through => %meta<compacted_through>.Int,
            has_snapshot      => self!snapshot-path($origin).e,
        );
    }
    @out.sort({ .<origin> }).List;
}

method put-snapshot(Str $origin, %snapshot --> Hash) {
    self!check-origin($origin);
    my $seq = %snapshot<snapshot_seq>;
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail('快照必须带非负整数 snapshot_seq')
    ).throw unless $seq ~~ Int && $seq >= 0;

    my Str $snap-origin = (%snapshot<origin> // $origin).Str;
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail("快照的 origin={$snap-origin} 与路径 {$origin} 不一致")
    ).throw unless $snap-origin eq $origin;

    self!meta($origin);
    self!write-atomic(self!snapshot-path($origin), to-json(%snapshot));
    %(origin => $origin, snapshot_seq => $seq.Int);
}

method get-snapshot(Str $origin --> Hash) {
    self!check-origin($origin);
    my IO::Path $path = self!snapshot-path($origin);
    return Nil unless $path.e;
    my $got = try from-json($path.slurp);
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("快照损坏：{$path.Str}")
    ).throw unless $got.defined && $got ~~ Hash;
    $got;
}

# 截断 seq <= $upto 的段。只应在该 origin 的快照已上传后调用；
# 保留 last_seq 不变，读端据 compacted_through 判断是否出现缺口。
method compact(Str $origin, Int $upto --> Hash) {
    self!check-origin($origin);
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("upto 不能为负：{$upto}")
    ).throw if $upto < 0;

    my %meta = self!meta($origin);
    my Int $last = %meta<last_seq>.Int;
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail("upto={$upto} 超过 {$origin} 的 last_seq={$last}")
    ).throw if $upto > $last;

    my Int $floor = max($upto, %meta<compacted_through>.Int);
    if $floor > %meta<compacted_through>.Int {
        my @keep;
        my IO::Path $path = self!log-path($origin);
        if $path.e {
            my $handle = $path.open(:r, :enc<utf-8>);
            for $handle.lines -> Str $line {
                next unless $line.trim.chars;
                my $op = try from-json($line);
                next unless $op.defined && $op ~~ Hash;
                @keep.push: $op if $op<seq>.Int > $floor;
            }
            $handle.close;
        }
        if @keep.elems {
            self!write-atomic(
                $path, @keep.map({ to-json($_, :!pretty) ~ "\n" }).join);
        }
        elsif $path.e {
            $path.unlink;
        }
        %meta<compacted_through> = $floor;
        self!save-meta($origin, %meta);
    }

    %(
        origin            => $origin,
        compacted_through => %meta<compacted_through>.Int,
        last_seq          => %meta<last_seq>.Int,
    );
}

# ── HTTP 路由 ─────────────────────────────────────────────────────────
# handle 是协议核心：不碰 socket，便于单测与未来换传输层。
# 返回 %(status => Int, data => Any)；所有校验异常都归一成 400。

method handle(
    Str $method, Str $path, %query = %(), Str $body = '' --> Hash
) {
    my %res;
    {
        %res = self!route($method, $path, %query, $body);
        CATCH {
            default {
                my Str $msg = .message.subst(/\s+/, ' ', :g).trim;
                %res = %(status => 400, data => %(error => $msg));
            }
        }
    }
    %res;
}

method !json-body(Str $body --> Hash) {
    my $data = try from-json($body);
    X::Rakuish::Sync.new(
        :kind<relay>, :detail('请求体不是合法 JSON 对象')
    ).throw unless $data.defined && $data ~~ Hash;
    $data;
}

method !route(
    Str $method, Str $path, %query = %(), Str $body = '' --> Hash
) {
    my Str $clean = $path.split('?', 2)[0];
    $clean = $clean.subst(/^ '/'+/, '');
    my @segments = $clean.chars ?? $clean.split('/').List !! ();
    @segments = @segments.map({ uri-decode($_) });

    if @segments.elems == 1 && @segments[0] eq 'origins' {
        return %(status => 405, data => %(error => '只支持 GET'))
            unless $method eq 'GET';
        return %(status => 200, data => %(origins => self.origins));
    }

    if @segments.elems == 2 && @segments[0] eq 'log' {
        my Str $origin = @segments[1];
        given $method {
            when 'GET' {
                my Int $after = (%query<after> // 0).Int;
                my Int $limit = (%query<limit> // 0).Int;
                return %(status => 200,
                    data => self.read($origin, :$after, :$limit));
            }
            when 'POST' {
                my %payload = self!json-body($body);
                my $ops = %payload<ops> // ();
                X::Rakuish::Sync.new(
                    :kind<relay>, :detail('请求体缺少 ops 数组')
                ).throw unless $ops ~~ Positional;
                return %(status => 200, data => self.append($origin, $ops.List));
            }
            default {
                return %(status => 405, data => %(error => '只支持 GET / POST'));
            }
        }
    }

    if @segments.elems == 2 && @segments[0] eq 'snapshot' {
        my Str $origin = @segments[1];
        given $method {
            when 'GET' {
                my $snap = self.get-snapshot($origin);
                return %(status => 404, data => %(error => '没有快照'))
                    unless $snap.defined && $snap.elems;
                return %(status => 200, data => $snap);
            }
            when 'POST' {
                my %payload = self!json-body($body);
                return %(status => 200,
                    data => self.put-snapshot($origin, %payload));
            }
            default {
                return %(status => 405, data => %(error => '只支持 GET / POST'));
            }
        }
    }

    if @segments.elems == 2 && @segments[0] eq 'compact' {
        return %(status => 405, data => %(error => '只支持 POST'))
            unless $method eq 'POST';
        my %payload = self!json-body($body);
        my $upto = %payload<upto> // -1;
        X::Rakuish::Sync.new(
            :kind<relay>, :detail('请求体缺少非负整数 upto')
        ).throw unless $upto ~~ Int && $upto >= 0;
        return %(status => 200, data => self.compact(@segments[1], $upto.Int));
    }

    %(status => 404, data => %(error => "未知路径：/{$clean}"));
}

# ── HTTP 服务端 ───────────────────────────────────────────────────────

method !serve-connection($conn) {
    my Str $request-line = $conn.get // '';
    return unless $request-line.chars;
    my @parts = $request-line.split(/\s+/);
    my Str $method = @parts[0] // 'GET';
    my Str $target = @parts[1] // '/';

    my %headers;
    loop {
        my Str $line = $conn.get // '';
        last unless $line.trim.chars;
        my Int $colon = $line.index(':') // -1;
        next if $colon < 0;
        %headers{ $line.substr(0, $colon).trim.lc } =
            $line.substr($colon + 1).trim;
    }

    my Int $length = (%headers<content-length> // 0).Int;
    my Str $body = '';
    if $length > 0 {
        my $buf = Buf.new;
        while $buf.elems < $length {
            my $chunk = $conn.read($length - $buf.elems);
            last unless $chunk.defined && $chunk.elems;
            $buf.append($chunk);
        }
        $body = $buf.decode('utf-8');
    }

    my @target = $target.split('?', 2);
    my %query;
    if @target.elems > 1 {
        for @target[1].split('&') -> Str $pair {
            next unless $pair.chars;
            my @kv = $pair.split('=', 2);
            %query{ uri-decode(@kv[0]) } =
                @kv.elems > 1 ?? uri-decode(@kv[1]) !! '';
        }
    }

    my %res = self.handle($method, @target[0], %query, $body);
    my Str $payload = to-json(%res<data> // %());
    my Int $bytes = $payload.encode('utf-8').bytes;
    my Int $status = %res<status>.Int;
    my Str $reason = %STATUS{$status} // 'OK';
    $conn.print("HTTP/1.1 {$status} {$reason}\r\n"
        ~ "Content-Type: application/json; charset=utf-8\r\n"
        ~ "Content-Length: {$bytes}\r\n"
        ~ "Connection: close\r\n\r\n");
    $conn.write($payload.encode('utf-8'));
    Nil;
}

method !accept-loop($listener) {
    loop {
        last unless $!running;
        my $conn = try $listener.accept;
        last unless $conn.defined;
        try { self!serve-connection($conn) }
        try $conn.close;
    }
}

# 阻塞式服务（适合前台运行）。
method serve(--> Nil) {
    X::Rakuish::Sync.new(
        :kind<relay>, :detail('中继服务已在运行')
    ).throw if $!running;

    $!listener = IO::Socket::INET.new(
        :listen, :localaddr($!host), :localport($!port));
    $!port = $!listener.localport;
    $!running = True;
    {
        self!accept-loop($!listener);
        CATCH { default { } }
    }
    $!running = False;
    try $!listener.close;
    $!listener = Nil;
    Nil;
}

# 后台启动，返回实际监听端口（$!port = 0 时由系统分配）。测试与内嵌用。
method start(--> Int) {
    X::Rakuish::Sync.new(
        :kind<relay>, :detail('中继服务已在运行')
    ).throw if $!running;

    $!listener = IO::Socket::INET.new(
        :listen, :localaddr($!host), :localport($!port));
    $!port = $!listener.localport;
    $!running = True;
    $!thread = Thread.start({ self!accept-loop($!listener) });
    $!port;
}

# Windows 上从别的线程 close 监听 socket 不会唤醒 accept，
# 因此先置 running=False，再自连一次把 accept 叫醒。
method stop(--> Nil) {
    return unless $!running;
    $!running = False;
    my $wake = try IO::Socket::INET.new(:host($!host), :port($!port));
    try $wake.close if $wake.defined;
    try $!thread.finish if $!thread.defined;
    try $!listener.close if $!listener.defined;
    $!thread = Nil;
    $!listener = Nil;
    Nil;
}

method is-running(--> Bool) { $!running }
