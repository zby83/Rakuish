unit module Rakuish::REPL::Chrome;

# Rakuish::REPL::Chrome —— REPL 的展示层（banner / prompt / 时间 / 耗时）
#
# 这里只有**纯展示逻辑**：拼字符串、判断颜色能力、缩短路径、格式化耗时。
# 不求值、不注册命令、不解析输入，也不绕过 Sys 读写文件（git 分支查询用
# 传入的 Sys 实例）。因此它可以在非 TTY 的测试里被直接断言。
#
# 风格约定（2026-12-11 产品确认改大字，替换原来的 `  Rakuish` 极简字标）：
#   · 字标是 figlet standard 渲染的 `Raku is Shell` 字符画（BOLD-CYAN），
#     下接版本小字 / 细分割线 / 副标题 / meta 行；不再用拼字小标；
#   · 颜色只在 TTY 且未设置 NO_COLOR 时出现，管道/脚本一律纯文本；
#   · `%` 是 Raku 哈希，这里没有任何 magic 分流。

use Rakuish::Sys;

my constant RESET     = "\e[0m";
my constant BOLD-CYAN = "\e[1m\e[36m";
my constant DIM       = "\e[2m";
my constant GRAY      = "\e[90m";
my constant RED       = "\e[31m";
my constant GREEN     = "\e[32m";
my constant YELLOW    = "\e[33m";

my %BRANCH-CACHE;

# 0.74.0 / ADR-0011：结果渲染与输入行高亮共用的一张色表。
# 导出的是色表而不是我的私有常量，让「哪种东西该是什么颜色」只有一份定义；
# 渲染层只做 `paint($s, %CLR<dir>, $color)`，不自己拼转义序列。
our constant %CLR is export =
    reset    => RESET,
    dim      => DIM,
    gray     => GRAY,
    red      => RED,
    green    => GREEN,
    yellow   => YELLOW,
    blue     => "\e[34m",
    cyan     => "\e[36m",
    'b-cyan'  => BOLD-CYAN,
    'b-blue'  => "\e[1m\e[34m",
    'b-green' => "\e[1m\e[32m";

# ── 主题色板（1.46.0 / ADR-0101 / P3-②）：`config set theme <name>` 真生效 ──
# 每张色板都提供与 %CLR 完全相同的 11 个角色键，调用方只做角色查表，不自行拼
# 颜色转义序列。%CLR 保留为 default 主题的原始常量（历史测试直接引用 %CLR）。
# default 色板直接取自 %CLR，保证未配置 theme 时所有输出逐字节与旧版一致。
#   · default：默认深底配色（与历史逐字节一致）；
#   · light  ：浅/白底终端配色（深青、暗琥珀代替白底看不清的亮青与纯黄）；
#   · bright ：深底高对比配色（aixterm 90–97 亮色系，灰字也提为亮白）；
#   · mono   ：无彩色单色系（只用粗体/暗/下划线/反色属性，不含任何 SGR 颜色码）。
my constant @THEME-NAMES = <default light bright mono>;
my constant %THEMES =
    default => %( %CLR ),
    light   => %(
        reset    => RESET,
        dim      => "\e[2m",
        gray     => "\e[90m",
        red      => "\e[31m",
        green    => "\e[32m",
        yellow   => "\e[38;5;130m",
        blue     => "\e[34m",
        cyan     => "\e[38;5;30m",
        'b-cyan'  => "\e[1m\e[38;5;24m",
        'b-blue'  => "\e[1m\e[34m",
        'b-green' => "\e[1m\e[32m",
    ),
    bright  => %(
        reset    => RESET,
        dim      => "\e[2m",
        gray     => "\e[97m",
        red      => "\e[91m",
        green    => "\e[92m",
        yellow   => "\e[93m",
        blue     => "\e[94m",
        cyan     => "\e[96m",
        'b-cyan'  => "\e[1m\e[96m",
        'b-blue'  => "\e[1m\e[94m",
        'b-green' => "\e[1m\e[92m",
    ),
    mono    => %(
        reset    => RESET,
        dim      => "\e[2m",
        gray     => "\e[2m",
        red      => "\e[1m",
        green    => "\e[4m",
        yellow   => "\e[7m",
        blue     => "\e[1m",
        cyan     => "\e[4m",
        'b-cyan'  => "\e[1m",
        'b-blue'  => "\e[1m",
        'b-green' => "\e[1m",
    );

# 活动色板只指向不可变 Map 引用，切换时换引用（不逐格拷贝 11 键色表）。
my $ACTIVE      = %THEMES<default>;
my $ACTIVE-NAME = 'default';

our sub theme-names(--> List) is export { @THEME-NAMES.List }

# 设置当前主题：返回是否命中内置主题。未识别名字回退 default 并返回 False，
# 保证 `config set theme typo` 不会留下半套颜色或抛异常打断提示符绘制。
our sub apply-theme(Str $name --> Bool) is export {
    my Str $k = $name.lc.trim;
    if %THEMES{$k}:exists {
        $ACTIVE = %THEMES{$k};
        $ACTIVE-NAME = $k;
        return True;
    }
    $ACTIVE = %THEMES<default>;
    $ACTIVE-NAME = 'default';
    False
}

our sub current-theme(--> Str) is export { $ACTIVE-NAME }

# 当前活动色板（O(1) 返回不可变 Map 引用）。调用方写法：my $p = active-clr(); $p<gray>
our sub active-clr(--> Map) is export { $ACTIVE }

our sub paint(Str $s, $code, Bool $color --> Str) is export {
    # $code 允许是 Any：渲染层常从色表按条件取值，取不到就该原样输出，
    # 而不是在这里抛类型错误（那会把「不着色」变成「渲染崩掉」）。
    my Str $c = $code.defined ?? $code.Str !! '';
    $color && $c.chars ?? $c ~ $s ~ RESET !! $s
}

# 路径按类型取色（0.74.0 / ADR-0011）。顺序必须是 链接 → 目录 → 可执行：
# 目录通常也带执行位，先判可执行会把目录染成绿色。不存在的路径（glob 之后
# 被删）退化为无色，不抛异常 —— 列个目录不该因为一个失效条目而失败。
# 0.77.0：`.x` 在本版 Rakudo 的 Win32 上会抛
# 「rindex search target requires a concrete string, but got null」，
# 而原来写的是 `try { $p.x }` —— 异常被吞成「不是可执行」。后果是
# **Windows 上从来没有把 exe 标绿过**，而且没人看得出来（颜色缺失不报错）。
# 现在分两路：POSIX 看执行位，Windows 看扩展名（NTFS 没有对应的执行位语义，
# Rakudo 给的 mode 是合成的 666）。
# ⚠ `IO::Path` 的 `.l` / `.d` / `.x` 在路径不存在时返回的是 **Failure**（不抛异常）。
#   两个写法都试过、都不行：
#     · `try { $p.l }` —— Failure 是 defined 的，`// False` 不触发；
#     · `try { $p.l.so }` —— 链式调用里 Failure 是**临时值**，`.so` 抛异常被
#       try 接住后，这个临时值仍未被标记 handled，GC 时在 DESTROY 吐
#       "unhandled Failure detected in DESTROY"（0.79.0 的 zef 日志实测；
#       循环 2000 次能稳定复现约 7900 条，单次调用却看不到 —— 纯 GC 时机）。
#   可靠做法：先把返回值落到**标量**，判 `~~ Failure` 后显式调 `.defined`
#   （文档推荐的 mark-handled 方法之一，且不会抛），再返回。`t/33` 用压力
#   循环 + 重定向 `$*ERR` 守住这条，不再靠「本地跑没看到」当验收。
my sub stat-bool(IO::Path $p, Str $which --> Bool) {
    my $v = $which eq 'l' ?? $p.l
          !! $which eq 'd' ?? $p.d
          !!                $p.x;
    if $v ~~ Failure {
        $v.defined;
        return False;
    }
    so $v;
}

my constant WIN-EXEC-EXT = <exe bat cmd com ps1 msi>;

our sub is-executable(IO::Path $p --> Bool) is export {
    if $*DISTRO.is-win {
        my Str $ext = $p.extension.lc;
        # 写成 `$ext.chars && ...` 会在 chars 为 0 时返回 Int 0（`&&` 返回左值），
        # 与 `--> Bool` 冲突；先化成 Bool。
        return $ext.chars > 0 && WIN-EXEC-EXT.first({ $_ eq $ext }).defined;
    }
    stat-bool($p, 'x');
}

our sub path-color(IO::Path $p --> Str) is export {
    my $pal = active-clr();
    return $pal<cyan>    if stat-bool($p, 'l');
    return $pal{'b-blue'}  if stat-bool($p, 'd');
    return $pal{'b-green'} if is-executable($p);
    '';
}

# 颜色能力：NO_COLOR 强制关，FORCE_COLOR 非 0 强制开，否则看 TTY + 偏好。
# $tty 由入口传入（$*IN.t / $*OUT.t 在嵌入式宿主里可能不可靠）。
our sub color-mode(Str $pref = 'auto', Bool :$tty = False --> Bool) is export {
    return False if (%*ENV<NO_COLOR> // '').Str.chars;
    my Str $fc = (%*ENV<FORCE_COLOR> // '').Str;
    return True if $fc.chars && $fc ne '0';
    return False unless $tty;
    return True  if $pref.lc eq 'on'    || $pref.lc eq 'always';
    return False if $pref.lc eq 'off'   || $pref.lc eq 'never';
    True                                  # auto：TTY 即开
}

our sub stamp(--> Str) is export {
    DateTime.now.Str.substr(0, 19).subst('T', ' ')
}

our sub clock(--> Str) is export {
    DateTime.now.Str.substr(11, 8)
}

# 家目录缩成 ~，长路径只保留尾部三段，避免 prompt 吃掉半行。
our sub shorten-path(Str $p --> Str) is export {
    return $p if $p eq '';
    my Str $s = $p.subst(:g, '\\', '/');
    my Str $home = (try { $*HOME.Str }) // '';
    if $home.chars {
        my Str $h = $home.subst(:g, '\\', '/');
        $s = '~' ~ $s.substr($h.chars) if $s eq $h || $s.starts-with($h ~ '/');
    }
    my @segs = $s.split('/').grep({ .chars });
    return $s if @segs.elems <= 3;
    my Str $tail = @segs.tail(3).join('/');
    $s.starts-with('~/') ?? '~/.../' ~ $tail !! '/.../' ~ $tail
}

# 接受 Duration 或数值秒；不做四舍五入到 0（亚毫秒给 `<1ms`）。
our sub format-elapsed($d --> Str) is export {
    my $s = (try { $d.Num }) // 0e0;
    return '<1ms'                    if $s < 0.001;
    return sprintf('%.1fms', $s * 1000) if $s < 1;
    return sprintf('%.2fs', $s)        if $s < 60;
    sprintf('%.1fm', $s / 60)
}

# git 分支：只读 .git/HEAD，不启动进程、不拼 shell 命令；文件访问一律走 Sys。
# 结果按 cwd 缓存，默认最多向上找 12 层。
our sub git-branch(Rakuish::Sys $sys, IO::Path $cwd --> Str) is export {
    my Str $key = $cwd.Str;
    return %BRANCH-CACHE{$key} if %BRANCH-CACHE{$key}:exists;
    my Str $found = '';
    my $dir = $cwd;
    for ^12 {
        my $git = $dir.add('.git');
        if (try { $sys.stat($git).is-dir }) {
            my $head = try { $sys.read($git.add('HEAD').Str) };
            if $head.defined && $head.chars {
                my Str $line = $head.lines[0] // '';
                $found = $line.starts-with('ref: refs/heads/')
                    ?? $line.substr(16).trim
                    !! '(detached)';
                $found = '(detached)' if $found eq 'HEAD';
            }
            last;
        }
        my $up = $dir.parent;
        last if $up.Str eq $dir.Str;
        $dir = $up;
    }
    %BRANCH-CACHE{$key} = $found;
    $found
}

our sub forget-branch-cache(--> Nil) is export {
    %BRANCH-CACHE = Hash.new;
    Nil
}

our sub banner-text(Str :$version!, Str :$cwd = '', Str :$editor = '',
                    Str :$mode = '', Str :$plugins = '',
                    Bool :$color = False --> Str) is export {
    my Str $raku = (try { $*RAKU.version.Str }) // '';
    my Str $vm   = (try { $*VM.config<name> })  // (try { $*VM.name }) // 'MoarVM';
    my $pal = active-clr();
    my @lines;

    # 1.29.1：figlet standard 渲染的 `Raku is Shell` 字符画（pyfiglet 1.0.4
    # 输出，行末对齐；反斜杠/反引号/单引号全部按字面转义）。
    my @art = (
        ' ____       _            _       ____  _          _ _ ',
        '|  _ \\ __ _| | ___   _  (_)___  / ___|| |__   ___| | |',
        '| |_) / _` | |/ / | | | | / __| \\___ \\| \'_ \\ / _ \\ | |',
        '|  _ < (_| |   <| |_| | | \\__ \\  ___) | | | |  __/ | |',
        '|_| \\_\\__,_|_|\\_\\\\__,_| |_|___/ |____/|_| |_|\\___|_|_|',
    );
    for @art -> $l {
        @lines.push(paint('  ' ~ $l, $pal{'b-cyan'}, $color));
    }
    @lines.push(paint('  v' ~ $version, $pal<gray>, $color));
    @lines.push(paint('  ────────────────────────────────────────────────────────',
                      $pal<dim>, $color));
    @lines.push(paint('  Raku 原生命令与数据环境 · 输入即 Raku · ! 外部命令 · help() 帮助',
                      $pal<gray>, $color));
    my @meta = stamp();
    @meta.push('Raku ' ~ $raku) if $raku.chars;
    @meta.push(~$vm);
    @meta.push(shorten-path($cwd)) if $cwd.chars;
    @meta.push('行编辑 ' ~ $editor) if $editor.chars;
    @meta.push('编辑模式 ' ~ $mode) if $mode.chars && $mode.lc ne 'emacs';
    @meta.push('插件 ' ~ $plugins) if $plugins.chars && $plugins ne '0';
    @lines.push(paint('  ' ~ @meta.join('  ·  '), $pal<gray>, $color));
    @lines.join("\n") ~ "\n"
}

# 单行 prompt：时间 · cwd · git 分支 · 格号 · 状态/耗时 · 箭头。
# 状态与耗时来自入口记录的上格结果，Chrome 自己不持有会话状态。
our sub prompt-text(Str :$cwd!, Int :$index = 0, :$elapsed,
                    Bool :$ok = True, Int :$code = 0,
                    Str :$branch = '', Bool :$color = False,
                    Bool :$clock = True, Bool :$timing = True,
                    Bool :$continuing = False, Str :$style = 'full',
                    Str :$mode = '',
                    --> Str) is export {
    my Bool $use-color = $color && $style.lc ne 'plain';
    my Bool $compact   = $style.lc eq 'compact';
    my $pal = active-clr();
    return paint('  ··· ', $pal<dim>, $use-color) if $continuing;

    my @parts;
    @parts.push(paint(clock(), $pal<gray>, $use-color)) if $clock && !$compact;
    @parts.push(paint(shorten-path($cwd), $pal{'b-cyan'}, $use-color));
    @parts.push(paint('git:' ~ $branch, $pal<green>, $use-color))
        if $branch.chars && !$compact;
    @parts.push(paint("[{$index}]", $pal<gray>, $use-color))
        if $index > 0 && !$compact;
    @parts.push(paint("[exit={$code}]", $pal<red>, $use-color))
        if !$ok && $code != 0 && !$compact;
    @parts.push(paint(format-elapsed($elapsed),
                      (!$ok ?? $pal<red> !! $pal<yellow>), $use-color))
        if $timing && $elapsed.defined && !$compact;
    @parts.push(paint($mode, $pal<green>, $use-color))
        if $mode.chars && !$compact;

    my Str $arrow = $use-color ?? paint('❯ ', $pal{'b-cyan'}, True) !! '> ';
    @parts.join('  ') ~ '  ' ~ $arrow
}
