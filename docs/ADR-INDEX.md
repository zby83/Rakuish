# ADR 决策索引（1.42.0）

> **本文件是仓库内 97 份 ADR 的目录与状态真值**；条款真值仍是 [`SPEC.md`](../SPEC.md)，
> 逐条理由看各 ADR 原文。资料库另有一篇《Rakuish 0.80.0 状态与决策索引》，
> 它是外部分析文档，**不作为仓库真值源**。
>
> 更新：2026-12-26 · 版本：1.42.0 · 条目数：97

## 1. 决策总表

| ADR | 主题 | 版本 | 状态 | 一句话结论 |
|---|---|---|---|---|
| [0001](ADR-0001-raku-native.md) | 不再实现 bash / POSIX 子集 | 0.29–0.34 | Accepted | 删双栈，Raku 是唯一命令语言；v2 的 `v/` 遗骸 0.80.1 已清除 |
| [0002](ADR-0002-agent-serve.md) | Agent 多客户端服务与请求级取消 | 0.63.0 | **已撤销**（0.81.0） | 每连接独立 Sys / Engine / 审计；**Agent 线整体删除，本文仅存档**（ADR-0019） |
| [0003](ADR-0003-repl-experience.md) | Vi/Helix 模态、hints、插件 | 0.66.0 | 已实施 | 插件加载即执行本地代码，不是沙箱 |
| [0004](ADR-0004-cursor-worker.md) | 流式 Cursor 与连接级 worker 硬取消 | 0.67.0 | Accepted | `--worker` 默认关闭；超时真 kill 进程，不保证杀孙进程（V-159 / V-905） |
| [0005](ADR-0005-data-workbench.md) | CSV 受控外部读写 + Engine 元数据 | 0.68.0 | Accepted | 与 Parquet 共用 `:allow-external`，Agent 不开放（V-152）；§4 反对持久求值器 |
| [0006](ADR-0006-data-profile.md) | CSV 方言 / describe / 补全启发式 | 0.69.0 | 已接受 | 7 项方言白名单；不做 SQL AST 级补全 |
| [0007](ADR-0007-tty-passthrough.md) | 交互式子进程 TTY 直通 | 0.70 / §3.5 补于 0.72.0 / 1.5.2 简写 | 已接受 | `! --tty` 零捕获直通，`!!cmd` 是同一入口的简写（1.5.2）；`pty_exec` 是显式双开关的捕获入口，不等同实时 `tty_exec` |
| [0008](ADR-0008-input-interrupt-sql-forms.md) | 输入中断语义与 SQL 补全形态 | 0.71 | 已接受 | Ctrl-C 中断输入而非退出 REPL；`q[...]` / `sql =>` / `:sql(` |
| [0009](ADR-0009-tty-exec-sigint-contract.md) | `tty-exec` 期间 Ctrl-C 归属契约 | 0.72.3 / 0.72.4 订正 | 已接受 | 真 PTY 回归 + 交接期宿主 `termios` 快照恢复 |
| [0010](ADR-0010-job-control-feasibility.md) | job control 可行性评估 | 0.73.0 | 已实施（有边界） | `posix_spawnp` + `SETPGROUP` + `tcsetpgrp` + 自建 `waitpid`；**只到前台交接**，无 `&`/`jobs`/`fg`/`bg`/Ctrl-Z |
| [0011](ADR-0011-highlight-colors.md) | 结果着色与输入行高亮 | 0.74.0 | 已实施 | V-176 / V-177 / `t/33`；高亮只做单行词法，依赖 LineEditor 内部 |
| [0012](ADR-0012-userland-commands.md) | 用户层四项能力 + 三处订正 | 0.75.0 | 已实施 | 选项补全、`doc` 零 EVAL 内省、目录栈/书签、会话日志；顺手清掉 FEATURE-GAP 的 A1/A2/A3 |
| [0013](ADR-0013-kernel-frontends.md) | 人机共用内核与显示协议 | 0.76.0 | **部分实施，Agent 半边已作废** | `Kernel` / `Request` / `Policy` 统一 REPL 三入口；Agent 入口已删除（ADR-0019），「两者合并」不再有对象 |
| [0014](ADR-0014-console-codepage.md) | Windows 控制台码页收口 | 0.76.1 | 已实施 | 交互前切 UTF-8、退出还原；`tools/tty-cjk-win.py` |
| [0015](ADR-0015-command-table-and-cell-record.md) | 命令名单一数据源 + 输入序/格号分离 | 0.77.0 | 已实施 | `COMMAND-GROUPS` 派生全部视图；`!finish` 收口记账 |
| [0016](ADR-0016-display-bundle.md) | 展示包与格式协商 | 0.78.0 | 已实施（Agent 半边撤销） | text / markdown / json；Agent `display` 字段已删，bundle 本身保留；`html` 明确没有 |
| [0017](ADR-0017-stream-cancel.md) | 流式分帧与请求取消 | 0.79.0 | **已撤销**（0.81.0） | `stream` / `cancel` 只对 `exec` 生效；协议删除后无作用对象 |
| [0018](ADR-0018-audit-and-no-agent-scripts.md) | 统一审计 + 不给 Agent 脚本路径 | 0.79.2 / 0.80.0 | **部分撤销**（0.81.0） | V-607 与「不给 Agent 脚本路径」随 Agent 线撤销；**V-194…196 统一审计保留并成为唯一写入点** |
| [0019](ADR-0019-local-full-privilege-shell.md) | 放弃 Agent 线，做全权限本地 shell | 0.81.0 | **Accepted** | 删 Agent / Sandbox / 协议；Raku 源码直接 EVAL、`!` 直接起进程；**不设权限闸门**；审计保留 |
| [0020](ADR-0020-policy-slim.md) | Policy 只留有执行点的字段 | 0.82.0 | **Accepted** | 7 → 3（profile / allow-source / root）；删 allow-exec / read-only / allow-ops / limits —— 无执行点的声明就是牌子 |
| [0021](ADR-0021-eval-worker.md) | 求值引擎住子进程 | 0.83.0 | **Accepted** | 交互式 REPL 的 `EVAL` 在 `raku` 子进程里；`exit` / 段错误 / 死循环只带走引擎，父进程重启并如实告知状态丢失；`! --tty` 交回父进程 |
| [0022](ADR-0022-session-snapshot.md) | 会话快照：声明与纯值跨崩溃存活 | 0.84.0 | **Accepted** | 每成功格写 `%!state` + `@!decls`；崩溃重启重放声明与纯值（值按白名单数据重建，不 EVAL 快照文本）；**语句格不重放**（副作用不幂等）；资源/闭包/白名单外类型/超大值明确标失效 |
| [0023](ADR-0023-interrupt.md) | 求值期间的 Ctrl-C | 0.85.0 | **Accepted** | `Eval::Client` 在等响应时接管 SIGINT、主动 kill 引擎；归因为 `op=interrupted` / `code=130`（不是「引擎崩溃」）；清掉行编辑器的 `take-interrupt` 以免吞掉下一格 |
| [0024](ADR-0024-exec-stream.md) | `!` 的流式输出与超时选项 | 0.90.0 | **Accepted** | 终端里 `! cmd` 边跑边出（引擎发 chunk 帧、父进程打印）；`--capture` / `--timeout-ms` / `--no-timeout`；`Result.streamed` 保证不重放 |
| [0025](ADR-0025-startup-layer.md) | 启动文件 / 可编程 prompt / `set -o` | 0.90.0 | **Accepted** | `~/.rakuish/rc.raku` 在引擎里逐格执行且不占 `Out[n]`；`repl.prompt = -> {...}` 每格求值；5 个有执行点的选项（errexit / histexpand / noglob / noexpand / xtrace） |
| [0026](ADR-0026-structured-pipe.md) | 结构化管道：`Stream` 与记录喂给子进程 | 0.91.0 | **Accepted** | 惰性记录流 `stream()`（文本 / `!` 的 Result / Table / Cursor → `Seq of Hash`）；阶段方法链，惰性边界写明；`.exec` 写子进程 stdin。**不加管道语法**：`|` 属 V-901，`|>` 在 Raku 语法里不可定义 |
| [0027](ADR-0027-frontend-pager.md) | 前端分页：`explore` 的 `-- more --` 搬到父进程 | 0.92.0 | **Accepted** | 引擎只回文本、不判断分页（它的 stdout 是协议流）；`Pager.paginate` 注入读/写回调，入口按终端高度切页；`RAKUISH_PAGER=auto/always/never`（默认只给 `explore`）。真 PTY 验收接进 `tools/ci.sh` |
| [0028](ADR-0028-streaming-exec-stdin.md) | `Stream.exec` 的 stdin 流式化 | 0.93.0 | **Accepted** | `spawn` 新增 `:&in-chunks`（与 `:in` 互斥）；写一块 await 一块 = 背压，攒 16 KiB；子进程提前关 stdin 记 `in-early`、生成器抛记 `feed-error`；一次性来源的二次消费在 `exec` 调用点同步抛 |
| [0029](ADR-0029-zip-join-tee.md) | 两条流：`zip` / `join` / `tee` | 0.94.0 | **Accepted** | `zip` 按位置（默认短、`:longest` 补齐）；`join` 是 hash join（右表物化、左表惰性），`:how` 四档但**默认 left**（与 `Table.join` 一致）；`tee` 是 Unix 语义（写文件 + 透传），路径过会话 root，格式与 `exec` 共用。列命名只有 `Table.join-columns` 一份 |
| [0030](ADR-0030-interleave-append.md) | 按顺序收拢两条流：`interleave` / `append` | 0.95.0 | **Accepted** | `interleave` 交替（默认吐完长侧、`:shortest` 取短）；`append` 首尾接（同构契约，左读完才碰右）。两者每行原样、**不改列名**，不调用 `Table.join-columns`（那是合成一行时用的） |
| [0031](ADR-0031-job-control-api.md) | MoarVM 下的作业控制 API | 0.96.0 | **Accepted** | `bg-exec` / `bg-jobs` / `fg` / `bg` 是**普通 Raku 函数**，不碰 V-901；作业表建在父进程（引擎重启不丢孤儿），DSL 经 job 帧转过去；复用 ADR-0010 原语 + `wait-state`(WUNTRACED)/`signal-group`；Ctrl-Z 时 fg 归还前台不卡死；POSIX-only |
| [0032](ADR-0032-exit-linger-and-render-contract.md) | 退出残留线程消解与展示契约收口 | 0.98.2 | **Accepted** | linger guard（看门狗 `trap '' HUP` + 父子核验 + `kill -9`，退出码仍 `exit(N)`）；`Proxy.render` 只信 `rendered`（空串=刻意不展示，不再 dump 字段）；Windows NUL 的 `$*OUT.t` 误判改 CSBI 探真控制台 |
| [0033](ADR-0033-tail-follow.md) | `tail -f` 跟随：循环放父进程 | 0.99.0 | **Accepted** | 轮询跟随（0.2s，半行缓冲，截断/轮转重读）走 job 帧 `tail-follow` 在父进程跑；Ctrl-C 只停跟随（job-interactive 置停止标志，code=130），引擎不重启；`head -f` 拒绝 |
| [0034](ADR-0034-interaction-handfeel.md) | 交互手感层：建议/菜单/错误态/模糊/Ctrl-R | 0.100.0 | **Accepted** | 渲染管线「词法→语义标记→灰字建议」压在 `visible-input-field-string` 单点（宽度不变式不动）；ShiftTab 菜单打印后重画 prompt；Ctrl-R 循环历史检索（鱼式模态搜索推迟，需拥有输入循环）；补全前缀优先、零命中子序列回退 |
| [0035](ADR-0035-handfeel-followups.md) | 手感后续：逐词接受/建议来源/In·Out 引用/名字精确判定 | 0.101.0 | **Accepted** | ADR-0034 §4 五项后续落地四项：`Alt-→` 逐词接受、补全候选做灰字建议（历史优先+缓存）、`In[`/`Out[` 引用补全、引擎侧名字判定消除 listop 误标；第五项（鱼式模态+Tab-Tab）仍推迟 |
| [0036](ADR-0036-input-loop-ownership.md) | 输入循环自研评估：成本 / 触发条件 / 决策 | 0.101.0 | **Accepted（暂不实施）** | "输入循环"= 上游 `read-input` 的 `react whenever` 分发链（词法闭包不可从外部改）；三路线对比（fork / 推上游 / 近似体验），决策维持 ③；重开 ① 的五步清单与三个触发条件钉死，不许当补丁做 |
| [0037](ADR-0037-notebook-frontend.md) | Notebook 前端：协议层先于传输层 | 0.111.0 / 0.136.0 | **Accepted（协议层 0.109 / 传输层 0.111）** | `Frontend.handle(%msg) → %reply` 与 ZMQ 解耦；`text`（含 Out[n]）与 `display`（MIME 分档）分开，引擎仅按 `display:true` 计算；complete 走整行替换（cursor_start=0）；inspect 复用 `名字?`；v1 不做流式/stdin/tty/富媒体。§10（0.136.0）：`serve()` 传输回调化（V-339） |
| [0038](ADR-0038-arrow-ipc.md) | Arrow IPC 自己解析，不引 DuckDB 依赖 | 0.116.0 | **Accepted** | DuckDB 读不了 IPC 文件、Duckula 要拖原生库，所以自己解 FlatBuffers（读 500 行量级）；支持 int/float/bool/utf8/binary/date/time/timestamp/decimal；字典编码、压缩、嵌套类型一律明确拒绝；`open-data` / `save-data` 按扩展名分发，不需要 `:allow-external` |
| [0039](ADR-0039-win-job-subtree.md) | Windows 子树回收用 Job Object，不动 fg/bg | 0.117.0 | **Accepted** | 引擎归类进 job + `KILL_ON_JOB_CLOSE`：Ctrl-C / restart 走 `TerminateJobObject` 连子树一起收，宿主退出靠关句柄兜底；与 fg/bg 无关，ADR-0031 的 POSIX-only 立场不变；顺带更正 ADR-0010 §3（`CTRL_BREAK` 可定向、语义近 SIGQUIT） |
| [0040](ADR-0040-script-main-dispatch.md) | 脚本模式的 MAIN 分派交给 RUN-MAIN | 0.118.0 | **Accepted** | 不自己解析 argv，也不起子进程：在 EVAL 末尾追加 `(::('&MAIN') !~~ Failure) && RUN-MAIN(::('&MAIN'), Nil)` —— 尾巴在 EVAL 内部，`RUN-MAIN` 的 `callframe(1).my` 正好是脚本顶层（`sub USAGE` / `%*SUB-MAIN-OPTS` 都还在）；软查找避开 `Failure` 绑定与 sink 爆炸；`$*PROGRAM-NAME` 用绝对路径绕开 Rakudo 2026.11 的 USAGE 崩溃；脚本输出不捕获（否则 `exit` 前的 say 全丢）；Kernel 新增 `kind<script>`，与 `source` 共用 403 门与审计口径 |
| [0041](ADR-0041-arrow-read-via-package.md) | Arrow 读侧依赖 Arrow::IPC，写侧保留自研 | 0.118.3 | **Accepted** | 读侧 API 是「路径 → names/formats/cols」，约 90 行适配就能拿到 list/struct/map/字典；写侧的鸭子接口要 Arrow C Data 视图，Table 喂不进去，迁过去要先写 CData 导出器（更贵）。适配层把时刻还原成 DateTime/秒/Rat，失败退回字符串并标 `str`；**压缩批读前拦截**（Arrow::IPC 0.1.0 不解压也不报错，会把 `[1,2,3]` 解成 24 / 4.6e16） |
| [0042](ADR-0042-win-ctrl-c-child.md) | Windows 上 Ctrl-C 只收外部命令，不重启引擎 | 0.119.0 | **Accepted** | 引擎 spawn 后发 `child` 帧（pid），前端把它收进命令级 Job Object；Ctrl-C 只 `TerminateJobObject` 命令子树，`exec` 正常返回、终帧报 130，会话变量与 `Out[n]` 全保留。子进程收不到 `CTRL_C_EVENT`（Raku 建了独立进程组），所以「等它自己死」与「引擎侧杀」都不可行。Raku 求值（`sleep`/`loop{}`）没有子进程，仍按 ADR-0023 杀引擎；3 秒兜底防极端卡死 |
| [0043](ADR-0043-table-sql-via-duckula.md) | Table 的 SQL 计算交给 DuckDB/Duckula，交换格式用 Arrow IPC | 0.120.0 | **Accepted** | 读 `Arrow::IPC`、写自研、算 DuckDB，桥只做「Table → 临时 .arrow → read-arrow → SQL → Frame.rows」；不让 Duckula 写 IPC（0.33.1 的 `ipc-buf` 对 timestamp/date 产出坏流，pyarrow 报 Not an Arrow file、`Arrow::IPC` 段错误）；单表 `t` / 多表 `query`，只读守卫，NULL 与时间类型还原，嵌套列转 JSON 文本；顺带让写侧对嵌套列明确报错而不是静默写成 `.Str` |
| [0044](ADR-0044-arrow-read-routing.md) | Arrow 读侧按类型分流：标量走自研，嵌套走包 | 0.120.1 | **Accepted** | 实测 `decode-ipc` 5 万行慢 4.6 倍（20 s vs 4.2 s）且对越界元数据**段错误**（截断文件 rc=139，`try` 接不住）。改为先走自研（边界检查齐全），只在 `X::Rakuish::Arrow::UnsupportedType`（嵌套/字典/压缩）时回退 `Arrow::IPC`；结构错误绝不回退。顺带修 `ipc-format` 里 `my %m = try {...}` 在 try 外抛 `X::Hash::Store::OddNumber` 的怪错 |
| [0045](ADR-0045-arrow-batch-write.md) | Arrow 写侧支持多批与流式 | 0.121.0 | **Accepted** | 写入器拆成 `start/add-batch/finish`（`IpWriter`），sink 可为 `Buf` 或文件句柄：`write-ipc(:batch-size)` 多批、`write-ipc-stream(流, 路径)` 真流式（内存只留一批）。schema 首批推断后固定，`check-batch` 逐列核类型（`"abc".Int` 是 0，不核就静默写脏数据）；嵌套值、表流列不一致、空流都明确报错；落盘先写 `.part` 再 rename，失败不留半截文件；新增 `ipc-batch-count`、`save-data :batch-size`
| [0046](ADR-0046-rakudo-only.md) | 只支持标准 Rakudo，终止 rakupp 兼容线 | 0.121.1 | **Accepted** | Rakuish 是纯 Raku 模块，没有原生 ABI、也没有按实现分支的代码路径；「双后端验证」是 0.80 常驻引擎探针留下的习惯，Agent 线删除后已无驱动力。统一示例为 `! --tty raku` / `tty-exec('raku')`，注释只写结论不写实现对比；探针与旧 ADR 保留为历史证据但标注终结，不承诺在 rakupp 上可用
| [0047](ADR-0047-arrow-read-native.md) | .arrow 读侧把标量列交还给 DuckDB | 0.122.0 | **Accepted** | `open-data` 先只读 schema（file 读尾部 Footer、流读开头 64KB），类型全在白名单（int/float/bool/utf8/date/timestamp 无时区）时走 Duckula `read_arrow` + CTAS，否则原路（自研 → `UnsupportedType` 才回退 Arrow::IPC）；DuckDB 缺失或读失败静默回落；1 MB 阈值（压缩文件例外）；time/duration/tz/decimal(负值解码坏)/binary/嵌套不进白名单；50 万行 23.4 s → 13.1 s，压缩标量文件从「报错」变「能读」

| [0048](ADR-0048-display-protocol.md) | 显示协议：对象级 MIME 与 `display()` | 0.124.0 | **部分实施（P1）** | `to-mime` 鸭子类型（优先于内置分派，失败降级不抛）+ `display()`（TTY 立即输出、不占 `Out[n]`/`_`；notebook 收集成 `display_data`）+ `HTML`/`Markdown`/`JSON` 包装 + 额外 MIME 透传（`svg`/`latex` 等）。P2/P3（SVG/PNG 包装、大小上限、`display_data` 流式、`update_display_data`）仍是草案。条款 V-326…V-330，回归 t/80 |
| [0049](ADR-0049-windows-cmd-builtins.md) | Windows cmd 内建：`!` 回落到 `cmd.exe /d /c` | 0.130.0 | 已实施 | 白名单（echo/dir/type/…）+ 无同名 exe 时，把已分好的 argv 逐个 `^` 转义后交 `cmd /d /c`；`&`/`>`/`%VAR%` 仍是字面量，`!` 的 argv-only 不变；`Sys.exec` 不加这层。条款 V-332，回归 t/10 |
| [0050](ADR-0050-eval-prelude-slicing.md) | 前奏按需裁剪 | 0.131.0 | 已实施 | 别名与声明都只为「本格点名」的生成，声明按源码点名的传递闭包补齐；`use` 与运算符类声明总是重放。40 声明后每格 48–70 ms → 9–13 ms。条款 V-333，回归 t/05 |
| [0051](ADR-0051-engine-protocol-contract.md) | 引擎协议契约：版本握手与帧校验 | 0.133.0 / 0.135.0 | 已实施 | `PROTOCOL-VERSION`（独立于 `api<3>`）+ ready/请求双向握手；`result` 帧由 `EvalReply` 类定义，其余终帧由字段表校验，缺字段/未知帧抛 `X::Rakuish::Protocol`；`event=error` 折成失败 result。v2（0.135.0）：错误详情移出 result 帧，改走 `error_info` 中间帧。条款 V-335 / V-338，回归 t/41 / t/65 |
| [0052](ADR-0052-block-input-paste.md) | 块输入 paste：整段源码当一个格 | 0.139.0 | 已实施 | 会话命令 paste 读 stdin 到一行恰为 -- 或 EOF，累积成一个格再 eval-line；不动行编辑循环（ADR-0036）。is-incomplete 拒绝半个块，引擎模式下明确不可用。条款 V-342，回归 t/05 / t/37 |
| [0053](ADR-0053-cross-session-store.md) | 跨会话变量库 store | 0.139.0 | 已实施 | 会话命令 store 点名保存变量到 $*HOME/.rakuish/store.json（RAKUISH_STORE / -f 覆盖），-l / -r / -d / --clear；判定复用 Snapshot::classify，闭包/资源/超限**拒绝并给理由**；条目带声明，换会话可还原用户类实例。条款 V-343，回归 t/81 / t/37 |
| [0054](ADR-0054-error-modes-and-recall.md) | 错误分级 errors 与 recall 预填 | 0.140.0 | 已实施 | 失败格头一行给出类型（编译/运行/被拒绝，判据不看消息文本）与「第 N 格第 M 行」；`errors short\|full` 切换是否附回放帧；`recall n` 只把历史放进预填缓冲（`take-prefill` 读一次、活到下一格）并如实说明退路，不做按键注入。条款 V-344，回归 t/82 / t/37 |
| [0055](ADR-0055-path-executable-cache.md) | PATH 可执行表落盘缓存 | 0.142.0 | 已实施 | 删掉 CLI 启动预热（本机 1.1 s 扫盘就是「刚启动就卡」）；补全表改三级查找（进程内 → 磁盘，键 = 平台 + PATH + PATHEXT → 真扫描）。按 PATH 失效而非按时间，过期先给旧表后台补。条款 V-346，回归 t/10 |
| [0056](ADR-0056-engine-pipeline.md) | 引擎内管道 `! a \| b` | 0.143.0 | 已实施 | 语法糖只落 `!` 行（不经 Raku grammar）：只切引号外顶层 `\|`，stdout 串联、stderr 各段独立、退出码取末段、不实现 pipefail。段间复用 `:&in-chunks` 做 Channel 泵（背压 / 早停 / EOF 自动关 stdin），不是 dup2；Windows 整条管道一次性收养进一个 Job。条款 V-347，回归 t/83 |
| [0057](ADR-0057-parent-pipeline.md) | 父进程交互式管道 `! --tty a \| b` | 0.144.0 | 已实施 | `--tty` + 管道由父进程执行（引擎 stdin 是协议流）：仅第 0 段继承真终端，段间仍 Channel 泵，末段输出捕获进 `Result`（`streamed=False`）。无 hook / 非 TTY → 127，绝不回退引擎内；超时固定 0；Ctrl-C 整组收 Job、引擎不重启、`code=130`。协议新增 `pipe-exec` 中间帧，版本仍为 2。条款 V-348，回归 t/83 / t/41 |
| [0058](ADR-0058-process-handle-stream.md) | 进程句柄与流式 stdout（`sys.spawn`） | — | **草案**（未实施） | 公开 `sys.spawn` 返回 `Handle`，stdout 用惰性 Seq（拉模型）做背压，默认不累积、不设总超时；`wait`/`cancel` 幂等，`with-spawn` 用 `LEAVE` 兜底收尾。不做 `Supply` 数据通道、不加管道语法、不进 jobs 表。不改变 `!` 行为，协议仍 v2；**草案不预占号**：条款号与测试文件在实施时取下一个空位（0.149.0 起） |
| [0059](ADR-0059-pipe-passthrough.md) | 管道透传 `! --pipe a \| b` / `--pipefail` / `--stdin FILE` | 0.145.0 | 已实施 | `--pipe`（`-P`）末段输出不捕获、逐块直写当前进程 stdout（worker 交父进程 `pipe-exec`，单进程本地执行），`out`/`err` 为空、`streamed=True`；默认 `timeout-ms=0`，显式仍生效；`--pipe` 与 `--capture` 互斥（127）。`--pipefail` 取最右非零段，捕获式管道同样生效；`--stdin FILE` 经 `Sys.resolve` 绝对路径 + 16 KiB 分块背压。**数据层透传**：子进程 stdout 仍是管道（`isatty=0`），真终端语义仍走 `--tty`。协议 `pipe-exec` 帧加四个可选键，版本仍 2。条款 V-349，回归 t/83 |
| [0060](ADR-0060-session-split.md) | Session 拆分步：两个 role + 公开访问器 | 0.146.0 | 已实施 | `Session.rakumod` 4,304 → 4,035 行。拆出 `Session::Commands`（`!cmd-errors` + 它独占的三个属性）与 `Session::Config`（配置 / 别名 / `set -o` / hook / plugin 共 16 个方法）。**定下属性归属规则**：属性一律留 Session，role 方法走公开访问器 —— 依据是 `trusts` 在 Rakudo v2026.11 未实现、role 读类私有属性报 `Attribute %!h not declared in role R1`、而 role 读公开访问器六项全过且写回落原对象。条款 V-350，结构守卫 `t/84-session-split.t` 34 条 |
| [0061](ADR-0061-session-diagnostics-split.md) | Session 拆分第二步：诊断 / 渲染簇 role | 0.147.0 | 已实施 | `Session.rakumod` 4,035 → 3,630 行。拆出 `Session::Diagnostics`（`!cmd-explore` / `!cmd-perf` / `!cmd-tb` / `!cmd-audit` / `!cmd-log` / `!cmd-hint` / `!cmd-who` + 10 个辅助方法，共 17 个方法 / 436 行）。诊断簇经公开属性 / 访问器读写 `@.decls` / `@.out` / `@.cells` / 日志四属性 / `%.hinted` / `%.state` / `@.perf-hist` 等；`log-active` 因名字与属性 `log-on` 不同而留在 Session，`log-path` / `log-lines` 删掉手写只读方法、改由 `is rw` 属性的访问器承担（两个访问器陷阱见 ADR §3）。条款 V-351，结构守卫 `t/85-diagnostics-split.t` 50 条 |
| [0062](ADR-0062-session-persistence-split.md) | Session 拆分第三步：快照 / store 层 role | 0.148.0 | 已实施 | `Session.rakumod` 3,630 → 3,250 行。拆出 `Session::Persistence`（`!init-snapshot` / `save-snapshot` / `restore-snapshot` / `restored` + `!cmd-store` / `!store-candidates` / `!store-decl-src`，7 个方法 / 417 行）。恢复 EVAL 留在 Session 的 `!eval-in-session`：role 里 EVAL 会把用户 `my class Foo` 注册到 `…::Persistence::Foo`，快照 `.raku` 前缀剥不干净（实测）。`%!restored` 因与 `restored` 方法撞名改为公开 `%.restored-info`；`@!restore-failed` 公开。条款 V-352，结构守卫 `t/86-persistence-split.t` 41 条 |
| [0063](ADR-0063-session-cells-split.md) | Session 拆分第四步：格记录 / 导出簇 role | 0.149.0 | 已实施 | `Session.rakumod` 3,250 → 3,093 行。拆出 `Session::Cells`（`!cmd-cells` / `!render-cells-list` / `!render-cells-text` / `!render-cells-json`，4 个方法 / 162 行）。这一簇是**耦合最低的一刀**：区间内只有 3 处 `$!sys`，格表 `@.cells` 与 `$.skip-cell` 已是公开属性，唯一朝外的私有调用是 `!split-argv`（输入层，留 Session）。没有新增需要公开的状态，也没有语言层障碍。条款 V-353，结构守卫 `t/87-cells-split.t` 46 条（含 `skip-cell` 不自指的运行时断言） |
| [0064](ADR-0064-session-replay-split.md) | Session 拆分第五步：输入重放簇 role | 0.150.0 | 已实施 | `Session.rakumod` 3,093 → 2,868 行。拆出 `Session::Replay`（`!cmd-recall` / `!cmd-source` / `!cmd-paste`，3 个方法 / 267 行）。**本簇零新增公开面**：仍私有的 `$!prefill` / `$!skip-record` / `@!pending` 在求值核心里还有 4 / 5 / 9 处引用，写侧改用三个窄私有入口 `!set-prefill` / `!mark-recorded` / `!clear-pending`，读侧 `take-prefill` 留 Session。规则由此细化：属性是否公开看「外部是否该看见」，不看「role 是否需要」。条款 V-354，结构守卫 `t/88-replay-split.t` 64 条 |
| [0065](ADR-0065-session-completion-split.md) | Session 拆分第六步：补全层 role | 0.151.0 | 已实施 | `Session.rakumod` 2,868 → 2,679 行。拆出 `Session::Completion`（`completions` + `!session-name-completions` / `!method-completions` / `!completion-value` / `!resolve-type`，5 个方法 / 225 行）。**零新增公开面**：前几刀已公开 `@.out` / `@.history` / `@.decls` / `%.state` / `$.shell` / `$.engine`；类型缓存仍私有，加私有活容器入口 `!type-cache(--> Hash)`，role 用 `my %cache := self!type-cache` 绑定同一个 Hash。规则再进一步：role 要的是「能读写那块状态」，不是「那块状态对用户可见」。`error-marks` / `!known-name` / `!path-names` 留 Session（错误态标红）。条款 V-355，结构守卫 `t/89-completion-split.t` 51 条 |
| [0066](ADR-0066-session-exec-split.md) | Session 拆分第七步：`!` 命令行分发 role | 0.152.0 | 已实施 | `Session.rakumod` 2,679 → 2,376 行。拆出 `Session::Exec`（`!dispatch-bang`，343 行）：`!` 行的元选项（`--tty` / `--pipe` / `--pipefail` / `--capture` / `--stdin` / `--timeout-ms`）、Windows cmd 内建重写、引擎内管道 / 父进程管道 / 透传 / TTY 四类分支原样搬走，逻辑一行未改。退出语义用返回值表达：`Result` = 已处理，`Nil` = 不是 `!` 命令（`!=` / `!~~` 必须落回 Raku 求值）。零新增公开面（`$.sys` 8/8、`$.index` 2/15、`$.stream-out` 2/2），六个共享辅助（`!split-argv` / `!split-pipeline` / `!unclosed-quote` / `!remember` / `!strict-result` / `!emit-chunk`）留 Session。顺带修掉 `Sys::FS.follow` 轮询里 `.l` 的 Failure（每轮全套件 stderr 的 unhandled Failure 噪声）。条款 V-356，结构守卫 `t/90-exec-split.t` 63 条 |

| [0067](ADR-0067-session-command-table.md) | 会话命令改为数据驱动命令表 | 0.153.0 | 已实施 | `!eval-line-body` 里 106 行 `if` 链（22 条会话命令）改成 `SESSION-COMMANDS` 数据表（`name` / `mode` = exact &#124; argv &#124; only-argv / `alias` / `arg` = raw &#124; trim &#124; const &#124; none / `m` 方法名）+ 单个 `!dispatch-command` 分派器；表可重排（名字互不前缀）。表项存方法名字符串而非闭包 —— 探针证明 `self!"$n"(...)` 对 role 组合进来的私有方法同样可达。`set` 家族 / `名字?` / 历史替换 / `!` 分发 / shell / Raku 五段留链上。Raku 字符类 `<[ \t ]>` 不展开转义，必须写 `[ &#39; &#39; &#124; \t ]`。35 条输入与 0.152.0 逐条对比零差异。Session 2,376 → 2,352 行（82 + / 106 −），无新模块（provides 仍 55）。条款 V-357，结构守卫 t/91 159 条 |
| [0068](ADR-0068-startup-budget.md) | 启动账本与「不拆脚本通路」 | 0.154.0 | 已实施 | `rakuish -e '1+1'` 630 ms、脚本 601–608 ms、`rakuish --version` 220 ms、裸 `raku -e 1` 137–147 ms。拆账：Rakudo 启动 147 + `-Ilib` 仓库索引 186（55 个模块；site 仓库只 +40，装机态脚本约 450 ms）+ 编译 `bin/rakuish` 73 = 约 406 ms（68%），Session 自身 108 ms。方案 A（CLI 的 13 个 eager use 改按模式 require）上限 24 ms → 不做；方案 B（脚本走不经过 Session 的薄通路）省 108 ms → 否决，脚本模式的意义就是跑在同一条 Session 上（who / store / 快照 / audit / 历史 / hook / `set -o`）。预编译必须保留（关掉后 `use Result` 2,189 ms、`use CLI` >9 s）。条款 V-359 |
| [0069](ADR-0069-rakuish-duckula-boundary.md) | 与 Duckula 的边界：关系代数归 Duckula | 0.155.0 | 已实施 | 边界宪章：**Duckula 拥有关系代数，Rakuish 拥有值的表示 / 显示 / 交互 / 格式**。`Table` 冻结（不再加 `group-by` / `having` / 窗口 / `pivot` / `rolling`），需要时走 `$t.sql(...)`。空列聚合统一成 NULL（之前 `sum`/`mean` 答 0、`min`/`max` 答 `Nil`），与 SQL 同口径。SQL 报错不再按 `lines[0]` 截断：`X::Rakuish::V3` 新增可选 `hint`，`detail` 一行 + `hint` 后半（`Candidate bindings` / `LINE 1` + `^^^^`），无 hint 时 `message` 与旧版逐字相同。`Table.describe` **不改名**（跨层契约：`DSL.describe`、`Engine` 角色、REPL `describe` 命令、`t/25`、ADR-0006），两套 schema 分属 `Table` 与 `Frame`。依赖地板收成三个常量（Duckula v0.38.0 / Duckula 路径 DB::DuckDB v1.4.3 / Engine 路径 v1.3.1），清掉过期的 `0.36+` 与 `1.2.2+`。未做：`duck-type` 退役、两个 SQL 适配层合并（要上游或依赖策略决定）。`t/93` 39 条。条款 V-361。**0.155.2 补记（V-363）**：上游 v0.54.0 回应五件契约，地板 `DUCKULA-MIN-VERSION` 0.38.0 → **0.54.0**，`ipc-buf` 旧注释作废（0.53.0 已修，桥仍不写 IPC，理由改为「不新增耦合」），`t/93` 39 → 42 条（见 ADR §9） |
| [0070](ADR-0070-mixed-cell-decls-and-string-paths.md) | 混合格里的声明、字符串里的路径、可调用对象的显示 | 0.156.0 | 已实施 | 三个互不相关的体验缺口，同一种形状：跨格可见性在某条不常走的路径上没被维持。① **声明不在格首**（`my $a = 1; sub f { 42 }`）时整格不进 `@.decls` —— `!pure-decl` 的正则锚在格首，而词法声明随 EVAL 块结束消失，于是下一格报 Undeclared routine。修法：`!top-statements` 按顶层分号切（引号 / 注释 / 括号内不算边界）+ `!decls-in-cell` 逐条试 `!pure-decl` + `!put-decl` 同 key 原位替换，只在成功时写；纯声明格路径一行不动。② 字符串字面量里的路径无候选（Shell 按空白切词，`'tmp/` 不是合法前缀）：Shell 加公开 `path-completions`，Completion 加 `!string-path-prefix`（只认单引号、片段含空白放弃、SQL 上下文优先）。③ Callable 显示成空白格并打 Sub object coerced to string：Display 加 Callable 分支（小写分类词而非 `.WHAT.^name`；json 只放文本摘要）。Raku 陷阱：双引号里的花括号是块插值（… 是 stub），必须单引号拼接。provides 仍 55。条款 V-364，结构守卫 t/94 26 条 + t/92 +4 条 + t/80 +11 条 |
| [0071](ADR-0071-session-split-freeze.md) | Session 拆分到此为止 | 0.157.0 | 已实施 | 八刀把 4,304 行降到 2,425 行（2,259 行在八个 role 里），本版把「不拆」写成决定：再拆须同时满足四条（朝外零私有状态读取 / 单入口 / 有专属测试 / byte-identical）。证据是耦合测量——`!eval-raku` 285 行读 **19** 种私有属性、`!error-loc` 131 行 **17** 种，搬走等于让 role 反向拥有会话状态；渲染段 13 个属性里 6 个私有且被所有命令反向调用。八刀共 4 次回归**全部在接缝**（访问器同名 / 可调用属性 / role 的 use / 测试的环境假设），无一在搬走的逻辑里，其中只有测试环境那一类流出到 0.154.0 / 0.155.0。唯一机械干净的候选 `!scan-cell` + `!pure-decl`（450 行、0 私有属性）也明确不做。守卫 `t/95` 55 条 |
| [0072](ADR-0072-cloud-ci.md) | 云端 CI 启用 | 0.157.0 | 已实施 | 0.120.1 曾拒绝「放一个永远不会响的 YAML」；本版把问题拆成「能不能装到绿」与「GitHub 第一次跑会不会绿」两问：前者用 WSL2 + 全新 Rakudo 预编译 tarball + 新装三个依赖跑通 `bash tools/ci.sh`（等价复现），后者**仍未验证**且照实写进 ADR 与 `docs/CI.md`。决定：入口只有 `tools/ci.sh`、Rakudo 用官方 tarball（自带 zef，不用 rakubrew——未 init 时直接报错）、依赖失败不许吞、报告当制品上传、只做 Linux 一条腿。守卫 `t/96` 18 条 |
| [0073](ADR-0073-ecosystem-borrowing-and-python-bridge.md) | 借生态的三层与「只传数据」的 Python 桥 | 0.158.0 | 已实施 | 把「生态先借」落成可检验的三层：L1 进程级（`! python`，0.152.0 已有）、L2 格式级（CSV/Parquet/Arrow + DuckDB，0.118–0.134 已有）、L3 值级 + 常驻（本版新增 `Rakuish::Py`）。L3 三条硬约束：**只传数据**（对象/句柄明确拒绝且理由带类型，不做 PyCall 式代理——句柄生命周期/GC/析构顺序那一套复杂度不该进交互层）、**常驻但不猜状态**（命名空间累积，桥不维护影子状态）、**失败是一等公民**（Python 异常折成 `Result(:!ok)` 并保留异常类名，失败后 worker 仍可用）。协议是一行 JSON 一问一答；解释器与 worker 脚本都可被 `RAKUISH_PY` / `RAKUISH_PY_WORKER` 覆盖；`py-available()` 真跑一次而不是猜命令存在。没采用：对象句柄、pickle 传对象、每问起新进程、走 Arrow 传表（关系代数归 Duckula）、CI 强装 Python。守卫 `t/98` 23 条（无 Python 时整份 skip 且 `exit 0`）。同批还定下 `duck-type` 不退役（ADR-0069 §10）与 `t/97` 24 条 |
| [0074](ADR-0074-py-tables-and-images.md) | 表格与图像过桥：列式传输、pandas 硬前提、base64 与魔数 | 0.159.0 | 已实施 | L3 桥原本只过 JSON 值，于是 pandas 的 DataFrame 撞「不可 JSON 化」、matplotlib/PIL 的产物根本出不去。两条专线补上数据栈的两种货币：**表格列式传输**（`columns` + `columns-data`，与 pandas/Arrow 布局一致不转置、每列同质所以 int 回来还是 int、键只出现一次）、**图像 base64**（Jupyter 对 image/* 就要求 base64 字符串）。取舍都写在明面上：表格直传**硬前提是 pandas**（缺了就报「pip install pandas」，不退化——退化会把契约变成两套）；图像**按魔数**认 PNG/JPEG/GIF/SVG 而不看扩展名与类名，判不出来时错误里带前 8 字节。展示侧一个 `Image.to-mime` 接进 ADR-0048 P1 的既有对象协议，于是 `bundle-of(Image)` 自然多出 `image/png` 档、终端只给零 ANSI 摘要——没有新增展示分支。没采用：Arrow/Parquet 专线（大表走 L2）、无 pandas 的退化实现、data URL、终端内图像渲染、表/图句柄。守卫 `t/99` 24 条（无 Python 3 skip 24；无 pandas skip 11 后继续跑图像） |
| [0075](ADR-0075-py-arrow-and-command.md) | 大表的 Arrow 专线与 `py` 会话命令 | 0.160.0 | 已实施 | ① **Arrow 专线**：列式 JSON 对 30 万 × 10 列要转 300 万单元格，而两边都已有 Arrow（Rakuish 自研纯 Raku IPC 读写、Python 有 pyarrow）——用**文件**交换（file format 有 footer、两侧都已支持），不必给任何一侧加绑定。② **自适应让知道大小的一方决定**：新 op `table-out-auto` 在 Python 侧按真实行数选线（小表回列式 payload、大表写 .arrow），一次往返；阈值 `PY-ARROW-ROWS = 20_000` 是唯一来源（`is export`），pyarrow 缺失时恒列式（慢但不报错）。③ **空表例外**：零列表的 schema `fields` 为 null，pyarrow 报 `Unexpected null field Schema.fields`，故 `put-table` 直接分流到列式（空表没有数据要传，不为边角改全局格式）。④ **`py` 命令**（数据驱动表加一行）：`py <code>` / `py --table` / `py --image` / `py --close` / 用法；默认形态回退链 eval →（`mode=exec` 提示）exec →（不可 JSON 化）table → image，`--table`/`--image` 不回退，未知 `--flag` 给 `code 2` 用法而非 SyntaxError。代价：Session +95 行（2,425 → 2,520），`t/95` 冻结线抬到 2,600（ADR-0071 冻结的是求值核心与再拆分，不是命令面）。守卫 `t/100` 40 条 + `t/99` 增 14 条 Arrow 段 + `t/91` 165 条 |
| [0076](ADR-0076-charts-and-mime.md) | 图表生态接入与 Jupyter 显示协议：`py --mime` 收 mime 包 | 0.161.0 | 已实施 | 终端看图不是刚需；图走 ADR-0048/0074 的 mime 通路，不新增展示分支。钩子按 `_repr_mimebundle_` → 单档 `_repr_png_`/`_repr_html_`/… → `savefig` 合并（plotly 7 的 mimebundle 为空、`_repr_html_` 有 7,425 字符，实测）。`MPLBACKEND` 用 `setdefault("Agg")`；单档上限 1 MiB 记入 `dropped`。t/101 25 条。 |
| [0077](ADR-0077-cat-highlighting.md) | `cat` 对 .raku/.rakumod/.rakutest/.rakupod 着色 | 0.161.0 | 已实施 | `Highlight` 新增 `highlight-source`，代码行复用 `highlight-line`，自己只维护引号/heredoc/pod 跨行状态。三个闸门：`--color` 强制、`--no-color` 关闭、默认 `$.tty && $.color`；管道里不掺 ANSI；pod 正文不染。不变式：去 ANSI 后逐字节相等。顺带修 `cat a b` 拼成一个路径。t/102 18 条。 |
| [0078](ADR-0078-redirection.md) | `!` 行重定向 `>` `>>` `<` `2>` `2>>` `2>&1` | 0.162.0 | 已实施 | 只在 `!` 分发层、argv 分词前、顶层引号外摘出六个运算符；不实现 bash 的 fd 表，`2>&1` 与书写顺序无关（stderr 跟随 stdout 目标）。`>` / `2>` 只能写末段、`<` 只能写首段，越界 127；引号内与 `! --` 之后是字面量；`2>` 只在 token 起点识别；无反斜杠转义。目标过 `Sys.resolve`，失败 127；被重定向的流不进 `Result`。`--tty` 互斥；worker 下 `--pipe` 只重定向 stderr 无协议帧，127。`*>` / `--out` 方案记录在 ADR §4 未采用。条款 V-376，回归 t/103 42 条 + t/10 同步。 |
| [0079](ADR-0079-unicode-input-mode.md) | Ctrl-X 符号输入模式（集合/逻辑、数学/箭头/希腊、Emoji） | 1.2.0 | 已实施 | 独立输入模式而非「`\名字` + Tab」或空格展开：Ctrl-X 把当前行暂存、缓冲区换成 `\`，输入名字后 Enter/Tab 插入字符并恢复原行与原光标；Esc / Ctrl-C / 再按 Ctrl-X 取消，未知名字退回字面量 `\名字`，掩码输入拒绝进入。实现用 `decode-keyname` 改写键名（Enter/Tab 是 special action，`do-edit` 拦不到）+ `do-edit` 拦截返回提示与重画；方向键/历史键在模式内返回 `ignore` 吞掉，避免 `replace-input-field` 销毁模式字段；恢复光标必须在 `buffer.replace` 前保存 pos。符号表独立成 `Rakuish::REPL::UnicodeInput`（128 条），精确匹配优先、小写回退。回退到原生 `CLIInput` 时按 `^can` 跳过绑定。条款 V-383，回归 t/104 43 条 + t/05 / t/34 计数同步。 |
| [0080](ADR-0080-no-external-kv-store.md) | 不引入 LMDB / FastMmap / CDB 作缓存或存储后端 | 1.6.2 | Accepted | 会话热状态用内存 Hash、跨崩溃用 JSON 快照、分析走 DuckDB；LMDB 是 KV 不是列式引擎，「列清单 / 模式匹配 / 统计」本来归 DuckDB/Duckula。触发条件（>100 MB 多进程共享 KV、MVCC+范围扫描且不适合 SQL、基准证明瓶颈）出现前不引入原生依赖；届时 LMDB 也只能做可选独立包。不改行为。 |
| [0081](ADR-0081-debugger.md) | 单步调试模式（`debug <脚本>`） | 1.16.0 | 已实施（Plain + Anolis TUI） | 单步交给独立 debuggee：`raku --debug-port --debug-suspend <脚本>`，主进程与 `Eval::Server` 不改、调试期间引擎空闲。协议层复用可选运行时依赖 `MoarVM::Remote`（不进 depends），只做「带超时的同步封装 + 事件归一化 + 错误翻译」；只连 `::1`；每个请求带超时并在失败路径杀 debuggee；`p` 只读词法变量、不求值表达式；不注入会话状态。`debug` 裸用仍等价 `tb`，`tb` 去掉 `debug` 别名。新增 5 个模块，regex/grammar 调试另案。Anolis TUI 由 ADR-0083 补齐。1.23.5：引擎子进程的 REPL 里同样可用（输出走 `chunk-handler`、输入走 `input-handler`），不再以「没有可交互终端」拒绝。 |
| [0082](ADR-0082-grammar-debug.md) | grammar / regex 调试（`gprof` / `gdebug` / `rxdebug`） | 1.17.0 | 已实施 | 三个顶层命令全部跑独立子进程，不复用 ADR-0081 的单步内核：`gprof` 用 `Grammar::Profiler::Simple` + 报告模块在 `END` 打规则耗时表，`gdebug` 用 `Grammar::Debugger` 且父进程只逐行转发 stdin（`q` / EOF 退出），`rxdebug` 生成临时脚本用 `Grammar::Tracer` 整段匹配。父进程用 `$*REPO.resolve` 零副作用探测模块、不加载 `EXPORTHOW`；Rakudo 2026.11 的 `Proc::Async` 忽略 `:cwd`，故用环境变量 + `Chdir` 在 mainline 切目录。`LEAVE` 里 `!mark-recorded`，引擎 / notebook 拒绝。可选依赖不进 depends。守卫 `t/113`，命令表 26 → 29，新增第十个 role `GrammarDebug`。 |
| [0083](ADR-0083-anolis-tui.md) | debug 的 Anolis 分屏 TUI | 1.18.0 | 已实施 | Anolis 1.1.0 实测是终端模拟器库（`Screen` / `Cell` 网格），没有 widget / 布局层；因此 Tui 用它的网格模型、自己排版与 ANSI 绘制（左源码 / 右断点·栈·变量 / 底部输出与 `(dbg)`）。只实现同一个 `Debug::Frontend` role，Session 状态机与命令解释不改；`render-stop` 的视图模型新增 `script/breakpoints/frames/locals`，Plain 忽略、Tui 消费，`locals` 不额外请求协议。Anolis 仍为可选运行时依赖，缺包 / 非控制台 / 终端小于 60×14 自动降级 Plain 并提示 `zef install Anolis`。测试断言 `screen-text` 文本网格，不做 ANSI 快照。守卫 `t/112` 场景 4。 |
| [0084](ADR-0084-local-first-sync.md) | 本地优先同步层（HLC + 字段级 LWW） | 1.19.0 | 已实施（里程碑 1；中继见 ADR-0085） | 权威数据只在各设备本地 SQLite，中继只存不可变 oplog 段；每个 origin 只由自己的设备追加，因此天然单写者、纯 append，不需要租约 / fence。字段是 LWW 寄存器（`_field_hlc`），删除也是寄存器（`_row_del`），`_deleted` 由「墓碑 vs 各字段 HLC」物化，晚于墓碑的字段编辑使行复活；比较规则 `hlc > reg.hlc OR (hlc = reg.hlc AND origin > reg.origin)` 在生成端与 apply 端逐字一致。`_applied(origin, seq)` 保幂等，整批失败连带回滚；HLC 定宽 18 字符、字符串序即全序；`seq` 连续无空洞，业务写与 oplog 同事务。新增 `Clock` / `Store` / `Journal` / `Merge` 四模块与 `X::Rakuish::Sync`；`DB::SQLite` 仍为运行时可选依赖。不做租约 / 409 裁决 / 人工裁决；`Relay` 与压缩留里程碑 2。守卫 `t/114` 81 条 + `t/115` 32 条。 |
| [0085](ADR-0085-sync-relay-snapshot.md) | 同步中继与快照压缩（里程碑 2） | 1.20.0 | 已实施 | 中继是**无状态哑管道**：每个 origin 只由自己的设备追加，`seq` 从 1 连续，整批校验后落盘、重放忽略；只存不可变 op 段，不存业务状态、不租约、不裁决。本地文件布局 `meta/<hex>.json` + `log/<hex>.jsonl` + `snapshots/<hex>.json`，`<hex>` 为 origin UTF-8 字节十六进制；读取时 meta 与日志末行 `seq` 对账取最大。快照 = 全量业务状态 + 字段 HLC + 删除寄存器 + 各 origin 游标，恢复时折成 pseudo-op 交给 `Merge.apply` 并抬高 `_peer_cursor`，新设备直接走「快照 + 增量」。压缩必须先传快照，再截断 `seq <= upto`，`last_seq` 不变、`compacted_through` 单调；本地 oplog 不裁剪以保 `integrity`。协议仅 `POST/GET /log/{origin}`、`GET /origins`、`POST/GET /snapshot/{origin}`、`POST /compact/{origin}`；origin 支持 Unicode 百分号编码；无鉴权、单线程 accept，`stop` 置标志后自连唤醒。守卫 `t/116` 64 条 + `t/117` 34 条。 |
| [0086](ADR-0086-pluggable-features.md) | 可插拔功能层（注册表 + 三入口 + 懒加载） | 1.21.0 | 已实施 | 功能 = 纯数据注册表项（名字 / 命令 / 模块 / 依赖 / 默认 / 摘要），加载注册表不碰可选依赖；状态按「内置默认 < 配置 `features` 段 < `RAKUISH_FEATURES`」合并，CLI 的 `--enable` / `--disable` 只折叠成环境变量，`--features` 打印后退出。默认「增强开（chart / debug-tui / grammar-debug）、重功能关（sync / rak）」。REPL 的 `features` / `enable` / `disable` 是唯一改写配置的入口：`enable` 先 `require` 再落盘，失败回滚；`disable` 不卸载模块。命令始终留在表里，表项带 `feature`，关闭时返回 `code=2` / `op=feature` 并提示 `enable NAME`，**不静默落回 Raku**。本地插件（`config set plugins on`）不并入。守卫 `t/118` 43 条，命令表 29 → 32。 |
| [0087](ADR-0087-rak-search.md) | `rak` 搜索（三层引擎 + 备用屏小窗） | 1.22.0 | **已被 0089 取代** | 搜索能力与界面分家：`Rakuish::Search` 三层引擎（`App::Rak` 模块自动 → PATH 上的 `rak` **仅显式** `RAKUISH_RAK_ENGINE=rak` 时 → 内置 glob + 文本 / 模糊），外部层返回空即回落，模块只在探测时 `require`；内置文本大小写不敏感、`/.../` 与 `r:xxx` 走 `EVAL "rx:i:s/ … /"`（只转义 `/`），遍历跳过 VCS / `node_modules` / 虚拟环境并嗅探 NUL，默认 20,000 文件 / 1 MiB / 200 条。`Rakuish::Search::Panel` 复用备用屏与行式输入（空行重画、数字打开、`q` 退出），按 CJK 显示宽度截断，小于 40×8 或非终端时退化为 `path:line:text`。`Session/Search` 是第十一个 role，只做参数 / 前缀解析；命令归功能包 `rak`（默认关），关闭时 `code=2` / `op=feature`。1.23.2 补记：PATH 上的 `rak` 恢复自动采用，但用 `Proc::Async` + 8 秒超时（`RAKUISH_RAK_TIMEOUT`）、8 MiB 输出上限与启动失败回落，避免同名工具把会话拖死；`RAKUISH_RAK_BIN` 可指定路径。1.23.3 补记：小窗交互判定改为 `tty && (live-out || stream-out || chunk-handler.defined)`，引擎子进程里输出走 chunk 帧、输入走 `input-handler`，真实 REPL 中空查询即可进备用屏；`Panel` 输出改为可调用 sink，由调用方 `:paint` 决定绘制。1.23.4：`rak` 增加 `t:xxx` 文本前缀，与 `f:` / `r:` 对称（此前会被当成字面查询）。守卫 `t/119` 62 条，命令表 32 → 33，role 数 10 → 11。 |
| [0088](ADR-0088-sync-command.md) | `sync` 控制面命令（status / init / push / pull / snapshot / compact） | 1.23.0 | 已实施 | 1.19 / 1.20 的同步层只有 Raku API；本 ADR 把运维面接进 REPL，同时**不新增同步语义**。命令只读 `sync.db` / `sync.origin` / `sync.relay` 三个配置键，临时打开 `Store`，调 `Journal.pending` / `Relay.push` / `mark-applied`、`Relay.origins`+`pull` / `Merge.apply` / 推进 `_peer_cursor`、`Snapshot.capture`（`--out` 经 `Sys.write`）与 `put-snapshot`+`compact`。不提供业务写接口（仍走 `Journal`）、不做租约 / fence / 裁决、不阻塞 REPL（无 `sync serve`）。`DB::SQLite` 仍为运行时可选依赖，缺失时 `code=1` 并给安装提示；`sync --help` 不碰数据库。命令归功能包 `sync`（默认关）。`Session/Sync` 是第十二个 role（292 行 / 11 方法）；守卫 `t/120` 34 条，命令表 33 → 34，role 数 11 → 12。 |
| [0089](ADR-0089-seek-search.md) | `seek` 精确搜索：命令改名 + 过滤器组合语法 + rg 自动加速 | 1.24.0 | 已实施（后端选择由 0090 接管） | 取代 ADR-0087 的 `rak` 命令名（与 `App::Rak` 的可执行文件 `rak` 撞名），改叫 `seek`；功能包 `seek` 默认开（无必装依赖，rg 可选）。查询从「单串 + 前缀」升级为**过滤器组合**（AND 组合，扩展名列表内 OR）：内容 `t:文本`（字面、默认忽略大小写）/ `tr:正则` / 兼容 `r:正则`；文件名 `f:名称`（basename 字面，含 glob 元字符时按 glob）/ `fr:正则`；扩展名 `e:raku,rakumod`（大小写不敏感）；路径 `p:子串` / `pr:正则` / `g:glob`（`**` 可用）/ `z:模糊子序列`。内置引擎重写为「一次 `open(:bin)` 读入 → 同一 Buf 嗅探解码 → 整文件一次 `:g` 扫描」，去掉目录排序与逐行 IO；性能不够时自动用 PATH 上的 `rg`（`--vimgrep` + `--glob` 翻译过滤条件，8 秒超时 / 8 MiB 上限，失败或超时静默回落内置）。`-t/-f/-e/-g/-p/-z` 取下一参数，`-r/--regex`、`-F/--literal`、`-i`（默认）/ `-s`、`-w`、`-a`、`-l/--limit`（默认 200）、`--max-files`（20000）、`--max-bytes`（1 MiB）、`--engine auto\|rg\|builtin`。命令表保持 34 项（`rak` 改名 `seek`），role 数不变（`Session/Search` 改实现）；守卫 `t/119` 134 条，t/91 / t/95 / t/118 同步。1.25.0 起后端选择改由 `Search::Backend` role 承载（ADR-0090），命令与查询语法不变。 |
| [0090](ADR-0090-search-backend-role.md) | 搜索后端角色化 + `rak` 模块后端 | 1.25.0 | 已实施 | 把「rg / 内置二选一」改成 `role Rakuish::Search::Backend`（`name` / `available` / `supports` / `search`），门面 `search()` 只做选择与回落；三个实现 `Search::Builtin`（现有 `find-text` / `find-files`）、`Search::Ripgrep`（`rg-find`，只认内容搜索）、`Search::Rak`（zef:lizmat 的 `rak` 模块，纯 Raku）。后端模块一律运行时 `require`，门面不 `use`，装没装 rg / rak 都不影响加载。`rak` 后端不得编译期 `use rak`（会成为安装期硬依赖），用一次性 `EVAL 'use rak; …'` 取子程序并缓存；`:accept` 复用内置的文件 / 路径过滤规则，`:is-text` 跳二进制，`PairMatched` 的「行号 => 文本」直接映射 `path:line:text`；只承担内容搜索，纯文件名查询回落内置；无超时、hyper 下顺序不保证。`auto` 链改为 `rg > rak > builtin`，显式引擎失败静默回落。provides 90 → 94，`t/119` 165 → 203 条。 |
| [0091](ADR-0091-term-primitives.md) | 两个终端小窗共用基元 | 1.25.1 | 已实施 | `seek` 小窗（`Search::Panel`）与 Debug TUI（`Debug::Frontend::Tui`）原先各写一份宽字符区间、备用屏序列与读行逻辑，收进 `Rakuish::Term::Width`（`char-width` / `clip-width`）与 `Rakuish::Term::Screen`（`screen-enter` / `screen-leave` / `at` / `erase-line` / `erase-down` / `read-line`）。只共享基元，不合并窗口类：Anolis 仍是 Tui 的可选依赖、Panel 保持零依赖，四栏网格 vs 单列表、`%view` vs 查询这两组模型各自保留。`Data::Table` / `REPL::Keymap` 的私有 `char-width` 本次不动。provides 94 → 96，新增 `t/121` 25 条；`t/119` / `t/112` 行为不变。 |
| [0092](ADR-0092-mcp-entry.md) | MCP 接入口：本地可信 stdio 服务器 | 1.30.0 | 已实施 | ADR-0019 §5 恢复路径的窄化重开：`rakuish mcp`（JSON-RPC 2.0 / 协议 2025-06-18），调用方 = 本机用户自己启动的 MCP 客户端，与 REPL / `-e` 同一信任域，不做沙箱 / 白名单 / token；求值走 `Kernel.execute`，审计 origin=`x-mcp` 分账。7 工具（eval / repl / inspect / info / history / capabilities / snapshot）。与引擎协议不复用：独立进程、Session 直接构造。Windows 实测坑钉进 t/120：print 出 CRLF → emit 走 write(Blob)；`[ %(… ) ]` 摊成 Pair → content 必须 push 组装；帧顶层恰三键。 |
| [0093](ADR-0093-resident-backend-engine-pool.md) | 常驻后端引擎池 + 快照契约显式化 | 1.37.0 | 已实施 | 引擎池 = warm engine lease pool（一次性独占租约，不复用旧会话状态）：broker（`rakuish backend serve`）维护预热 headless `Eval::Server`，客户端 ⇄ broker 用 loopback TCP 上下行双连接、broker 只转发协议帧；`--backend` / `RAKUISH_BACKEND=1` 时交互 REPL / notebook 走池，默认仍本地引擎。粘性会话带 `backend-session`，TTL 内重连零重放；显式释放/超时销毁补货；有界 `--pool` / `--session-ttl` / `--max-sticky`。快照契约显式化：`schema-id=rakuish-snapshot/3`、`contract()` 白名单、恢复回执 `lost-reasons`；新增 `checkpoint [--script]` 立即折叠 + 可重放脚本导出。`t/130-backend.t` / `t/131-snapshot-contract.t`，命令表 35 → 36。 |
| [0094](ADR-0094-dsl-completion.md) | DSL 函数补全（名字 / 参数 / 枚举值 / 表名） | 1.39.0 | 已实施 | 新增纯函数模块 `Rakuish::REPL::DslComplete`（按需 `require`，零 EVAL）：参数表从 `Rakuish::Doc::dsl-catalog()` 的签名解析（与 `doc dsl` 同源，多签名并集，slurpy 不补），进程内缓存一次。50 个 DSL sub 名进会话名字补全（与 Shell 命令同名者仍走命令过滤，命令位保持 `ls `）。`ls(` / `:re` 补参数名（位置槽只给当前 arg 序号的占位，已写具名参数排除，具名值括号 `:type(` 沿栈上弹到真正的调用括号）；`:type<` / `:type('` / `type => '` / `:type(` 补有限枚举值（白名单：chart `type`/`to`/`backend`、open-db `engine`、seek `engine`、stream `format`，`:type(` 自动补单引号）；`describe('表名` 取会话 Engine 表名（复用 `SqlComplete::table-names`，排在字符串路径补全之前）。字符串/嵌套/`!` 行/非 DSL 调用一律不接管。不做实时签名 hint（编辑器回调面不够）。`t/134-dsl-complete.t` 59 条；既有补全测试全绿；provides 加入 `Rakuish::REPL::DslComplete`。 |
| [0095](ADR-0095-interaction-smoothness.md) | 交互手感治理（按键路径零扫描 / 后台让路 / 编译预热） | 1.40.0 | 已实施 | 三条假死真凶逐一定位并拆掉：① `Session.!path-names`（error-marks 每键必经）同步扫 PATH 实测 1.7–1.8 s → 新增 `Shell.path-executables-cached()` 非阻塞快路径（内存→盘缓存命中即答，冷则后台扫一轮、本次空表即返；`path-scan` 4 目录一批削峰）；② OptTable 后台 --help 扫描 8 并发/1200 预算抢 CPU → 2 并发/300 预算 + 活动时钟 `note-activity`/`wait-idle`（每批前等用户停手 0.8 s，封顶 6 s）；③ DslComplete/Methods/Highlight 等「第一次 Tab 才 require」冷缓存一次 12 s → `Eval::Server` ready 帧后 `prewarm-completion()`（本线程，`RAKUISH_NO_COMPLETE_PREWARM=1` 可关）。补全目录候选加 1.5 s 短缓存（Shell 命令执行即整表作废；不用 mtime 判旧——Windows stat 6 ms 比省下的还贵）。不引入独立 LSP 进程（状态全在引擎会话内存，复制即第二种假死）；语言服务留 Reku LSP 经 `Rakuish::Lsp` 挂载。`t/135-repl-smoothness.t` 16 条；bench 逐键 ≤50 ms。 |
| [0096](ADR-0096-symbol-snapshot-highlight.md) | 符号快照补全与函数/类型高亮（不接独立 LSP） | 1.41.0 | 已实施 | 不引入 LSP 进程，把 bpython 式「内存查表」落到双进程架构：① P0 止血——声明名按首冒号后取全名修连字符/`::` 补全（顺带修 `Parse.pure-decl` 用 `$t.index('{')` 把签名默认值 `'{a, b}'` 当体起点、截断 `<src>` 导致后续每格 prelude 编译失败的存量 bug，改 `find-body-open` 跳过引号/括号嵌套）；Keymap marks 按 `(buffer, 续行源码)` 缓存，纯光标移动零 provider 调用；`path-exists` 加 1.5 s TTL（key 含 cwd、上限 512）。② P1 快照——101 个 `CORE-SUB-NAMES` 单一真值直接进补全，签名摘要进程内一次批量内省（读 `.candidates`）；单行 `use` 在成功格声明插回后于主线程 `do` 内枚举 `MY::.keys` 收导出 sub（按 src 成败各记一次），进补全与 `!known-name`；用户 `sub` 签名从 `<src>` 零 EVAL 词法截取。③ 协议与 UI——新增 `symbols` 终帧（`gen/items`，协议仍 v2），TTY 在引擎就绪与每格后安全点同步到父侧 `%SYM-KINDS`；`highlight-line` 加 `:sym-kinds`（`sub`→`b-cyan`、`type`→`b-green`，关键字优先、错误 `@cover` 最高、`strip-ansi`/宽度不变式），按键路径零 EVAL。`t/136` 62 条、`t/41` 111 条、真 PTY 13/13。 |
| [0097](ADR-0097-use-integrity-and-prefix-marks.md) | P1.5 手感收尾与 `use` 声明完整性 | 1.42.0 | 已实施 | ① 行尾未敲全的首词若是已知名字严格前缀（CORE/use/会话声明/Shell 命令内存池）暂不标 command 红，敲出空格即恢复原标红；纯函数 `error-marks` 加可选 `prefix-of-known` 默认 False 不动 V-280。② 修两个存量会话级 bug：EVAL 前把 `collect-uses` push 进 `@.decls` 且混合格失败不回滚导致 `use No::Such; say 42` 失败后下一格 `1+1` 也编译失败（改为仅 `$ok` 时 `!put-decl`）；`scan-cell` 把 `use Foo\n :tag;` 在第一行后强插 `;`、`index(';')` 把 `:tags<;>` 截成残句（改 `use-semi-pos` 与 `use-continues-after`），`collect-uses` 按语句收完整多行 `use`，`!collect-use-syms` 放开换行限制。③ `symbols` 在 `gen` 未变时 Server 回 `items: []`（协议仍 v2，`Session.symbol-snapshot` 公开方法仍返全量），`CLI` 只收非空 `items`，Server `$last-sym-gen` 随进程重置保证重启后必回全量。④ 父侧缓存 `%SYM-SIGS` 与 `symbol-sig($name)`（指纹含 kind+sig），备后续菜单签名与提示。`t/137` 46 条、`t/41` 112 条、`t/136` 62 条。 |

## 2. 决策演变链

| 阶段 | 输入 | 决策 | 结果 |
|---|---|---|---|
| 0.122.1 | `decimal` 被挡在快路外，因为经 DuckDB 读出来是错的 | `decimal` 进白名单（V-318 补充 / ADR-0047） | 根因不在 Duckula 而在 `DB::DuckDB::ColumnView.int64`：128 位拼装没做补码扩展，负值变天文数字。DB::DuckDB 1.3.1 按补码修好后两路逐值一致；t/78 与 DB::DuckDB `t/03` 各加一条负数断言 |
| 0.122.0 | .arrow 读侧仍是纯 Raku 解码，数据要进 SQL 又被 DuckDB 反向装一遍；50 万行 23.4 s，压缩文件直接报错 | 标量列交给 DuckDB（V-318 / ADR-0047） | 只读 schema 判白名单 → Duckula `read_arrow` + CTAS；白名单外原路不变；1 MB 阈值，压缩文件例外；50 万行 13.1 s，压缩标量可读；t/78 35 条两路逐值比对 |
| 0.121.1 | 文档/注释/示例里到处拿 rakupp 当第二参照物，看起来像还要维护双后端 | 只支持标准 Rakudo（V-317 后续 / ADR-0046） | 单一运行时：示例统一 `raku`、注释去掉实现对比、README 明写只支持 Rakudo；探针与旧 ADR 标注历史归档；无行为变化 |
| 0.121.0 | 写 Arrow 只会整表 → 一个批 → 一份 Buf：大表峰值内存翻倍，且没有失败保护 | 多批 / 流式写（V-317 / ADR-0045） | 写入器拆成 `IpWriter.start/add-batch/finish`，sink 可为 `Buf` 或文件句柄：`write-ipc(:batch-size)` 多批、`write-ipc-stream(流, $path)` 边拉边写（内存只留一批，行流/表流都收）；schema 首批推断后固定，逐列核类型防 `"abc".Int == 0` 的静默脏数据；嵌套值、表流列不一致、空流明确报错；落盘先写 `.part` 再 rename，失败不留半截；5 万行单批 2.65 s vs 10 批 2.70 s（多批几乎零开销），50 万行流式 100 批 23.9 s / 14.9 MB；t/77 46 条 |
| 0.120.1 | 读侧全交给 `Arrow::IPC`：标量文件慢 4.6 倍，坏文件直接段错误 | Arrow 读侧分流（V-316 / ADR-0044） | 自研读入器先跑（4.2 s/50k），只在 UnsupportedType 时回退包；坏字节挡在会崩的解析器之外；新增 `X::Rakuish::Arrow::UnsupportedType`；t/74 +8 条 |
| 0.120.0 | Arrow 能读能写，但 `Table` 只能 `where`/`select`，做不了聚合、窗口、多源 join | Table 上跑 SQL（V-315 / ADR-0043） | Table → 临时 Arrow IPC → Duckula `read-arrow` → DuckDB SQL → `Frame.rows` + `dtypes` → Table；单表 `$t.sql()` / `sql($t, …)`、多表 `sql({a => $t1, …}, …)`（模块层 `Duck::query`）；只读守卫、时间/NULL 还原、嵌套转 JSON；不碰 Duckula 有问题的 `ipc-buf`；写侧对嵌套列改为明确报错 |
| 0.119.0 | Windows 上按 Ctrl-C 中断 `!` 命令会杀掉并重启引擎（4~5 秒、丢会话，重启窗口里输入错位） | Ctrl-C 只收外部命令（V-314 / ADR-0042） | 引擎 spawn 后发 `child` 帧（pid），前端把命令收进独立 Job Object；Ctrl-C 只 `TerminateJobObject` 命令子树，`exec` 正常返回、终帧 code=130，变量与 `Out[n]` 保留；子进程收不到 `CTRL_C_EVENT`（独立进程组），所以「等它自己死」不可行；3 秒兜底才杀引擎；`! --tty` 与 Raku 求值路径不变；真控制台三场景探针 |
| 0.118.3 | Arrow IPC 已被抽成独立包 `Arrow::IPC` 0.1.0（支持嵌套/字典），Rakuish 里那份成了重复实现 | 读侧依赖包、写侧保留自研（V-313 / ADR-0041） | `open-data` 的 `.arrow` 走 `decode-ipc` + 约 90 行 Table 适配：list/struct/map/字典立刻可用；时刻还原成 DateTime、时长按原单位、decimal 给 Rat，还原失败退回字符串并标 `str`；**压缩批读前拦截**（包会静默解成垃圾）；写侧仍 `write-ipc-file`（包的写侧要 Arrow C Data 视图，迁过去更贵）；META6 增依赖 `Arrow::IPC:ver<0.1.0+>`；t/74 34 条 |
| v2 → v3 | 两套语言、两套执行栈，7 个 P0 | ADR-0001 整体删双栈 | Raku 唯一命令语言 |
| 0.118.0 | `rakuish 文件 参数` 只跑顶层语句，`sub MAIN` 永远不被调用 | 脚本模式 MAIN 分派（V-311 / ADR-0040） | 把 EVAL 里的 `&MAIN` 显式交给 Rakudo 的 `RUN-MAIN`（尾巴追加在 EVAL 内部，`callframe(1).my` = 脚本顶层）；参数解析 / 强转 / multi / `--help` / `sub USAGE` / 退出码与 `raku 文件` 一致；`$*PROGRAM-NAME` 用绝对路径绕开 2026.11 的 USAGE 崩溃；脚本输出直通（`exit` 前的 say 不丢）；`source` 不上分派（用法错误会 exit 2 杀掉引擎）；t/72 42 条 |
| 0.117.0 | 引擎被杀后它起的命令与孙进程成孤儿（V-905） | Windows 子树回收（V-309 / ADR-0039） | `Rakuish::Sys::WinJob`：建 job + `KILL_ON_JOB_CLOSE` + `AssignProcessToJobObject`，三条杀引擎的路径统一走 `TerminateJobObject`；平铺 144 字节结构体（嵌套 CStruct 的 nativesizeof 算错会静默失效）；同时更正 ADR-0010 §3 的 Ctrl 事件结论并实测（CTRL_C 不可定向 / CTRL_BREAK 可定向，近 SIGQUIT）；resize 仍轮询；t/71 17 条（POSIX skip） |
| 0.116.0 | 二进制表格数据没法跟 pandas / polars 交换 | Arrow IPC 读写（V-308 / ADR-0038） | 纯 Raku 解 FlatBuffers（文件 + 流两种模式）；读 int/float/bool/utf8/binary/date/time/timestamp/decimal，写 int64/double/bool/utf8/timestamp[ms]；字典编码与压缩明确报错；`.arrow`/`.feather`/`.ipc` 接进 open-data/save-data，不走 `:allow-external`；t/70 68 条断言（夹具由 pyarrow 生成后提交） |
| 0.115.0 | 会话跑过什么只有人读的日志，没法重放也没法喂给别的工具 | 格记录与导出（V-307） | `!finish` 是唯一记账点（seq/index/input/ok/op/code/ms），`log-line` 补 rendered；`cells` 不带参数列记录、`--text` 导出可重放脚本（每格补 `;` + `no worries;`，`rakuish 文件` 与 `source 文件` 两种重放都验过）、`--json` 给 `rakuish-cells@1`；名字不叫 `export`（Shell 的 `export FOO=1` 已占，t/10 会红） |
| 0.114.0 | 想在会话里跑脚本并共享状态，`rakuish 文件` 却是一次性进程 | `source` 命令（V-306） | 逐行喂 `eval-line`（整份当一个 cell 会丢掉脚本里的 `sub` —— 纯声明持久化只在「一格恰好一条声明」时生效）；`@*ARGS` / `$*PROGRAM` 注入后还原；脚本内部的行不占 `Out[n]` / history；错误按 `文件:行` 且不中止；`sub MAIN` 在给参数时按位置参数调用；名字不用 `run`（Raku 自带 sub） |
| 0.113.0 | notebook 只能一问一答，前端不知道内核死活 | 服务端主动推送（V-305 / ADR-0037 §9） | 帧按字段分：带 `op` 是响应、带 `event` 是推送；`busy`/`idle` 包住 execute（idle 在响应后），`engine` 帧报崩溃/重启/快照恢复；请求 `id` 原样回显；空闲期死亡靠 250ms 看门狗线程；顺带修好 `Client.alive` 的 `=:=`（容器同一性）判据 |
| 0.112.0 | 说不清某类前端跑过什么 | 按 origin 分账（V-303 / ADR-0018） | `valid-origin` 约束 human/agent/notebook/script + `x-` 前缀，Request 构造即校验；`Audit.by-origin` / `origin-summary` 合并内存与 JSONL；Session `audit` 命令，Kernel 把共享账本注入；t/35 + t/40 + t/67 + t/37 |
| 0.111.0 | Jupyter 前端接不上 | Jupyter wrapper kernel（V-302 / ADR-0037 §8） | `tools/jupyter/` 用 ipykernel 基类接管 ZMQ/HMAC/心跳，Raku 侧仍是一行一 JSON；MIME 直接转发 `display.mime`（json 档需 json.loads），格号用会话口径；shutdown 走 control 通道，能力不虚报；t/66 24 条 + smoke.py 真内核冒烟 |
| 0.110.0 | 结果只能给文本 / markdown | 展示层 HTML 与 MIME 分档（V-301） | `Display::Bundle` 增加 `html`，`Table.to-html` + 统一转义；`to-mime` 一次给齐 `text/plain`·`text/markdown`·`text/html`·`application/json`，notebook 的 `display.mime` 用它；`to-hash(:mime)` 默认关，TTY 不付成本；PNG 不做文件（ADR-0037 §7） |
| 0.109.0 | 接 Jupyter 要改哪里 | Notebook 协议层（V-300 / ADR-0037） | `Rakuish::Kernel::Notebook` + `bin/rakuish-notebook`（一行一 JSON）；`Result.bundle` 承载 MIME 分档，只有请求 `display:true` 才算；Server/Client/Proxy 增加 `inspect`（复用 `名字?`）；新增 t/65 50 条断言，含真实子进程的 ready / 行协议冒烟 |
| 0.108.0 | 「现在有什么 / 刚才跑了什么」查不到 | 会话自省与重跑（V-299） | `who` / `whos` 直读 `%!state` / `@!decls`；`名字?` 接 `doc`（`$x?` 给类型+值摘要，`Box?` 靠重放声明取类型对象）；`rerun [n]` 走真实 `eval-line`，生成新 `Out[n]` 而自身不记历史；prelude 从「只重放 use」扩到「重放全部声明」，顺带修好本会话 class 的 `.<Tab>` |
| 0.107.0 | `.` 之后没有方法补全 | 方法名补全（V-298） | `method-context` 纯函数解析 `$obj.` / `@arr.` / `%h.` / `_.` / `Out[n].` / `Type::Name.`；Session 侧查 `%!state` / `@!out`，类型名用「已有 use 行 + 名字」EVAL 解析并按名缓存；候选来自 `^methods` + `^can` 补 `new` 等，链式调用不补 |
| 0.106.2 | `use` 之后带 `::` 的名字跨格失效 | `use` 补分号 + 跨格重放（V-297） | EVAL 在 Session 包里编译，`DB::DuckDB` 被当相对包名；Rakudo 里 `use X` 不带分号换行时同单元也认不到导入名。扫描阶段给顶层 `use` 补 `;`，旧快照重放时同样补；混合格的顶层 `use` 由 `!collect-uses` 收进 prelude |
| 0.106.1 | `-e` / 单行模式启动慢 | 入口预编译 + 按模式懒加载（V-296） | `bin/rakuish` 薄启动器 + `Rakuish::CLI` 预编译模块；`--version` 直读 META6；Kernel 构造走 `Rakuish::Kernel::Factory`；`-e '1+1'` 1.35s → 0.69s |
| 0.106.0 | 性能审计的一、二项 | 管道与 CSV 收口（V-295） | `where` 未定义列值告警只提示一次（用户 `warn` 透传）；已知行数不重扫、Hash 行免重复 coerce；CSV 无引号行走行级切分，20 万行错列名从 77s → 5s |
| 0.105.0 | 文件锁 with-lock | 劝告锁（V-294） | 锁独立 `.lock` 伴生文件（不锁数据文件，避免 rename 换 inode 失效）；Raku 内建 IO::Handle.lock 跨平台；异常自动解锁；`:shared`/`:non-blocking`（冲突抛 X::Rakuish::LockConflict，名字避开内建 Lock） |
| 0.104.0 | 中文编码别名 | `gbk`/`cp936` → `gb18030`（V-293） | Rakudo 内建 gb18030 被外部评测漏查；read/write/read-lines 加别名映射，shell `cat`/`read` 加 `--enc`；GBK 不再是「无解」，big5/shift-jis 仍须 `:bin` |
| 0.103.0 | `!` 的 PATH 命令补全 | 外部程序名入补全（V-292） | 首词补 PATH 可执行文件（Windows 去 .exe 后缀、按 V-288 口径判可执行），`! --tty` 第二词同样；PATH 扫描并行 + 按 PATH 缓存 + 入口后台预热 |
| 0.102.0 | 外部评测跟进 + `!` 补全 | 上限就地抬高 / 异常族归位 / shell 补全（V-290、V-291） | 1 MiB 默认值不变；`cat`/`read` 加 `--max-bytes=N`（K/M/G）、`write`/`append` 加单次 `:max-bytes`；二进制当文本读改抛 `X::Rakuish::Encoding` 并给 `:bin`/`:enc`/`read-lines` 三条出路；`!` 前缀走同一套 argv 补全（路径/选项，首词可为外部程序） |
| 0.101.4 | 真机反馈（`! --tty` + Ctrl-C） | tty 直通的信号归属（V-289） | 宿主 SIGINT handler 在 `in-request` 分支 SIGKILL 引擎，导致「引擎进程已退出 → 重启」+ 光标错位/回车无响应；新增 `tty-interactive` 状态（Ctrl-C 归前台子进程），引擎侧 tty-handler 加纵深 tap；探针加 `engine_survived` 并反证 |
| 0.101.3 | 外部评测（Windows 文件读写） | 跨平台可执行判定（V-288） | Windows 上 `IO::Path.x` 对存在文件也抛 `rindex ... got null`：`which` 崩且中止输入、`stat.executable` 恒假；改走扩展名白名单（Win）/ x 位（POSIX），`write/append/read` 帮助文案改成 Raku 调用形式 |
| 0.101.2 | 0.101.1 文档核对复检 | junction 结果契约补齐 `Result.display` | 同一 bug 的第三处出口（`display` 的标量分支用 `.defined`/`~~`，对 junction autothread 后在 `my Str` 处抛 Type check）；t/61 17→20 断言，SPEC V-287 同步 |
| 0.101.1 | 真机 + SPEC 审计 | junction 结果契约（V-287）+ 文档订正 | `Result.value` 改 `Mu`、渲染在调用点转字符串、`value-defined`；SPEC 头部版本与 V-122 的 `%STORE` 订正；ctrl-c 探针输入竞态、cjk winpty 误报（详见 AUDIT-2026-11-18） |
| 0.101.0 | ADR-0034 §4 后续清单 | 手感后续四项（ADR-0035） | 逐词接受 / 补全候选建议 / In·Out 引用补全 / 引擎侧名字精确判定；均走既有 RPC，不扩协议；鱼式模态仍推迟 |
| 0.100.0 | 补全 / 交互弱于 fish | 交互手感层（ADR-0034） | 灰字建议 / 候选菜单 / 错误态高亮 / 模糊回退 / Ctrl-R 循环检索一次落地；鱼式模态搜索仍为边界（需拥有输入循环） |
| 0.99.0 | 内置 tail 缺 -f | `tail -f` 跟随（ADR-0033） | 轮询循环放父进程（job 帧同构 tty-exec）；Ctrl-C 归属是「停跟随」不是「中断求值」 |
| 0.98.2 | 复核报告 P0/P1 修复集 | linger guard + 展示契约收口 + Windows NUL TTY 判定（ADR-0032） | 退出残留线程用看门狗消解（不绕开 `exit()`）；`Proxy.render` 只信 `rendered`；`$*OUT.t` 的 NUL 误判改 CSBI 探测 |
| 0.96.0 | 「只用 MoarVM 能否做作业控制」重开 ADR-0010 | B 档：`bg-exec`/`bg-jobs`/`fg`/`bg`（ADR-0031） | 纠正前提：ADR-0010 本就是 MoarVM 实测；障碍是 V-901 + 双进程架构，不是运行时。作业表落父进程，Ctrl-Z 不再卡死 REPL |
| 0.95.0 | 两条流的收尾 | `interleave` / `append`（ADR-0030） | 交替与首尾接：不合成行、不改列名，收拢而非配对 |
| 0.94.0 | 同一清单的优先级 3 之后 | `zip` / `join` / `tee`（ADR-0029） | 两条流的合并与落地：字典连接、按位对齐、边流边存 |
| 0.93.0 | 结构化管道的收尾 | `.exec` 的 stdin 流式化（ADR-0028） | 管道两端都真惰性：大流不吃内存，子进程提前走就不白算 |
| 0.92.0 | 同一清单的优先级 3 的前置 | 前端分页（ADR-0027） | `explore` 在交互式 REPL 里真的能分页；`-- more --` 不再只在进程内出现 |
| 0.91.0 | 同一清单的优先级 2 | 结构化管道 `Stream`（ADR-0026） | 文本↔记录↔子进程 stdin 打通；不加 shell 语法 |
| 0.90.0 | shell 差距清单 | `!` 流式 + 超时选项 + rc / prompt / `set -o`（ADR-0024 / 0025） | 长任务可见、会话可配置 |
| 0.80.4 | 判断 B 第三层适配归因 | `rakupp-diff.raku` + `rakupp-adapt.sh` + 报告 `PROBE-2026-11-16-rakupp-adaptation.md`；副本改两处即 27→30/42，七类归因，上限 36/42 | **结论待定**，仍未动主干 |
| 0.80.3 | 判断 B 第二层验证 | 6 个新探针 + 报告 `PROBE-2026-11-16-rakupp-integration.md`；34/34 模块、双引擎一格一致、全套件 27/42、并发 SIGSEGV | **结论待定**，仍未动主干 |
| 0.80.2 | 按《愿景溯源》§6 重开方向议题 | 两条最小探针实测（Sandbox 短路 / rakupp 常驻求值），报告 `PROBE-2026-11-15-persistent-engine.md` | **结论待定**，未动主干，未改 V-906 |
| 0.80.1 | 发布工程化 | 打 `v0.80.0` tag、`tools/ci.sh`、清残留、收敛文档真值 | 无新能力，不改任何对外语义 |
| 0.71–0.72 | 代码审计 4 高 / 11 中 / 11 工程项 | 逐条修，写 8 份 `AUDIT-FIXES` | 基本清零，TTY/PTY 层补齐 |
| 0.73–0.75 | TTY / 进程组 / 交互手感 | 前台交接、着色高亮、用户层命令 | 不碰 `EVAL` 作用域 |
| 0.76–0.79 | 三份自审（FEATURE-GAP / ARCH-REVIEW / PROPOSAL） | Kernel / Display / stream / cancel 陆续落地 | +8k 行，ADR 8 → 17 |
| 0.79.2–0.80 | 跨平台 OS 隔离四轮讨论 | V-607 结构性闸门 + V-194…196 统一审计 | `execute` 删除、VM 隔离整体搁置 |
| 0.83–0.85 | 崩溃隔离 | 引擎子进程 + 会话快照 + 求值中 Ctrl-C（ADR-0021 / 0022 / 0023） | 交互式 REPL 开始有「重启后继续」语义 |

## 3. 一次「品类变更」的补登记（0.80.1）

ADR-0017 的 `stream` / `cancel` 在 0.79.0 落地时，作用对象是 `exec`
（`STREAM-OPS = <exec>`）。0.79.2 的 V-607 把 `exec` / `pty_exec`
**默认**关成 403，于是：

> **默认配置下 `stream` 不发任何帧、`cancel` 恒为 409**，
> 只有显式给 `--allow-code-exec --allow-exec` 的不安全 profile 才用得上。

这不是缺陷，也没有回退 0.79.0 的实现；但它改变了这两项能力的定位
（从「默认能力」变成「可选 profile 能力」），而此前没有任何文档标记这件事。
这里补登记，`HANDOFF` 缺口表与 `MANUAL` 同步标注。
**若将来要恢复默认流式，须先回答 V-607 是否放宽，并另开 ADR。**

## 4. 改之前要新 ADR 的清单

- 不实现 bash / POSIX、`%magic`、auto-shell、第二套脚本语言（ADR-0001 / V-901/902）。
- 不让 Agent 接 shell 字符串或 `eval` op（V-503 / V-607 / ADR-0018）。
- 不做持久求值器 / 常驻编译单元（V-906 / ADR-0005 §4）。
- 不承诺杀孙进程、不做完整 job control（V-905 / ADR-0010 §6）。
- OS 级隔离若将来要跑不可信源码，须独立立项 + 威胁模型，不从审计这条路上长出来。
- `html` 富输出、SQL AST 补全、post-mortem 调试等 P2/P3 项：先改规格再开 ADR，
  **不把「不做」伪装成「未排期」**。
- 富输出已有 [ADR-0048](ADR-0048-display-protocol.md)：P1（0.124.0）已实施，
  P2/P3 仍是草案。**P2/P3 落地前先改 SPEC**（V-331 起），不要直接动实现。

## 5. 三份自审文档的定位（0.80.1 校准）

| 文档 | 基线 | 现在的定位 |
|---|---|---|
| [`FEATURE-GAP-2026-11-13.md`](FEATURE-GAP-2026-11-13.md) | 0.74.0 | 历史快照。四者横向对比与 C 类护栏仍有效；A1/A2/A3 已在 0.75 订正，B 类多项已在 0.75/0.77/0.78 落地 |
| [`ARCH-REVIEW-2026-11-13.md`](ARCH-REVIEW-2026-11-13.md) | 0.75.0 开发中 | 历史快照。三处技术债里「命令名 9 处登记」与「会话级命令旁路」已由 0.77 收敛；L5 单一覆盖点仍在 |
| [`PROPOSAL-HUMAN-AGENT-KERNEL.md`](PROPOSAL-HUMAN-AGENT-KERNEL.md) | 0.75.0 开发中 | **部分已实施**：0.76 Kernel、0.78 Display 已落地；「Agent 也走 Kernel」仍未做，且 V-607 后前提已变，不应照原提案继续推 |

## 6. §6 方向议题（0.80.2 重开 → **0.81.0 终结**；rakupp 线 0.121.1 终结）

> **0.121.1 补记**：本节所有 rakupp 相关的探针、脚本与报告只作**历史证据**保留。
> 项目已明确只支持标准 Rakudo（MoarVM），不再做双后端验证，也不在 rakupp 上
> 承诺可用性 —— 见 [ADR-0046](ADR-0046-rakudo-only.md)。

《Rakuish 愿景溯源》§6 的两个判断——**A 权限交给系统 / 撤应用层安全壳**、
**B 拿回 rakupp 常驻引擎 / 恢复跨格连续状态**——已通过 §6.6 的两条最小探针
拿到实测数据，见 [`PROBE-2026-11-15-persistent-engine.md`](PROBE-2026-11-15-persistent-engine.md)。

第二层验证（0.80.3）补充：**34/34 模块可加载、同一格在 MoarVM 与 rakupp 上逐字节一致**，
但全套件只有 **27/42** 通过；**并发 `rk_eval` 稳定 SIGSEGV**。

第三层归因（0.80.4）修正了第二层的两个粗略判断，并把成本拆成可估算的七类：
副本里只改 `Sys::Proc.spawn`（tap→Channel）与 `Sys.%.env`（TWEAK 复制）两处，
即 **27 → 30/42**、ok 行 1856 → 1980。其中 **A 通道空 / B 环境共享 / C spawn 失败 /
F 报错形态四类可绕过**；**D `:pty` 未实现 / E `CPointer` repr out 参数 /
G async accept 收尾三类受引擎限制**。理论上限 **36/42**，剩下 6 个文件恰好是
PTY、中断与 socket 收尾 —— 一个 shell / REPL 工作台最核心的宿主能力。

要点：**A 在本机 REPL 上基本已是事实**（root 已是 `/`、Policy 是 local、
本机三入口不构造 Sandbox）；**B 的技术前提成立**（跨 eval 的 `my` 存活已由
C ABI 与 Raku NativeCall 双路径确证），但 V-906 未改、34 个模块能否在 rakupp
上加载未测，且「一进程一 live 解释器」与 Agent 每连接并发模型不能共存。

### 6.1 结论（0.81.0）

三层探针做完之后，用户的判断是：**放弃 Agent 线，做全权限的本地 shell**
（[ADR-0019](ADR-0019-local-full-privilege-shell.md)）。理由是探针自己给出来的：

> 判断 B 的失败不在「Raku 语义兼容」，而在 **rakupp 缺的恰好是这个产品最核心的
> 两项宿主能力**（`:pty`、可靠 socket 收尾）。而这两项之所以成为问题，
> 只是因为在给 Agent 找一个「安全执行环境」。

于是两个判断一起落地：

| 判断 | 结论 |
|---|---|
| A（权限交给系统 / 撤应用层安全壳） | **做到极致**：不只是撤 Sandbox，连 Agent 线一起删；本机全权限（V-197…V-199） |
| B（拿回 rakupp 常驻引擎） | **不做了**：驱动力（Agent 并发）消失；V-906 标为「不做且已终结」 |

**因此本索引中凡与 Agent 相关的状态都已更新**：ADR-0002 撤销、ADR-0017 撤销、
ADR-0018 部分撤销（审计保留）、ADR-0013 的 Agent 半边作废。
探针脚本与报告保留在 `tools/probe/` 与 `docs/PROBE-2026-11-1*.md`，作为
「为什么不做」的证据，不再作为「待办提案」。