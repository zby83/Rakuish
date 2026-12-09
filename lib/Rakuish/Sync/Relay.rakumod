unit class Rakuish::Sync::Relay;

use JSON::Fast;
use Rakuish::Result;

# 哑 HTTP 中继的客户端（docs/DESIGN-SYNC.md §13.3 / §13.9）。
#
# 中继只存每个 origin 的不可变 oplog 段，不存业务状态、不做 CAS、不持有租约。
# 本类只负责传输：append / read / origins / snapshot，不决定何时 push 或
# 如何 merge（分别由 Journal.pending / Merge.apply 承担）。
#
# 协议（最小集）：
#   POST /log/{origin}                  { ops: [...] }
#   GET  /log/{origin}?after=N&limit=N
#   GET  /origins
#   POST /snapshot/{origin}             任意 JSON，但必须含 snapshot_seq
#   GET  /snapshot/{origin}
#   POST /compact/{origin}              { upto: N }（运维用，截断已快照的段）

has Str $.url is required;
has Real $.timeout = 10;

has Str $!host = '127.0.0.1';
has Int $!port = 80;

# origin 可能含任意 Unicode（例如「设备A」），路径段统一按 UTF-8 百分号编码。
our sub uri-encode(Str $text --> Str) is export {
    $text.encode('utf-8').list.map(-> Int $b {
        my Str $c = chr($b);
        $c ~~ /^ <[A..Z a..z 0..9 . _ ~ -]> $/ ?? $c !! sprintf('%%%02X', $b);
    }).join;
}

our sub uri-decode(Str $text --> Str) is export {
    my $bytes = Buf.new;
    my Int $i = 0;
    while $i < $text.chars {
        my Str $c = $text.substr($i, 1);
        if $c eq '%' && $i + 2 < $text.chars
            && $text.substr($i + 1, 2) ~~ /^ <[0..9 A..F a..f]> ** 2 $/ {
            $bytes.push: $text.substr($i + 1, 2).parse-base(16);
            $i += 3;
        }
        else {
            $bytes.append: $c.encode('utf-8');
            $i += 1;
        }
    }
    $bytes.decode('utf-8');
}

submethod TWEAK() {
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("中继地址必须是 http://host:port：{$!url.raku()}")
    ).throw unless $!url ~~ /^ 'http://' .+ $/;

    my Str $rest = $!url.substr(7).subst(/ '/'+ $/, '');
    my @seg = $rest.split(':', 2);
    X::Rakuish::Sync.new(
        :kind<relay>, :detail("中继地址缺少主机名：{$!url.raku()}")
    ).throw unless @seg[0].chars;
    $!host = @seg[0];
    $!port = @seg.elems > 1 ?? @seg[1].Int !! 80;
}

method !exchange(
    Str $method, Str $path, %query = %(), $body = Any --> Hash
) {
    my Str $target = $path;
    if %query.elems {
        $target ~= '?' ~ %query.keys.sort.map({
            uri-encode($_) ~ '=' ~ uri-encode(%query{$_}.Str)
        }).join('&');
    }

    my Str $payload = $body.defined ?? to-json($body) !! '';
    my Str $head = "$method $target HTTP/1.1\r\n"
        ~ "Host: {$!host}:{$!port}\r\n"
        ~ "Content-Type: application/json; charset=utf-8\r\n"
        ~ "Content-Length: {$payload.encode('utf-8').bytes}\r\n"
        ~ "Connection: close\r\n\r\n";

    my %result;
    {
        my $sock = IO::Socket::INET.new(:host($!host), :port($!port));
        $sock.print($head);
        $sock.write($payload.encode('utf-8')) if $payload.chars;

        my Str $status-line = $sock.get // '';
        my %headers;
        loop {
            my Str $line = $sock.get // '';
            last unless $line.trim.chars;
            my Int $colon = $line.index(':') // -1;
            next if $colon < 0;
            %headers{ $line.substr(0, $colon).trim.lc } =
                $line.substr($colon + 1).trim;
        }
        my Int $len = (%headers<content-length> // 0).Int;
        my $buf = Buf.new;
        while $buf.elems < $len {
            my $chunk = $sock.read($len - $buf.elems);
            last unless $chunk.defined && $chunk.elems;
            $buf.append($chunk);
        }
        try $sock.close;

        my Int $status = ($status-line ~~ /^ 'HTTP/' \S+ \s+ (\d+)/)
            ?? $0.Int !! 0;
        my Str $text = $buf.elems ?? $buf.decode('utf-8') !! '';
        my $data = $text.chars ?? (try from-json($text)) !! %();
        %result = %( status => $status, data => ($data // %()) );

        CATCH {
            default {
                X::Rakuish::Sync.new(
                    :kind<relay>,
                    :detail("中继请求失败（{$method} {$target}）："
                        ~ .message.chomp)
                ).throw;
            }
        }
    }
    %result;
}

method !ok(Str $method, Str $path, %query = %(), $body = Any --> Hash) {
    my %res = self!exchange($method, $path, %query, $body);
    my Int $status = %res<status>.Int;
    return %res<data> if $status >= 200 && $status < 300;

    my Str $why = (%res<data> ~~ Hash ?? (%res<data><error> // '') !! '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail("中继返回 {$status}" ~ ($why.chars ?? "：{$why}" !! ''))
    ).throw;
}

# 追加一批 op；服务端按 seq 单调幂等（重放忽略）。
method push(Str $origin, @ops --> Hash) {
    self!ok('POST', '/log/' ~ uri-encode($origin), %(), %(ops => @ops.List));
}

# 读取 seq > $after 的 op；$limit 为 0 表示不限。
method pull(Str $origin, Int :$after = 0, Int :$limit = 0 --> Hash) {
    my %query = %(after => $after);
    %query<limit> = $limit if $limit > 0;
    self!ok('GET', '/log/' ~ uri-encode($origin), %query);
}

method origins(--> List) {
    my %data = self!ok('GET', '/origins');
    (%data<origins> // ()).List;
}

method put-snapshot(Str $origin, %snapshot --> Hash) {
    self!ok('POST', '/snapshot/' ~ uri-encode($origin), %(), %snapshot);
}

# 没有快照时返回 Nil，而不是抛异常：新 origin 本来就可以没有快照。
method get-snapshot(Str $origin --> Hash) {
    my %res = self!exchange('GET', '/snapshot/' ~ uri-encode($origin));
    return Nil if %res<status>.Int == 404;
    my Int $status = %res<status>.Int;
    return %res<data> if $status >= 200 && $status < 300;
    my Str $why = (%res<data> ~~ Hash ?? (%res<data><error> // '') !! '').Str;
    X::Rakuish::Sync.new(
        :kind<relay>,
        :detail("中继返回 {$status}" ~ ($why.chars ?? "：{$why}" !! ''))
    ).throw;
}

# 运维入口：中继侧截断 seq <= $upto 的段（调用方必须先把快照传上去）。
method compact(Str $origin, Int $upto --> Hash) {
    self!ok('POST', '/compact/' ~ uri-encode($origin), %(), %(upto => $upto));
}
