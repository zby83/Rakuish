# ADR-0109：模糊补全批量打分 native 化

- 日期：2026-12-30
- 版本：Rakuish 1.55.0
- 状态：Accepted（1.55.0）
- 关联：延续 ADR-0101（模糊打分口径）/ ADR-0105（输入即补全），
  复用 ADR-0107 / ADR-0108 建立的 `librakuish_search` native 库与绑定模式。

## 1. 背景与实测

`Complete.fuzzy-words` 在「零前缀命中」时退化为逐候选 `subsequence-rank`。
用本机真实 PATH 可执行表（1678 条）测：

| 输入 | 纯 Raku `fuzzy-words` |
|---|---|
| `zzzq`（零命中） | 25–36 ms |
| `rpl`（50 命中） | 39–47 ms |
| `gitx`（零命中） | 33–44 ms |
| `pyth`（10 命中） | 2.3 ms |

对比 `Session.completions` 热态的 1–5 ms，这是后台补全线程里明确可观测的
毛刺。3000 合成候选下更要 226–250 ms。

## 2. 决策

1. `librakuish_search.c` 新增 `rakuish_fuzzy_words(needle, needle_len,
   cands_blob, blob_len, out, cap)`：一次调用完成 UTF-8 码点贪心子序列打分、
   去重、按 `(rank, 字典序)` 排序并取前 50 条，输出 NUL 分隔 UTF-8 到调用方
   Buf。打分口径与 `Complete.subsequence-rank` 一致：基础 8、词首/分隔符/
   驼峰边界 -4、大小写精确 -1、缺口罚 `4 + 2*gap`、起点罚 `3*first`。
2. 候选以 NUL 拼接的 `Buf` 传入，而不是 `CArray[Str]` / `CArray[int64]`：
   实测 Rakudo 2026.11 上 `CArray[T]` 首次构造需 **~180 ms 特化**，
   `Buf.allocate` 只要 ~10 ms；把打分+排序全部留在 C 侧也避免回传 1678 条
   分数到 Raku 再排序（解码 1678 条 int64 本身要 10–28 ms）。
3. `Rakuish::Search::Native::fuzzy-words` 沿用两阶段 Buf 与
   `RAKUISH_SEEK_NATIVE` 开关；`Complete.fuzzy-words` 优先调用，返回 `Nil`
   时退回原纯 Raku 路径。对非 ASCII needle 或含 NFG 组合字符的候选直接走
   纯 Raku（避免大小写折叠与 grapheme 下标口径差异）。

## 3. 不做

- 不改 `subsequence-rank` 单条入口的语义与返回值（仍纯 Raku）；
- 不引入正则/编辑距离/拼音，不扩展 `:limit` 语义（C 侧固定前 50，
  Raku 侧再 `.head($limit)`）；
- 不在 native 侧处理非 ASCII Unicode 大小写折叠。

## 4. 验收

- 语义：真实 PATH 池（1678 条）4 组查询 native 与纯 Raku 结果逐条一致；
  `t/141-fuzzy-tuning.t`（35 条）全绿。
- 实测（1678 条池，稳态）：`zzzq` 9–16 ms（Raku 21–36 ms）、
  `rpl` 14–17 ms（Raku 30–47 ms）、`gitx` 14–17 ms（Raku 33–44 ms）、
  `pyth` 2.7 ms（Raku 2.2 ms）。首轮含 Rakudo JIT 特化约 60–200 ms，
  引擎进程预热后即为稳态。
- `t/148-search-native.t` 扩至 56 条：native/降级一致、大规模重复候选 +
  limit、前缀分支、非 ASCII needle 降级、开关关闭返回未定义。
- 全量回归：仓库 `t/` 下 **149 个测试文件全绿**。
