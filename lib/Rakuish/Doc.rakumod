unit module Rakuish::Doc;

# Rakuish::Doc —— DSL API 文档目录 + `rakuish doc` 命令行手册（perldoc 风格）。
#
# 单一事实来源：
#   · 本文件的 `dsl-catalog()` 逐项描述 Rakuish::DSL 的全部导出；
#   · `docs/MANUAL.md` §15 由 `manual-section()` 生成（标记 DSL-API:BEGIN/END）；
#   · `rakuish doc dsl` / `rakuish doc <名字>` 渲染同一份目录。
#
# 新增 DSL 导出时必须同步这里；`t/127-doc.t` 会对照
# `Rakuish::DSL::EXPORT::DEFAULT` 守护「一个都不能漏」。

use JSON::Fast;
use Rakuish::Roots;

my sub ent(
    Str :$name!,
    Str :$category!,
    Str :$signature!,
    Str :$summary!,
    Str :$kind = 'sub',
    :$params = (),
    :$returns = (),
    :$notes = (),
    Str :$example = '',
    :$related = ()
) {
    %(
        name      => $name,
        kind      => $kind,
        category  => $category,
        signature => $signature,
        summary   => $summary,
        params    => $params.List,
        returns   => $returns.List,
        notes     => $notes.List,
        example   => $example,
        related   => $related.List,
    );
}

# ── DSL 文档目录（57 项 = 50 sub + 7 class）────────────────────────────
our sub dsl-catalog(--> List) {
    my @c;

    # ── 会话与内省 ────────────────────────────────────────────────────
    @c.push(ent(
        name => 'bind-session',
        category => '会话与内省',
        signature => 'bind-session(Rakuish::Sys $s --> Rakuish::Sys)',
        summary => '绑定模块级后备会话 Sys；返回传入的 $s。',
        params => [
            '$s — 要绑定的 Rakuish::Sys 实例。',
        ],
        returns => [
            'Rakuish::Sys（原样返回传入的会话对象）。',
        ],
        notes => [
            'REPL 求值时优先使用动态变量 $*RAKUISH-SYS，会盖过这里的绑定；bind-session 主要给裸脚本 / 嵌入式宿主兜底。',
            '脚本未显式绑定时，首次调用 session() 会自动建一个以当前目录为 cwd/root 的默认 Sys。',
        ],
        example => q{bind-session(Rakuish::Sys.new(:root('/work'), :cwd('/work')));},
        related => <session>,
    ));

    @c.push(ent(
        name => 'session',
        category => '会话与内省',
        signature => 'session(--> Rakuish::Sys)',
        summary => '取当前 DSL 会话绑定的 Rakuish::Sys。',
        params => [],
        returns => [
            'Rakuish::Sys：优先 $*RAKUISH-SYS，其次 bind-session 设置的对象，最后懒建一个默认会话。',
        ],
        notes => [
            '所有 DSL 文件 / 进程短命令都通过它委托给会话级 Sys，root 校验与审计不会绕开。',
        ],
        example => q{session().cwd;},
        related => <bind-session>,
    ));

    @c.push(ent(
        name => 'commands',
        category => '会话与内省',
        signature => 'commands(--> CommandRegistry)',
        summary => '取当前会话的命令注册表（含插件注册的命令）。',
        params => [],
        returns => [
            'Rakuish::Command::CommandRegistry：优先 $*RAKUISH-COMMANDS；脚本里回退到模块级默认注册表。',
        ],
        notes => [
            '可用 ->names、->get($name).spec 等查看已注册命令。',
        ],
        example => q{commands().names;},
        related => <help>,
    ));

    @c.push(ent(
        name => 'help',
        category => '会话与内省',
        signature => 'help(Bool :$api = False --> List)',
        summary => '返回内置命令的 CommandSpec 列表（与 REPL 的 help 共用同一张命令表）。',
        params => [
            ':api — 为 True 时只返回「仅 Raku API」分组（write / open-data / stream / sql / peach…）；默认返回 shell + session + api 三组。',
        ],
        returns => [
            'List of CommandSpec；每项至少带 name，注册过的命令带完整 spec。',
        ],
        notes => [
            '这是函数形态；逐条文本用法用 `rakuish doc cmd <命令名>` 或 REPL 的 `help <命令>`。',
        ],
        example => q{help().map(*.name).grep(*.contains('data'));},
        related => <commands>,
    ));

    # ── 文件与目录 ────────────────────────────────────────────────────
    @c.push(ent(
        name => 'ls',
        category => '文件与目录',
        signature => "ls(\$p = '.', Bool :\$all = False, Bool :\$recursive = False, Int :\$max-depth, Bool :\$follow-symlinks = False --> List)",
        summary => '列出目录条目，返回 IO::Path 列表。',
        params => [
            "\$p — 路径，默认 '.'；相对路径按会话 cwd 解析并过 root 校验。",
            ':$all — 包含点开头的隐藏项，默认 False。',
            ':$recursive — 递归，默认 False。',
            ':$max-depth — 最大深度（默认递归时无限、非递归 1）。',
            ':$follow-symlinks — 递归时是否跟随符号链接，默认 False。',
        ],
        returns => [
            'List of IO::Path；路径是文件时返回只含该文件的单元素列表；不存在抛 X::Rakuish::NotFound。',
        ],
        notes => [
            '条目数受 Sys 的 max-entries 上限约束，超限抛 X::Rakuish::Limit。',
        ],
        example => q{ls('docs', :recursive).grep(*.extension eq 'md');},
        related => <ls-table glob>,
    ));

    @c.push(ent(
        name => 'ls-table',
        category => '文件与目录',
        signature => "ls-table(\$p = '.', Bool :\$all = False, Bool :\$recursive = False, Int :\$max-depth, Bool :\$follow-symlinks = False --> Table)",
        summary => '结构化列目录，返回 Rakuish::Data::Table。',
        params => [
            '参数与 ls 相同（路径 / 隐藏项 / 递归 / 深度 / 符号链接）。',
        ],
        returns => [
            'Table，固定列：name / type / size / modified / path；type 为 file / dir / symlink。',
        ],
        notes => [
            'modified 在时间源不可信时留空串，不编造时间。',
            'path 统一用 / 分隔。',
        ],
        example => q{ls-table('.').where({ .<type> eq 'file' }).sort-by('size', :reverse);},
        related => <ls>,
    ));

    @c.push(ent(
        name => 'read',
        category => '文件与目录',
        signature => join("\n",
            'read(Str $s, *@rest, *%opts)',
            "read(Rakuish::Result::Result \$r, Int :\$context = 5, Str :\$enc = 'utf-8' --> Str)",
            'read(@paths --> Str)'),
        summary => '读文件文本（支持 path:line 定位片段）、展开 seek 结果、或拼接路径列表内容。',
        params => [
            "read(Str) — 普通路径读全文；选项 :enc<'utf-8'>、:bin(False)、:max-bytes(默认 1 MiB)、:offset、:limit。",
            'read(Str) 定位语法 — path:line、path:from-to、path:line:col、path:line:col1-col2；左侧必须是真实普通文件，命中时返回带行号的上下文片段（:context 默认 5，:enc 可指定），否则回退整份读。',
            'read(Result) — 参数是 seek(...) 返回的 Result，把命中行展开成上下文片段（:context 默认 5）；配合 `seek(...) ==> read()`。',
            'read(@paths) — 读路径列表（IO::Path / Str），逐文件拼接，文件之间用 `== 相对路径 ==` 分隔。',
        ],
        returns => [
            'Str；带 :bin 的普通读返回 Blob。',
        ],
        notes => [
            '定位片段按行号惰性读，不受 read() 的整文件 1 MiB 上限影响。',
            '文本读会把 CRLF 归一成 LF；要字节精确用 cat($p, :bin)。',
            '文件超限抛 X::Rakuish::Limit，解码失败抛 X::Rakuish::Encoding；报错会提示 :bin、换 :enc、read-lines 等出路。',
        ],
        example => q{my $text = read('README.md');
my $snip = read('lib/Rakuish/DSL.rakumod:163-180');
seek('.', %(text => 'Rakuish', e => 'md', limit => 5)) ==> read();},
        related => <cat seek>,
    ));

    @c.push(ent(
        name => 'cat',
        category => '文件与目录',
        signature => "cat(\$p, Str :\$enc = 'utf-8', Bool :\$bin = False, Int :\$max-bytes, Int :\$offset, Int :\$limit)",
        summary => '整份读文件（与 read(Str) 的普通路径读同源，但不解析 path:line 定位语法）。',
        params => [
            '$p — 文件路径；相对会话 cwd 并过 root 校验。',
            ":enc — 文本编码，默认 'utf-8'；gbk / gb2312 / cp936 自动映射到 gb18030。",
            ':$bin — 返回原始 Blob，默认 False。',
            ':$max-bytes — 本次读取上限；默认继承 Sys 的 1 MiB。',
            ':$offset / :$limit — 字符或字节（:bin）切片起点与长度。',
        ],
        returns => [
            'Str；:bin 时返回 Blob。',
        ],
        notes => [
            '超过上限抛 X::Rakuish::Limit，不静默截断；大文件按行处理用 read(:offset/:limit) 或 stream。',
        ],
        example => q{cat('a.txt'); cat('bin.dat', :bin);},
        related => <read>,
    ));

    @c.push(ent(
        name => 'write',
        category => '文件与目录',
        signature => "write(\$p, \$data, Bool :\$append = False, Bool :\$atomic = True, Bool :\$mkdir = False, Bool :\$backup = False, Bool :\$bin = False, Str :\$enc = 'utf-8', Int :\$max-bytes, Int :\$line = 0, Int :\$col = 0, Bool :\$before = False --> WriteResult)",
        summary => '写文件，默认原子替换；支持追加、备份、自动建父目录和单点定位插入。',
        params => [
            '$data — Str 或 Blob（:bin）。',
            ':$append — 追加写；与 :line 定位插入互斥，且追加不宣称原子。',
            ':$atomic — 默认 True：同目录临时文件 + rename；Windows 无法覆盖时降级并如实标 atomic=False。',
            ':$mkdir — 父目录不存在时自动创建，默认 False。',
            ':$backup — 覆盖前备份为 `<path>.bak`（受 :max-bytes 限制）。',
            ':$bin / :$enc — 字节写入或文本编码（gbk 自动归一 gb18030）。',
            ':$max-bytes — 本次写入上限，默认继承 Sys 的 1 MiB。',
            ':$line / :$col / :$before — 单点定位插入：行号/列号 1-based，:col(0) 为整行级插入；:before 为 False 时插到点位后，True 插到点位前。',
        ],
        returns => [
            'Rakuish::Result::WriteResult：.path / .bytes / .atomic / .backup。',
        ],
        notes => [
            '相对路径按会话 cwd 解析；路径越过 root 抛 X::Rakuish::Bound，超限抛 X::Rakuish::Limit。',
        ],
        example => q{write('out.txt', "hello\n");
write('out.txt', "line\n", :line(2), :before(True));
write('conf.txt', "x=1\n", :backup);},
        related => <append with-lock>,
    ));

    @c.push(ent(
        name => 'append',
        category => '文件与目录',
        signature => "append(\$p, \$data, Bool :\$mkdir = False, Str :\$enc = 'utf-8', Int :\$max-bytes --> WriteResult)",
        summary => '追加写入文件（等价 write(..., :append)）。',
        params => [
            '$data — 要追加的文本或二进制。',
            ':$mkdir — 父目录不存在时自动创建。',
            ':$enc / :$max-bytes — 同 write。',
        ],
        returns => [
            'WriteResult（atomic=False）。',
        ],
        notes => [
            '追加与原子替换互斥；多进程并发「读-改-写」请用 with-lock 串行化。',
        ],
        example => q{append('log.txt', "one line\n");},
        related => <write with-lock>,
    ));

    @c.push(ent(
        name => 'with-lock',
        category => '文件与目录',
        signature => 'with-lock($p, &block, Bool :$shared = False, Bool :$non-blocking = False)',
        summary => '对独立伴生锁文件 `<path>.lock` 加劝告锁，执行回调后自动释放。',
        params => [
            '$p — 被保护的数据路径（锁文件是 $p ~ ".lock"，不锁数据文件本身）。',
            '&block — 持锁期间执行的零参回调；返回值原样返回。',
            ':$shared — True 用共享读锁，默认独占写锁。',
            ':$non-blocking — 拿不到锁立即抛 X::Rakuish::LockConflict，默认阻塞等待。',
        ],
        returns => [
            'block() 的返回值；异常也会在 LEAVE 中释放锁并继续抛出。',
        ],
        notes => [
            '锁文件故意不删除，避免两个进程各锁不同 inode。',
            '这只是劝告锁：绕过 with-lock 直接读写文件的进程不受拦；无强制锁、超时参数或死锁检测。',
        ],
        example => q{with-lock('data.json', {
    my %d = open-data('data.json') // {};
    %d<count>++;
    save-data('data.json', %d);
});},
        related => <write append>,
    ));

    @c.push(ent(
        name => 'stat',
        category => '文件与目录',
        signature => 'stat($p --> Stat)',
        summary => '读取文件/目录元信息，返回 Stat 对象。',
        params => [
            '$p — 路径；相对会话 cwd 并过 root 校验。',
        ],
        returns => [
            'Rakuish::Result::Stat：path / size / is-file / is-dir / is-symlink / readable / writable / executable / mode / modified；另有 .type（file/dir/symlink/other）与 .to-hash。',
        ],
        notes => [
            '不存在抛 X::Rakuish::NotFound；modified 取不到时保持未定义，不编造 1970 时间。',
        ],
        example => q{my $st = stat('README.md');
$st.size;
$st.modified;},
        related => <ls ls-table>,
    ));

    @c.push(ent(
        name => 'rm',
        category => '文件与目录',
        signature => 'rm($p, Bool :$recursive = False, Bool :$force = False, Bool :$dry-run = False --> Result)',
        summary => '删除文件或目录，返回 Result；不跟随符号链接。',
        params => [
            ':$recursive — 删除目录必需；符号链接只删链接本身。',
            ':$force — 目标不存在也返回 ok（no-op）。',
            ':$dry-run — 只返回将要删除的项目列表，不实际删除。',
        ],
        returns => [
            'Result：op=rm；.value 是删除项数（dry-run 时是计划路径列表）。',
        ],
        notes => [
            '拒绝删除文件系统根与会话 root（X::Rakuish::Bound）。',
            '不存在且未给 :force 抛 X::Rakuish::NotFound；目录未给 :recursive 抛 X::Rakuish::Path。',
        ],
        example => q{rm('tmp/old.log');
rm('tmp/cache', :recursive, :dry-run);},
        related => <cp mv>,
    ));

    @c.push(ent(
        name => 'cp',
        category => '文件与目录',
        signature => 'cp($from, $to, Bool :$recursive = False, Int :$max-bytes, Bool :$overwrite = False --> Result)',
        summary => '复制文件或目录，目标存在时默认拒绝覆盖。',
        params => [
            ':$recursive — 复制目录树；目录未给会抛 X::Rakuish::Path。',
            ':$max-bytes — 单文件大小上限（默认继承 Sys 的 1 MiB）。',
            ':$overwrite — 目标已存在时允许覆盖，默认 False。',
        ],
        returns => [
            'Result：op=cp；.value 是复制的文件数。',
        ],
        notes => [
            '不复制符号链接（抛 X::Rakuish::Unsupported）。',
            '目标是目录且已存在时默认抛 X::Rakuish::Exists。',
        ],
        example => q{cp('a.txt', 'b.txt');
cp('src', 'dst', :recursive, :overwrite);},
        related => <mv rm>,
    ));

    @c.push(ent(
        name => 'mv',
        category => '文件与目录',
        signature => 'mv($from, $to, Bool :$overwrite = False --> Result)',
        summary => '移动或重命名文件/目录，返回 Result。',
        params => [
            ':$overwrite — 目标文件已存在时允许覆盖（不能覆盖目录）。',
        ],
        returns => [
            'Result：op=mv；.value 是目标路径字符串。',
        ],
        notes => [
            '跨设备 rename 失败时回退为 cp + rm；复制成功但删源失败会明确返回失败。',
        ],
        example => q{mv('old.txt', 'new.txt');},
        related => <cp rm>,
    ));

    @c.push(ent(
        name => 'mkdir',
        category => '文件与目录',
        signature => 'mkdir($p, Bool :$parents = True --> Result)',
        summary => '创建目录（默认递归创建父目录）。',
        params => [
            ':$parents — 自动创建缺失的父目录，默认 True。',
        ],
        returns => [
            'Result：op=mkdir；目录已存在也返回 ok（out="已存在"）；.value 是目录路径。',
        ],
        notes => [],
        example => q{mkdir('tmp/a/b');},
        related => <rm>,
    ));

    @c.push(ent(
        name => 'glob',
        category => '文件与目录',
        signature => "glob(Str \$pattern, \$root = '.', Bool :\$all = False --> List)",
        summary => '按 glob 模式在会话目录内查找路径，返回 IO::Path 列表。',
        params => [
            '$pattern — 支持 *（不跨目录）、?、**/（任意深度）、[a-z]、{a,{b,c}} 嵌套 brace 与反斜杠转义。',
            "\$root — 起始目录，默认 '.'。",
            ':$all — 包含点开头的隐藏项，默认 False。',
        ],
        returns => [
            'List of IO::Path；大小写敏感（Windows 上也按真实大小写匹配）。',
        ],
        notes => [
            'Shell 薄层会把反斜杠当转义吃掉，需要字面反斜杠时用 Raku 的 glob(...)。',
        ],
        example => q{glob('lib/**/*.rakumod');
glob('docs/*.md');},
        related => <ls find>,
    ));

    @c.push(ent(
        name => 'seek',
        category => '文件与目录',
        signature => "seek(IO::Path(Str) \$root, %spec, Str :\$engine = '' --> Result)",
        summary => '按过滤器组合搜索文件内容/文件名/路径/扩展名，返回 Result；内容模式每行命中带 path:line:text。',
        params => [
            '$root — 搜索根（目录或单个文件）；相对会话 cwd 并过 root 校验；单文件会自动转为其父目录 + name 过滤，并把 max-bytes 抬到文件大小。',
            '%spec — 过滤器 Hash（见下方「%spec 键」）；未知键忽略，内容与文件名等过滤器按 AND 组合。',
            ':$engine — 覆盖 %spec<engine>：空串（默认）/ auto / rg / rak / builtin；auto 自动探测，后端不可用或失败时回落到内置引擎。',
        ],
        returns => [
            'Result（ok=True，op=seek）：.value 是 List of Hash，每项固定含 path / line / text / engine / score。',
            '有内容过滤时 .out 每行是 `path:line:text`；只有文件名/路径等过滤时 line=0，.out 每行是 path。',
        ],
        notes => [
            '**%spec 键**：text（内容字面；写成 /正则/ 自动按正则）、text-regex（Bool）、name（文件名）、name-regex（Bool）、path（路径）、path-regex（Bool）、glob（路径 glob）、exts（扩展名列表，自动去点并小写）、fuzzy（路径模糊匹配，不能与 text 同时用）、ignore-case（Bool，默认 True）、word（整词，Bool）、hidden（含隐藏文件，Bool）、limit（默认 200）、max-files（默认 20000）、max-bytes（每文件字节上限，默认 1 MiB）、engine（auto/rg/rak/builtin）。',
            '单文件 root 且没给 name/glob 时会自动按文件名过滤；结果 path 相对会话 cwd。',
            '`seek(...) ==> read()` 或 `read(seek(...))` 可把命中行展开为带行号的上下文片段（默认前后各 5 行）。',
            '只做固定目录/二进制/超大文件跳过；不做全文索引、不保证 rg 存在时的字节级顺序一致。',
        ],
        example => q{my $r = seek('lib', %(text => 'Rakuish', e => 'rakumod', limit => 20));
$r.value.map(*.<path>).unique;
seek('docs', %(name => '*.md', ignore-case => True)) ==> read();},
        related => <read glob>,
    ));

    @c.push(ent(
        name => 'recent',
        category => '文件与目录',
        signature => "recent(Int \$days = 7, Str \$ext = 'md', :\$path = '.', --> List)",
        summary => '列出指定目录下最近 N 天内修改过的指定扩展名文件。',
        params => [
            '$days — 天数窗口，默认 7。',
            '$ext — 扩展名（不带点），默认 md。',
            "\$path — 扫描起点，默认 '.'；递归列出。",
        ],
        returns => [
            'List of IO::Path。',
        ],
        notes => [
            '修改时间源不可信（例如 Windows 上 IO::Path.modified 返回 1970 年附近）时降级返回全部匹配文件，不编造时间。',
        ],
        example => q{recent(7, 'md', :path('docs'));},
        related => <ls seek>,
    ));

    # ── 进程与作业 ────────────────────────────────────────────────────
    @c.push(ent(
        name => 'exec',
        category => '进程与作业',
        signature => 'exec(Str $exe, *@args, :&on-out, :&on-err, *%opts --> Result)',
        summary => 'argv-only 同步执行外部程序，永不经过 shell，返回 Result。',
        params => [
            '$exe, *@args — 程序与参数数组；$、|、>、*、&&、heredoc 都按字面参数传，不做 shell 解析。',
            ':&on-out / :&on-err — 进程运行中逐块接收 stdout / stderr 字符串的回调。',
            ':%opts — 透传 Sys::Proc：:cwd(IO::Path，过 root 校验)、:%env、:in(整份 stdin)、:&in-chunks(生成器式 stdin，带背压)、:stdin-file(从文件流式喂 stdin)、:timeout-ms(默认 30000，0=不限)、:max-bytes(默认 1 MiB)。',
        ],
        returns => [
            'Result：ok / code / out / err / value / elapsed；启动失败 code=127，超时 124，取消 137。永不抛启动异常。',
        ],
        notes => [
            '子进程 cwd / env 用会话值，但只传给子进程，不改宿主 $*CWD / %*ENV。',
            ':in / :&in-chunks / :stdin-file 三者互斥，同时给多个会抛 X::Rakuish::Unsupported。',
        ],
        example => q{my $r = exec('git', 'status', '--short');
$r.ok ?? $r.out !! $r.err;
exec('find', '.', '-name', '*.raku', :on-out(-> $chunk { print $chunk }));},
        related => <tty-exec pty-exec cmd>,
    ));

    @c.push(ent(
        name => 'tty-exec',
        category => '进程与作业',
        signature => 'tty-exec(Str $exe, *@args, IO::Path :$cwd, :%env --> Result)',
        summary => '把当前 TTY 的三条标准流直通给交互式子进程（嵌套 REPL / 编辑器），无捕获、无超时。',
        params => [
            '$exe, *@args — 程序与 argv。',
            ':$cwd — 子进程 cwd（过 root 校验）；默认会话 cwd。',
            ':%env — 子进程环境；默认会话 env。',
        ],
        returns => [
            'Result：退出码 / 耗时 / exe / argv；POSIX 上还带 job-control / fg-restored / pgid 等字段。',
        ],
        notes => [
            '要求 stdin 与 stdout 都是真实 TTY；管道 / 脚本里调用返回 code=127（或抛 Unsupported，按入口），请改用 exec。',
            '子进程输出直接进终端，不进 _ / Out[n]。POSIX 做前台进程组交接；Windows / 降级路径的 Ctrl-C 归属前台子进程且引擎保持存活。',
            '退出时恢复宿主 termios（Result.value<termios-restored>）。',
        ],
        example => q{tty-exec('raku');},
        related => <exec pty-exec>,
    ));

    @c.push(ent(
        name => 'pty-exec',
        category => '进程与作业',
        signature => 'pty-exec(Str $exe, *@args, IO::Path :$cwd, :%env, Int :$timeout-ms = 30_000, Int :$max-bytes = 1_048_576, Int :$cols = 80, Int :$rows = 24, Bool :$strip-ansi = True --> Result)',
        summary => '在伪终端（PTY）里跑子进程并捕获输出，适合需要 TTY 行为的程序。',
        params => [
            '$exe, *@args — 程序与 argv。',
            ':$cwd / :%env — 同 exec（cwd 过 root 校验）。',
            ':$timeout-ms — 默认 30000；到点 kill 并返回 code=124。',
            ':$max-bytes — 捕获输出上限（剥离控制序列后的文本），默认 1 MiB。',
            ':$cols / :$rows — PTY 尺寸，默认 80×24。',
            ':$strip-ansi — 默认 True，剥离 CSI/OSC/非换行控制字符并保留文本与换行。',
        ],
        returns => [
            'Result：.out 捕获输出（stderr 已按 PTY 语义合流）；.value 带 pty / tty / pty-capable / stderr-merged / stdin-unavailable 等标记。',
        ],
        notes => [
            '需要 Rakudo ≥ 2025.12 且 Proc::Async 的 :pty 可用；不支持时返回 code=127（不静默退化成普通管道）。',
        ],
        example => q{my $r = pty-exec('python', '-c', 'print("hello")',
                 :timeout-ms(5_000), :cols(100), :rows(30));
$r.out; $r.code;},
        related => <tty-exec exec>,
    ));

    @c.push(ent(
        name => 'bg-exec',
        category => '进程与作业',
        signature => 'bg-exec(Str $exe, *@args, :$cwd, :%env --> Result)',
        summary => 'POSIX-only：在真终端后台启动作业（shell `cmd &` 语义），立即返回 job id。',
        params => [
            '$exe, *@args — 程序与 argv。',
            ':$cwd / :%env — 子进程 cwd（过 root 校验）与环境。',
        ],
        returns => [
            'Result：.value<job> 是作业 id，另有 pid / pgid / cmd / state=running；Windows 返回 code=127。',
        ],
        notes => [
            '作业表在持有终端的父进程 / Session；与捕获式后台 spawn()/jobs() 是两条线。',
            '子进程继承 fd 0/1/2，输出直接进终端，不进捕获。',
        ],
        example => q{my $r = bg-exec('tail', '-f', 'app.log');
my $id = $r.value<job>;
fg($id);},
        related => <fg bg bg-jobs>,
    ));

    @c.push(ent(
        name => 'fg',
        category => '进程与作业',
        signature => 'fg(Int $id, *%opts --> Result)',
        summary => 'POSIX-only：把后台作业带回前台并等待；Ctrl-Z 停住时归还前台返回 state=stopped。',
        params => [
            '$id — bg-exec 返回的作业 id（Result.value<job>）。',
        ],
        returns => [
            'Result；作业不存在 / 已结束 / 非 POSIX 返回 !ok（code=127）。',
        ],
        notes => [
            'Windows 返回 code=127。',
        ],
        example => q{my $r = bg-exec('vim', 'notes.md');
fg($r.value<job>);},
        related => <bg bg-exec bg-jobs>,
    ));

    @c.push(ent(
        name => 'bg',
        category => '进程与作业',
        signature => 'bg(Int $id, *%opts --> Result)',
        summary => 'POSIX-only：让已挂起（stopped）的后台作业在后台继续（SIGCONT），不切前台。',
        params => [
            '$id — 作业 id。',
        ],
        returns => [
            'Result；作业不存在 / 已结束 / 非 POSIX 返回 !ok（code=127）。',
        ],
        notes => [],
        example => q{bg($id);},
        related => <fg bg-exec bg-jobs>,
    ));

    @c.push(ent(
        name => 'bg-jobs',
        category => '进程与作业',
        signature => 'bg-jobs(--> Table)',
        summary => '列出当前真终端后台作业，返回 Table（会先收割已退出的作业）。',
        params => [],
        returns => [
            'Table，列：id / state / exe / cmd / pid / pgid / exit / since。',
        ],
        notes => [
            '与文本命令 jobs（sys.spawn 捕获式后台）不是同一个作业表；Windows 上 shell 作业表为空。',
        ],
        example => q{bg-jobs().to-text;},
        related => <bg-exec fg bg>,
    ));

    @c.push(ent(
        name => 'cmd-result',
        category => '进程与作业',
        signature => 'cmd-result(Str $line --> Result)',
        summary => '把一行 Shell/REPL 输入交给绑定会话求值，返回完整 Result（不抛命令失败）。',
        params => [
            '$line — 一行输入，例如 `ls --json .`、`! git status`。',
        ],
        returns => [
            'Result（原样返回该行的求值结果）。',
        ],
        notes => [
            '需要绑定 REPL Session（$*RAKUISH-SESSION）；纯脚本 / 独立进程里调用抛 X::Rakuish::Unsupported。',
        ],
        example => q{my $r = cmd-result('ls --json .');
$r.ok; $r.value;},
        related => <cmd>,
    ));

    @c.push(ent(
        name => 'cmd',
        category => '进程与作业',
        signature => 'cmd(Str $line)',
        summary => '把一行 Shell/REPL 输入交给绑定会话求值并返回其 value；失败抛异常。',
        params => [
            '$line — 一行输入。',
        ],
        returns => [
            '该行结果的 .value（例如 Table / List / Str）。',
        ],
        notes => [
            '失败抛 X::Rakuish::CommandFailed（带 :result）；需要不抛的完整 Result 用 cmd-result。',
            '同样只在绑定 REPL Session 的上下文可用（REPL / source 的会话脚本），纯脚本模式不可用。',
        ],
        example => q{my $t = cmd('ls --json .');
$t.where({ .<type> eq 'file' }).elems;},
        related => <cmd-result>,
    ));

    # ── 会话状态与工具 ────────────────────────────────────────────────
    @c.push(ent(
        name => 'cd',
        category => '会话状态与工具',
        signature => 'cd($p --> IO::Path)',
        summary => '切换会话工作目录（只改会话 Sys 的 cwd，不调用进程 chdir）。',
        params => [
            '$p — 目标目录；经 resolve 解析与会话 root 校验，不存在或不是目录抛异常。',
        ],
        returns => [
            'IO::Path（新会话 cwd）。',
        ],
        notes => [
            '~ / ~/x 会展开家目录；进程真实 cwd 不变，子进程 cwd 跟随会话值。',
        ],
        example => q{cd('docs');
cd('..');},
        related => <pwd cwd resolve>,
    ));

    @c.push(ent(
        name => 'pwd',
        category => '会话状态与工具',
        signature => 'pwd(--> Str)',
        summary => '返回当前会话目录的字符串形式（统一用 / 分隔）。',
        params => [],
        returns => [
            'Str。',
        ],
        notes => [],
        example => q{pwd();},
        related => <cwd cd>,
    ));

    @c.push(ent(
        name => 'cwd',
        category => '会话状态与工具',
        signature => 'cwd(--> IO::Path)',
        summary => '返回当前会话目录的 IO::Path 对象。',
        params => [],
        returns => [
            'IO::Path。',
        ],
        notes => [],
        example => q{cwd().add('docs');},
        related => <pwd cd>,
    ));

    @c.push(ent(
        name => 'resolve',
        category => '会话状态与工具',
        signature => 'resolve($p --> IO::Path)',
        summary => '按会话 cwd 解析路径、规范化并做 root / 符号链接校验，返回绝对路径。',
        params => [
            '$p — 相对或绝对路径；~ / ~/x 会展开家目录。',
        ],
        returns => [
            'IO::Path（规范化后的路径；越界抛 X::Rakuish::Bound）。',
        ],
        notes => [
            '校验包含每一级中间符号链接，不只是字符串前缀比较。',
        ],
        example => q{resolve('docs/MANUAL.md');},
        related => <cd stat>,
    ));

    @c.push(ent(
        name => 'env',
        category => '会话状态与工具',
        signature => 'env(--> Hash)',
        summary => '返回会话环境变量表的副本（Hash）。',
        params => [],
        returns => [
            'Hash（键值均为字符串；修改返回值不会改会话 env）。',
        ],
        notes => [
            'Windows 上变量名大小写不敏感，读写用同一口径。',
        ],
        example => q{env()<PATH>;},
        related => <get-env set-env unset-env>,
    ));

    @c.push(ent(
        name => 'get-env',
        category => '会话状态与工具',
        signature => 'get-env($k)',
        summary => '读取会话环境变量。',
        params => [
            '$k — 变量名；Windows 下大小写不敏感。',
        ],
        returns => [
            '变量值（Str）；不存在时返回未定义值（Any/Nil）。',
        ],
        notes => [],
        example => q{get-env('HOME');},
        related => <set-env unset-env env>,
    ));

    @c.push(ent(
        name => 'set-env',
        category => '会话状态与工具',
        signature => 'set-env($k, $v)',
        summary => '设置会话环境变量（只影响会话 env 与子进程，不改 %*ENV）。',
        params => [
            '$k — 变量名。',
            '$v — 值（按字符串使用）。',
        ],
        returns => [
            '$v。',
        ],
        notes => [],
        example => q{set-env('RAKUISH_DEBUG', '1');},
        related => <get-env unset-env env>,
    ));

    @c.push(ent(
        name => 'unset-env',
        category => '会话状态与工具',
        signature => 'unset-env($k)',
        summary => '删除会话环境变量。',
        params => [
            '$k — 变量名。',
        ],
        returns => [
            '被删除的值（不存在时为未定义值）。',
        ],
        notes => [],
        example => q{unset-env('RAKUISH_DEBUG');},
        related => <get-env set-env env>,
    ));

    @c.push(ent(
        name => 'try-op',
        category => '会话状态与工具',
        signature => 'try-op(Str $op, &body --> Result)',
        summary => '把可能抛异常的操作收敛成 Result（不向外抛）。',
        params => [
            '$op — 结果里的操作名（Result.op）。',
            '&body — 零参回调。',
        ],
        returns => [
            'Result：成功 ok=True、value=回调返回值、code=0；失败 ok=False、code=1、err=异常消息；带 elapsed。',
        ],
        notes => [],
        example => q{my $r = try-op('parse', { open-data('maybe-bad.json') });
$r.ok ?? $r.value !! $r.err;},
        related => <open-data>,
    ));

    @c.push(ent(
        name => 'echo',
        category => '会话状态与工具',
        signature => 'echo(*@args --> Str)',
        summary => '把参数用单空格拼成一个字符串并返回（不打印、不展开 $NAME）。',
        params => [
            '*@args — 任意数量的值，各自 .Str 后以空格连接。',
        ],
        returns => [
            'Str。',
        ],
        notes => [
            '与 Shell 命令 echo 不同：这里是纯函数，不做会话 env 展开，也不写 stdout。',
        ],
        example => q{my $s = echo('hello', 'world');},
        related => (),
    ));

    # ── 数据、SQL 与图表 ──────────────────────────────────────────────
    @c.push(ent(
        name => 'open-data',
        category => '数据、SQL 与图表',
        signature => q{open-data($path, Bool :$raw = False, Bool :$allow-external = False, Bool :$allow-network = False, Int :$max-bytes, Int :$timeout-ms, :%headers = {}, Str :$net-tmp, :%csv-options = {})},
        summary => '按扩展名读取本地文件或 http(s) URL，返回 Str / Hash / Table。',
        params => [
            "\$path — 本地路径或 http(s) URL；路径经会话 resolve，URL 需 :allow-network 且主机在 ~/.rakuish-config.json 的 net.hosts 白名单。",
            ':raw — 强制按文本返回，默认 False（.arrow 不支持 :raw）。',
            ':allow-external — 允许受控 DuckDB 外部读写：.parquet/.pq 必需；.csv 加此开关才做 DuckDB 类型推断并支持 :csv-options。',
            ':allow-network — 允许 URL 输入，默认 False。',
            ':max-bytes / :timeout-ms — URL 下载或读取上限 / 超时。',
            ':%headers — URL 请求头 Hash；Str :$net-tmp — URL 临时文件目录。',
            ':%csv-options — CSV 方言（仅 .csv + :allow-external）：delimiter / quote / escape / nullstr / header / skip / all-varchar。',
        ],
        returns => [
            '.json：对象数组 → Table，单对象 → Hash；.csv → Table（默认全 Str）；.arrow/.feather/.ipc → Table；.parquet/.pq → Table（需 :allow-external）；其它扩展名 → Str。',
        ],
        notes => [
            '不加 :allow-external 时 .csv 走纯 Raku 解析器、不依赖 DuckDB。',
            'DSL 版本未暴露 :max-rows（Shell 的 `open --limit N` 或 Rakuish::Data::open-data 可用）。',
            'TSV 用 stream($path, :format<tsv>)。',
        ],
        example => q{my $t = open-data('sales.csv');
my $typed = open-data('sales.csv', :allow-external);
my $semi = open-data('semi.csv', :allow-external,
                     :csv-options({ delimiter => ';', header => False }));
open-data('run.parquet', :allow-external);},
        related => <save-data to-table stream>,
    ));

    @c.push(ent(
        name => 'save-data',
        category => '数据、SQL 与图表',
        signature => q{save-data($path, $value, Bool :$pretty = True, Bool :$allow-external = False, Int :$batch-size, :%csv-options = {})},
        summary => '按扩展名把值写成 JSON / CSV / Parquet / Arrow 或纯文本。',
        params => [
            '$path — 目标路径；经会话 resolve 与 root 校验。',
            '$value — Table / Hash / 行列表 / Duckula::Frame / 标量。',
            ':$pretty — JSON 缩进，默认 True。',
            ':allow-external — .parquet/.pq 必需；.csv 加此开关才走 DuckDB COPY 并支持 :csv-options。',
            ':$batch-size — .arrow/.feather/.ipc 每个 RecordBatch 的行数（多批写）。',
            ':%csv-options — CSV 写出方言（仅 .csv + :allow-external）：delimiter / quote / escape / header / nullstr。',
        ],
        returns => [
            '常规文本路径返回 WriteResult；:allow-external 的 CSV/Parquet 与 Arrow 写出返回 True。',
        ],
        notes => [
            'Duckula::Frame 会先物化成 Table 再写盘。',
            '写 CSV 方言时 skip / all-varchar 会被明确拒绝。',
        ],
        example => q{save-data('out.json', $t);
save-data('out.csv', $t);
save-data('out.parquet', $t, :allow-external);
save-data('big.arrow', $t, :batch-size(50_000));},
        related => <open-data to-table>,
    ));

    @c.push(ent(
        name => 'to-table',
        category => '数据、SQL 与图表',
        signature => 'to-table($x --> Rakuish::Data::Table)',
        summary => '把消费值统一转成 Table：Table 原样返回、Duckula::Frame 物化、其余按行构造。',
        params => [
            '$x — Table / Duckula::Frame / Hash / 行列表（Positional of Hash/Pair/Associative）。',
        ],
        returns => [
            'Rakuish::Data::Table。',
        ],
        notes => [
            '需要手工从任意 Hash 列表造表时等价于 Rakuish::Data::Table.from-rows($x)。',
        ],
        example => q{my $t = to-table([{ a => 1 }, { a => 2 }]);
my $df = to-table($frame);},
        related => <open-data sql describe>,
    ));

    @c.push(ent(
        name => 'stream',
        category => '数据、SQL 与图表',
        signature => q{stream($x, Str :$format = '', Regex :$pattern, :@names, Bool :$allow-network = False, Int :$max-bytes, Int :$timeout-ms, :%headers = {}, :%csv-options = {} --> Stream)},
        summary => '结构化管道入口：把文本 / 文件 / Result / Table / Cursor / Hash / Frame 变成惰性记录流。',
        params => [
            '$x — URL / Str / IO::Path（文本解析）、Result（需 ok，默认按行）、Table / Cursor / Frame / Hash / Positional。',
            ":format — lines（默认）/ csv / tsv / json / jsonl / pattern；只对文本来源有意义。",
            ':pattern / :@names / :%csv-options — pattern 正则与命名捕获列、CSV 方言。',
            'URL 相关：:allow-network / :max-bytes / :timeout-ms / :%headers。',
        ],
        returns => [
            'Rakuish::Data::Stream（惰性记录序列，每条记录是 Hash）。',
        ],
        notes => [
            '惰性阶段：where / select / drop / map / add-column / limit / skip；物化阶段：sort-by / unique / count-by / group-by。',
            '出口：table / text / json / csv / lines / rows / column / count / sum / mean / min / max / each / first-row。',
            '组合：exec(程序, 参数, :format<lines|csv|tsv|json>) 边算边喂 stdin；zip / join / interleave / append / tee。',
            '一次性来源（Cursor / 子进程通道）二次消费会抛错，不静默给空。',
        ],
        example => q{stream('a,b' ~ "\n" ~ '1,2', :format<csv>).where({ .<a> eq '1' }).table;
stream(cmd-result('! find . -name "*.raku"')).count;
stream(ls-table('.')).where({ .<type> eq 'file' }).sort-by('size').table;},
        related => <open-data cmd-result>,
    ));

    @c.push(ent(
        name => 'sql',
        category => '数据、SQL 与图表',
        signature => "sql(\$source, Str \$query, Str :\$name = 't')",
        summary => '用 DuckDB 对内存 Table 执行 SQL，返回 Table。',
        params => [
            '$source — 单个 Table，或「表名 => Table」的 Hash（键即 SQL 里的表名）。',
            '$query — SQL 查询字符串。',
            ":name — 单个 Table 时在 SQL 里注册的表名，默认 't'。",
        ],
        returns => [
            'Rakuish::Data::Table。',
        ],
        notes => [
            '需要可选依赖 DB::DuckDB + Duckula；底层走 Table → 临时 Arrow IPC → Duckula → Table。',
            '$source 既不是 Table 也不是 Associative 时抛 X::Rakuish::Data。',
        ],
        example => q{sql($t, 'select kind, count(*) c from t group by 1');
sql({ a => $t1, b => $t2 }, 'select * from a join b using (k)');},
        related => <open-db describe>,
    ));

    @c.push(ent(
        name => 'describe',
        category => '数据、SQL 与图表',
        signature => 'describe($value, Int :$sample = 3 --> Table)',
        summary => '返回值的列摘要 Table（Table 走值摘要，Duckula::Frame 走 SQL 聚合，字符串表名走会话 Engine）。',
        params => [
            '$value — Rakuish::Data::Table / Duckula::Frame / 已在会话 Engine 注册的表名（Str）。',
            ':$sample — 样例值个数，默认 3（范围 0..20）。',
        ],
        returns => [
            'Table，固定列：name / type / nullable / non_null / distinct / total / sample。',
        ],
        notes => [
            '字符串表名需要先在 REPL 里 open-db(...) 注册 Engine，否则抛 X::Rakuish::Unsupported。',
            '聚合失败时对应列统计留空，不编造数字。',
        ],
        example => q{describe($t).where({ .<nullable> });
describe('sales');   # 需先 open-db(...)},
        related => <open-db sql>,
    ));

    @c.push(ent(
        name => 'chart',
        category => '数据、SQL 与图表',
        signature => "chart(\$data, Str :\$type = 'bar', Str :\$x = '', Str :\$y = '', Str :\$title = '', Str :\$out = '', Bool :\$no-open = False, Int :\$bins = 0, Int :\$limit = 0, Bool :\$text = False, Str :\$to = 'auto', Str :\$backend = 'auto' --> Str)",
        summary => '把内存中的数据画成图表：默认生成自包含 HTML 并打开浏览器；:text 返回终端 ASCII 图字符串。',
        params => [
            '$data — Table / 行数组 [{...}] / 列式 Hash { x => [..] } / 单层分类 Hash { a=>1 } / 纯数值数组；Duckula::Frame 也接受。',
            ":type — bar（默认）/ line / scatter / hist。",
            ':$x / :$y — 列名；省略时自动推断（y 取第一个数值列，x 取第一个非数值列或行号）。',
            ':$title / :$out — 标题与输出路径。',
            ':$no-open — 只生成文件，不拉起浏览器。',
            ':$bins / :$limit — 直方图分箱数（0=默认）/ 读取行数上限。',
            ':$text — True 时返回 ASCII 图 Str，不落盘、不开浏览器。',
            ":to — 输出形态：auto（默认）/ html / svg / png / dumb / text。",
            ":backend — auto / native / gnuplot / py / terminal / plotext / quickcharts；显式不可用或格式不支持时直接报错，不静默换后端。",
        ],
        returns => [
            'Str：默认是生成的 HTML/图片文件路径；:text（或文本后端 / :to<text>）返回图文本本身。',
        ],
        notes => [
            'REPL 里内存值必须写 chart($t)；`chart $t` 无括号会被 Shell 当成文件名。',
            '失败抛 X::Rakuish::Data；浏览器启动失败只 warn，文件路径照常返回。',
            'Text::Plot / gnuplot / matplotlib / plotext / Terminal::QuickCharts 都是运行期可选依赖。',
        ],
        example => q{chart($t);
chart($t, :type<line>, :x<month>, :y<amount>, :no-open);
chart($t, :text);
chart([3, 5, 4], :text, :type<hist>);},
        related => <describe>,
    ));

    @c.push(ent(
        name => 'open-db',
        category => '数据、SQL 与图表',
        signature => "open-db(\$path = ':memory:', Str :\$engine = 'duckdb', Bool :\$read-only = True, Bool :\$safe = True)",
        summary => '打开 DuckDB 或 SQLite 数据引擎，并注册为当前会话 Engine（供 describe / SQL 补全使用）。',
        params => [
            "\$path — 数据库路径，默认 ':memory:'；普通路径经会话 resolve 与 root 校验。",
            ":engine — 'duckdb'（默认）或 'sqlite'；未知值抛 X::Rakuish::Unsupported。",
            ':$read-only — 默认 True（只读）。',
            ':$safe — 默认 True（受控引擎，禁外部文件）。',
        ],
        returns => [
            '引擎对象：支持 query / execute / cursor / cursor 分批 / tables / schema / describe / begin / commit / rollback / close 等。',
        ],
        notes => [
            'duckdb 需 zef install DB::DuckDB；sqlite 需 DB::SQLite。',
            '脚本 / 非 REPL 上下文没有 $*RAKUISH-SESSION，注册步骤安静跳过，但引擎对象仍正常返回。',
            '快照不保存连接；崩溃恢复后需重新 open-db(...)。',
        ],
        example => q{my $db = open-db(':memory:', :!read-only);
$db.execute('create table t (x int)');
$db.execute('insert into t values (?)', 1);
$db.query('select * from t').to-text;
$db.close;},
        related => <sql describe>,
    ));

    # ── 并行、计时与显示 ──────────────────────────────────────────────
    @c.push(ent(
        name => 'peach',
        category => '并行、计时与显示',
        signature => 'peach(@items, &code, Int :$degree = 4 --> List)',
        summary => '并行 map：按 degree 并发处理列表，保持输入顺序返回结果。',
        params => [
            '@items — 输入列表。',
            '&code — 对每个元素调用的回调。',
            ':$degree — 并发度，默认 4（下限 1）。',
        ],
        returns => [
            'List：按输入顺序排列的映射结果。',
        ],
        notes => [
            '底层用 @items.hyper(:degree, :batch(1)).map(&code).List；回调抛异常会传给调用方。',
        ],
        example => q{my @sizes = peach(ls('docs'), { .s }, :degree(4));},
        related => <timed bench>,
    ));

    @c.push(ent(
        name => 'timed',
        category => '并行、计时与显示',
        signature => 'timed(&body, Int :$repeat = 1 --> Result)',
        summary => '计时执行回调（可重复 N 次），返回带 elapsed / value 的 Result。',
        params => [
            '&body — 零参回调。',
            ':$repeat — 重复次数，默认 1（下限 1）；只保留最后一次的返回值。',
        ],
        returns => [
            'Result：ok=True、op=timed、value=最后一次返回值、elapsed=总耗时 Duration。',
        ],
        notes => [
            '普通 sub 不是 magic；回调里的异常不会被吞，会照常抛出。',
        ],
        example => q{my $r = timed { ls('docs', :recursive) };
$r.elapsed; $r.value.elems;},
        related => <bench>,
    ));

    @c.push(ent(
        name => 'bench',
        category => '并行、计时与显示',
        signature => 'bench(&body, Int :$repeat = 5 --> Result)',
        summary => '重复计时取 min / mean / max / total，返回结构化 Result。',
        params => [
            '&body — 零参回调。',
            ':$repeat — 重复次数，默认 5（下限 1）。',
        ],
        returns => [
            'Result：op=bench；.value 是 Hash（repeat / min / max / mean / total / value），.out 是格式化摘要，.elapsed 是总耗时。',
        ],
        notes => [],
        example => q{my $r = bench({ open-data('big.csv') }, :repeat(3));
$r.value<mean>;},
        related => <timed>,
    ));

    @c.push(ent(
        name => 'display',
        category => '并行、计时与显示',
        signature => "display(\$value, Str :\$id = '')",
        summary => '在格内立即显示一个值（可多次调用）；不产生 Out[n]、不改 _。',
        params => [
            '$value — 任意值；实现 to-mime(--> Hash) 的值按 MIME 渲染，否则走内置分派。',
            ':$id — 为 update_display_data 预留，当前忽略。',
        ],
        returns => [
            'Rakuish::Display::Shown 哨兵（Session 忽略它，不占结果编号）。',
        ],
        notes => [
            'notebook 会话里收集成 display_data 帧；TTY / 管道直接写 stdout 降级文本。',
            '配套包装类：HTML / Markdown / JSON-Wrap / SVG / PNG / Latex / JS。',
        ],
        example => q{display(HTML.new('<b>重要</b>'));
display(Markdown.new("# 标题\n正文"));
display(JSON-Wrap.new({ a => 1 }));},
        related => <HTML Markdown JSON-Wrap SVG PNG Latex JS>,
    ));

    @c.push(ent(
        name => 'HTML',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'HTML.new(Str $text)',
        summary => '富文本 HTML 包装类；给 display() / notebook 输出 text/html，终端降级为去标签文本。',
        params => [
            '$text — HTML 源文本。',
        ],
        returns => [
            'HTML 实例：.text 原文；.Str / .gist 去标签、解实体、压空白的纯文本；.to-mime 给 text/html + text/plain。',
        ],
        notes => [],
        example => q{display(HTML.new('<h1>Hi</h1>'));},
        related => <display Markdown>,
    ));

    @c.push(ent(
        name => 'Markdown',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'Markdown.new(Str $text)',
        summary => 'Markdown 包装类；给 notebook 输出 text/markdown，终端按原文显示。',
        params => [
            '$text — Markdown 源文本。',
        ],
        returns => [
            'Markdown 实例：.text / .Str 原文；.to-mime 给 text/markdown + text/plain。',
        ],
        notes => [],
        example => q{display(Markdown.new("## 标题\n正文"));},
        related => <display HTML>,
    ));

    @c.push(ent(
        name => 'JSON-Wrap',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'JSON-Wrap.new($value)',
        summary => 'JSON 包装类；把任意可 JSON 化的值作为 application/json 显示。',
        params => [
            '$value — 要序列化的值（Hash / List / 标量等）。',
        ],
        returns => [
            'JSON-Wrap 实例：.value 原值；.Str 是 pretty JSON 文本；.to-mime 给 application/json（紧凑）+ text/plain（pretty）。',
        ],
        notes => [],
        example => q{display(JSON-Wrap.new({ ok => True, n => 3 }));},
        related => <display HTML>,
    ));

    @c.push(ent(
        name => 'SVG',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'SVG.new(Str $text)',
        summary => 'SVG 薄包装类；给 notebook 输出 image/svg+xml，终端只显示摘要。',
        params => [
            '$text — 完整 SVG 源文本。',
        ],
        returns => [
            'SVG 实例：.text 原文；.Str 原文；.gist 摘要；.to-mime 给 image/svg+xml + text/plain。',
        ],
        notes => [
            '可直接嵌入图表：display(HTML.new(chart-svg(...))) 或 SVG 包装。',
        ],
        example => q{display(SVG.new('<svg>…</svg>'));},
        related => <display PNG HTML>,
    ));

    @c.push(ent(
        name => 'PNG',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'PNG.new(Str $base64)',
        summary => 'PNG 薄包装类；接收已编码的 base64 字符串，给 notebook 输出 image/png。',
        params => [
            '$base64 — 已编码的 PNG base64 字符串（本类不引 Base64 依赖，需自行编码）。',
        ],
        returns => [
            'PNG 实例：.base64 原文；.Str 摘要；.to-mime 给 image/png + text/plain。',
        ],
        notes => [],
        example => q{display(PNG.new($base64));},
        related => <display SVG HTML>,
    ));

    @c.push(ent(
        name => 'Latex',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'Latex.new(Str $text)',
        summary => 'LaTeX 薄包装类；给 notebook 输出 text/latex，终端显示原文。',
        params => [
            '$text — LaTeX 源文本。',
        ],
        returns => [
            'Latex 实例：.text / .Str 原文；.to-mime 给 text/latex + text/plain。',
        ],
        notes => [],
        example => q{display(Latex.new('\frac{a}{b}'));},
        related => <display Markdown>,
    ));

    @c.push(ent(
        name => 'JS',
        kind => 'class',
        category => '并行、计时与显示',
        signature => 'JS.new(Str $text)',
        summary => 'JavaScript 薄包装类；给 notebook 输出 application/javascript，终端只显示摘要。',
        params => [
            '$text — JavaScript 代码文本。',
        ],
        returns => [
            'JS 实例：.text 原文；.Str / .gist 摘要；.to-mime 给 application/javascript + text/plain。',
        ],
        notes => [],
        example => q{display(JS.new('console.log(1);'));},
        related => <display HTML>,
    ));

    @c.List;
}

our sub dsl-names(--> List) {
    dsl-catalog().map(*.<name>).List;
}

our sub dsl-entry(Str $name --> Any) {
    my @c = dsl-catalog();
    my $hit = @c.first({ .<name> eq $name });
    return $hit if $hit.defined;
    my $lc = $name.lc;
    my $fold = @c.first({ .<name>.lc eq $lc });
    $fold.defined ?? $fold !! Nil;
}

our sub categories(--> List) {
    dsl-catalog().map(*.<category>).unique.List;
}

# ── 文本渲染（rakuish doc）────────────────────────────────────────────
our sub render-dsl-entry(%e --> Str) {
    my @o;
    @o.push('名称: ' ~ %e<name>);
    @o.push('类别: ' ~ %e<category>);
    @o.push('类型: ' ~ (%e<kind> eq 'class' ?? 'class（显示包装类）' !! 'sub（Rakuish::DSL 导出）'));
    my @sigs = %e<signature>.Str.lines;
    if @sigs.elems == 1 {
        @o.push('签名: ' ~ @sigs[0]);
    }
    else {
        @o.push('签名:');
        @o.push('  ' ~ $_ ) for @sigs;
    }
    @o.push('');
    @o.push('摘要: ' ~ %e<summary>);
    if %e<params>.elems {
        @o.push('');
        @o.push('参数 / 选项:');
        @o.push('  - ' ~ $_) for %e<params>.List;
    }
    if %e<returns>.elems {
        @o.push('');
        @o.push('返回:');
        @o.push('  - ' ~ $_) for %e<returns>.List;
    }
    if %e<notes>.elems {
        @o.push('');
        @o.push('说明 / 边界:');
        @o.push('  - ' ~ $_) for %e<notes>.List;
    }
    if %e<example>.chars {
        @o.push('');
        @o.push('示例:');
        @o.push('  ' ~ $_) for %e<example>.lines;
    }
    if %e<related>.elems {
        @o.push('');
        @o.push('相关: ' ~ %e<related>.map({ '`' ~ $_ ~ '`' }).join('、'));
    }
    @o.join("\n");
}

our sub render-dsl-index(Str $filter = '' --> Str) {
    my @c = dsl-catalog();
    my Str $f = $filter.lc.trim;
    my @use = $f.chars
        ?? @c.grep({ .<category>.lc.contains($f) || .<name>.lc.contains($f) }).List
        !! @c;
    return '' unless @use.elems;
    my @o;
    my Int $subs = @use.grep({ .<kind> eq 'sub' }).elems;
    my Int $classes = @use.grep({ .<kind> eq 'class' }).elems;
    if $f.chars {
        @o.push("DSL 导出匹配 `{$filter}`（{@use.elems} 项）");
    }
    else {
        @o.push("DSL 导出总览（{@use.elems} 项：{$subs} 个 sub + {$classes} 个包装类）");
        @o.push('');
        @o.push('来源: Rakuish::DSL（use Rakuish::DSL 或脚本模式自动加载）');
    }
    for @use.map(*.<category>).unique.List -> $cat {
        @o.push('');
        @o.push("【{$cat}】");
        for @use.grep({ .<category> eq $cat }) -> %e {
            @o.push('  ' ~ %e<name> ~ ' — ' ~ %e<summary>);
        }
    }
    @o.push('');
    @o.push('用 `rakuish doc <名字>` 查看签名 / 参数 / 返回 / 示例；`rakuish doc dsl <分类>` 可过滤。');
    @o.join("\n");
}

# ── MANUAL.md §15 生成 ────────────────────────────────────────────────
our sub manual-section(--> Str) {
    my @c = dsl-catalog();
    my @cats = categories();
    my Int $subs = @c.grep({ .<kind> eq 'sub' }).elems;
    my Int $classes = @c.grep({ .<kind> eq 'class' }).elems;
    my @o;
    @o.push('<!-- DSL-API:BEGIN -->');
    @o.push('## 15. DSL API 完整参考');
    @o.push('');
    @o.push('本节与 `lib/Rakuish/Doc.rakumod` 的文档目录同源，覆盖 `Rakuish::DSL` 的**全部 '
             ~ @c.elems ~ ' 个导出名**（' ~ $subs ~ ' 个 sub + ' ~ $classes
             ~ ' 个显示包装类）。命令行也可以查同一份目录：');
    @o.push('');
    @o.push('```bash');
    @o.push('rakuish doc dsl            # 全部导出按分类列总览');
    @o.push('rakuish doc dsl 文件       # 按分类/名字子串过滤总览');
    @o.push('rakuish doc seek           # 单个函数/类的签名、参数、返回、示例');
    @o.push('rakuish doc cmd read       # 同名 Shell 命令的用法');
    @o.push('```');
    @o.push('');
    @o.push('### 15.1 分类索引');
    @o.push('');
    @o.push('| 分类 | 导出 |');
    @o.push('|---|---|');
    for @cats -> $cat {
        my @names = @c.grep({ .<category> eq $cat }).map({ '`' ~ .<name> ~ '`' }).List;
        @o.push('| ' ~ $cat ~ ' | ' ~ @names.join('、') ~ ' |');
    }
    @o.push('');
    for @cats -> $cat {
        @o.push('### ' ~ $cat);
        @o.push('');
        for @c.grep({ .<category> eq $cat }) -> %e {
            @o.push('#### `' ~ %e<name> ~ '`');
            @o.push('');
            @o.push('```raku');
            @o.push($_) for %e<signature>.Str.lines;
            @o.push('```');
            @o.push('');
            @o.push(%e<summary>);
            if %e<params>.elems {
                @o.push('');
                @o.push('**参数 / 选项**');
                @o.push('');
                @o.push('- ' ~ $_) for %e<params>.List;
            }
            if %e<returns>.elems {
                @o.push('');
                @o.push('**返回**');
                @o.push('');
                @o.push('- ' ~ $_) for %e<returns>.List;
            }
            if %e<notes>.elems {
                @o.push('');
                @o.push('**说明 / 边界**');
                @o.push('');
                @o.push('- ' ~ $_) for %e<notes>.List;
            }
            if %e<example>.chars {
                @o.push('');
                @o.push('**示例**');
                @o.push('');
                @o.push('```raku');
                @o.push($_) for %e<example>.lines;
                @o.push('```');
            }
            if %e<related>.elems {
                @o.push('');
                @o.push('相关：' ~ %e<related>.map({ '`' ~ $_ ~ '`' }).join('、'));
            }
            @o.push('');
        }
    }
    @o.push('<!-- DSL-API:END -->');
    @o.join("\n");
}

# ── Shell / 会话命令用法 ──────────────────────────────────────────────
our sub shell-usage(Str $name --> Str) {
    my Str $u = '';
    {
        CATCH { default { } }
        require Rakuish::Sys;
        require Rakuish::REPL::Shell;
        my $sys = ::("Rakuish::Sys").new;
        my $sh  = ::("Rakuish::REPL::Shell").new(:$sys);
        $u = $sh.usage($name);
    }
    $u;
}

our sub all-command-names(--> List) {
    my @names;
    {
        CATCH { default { } }
        require Rakuish::Sys;
        require Rakuish::REPL::Shell;
        my $sys = ::("Rakuish::Sys").new;
        my $sh  = ::("Rakuish::REPL::Shell").new(:$sys);
        @names = $sh.command-names.List;
    }
    @names.List;
}

# ── 模块名列表 ────────────────────────────────────────────────────────
sub repo-root(--> IO::Path) {
    my $d = Rakuish::Roots::project-root($?FILE, 3);
    $d;
}

our sub module-names(--> List) {
    my @names;
    my $f = repo-root().add('META6.json');
    if $f.e {
        my $meta = try { from-json($f.slurp) };
        if $meta.defined && $meta<provides>.defined {
            @names = $meta<provides>.keys.List.map(*.Str).sort.List;
        }
    }
    unless @names.elems {
        my $meta = try { $?DISTRIBUTION.meta };
        @names = $meta<provides>.keys.List.map(*.Str).sort.List
            if $meta.defined && $meta<provides>.defined;
    }
    @names.sort.List;
}

# ── 模块 / 类型 / 方法内省 ────────────────────────────────────────────
my sub valid-symbol-name(Str $s --> Bool) {
    so $s ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* [ '::' <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* ]* $/;
}

my sub fetch-type(Str $name) {
    # Rakuish::* 按需 require；其他名字只查已加载符号（避免 doc 执行任意模块代码）。
    # 注意：Raku 的 require 是词法作用域的——符号查找必须和 require 在同一块里，
    # 否则 `::($name)` 会报 NoSuchSymbol（实测）。
    my $obj;
    my Bool $found = True;
    if $name.starts-with('Rakuish::') {
        {
            CATCH { default { .Bool; $found = False } }
            require ::($name);
            $obj = ::($name);
        }
    }
    else {
        {
            CATCH { default { .Bool; $found = False } }
            $obj = ::($name);
        }
    }
    if $found && $obj ~~ Failure {
        $obj.Bool;
        $found = False;
    }
    ($found, $found ?? $obj !! Nil);
}

our sub symbol-doc(Str $raw --> Hash) {
    my Str $name = $raw.trim;
    return %( :!ok, :reason("非法名字: {$name}（只允许标识符、模块名或 Type.method）"), :text('') )
        unless $name.chars;

    # 特殊：Rakuish::DSL 模块总览
    if $name eq 'Rakuish::DSL' {
        my @c = dsl-catalog();
        my @lines = (
            '名称: Rakuish::DSL',
            '类型: module（DSL 导出）',
            '文档: Rakuish::DSL 把短函数导出给 REPL / 脚本；下面是全部 ' ~ @c.elems ~ ' 个导出名。',
            '',
            '查看单个函数/类: rakuish doc <名字>',
            '查看总览:        rakuish doc dsl',
            '查看模块/类型:   rakuish doc Rakuish::Data::Table',
            '查看单个方法:    rakuish doc Rakuish::Data::Table.where',
        );
        return %( :ok, :name($name), :text(@lines.join("\n")) );
    }

    # Type.method
    if $name.contains('.') {
        my @parts = $name.split('.', 2);
        my Str $tname = @parts[0];
        my Str $mname = @parts[1];
        return %( :!ok, :reason("非法类型名: {$tname}"), :text('') )
            unless valid-symbol-name($tname);
        return %( :!ok, :reason("非法方法名: {$mname}"), :text('') )
            unless $mname ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* $/;
        my ($found, $obj) = fetch-type($tname);
        return %( :!ok, :reason("未找到类型 / 模块: {$tname}"), :text('') )
            unless $found;
        my $meth;
        {
            CATCH { default { } }
            $meth = $obj.^lookup($mname);
        }
        return %( :!ok, :reason("未找到方法: {$tname}.{$mname}"), :text('') )
            unless $meth.defined;
        my @lines;
        @lines.push('名称: ' ~ $tname ~ '.' ~ $mname);
        @lines.push('类型: ' ~ $meth.^name);
        my $sig = try { $meth.signature.gist };
        @lines.push('签名: ' ~ ($sig.defined ?? $sig !! '（不可读）'));
        my $why = try { $meth.WHY };
        @lines.push('文档: ' ~ ($why.defined && $why.Str.chars ?? $why.Str.trim !! '（无 WHY 文档）'));
        return %( :ok, :name($name), :text(@lines.join("\n")) );
    }

    return %( :!ok, :reason("非法名字: {$name}"), :text('') )
        unless valid-symbol-name($name) || $name.starts-with('&');

    my ($found, $obj) = fetch-type($name);
    unless $found {
        require Rakuish::REPL::Introspect;
        my %info = Rakuish::REPL::Introspect::introspect($name);
        return %info<ok> ?? %( :ok, :name($name), :text(%info<text>) )
                          !! %( :!ok, :reason(%info<reason>), :text('') );
    }

    my @lines;
    my Str $kind = $obj.^name;
    my Bool $instance = $obj.defined && $kind ne 'Any';
    @lines.push('名称: ' ~ $name);
    @lines.push('类型: ' ~ $kind ~ ($instance ?? '（实例）' !! '（类型对象 / 模块）'));
    my $why = try { $obj.WHY };
    @lines.push('文档: ' ~ ($why.defined && $why.Str.chars ?? $why.Str.trim !! '（无 WHY 文档）'));

    if $obj ~~ Callable {
        my $sig = try { $obj.signature.gist };
        @lines.push('签名: ' ~ ($sig.defined ?? $sig !! '（不可读）'));
    }

    my @methods = ();
    {
        CATCH { default { @methods = () } }
        @methods = try { $obj.^methods(:local).map(-> $m {
            my Str $sig = '';
            {
                CATCH { default { } }
                my $s = $m.signature.gist;
                $sig = $s if $s.defined;
            }
            $sig.chars ?? ($m.name ~ $sig) !! $m.name;
        }).sort.List } // ();
    }
    if @methods.elems {
        my Int $shown = @methods.elems min 40;
        @lines.push('');
        @lines.push('方法（' ~ @methods.elems ~ ' 个' ~
                    (@methods.elems > $shown ?? '，列前 ' ~ $shown ~ ' 个；用 rakuish doc <类型>.<方法> 查单个' !! '') ~ '）:');
        @lines.push('  ' ~ $_) for @methods.head($shown);
    }
    elsif $name.starts-with('Rakuish::') {
        @lines.push('');
        @lines.push('提示: 用 rakuish doc dsl 查看 DSL 导出；模块的导出子例程可看 `rakuish doc modules`。');
    }
    %( :ok, :name($name), :text(@lines.join("\n")) );
}

# ── 帮助文本 ──────────────────────────────────────────────────────────
our sub doc-help(--> Str) {
    q:to/HELP/.trim-trailing;
    rakuish doc —— 命令行手册（perldoc 风格）

    用法:
      rakuish doc                     本说明
      rakuish doc dsl [过滤]          DSL 导出总览；过滤可以是分类或名字子串
      rakuish doc dsl <名字>          单个 DSL 函数/类（等同 rakuish doc <名字>）
      rakuish doc <名字>              DSL 函数/类 > Shell 命令 > 模块/类型/符号
      rakuish doc cmd <命令名>        查看 Shell / 会话命令的用法文本
      rakuish doc modules             列出 Rakuish 提供的模块
      rakuish doc -l | --list         列出全部内置命令名
      rakuish doc <模块|类型>         类型/模块摘要（自动加载 Rakuish::* 模块）
      rakuish doc <类型>.<方法>       单个方法签名与文档（例: Rakuish::Data::Table.where）

    例子:
      rakuish doc dsl
      rakuish doc seek
      rakuish doc dsl 文件
      rakuish doc open-data
      rakuish doc HTML
      rakuish doc cmd read
      rakuish doc Rakuish::Data::Table
      rakuish doc Rakuish::Data::Table.where

    说明:
      · 同名项既有 DSL 函数又有 Shell 命令时，`rakuish doc read` 显示 DSL 详情；
        要看 Shell 用法写 `rakuish doc cmd read`。
      · 等价手册文档：docs/MANUAL.md §15「DSL API 完整参考」。
      · REPL 内的 `doc` 已接入同一份目录（`doc dsl [过滤]` / `doc <名字>` / `doc cmd <命令>`）：同名项先给 DSL 条目，再附 Shell 命令 usage。
    HELP
}

# ── 命令行入口 ────────────────────────────────────────────────────────
our sub run-doc(@args --> Int) {
    my @a = @args.map(*.Str).List;
    if !@a.elems {
        say doc-help();
        return 0;
    }
    my Str $first = @a[0];
    if $first eq '--help' || $first eq '-h' || $first eq 'help' {
        say doc-help();
        return 0;
    }
    if $first eq 'dsl' || $first eq '--all' {
        if @a.elems >= 2 {
            my Str $arg = @a[1];
            my $e = dsl-entry($arg);
            if $e.defined {
                print render-dsl-entry($e) ~ "\n";
                return 0;
            }
            my Str $idx = render-dsl-index($arg);
            if $idx.chars {
                print $idx ~ "\n";
                return 0;
            }
            $*ERR.say: "未找到匹配的 DSL 导出或分类: {$arg}（用 `rakuish doc dsl` 看总览）";
            return 1;
        }
        print render-dsl-index() ~ "\n";
        return 0;
    }
    if $first eq 'cmd' || $first eq 'command' {
        if @a.elems < 2 {
            $*ERR.say: '用法: rakuish doc cmd <命令名>（列出命令名: rakuish doc -l）';
            return 2;
        }
        my Str $u = shell-usage(@a[1]);
        if $u.chars {
            print $u.trim-trailing ~ "\n";
            return 0;
        }
        $*ERR.say: "未找到命令用法: {@a[1]}（用 `rakuish doc -l` 查看全部命令名）";
        return 1;
    }
    if $first eq 'modules' {
        my @mods = module-names();
        if !@mods.elems {
            $*ERR.say: '未找到模块清单（META6.json / provides 不可读）';
            return 1;
        }
        say "Rakuish 模块（{@mods.elems} 个）:";
        say '  ' ~ $_ for @mods;
        say '';
        say '用 `rakuish doc <模块名>` 查看摘要与公开方法；DSL 用 `rakuish doc dsl`。';
        return 0;
    }
    if $first eq '-l' || $first eq '--list' {
        my @names = all-command-names();
        if !@names.elems {
            $*ERR.say: '无法读取命令表（Rakuish::REPL::Shell 加载失败）';
            return 1;
        }
        say "内置命令（{@names.elems} 个）:";
        say '  ' ~ @names.join(' ');
        say '';
        say '用 `rakuish doc cmd <命令名>` 查看用法，`rakuish doc dsl` 查看 DSL 导出。';
        return 0;
    }

    # 默认：DSL > Shell 命令 > 模块/类型/符号
    if @a.elems > 1 {
        $*ERR.say: "多余的参数: {@a.skip(1).join(' ')}（用法: rakuish doc <一个主题>）";
        return 2;
    }
    my Str $name = $first;
    my $e = dsl-entry($name);
    if $e.defined {
        print render-dsl-entry($e) ~ "\n";
        my Str $u = shell-usage($name);
        if $u.chars {
            say '';
            say "提示: 同名 Shell 命令用法见 `rakuish doc cmd {$name}`。";
        }
        return 0;
    }
    my Str $u = shell-usage($name);
    if $u.chars {
        print $u.trim-trailing ~ "\n";
        return 0;
    }
    my %info = symbol-doc($name);
    if %info<ok> {
        print %info<text> ~ "\n";
        return 0;
    }
    $*ERR.say: "未找到文档: {$name}（{%info<reason>}）";
    $*ERR.say: '试试: rakuish doc dsl | rakuish doc <名字> | rakuish doc cmd <命令> | rakuish doc modules | rakuish doc --help';
    return 1;
}
