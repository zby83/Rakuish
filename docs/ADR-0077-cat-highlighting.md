# ADR-0077：`cat` 的 Raku 源码着色（V-371）

- **状态**：已采纳（0.161.0）
- **日期**：2026-12-01
- **相关**：ADR-0011 §4（输入行着色与宽度不变式）、ADR-0034（错误态标记）、ADR-0068（启动预算 / 惰性加载）
- **测试**：`t/102-cat-color.t`（18 条）

## 1. 背景

用户问：**「内置的 cat 命令能对 raku 文件语法高亮吗？包括 raku、rakumod、rakutest、rakupod。」**

当时的答案是**不能**：`cat` 是字面的「读出字节、原样输出」，`Rakuish::REPL::Highlight`
只服务输入行（`highlight-line` 每次处理一行，靠 `set-continuation` 知道上一行
是否留下未闭合的引号）。两者之间没有"整份文件"的入口。

## 2. 决定：加 `highlight-source`，复用输入行的 token 规则

不为文件另写一套词法器 —— 那会立刻与输入区的色表、关键字表、变量规则分叉。
`highlight-source` 的代码行**原样调用 `highlight-line`**，自己只负责三件
`highlight-line` 不该管的事：

| 跨行状态 | 处理 |
|---|---|
| 未闭合引号（`'` / `"` / `q[...]` / `qq{...}`） | 本文件用 `next-close` 逐行推进；进入行时把状态塞回 `$cont-close`，再调 `highlight-line` |
| heredoc（`q:to/END/`） | 体整行按字符串染，直到 trim 后等于终止行 |
| pod | 指令行（`=begin` / `=end` / `=head1` / `=item` …）染；正文**不染**（散文里的 `$` / `#` 不是代码）；`=begin code`…`=end code` 内部按代码染；`.rakupod` 整份按 pod 处理 |

pod 正文不染是刻意的：`.rakupod` 是文档格式，正文里 `$x` 是字面文本，
把它当变量染成青色属于**错误信息**，比不着色更糟（与 ADR-0011 §4
「半截输入染错色比不染更烦人」同一条原则）。

## 3. 决定：三个闸门，管道里绝不掺 ANSI

```
显式 --color  → 强制（仍只对 Raku 系扩展名生效）
--no-color    → 关闭
默认          → $.color && $.tty 且扩展名 ∈ {raku, rakumod, rakutest, rakupod}
```

三条理由：

1. `cat file | grep foo` 的产物必须能直接喂给别的程序；ANSI 会污染匹配。
2. 非交互脚本（`rakuish script.rako`）里 `cat` 的输出可能被重定向到文件。
3. 扩展名闸门解决"强制着色对 `.txt` 没有意义"，也让规则保持可解释：
   只有**长得像 Raku 源码**的文件才会有 Raku 语义的着色。

## 4. 决定：硬不变式 —— 去掉 ANSI 后逐字节相等

```
strip-ansi(highlight-source($src)) eq $src
```

这条与输入行的宽度不变式（ADR-0011 §4.2）同源，但更严：文件是"原样输出"命令，
着色不能改变任何一个字节 —— 包括 `\r\n` 行尾与末尾换行。实现上：

- `split("\n", :v)` 保留换行符，逐段处理；
- 行尾 `\r` 单独摘出来，染完再拼回（否则 `\r` 会落进最后一个 token 的色块里，
  在真终端上会出现"回到行首后还有颜色"的怪相）；
- 空文件直接返回空串。

## 5. 附带修复：`cat a b` 只读了一个文件

写测试时发现 `cat tmp/a.raku tmp/b.raku` 报
`文件不存在: …/a.raku …/b.raku`。根因是 `!split-read-opts` 返回
`($cap, $enc, @rest.List)`，第三个元素是整个 List；调用方
`my ($cap, $enc, @files) = …` 把它塞进 `@files[0]`，于是两个路径被拼成一个。
返回 `($cap, $enc, |@rest.List)` 展平即可。`read` 是同一个调用形态，一并修好。

（这个 bug 在 0.160.0 就存在，只是没有人一次 `cat` 两个文件。）

## 6. 边界（与输入行着色完全一致）

**不做**：正则字面量（`/…/`）、插值块里的代码、heredoc 体内的插值、
`q:to` 之外的奇怪 quote 构造。它们要么需要真正的 Raku 词法器，要么在
"`cat` 一个大文件"的场景里收益极低。误判的后果只是颜色，不影响字节。

## 7. 性能

`highlight-source` 是 O(行长 × 行数) 的单遍扫描；`next-close` 每行只看一次。
实测量级：`t/102` 的 6 行 fixture 可忽略；`cat lib/Rakuish/REPL/Session.rakumod`
（约 2,500 行 / 100 KB）在 Windows 上肉眼无感。大文件仍受 `cat --max-bytes`
的 1 MiB 默认上限约束，着色不会把上限撑大。

## 8. 不变量

1. 去 ANSI 后与原文逐字节相等（含 `\r\n`、末尾换行）。
2. 默认只在 `$.tty && $.color` 时着色；`--color` 不能突破扩展名闸门。
3. `.rakupod` 的正文不着色；`=begin code` 块内着色。
4. heredoc 体整行按字符串色，终止行之后恢复代码色。
5. `cat` / `read` 的多文件参数不被拼接（§5）。
6. 命令表与用法文本同步（`cat --help` 列出 `--color` / `--no-color`）。
