# 搜索后端接口（1.25.0 / ADR-0090）。
#
# `Rakuish::Search` 是门面：负责查询模型（过滤器组合、`%spec` 归一化）与
# 后端选择；真正的检索由后端实现。后端只需回答四个问题：
#
#   · name       —— 引擎名（`builtin` / `rg` / `rak`），用于 `--engine` 与面板标签；
#   · available  —— 当前机器上能不能用（可选依赖是否装、可执行文件是否存在）；
#   · supports   —— 能不能表达这组过滤条件（例如 rg 后端不做纯文件名搜索）；
#   · search     —— 返回 `List of Hash`（`path` / `line` / `text`，行号 0 表示文件级）；
#                   返回 `Any`（未定义）表示失败或放弃，门面静默回落内置引擎。
#
# 后端模块不许在编译期 `use` 可选依赖：`Rakuish::Search` 只在 `search()` 里用
# `require` 加载它们，装没装 ripgrep / rak 都不影响本模块被 `use`（t/52 裸加载）。
unit role Rakuish::Search::Backend;

method name(--> Str) { ... }

method available(--> Bool) { True }

method supports(%spec --> Bool) { True }

method search(IO::Path $root, %spec --> Any) { ... }
