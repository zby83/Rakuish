# Rakuish::Chart::Backend —— 图表后端注册表与选路（1.10.0 / V-403）。
#
# 用途说明：
#   · Chart 门面（chart-run）只认一份归一化后的 %spec（纯 Hash，可 JSON 化），
#     后端实现者只认 role Backend 的方法与 render；
#   · 选路按「能力位」而不是按调用方：type × to 两个集合都命中才可选，
#     显式 --backend 不可用时直接失败，不许悄悄换成别的后端出图；
#   · 本模块**不** use 任何后端实现，避免和 Rakuish::Chart 形成循环依赖：
#     后端在各自模块末尾调用 register-backend 自注册。
#
# 不变量：
#   · %spec 只含纯值（Str / Num / Int / Bool / Array / Hash），不含对象与闭包；
#   · render 返回 Hash：ok / path|text / format / backend，失败时 ok=False + error；
#   · 注册表是进程内单例，同一 name 重复注册后写覆盖（便于测试替换）。

unit module Rakuish::Chart::Backend;

# ── 角色：一个后端的全部契约 ──────────────────────────────────────────
role Backend is export {
    # 后端名，与 --backend 的取值一致。
    method name(--> Str) { ... }

    # 能力位：%( type => set(<bar line ...>), to => set(<html svg png dumb>) )
    method capabilities(--> Hash) { ... }

    # 选路优先级，越大越优先。native 100 / gnuplot 50 / py 40。
    method priority(--> Int) { 0 }

    # 运行期可用性（可执行文件在不在、Python 装没装）。默认认为可用。
    method available(--> Bool) { True }

    # 真正的渲染。$sys 用于写文件与起子进程；文本型后端（dumb）把内容放 text。
    method render(%spec, $sys, Str :$to!, Str :$out = '' --> Hash) { ... }

    # 能力判定：type 与 to 两个集合都命中才算支持。
    method supports(%spec, Str :$to! --> Bool) {
        my %cap = self.capabilities;
        my $types = %cap<type> // set();
        my $tos   = %cap<to>   // set();
        my Str $ty = (%spec<type> // '').Str;
        so ($types{$ty} && $tos{$to});
    }
}

# ── 注册表 ────────────────────────────────────────────────────────────
my %BACKENDS;

our sub register-backend(Backend $b --> Backend) is export {
    %BACKENDS{$b.name} = $b;
}

our sub backend-names(--> List) is export {
    %BACKENDS.keys.sort.List;
}

# 查不到就返回 Any：调用方用 defined 判断，别搞成「查不到就抛」。
our sub backend-of(Str $name --> Any) is export {
    %BACKENDS{$name}:exists ?? %BACKENDS{$name} !! Any;
}

# 可用后端清单（探测 available，供 help / 报错提示使用）。
our sub backend-summary(--> Str) is export {
    my @rows;
    for %BACKENDS.keys.sort -> Str $n {
        my $b = %BACKENDS{$n};
        my %c = $b.capabilities;
        my Str $types = (%c<type> // set()).keys.sort.join('|');
        my Str $tos   = (%c<to>   // set()).keys.sort.join('|');
        @rows.push("{$n}{ $b.available ?? '' !! '(不可用)' } [{$types}] → [{$tos}]");
    }
    @rows.join('; ');
}

# ── 选路 ──────────────────────────────────────────────────────────────
# $want = 'auto' 时按能力位过滤 + 优先级排序，取第一个可用的；
# $want 为具体后端名时必须显式支持，否则失败并给出可用清单。
our sub pick-backend(
    %spec,
    Str :$to!,
    Str :$want = 'auto',
    --> Backend
) is export {
    my Str $t = (%spec<type> // 'bar').Str;

    if $want ne 'auto' {
        fail "未知图表后端 '{$want}'；可用：{backend-names.join(', ')}"
            unless %BACKENDS{$want}:exists;
        my $b = %BACKENDS{$want};
        fail "后端 '{$want}' 不支持 {$t} → {$to}；它支持："
             ~ (%BACKENDS{$want}.capabilities<type> // set()).keys.sort.join('|')
            unless $b.supports(%spec, :to($to));
        fail "后端 '{$want}' 当前不可用（缺少可执行文件或依赖）" unless $b.available;
        return $b;
    }

    my @cand = %BACKENDS.values
        .grep({ .supports(%spec, :to($to)) && .available })
        .sort({ -$_.priority, $_.name })
        .List;

    return @cand[0] if @cand.elems;

    # 失败要说清「谁支持这个图型但格式不对」和「装什么能解决」。
    my @type-ok = %BACKENDS.keys.sort.grep({
        (%BACKENDS{$_}.capabilities<type> // set()){$t}
    }).List;
    my Str $hint = @type-ok.elems
        ?? "支持 {$t} 的后端有：{@type-ok.join(', ')}，但都不支持输出 {$to}"
        !! "没有后端支持图型 {$t}";
    fail "{$hint}；当前后端：{backend-summary()}";
}

# ── 默认输出扩展名 ────────────────────────────────────────────────────
# 后端只报 format（MIME），落盘扩展名统一在这里映射，避免各后端各写一套。
our sub ext-of(Str $format --> Str) is export {
    given $format {
        when 'image/svg+xml'   { 'svg' }
        when 'image/png'       { 'png' }
        when 'text/html'       { 'html' }
        when 'text/plain'      { 'txt' }
        default                { 'dat' }
    }
}
