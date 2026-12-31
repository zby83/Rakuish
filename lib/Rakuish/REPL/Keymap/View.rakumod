# Rakuish::REPL::Keymap::View —— 菜单渲染的纯函数（1.58.0 / ADR-0112）
#
# 把候选归一化、宽度截断、滚动窗口与竖排菜单行拼装从 HlField 中拆出：
#   · 所有输入（items/labels/idx/off/term/色板/字符宽度/签名详情回调）显式传入；
#   · 不读 TTY、不读模块级变量、不直接调 Keymap；
#   · 输出与 ADR-0034 / ADR-0098 的菜单形态逐字节一致，便于不接终端测试。

unit module Rakuish::REPL::Keymap::View;

our sub fit-width(Str $s, Int $w, &char-width --> Str) is export {
    my Str $out = '';
    my Int $used = 0;
    for $s.comb -> $ch {
        my Int $cw = (try { &char-width($ch) }) // 1;
        last if $used + $cw > $w;
        $out ~= $ch;
        $used += $cw;
    }
    $out
}

# 截断到宽度 $w 并用空格补齐到 $w（菜单名称列对齐用，宽字符按实际显示宽度计）。
our sub pad-width(Str $s, Int $w, &char-width --> Str) is export {
    my Str $out = fit-width($s, $w, &char-width);
    my Int $used = 0;
    for $out.comb -> $ch {
        $used += (try { &char-width($ch) }) // 1;
    }
    $out ~= ' ' x ($w - $used) if $used < $w;
    $out
}

# 候选归一化：显示文本去掉尾随空白与控制字符（防止文件名里的 ESC
# 注入终端），按显示文本去重；同一文本优先保留带尾随空白的原始形态
# —— 命令插入需要那个空格。
our sub normalize-candidates(@cands --> List) is export {
    my Str @items;
    my Str @labels;
    my Int %seen;
    for @cands -> $c {
        my Str $raw = $c.Str;
        my Str $lab = $raw.subst(/ \s+ $/, '').subst(:g, /<:Cc>/, '');
        next unless $lab.chars;
        if %seen{$lab}:exists {
            my Int $i = %seen{$lab};
            @items[$i] = $raw if $raw.chars > @items[$i].chars;
        }
        else {
            %seen{$lab} = @items.elems;
            @items.push($raw);
            @labels.push($lab);
        }
    }
    (@items.List, @labels.List)
}

# 高亮项始终留在窗口内。
our sub scroll-offset(Int $idx, Int $total, Int $off, Int $win = 8 --> Int) is export {
    my Int $o = $off;
    my Int $max-off = ($total - $win) max 0;
    $o = $idx if $idx < $o;
    $o = $idx - $win + 1 if $idx >= $o + $win;
    $o = 0 if $o < 0;
    $o = $max-off if $o > $max-off;
    $o
}

# 竖排菜单行（1.43.0 / ADR-0098 / V-447）：有函数签名摘要的候选画两列——左列名称、
# 右列灰色签名；没有签名的行保持原单列显示。@items（插入串）与 @labels（显示串）照旧
# 分离，签名只进显示层，不进 @items、不参与公共前缀或插入。所有行宽恒 <= $term，
# 不会折行破坏菜单行数账本。
our sub menu-lines(&char-width, &sig-of, &detail-of,
                   :@items!, :@labels!, Int :$idx!, Int :$off!,
                   Int :$term!, :$pal!, Int :$win = 8 --> List) is export {
    my Int $total = @items.elems;
    my Int $last = ($off + $win) min $total;
    my Int $w = $term - 2;                          # 扣除前缀 '❯ ' / '  '
    my Int $col-w = (((($w * 2) div 5)) min 28) max 8;  # 名称列宽（上限 28 列）
    my Bool $two-col = $w >= 24;                    # 极窄终端退回单列，不硬挤签名列
    my Str @lines;
    for $off ..^ $last -> $i {
        my Str $sg = $two-col ?? (&sig-of(@items[$i]) // '') !! '';
        # 1.45.0 / ADR-0100（V-454，D 项）：参数占位候选无外层函数签名时，
        # 右列改显示类型/默认值；只影响灰色详情列，@items 仍是纯 `$x` / `:name`。
        $sg = &detail-of(@items[$i]) // '' if $two-col && !$sg.chars;
        if $sg.chars {
            my Str $ltxt = pad-width(@labels[$i], $col-w, &char-width);
            my Str $stxt = fit-width($sg, $w - $col-w - 2, &char-width);
            if $i == $idx {
                @lines.push($pal{'b-cyan'} ~ '❯ ' ~ $ltxt ~ $pal<reset>
                            ~ '  ' ~ $pal<gray> ~ $stxt ~ $pal<reset>);
            }
            else {
                @lines.push('  ' ~ $ltxt ~ '  ' ~ $pal<gray> ~ $stxt ~ $pal<reset>);
            }
        }
        elsif $i == $idx {
            @lines.push($pal{'b-cyan'} ~ '❯ ' ~ fit-width(@labels[$i], $w, &char-width) ~ $pal<reset>);
        }
        else {
            @lines.push('  ' ~ fit-width(@labels[$i], $w, &char-width));
        }
    }
    my Str $foot = "  {$idx + 1}/{$total}  ↑↓/Tab 选择 · Enter 插入 · Esc 取消";
    @lines.push($pal<gray> ~ fit-width($foot, $term, &char-width) ~ $pal<reset>);
    @lines.List
}
