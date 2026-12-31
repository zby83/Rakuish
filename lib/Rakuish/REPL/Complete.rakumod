unit module Rakuish::REPL::Complete;

# 1.56.0：不再编译期 `use Rakuish::Search::Native`（它链 NativeCall，单此一项
# 就让 REPL 启动 +93ms，见 ADR-0110）；只在模糊回退真正要走 native 时才
# `require`（同 Session.!compose-lazy-role 的「require + ::() 同块」模式）。

# Rakuish::REPL::Complete —— 补全 / 建议的纯函数辅助（0.100.0 / ADR-0034 §2.5）。
#
# 纯函数：无 IO、无状态、不碰 $*OUT。Shell 与 SqlComplete 共用：
#   · common-prefix   —— Tab 序列首位的公共前缀候选（V-278）
#   · subsequence-rank / fuzzy-words —— 前缀零命中时的子序列回退（V-282）
#   · suggest-suffix  —— autosuggestion 灰字的后缀计算（V-277）
#
# 边界（ADR-0034 §2.5）：模糊回退只给「单词」用（命令名、SQL 表/列/关键字），
# 选项与路径保持前缀匹配——子序列在带 `-` / `/` 的串上噪声大于收益。

# 多候选的最长公共前缀。
our sub common-prefix(@cands --> Str) is export {
    return '' unless @cands.elems;
    my Str $p = @cands[0].Str;
    for @cands.skip(1) -> $c {
        my Str $s = $c.Str;
        my Int $i = 0;
        $i++ while $i < $p.chars && $i < $s.chars
              && $p.substr($i, 1) eq $s.substr($i, 1);
        $p = $p.substr(0, $i);
        last unless $p.chars;
    }
    $p
}

# 词边界判定（1.46.0 / ADR-0101）：串首、紧跟 `- _ : / .` 或空白、或驼峰大小写交界。
my constant FUZZY-SEPS = set < - _ : / . >;
my sub is-word-boundary(@h, Int $pos --> Bool) {
    return True if $pos == 0;
    my Str $prev = @h[$pos - 1];
    return True if FUZZY-SEPS{$prev} || $prev eq ' ' || $prev eq "\t";
    return True if $prev ~~ /^<[a..z]>$/ && @h[$pos] ~~ /^<[A..Z]>$/;
    False
}

# 子序列匹配打分（1.46.0 / ADR-0101 / P3 调优）：$needle 的字符按序（大小写
# 不敏感）都能在 $hay 里找到才算命中，返回**非负整数代价分**（越小越好）；
# 不命中或空 needle 返回 Nil。
# 仍然只用左→右贪心扫描定位（O(hay) 近线性、未命中早退，几千个 PATH 候选也不做
# 重型 DP），但在贪心落点上把「补得准不准」编码进分值：
#   · 每个字符基础代价 8；落在词首/分隔符后/驼峰边界减 4（词首奖励）；
#   · 命中字符与原词大小写完全一致再减 1（大小写精确微奖励，最低仍 ≥ 3 非负）；
#   · 相邻连续匹配不加缺口罚分（连续奖励）；有缺口则罚 `4 + 2*缺口长`；
#   · 最后加起点偏移罚分 `3 * 首字符下标`（越靠前越像真正想要的词）。
# 不做编辑距离 / 拼音；前缀命中仍由 fuzzy-words 优先走原排序。
our sub subsequence-rank(Str $needle, Str $hay --> Any) is export {
    return Nil unless $needle.chars;
    # 1.55.0 / ADR-0109：native 批量打分在 fuzzy-words 里调用；单条入口
    # 仍走纯 Raku，保证「单函数 == 原语义」的契约不变。
    my @h = $hay.comb;
    my Int $hi = 0;
    my Int $first = -1;
    my Int $prev = -1;
    my Int $score = 0;
    for $needle.comb -> $ch {
        my Bool $found = False;
        while $hi < @h.elems {
            my Str $hc = @h[$hi];
            if $hc.lc eq $ch.lc {
                $first = $hi if $first < 0;
                my Int $cost = 8;
                $cost -= 4 if is-word-boundary(@h, $hi);
                $cost -= 1 if $hc eq $ch;
                $score += $cost;
                if $prev >= 0 {
                    my Int $gap = $hi - $prev - 1;
                    $score += 4 + 2 * $gap if $gap > 0;
                }
                $prev = $hi;
                $hi++;
                $found = True;
                last;
            }
            $hi++;
        }
        return Nil unless $found;
    }
    $score + 3 * $first
}

# 前缀优先的模糊过滤：前缀命中（原行为，排序不变）优先；零前缀命中时
# 退化为子序列匹配，按 rank 升序、同 rank 字典序，截 $limit 条。
our sub fuzzy-words(Str $frag, @cands, Int :$limit = 50 --> List) is export {
    my @prefix = @cands.grep({ .Str.lc.starts-with($frag.lc) })
                       .map(*.Str).unique.sort;
    return @prefix.List if @prefix.elems;
    return () unless $frag.chars;
    # 1.55.0 / ADR-0109：native 一次完成打分+去重+排序+截断。
    # 含组合字符（NFG 多于 UTF-8 码点）或非 ASCII 折叠语义不同的候选退回纯 Raku。
    my @list = @cands.map(*.Str).List;
    my Bool $native-ok = @list.elems > 0 && $frag.chars
        && $frag.encode('utf-8').elems == $frag.chars
        && @list.first({ .comb.elems != .encode('utf-8').elems }) ?? False !! True;
    if $native-ok {
        my $words = (try {
            require Rakuish::Search::Native;
            Rakuish::Search::Native::fuzzy-words($frag, @list, :$limit);
        });
        return $words.List if $words.defined;
    }
    # rank => 词 两段稳定排序：先字典序、再按 rank——等价 (rank, name) 多键排序。
    my %seen;
    @cands.map({ my $r = subsequence-rank($frag, .Str);
        $r.defined ?? ($r => .Str) !! Empty })
          .grep({ !%seen{.value}++ })
          .sort(*.value).sort(*.key)
          .map(*.value)
          .head($limit)
          .List
}

# In[n] / Out[n] 引用补全（V-285 / 0.123.0 V-322）：光标前的 prefix 形如
# `(In|Out)[数字*` 时，从各自的历史长度里生成完整替换行候选。
# 纯函数、无 IO；count 是 `Out` 的结果数，`in-count` 是 `In` 的输入数。
#
# 两者**必须分开**：失败格进 history 但不进 @!out，会话命令进 history 也不
# 进 @!out —— 拿 Out 的长度补 In 会补出不需要的编号，反过来会漏。
# 未给 `:in-count` 时退回 count（保持 0.101.0 的调用口径，t/60 依赖它）。
# 边界：`In`/`Out` 前不能紧跟标识符字符（避免 fooOut[ 误命中）。
our sub in-out-completions(Str $line, Int $pos, Int $count,
                           Int :$in-count = -1 --> List) is export {
    my Int $at = $pos min $line.chars;
    my Str $prefix = $line.substr(0, $at);
    return () unless $prefix ~~ /(In|Out) '[' (\d*) $/;
    my Str $kind    = ~$0;
    my Str $digits  = ~$1;
    my Int $start   = $/.from;
    return () if $start > 0 && $prefix.substr($start - 1, 1) ~~ /\w/;

    my Int $max = $kind eq 'In'
        ?? ($in-count >= 0 ?? $in-count !! $count)
        !! $count;
    return () unless $max > 0;

    my Str $head = $prefix.substr(0, $start);
    my Str $typed = $kind ~ '[' ~ $digits;
    my @c;
    for 1 .. $max -> $n {
        my Str $ref = $kind ~ '[' ~ $n;
        next unless $ref.starts-with($typed);
        @c.push($head ~ $ref ~ ']');
    }
    @c.head(50).List
}

# autosuggestion 后缀：历史（近者优先）→ 补全候选。只取单行、且候选
# 必须是当前行的真前缀（比当前行长）。空行不给建议。
# 1.58.0：逐键渲染会反复调这里（每按一键重画一次），旧实现 `@history.reverse`
# 先复制整张历史再逐条 `.lines[0]`；2000 条历史实测 ~6ms/次，直接吃掉输入
# 帧预算。改为从尾部按下标倒扫，并先在原始串上做廉价的长度/前缀判定，
# 命中后才切首行（输入行是单行，`$raw.starts-with($line)` 已蕴含首行前缀）。
our sub suggest-suffix(Str $line, @history, @completions --> Str) is export {
    return '' unless $line.chars;
    my Int $i = @history.elems;
    while $i > 0 {
        $i--;
        my Str $raw = @history[$i].Str;
        next unless $raw.chars > $line.chars;
        next unless $raw.starts-with($line);
        my Str $e = $raw.lines[0] // '';
        next unless $e.chars > $line.chars;
        next unless $e.starts-with($line);
        return $e.substr($line.chars);
    }
    for @completions -> $c {
        my Str $raw = $c.Str;
        next unless $raw.chars > $line.chars;
        next unless $raw.starts-with($line);
        my Str $e = $raw.lines[0] // '';
        next unless $e.chars > $line.chars;
        next unless $e.starts-with($line);
        return $e.substr($line.chars);
    }
    ''
}
