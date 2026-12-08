# Rakuish::Debug::Frontend —— 调试前端 role（1.16.0 / ADR-0081）
#
# 前端只消费视图模型，不碰 socket：
#   read-command  → 取一条调试命令
#   render-stop   → 停下时的固定视图（位置 + 源码窗口）
#   render-output → debuggee 的 stdout / stderr 原样透传
#   note          → 状态 / 错误提示
#
# Plain 是参考实现；Tui（Anolis）留到 1.17 之后，只换渲染，不改语义。

unit role Rakuish::Debug::Frontend;

method read-command(--> Str) { ... }
method render-stop(%view)     { ... }
method render-output(Str $chunk) { ... }
method note(Str $text)        { ... }
