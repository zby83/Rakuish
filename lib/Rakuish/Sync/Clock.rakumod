unit class Rakuish::Sync::Clock;

use Rakuish::Result;

# HLC（混合逻辑时钟，docs/DESIGN-SYNC.md §3.6）。
#
# 编码固定 18 字符：前 13 位 Unix 毫秒（零填充），后 5 位同毫秒计数器。
# 定宽后字符串字典序即时间全序，比较不需要解析。
#
# 本类持有单写者的时钟状态，**不是并发安全的**；同步层按租约单写者运行。

has Int $.last-phys = 0;
has Int $.counter = 0;

my Int $MAX-PHYS = 9_999_999_999_999;
my Int $MAX-COUNTER = 99_999;

method !now-ms(--> Int) {
    (DateTime.now.utc.posix * 1000).floor.Int;
}

method encode(Int $phys, Int $counter = 0 --> Str) {
    X::Rakuish::Sync.new(
        :kind<clock>,
        :detail("HLC 物理毫秒越界: $phys（允许 0..{$MAX-PHYS}）")
    ).throw if $phys < 0 || $phys > $MAX-PHYS;
    X::Rakuish::Sync.new(
        :kind<clock>,
        :detail("HLC 计数器越界: $counter（允许 0..{$MAX-COUNTER}）")
    ).throw if $counter < 0 || $counter > $MAX-COUNTER;
    sprintf('%013d%05d', $phys, $counter);
}

method decode(Str $hlc --> Hash) {
    X::Rakuish::Sync.new(
        :kind<clock>,
        :detail("HLC 必须是 18 位数字: {$hlc.raku}")
    ).throw unless $hlc ~~ /^ <[0..9]> ** 18 $/;
    {
        phys    => $hlc.substr(0, 13).Int,
        counter => $hlc.substr(13, 5).Int,
    };
}

# 生成一个严格大于本时钟历史值的 HLC。
# 物理时间前进时计数归零；否则计数 +1。计数器耗尽时等待下一毫秒，
# 绝不静默溢出（§9.4）。
method now(--> Str) {
    my Int $wall = self!now-ms;
    if $wall > $!last-phys {
        $!last-phys = $wall;
        $!counter = 0;
    }
    else {
        $!counter += 1;
        while $!counter > $MAX-COUNTER {
            $wall = self!now-ms;
            if $wall > $!last-phys {
                $!last-phys = $wall;
                $!counter = 0;
                last;
            }
            sleep 0.001;
        }
    }
    self.encode($!last-phys, $!counter);
}

# 接收远端 HLC：物理时间取 max，同毫秒时计数也取 max。
# 文档只写了 last_phys = max(...)；若只更新物理部分，种子后同一毫秒内
# 生成的新 HLC 可能小于已存在的 HLC，破坏全序，因此这里一并继承计数。
method observe(Str $remote --> Nil) {
    my %h = self.decode($remote);
    if %h<phys> > $!last-phys {
        $!last-phys = %h<phys>;
        $!counter = %h<counter>;
    }
    elsif %h<phys> == $!last-phys && %h<counter> > $!counter {
        $!counter = %h<counter>;
    }
    Nil;
}

# 全序比较：先比 HLC 字典序，相等时比 origin 字典序（§3.6）。
# 返回 -1 / 0 / 1，便于测试直接断言。
method compare(Str $hlc-a, Str $hlc-b,
               Str $origin-a = '', Str $origin-b = '' --> Int) {
    self.decode($hlc-a);
    self.decode($hlc-b);
    return -1 if $hlc-a lt $hlc-b;
    return 1  if $hlc-a gt $hlc-b;
    return -1 if $origin-a lt $origin-b;
    return 1  if $origin-a gt $origin-b;
    0;
}

method newer(Str $hlc-a, Str $hlc-b,
             Str $origin-a = '', Str $origin-b = '' --> Bool) {
    self.compare($hlc-a, $hlc-b, $origin-a, $origin-b) > 0;
}
