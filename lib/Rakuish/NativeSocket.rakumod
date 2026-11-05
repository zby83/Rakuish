unit module Rakuish::NativeSocket;

# ── NativeCall socket 辅助（纯 libc 封装）─────────────────────────────
#
# Raku IO::Socket::INET.accept 在当前 MoarVM 版本中会在创建新
# socket 对象时读取 getsockname 结果，拿到 0/-1 端口就抛
# "Invalid port (Int). Must be 0..65535"。
# 本模块用 NativeCall 直接调 libc 的 socket/accept/read/write
# 绕过 Raku 层。协议与 Raku IO 完全对齐（行分隔 \n）。

use NativeCall;

constant AF_INET     = 2;
constant SOCK_STREAM = 1;

sub c_socket(int32, int32, int32) returns int32
    is native is symbol<socket> { * }
sub c_bind(int32, CArray[int8], int32) returns int32
    is native is symbol<bind> { * }
sub c_listen(int32, int32) returns int32
    is native is symbol<listen> { * }
sub c_accept(int32, Pointer, Pointer) returns int32
    is native is symbol<accept> { * }
sub c_close(int32) returns int32
    is native is symbol<close> { * }
sub c_read(int32, CArray[int8], size_t) returns ssize_t
    is native is symbol<read> { * }
sub c_write(int32, CArray[int8], size_t) returns ssize_t
    is native is symbol<write> { * }

# ── 公开子例程 ──────────────────────────────────────────────────

our sub native-listen(int16 $port, Str :$host = 'localhost' --> int32) is export {
    my $addr = CArray[int8].new(16);
    $addr[0] = 2;  $addr[1] = 0;         # sin_family = AF_INET
    $addr[2] = ($port +> 8) +& 0xFF;     # port hi byte (big-endian)
    $addr[3] = $port +& 0xFF;            # port lo byte
    # sin_addr = 0 (INADDR_ANY) + sin_zero = 0 → 剩下 12 字节全 0

    my $fd = c_socket(AF_INET, SOCK_STREAM, 0);
    die "native-listen: socket() failed: $!" if $fd < 0;

    my $r = c_bind($fd, $addr, 16);
    die "native-listen: bind(:$host:$port) failed: $!" if $r != 0;

    # backlog: SOMAXCONN 在 Linux 上通常 128-4096；
    # 8 太小（30+ 并发瞬间就 RST 拒绝）。取 256 够用且安全。
    my constant $BACKLOG = 256;
    $r = c_listen($fd, $BACKLOG);
    die "native-listen: listen() failed" if $r != 0;

    return $fd;
}

our sub native-accept(int32 $srv-fd --> int32) is export {
    c_accept($srv-fd, Pointer, Pointer);
}

our sub native-close(int32 $fd) is export {
    c_close($fd);
}

# 逐字节读直到 \n 或 EOF。返回 "" 表示 EOF/错误。
our sub native-read-line(int32 $fd, int32 :$max = 65536 --> Str) is export {
    my CArray[int8] $one = CArray[int8].new(1);
    my $out = "";
    my int32 $total = 0;
    loop {
        my $n = c_read($fd, $one, 1);
        return "" if $n <= 0;               # EOF / error
        last if $one[0] == 10;              # \n terminates
        $out ~= $one[0].chr;
        $total++;
        last if $total >= $max;             # guard against runaway input
    }
    return $out;
}

# 带换行符写一行
our sub native-write-line(int32 $fd, Str $line) is export {
    native-write($fd, $line ~ "\n");
}

# 写裸字节（字符串按 latin-1 编码，够 ASCII + 中文 UTF-8 用）
our sub native-write(int32 $fd, Str $data) is export {
    my CArray[int8] $buf = CArray[int8].new($data.chars);
    my int32 $i = 0;
    for $data.comb -> $ch {
        $buf[$i++] = $ch.ord;
    }
    c_write($fd, $buf, $data.chars);
}
