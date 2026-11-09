unit module Rakuish::NativeSocket;

# ── NativeCall socket 辅助（纯 libc 封装，POSIX only）─────────────────
#
# Raku IO::Socket::INET.accept 在当前 MoarVM 版本中会在创建新
# socket 对象时读取 getsockname 结果，拿到 0/-1 端口就抛
# "Invalid port (Int). Must be 0..65535"。
# 本模块用 NativeCall 直接调 libc 的 socket/accept/read/write
# 绕过 Raku 层。协议与 Raku IO 完全对齐（行分隔 \n）。
#
# 字节纪律（重要）：
#   收发的都是 **UTF-8 字节**，不是字符。旧实现把每个字节 .chr 拼成 Str，
#   UTF-8 中文字节 >127 在 int8 里是负数，(-28).chr 直接抛
#   "Codepoint -28 is out of bounds"；写侧又把 ord 塞 int8，20013 被截成 45。
#   现在读用 Buf 累积 → 切行 → decode('utf-8')，写用 encode('utf-8') → 按
#   字节长度写，并循环处理部分写（c_write 返回值）。
#
# 平台门控：poll()/int32 fd 是 POSIX ABI，Windows 的 SOCKET 是 UINT_PTR
# 且没有 poll，本模块在 Windows 上不可用，用 native-supported 显式挡掉。

use NativeCall;

constant AF_INET      = 2;
constant SOCK_STREAM  = 1;
constant SOL_SOCKET   = 1;
constant SO_REUSEADDR = 2;      # Linux / macOS
constant SO_SNDBUF    = 7;
constant SO_RCVBUF    = 8;

constant BUF-SIZE     = 4096;   # buffered recv 缓冲区大小
constant WRITE-BUF-SZ = 65536;  # SO_SNDBUF / SO_RCVBUF 调整值
constant MAX-LINE     = 8 * 1024 * 1024;   # 单行上限（防 OOM / 慢连接攻击）

# 参数一律用 Buf（NativeCall 会传底层数据指针，可变 Buf 可被 C 侧写入），
# 避免 CArray[int8] + Pointer 索引在 Raku 侧的 int32 错位坑。
sub c_socket(int32, int32, int32) returns int32
    is native is symbol<socket> { * }
sub c_bind(int32, Buf, int32) returns int32
    is native is symbol<bind> { * }
sub c_listen(int32, int32) returns int32
    is native is symbol<listen> { * }
sub c_connect(int32, Buf, int32) returns int32
    is native is symbol<connect> { * }
sub c_accept(int32, Pointer, Pointer) returns int32
    is native is symbol<accept> { * }
sub c_close(int32) returns int32
    is native is symbol<close> { * }
sub c_read(int32, Buf, size_t) returns ssize_t
    is native is symbol<read> { * }
sub c_write(int32, Buf, size_t) returns ssize_t
    is native is symbol<write> { * }
sub c_setsockopt(int32, int32, int32, Buf, int32) returns int32
    is native is symbol<setsockopt> { * }

# pollfd 结构体: { int32 fd; int16 events; int16 revents; } = 8 bytes
sub c_poll(Buf, int32, int32) returns int32
    is native is symbol<poll> { * }

our constant POLLIN = 0x001;

# ── 平台门控 ────────────────────────────────────────────────────

our sub native-supported(--> Bool) is export {
    $*DISTRO.is-win ?? False !! True;
}

# ── 地址解析（2.1：$host 必须真的生效）──────────────────────────

# 把 --host 的说法归一成可绑定的 IPv4 点分串。
# 只支持 localhost / 0.0.0.0 / * / IPv4 字面量 —— 域名解析要 getaddrinfo，
# 这块故意不做：静默回退到 INADDR_ANY 正是 2.1 这个洞的成因。
our sub bind-host(Str $host --> Str) is export {
    my Str $h = ($host // '').trim.lc;
    return '0.0.0.0'
        if $h eq '' || $h eq '0.0.0.0' || $h eq '*' || $h eq 'any' || $h eq 'all';
    return '127.0.0.1'
        if $h eq 'localhost' || $h eq '127.0.0.1' || $h eq 'loopback' || $h eq '::1';
    if $h ~~ /^ (\d+) '.' (\d+) '.' (\d+) '.' (\d+) $/ {
        my @o = $0.Int, $1.Int, $2.Int, $3.Int;
        die "native-listen: invalid IPv4 address '$host'" if @o.grep(* > 255).elems;
        return @o.join('.');
    }
    die "native-listen: cannot bind host '$host' (use localhost, 0.0.0.0, or an IPv4 literal)";
}

sub set-int-opt(int32 $fd, int32 $level, int32 $opt, int32 $val --> Bool) {
    my Buf $v = Buf.new(
        $val +& 0xFF, ($val +> 8) +& 0xFF, ($val +> 16) +& 0xFF, ($val +> 24) +& 0xFF);
    c_setsockopt($fd, $level, $opt, $v, 4) == 0;
}

# ── 公开子例程 ──────────────────────────────────────────────────

# sockaddr_in (16 bytes, network byte order) —— listen 与 connect 共用
sub sockaddr-in(Str $addr, int32 $port --> Buf) {
    my @oct = $addr.split('.');
    Buf.new(
        2, 0,                                          # sin_family = AF_INET (LE)
        ($port +> 8) +& 0xFF, $port +& 0xFF,           # sin_port (BE)
        @oct[0].Int, @oct[1].Int, @oct[2].Int, @oct[3].Int,   # sin_addr (BE)
        0, 0, 0, 0, 0, 0, 0, 0);                       # sin_zero
}

our sub native-listen(int32 $port, Str :$host = 'localhost' --> int32) is export {
    my Str $addr = bind-host($host);
    my Buf $sa = sockaddr-in($addr, $port);

    my int32 $fd = c_socket(AF_INET, SOCK_STREAM, 0);
    die "native-listen: socket() failed: $!" if $fd < 0;

    # SO_REUSEADDR：否则服务端重启时 bind 会撞 TIME_WAIT 直接失败
    set-int-opt($fd, SOL_SOCKET, SO_REUSEADDR, 1);

    my $r = c_bind($fd, $sa, 16);
    die "native-listen: bind($addr:$port) failed: $!" if $r != 0;

    # backlog: SOMAXCONN 在 Linux 上通常 128-4096；
    # 8 太小（30+ 并发瞬间就 RST 拒绝）。取 256 够用且安全。
    $r = c_listen($fd, 256);
    die "native-listen: listen() failed" if $r != 0;

    return $fd;
}

# 客户端连接：返回已连接的 fd（供 CLI / 测试使用，与 server 同字节层）
our sub native-connect(Str $host, int32 $port --> int32) is export {
    my Str $addr = bind-host($host);
    my Buf $sa = sockaddr-in($addr, $port);

    my int32 $fd = c_socket(AF_INET, SOCK_STREAM, 0);
    die "native-connect: socket() failed: $!" if $fd < 0;

    my $r = c_connect($fd, $sa, 16);
    if $r != 0 {
        c_close($fd);
        die "native-connect: connect($addr:$port) failed: $!";
    }
    return $fd;
}

our sub native-accept(int32 $srv-fd --> int32) is export {
    c_accept($srv-fd, Pointer, Pointer);
}

our sub native-close(int32 $fd) is export {
    c_close($fd);
}

# ── poll 辅助：检查 fd 是否可读（支持超时）────────────────────────
# 超时毫秒数。返回 True=可读/有数据, False=超时或错误
our sub native-can-read(int32 $fd, int32 $timeout-ms = 30000 --> Bool) is export {
    my Buf $pfd = Buf.new(
        $fd +& 0xFF, ($fd +> 8) +& 0xFF, ($fd +> 16) +& 0xFF, ($fd +> 24) +& 0xFF,
        0x01, 0x00,      # events = POLLIN
        0x00, 0x00);     # revents
    c_poll($pfd, 1, $timeout-ms) > 0;
}

# ── 字节 → 文本 ────────────────────────────────────────────────
# 去掉行尾 \r（客户端可能发 CRLF），非法 UTF-8 用 utf8-c8 容错而不是崩。
sub decode-line(Buf $bytes --> Str) {
    my Buf $b = $bytes;
    if $b.elems && $b[$b.elems - 1] == 13 {
        $b = $b.subbuf(0, $b.elems - 1);
    }
    return '' unless $b.elems;
    my $s;
    try { $s = $b.decode('utf-8') }
    return $s if $s.defined;
    return $b.decode('utf8-c8');
}

# ── Buffered 读（新，用于 serve-loop）─────────────────────────────
#
# 每 client 一个 BufferedReader 对象，内部维护 4KB 缓冲。
# 读一行只需 1 次 recv(4096)（平均每行 < 100B），
# 相比逐字节 recv(1) 快 ~50x。

our class BufferedReader is export {
    has int32 $!fd;
    has Buf   $!chunk;      # recv 落地缓冲（固定 BUF-SIZE）
    has Buf   $!pending;    # 未切完的字节残渣

    method BUILD(:$fd! --> Nil) {
        $!fd      = $fd;
        $!chunk   = Buf.new(0 xx BUF-SIZE);
        $!pending = Buf.new;
    }

    method !fill(--> Bool) {
        my $n = c_read($!fd, $!chunk, BUF-SIZE);
        return False if $n <= 0;             # EOF / error
        $!pending = $!pending.append($!chunk.subbuf(0, $n));
        return True;
    }

    # 缓冲里是否已经攒着完整一行（配合 native-can-read 做非阻塞读）
    method has-buffered-line(--> Bool) {
        $!pending.grep({ $_ == 10 }).elems > 0
    }

    # 读一行（不含行尾 \n / \r）。EOF 时返回剩余内容，无内容返回 ''。
    method read-line(Int :$max = MAX-LINE --> Str) {
        loop {
            my int $found = -1;
            my int $n = $!pending.elems;
            loop (my int $i = 0; $i < $n; $i++) {
                if $!pending[$i] == 10 { $found = $i; last }
            }
            if $found >= 0 {
                my Buf $line = $!pending.subbuf(0, $found);
                $!pending = $!pending.subbuf($found + 1);
                return decode-line($line);
            }
            die "read-line: line exceeds {$max} bytes" if $!pending.elems > $max;
            last unless self!fill();
        }
        my Buf $rest = $!pending;
        $!pending = Buf.new;
        return decode-line($rest);
    }
}

# ── 逐字节读（旧 API，保留兼容；serve-loop 已改用 BufferedReader）──
our sub native-read-line(int32 $fd, int32 :$max = 65536 --> Str) is export {
    my Buf $one = Buf.new(0);
    my Buf $acc = Buf.new;
    my int $total = 0;
    loop {
        my $n = c_read($fd, $one, 1);
        return '' if $n <= 0;                # EOF / error
        last if $one[0] == 10;               # \n terminates
        $acc = $acc.append($one[0]);
        $total++;
        last if $total >= $max;              # guard against runaway input
    }
    return decode-line($acc);
}

# ── 写（UTF-8 字节 + 部分写循环）──────────────────────────────────

# 带换行符写一行
our sub native-write-line(int32 $fd, Str $line) is export {
    native-write($fd, $line ~ "\n");
}

# 写字符串（按 UTF-8 字节写）。返回实际写出字节数。
# 旧实现用 $data.chars 当字节数、ord 塞 int8、且不检查 c_write 返回值，
# 中文必坏、大响应可能只写一半。现在三段都修了。
our sub native-write(int32 $fd, Str $data --> Int) is export {
    my Blob $enc = $data.encode('utf-8');
    my Buf  $buf = Buf.new($enc.list);
    my Int  $total = $buf.elems;
    return 0 unless $total;

    my Int $off = 0;
    my int $retries = 0;
    while $off < $total {
        my Buf $chunk = $off == 0 ?? $buf !! $buf.subbuf($off);
        my $w = c_write($fd, $chunk, $total - $off);
        if $w < 0 {
            # EINTR 之类：有限重试，别静默丢数据
            $retries++;
            die "native-write: write() failed after {$off}/{$total} bytes: $!" if $retries > 64;
            next;
        }
        last if $w == 0;
        $off += $w;
    }
    return $off;
}

# ── socket buffer 调优（可选，暂不默认调用）────────────────────
our sub native-set-bufs(int32 $fd, Int :$snd = WRITE-BUF-SZ, Int :$rcv = WRITE-BUF-SZ) is export {
    set-int-opt($fd, SOL_SOCKET, SO_SNDBUF, $snd.Int) if $snd > 0;
    set-int-opt($fd, SOL_SOCKET, SO_RCVBUF, $rcv.Int) if $rcv > 0;
}
