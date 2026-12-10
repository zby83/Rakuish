unit module Rakuish::Feature;

# Rakuish::Feature —— 内建功能包（feature pack）的注册表与开关解析（1.21.0 / ADR-0086）。
#
# 设计边界：
#   · 这里只有**数据与纯函数**，不 require 任何功能模块，也不碰 Session / Shell；
#     `t/52` 要求 lib 下每个模块都能在没有可选依赖时裸加载。
#   · 真正的懒加载发生在使用方：REPL 的 `enable` 按 spec<module> 去 require，
#     可选依赖（DB::SQLite / Anolis / App::Rak …）仍只在方法体内 require。
#   · 启动时只读这张表 + 一次配置，不产生可感知开销。
#
# 开关来源与优先级（低 → 高）：
#   内置 default  <  配置 JSON 的 features 段  <  环境变量 RAKUISH_FEATURES
#   （命令行 --enable= / --disable= 由 CLI 折成 RAKUISH_FEATURES，所以 CLI 最高）
#
# 本地插件的开关（config set plugins on）保持原样，不并入本表。

my constant FEATURES = %(
    'chart' => %(
        summary  => 'chart 命令与图表后端',
        commands => ('chart',),
        module   => '',
        deps     => ('Text::Plot', 'Duckula'),
        default  => True,
        since    => '1.7.0',
    ),
    'debug-tui' => %(
        summary  => 'debug 的 Anolis 分屏界面',
        commands => (),
        module   => 'Rakuish::Debug::Frontend::Tui',
        deps     => ('Anolis',),
        default  => True,
        since    => '1.18.0',
    ),
    'grammar-debug' => %(
        summary  => 'grammar / regex 调试命令',
        commands => ('gprof', 'gdebug', 'rxdebug'),
        module   => '',
        deps     => ('Grammar::Profiler::Simple', 'Grammar::Debugger', 'Grammar::Tracer'),
        default  => True,
        since    => '1.17.0',
    ),
    'sync' => %(
        summary  => '本地优先同步命令',
        commands => ('sync',),
        module   => '',
        deps     => ('DB::SQLite',),
        default  => False,
        since    => '1.21.0',
    ),
    'seek' => %(
        summary  => '精确搜索：内容 / 文件名 / 扩展名 / 路径（rg / rak 可选加速）',
        commands => ('seek',),
        module   => '',
        # 没有任何必装依赖：内置引擎始终可用，PATH 上有 ripgrep 或装了 rak
        # 模块时自动加速（rg 优先，见 ADR-0090）。
        deps     => (),
        default  => True,
        since    => '1.24.0',
    ),
);

# 环境变量名：CLI 的 --enable= / --disable= 最终都折到这里。
our constant FEATURE-ENV is export = 'RAKUISH_FEATURES';

our sub feature-names(--> List) is export {
    FEATURES.keys.sort.List;
}

our sub feature-spec(Str $name --> Hash) is export {
    FEATURES{$name} // %();
}

our sub feature-defaults(--> Hash) is export {
    my %on;
    for FEATURES.keys -> $n { %on{$n} = FEATURES{$n}<default>.Bool }
    %on;
}

sub truthy($v --> Bool) {
    return $v.Bool if $v ~~ Bool;
    return False unless $v.defined;
    my Str $s = $v.Str.trim.lc;
    $s eq '1' || $s eq 'true' || $s eq 'on' || $s eq 'yes';
}

# 环境变量 / 命令行 token 串：逗号、空白或分号分隔；`-name` 关闭，其余开启。
our sub env-feature-tokens(Str $raw --> Hash) is export {
    my %h;
    for ($raw // '').split(/<[\s,;]>+/) -> $tok {
        my Str $t = $tok.trim;
        next unless $t.chars;
        my Bool $on = True;
        if $t.starts-with('+') { $t = $t.substr(1) }
        elsif $t.starts-with('-') { $t = $t.substr(1); $on = False }
        next unless $t.chars;
        %h{$t} = $on;
    }
    %h;
}

# 只消费**前导**功能选项，其余原样返回（CLI.run 仍按首参分流）。
#   --features            列出并退出
#   --enable=a,b          启用
#   --disable=c           禁用
our sub feature-flag-argv(@args --> Hash) is export {
    my @rest = @args.List;
    my @enable;
    my @disable;
    my Bool $show = False;
    while @rest.elems {
        my Str $a = @rest[0].Str;
        if $a eq '--features' {
            $show = True;
            @rest.shift;
            next;
        }
        if $a ~~ /^ '--enable=' (.+) $/ {
            @enable.append: $0.Str.split(/<[\s,]>+/).grep(*.chars);
            @rest.shift;
            next;
        }
        if $a ~~ /^ '--disable=' (.+) $/ {
            @disable.append: $0.Str.split(/<[\s,]>+/).grep(*.chars);
            @rest.shift;
            next;
        }
        last;
    }
    %(
        rest    => @rest.List,
        enable  => @enable.List,
        disable => @disable.List,
        show    => $show,
    );
}

# 把解析出的 flag 折成 RAKUISH_FEATURES 的 token 串（供 CLI 追加到已有环境变量）。
our sub flag-env-tokens(%flags --> Str) is export {
    my @t;
    @t.append: %flags<enable>.List.map(*.Str);
    @t.append: %flags<disable>.List.map({ '-' ~ .Str });
    @t.join(',');
}

# 合并默认值、配置 features 段与环境变量；未知名字按调用方决定是否报错。
our sub resolve-features(%config, Str :$env = '', --> Hash) is export {
    my %on = feature-defaults();

    my $cfg = %config<features>;
    if $cfg ~~ Hash {
        for $cfg.keys -> $k {
            next unless %on{$k}:exists;
            %on{$k} = truthy($cfg{$k});
        }
    }

    my %e = env-feature-tokens($env);
    for %e.keys -> $k {
        next unless %on{$k}:exists;
        %on{$k} = %e{$k};
    }
    %on;
}

# CLI `--features` 与 REPL `features` 共用的一份人读报告。
our sub feature-report(--> Str) is export {
    my %state = resolve-features(%());
    my @lines;
    @lines.push: '功能包（on / off；* = 与默认值不同）';
    for feature-names() -> $n {
        my %spec = feature-spec($n);
        my Bool $now = %state{$n} // %spec<default>.Bool;
        my Bool $def = %spec<default>.Bool;
        my Str $mark = $now == $def ?? ' ' !! '*';
        my Str $deps = (%spec<deps> // ()).List.elems
            ?? '（需要: ' ~ (%spec<deps>).List.join(', ') ~ '）' !! '';
        @lines.push: "  {($now ?? 'on ' !! 'off')} {($n ~ $mark).fmt('%-16s')} {%spec<summary>}{$deps}";
    }
    @lines.join("\n");
}
