unit module Rakuish::Config;
use Rakuish::Platform;

# ── 全局配置（API v2 · v0.2 新栈为默认）──────────────────────────
# 所有开关集中在这里，业务代码禁止自己读 %*ENV 判断模式。
# 对应设计文档 §11.1「%config<parser> = 'legacy' | 'new'」。
#
# API v2 起默认走新栈（'new'）；`RAKUISH_PARSER=legacy`（或 'v1'）可回退旧栈，
# 旧栈代码整条保留、测试仍守着（见 t/22、35、36、39、40、42、47 文件头）。
our %config is export =
    parser     => 'new',        # 'new'（v2 默认）| 'legacy'（v1 回退）
    auto-glob  => False,        # §4.3 默认不自动 glob
    prompt     => '! ',
    quiet      => False,
    ;

sub env-switch(Str $key, Str $name) {
    my $v = %*ENV{$name};
    return unless $v.defined && $v.Str.chars;
    %config{$key} = $v.Str;
}

# ⚠ 不要在模块体里调用 env-switch：Raku 的模块体在**预编译时**执行一次，
#   结果被固化进 .precomp 缓存，之后改变环境变量再也不生效
#   （实测 RAKUISH_PARSER=new 永远读回 legacy）。
#   环境变量一律在读取点实时取值。

# 解析器/执行引擎模式：'legacy'（v1 旧栈）| 'new'（API v2 新栈，默认）
# 优先级：环境变量 RAKUISH_PARSER > 运行时 %config<parser> > 默认 'new'
our sub parser-mode(--> Str) is export {
    my $env = %*ENV<RAKUISH_PARSER>;
    my $raw = ($env.defined && $env.Str.chars) ?? $env.Str !! (%config<parser> // 'new').Str;
    my $v = $raw.lc;
    return 'new' if $v eq 'new' | 'v2' | 'v0.2';
    return 'legacy' if $v eq 'legacy' | 'v1' | 'v0.1';
    # 认不出来的值不静默吞：按默认栈走，但留一句 stderr 提示（只在真出事时可见）
    note "rakuish: 未知 RAKUISH_PARSER={$raw}，按 v2 新栈处理" unless %*ENV<RAKUISH_PARSER_QUIET>;
    'new';
}

our sub new-engine(--> Bool) is export { parser-mode() eq 'new' }

# ── 用户配置脚本（设计文档 §8.4）────────────────────────────────
# `~/.rakuish/config.raku` 是一份 Raku 脚本：跑一遍就算生效，
# 脚本里可以直接改 `%config<...>`（EVALFILE 在模块词法作用域里求值，
# 能看到这里的 `our %config`），也可以 `return {...}` 交一份 Hash 回来。
#
# 刻意做成**运行时调用**而不是模块体执行：模块体在预编译期就跑完了，
# 用户改配置脚本后不重启就永远读不到新值。

our sub user-config-path(--> IO::Path) is export {
    my $home = try { platform().home-dir };
    return ''.IO.add('.rakuish').add('config.raku') unless $home.defined;
    # home-dir 返回平台 Path 值对象，转成真 IO::Path 再拼路径
    $home.io.add('.rakuish').add('config.raku');
}

# 返回 True 表示真的加载了用户配置；文件不存在或脚本报错都返回 False（不阻塞启动）
our sub load-user-config(--> Bool) is export {
    my $path = user-config-path();
    return False unless $path.e && $path.f;

    # ⚠ 配置脚本里的顶层 `return {...}` 会"穿透"到调用者作用域（EVALFILE 在调用者
    #   词法环境里编译），所以必须套一层子例程接住这个 return，否则它会变成
    #   本函数的返回值，把 `--> Bool` 直接撞崩。
    my sub eval-file(Str $file) { EVALFILE($file) }

    my $ret = try { eval-file($path.Str) };
    if $! {
        note "rakuish: 用户配置 {$path} 加载失败：{$!.message}";
        $! = Nil;
        return False;
    }
    # 支持 `return {...}` 形态：脚本返回 Hash 就并进去
    if $ret.defined && $ret ~~ Associative {
        for $ret.keys { %config{$_} = $ret{$_} }
    }
    True;
}


# ══════════════════════════════════════════════════════════════════
# rc 配置（~/.rakuishrc）—— 0.27.2 从 Rakuish::Loop 迁入
# ══════════════════════════════════════════════════════════════════
#
# %RC 是**用户配置文件**的内容（color / replay / history / editor /
# shell-backend / auto-shell），与上面 %config（引擎开关）分工不同：
#   · %config —— 程序行为开关，代码里读；
#   · %RC     —— 用户偏好，`%config set` 写、启动时 load-rc() 读。
#
# 为什么放这里：它被 REPL 提示符、行编辑、JSONServer、shell 分发多处读，
# 谁都不该是它的"主人"。归到 Config 后依赖方向统一成 X -> Config，
# 不再出现"想读配置得先 use 整个 REPL"。

our %RC is export = rc-defaults();

our sub rc-defaults(--> Hash) is export {
    { 'color' => True, 'replay' => False, 'history' => q{}, 'auto-shell' => True,
      'editor' => q{}, 'shell-backend' => 'bash' }
}

our sub rc-path(--> IO) is export {
    my $env = %*ENV<RAKUISH_RC>;
    return $env.Str.IO if $env.defined and $env.Str.chars;
    $*HOME.Str.IO.add(chr(46) ~ q{rakuishrc})
}

# known-config-key 无参返回所有已知 key 列表，传 Str 返回 Bool 判定。
# 去掉返回类型声明避免 multi + our 的语法麻烦。
our sub known-config-key(Str $k?) is export {
    my @known = <color replay history auto-shell editor shell-backend>;
    if $k.defined {
        return so $k (elem) @known;
    }
    return @known;
}

# 写回 ~/.rakuishrc（简单的 KEY=VALUE 格式，# 行首注释跳过）
our sub rc-write(%rc --> Nil) is export {
    my $p = rc-path();
    my @lines;
    @lines.push('# Rakuish 配置文件 — 由 %config set --persist 自动写入');
    @lines.push('# 手工编辑也可，注意：只认下面列出的 KEY=VALUE 格式');
    for known-config-key() -> Str $k {
        my $v = %rc{$k} // q{};
        # 布尔值转小写字符串
        $v = $v.Str.lc if $v ~~ Bool;
        @lines.push($k ~ '=' ~ $v);
    }
    try {
        $p.spurt(@lines.join("\n") ~ "\n");
    }
    catch {
        my $err = ($_.defined ?? $_.Str !! q{}); out-line('rc 写回失败: ' ~ $err) if $err.chars;
    }
    Nil
}

# 认不出来就当「开」——rc 是用户自己写的，宁可宽松也别静默关掉功能。
our sub coerce-bool(Any $v --> Bool) is export {
    return Bool($v) if $v ~~ Bool;          # 已经是 Bool 直接用
    return Bool($v) if $v ~~ Int;            # 0/1 也能转
    my $t = ($v // q{}).Str.trim.lc;
    return True  if $t eq q{true}  or $t eq q{yes} or $t eq q{on}  or $t eq q{1};
    return False if $t eq q{false} or $t eq q{no}  or $t eq q{off} or $t eq q{0};
    True
}

# 去掉行尾注释，但认引号：'a#b' / "a#b" 里的 # 不是注释。
sub rc-strip-comment(Str $s --> Str) {
    my $q = q{};
    my @out;
    for $s.comb -> Str $c {
        if $q ne q{} {
            @out.push: $c;
            $q = q{} if $c eq $q;
            next;
        }
        if $c eq q{'} or $c eq q{"} { $q = $c; @out.push: $c; next }
        last if $c eq q{#};
        @out.push: $c;
    }
    @out.join
}

sub rc-unquote(Str $s --> Str) {
    my $t = $s.trim;
    return $t if $t.chars < 2;
    my $f = $t.substr(0, 1);
    return $t unless $f eq q{'} or $f eq q{"};
    return $t.substr(1, $t.chars - 2) if $t.substr($t.chars - 1, 1) eq $f;
    $t
}

# 配置名：首字符必须是字母或下划线，后面可以再带短横。
# 刻意逐字符判断而不用 /[\w-]/ 或 [A-Za-z]：字符类里的 '-' 与区间在两个
# 后端都不可靠（MoarVM 报未引用元字符，rakupp 静默失配）。
# 首字符单独拒绝数字，这样 `1bad = x` 才会被报成「配置名不合法」
# 而不是蛋的「未知配置项」。
sub is-config-key(Str $k --> Bool) {
    return False unless $k.chars;
    my $first = $k.substr(0, 1);
    return False unless $first ~~ /\w/ and $first !~~ /\d/;
    for $k.substr(1).comb -> Str $c {
        return False unless $c ~~ /\w/ or $c eq q{-};
    }
    True
}

# 一行拆成 key / value。**用 index 算，不用正则** —— rakupp 的正则引擎对
# 需要回溯的写法（如 /(\S+)\s*[=:]/）不保险，纯字符串运算两边行为一致。
sub rc-split(Str $line --> List) {
    my $eq = $line.index(q{=});
    my $co = $line.index(q{:});
    my $pos = -1;
    if $eq.defined and $co.defined { $pos = ($eq < $co ?? $eq !! $co) }
    elsif $eq.defined               { $pos = $eq }
    elsif $co.defined               { $pos = $co }
    return () if $pos < 1;
    my $key = $line.substr(0, $pos).trim;
    return () if $key eq q{};
    ($key, $line.substr($pos + 1).trim).List
}

# 解析 rc 文本 → Hash: settings / warns。纯函数：不读文件、不碰全局。
# 返回 Hash 而不是二元组：逗号表达式花帧时会把 `.List` 包裹的元素留成**嵌套
# List**（实测），解构出来的是 Pair 而不是字符串，很难查。Hash + 具名键无歧义。
our sub parse-rc(Str $text --> Hash) is export {
    # settings 用 **Hash**（key -> value 字符串）而不是「List of 二元组」
    #     —— 实测这两个后端 `for LIST-of-List -> $x` **只迭代一次**
    #     （$x 拿到整个 List；`.elems` 一样，`.list` 才对），于是下游拿到
    #     嵌套 List 并被字符串化成 "history ~/hist" 这种垃圾。
    #     扁平 Hash 完全绕开这个坑。同名 key 后写覆盖先写（符合直觉）。
    my %settings;
    my @warn;
    my $n = 0;
    for $text.lines -> $raw {
        $n++;
        my $line = rc-strip-comment($raw).trim;
        next if $line eq q{};
        my @kv = rc-split($line);
        unless @kv.elems >= 2 {
            @warn.push: "rc 第 {$n} 行看不懂：{$raw.trim}";
            next;
        }
        my ($key, $val) = @kv;
        unless is-config-key($key) {
            @warn.push: "rc 第 {$n} 行配置名不合法：{$key}";
            next;
        }
        unless known-config-key($key) {
            @warn.push: "rc 第 {$n} 行未知配置项：{$key}";
            next;
        }
        %settings{$key} = rc-unquote($val);
    }
    my %out;
    %out<settings> = %settings;
    %out<warns>   = @warn.List;
    %out
}

# 读 rc 并应用。返回警告列表而**不直接打印**：由调用方决定输出到哪个流，
# 这样单测不必去抓 stderr。
our sub load-rc(--> List) is export {
    %RC = rc-defaults();
    my $path = rc-path();
    return () unless $path.e;
    my $text = try { $path.slurp };
    if $! or not defined $text {
        return ("读不了配置文件：{$path}",);
    }
    my $h = parse-rc($text);
    my %set = $h<settings>;
    for %set.keys -> $k {
        my $v = %set{$k};
        if    $k eq q{color}   { %RC<color>   = coerce-bool($v) }
        elsif $k eq q{replay}  { %RC<replay>  = coerce-bool($v) }
        else                   { %RC<history> = $v }
    }
    $h<warns>.List
}

# 历史文件路径：rc 的 history 为空时回落 ~/.rakuish-history；支持 ~ 展开。
our sub rc-history-path(--> IO) is export {
    my $env = %*ENV<RAKUISH_HISTORY>;
    return $env.Str.IO if $env.defined and $env.Str.chars;
    my $h = (%RC<history> // q{}).Str;
    if $h.chars {
        return $*HOME.Str.IO                   if $h eq q{~};
        return ($*HOME.Str ~ $h.substr(1)).IO if $h.starts-with(q{~/});
        return $h.IO;
    }
    $*HOME.Str.IO.add(chr(46) ~ q{rakuish-history})
}
