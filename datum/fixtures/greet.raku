# Datum 测试夹具：验证 `rakuish run` 能执行脚本并把参数交给 @*ARGS
my $who = @*ARGS[0] // 'world';
say "hello, $who";
say "answer=" ~ (6 * 7);
