# Rakuish::REPL::Keymap::Bindings —— 纯键位表与绑定适配器（1.58.0 / ADR-0112）
#
# 这一层只认识「键名 → action 名」的数据和 duck-typed 的 bind-key 目标：
# 不持有 TTY、不读全局编辑器状态、不依赖 Terminal::LineEditor 运行时。
# Keymap 继续导出同名函数，行为保持不变。

unit module Rakuish::REPL::Keymap::Bindings;

# 模态键位：可打印字符在 normal 模式下由 decode-keyname 变成 vi-<char>。
our sub vi-actions(--> Hash) is export {
    %(
        'Escape' => 'vi-normal',
        'vi-i'   => 'vi-insert',
        'vi-a'   => 'vi-append',
        'vi-A'   => 'vi-append-end',
        'vi-I'   => 'vi-insert-start',
        'vi-o'   => 'vi-open',
        'vi-O'   => 'vi-open',
        'vi-v'   => 'vi-select',
        'vi-d'   => 'vi-d',
        'vi-h'   => 'move-char-back',
        'vi-l'   => 'move-char-forward',
        'vi-0'   => 'move-to-start',
        'vi-$'   => 'move-to-end',
        'vi-w'   => 'move-word-forward',
        'vi-b'   => 'move-word-back',
        'vi-e'   => 'move-word-forward',
        'vi-x'   => 'delete-char-forward',
        'vi-D'   => 'delete-to-end',
        'vi-u'   => 'undo',
        'vi-p'   => 'yank',
        'vi-j'   => 'history-next',
        'vi-k'   => 'history-prev',
    )
}

# Alt-* 预设：即使回退到原生 CLIInput 也能用（全部是依赖已有的 edit action）。
our sub keymap-preset(Str $style --> Hash) is export {
    my %common = (
        'Alt-h' => 'move-char-back',
        'Alt-l' => 'move-char-forward',
        'Alt-j' => 'history-next',
        'Alt-k' => 'history-prev',
        'Alt-a' => 'move-to-start',
        'Alt-e' => 'move-to-end',
        'Alt-w' => 'move-word-forward',
        'Alt-b' => 'move-word-back',
        'Alt-u' => 'undo',
    );
    given $style.lc {
        when 'vi' {
            %common<Alt-x> = 'delete-char-forward';
            %common<Alt-d> = 'delete-word-forward';
            %common
        }
        when 'helix' {
            %common<Alt-x> = 'delete-to-end';
            %common<Alt-d> = 'delete-to-start';
            %common<Alt-c> = 'move-word-forward';
            %common
        }
        default { %() }   # emacs：不改默认 keymap
    }
}

# 0.100.0 / ADR-0034 §2.7：交互手感键（CursorRight/Ctrl-F 接受建议、
# Ctrl-R 循环检索、ShiftTab 候选菜单）。全部 try 包裹——回退到原生
# CLIInput 时动作不存在，bind-key 抛异常被吞，键保持上游默认（优雅降级）。
our sub interaction-bindings(--> Hash) is export {
    %(
        'CursorRight'      => 'accept-suggestion',
        'Ctrl-F'           => 'accept-suggestion',
        'Alt-CursorRight'  => 'accept-suggestion-word',   # V-283 逐词接受
        'Ctrl-R'           => 'history-search',
        'ShiftTab'         => 'complete-list',
        # 1.4.0：Tab 两段式补全 + 菜单导航（菜单打开时 decode-keyname 会把
        # 真实按键改写成下面这些「伪键名」，所以伪键名自身也要绑上动作）。
        'Ctrl-I'           => 'smart-complete',
        'menu-prev'        => 'menu-prev',
        'menu-next'        => 'menu-next',
        'menu-accept'      => 'menu-accept',
        'menu-cancel'      => 'menu-cancel',
        # 1.43.0 / ADR-0098 / V-448：显式签名提示（Ctrl-G 与 Alt-? 双键同义；只读父侧缓存）。
        # 不绑 Alt-/：上游 ANSIParser 把 ESC 后 0x20..0x2F 判为中间字节进入 Escape_Intermediate，
        # '/'（0x2F）导致 ESC+/ 不立即产生 SimpleEscape，会挂起并与后续按键粘连；'?' 立即终止。
        'Ctrl-G'           => 'sig-help',
        'Alt-?'            => 'sig-help',
    )
}

# 1.2.0 / ADR-0079：符号输入。只在自己的字段类上绑——回退到原生
# CLIInput 时 edit-unicode-* 不存在，ensure-valid-keymap-action 会拒掉。
our sub unicode-bindings(--> Hash) is export {
    %(
        'Ctrl-X'         => 'unicode-input',
        'unicode-accept' => 'unicode-accept',
        'unicode-cancel' => 'unicode-cancel',
    )
}

# 通用绑定器：allowed 回调把「是否需要目标支持某动作」的判断留在调用方。
our sub bind-keys($cli, %map, :&allowed = -> $k, $v { True } --> Int) is export {
    return 0 unless $cli.defined && $cli.^can('bind-key');
    my Int $n = 0;
    for %map.kv -> $k, $v {
        next unless allowed($k, $v);
        try { $cli.bind-key($k, $v); $n++ }
    }
    $n
}

our sub apply-keymap($cli, Str $style --> Int) is export {
    return 0 unless $cli.defined && $cli.^can('bind-key');
    bind-keys($cli, keymap-preset($style));
}

our sub bind-vi-keys($cli --> Int) is export {
    return 0 unless $cli.defined;
    bind-keys($cli, vi-actions());
}

our sub bind-interaction-keys($cli --> Int) is export {
    return 0 unless $cli.defined && $cli.^can('bind-key');
    my Int $n = bind-keys($cli, interaction-bindings());
    # 注意：input-class 是**类型对象**，`.defined` 恒假；只能直接查 ^can。
    my $ic = try { $cli.input-class };
    if $ic.^can('edit-unicode-input') {
        $n += bind-keys($cli, unicode-bindings());
    }
    $n
}
