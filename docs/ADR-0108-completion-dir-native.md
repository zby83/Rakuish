# ADR-0108：路径补全单层目录枚举 native 化

- 日期：2026-12-30
- 版本：Rakuish 1.54.0
- 状态：Accepted（1.54.0）
- 关联：延续 ADR-0105（输入即补全）、ADR-0106（热路径零同步 RPC），
  复用 ADR-0107 建立的 `librakuish_search` native 库与绑定模式。

## 1. 背景与探针证据

上一轮猜测「补全慢在 `Session.completions` / 纯函数模糊排序」，实测证伪了主假设：

`Session.completions` 热态（预热后第 3 次）各场景仅 **1.3–4.8 ms**；冷态新 Session
首次也仅 5–20 ms（路径补全 19.9 ms 为最高）。`subsequence-rank` / `fuzzy-words`
在 3000 候选下确实要 226–250 ms，但日常 REPL 的候选规模远小于此，不构成主瓶颈。

对冷态 19.9 ms 的路径补全继续分段：

| 环节 | 151 条目 `docs/` | 37 条目 `lib/Rakuish/` |
|---|---|---|
| `$!sys.resolve` | 4.8 ms | 4.8 ms |
| `IO::Path.dir` | 0.8 ms | 0.4 ms |
| `IO::Path.basename` + `.d` 逐条目 | **47.8 ms** | **9.3 ms** |

`IO::Path.basename` / `.d` 在 Rakudo 2026.11 / Windows 上首次特化开销极高
（首次 151 条目 65 ms + 83 ms，稳态才 0.2 ms / 1 ms）。`%comp-dir-cache` 的
1.5 s TTL 掩盖了连续敲键，但**第一次进入某个目录仍要付这笔钱**。

## 2. 决策

1. `librakuish_search.c` 新增 `rakuish_list_dir(path, all, out, cap)`：单层目录
   枚举，输出「名称\0」「d 或 f\0」交替的 NUL 分隔 UTF-8 串到调用方 Buf；
   Windows 走 `FindFirstFileW` + 宽字符转换，POSIX 走 `opendir`/`lstat`。
   跳过 `.` / `..`，`all=0` 时跳过点开头项；符号链接目录不标记 `d`。
2. `Rakuish::Search::Native::Bindings` 加 `list-dir` 绑定；
   `Rakuish::Search::Native::list-dir` 沿用两阶段 Buf 与 `RAKUISH_SEEK_NATIVE`
   开关，不可用 / 失败返回 `Nil`。同时给 `_ensure-loaded` 加 `$LOADING` 重入守卫，
   避免递归 `require` 时死锁。
3. `Shell.!completion-entries` 改为：仍先 `$!sys.resolve($scan)` 保留 `~` 展开与
   root 沙箱校验，然后优先调 `Rakuish::Search::Native::list-dir`，失败退回原
   `IO::Path.dir` 循环。`%comp-dir-cache` 的键、TTL、命令执行时整表清空语义不变。

## 3. 不做

- 不改 `Sys::FS.ls` 的通用语义（它返回 `IO::Path` 列表，供其它命令使用）；
- 不在 native 侧做模糊排序或过滤，候选过滤仍由 `!path-candidates` 完成；
- 不为 `Session.completions` 整体 native 化或改引擎协议（热态 1–5 ms，收益低于风险）。

## 4. 验收

- 实测（冷目录，151 条目）：`docs/` 64.2 ms → **5.4 ms**，`t/` 51.3 ms →
  **2.7 ms**；重复调用命中 1.5 s 缓存后 0.3–0.8 ms。
- `t/148-search-native.t` 扩至 46 条：新增 `list-dir` 的 `d`/`f` 标记、
  隐藏开关、不存在目录返回空、native 关闭返回未定义。
- 回归：`t/10`（237）、`t/51`（32）、`t/52`（115）、`t/92`（35）、`t/119`（229）、
  `t/141`（35）、`t/148`（46）全绿。
