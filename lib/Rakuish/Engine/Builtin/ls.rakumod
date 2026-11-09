unit module Rakuish::Engine::Builtin::ls;

# 包名用小写，与文件名（设计文档 §14 的 ls.rakumod）严格一致：
# Raku 的 repo 按模块名末段找文件，大小写不一致会加载失败（实测）。

# ══════════════════════════════════════════════════════════════════
# ls 内建命令（设计文档 §7.2 / SPEC B-10x）
# ══════════════════════════════════════════════════════════════════
# 边界（§7.4）：不得直接读 %*ENV / chdir / spawn，一律走 $ctx<plat>。
#
# 语义是本项目自己的，不是 GNU coreutils 的复刻：
#   · 默认返回 **Path 对象列表**（对象管道的第一等输入），且**列全部条目**
#     —— 隐藏项要不要过滤是**管道的选择**，不是罗列动作的固有属性：
#       ls | where name !^= '.'
#     （`!^=` 是「不以…开头」，见 where；写成 Raku 的 `where { .basename !~~ ... }`
#      会被明确拒绝，因为 our 语法里没有闭包谓词。）
#   · 只保留两个选项：-l（结构化长格式）、--text（纯名字文本）
#   · 其余选项一律 unsupported + 退出码 2：不支持就明说，不做半吊子兼容。

use Rakuish::Engine;
use Rakuish::Engine::Builtin::Support;
use Rakuish::Platform;
use Rakuish::Control;

# ── 长格式用的小工具（模块私有）────────────────────────────────────

# 9 位权限串；mode 缺失（Windows 通用后端恒 0）时给全 '-'，不编造。
my constant PERM-BITS  = (0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001);
my constant PERM-CHARS = ('r', 'w', 'x', 'r', 'w', 'x', 'r', 'w', 'x');

sub perm-str(Int $mode --> Str) {
    return '---------' unless $mode > 0;
    my Str $out = '';
    for PERM-BITS.kv -> $i, $bit {
        $out ~= (($mode +& $bit) ?? PERM-CHARS[$i] !! '-');
    }
    $out;
}

# 修改时间的可信区间：2001-09-09 之后、且不超出现在一天。
# 低于它的值是**取不到**——MoarVM 在 Windows 上 `IO.modified` 返回秒级垃圾值
# （实测 README.md → Instant:-0.14，转出来是 1969-12-31）。这种值一律显示 '-'：
# 宁可留空，也不在 -l 里编一个 1970 年的假时间。
sub plausible-time(Int $epoch --> Bool) {
    $epoch > 1_000_000_000 && $epoch < (now.Int + 86_400);
}

sub dt-str(Int $epoch --> Str) {
    my $dt = try { DateTime.new($epoch).local };
    return '-' unless $dt.defined;
    $dt.Str.substr(0, 16).subst('T', ' ');
}

# 长格式一行：类型+权限 / 大小 / 修改时间 / 名字
# 大小一律给精确字节数：人类的单位换算（K/M/G）属于**显示偏好**，
# 想要就自己算 `| select size`，内建不替用户决定精度。
sub long-line($plat, Path $p --> Str) {
    my $st = try { $plat.stat($p.Str) };
    my Bool $dir = $st.defined && $st.is-dir;
    my Str $type = $dir ?? 'd' !! (($st.defined && $st.is-symlink) ?? 'l' !! '-');
    my Int $mode = $st.defined ?? $st.mode !! 0;
    my Str $size = $dir ?? '-' !! ($st.defined ?? $st.size !! 0).Str;
    my Int $mt = ($st.defined && $st.mtime.defined) ?? $st.mtime !! 0;
    my Str $when = plausible-time($mt) ?? dt-str($mt) !! '-';
    sprintf('%-10s %8s %s %s', $type ~ perm-str($mode), $size, $when, $p.basename);
}

class Ls does Command is export {
    method name(--> Str) { 'ls' }

    # 选项全集（仅此两项，外加 `--` 终止符）：
    #   -l       长格式（类型、权限、大小、修改时间）
    #   --text   只输出名字（S-10xx 原契约）
    #   --       其后的都当路径
    #
    # 未列出的选项 ⇒ **明确报 unsupported + 退出码 2**（SPEC S-90x 的精神：
    # 不支持就明说）。绝不能把 `-la` 当路径去 stat —— 那样会报
    # "ls: no such path: .../-la"，把「我不支持这个选项」伪装成「你的目录不存在」。
    # 也不做「悄悄忽略多余字母」的宽容解析：`-la` 里的 a 我们确实不支持，
    # 静默吃掉等于骗人。
    method call(Hash $ctx, @args --> List) {
        my $plat = plat-of($ctx);
        my @a = resolve-args($ctx, @args);

        my Bool $text = False;
        my Bool $long = False;
        my Bool $rest-paths = False;
        my @paths;
        my @unknown;

        for @a -> $item {
            my Str $s = $item.Str;
            if $rest-paths { @paths.push($s); next }
            if $s eq '--' { $rest-paths = True; next }
            if $s eq '--text' { $text = True; next }
            if $s eq '-l' { $long = True; next }
            if $s.chars > 1 && $s.starts-with('-') { @unknown.push($s); next }
            @paths.push($s);
        }

        if @unknown.elems {
            $ctx<executor>.note(
                "rakuish: ls: unsupported option: {@unknown[0]}（支持 -l --text --）");
            return (Nil, ExitStatus.new(:exit-code(EXIT-SYNTAX)));
        }

        my @targets = @paths.elems ?? @paths !! ( $plat.get-cwd.Str, );
        my Bool $multi = @targets.elems > 1;
        my @out-items;
        my @chunks;

        for @targets -> $t {
            my Str $base = $plat.absolute($t, $plat.get-cwd.Str).Str;

            # 单文件目标：原样给出，不再列目录
            unless $plat.is-dir($base) {
                if $plat.exists($base) {
                    my $p = Path.new(str => $base);
                    @out-items.push($p);
                    @chunks.push($long ?? long-line($plat, $p) !! $p.basename);
                    next;
                }
                $ctx<executor>.note("rakuish: ls: no such path: {$base}");
                return (Nil, bad());
            }

            # §7.4：目录列举只能经 Platform，不在内建里 $base.IO.dir
            my $entries = catch(sub { $plat.list-dir($base) });
            return (Nil, bad()) unless $entries.ok;

            # 全部条目原样给出，隐藏项不过滤（过滤是管道的事，见文件头）。
            # 我们的 list-dir 不产 '.' / '..'，所以这里不会有伪条目。
            my @items = @($entries.value).map({ Path.new(str => $_.Str) }).List;

            @out-items.append(@items);
            @chunks.push("{$t}:") if $multi;
            @chunks.append($long ?? @items.map({ long-line($plat, $_) }).List
                                 !! @items.map({ .basename }).List);
            @chunks.push('') if $multi;
        }

        # 长格式/文本模式一律给 Str（长格式没法用 Path 表达）；
        # 默认仍返回 List[Path]，供对象管道消费（S-40x）。
        return (@chunks.join("\n"), ok()) if $long || $text;
        (@out-items.List, ok());
    }
}
