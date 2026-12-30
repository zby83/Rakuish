unit module Rakuish::Entry;

use Rakuish::Roots;

# Rakuish 入口调度（1.36.0）：bin/rakuish 只保留 lib 路径与一次调用，本模块走
# Rakudo 预编译缓存。Windows 上脚本每次启动都要重新编译；把 95 行分支搬进
# 模块后，--version / -e / 脚本 / 交互 REPL 的固定启动成本都降一大截。
# 各模式仍按需 require，不改变原有懒加载边界。

# 1.57.0 / ADR-0111：布局感知的根（源码树 / dev Installation site 都正确）。
sub project-root(--> IO::Path) { Rakuish::Roots::project-root($?FILE, 3) }

sub entry-version(Str $fallback --> Str) {
    my $f = project-root().add('META6.json');
    if $f.e {
        my $t = try { $f.slurp };
        if $t.defined && $t ~~ /'"version"' \s* ':' \s* '"' (<-["]>+) '"'/ {
            return $0.Str;
        }
    }
    $fallback;
}

our sub main(@args, Str :$fallback-version = '1.57.0' --> Any) is export {
    # `--version` 只读 META6.json，不必加载 CLI（0.106.1：1.2s → ~0.3s）。
    if @args.elems && (@args[0] eq '--version' || @args[0] eq '-V') {
        say 'rakuish ' ~ entry-version($fallback-version);
        return 0;
    }

    # 1.21.0：`--features` 只读功能注册表，和 --version 一样走快路径。
    if @args.elems && @args[0] eq '--features' {
        require Rakuish::Feature;
        say Rakuish::Feature::feature-report();
        return 0;
    }

    # 1.30.0：MCP stdio 服务器在 require CLI 之前分流 —— 与脚本模式同样的理由，
    # REPL / -e 不必装载 MCP 模块；stdio 上不能有任何多余的打印。
    # 1.49.0 / ADR-0104：把剩余参数交给 serve() 解析 --timeout（看门狗）。
    if @args.elems && @args[0] eq 'mcp' {
        require Rakuish::MCP;
        return Rakuish::MCP::serve(@args.skip(1).List);
    }

    # 1.36.0：`rakuish doc [主题]` 命令行手册（perldoc 风格）——在脚本分流之前拦截，
    # 否则 `doc` 会被当成一个名为 doc 的脚本路径。只加载 Rakuish::Doc。
    if @args.elems && @args[0] eq 'doc' {
        require Rakuish::Doc;
        return Rakuish::Doc::run-doc(@args.skip(1).List);
    }

    # 1.37.0：常驻后端引擎池。`rakuish backend serve ...` 起 broker；
    # 客户端用 `rakuish --backend` / RAKUISH_BACKEND=1 走池。
    if @args.elems && @args[0] eq 'backend' {
        require Rakuish::Backend;
        return Rakuish::Backend::dispatch(@args.skip(1).List);
    }

    # 1.3.0：脚本模式在 require CLI **之前**分流。普通脚本不需要 Session /
    # Kernel / 前端，也不需要当 REPL 格执行 —— 直接交给
    # `raku -I<lib> -M Rakuish::DSL::Script 脚本`，`use v6` / `=finish` / MAIN 分派 /
    # exit 与退出码都保持 Rakudo mainline 语义。
    #   rakuish run <脚本> [参数...]
    #   rakuish -r  <脚本> [参数...]   （-r 是 run 的别名）
    #   rakuish <脚本> [参数...]
    if @args.elems {
        my Bool $explicit-run = @args[0] eq 'run' || @args[0] eq '-r';
        my @rest = $explicit-run ?? @args.skip(1).List !! @args;
        my Bool $script = @rest.elems > 0 && !@rest[0].starts-with('-');
        if $explicit-run || $script {
            require Rakuish::Script;
            unless @rest.elems {
                $*ERR.say: 'rakuish: run 需要一个脚本路径（用法: rakuish run <脚本> [参数...]）';
                return 2;
            }
            if @rest[0].starts-with('-') {
                $*ERR.say: 'rakuish: run 的用法是 rakuish run <脚本> [参数...]';
                return 2;
            }
            my Str $file = @rest[0];
            my ($ok, Str $msg) = Rakuish::Script::precheck($file);
            unless $ok {
                $*ERR.say: "rakuish: {$msg}";
                return 2;
            }
            return Rakuish::Script::exec-inherit($file, |@rest.skip(1));
        }
    }

    # 1.35.0 / M6 Tier 1：简单 `-e '<表达式>'` 走只加载 3 个本地模块的快路径；
    # 非简单/交互/需要回退的情形 run-e 返回 Nil，落到下面完整 CLI 路径。
    if @args.elems >= 2 && @args[0] eq '-e' {
        require Rakuish::Tier1;
        my $tier1-rc = Rakuish::Tier1::run-e(@args[1].Str);
        return $tier1-rc.Int if $tier1-rc.defined;
    }

    require Rakuish::CLI;
    Rakuish::CLI::run();
    0;
}
