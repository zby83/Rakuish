# Rakuish::REPL::Keymap::Modes —— 按键路由/模式解码纯函数（1.58.0 / ADR-0112）
#
# 把「按键名 + 当前模式」→「动作名」的规则从 CLIInput/ANSIParser 适配层拆出：
#   · 不碰 TTY、不读编辑器字段、不做渲染；
#   · 符号输入模式 / 候选菜单 / vi 模态的优先级全部在这里可单独测试；
#   · Keymap::InterruptCLIInput / ViCLIInput 只负责把上游解码结果与状态传进来，
#     并处理副作用（interrupted 标志、vi pending-d）。

unit module Rakuish::REPL::Keymap::Modes;

# 1.58.0：Esc 超时注入的合成字节 0x80。必须在 callsame 前拦下，上游会把它
# 当普通控制字符/Nil；这里只做判定，映射成 'Escape' 由 CLIInput 完成。
our sub synthetic-escape($input --> Bool) is export {
    $input ~~ Str && $input.chars == 1 && $input.ord == 0x80
}

# vi 路由的「未接管」哨兵：返回它表示继续走基类（InterruptCLIInput）路由。
my class ViDelegate {}
my ViDelegate $VI-DELEGATE = ViDelegate.new;
our sub vi-delegate(--> Any) is export { $VI-DELEGATE }

# 基类路由：符号输入优先，其次候选菜单，最后原样返回键名。
# $key 的未定义值表示可打印字符插入（上游约定），会原样透传。
our sub route-key($key, Bool :$uni-mode = False, Bool :$menu-open = False,
                  :%keymap = %() --> Any) is export {
    # 符号输入模式（1.2.0 / ADR-0079）：模式内只认「接受 / 取消 / 编辑」，
    # 其余已定义键（方向键、历史键、Ctrl-R…）一律吞掉 —— 它们会触发
    # replace-input-field，把模式字段换掉；可打印字符（$key 未定义）
    # 照旧走插入，名字就是这么敲进去的。
    if $uni-mode && $key.defined {
        my Str $k = $key;
        # 符号名菜单打开时：导航 / 取消（1.5.0 / V-393）。
        # 1.51.0 修正：符号输入菜单内 Enter(Ctrl-M/Ctrl-J) 必须 menu-accept。
        # 「Enter 永远提交求值」只适用于普通 smart-complete 菜单，
        # 不适用于符号菜单（t/104 #66 钉住的契约）。
        if $menu-open {
            return 'menu-accept' if $k eq any('Ctrl-M', 'Ctrl-J');
            return 'menu-cancel' if $k eq any('Escape', 'Ctrl-[', 'Ctrl-C');
            return 'unicode-cancel' if $k eq 'Ctrl-X';
            return 'menu-prev' if $k eq 'ShiftTab';
            return 'menu-next' if $k eq 'Ctrl-I';
            return $k if $k eq any('Backspace', 'Ctrl-H', 'Delete',
                'CursorLeft', 'CursorRight', 'CursorHome', 'CursorEnd',
                'Left', 'Right', 'Home', 'End');
            return 'ignore';
        }
        return 'unicode-accept' if $k eq any('Ctrl-M', 'Ctrl-J');
        # Tab / ShiftTab 交给 keymap：smart-complete 走两段式，complete-list
        # 直接开菜单（1.5.0 起；此前 Tab 一律立即接受）。
        return $k if $k eq any('Ctrl-I', 'ShiftTab');
        return 'unicode-cancel' if $k eq any('Escape', 'Ctrl-[', 'Ctrl-C', 'Ctrl-X');
        return $k if $k eq any('Backspace', 'Ctrl-H', 'Delete',
            'CursorLeft', 'CursorRight', 'CursorHome', 'CursorEnd',
            'Left', 'Right', 'Home', 'End');
        return 'ignore';
    }

    # 候选菜单打开时重映射方向键 / Esc（1.4.0）。可打印字符
    # 1.51.2 / nushell 架构修正：**菜单打开时 Enter = menu-accept**。
    # 1.50.8 错改成「Enter 永远提交」——导致用户按 Tab 选命令后回车，
    # 命令没被接受填进缓冲区，直接提交空行。nushell/reedline 规则是：
    #   菜单打开 → Enter = 接受高亮项
    #   菜单关闭 → Enter = 提交求值
    # live popup 已在 1.50.5 改为 no-op（不写 $MENU-OPEN），所以
    # $MENU-OPEN 现在只被用户主动按 Tab 的菜单占用，可以安全恢复。
    if $menu-open && $key.defined {
        my Str $k = $key;
        return 'menu-accept' if $k eq any('Ctrl-M', 'Ctrl-J');
        return 'menu-cancel' if $k eq any('Escape', 'Ctrl-[', 'Ctrl-C');
        return 'menu-prev'   if $k eq any('CursorUp', 'Ctrl-P', 'ShiftTab');
        return 'menu-next'   if $k eq any('CursorDown', 'Ctrl-N',
                                          'Ctrl-I', 'KeypadTab');
        # 这些动作由 read-input 直接处理、不经过 do-edit：菜单开着时
        # 先收敛成「关闭」，避免屏幕上的菜单块变成孤儿。
        my Str $act = %keymap{$k} // '';
        return 'menu-cancel' if $act eq any(<finish abort-input abort-or-delete
            history-start history-end history-prev history-next
            suspend literal-next paste-start complete>);
        return $k;
    }
    $key
}

# Vi 模态路由：返回 vi-delegate() 表示交给基类 decode-keyname。
our sub route-vi-input($input, Bool :$uni-mode = False,
                       Bool :$menu-open = False, Str :$vi-mode = 'insert' --> Any) is export {
    # 符号输入模式优先于模态：`\名字` 期间不能被 normal 模式抢走按键。
    return vi-delegate() if $uni-mode;
    my Bool $printable = $input ~~ Str && $input.chars == 1
                         && $input.ord >= 32 && $input.ord < 127;
    # 菜单打开时方向键 / Enter / Esc 归菜单；normal 模式的可打印字符
    # 仍按 vi 命令处理（do-edit 会先关菜单再执行），其余交给基类映射。
    if $menu-open {
        return ('vi-' ~ $input) if $vi-mode ne 'insert' && $printable;
        return vi-delegate();
    }
    return 'Escape' if $input ~~ Str && $input.chars == 1 && $input.ord == 27;
    return ('vi-' ~ $input) if $vi-mode ne 'insert' && $printable;
    vi-delegate();
}
