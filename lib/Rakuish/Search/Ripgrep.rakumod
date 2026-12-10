# ripgrep 后端（1.25.0 / ADR-0090）。
#
# 参数翻译与输出解析仍在 `Rakuish::Search`（`rg-args` / `rg-find`），本类只声明
# 可用性与能力边界：rg 在这里只承担**内容搜索**；纯文件名 / 扩展名 / 路径查询
# 仍由内置引擎处理（rg 的 `--files` 语义与本模块的行记录模型不匹配）。
use Rakuish::Search;
use Rakuish::Search::Backend;

unit class Rakuish::Search::Ripgrep does Rakuish::Search::Backend;

method name(--> Str) { 'rg' }

method available(--> Bool) { rg-executable().defined }

method supports(%spec --> Bool) { normalize-spec(%spec)<text>.chars > 0 }

method search(IO::Path $root, %spec --> Any) { rg-find($root, %spec) }
