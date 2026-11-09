unit module Rakuish::REPL::Printer;

# ══════════════════════════════════════════════════════════════════
# Rakuish::REPL::Printer —— 唯一的打印点（设计文档 §8.3 / SPEC S-1202~1206）
# ══════════════════════════════════════════════════════════════════
#
# 铁律：**谁产出值，谁不打印**。
#   Parser / Executor / Builtin / Eval 全部只返回值，打印只在这里发生。
#   v0.1 的 "脚本模式莫名多打印一行" 就是内建自己 say 导致的。
#
# 四种模式，互斥：
#   raku     —— REPL 的 Raku 表达式：`Out[n] ` + 值的 gist
#   command  —— REPL 的 `!` 命令  ：直接 gist（外部程序已自己写 fd，值多为 Nil）
#   quiet    —— 显式静音：什么都不打印
#   script   —— 脚本模式：**一律不自动打印**（只有显式 say 才输出）
#
# 空值的处理：Nil / 空 List / 空 Str 一律不打印 —— 但 `0`、`False` 是有效值，必须打印。

our class Printer is export {
    has Str $.mode = 'raku';
    has Int $.counter = 0;          # Out[n] 的 n，从 0 开始
    has $.out = $*OUT;              # 可注入，测试不需要全局 STDOUT

    # 纯函数：给定值算出"该打印什么"，不打印。测试主要测这个。
    method render($value, Str $mode? --> Str) {
        my Str $m = $mode // $!mode;
        return '' if $m eq 'quiet' || $m eq 'script';
        return '' unless self.printable($value);
        my Str $text = self.value-text($value);
        return $text if $m eq 'command';
        # raku 模式带 Out[n] 标签（REPL 里区分"值"和"打印")
        my Int $n = $!counter;
        $!counter = $!counter + 1;
        "Out[{$n}] {$text}";
    }

    # 空值判定：Nil、空 List、空 Str 不打印；0 / False 是值，要打印
    method printable($value --> Bool) {
        return False unless $value.defined;
        given $value {
            when Str { return .chars > 0 }
            when List | Array | Seq { return .elems > 0 }
        }
        True;
    }

    method value-text($value --> Str) {
        given $value {
            when Bool { return $value ?? 'True' !! 'False' }
            when Str { return $value }
            when List | Array | Seq { return $value.map({ self.value-text($_) }).join("\n") }
        }
        # Path 对象显示**名字**，不显示绝对路径。
        # 列表类内建（ls）返回的是对象，用户这一眼看的是「有哪些条目」；
        # 一屏绝对路径既糊眼又没信息量（同一个目录前缀重复 N 遍）。
        # 要看全路径：`.Str` / `.absolute`，都是对象上的一行代码。
        # 这里按类型名判断，REPL 显示层不必反向 use Platform 的实现细节。
        if $value.^name eq 'Rakuish::Platform::Path' {
            my $b = $value.?basename;
            return $b if $b.defined;
        }
        $value.gist;
    }

    # 副作用入口：REPL 用这个
    method show($value, Str $mode? --> Nil) {
        my Str $text = self.render($value, $mode);
        $!out.say($text) if $text.chars;
        Nil;
    }
}
