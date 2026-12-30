# ADR-0107：内置搜索 native C 加速库

- 日期：2026-12-30
- 版本：Rakuish 1.53.0
- 状态：Accepted（1.53.0）
- 关联：延续 ADR-0105（交互手感）/ ADR-0106（热路径清理），沿用 ADR-0102 起的
  `ext/native/pathscan` native 绑定模式（见 1.51.0 / 1.51.3 / 1.51.4）。

## 1. 背景

内置搜索（`Rakuish::Search`，`RAKUISH_SEEK_ENGINE=builtin`）纯 Raku 路径在中等
仓库上已经是明显瓶颈：对本仓库约 3000 个文件做一次 `find-text`（字面量、
忽略大小写、`limit=50`）实测约 **11.1 s**，`walk-files` 约 **1.06 s**。
主要开销在逐文件 `IO::Path.dir` / 递归、每文件读全文、为每个文件无条件构造
换行行表（即使没有命中），以及 Raku 层的逐字符字面量匹配。

同时，纯 Raku 实现是搜索语义的基准（CRLF 行号、二进制嗅探、UTF-8 校验、
Unicode 大小写、正则与 glob 过滤器），不能为了提速直接替换掉。

## 2. 决策

### 2.1 先修纯 Raku 慢路径的行表顺序

`process-text-file` 改为**先 `content-hits` 判断有无命中，再构造 `@starts` 行表**。
绝大多数文件不含命中，省掉整份文本扫 `\n` 的开销；语义完全不变。

### 2.2 新增 native 库 `resources/ext/native/search/`

C 源文件 `librakuish_search.c`，预编译 `rakuish_search.dll`（Windows）与
`librakuish_search.so`（Linux/WSL），列入 `META6.json` 的 `provides` 与
`resources` 以供安装期随包分发。两个入口，**输出写入调用方提供的 Buf**
（NUL 分隔 UTF-8），不跨 DLL 返回需要调用方释放的堆内存：

- `rakuish_walk_files(root, max, hidden, out, cap)`：目录枚举，返回相对路径
  （正斜杠分隔）；跳过 `.` / `..` / 隐藏项（除非 hidden）及 `SKIP-DIRS`
  （`.git`、`.hg`、`.svn`、`.bzr`、`node_modules`、`.rakuish`、`.venv`、
  `__pycache__`、`.idea`、`.vscode`）与符号链接目录。Windows 走宽字符
  `FindFirstFileW`，非 ASCII 路径安全；POSIX 走 `opendir`/`lstat`。
- `rakuish_scan_file(path, needle, needle_len, flags, max_bytes, out, cap)`：
  单文件字面量扫描，逐行返回「行号\0行文本\0」。跳过超过 `max_bytes`、
  含 NUL、非法 UTF-8 的文件；`\r\n` 与 `\n` 同样断行，行文本去掉尾部 `\r`；
  `flags` bit0 = 仅折叠 ASCII 的 ignore-case，bit1 = 整词（word）。

两阶段调用（先以空 Buf 问所需字节数，再分配 Buf 填入，最多重试 3 次应对
目录变动），加载失败或调用抛错时返回 `Nil`。

### 2.3 Raku 侧绑定与降级

- `Rakuish::Search::Native::Bindings`：`NativeCall`，`$?FILE` 相对定位库路径，
  兼容仓库开发期与 raku-pm store 安装期布局。
- `Rakuish::Search::Native`：封装 `available()` / `walk-rel-paths()` /
  `scan-file()`；`RAKUISH_SEEK_NATIVE=0|off|false|no` 关闭开关。
- `Rakuish::Search` 门面：`walk-rel-paths` / `walk-files` / `find-text` /
  `find-text-stream` / `find-files` 统一优先取 native 相对路径列表，再按原
  过滤器（exts / name / glob / path / fuzzy）与并发策略处理。`find-text` 中
  native 字面量扫描资格由 `needle-native-ok` 判定：正则、含换行或 NUL、
  以及 ignore-case 时含会触发 Unicode 大小写折叠的非 ASCII 字符都退回 Raku
  引擎；其余（含中文等无大小写变体字符）走 C。

语义不变：所有过滤器、regex、流式 emit、`limit` 早停、`engine` 字段装配
保持原样；native 任何环节不可用即无损退回纯 Raku 原逻辑。

## 3. 不做

- 不在 native 侧实现正则、glob、fuzzy、Unicode 大小写折叠；
- 不跨 DLL 返回堆内存，也不引入新的 IPC 或协议字段；
- 不改变 `RAKUISH_SEEK_ENGINE` 后端选择语义（native 仅加速 `builtin` 层）。

## 4. 验收

- 实测（本机 Windows，仓库根 3000 文件，`find-text 'Session' limit=50`）：
  `753 ms`（native）vs `11118 ms`（降级）；`walk-files` `75 ms` vs `1055 ms`；
  `find-files ext=rakumod` `407 ms` vs `2947 ms`。
- `t/119-rak-search.t`（229 条）native 开启与 `RAKUISH_SEEK_NATIVE=0` 各跑一遍全绿。
- `t/148-search-native.t`（36 条）：开关/降级、CRLF 行号、UTF-8 中文、
  二进制/NUL、非法 UTF-8、word、ignore-case、max-bytes、11 组规格的
  native 与纯 Raku 逐条结果一致、流式 emit 与 find-files。
