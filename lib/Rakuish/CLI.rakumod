unit module Rakuish::CLI;

# Rakuish 命令行入口的实现（0.106.1）。bin/rakuish 只负责加 lib 路径、
# require 本模块并调用 run()，这样入口脚本保持极小、本模块走 Rakudo
# 预编译缓存；`--version` / `-e` 不再为每次启动重编译 700 行入口。
# 各模式的模块仍在分支里 require，见 run()。
#
# 注意：模块内部的 `Rakuish::...` 是相对当前包解析的；只有在编译期
# `use` 过对应模块，全名才等于全局名。这里把入口会用到的模块统一 use
# 一次（模块本身走预编译缓存），否则运行期 require 后再写全名会变成
# `Rakuish::CLI::Rakuish::...`（实测）。
use Rakuish::Result;
use Rakuish::Audit;
use Rakuish::Roots;
# 1.35.0 / Phase 3：Feature 改按需 —— 只有行首参数是 --features/--enable=/--disable=
# 时才 require（feature-flag-argv 只消费行首这些；其余调用原样返回）。`-e` 不再加载它。
use Rakuish::Startup;
# 1.55.1（修订 ADR-0106）：LiveMarks 的 get-cont 闭包用全限定名调 continuation-source()，
# 按本文件第 8–11 行铁律必须编译期 use，否则解析成 CLI 包内未加载桩，闭包每轮
# 抛异常被 LiveMarks 的 try 吞掉 → 异步 marks 从未算成、同步兜底又被关（t/59 标红丢失）。
use Rakuish::REPL::Continuation;

# 1.31.6：转发 stub —— 编译期符号可见，真正加载靠函数内 require。
# Raku 的 require 不提供编译期符号解析，这些未限定调用点需要顶层声明；
# 直接 use 会在启动时全量加载 Chrome / Kernel::Factory，stub 把加载推迟到
# 首次调用（run() 的 -e 分支与 REPL 主循环各自 require 对应模块）。
# 注意用静态限定名（Rakuish::REPL::Chrome::color-mode）而不是 ::('...')：前者
# 未加载时可编译、require 后按全名解析；后者的字符串查表拿不到导出符号。
# 1.35.0 / Phase 2：Keymap 同样改 stub 转发 —— REPL 主循环在 474 行已
# require 它；-e / --version 不再为 Terminal::LineEditor + Highlight + Complete
# + UnicodeInput 整条交互子图买单（实测 use Keymap 单项 ~0.42s）。
# 1.36.0：Sys::Term 也要 NativeCall（Windows 上 syscall 绑定加载约 0.1s）。
# 不再顶层 use —— 只有 -e / REPL 分支动态 require；--help 等路径不必付这笔成本。
sub stdout-is-console(--> Bool) { Rakuish::Sys::Term::stdout-is-console() }
sub term-size(--> Hash)        { Rakuish::Sys::Term::term-size() }

sub color-mode(**@a, *%o) { Rakuish::REPL::Chrome::color-mode(|@a, |%o) }
sub banner-text(**@a, *%o) { Rakuish::REPL::Chrome::banner-text(|@a, |%o) }
sub git-branch(**@a, *%o)  { Rakuish::REPL::Chrome::git-branch(|@a, |%o) }
sub prompt-text(**@a, *%o) { Rakuish::REPL::Chrome::prompt-text(|@a, |%o) }
sub apply-theme(**@a, *%o) { Rakuish::REPL::Chrome::apply-theme(|@a, |%o) }
sub active-clr()           { Rakuish::REPL::Chrome::active-clr() }
sub make-cli(**@a, *%o)    { Rakuish::REPL::Keymap::make-cli(|@a, |%o) }
sub history-hint(--> List) { Rakuish::REPL::Keymap::history-hint() }
sub set-highlight(**@a, *%o) { Rakuish::REPL::Keymap::set-highlight(|@a, |%o) }
sub vi-state(**@a, *%o)    { Rakuish::REPL::Keymap::vi-state(|@a, |%o) }
sub make-kernel(
    $sess,
    $audit,
) { Rakuish::Kernel::Factory::make-kernel($sess, $audit) }
sub make-request(Str $src, Str :$origin = 'human', Str :$kind = 'source') {
    Rakuish::Kernel::Factory::make-request($src, :$origin, :$kind)
}


# 0.106.1：入口按模式**懒加载**。原来这些 `use` 在编译期就会把行编辑器、
# 补全、分页、引擎客户端全部装进来 —— `rakuish --version` 也要 1.2s，
# `-e '1+1'` 1.35s，而真正求值只占几十毫秒。现在只有交互式 REPL 才
# require 前端模块；`-e` / 脚本 / `--version` 各取所需。
# 注意：这里不能写 `use`（编译期），必须是方法/分支里的 `require`。

# 0.98.2：退出后的残留线程消解（linger guard，POSIX-only）。
#
# 现象：退出调用完成后，行编辑器的输入解析线程偶发卡在 9p 文件 RPC
# （WSL /mnt/c 检出）里，进程最后一步「变 zombie」迟迟完不成 —— 外部
# waitpid 不返回，t/30 契约 5（干净退出 rc=0）因此挂住。逐帧插桩证明
# 所有收尾（END 块、history 落盘、VM teardown）都已完成、退出码也已按
# exit(N) 记账；只是残留线程咽不下最后一口气。外部 kill -9 实测 0.1s
# 收割，且 waitpid 报告的仍是 exit(N) 的退出码（不是信号码）—— 因为
# do_exit 记账在前。对输入时序极敏感（换一个轮询写法就能翻转）。
#
# 处置：退出前起一个看门狗子进程，0.5s 后核验「我是否还是它的父进程」：
# 不是 → 进程已正常回收，什么都不做；是 → kill -9 消解残留线程。
# 正常路径只多一次 sh spawn（毫秒级），退出码语义不变；Windows 无此现象。
# 详见 docs/PROBE-2026-11-17-exit-teardown-9p.md。
sub arm-linger-guard(--> Nil) {
    return if $*DISTRO.is-win;
    my Str $script = q:to/SH/;
        trap '' HUP
        PP=$PPID
        sleep 0.5
        CUR=$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')
        [ "$CUR" = "$PP" ] && kill -9 $PP 2>/dev/null
        exit 0
        SH
    try {
        my $wd = Proc::Async.new('sh', '-c', $script);
        $wd.stdout.tap(-> | {});
        $wd.stderr.tap(-> | {});
        $wd.start;
        True;
    };
    Nil
}

my constant FALLBACK_VERSION = '1.58.1';   # 与 META6.json 同步（t/51 守护）

# 0.80.0：**默认开启**的统一审计。落盘路径按
#   RAKUISH_AUDIT 环境变量 → $*HOME/.rakuish/audit.jsonl → 纯内存（都不可用时）
# 取；RAKUISH_NO_AUDIT 可整体关闭。落盘失败只退化为内存，绝不弄崩 REPL。
# 懒初始化：--help / --version 不该为了打印说明就去建目录。
my $audit;
sub default-audit() {
    require ::("Rakuish")::Audit;
    my Str $p = (%*ENV<RAKUISH_AUDIT> // '').Str;
    unless $p.chars {
        my $home = try { $*HOME };
        if $home.defined {
            my $d = $home.add('.rakuish');
            try { $d.mkdir unless $d.e };
            $p = $d.add('audit.jsonl').Str;
        }
    }
    ::("Rakuish")::Audit.new(:path($p), :default-origin<human>,
        :enabled(!(%*ENV<RAKUISH_NO_AUDIT> // '').Str.chars));
}
sub shared-audit() { $audit //= default-audit() }

# 注意：不要用 $?FILE.IO.dirname —— 它在 Windows 上返回 Str 且**丢掉盘符**
# （C:/Users/... → /Users/...），从其它盘调用时会指到错误位置。
sub project-root(--> IO::Path) { Rakuish::Roots::project-root($?FILE, 3) }

sub meta-version(--> Str) {
    my $f = project-root().add('META6.json');
    if $f.e {
        my $t = try { $f.slurp };
        if $t.defined && $t ~~ /'"version"' \s* ':' \s* '"' (<-["]>+) '"'/ {
            return $0.Str;
        }
    }
    my $v = try { $?DISTRIBUTION.meta<version> };
    return $v.Str if $v.defined && $v.Str.chars;
    FALLBACK_VERSION;
}

# 0.90.0 / ADR-0025：启动文件路径。只对交互式 REPL 生效 —— `-e` / 脚本
# 必须保持可重复，不能被用户 HOME 里的 rc 影响。
sub rc-path(--> Str) {
    return '' if (%*ENV<RAKUISH_NO_RC> // '').Str.chars;
    my Str $p = (%*ENV<RAKUISH_RC> // '').Str;
    unless $p.chars {
        my $home = try { $*HOME };
        # 不用 `~/.rakuishrc`：v2 曾把 KEY=VALUE 配置写在那里
        # （color=true / auto-shell=true …），v3 把同一路径当 Raku 源码执行
        # 会在每个会话开头刷一屏「Undeclared routine」。改到自己的目录下，
        # 旧文件原样保留；想继续用它就显式 RAKUISH_RC=~/.rakuishrc（并改成 Raku）。
        $p = $home.add('.rakuish').add('rc.raku').Str if $home.defined;
    }
    # 相对路径按**父进程**的启动目录解析：引擎 cwd 是它自己的进程目录，
    # 而 rc 的「相对」不应该随钩子里的 cd 漂移。
    $p = $p.IO.absolute.Str if $p.chars;
    $p;
}

sub help-text(--> Str) {
    q:to/END/;
    Rakuish · Raku 原生命令与脚本环境（API v3）

    五分钟上手（下面才是参考手册，用到再查）
      rakuish                 进 REPL；Ctrl-D 或 exit 退出
      1 + 1                   普通 Raku 表达式就是命令；值存进 Out[n]，_ 是上一个值
      ! git status            开头一个 ! = 外部命令（参数原样传，不是 bash 语法）
      ls / cd / pwd           Raku 实现的短命令；Tab 补全文件名、命令、变量、方法
      open-data 'a.csv'       读 CSV / Parquet / Arrow / SQL 得到 Table；
                              $t.sql('select * from t') 走 DuckDB，$t.where(...) 是甜头
      who / history           本会话声明了哪些名字 / 之前敲过什么
      tb / errors             上一次异常的回溯 / 本会话的错误清单
      store / cells           跨会话变量库 / 本会话每一格的记录（--text 可重放）
      rakuish run foo.raku    跑脚本：独立编译单元，预加载 DSL，参数原样进 @*ARGS

    用法
      rakuish                       启动 REPL
      rakuish -e '1 + 1'            求值一段 Raku 后退出
      rakuish run foo.raku [args...] 跑 Raku 脚本（已预加载 DSL；use v6 / =finish / MAIN 都可用）
      rakuish -r foo.raku [args...] 同上（-r 是 run 的别名）
      rakuish foo.raku [args...]    同上（run / -r 可省略）
      rakuish doc [主题]            命令行手册：DSL API / 命令 / 模块 / 类型
                                    （rakuish doc dsl | rakuish doc <名字> | rakuish doc --help）
      rakuish --backend             使用常驻后端引擎池（= RAKUISH_BACKEND=1；首次自动拉起 daemon）
      rakuish backend serve [--pool=2] [--session-ttl=300] [--max-sticky=16]
    rakuish backend stats [--json] [--runtime=FILE]
                                    手动启动/管理常驻后端 broker（loopback TCP 租约池）
      rakuish --features            列出功能包与开关状态
      rakuish --enable=a,b          启动时启用功能包（可重复；REPL 里也能 enable a）
      rakuish --disable=c           启动时禁用功能包（REPL 里也能 disable c）
      rakuish --help / --version    本说明 / 版本号

    输入（只有两类）
      ! git status             argv 分词 → sys.exec（$ * && 原样当参数）
      ! a | b                  顶层、引号外的 | 是管道（0.143 / ADR-0056）
      ! cmd > f / >> f         顶层、引号外的重定向（0.162）；另有 < 2> 2>> 2>&1
      ! cmd 2> e               只有这六个；> 2> 只写末段，2>&1 不讲究顺序
      ! --tty a | b            交互式管道：父进程执行，首段接终端（0.144）
      !!cmd                    ≡ ! --tty cmd（1.5.2；整行 !! 不再重跑历史）
      ! -- cmd > x             -- 之后全部按字面量（不重定向）
      其它全部                 Raku 表达式（%foo<a> 就是哈希访问，不是魔法命令）
      没有 %magic、没有 auto-shell、没有反引号 shellq、没有 bash 语法

    外部命令的输出与超时（0.90）
      终端里 ! cmd 边跑边出；管道/脚本仍「收完再出」，保持 Result.out 契约
      ! --capture cmd ...      强制收完再显示
      ! --timeout-ms N cmd ... 单次超时（毫秒；0 = 不超时）
      ! --no-timeout cmd ...   同上，显式关掉默认 30s
      ! --tty cmd ...          交给真终端直通（无捕获、无超时）
      !!cmd ...                同上，简写（1.5.2 / V-395）
      ! --tty a | b            交互式管道：首段接终端、末段输出照常捕获（0.144）

    REPL 对象与短命令（表达式里直接可用）
      sys.read('a.txt') / sys.ls('docs') / sys.exec('git','status')
      repl.history / repl.config<key> / repl.trace = True
      registry.names / registry.get('read').spec
      ls / read / write / append / stat / rm / cp / mv / mkdir / glob
      exec / cd / pwd / env / timed { ... } / bench({ ... }) / recent(7, 'md') / help()
      perf [N] 查看每格耗时（Shell 薄层命令，数据来自会话而非文本魔法）

    审计（0.80）
      每次操作一条结构化记录：origin / kind / action / ok / code / 耗时
      源码只记指纹与字节数，不记源码文本、token、文件内容、SQL 全文
      默认落盘 $*HOME/.rakuish/audit.jsonl（10k 条 / 10MB 轮转）
      覆盖 REPL、-e、失败格、被策略拒绝的请求（脚本模式是独立子进程，不记）
      RAKUISH_AUDIT=PATH 改路径 · RAKUISH_NO_AUDIT=1 关闭
      `log` 命令是人类可读的会话抄本，与这份审计互不影响

    引擎与崩溃恢复（0.83 / 0.84）
      求值引擎跑在独立的 raku 子进程里：exit / 段错误 / while 1{} 只带走引擎
      崩溃后自动重启，并从快照恢复「声明 + 纯值」
      能恢复：变量（标量/集合/时间/路径/枚举）、class/sub/role/grammar、简单对象
      不能恢复：数据库连接、文件句柄、闭包、超过 1MB 的值（会列出来并置为 Any）
      语句不重放：write / rm 这类副作用不会因为恢复再执行一次
      快照默认 $*HOME/.rakuish/session-<cwd指纹>.json
      RAKUISH_SNAPSHOT=PATH 改路径 · RAKUISH_NO_SNAPSHOT=1 关闭（同时停读停写）
      RAKUISH_SNAPSHOT_MAX=N 单值上限字符数（默认 1000000；0/off/none=不限制）
      RAKUISH_SNAPSHOT_MAX_VARS=N 变量条数上限（默认 2000；超限拒绝新增并提示）
      RAKUISH_NO_SNAPSHOT_PRUNE=1 只关启动时的历史快照清理（快照读写照常）
      `snapshot` 命令只读查看底稿 / 增量 / 待折叠状态
      RAKUISH_CELL_OUT_MAX=N 单格输出捕获上限字符数（默认 4000000；0/off/none=不限制）
      首次 SQL 时按需装载 Duckula（1.52.0 起结果后不再同步预热，prompt 不再被阻塞）

    启动文件与选项（0.90）
      $*HOME/.rakuish/rc.raku  引擎启动后逐格执行（变量 / use / alias / set 都能写）
      RAKUISH_RC=PATH 改路径 · RAKUISH_NO_RC=1 关闭；崩溃重启后会重新执行
      repl.prompt = -> { "..." }   可编程 prompt，返回什么就显示什么
      set                      列出选项；set -o NAME 开 / set +o NAME 关
        errexit / histexpand / noglob / noexpand / xtrace
      set -o noglob            薄层不展开 * ?；set +o noexpand 恢复 $NAME 展开

    中断（0.85）
      求值中按 Ctrl-C：引擎被 kill 并重启，从快照恢复后继续
      提示是「已中断当前求值」，不会被说成引擎故障；perf 仍记录该格耗时
      Linux / WSL 与 Windows 均已在真终端验证（0.86）：tools/ctrl-c-*.py

    快捷键（TTY 宿主）
      Up / Down 历史 · Ctrl-R 循环历史检索 · Ctrl-C 中断输入（不退出） · Ctrl-D 退出
      Tab 补全命令名 / 路径 / 命令选项 / 函数参数 · ShiftTab 列出候选 · → 接受灰字建议 · Ctrl-G / Alt-? 签名提示

    界面与计时（0.62）
      banner / prompt 显示时间、cwd、git 分支、格号与上格耗时
      timed { ... } / bench({ ... }, :repeat(5)) / perf [N] 查看耗时历史
      config set color auto|on|off · clock on|off · timing on|off
      config set git on|off · prompt-style full|compact|plain · banner on|off
      config set theme default|light|bright|mono  主题色板（当格生效并持久化）
      NO_COLOR 强制关色；FORCE_COLOR=1 强制开；管道下自动纯文本

    会话工具（0.75）
      doc <命令名|Raku 名字>   命令用法或类型内省（零 EVAL，不执行参数里的代码）
      log [start [路径]|stop|show]   会话日志，逐格记录输入与结果（纯文本）
      pushd / popd / dirs 目录栈 · bookmark add|list|go|del 目录书签

    声明与 glob（0.65）
      class Box { ... } 单独成格后，后续格可直接用 Box.new(...)
      role / grammar 同理；sub / use 也跨格；混合语句格不缓存
      glob('{a,{b,c}}.txt') 嵌套 brace · glob('\{a,b\}.txt') 转义字面量
      Shell 薄层文件名参数只展开 * ?；边界见 docs/MANUAL.md / SPEC V-153

    交互体验（0.66，ADR-0003）
      config set edit-mode emacs|vi|helix  行编辑键位 / 模态（默认 emacs）
      config set vi-start insert|normal   每行起始模式（vi/helix 下）
      config set hints on|off             上下文提示（默认 on，同一首词只提示一次）
      config set plugins on|off           允许加载本地 Raku 插件（默认 off）
      Esc 进 normal · i/a/A/I/o/O 进 insert · h/l/w/b/0/$/x/dd/u · j/k 翻历史
      hint [输入行] 查询提示 · plugin list|load PATH|unload NAME|info NAME
      插件 = 返回 Command 对象（或 List）的本地 .rakumod/.raku；加载即执行本地代码

    分页（0.92，ADR-0027）
      explore 在交互式 REPL 里也分页了：Enter 下一页 / q 退出 / Ctrl-C 停下
      RAKUISH_PAGER=auto      默认，只给 explore 分页
      RAKUISH_PAGER=always    任何超过一页的结果都分页（cat 大文件也会停）
      RAKUISH_PAGER=never     一律不分页

    数据工作台（0.67 / 0.68，ADR-0004 / ADR-0005）
      my $c = $db.cursor('select ...')  惰性分批：batches / take / close
      open-data('x.csv', :allow-external)  由 DuckDB 推断 int/num（默认仍走 Sys）
      save-data('x.csv', $t, :allow-external)  COPY ... FORMAT CSV, HEADER
      open-db(...) 注册当前会话 Engine；Tab 在 SQL 字符串里补表名 / 列名

    数据剖析与方言（0.69，ADR-0006）
      describe [表名]            列摘要 Table（name/type/nullable/non_null/…）
      describe($t) / describe('表名')   Raku 值 API，可继续 .where / .to-json
      open-data('x.csv', :allow-external, :csv-options({ delimiter => ';' }))
        CSV 方言：delimiter/quote/escape/nullstr/header/skip/all-varchar
        读选项全部 ? 绑定；写出仅支持 delimiter/quote/escape/header/nullstr
      Tab 支持表别名前缀（s.am → s.amount）与关键字大小写（SEL → SELECT）
      不做 SQL AST 解析；边界见 docs/MANUAL.md / SPEC V-162…165

    结构化管道（0.91，ADR-0026）
      stream('a\nb')                 文本 → 惰性记录流（n / line 两列）
      stream($r) / stream($t) / stream($cursor)
        $r = cmd-result('! find . -name "*.raku"')  → 三行加一个 Result
      :format<lines|csv|tsv|json|jsonl|pattern>，pattern 用 :pattern(正则)
      阶段：.where .select .drop .map .add-column .limit .skip（惰性）
            .sort-by .unique .count-by .group-by（物化，要看完）
      出口：.table .text .json .csv .lines .count .sum .mean .min .max .each
      喂回子进程：stream(...).exec('wc', '-l', :format<csv>)  边算边写 stdin
        （子进程提前退出时上游立刻停；Result.value<in-early> 可查）
      两条流：.zip(另一条) / .join(另一条, :on<列>, :how<inner|left|right|outer>)
      收拢两条流：.interleave(另一条, :shortest) / .append(另一条)  不改列名
      边流边存：.tee('out.csv')  写多少取决于下游读多少（limit 放上游）
      Raku 语法里没有 | 也没有 |>：管道就是方法链（| 属 V-901，|> 不可定义）
      （`!` 行顶层、引号外的 | 是外部命令管道，0.143 / ADR-0056；
       `! --tty a | b` 由父进程执行，末段输出仍捕获，0.144 / ADR-0057）

    嵌套 REPL / 交互式子进程（0.70，ADR-0007）
      ! --tty raku          或 -t：把 TTY 直通给子进程，无 30s 超时
      !!raku                同上，更短的写法（1.5.2 / V-395）
      tty-exec('raku')      Raku 原生入口（表达式里可用）
      ! -- --tty foo         -- 之后是字面 argv，不解析元选项
      输出实时可见但不进 _ / Out[n]；非 TTY 明确拒绝（管道/脚本请用 exec）
      `! --tty a | b` 例外：整条管道交父进程，末段输出照常捕获（0.144）
      普通 ! 命令仍受 30s 超时与输出捕获约束，超时会给提示

    后台作业（0.96，ADR-0031，POSIX-only）
      bg-exec('cmd', ...)     起后台作业，Result.value<job> 是 id
      bg-jobs()               列作业（Table）；fg(id) / bg(id) 切换前后台
      Ctrl-Z 停住时 fg 归还前台不卡死；与 spawn()/jobs()（捕获式后台）不同

    输入中断与求值中断（0.71 / 0.85，ADR-0008 / ADR-0023）
      Ctrl-C 中断当前输入 / 清空续行缓冲，重画 prompt（不退出、不产生空 Out）
      求值中按 Ctrl-C：杀掉并重启引擎，从快照恢复（op=interrupted / code=130）
      Ctrl-D / exit 才退出会话
      $db.query(q[select * from sales where region = 'east' and am])  Tab 补 amount
      query(sql => '...') / query(:sql('...'))  具名参数也进 SQL 补全
      仍不做 SQL AST / qq / heredoc；边界见 docs/MANUAL.md / SPEC V-168…169

    退出：Ctrl-D 或输入 exit / exit N；管道 EOF 自动结束。
    END
}

sub run-start-hooks($sess --> Nil) {
    for $sess.run-hooks('start') -> $r {
        print $r.out if $r.out.chars;
        $*ERR.print($r.err) if $r.err.chars;
        unless $r.ok {
            $*ERR.say: 'rakuish: 启动 hook 失败，停止启动';
            exit 1;
        }
    }
}


my Bool $console-fixed = False;
sub setup-console() {
    # 非交互 stdin（管道 REPL / 测试）下 ensure-utf8-console 本来就 no-op；
    # 不加载 NativeCall/Console 模块，省 Windows 上约 0.1s。
    return unless so try { $*IN.t };
    require Rakuish::Sys::Console;
    $console-fixed = Rakuish::Sys::Console::ensure-utf8-console(:interactive(True));
}
END {
    if $console-fixed {
        require Rakuish::Sys::Console;
        Rakuish::Sys::Console::restore-console();
    }
}


# 1.3.0：脚本统一走 Rakuish::Script（独立 `raku -M Rakuish::DSL::Script` 子进程）。
# 不装载 Session / Kernel / 前端，也不把脚本当 REPL 格 EVAL。
sub run-script(@rest --> Nil) {
    unless @rest.elems {
        $*ERR.say: 'rakuish: run 需要一个脚本路径（用法: rakuish run <脚本> [参数...]）';
        exit 2;
    }
    require ::("Rakuish")::Script;
    my Str $file = @rest[0].Str;
    if $file.starts-with('-') {
        $*ERR.say: 'rakuish: run 的用法是 rakuish run <脚本> [参数...]';
        exit 2;
    }
    my ($ok, Str $msg) = ::("Rakuish")::Script::precheck($file);
    unless $ok {
        $*ERR.say: "rakuish: {$msg}";
        exit 2;
    }
    exit ::("Rakuish")::Script::exec-inherit($file, |@rest.skip(1));
}

# 1.49.1：退出原因诊断。设置 RAKUISH_EXIT_DEBUG=<文件路径> 时，REPL 每次
# 走到退出点（行编辑器 EOF / stdin EOF / exit-requested / 异常降级）都把
# 原因与时间戳追加写进该文件 —— Windows 上「没敲 exit / Ctrl-D 却静默退出」
# 的现象靠它拿第一手证据（退出码是 0，无法从外部区分 EOF 与 exit 命令）。
sub dbg-exit(Str $why, Str $extra = '') {
    my Str $p = (%*ENV<RAKUISH_EXIT_DEBUG> // '').Str;
    return unless $p.chars;
    try {
        my IO::Path $f = IO::Path.new($p);
        my Str $prev = $f.e ?? $f.slurp(:enc('utf-8')) !! '';
        $f.spurt($prev ~ "ts={now} why={$why}"
            ~ ($extra.chars ?? " extra={$extra}" !! '') ~ "\n");
    }
    Nil
}

our sub run(--> Nil) {
    # RAKUISH_STARTUP_PROFILE=1：CLI 层的阶段计时（见 Rakuish::Startup）。
    startup-mark('cli.enter');
    # 1.21.0 / ADR-0086：先消费前导功能选项，再按首参分流（bin 已剥过一遍，
    # 这里留同一套逻辑，供进程内直接调 CLI.run 的调用方使用）。
    my @a;
    {
        my Str $first = @*ARGS.elems ?? @*ARGS[0].Str !! '';
        if $first eq '--features' || $first.starts-with('--enable=') || $first.starts-with('--disable=') {
            require Rakuish::Feature;
            my %ff = Rakuish::Feature::feature-flag-argv(@*ARGS);
            @a = %ff<rest>.List;
            if %ff<show> {
                say Rakuish::Feature::feature-report();
                exit 0;
            }
            my Str $ftokens = Rakuish::Feature::flag-env-tokens(%ff);
            if $ftokens.chars {
                my Str $old = (%*ENV<RAKUISH_FEATURES> // '').Str;
                %*ENV<RAKUISH_FEATURES> = ($old, $ftokens).grep(*.chars).join(',');
            }
        }
        else {
            @a = @*ARGS.List;
        }
    }
    # 1.37.0：`--backend` 开关（可放在最前）。开启后交互 REPL / notebook 的引擎
    # 走常驻后端引擎池；等价于 RAKUISH_BACKEND=1。
    while @a.elems && @a[0] eq '--backend' {
        @a.shift;
        %*ENV<RAKUISH_BACKEND> = '1';
    }
    while @a.elems && @a[0] eq '--no-backend' {
        @a.shift;
        %*ENV<RAKUISH_BACKEND> = '';
    }

    if @a.elems {
        given @a[0] {
            when '--help' | '-h' {
                say "rakuish " ~ meta-version();
                say help-text();
                exit 0;
            }
            when '--version' | '-V' {
                say 'rakuish ' ~ meta-version();
                exit 0;
            }
            when '-e' {
                unless @a.elems >= 2 {
                    $*ERR.say: 'rakuish: -e 后面要跟一段 Raku 代码';
                    exit 2;
                }
                setup-console();
                startup-mark('cli.e-console');
                require ::("Rakuish")::REPL::Session;
                require Rakuish::REPL::Chrome;
                require Rakuish::Sys::Term;
                require Rakuish::Kernel::Factory;
                startup-mark('cli.e-requires');
                my $sess = ::("Rakuish")::REPL::Session.new(
                    :minimal(True),   # 1.35.0 / Phase 1：不读用户 config / 不开快照
                    :snapshot-prune(False),
                    :color(color-mode('auto',
                        :tty(stdout-is-console()))));
                startup-mark('cli.e-session');
                # 0.90.0：stdout 是终端时 `!` 边跑边出；管道 / 测试保持「收完再出」，
                # 免得把 `Result.out` 契约和断言一起改掉。
                $sess.set-stream-out(stdout-is-console());
                run-start-hooks($sess);
                startup-mark('cli.e-hooks');
                my $kernel = make-kernel($sess, shared-audit());
                startup-mark('cli.e-kernel');
                my $r = $kernel.execute(
                    make-request(@a[1], :origin<human>));
                startup-mark('cli.e-execute');
                # `-e` 等于跑一个 REPL 格，默认仍打印 `Out[1] = ...`。
                # 唯一例外：值恰好是 `Bool::True` 时不打印那行 —— Raku 里 say / print /
                # note 都返回 True，渲染它只会给 `-e 'say 1'` 添噪声。
                # 注意要**保留**捕获到的 stdout（不然 `-e 'say 1'` 会什么都不输出）；
                # 确实想看 True 就写 `-e 'True.raku'` 或 `-e 'say True'`。
                if $r.ok && $r.value ~~ Bool && $r.value {
                    print $r.out if $r.out.chars;
                }
                else {
                    my $text = $sess.render($r);
                    if $text.chars {
                        $r.no-newline ?? print($text) !! say($text);
                    }
                }
                startup-mark('cli.e-render');
                exit($r.ok ?? 0 !! 1);
            }
            when 'run' | '-r' {
                # 1.3.0：`rakuish run <脚本> [参数...]`，`-r` 是别名。bin/rakuish
                # 已拦截这条路径（不装载 CLI）；这里保留同义分支，供进程内直接调 CLI.run。
                run-script(@a.skip(1).List);
            }
            when 'mcp' {
                # 1.30.0：本地 MCP（Model Context Protocol）stdio 服务器。
                # 与 REPL / -e 同一信任域（本地全权限，ADR-0019）；审计 origin=x-mcp。
                # 懒加载：REPL / -e / --version 不必装载 MCP 模块。
                # 1.49.0 / ADR-0104：参数透传给 serve() 解析 --timeout（看门狗）。
                require Rakuish::MCP;
                exit(Rakuish::MCP::serve(@a.skip(1).List));
            }
            when 'doc' {
                # 1.36.0：命令行手册。bin/rakuish 已优先拦截；这里保留同义分支，
                # 供进程内直接调 CLI.run 的调用方使用。
                require Rakuish::Doc;
                exit(Rakuish::Doc::run-doc(@a.skip(1).List));
            }
            when 'backend' {
                # 1.37.0：常驻后端引擎池 broker；1.38.0 起 backend stats 查询实时池统计。
                require Rakuish::Backend;
                exit(Rakuish::Backend::dispatch(@a.skip(1).List));
            }
            default {
                if @a[0].starts-with('-') {
                    $*ERR.say: "rakuish: 未知选项 {@a[0]}（用 --help 查看用法）";
                    exit 2;
                }
                # 1.3.0：脚本是独立编译单元，不再当 REPL 格 EVAL。
                run-script(@a);
            }
        }
    }

    # ── 交互式 REPL ─────────────────────────────────────────────────────
    # 1.36.0 / P0：TTY 下尽早异步起引擎（与前端模块加载并行），就绪前用本地
    # 配置先显示 banner/prompt；首次求值前才等 ready。rc 文件存在时仍等 ready
    # 后再显示，保证 rc 定制 prompt/banner 的语义不变。
    # 管道下不打印 banner / prompt，保证 stdout 只有求值结果（SPEC V-116）。
    my Bool $tty     = so try { $*IN.t };
    my Bool $tty-out = False;

    # 0.83.0 / ADR-0021：交互式 REPL 的**求值引擎跑在子进程**里。
    #
    # 为什么：Rakudo 上 `EVAL` 与宿主同进程，用户代码 `exit` / 段错误 /
    # `while 1 {}` 都会把整个 REPL 带走（SIGINT 打不断纯表达式循环，实测）。
    # 引擎独立成进程后，死的是引擎，行编辑 / 渲染 / 审计仍在父进程。
    #
    # 管道 / `-e` / 脚本**不走** worker：它们没有「会话要继续」这回事，
    # 崩了就崩了，多一层进程只是多一处出错点。所以这里按 `$tty` 分流。
    my $engine;
    my $sess;
    # 1.24.8：行编辑器要在 input 钩子里用（见下），所以声明提前到引擎构造之前。
    my $cli;
    # 1.24.8：钩子里调行编辑器时，引擎正阻塞在 input 帧上**等回复**；
    # 补全 / 语义标记若在这期间再向引擎发请求，就成了「引擎等父进程的回复、
    # 父进程等引擎的回复」的死锁。置位期间这两个回调一律返回空。
    my Bool $ask-input = False;
    my Str  $rc = '';
    my Bool $engine-booted = True;
    my Bool $optimistic = False;
    if $tty {
        require Rakuish::Eval;               # 0.83：引擎子进程客户端（ADR-0021）
        my Str $rc-early = rc-path();
        # RakuPM store 副本由 launcher 的 RAKULIB=inst# 命中预编译缓存；
        # 别再给引擎子进程加 -I store/lib（FileSystem 仓库会绕过缓存重编译，
        # Windows 上首启很慢，且会和父进程并发写预编译缓存）。源码/测试目录
        # 没有 build.json/.files.json，仍传本地 lib 让引擎加载新代码。
        my $root = project-root();
        my Bool $from-store = (%*ENV<RAKULIB> // '').contains('inst#')
            && ($root.add('build.json').e || $root.add('.files.json').e);
        my %client-lib = $from-store ?? %() !! (lib => $root.add('lib'));
        my %backend-args = %();
        if (%*ENV<RAKUISH_BACKEND> // '').Str.chars {
            require Rakuish::Backend;
            %backend-args = Rakuish::Backend::client-args();
        }
        $engine = ::("Rakuish")::Eval::Client.new(
            |%client-lib, |%backend-args,
            # `! --tty` 必须由持有终端的父进程执行：引擎的 stdio 是协议管道。
            :tty-exec(-> Str $exe, @argv {
                my $res;
                {
                    CATCH { default {
                            $res = Result.new(
                                :!ok, :code(127), :op<tty-exec>, :err(.message));
                        } }
                    $res = $sess.sys.tty-exec($exe, |@argv);
                }
                $res;
            }),
            # 0.144.0 / V-348 / ADR-0057：`! --tty a | b` 的整条管道也交给父进程
            # —— 只有它的 stdin 是真终端，第 0 段才能边读键盘边往管道里写。
            # 0.145.0 / V-349：`--pipe` 的透传同样落在父进程 —— 末段输出直写
            # 终端、不攒、不设总超时；`--pipefail` / `--stdin` 原样透传。
            # 与 tty-exec 同款 CATCH 形状；每次重设 child-cb，因为 `cd` 会与引擎
            # 同步并重建 Proxy 的 Sys。
            :pipe-exec(-> @stages, *%opts {
                my $res;
                {
                    CATCH { default {
                            $res = Result.new(
                                :!ok, :code(127), :op<exec>, :err(.message));
                        } }
                    if !$*IN.t {
                        $res = Result.new(:!ok, :code(127), :op<exec>,
                            :err('交互式管道需要 stdin 是 TTY'));
                    }
                    else {
                        $sess.sys.proc.set-child-cb(-> @pids {
                            $engine.adopt-command(@pids);
                        });
                        my Bool $transparent = ?(%opts<no-capture> // False);
                        my Int $tm = (%opts<timeout-ms> // -1).Int;
                        my %o = :timeout-ms($tm >= 0 ?? $tm !! 0);
                        %o<no-capture> = True if $transparent;
                        %o<pipefail> = True if %opts<pipefail>;
                        %o<stdin-file> = %opts<stdin-file>.Str
                            if %opts<stdin-file>.defined;
                        $res = $transparent
                            ?? $sess.sys.pipe-exec(@stages, |%o,
                                :on-out(-> Str $t { try { $*OUT.print($t); $*OUT.flush } }),
                                :on-err(-> Str $t { try { $*ERR.print($t); $*ERR.flush } }))
                            !! $sess.sys.pipe-exec(@stages, |%o);
                    }
                }
                $res;
            }),
            # 0.96.0 / ADR-0031：作业控制在持有真终端 + 作业表的父进程执行。
            # 与 tty-exec 同一个 CATCH 形状：hook 不抛异常，异常收敛成 Result/Table。
            # 0.99.0：should-stop 把「Ctrl-C 停跟随」的判据带给 tail-follow
            # （Eval::Client 的 job-interactive 期间信号置 job-stop）。
            :job-dispatch(-> Str $op, @args {
                my $res;
                {
                    CATCH { default {
                            $res = Result.new(
                                :!ok, :code(127), :op($op), :err(.message));
                        } }
                    $res = $sess.sys.job-op($op, |@args,
                                     :should-stop(-> { $engine.job-stop }));
                }
                $res;
            }),
            # 0.132.0 / §4.9j：stdin 钩子 —— TTY 模式下父进程持有真终端，
            # 引擎的 stdin 是协议管道、读不到用户输入。把 prompt 委托回父进程。
            #
            # 1.24.8：**必须复用行编辑器**（$cli.prompt），不能再用核心 `prompt`
            # （$*IN.get）。行编辑器 leave-raw-mode 后残留的解析线程仍阻塞在
            # $*IN.read(1) 上；核心 prompt 走的是另一条带缓冲的 readline 路径，
            # 两者混读同一个句柄时残留线程会把字节（包括换行）吞掉，这一行就
            # 永远等不到 —— 现象是 seek 小窗里再查一次就卡死、只能 Ctrl-C。
            # 走同一个行编辑器后父进程只有一条受控的读路径。
            # 1.24.10：**钩子里不能写 `return`**。这些钩子是点状块（Block），
            # 不是 Routine；内层裸块里的 `return` 会一路返回到词法上最近的
            # Routine —— 也就是 run() 本身。表现是 seek 小窗里一输入就静默
            # 退出整个 REPL（exit 0，连主循环收尾都不跑）。一律改成「块的
            # 值」写法；CATCH 里也只赋值，不 return。
            :input-handler(-> Str $prompt-text = '' {
                my $c = $cli;
                my $line;
                if $c.defined {
                    $ask-input = True;
                    LEAVE $ask-input = False;
                    $line = try { $c.prompt($prompt-text) };
                }
                else {
                    $line = try { prompt($prompt-text) };
                }
                $line.defined ?? $line.Str !! '';
            }),
        );
        END { $engine.shutdown if $engine.defined }
        $engine.start-async;
        $rc = $rc-early;
        # 其余前端模块/控制台初始化都在引擎后台启动期间完成（Windows 上
        # Console(NativeCall)/Sys::Term/Keymap 加载约占 0.2s，先起引擎能缩短首格等待）。
        setup-console();
        require Rakuish::Sys::Term;
        require ::("Rakuish")::Eval::Proxy;  # 0.83：引擎的 Session 形状门面
        require Rakuish::REPL::Chrome;
        require Rakuish::REPL::Keymap;
        $tty-out = stdout-is-console();
        $sess = ::("Rakuish")::Eval::Proxy.new(:client($engine), :rc-path($rc));
        $engine-booted = False;
        # rc 可能定制 prompt / banner / config；存在时保持旧的「先等引擎再显示」。
        # 1.58.0 / ADR-0112：无 rc 时仍走乐观 prompt（先画提示符，首格输入前
        # 才等 ready）；引擎侧预热已改成 ready 后的分片异步任务，不再让
        # 提示符等预热。
        $optimistic = !($rc.chars && $rc.IO.e);
    }
    else {
        require Rakuish::Sys::Term;
        require ::("Rakuish")::REPL::Session;
        require Rakuish::REPL::Chrome;
        require Rakuish::REPL::Keymap;
        $tty-out = stdout-is-console();
        $sess = ::("Rakuish")::REPL::Session.new(
            :color(color-mode('auto', :tty($tty-out))));
        run-start-hooks($sess);
        startup-mark('repl.session');
    }
    my $kernel;

    # 1.41.0 / ADR-0096：格间把引擎符号快照拉进父进程 Keymap（每格至多一次，
    # 绝不在按键重绘里拉）。进程内 Session 与 Proxy 都实现同名方法。
    my sub sync-symbols(--> Nil) {
        return unless $tty;
        my Bool $ok = False;
        my $snap = Nil;
        {
            CATCH { default { $ok = False; $snap = Nil } };
            $snap = $sess.symbol-snapshot;
            $ok = $snap ~~ Hash;
        }
        return unless $ok;
        my $items = ($snap<items> // ()).List;
        # 1.42.0 / ADR-0097（V-444）：服务端在符号未变化（或 Proxy 未就绪/异常兜底）
        # 时返回空 items，此时保留父侧已有副本不动；首次与新引擎握手必回非空全量。
        return unless $items.elems;
        Rakuish::REPL::Keymap::set-symbol-table($items);
        Nil
    }

    # 等引擎 ready 并收尾一次性启动输出（hook 输出 + rc）。首次求值时若此前
    # 走了乐观 prompt，会在这里补等；返回 False 时调用方应退出 1。
    my sub finalize-engine(--> Bool) {
        return True unless $tty;
        return True if $engine-booted;
        {
            $sess.ensure-ready;
            # 启动 hook 跑在引擎里，输出随 ready 帧回来。
            print $engine.startup-out if $engine.startup-out.chars;
            $*ERR.print($engine.startup-err) if $engine.startup-err.chars;
            # 0.90.0 / ADR-0025：启动文件在 hook 之后执行，所以 rc 能覆盖 hook 里的
            # 设置与别名。rc 的输出照常显示，但**不占格号**（Session.run-rc 会清零）。
            if $rc.chars && $rc.IO.e {
                my $rc-out = try { $sess.run-rc($rc) };
                if $rc-out.defined {
                    print $rc-out<out> if ($rc-out<out> // '').Str.chars;
                    $*ERR.print($rc-out<err>) if ($rc-out<err> // '').Str.chars;
                }
                else {
                    $*ERR.say: "rakuish: 启动文件执行失败（{$rc}）";
                }
            }
            $engine-booted = True;
            sync-symbols();
            startup-mark('repl.engine');
            return True;
            CATCH { default {
                $*ERR.say: 'rakuish: 引擎启动失败：' ~ .message;
                return False;
            } }
        }
    }
    unless $optimistic {
        if !finalize-engine() {
            dbg-exit('engine-boot-fail');
            exit 1;
        }
        sync-symbols();
    }

    # 交互式行编辑：上下翻历史、Ctrl-R 循环检索、光标编辑、历史落盘。
    # 管道/脚本仍走 $*IN.get，避免把控制序列混进 stdout。
    # （$cli 的声明在引擎构造之前，见 1.24.8。）
    my $history-file;
    my Str $edit-mode = ($sess.config<edit-mode> // 'emacs').Str.lc;
    my Str $vi-start  = ($sess.config<vi-start>  // 'insert').Str.lc;
    # 1.58.0：父进程持有完整持久化历史（$cli.history），引擎侧只有本会话。
    # 补全 RPC 带最近 64 条（旧→新、去重）让引擎在截断前按「用过的词优先」
    # 排序。快照由主线程在 prompt/渲染时刷新，后台 LiveComplete 只读快照
    # （见 Keymap::history-hint / Services.history-hint，不跨线程摸行编辑器）。
    # 闭包（具名 sub 捕获不到这里的 $sess）：vi/helix 走 Keymap 的子类行编辑器，
    # 构造失败由 make-cli 自动回退到原生 CLIInput。
    my &build-cli = -> Str $style --> Any {
        make-cli(
            :$style,
            :start-mode($vi-start),
            :get-completions(-> $line, $pos {
                $ask-input ?? ().List
                    !! $sess.completions($line, $pos,
                            :history-hint(history-hint())) }),
            :get-marks(-> $line {
                $ask-input ?? ().List !! $sess.error-marks($line) }),
        )
    };
    if $tty {
        $cli = build-cli($edit-mode);
        $history-file = try { $*HOME.add('.rakuish-history') };
        if $cli.defined && $history-file.defined && $history-file.e {
            try { $cli.load-history($history-file.Str) };
        }
    }

    # 0.76 / ADR-0013：TTY 前端不再直接调 `Session.eval-line`，一律经 Kernel。
    # `local` profile 与 0.75 的语义一一对应：允许源码、root 不限制（REPL 是
    # 可信本地环境）。0.82.0 起 Policy 只剩真有执行点的字段（ADR-0020）：
    # 进程 / 写权限不再声明式开关，因为本地 shell 本来就不拦。

    # 展示配置都是扁平字符串键；每格重新读取，config set 当格即生效。
    # 用闭包而不是具名 sub —— 具名 sub 无法捕获这里的词法 $sess。
    my &conf = -> Str $key, Str $default --> Str {
        ($sess.config{$key} // $default).Str
    };
    my &on = -> Str $key --> Bool { conf($key, 'on').lc ne 'off' };

    # 1.46.0 / ADR-0101：主题色板每格重读，`config set theme <name>` 当格生效并落盘；
    # 未设置时 theme 为 default（与历史 %CLR 输出逐字节一致），未知主题回退 default。
    apply-theme(conf('theme', 'default'));

    # 1.50.0 / P1-4：输入即补全 + 异步候选（LiveComplete）。
    # 只挂引擎子进程模式：进程内 Session 的补全可能触发 EVAL/require，后台线程
    # 跑不安全（NQPMu）；非 TTY / 无编辑器不启用 —— Keymap 的 live 槽位保持
    # 关闭，灰字建议 / Tab 走原同步路径（行为与 1.49.0 逐字节一致）。
    # 开关是 config 键 `complete.live`（**默认 on**，`config set complete.live
    # off` 关，配置经引擎 result 帧回镜像到 Proxy，下一格生效）。
    # 1.50.5 修复：live 多行 popup 不再复用 $MENU-OPEN 状态机（避免 Enter 被
    # 劫持成 menu-accept），改为单行灰字建议（inline suggestion）——候选仍由
    # 后台线程预取到 $LIVE-CACHE，但只在 HlField.refresh-string 里以灰字形式
    # 显示，用户按 Enter 正常提交求值、按 Tab 才开正式菜单。
    # 1.58.0 / ADR-0112：repaint 接 Keymap::live-complete-refresh（渲染锁 + stale
    # 复核），算完候选当轮补画一帧，灰字建议不再等下一次按键才出现。
    my $live-complete = Nil;
    if $tty && $cli.defined && $engine.defined {
        require Rakuish::REPL::LiveComplete;
        # ⚠ require 后**不能**用全限定名 `Rakuish::REPL::LiveComplete` 实例化：
        # 编译期在 CLI 包内把该名解析成 `Rakuish::CLI::Rakuish::REPL::LiveComplete`
        # 的嵌套桩（PTY 路径实测 "You cannot create an instance of this type"）。
        # 必须用 `::(...)` 动态绝对查（与 Sys::FS 对 Data::Table 同款写法）。
        my \LC = ::('Rakuish::REPL::LiveComplete');
        $live-complete = LC.new(
            :provider(-> $l, $p {
                $ask-input ?? ().List
                    !! $sess.completions($l, $p,
                            :history-hint(history-hint())).List }),
            :is-enabled(-> { conf('complete.live', 'on').lc ne 'off' }),
            :get-line(-> {
                my $f = $cli.defined ?? (try { $cli.input-field }) !! Nil;
                my Str $c = '';
                if $f.defined {
                    $c = (try { $f.buffer.contents } // '').Str;
                }
                $c
            }),
            :get-pos(-> {
                my $f = $cli.defined ?? (try { $cli.input-field }) !! Nil;
                my Int $p = 0;
                if $f.defined {
                    $p = (try { $f.insert-cursor.pos } // 0).Int;
                }
                $p
            }),
            :repaint(-> $l, $p, @c { Rakuish::REPL::Keymap::live-complete-refresh($l, $p, @c) }),
            :debounce-ms(100),
        );
        Rakuish::REPL::Keymap::set-live-complete(
            # ⚠ 必须是无参闭包：Keymap 渲染路径 0 参调用 &LIVE-ENABLED()。
            # 写成 `-> Bool { ... }` 会声明一个 Bool 位置参数 → 每次渲染都抛
            # "Too few positionals passed; expected 1 argument but got 0" →
            # prompt 异常 → 行编辑器反复重建（1.50.1 实测根因）。
            :enabled(-> { conf('complete.live', 'on').lc ne 'off' }),
            :cache(-> $l, $p { $live-complete.cached($l, $p) }),
        );
        $live-complete.start;

        # 1.52.0 / ADR-0106：输入行语义标记也走后台异步缓存，输入线程不发
        # error-marks RPC（同样只在引擎模式启用；ask-input 期间返回空）。
        require Rakuish::REPL::LiveMarks;
        my \LM = ::('Rakuish::REPL::LiveMarks');
        my $live-marks = LM.new(
            :provider(-> $l, $cont {
                $ask-input ?? ().List !! $sess.error-marks($l).List }),
            :is-enabled(-> { conf('marks.async', 'on').lc ne 'off' }),
            :get-line(-> {
                my $f = $cli.defined ?? (try { $cli.input-field }) !! Nil;
                my Str $c = '';
                if $f.defined {
                    $c = (try { $f.buffer.contents } // '').Str;
                }
                $c
            }),
            :get-cont(-> { Rakuish::REPL::Continuation::continuation-source() }),
            # 1.55.1（修订 ADR-0106）：标红算好后由后台补画一帧（否则停顿后永远
            # 没有下一帧，敲错命令不再变红）。stale / 光标位置由 Keymap 复核。
            :repaint(-> $l { Rakuish::REPL::Keymap::live-marks-refresh($l) }),
            :debounce-ms(100),
        );
        Rakuish::REPL::Keymap::set-async-marks(
            :enabled(-> { conf('marks.async', 'on').lc ne 'off' }),
            :cache(-> $l, $c { $live-marks.cached($l, $c) }),
        );
        $live-marks.start;
    }

    if $tty && on('banner') {
        print banner-text(
            :version(meta-version()),
            :cwd($sess.sys.cwd.Str),
            :editor($cli.defined ?? 'LineEditor' !! '基础输入'),
            :mode($edit-mode),
            :plugins($sess.plugin-names.elems.Str),
            :color(color-mode(conf('color', 'auto'), :tty($tty-out))),
        );
    }

    my Bool $last-ok = True;
    my Int  $last-code = 0;
    my      $last-elapsed;
    my Bool $continuing = False;
    my Str  $hint-text = '';
    my Int  $editor-rebuilds = 0;   # 1.49.1：连续重建行编辑器次数（防坏终端空转）
    my Int  $term-rows = 0;      # 0.92：每格更新，分页按它算每页行数

    # 0.92.0 / ADR-0027：前端分页。
    # 引擎的 stdout 是协议管道，它自己没法分页（0.89 起 `explore` 在 worker 模式下
    # 从不分页）；0.92 把分页搬到父进程：引擎照旧把整份文本放 `Result.out`，
    # 父进程按终端高度切页、用真正的 stdin 等一个回车。
    # 只对 `explore`（RAKUISH_PAGER=always 时扩展到任何超过一页的结果）——
    # `cat` 大文件应该是「全给」，分页该是显式请求。
    sub page-result($r, Str $text, Bool :$tty, Int :$rows --> Bool) {
        return False unless $text.chars;
        # wants-page 非 TTY 永远 False；先返回避免管道路径首次加载 Pager/Data。
        return False unless $tty;
        require ::("Rakuish")::Data::Pager;
        my Str $mode = ::("Rakuish")::Data::Pager.mode(%*ENV<RAKUISH_PAGER> // '');
        my $pager = ::("Rakuish")::Data::Pager.new;
        return False unless $pager.wants-page(
            :op($r.op), :lines($text.lines.elems),
            :height($rows), :mode($mode), :tty($tty));
        my &read-line = -> { $*OUT.flush; try { $*IN.get } };
        my &emit-line = -> Str $line { say $line };
        my Int $size = $pager.size-for-height($rows);
        $pager.paginate($text, &read-line, &emit-line, :$size);
        True;
    }

    # 0.105.0：PATH 里外部程序名的首次扫描在本机实测约 1.6 s（100+ 目录）。
    # 0.142.0：这里**不再**启动时预热。实测本机 25 个 PATH 目录 / 6000 个条目要
    # ~1.1 s，而 `! ...<Tab>` 是极少数动作 —— 为它让每个 REPL 前 1 秒都在扫盘，
    # 就是「刚启动就卡」的来源。表已落盘缓存（见 Shell::path-executables），
    # 首次按 Tab 直接读缓存；只有从没扫过或 PATH 变了才真扫。

    startup-mark('repl.ready');
    loop {
        my Bool $color = color-mode(conf('color', 'auto'), :tty($tty-out));
        apply-theme(conf('theme', 'default'));
        # 0.74.0 / ADR-0011：结果渲染层与输入行高亮的开关都要跟着 config 走，
        # 且当格生效（`config set color off` 之后下一格就该没有颜色）。
        $sess.set-color($color);
        $sess.set-tty($tty-out) if $sess.^can('set-tty');
        # 0.90.0 / ADR-0024：`!` 的流式判据是**父进程**的 stdout 是不是终端。
        # 引擎自己的 live-out 恒 False（协议管道），不能拿来判。
        $sess.set-stream-out($tty-out) if $sess.^can('set-stream-out');
        # 0.88.0：尺寸也是终端事实，每格查一次（ioctl/CSBI 是微秒级），
        # 这样 `resize` 之后下一格就按新宽度排版。
        if $sess.^can('set-size') {
            my %sz = $tty-out ?? term-size() !! %(cols => 0, rows => 0);
            $sess.set-size(:width(%sz<cols>.Int), :height(%sz<rows>.Int));
            $term-rows = %sz<rows>.Int if %sz<rows>.Int > 0;
        }
        set-highlight($color);

        # config set edit-mode vi|helix|emacs 当格生效：重建行编辑器并迁移历史。
        if $tty {
            my Str $want = conf('edit-mode', 'emacs').lc;
            if $want ne $edit-mode {
                if $cli.defined && $history-file.defined {
                    try { $cli.save-history($history-file.Str) };
                }
                $edit-mode = $want;
                $cli = build-cli($edit-mode);
                if $cli.defined && $history-file.defined && $history-file.e {
                    try { $cli.load-history($history-file.Str) };
                }
            }
        }

        # hints 是「上一格给下一格的提示」；管道 / 非 TTY 完全不输出。
        if $tty && on('hints') && $hint-text.chars {
            my Str $hint-line = '  · ' ~ $hint-text;
            say $color ?? active-clr()<gray> ~ $hint-line ~ "\e[0m" !! $hint-line;
        }

        my Str  $cwd     = $sess.sys.cwd.Str;
        my Str  $branch  = ($tty && on('git'))
            ?? git-branch($sess.sys, $sess.sys.cwd) !! '';
        my Str  $mode-badge = $edit-mode eq 'emacs'
            ?? '' !! $edit-mode.uc ~ '·' ~ vi-state().mode-label;
        # 0.90.0 / ADR-0025：rc 里 `repl.prompt = -> {...}` 定义的 prompt。
        # 每格问一次引擎，时间 / git 才是当下的；返回空串就用默认样式。
        my Str  $custom-prompt = '';
        if $tty && !$continuing && $sess.^can('prompt-text') {
            my $got = try { $sess.prompt-text };
            $custom-prompt = $got.defined && $got ~~ Str ?? $got !! '';
        }
        my Str  $prompt = $custom-prompt.chars
            ?? $custom-prompt
            !! prompt-text(
                :$cwd,
                :index($sess.index),
                :elapsed($last-elapsed),
                :ok($last-ok), :code($last-code),
                :$branch, :$color,
                :clock(on('clock')), :timing(on('timing')),
                :$continuing, :style(conf('prompt-style', 'full')),
                :mode($mode-badge),
            );

        my $line;
        if $tty && $cli.defined {
            my $in = try { $cli.prompt($prompt) };
            if $! {
                # 1.49.1 / P0：Windows 上 tty-exec 子进程（`! --tty`）或引擎
                # 崩溃可能把控制台输入模式弄脏，行编辑器下一个 prompt 抛异常。
                # 旧行为是**永久**降级到 `$*IN.get` —— 控制台若仍处于半 raw
                # 状态，`$*IN.get` 会立刻拿到 EOF，表现正是「REPL 自己静默
                # 退出（rc=0，无任何输出）」。改为**重建**行编辑器：新实例的
                # enter-raw-mode 会重新建立它期望的控制台状态；连续 5 次仍
                # 建不起来（真坏终端）才退回普通行输入，且退出原因可由
                # RAKUISH_EXIT_DEBUG 抓到，不再无声无息。
                dbg-exit('editor-throw', $!.message);
                my Str $why = $!.message;
                $! = Nil;
                my Bool $rebuilt = False;
                loop (my Int $try = 0; $try < 3; $try++) {
                    $cli = try { build-cli($edit-mode) };
                    if $cli.defined { $rebuilt = True; last }
                    $! = Nil;
                }
                $! = Nil;
                if $rebuilt {
                    if ++$editor-rebuilds <= 5 {
                        say $color ?? "\e[90m  · 行编辑器异常已重建\e[0m"
                                    !! '  · 行编辑器异常已重建';
                        next;
                    }
                    $cli = Nil;   # 连续 5 次仍异常：真坏终端，不再空转
                }
                print $prompt;
                $line = $*IN.get;
            }
            elsif !$in.defined {
                dbg-exit('editor-eof');
                last;
            }
            else {
                $line = $in;
            }
        }
        else {
            print $prompt if $tty;
            $line = $*IN.get;
        }
        dbg-exit('stdin-eof') unless $line.defined;
        last unless $line.defined;
        $editor-rebuilds = 0;   # 输入路径恢复正常：重置连续重建计数

        # 0.71 / ADR-0008 §3.1：Ctrl-C 只中断当前输入，不退出宿主 REPL。
        # 复用 Session.handle-key 的值 API 清掉续行缓冲；不 eval、不进历史、
        # 不产生空 Out[n] 格。原生 CLIInput 回退路径没有 take-interrupt，
        # 语义保持 0.70 不变。
        if $cli.defined && $cli.^can('take-interrupt') && $cli.take-interrupt {
            $sess.handle-key('Ctrl-C');
            $continuing = False;
            $hint-text = '';
            say $color ?? "\e[90m  · 已中断当前输入（Ctrl-C）；Ctrl-D 退出\e[0m"
                       !! '  · 已中断当前输入（Ctrl-C）；Ctrl-D 退出';
            next;
        }
        $cli.add-history($line) if $cli.defined && $line.trim.chars;

        # P0：乐观 prompt 下，第一格输入前才等引擎 ready；Kernel 也在首次
        # 求值前才加载（省掉提示符前的 Kernel::Factory/Kernel 加载）。
        unless finalize-engine() {
            dbg-exit('engine-boot-fail');
            exit 1;
        }
        unless $kernel.defined {
            require Rakuish::Kernel::Factory;
            $kernel = make-kernel($sess, shared-audit());
            startup-mark('repl.kernel');
        }
        my Instant $t0 = now;
        my $r = $kernel.execute(
            make-request($line, :origin<human>));
        my Duration $dt = now - $t0;

        # 0.85.0 / ADR-0023：求值期间的 Ctrl-C 由引擎层接管（`op=interrupted`），
        # 但行编辑器同时也记了一个 take-interrupt 标志。不在这里清掉的话，
        # 它会在**下一轮**被当成「输入中断」执行 `next` —— 表现为「下一格输进去
        # 却没执行、只显示一行已中断」。0.84 之前这个错位一直存在。
        if $r.op eq 'interrupted' && $cli.defined && $cli.^can('take-interrupt') {
            $cli.take-interrupt;
            $sess.handle-key('Ctrl-C');
            $continuing = False;
            $hint-text  = '';
        }
        $sess.note-timing($dt, $line, $r.ok);
        $last-elapsed = $dt;
        $last-ok      = $r.ok;
        $last-code    = $r.code;
        $continuing   = $r.op eq 'more';
        $hint-text    = $sess.next-hint($line, $r);

        my $text = $sess.render($r);
        # 0.75.0 / ADR-0012 §5：唯一同时拿到「输入行 + Result + 渲染文本」的位置。
        # log-line 内部会剥掉 SGR，日志恒为纯文本。
        $sess.log-line($line, $r, $text);
        if $text.chars {
            # 分页自己打印；返回 False 时仍走原来的路径（观感与 0.91 完全一致）。
            unless page-result($r, $text, :tty($tty-out), :rows($term-rows)) {
                $r.no-newline ?? print($text) !! say($text);
            }
        }
        # 最常见的误用：把启动参数当 REPL 命令敲。这里不会为它开魔法分支
        # （输入一律按 Raku 求值），但值得给一句提示，省掉读栈回溯。
        if !$r.ok && $line.trim ~~ /^ '--' \w+ $/ {
            say '提示: --help / --version 是**启动参数**，要在 shell 里写 '
              ~ '`rakuish --help`；提示符里输入一律按 Raku 求值，所以 `--help` 被当成 `--` 运算符。';
        }
        dbg-exit('exit-requested', 'code=' ~ $sess.exit-code)
            if $sess.exit-requested;
        last if $sess.exit-requested;
        # 1.41.0 / ADR-0096：结果已打印、下一个 prompt 画出来之前同步一次符号
        # 表。新 `use` / 新 `sub` 在这一步后即进入下一行的补全与函数着色。
        sync-symbols() if $tty && $engine-booted && $r.op ne 'more';
    }
    if $cli.defined && $history-file.defined {
        try { $cli.save-history($history-file.Str) };
    }
    arm-linger-guard();
    dbg-exit('loop-end', 'exit-code=' ~ $sess.exit-code);
    exit $sess.exit-code;
}
