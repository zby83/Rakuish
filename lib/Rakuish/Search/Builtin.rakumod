# 内置引擎后端（1.25.0 / ADR-0090）。
#
# 只做一层适配：真正的遍历 / 匹配仍在 `Rakuish::Search` 的 `find-text` /
# `find-files` 里，后端接口的意义是让门面与其他引擎走同一条调用路径。
use Rakuish::Search;
use Rakuish::Search::Backend;

unit class Rakuish::Search::Builtin does Rakuish::Search::Backend;

method name(--> Str) { 'builtin' }

method search(IO::Path $root, %spec --> List) {
    my %s = normalize-spec(%spec);
    %s<text>.chars ?? find-text($root, %s) !! find-files($root, %s);
}
