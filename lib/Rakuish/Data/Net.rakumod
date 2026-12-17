unit module Rakuish::Data::Net;

# Rakuish::Data::Net —— 网络输入源的薄传输层（1.15.0，设计稿见
# docs/DESIGN-NETWORK-INPUT.md）。
#
# 定位：把 http(s) URL 下载成会话 root 下的临时文件，再交给
# Rakuish::Data 已有的加载器（CSV / JSON / Arrow / Parquet）解析，最后
# 由调用方删除临时文件。它不是远程会话，也不是通用 HTTP 客户端：
# 只做 GET、只落盘、只读一次、失败不留残留。
#
# 两道闸（缺一不可）：
#   1) 调用方显式 :allow-network（Shell 里是 `open --net`）；
#   2) ~/.rakuish-config.json 的 net.hosts 白名单（空 = 全拒）。
# 默认只允许 https；重定向每一跳都重新校验；私有 / 回环地址默认拒绝。
#
# HTTP::Tiny 是**运行时可选依赖**（Rakudo 核心已不内置）：没装时给可读
# 提示，不让 `use Rakuish::Data` 本身失败。HTTPS 另需 IO::Socket::SSL。

use JSON::Fast;
use Rakuish::Sys;
use Rakuish::Result;

my constant DEFAULT-MAX-BYTES  = 64 * 1024 * 1024;
my constant DEFAULT-TIMEOUT-MS = 30_000;
my constant DEFAULT-REDIRECTS  = 3;
my constant DEFAULT-TMP-DIR    = '.rakuish-tmp';

# `http://` / `https://` 前缀。给 Data / DSL / Shell 共用同一套判断。
our sub url-like(Str $s --> Bool) is export {
    so $s ~~ /:i ^ 'http' 's'? '://' /;
}

# 凭据打码：查询串里 token 类参数的值换成 ***。异常消息会进审计 detail，
# 不能把 ?token=... 原样写进账本。名字按大小写不敏感匹配。
our sub mask-url(Str $u --> Str) is export {
    return $u unless $u.contains('?');
    my ($head, $q) = $u.split('?', 2);
    return $u unless $q.defined && $q.chars;
    my @out;
    for $q.split('&') -> $pair {
        my ($k, $v) = $pair.split('=', 2);
        if $v.defined && $v.chars
           && $k ~~ /:i ^ ['access_token' | 'api_key' | 'token' | 'key'
                          | 'sig' | 'secret' | 'password'] $/ {
            @out.push($k ~ '=***');
        }
        else {
            @out.push($pair);
        }
    }
    $head ~ '?' ~ @out.join('&');
}

# ── URL 解析（只认我们自己要用的那部分）──────────────────────────────
sub parse-url(Str $u) {
    my $m = $u ~~ /:i
        ^ $<scheme>=[ 'http' 's'? ] '://'
        $<host>=[ '[' .*? ']' | <-[/:?#]>+ ]
        [ ':' $<port>=\d+ ]?
        [ $<path>=[ <-[?#]>* ] ]?
        [ '?' $<query>=[ <-[#]>* ] ]?
        [ '#' .* ]?
        $/;
    return %() unless $m;
    my Str $scheme = $m<scheme>.Str.lc;
    my Str $host = $m<host>.Str;
    $host = $host.substr(1, *-2)
        if $host.starts-with('[') && $host.ends-with(']');
    $host = $host.lc;
    my Int $port = $m<port>.defined
        ?? $m<port>.Int
        !! ($scheme eq 'https' ?? 443 !! 80);
    return %() unless $host.chars && 0 < $port <= 65_535;
    my Str $path = $m<path>.defined ?? $m<path>.Str !! '';
    $path = '/' unless $path.chars;
    %( :$scheme, :$host, :$port, :$path,
       :query($m<query>.defined ?? $m<query>.Str !! '') );
}

# ── 私有 / 回环地址判定 ──────────────────────────────────────────────
# 说明：当前 Rakudo 没有可用的 DNS 解析 API（没有 IO::Resolver，nqp 也没有
# getaddrinfo），所以这里只拦**字面 IP** 与众所周知的内部主机名；域名解析
# 到内网 IP 的情况（DNS rebinding）拦不住，设计稿 §8 已记为已知限制。
sub private-v4(Str $ip --> Bool) {
    my @p = $ip.split('.');
    return False unless @p.elems == 4;
    return False unless @p.all ~~ /^ \d+ $/;
    my @o = @p.map(*.Int);
    return False unless @o.all ~~ 0..255;
    return True if @o[0] == 0;                    # 0.0.0.0/8
    return True if @o[0] == 10;                   # 10/8
    return True if @o[0] == 127;                  # 回环
    return True if @o[0] == 169 && @o[1] == 254;  # link-local / 云元数据
    return True if @o[0] == 172 && 16 <= @o[1] <= 31;
    return True if @o[0] == 192 && @o[1] == 168;
    return True if @o[0] == 100 && 64 <= @o[1] <= 127;   # CGNAT
    False;
}

sub private-ip6(Str $ip --> Bool) {
    my Str $s = $ip.lc;
    return True if $s eq '::' || $s eq '::1';
    return True if $s ~~ /^ 'fc' | ^ 'fd' /;                        # ULA
    return True if $s ~~ /^ 'fe8' | ^ 'fe9' | ^ 'fea' | ^ 'feb' /;  # link-local
    False;
}

sub private-host(Str $host --> Bool) {
    my Str $s = $host.lc;
    return True if $s ∈ <localhost localhost.localdomain ip6-localhost ip6-loopback>;
    return True if $s ~~ / '.' ['localhost' | 'local' | 'localdomain'
                              | 'internal' | 'lan' | 'home.arpa'] $/;
    return private-v4($s) if $s ~~ /^ <[0..9.]>+ $/;
    return private-ip6($s) if $s.contains(':');
    False;
}

sub host-allowed(Str $host, @pats --> Bool) {
    my Str $h = $host.lc;
    for @pats -> $raw {
        my Str $p = $raw.Str.trim.lc;
        next unless $p.chars;
        if $p.starts-with('*.') {
            return True if $h.ends-with($p.substr(1));
        }
        elsif $h eq $p {
            return True;
        }
    }
    False;
}

# ── 配置：~/.rakuish-config.json 的 net 段 ───────────────────────────
sub config-path(--> Str) {
    my Str $env = %*ENV<RAKUISH_CONFIG> // '';
    return $env if $env.chars;
    return '' unless $*HOME.defined;
    ~($*HOME.add('.rakuish-config.json'));
}

our sub net-config(--> Hash) is export {
    my Str $p = config-path();
    return %() unless $p.chars;
    my $f = $p.IO;
    return %() unless $f.e && $f.f;
    my $cfg;
    { CATCH { default { $cfg = Nil } }; $cfg = from-json($f.slurp) }
    return %() unless $cfg ~~ Hash;
    my $net = $cfg<net>;
    $net ~~ Hash ?? $net.Hash !! %();
}

# ── 响应头取值（HTTP::Tiny 的值可能是 Str 或 List）──────────────────
sub header1(%res, Str $name --> Str) {
    my $v = %res<headers>{$name};
    return '' unless $v.defined;
    $v = $v[0] if $v ~~ Positional;
    $v.defined ?? $v.Str !! '';
}

sub resolve-location(Str $base, Str $loc --> Str) {
    return $loc if url-like($loc);
    my %b = parse-url($base);
    return $loc unless %b.elems;
    return "{%b<scheme>}:" ~ $loc if $loc.starts-with('//');
    return "{%b<scheme>}://{%b<host>}:{%b<port>}{$loc}"
        if $loc.starts-with('/');
    X::Rakuish::Net.new(
        :kind<status>, :url(mask-url($base)),
        :detail("不支持的相对重定向: {mask-url($loc)}（只认绝对地址与 / 开头）")
    ).throw;
}

# 临时文件名：保留 URL 最后的扩展名（加载器靠它分流），其余字符换成 _，
# 并加时间戳 + 随机数避免并发下载互相覆盖。
sub temp-name(Str $path --> Str) {
    my Str $base = $path.split('/').tail // '';
    $base = $base.subst(/ <-[-A..Za..z0..9._]> /, '_', :g);
    $base = 'download' unless $base ~~ /<[A..Za..z0..9]>/;
    $base = $base.substr(0, 120);
    my Str $stamp = DateTime.now.posix.Str;
    "{ $stamp }-{(^1_000_000).pick.fmt('%06d')}-{$base}";
}

# 下载 URL 到 sys.root 下的临时文件，返回绝对路径（调用方负责删除）。
our sub fetch(Rakuish::Sys $sys, Str $url,
              Bool :$allow-network = False,
              Int :$max-bytes,
              Int :$timeout-ms,
              :%headers = {},
              Str :$tmp-dir,
              :%config,
              --> Str) is export {
    my Str $safe = mask-url($url);
    X::Rakuish::Unsupported.new(
        :detail("网络输入未开启: {$safe}；需要显式 :allow-network"
                ~ "（Shell 里是 `open --net`）")
    ).throw unless $allow-network;

    # 注意 `:%config` 不传时是**已定义的**空 Hash，不能用 `.defined` 判断；
    # 这里按「空 = 没给」处理，回落到配置文件。
    my %cfg = %config.elems ?? %config.Hash !! net-config();
    my Int $max = $max-bytes // (%cfg<max-bytes> // DEFAULT-MAX-BYTES).Int;
    my Int $to  = $timeout-ms // (%cfg<timeout-ms> // DEFAULT-TIMEOUT-MS).Int;
    my Int $hops = (%cfg<redirects> // DEFAULT-REDIRECTS).Int;
    my Bool $allow-private = so (%cfg<allow-private> // False);
    my @hosts = (%cfg<hosts> // ()).List;
    my @schemes = (%cfg<schemes> // ()).List.map(*.Str.lc);
    @schemes = ('https',) unless @schemes.elems;
    my Str $proxy = (%cfg<proxy> // '').Str;
    my Str $tmp-base = $tmp-dir // (%cfg<tmp-dir> // DEFAULT-TMP-DIR).Str;

    my $http-class;
    my Bool $have = False;
    { CATCH { default { $have = False } }; $http-class = (require HTTP::Tiny); $have = True }
    X::Rakuish::Net.new(
        :kind<unsupported>, :url($safe),
        :detail('网络输入需要 HTTP::Tiny：zef install HTTP::Tiny'
                ~ '（HTTPS 还需 IO::Socket::SSL）')
    ).throw unless $have;

    my Str $cur = $url;
    my %res;
    my Buf $body = Buf.new;
    my Bool $too-big = False;
    my Int $used = 0;

    loop {
        my %u = parse-url($cur);
        my Str $safe-cur = mask-url($cur);
        X::Rakuish::Net.new(
            :kind<unsupported>, :url($safe-cur), :detail("无法解析 URL: {$safe-cur}")
        ).throw unless %u.elems;
        X::Rakuish::Net.new(
            :kind<denied>, :url($safe-cur),
            :detail("URL 协议 '{%u<scheme>}' 不在 net.schemes"
                    ~ "（当前允许: {@schemes.join(', ')}）")
        ).throw unless %u<scheme> (elem) @schemes;
        X::Rakuish::Net.new(
            :kind<denied>, :url($safe-cur),
            :detail("主机 '{%u<host>}' 不在 net.hosts 白名单"
                    ~ (@hosts.elems
                        ?? ''
                        !! '（当前为空 = 全拒；请在 ~/.rakuish-config.json 的 net.hosts 声明）'))
        ).throw unless host-allowed(%u<host>, @hosts);
        X::Rakuish::Net.new(
            :kind<denied>, :url($safe-cur),
            :detail("拒绝私有 / 回环地址: {%u<host>}"
                    ~ "（net.allow-private=true 可放行）")
        ).throw if !$allow-private && private-host(%u<host>);

        # 每次重定向都用新的缓冲区：超时后仍在跑的旧请求不会污染下一跳。
        my Buf $buf = Buf.new;
        my Bool $over = False;
        my Str $target = $cur;
        my %hdrs = %headers.Hash;
        my $p = start {
            my %out;
            {
                CATCH {
                    default {
                        # 用 %( ) 而不是 { }：里面的 `.message` 隐含 $_，
                        # Raku 会把 `{ }` 解析成 Block，而不是 Hash。
                        %out = %(
                            success => False, status => 599,
                            reason  => 'Internal Exception',
                            content => (.message // 'unknown').encode,
                        );
                    }
                }
                my $http = $http-class.new(
                    :max-redirect(0),
                    :keep-alive(False),
                    |($proxy.chars ?? %(:proxy($proxy)) !! %()),
                );
                %out = $http.get(
                    $target,
                    :headers(%hdrs),
                    :data-callback(-> $blob {
                        $buf.append($blob);
                        if $buf.elems > $max {
                            $over = True;
                            die "rakuish-net: response exceeds max-bytes";
                        }
                    }),
                );
            }
            %out;
        };

        my Numeric $secs = $to > 0 ?? $to / 1000 !! 86_400;
        await Promise.anyof($p, Promise.in($secs));
        my $st = $p.status;
        unless $st ~~ Kept {
            # 超时后请求线程还会跑一会儿；把迟到的失败吞掉，避免
            # "Unhandled promise" 噪音。`Promise` 没有 `.catch`（这个
            # Rakudo 版本），用 `.then` 挂一个不做事的处理者即可。
            $p.then({ Nil });
            X::Rakuish::Net.new(
                :kind<timeout>, :url($safe-cur),
                :detail("网络请求超时（{$to} ms）: {$safe-cur}")
            ).throw if $st ~~ Planned;
            my Str $why = '';
            { CATCH { default { $why = .message } }; $p.result }
            X::Rakuish::Net.new(
                :kind<io>, :url($safe-cur),
                :detail("网络请求失败: {$why.chars ?? $why !! '未知错误'}（{$safe-cur}）")
            ).throw;
        }

        %res = $p.result;
        $body = $buf;
        $too-big = $over;

        X::Rakuish::Limit.new(
            :detail("下载超限: 超过 {$max} 字节"
                    ~ "（:max-bytes / net.max-bytes）: {$safe-cur}")
        ).throw if $too-big;

        my Int $status = (%res<status> // 0).Int;
        if $status == 599 {
            # 自己 CATCH 折出来的 content 是 Blob（见上面的 %( ... )）；
            # HTTP::Tiny 原生 599 的 content 是 Str。两边都要能读。
            my $c = %res<content>;
            my Str $msg = mask-url(
                $c ~~ Blob ?? $c.decode('utf-8') !! ($c // '').Str);
            my Str $kind = $msg ~~ /:i ssl | tls | certificate/
                ?? 'tls' !! 'io';
            X::Rakuish::Net.new(
                :kind($kind), :url($safe-cur),
                :detail("网络请求失败: {$msg.chars ?? $msg !! '未知错误'}（{$safe-cur}）")
            ).throw;
        }

        unless 200 <= $status < 300 {
            my Str $loc = header1(%res, 'location');
            if $status ∈ 301..308 && $loc.chars {
                $used++;
                X::Rakuish::Net.new(
                    :kind<status>, :url($safe-cur),
                    :detail("重定向次数超过 net.redirects={$hops}: {$safe-cur}")
                ).throw if $used > $hops;
                $cur = resolve-location($cur, $loc);
                next;
            }
            X::Rakuish::Net.new(
                :kind<status>, :url($safe-cur),
                :detail("HTTP {$status} {(%res<reason> // '').Str}: {$safe-cur}")
            ).throw;
        }
        last;
    }

    my %last = parse-url($cur);
    my Str $name = temp-name(%last<path> // '');
    my IO::Path $dest = $sys.resolve("{$tmp-base}/{$name}");
    $sys.write($dest, $body, :bin, :mkdir, :max-bytes($max));
    ~$dest;
}
