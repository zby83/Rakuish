# Rakuish::Startup —— 启动阶段计时（RAKUISH_STARTUP_PROFILE=1）。
#
# 只做一件事：在关键阶段打一行 `startup.<phase>=<ms>ms` 到 stderr。
# 默认（环境变量未设 / 为空 / 为 0）完全静默，不增加可观察行为。
#
# 之所以单独成模块而不是各处复制：CLI 与 Session 都要打点，两处口径必须
# 一致（同一套开关、同一套输出格式），否则数字拼不起来。
unit module Rakuish::Startup;

my Bool $ON = do {
    my Str $v = (%*ENV<RAKUISH_STARTUP_PROFILE> // '').Str.trim;
    so $v.chars && $v ne '0';
};

my Instant $LAST = now;

our sub startup-profile(--> Bool) is export { $ON }

# 打一次「距上次打点」的耗时。阶段名建议用 `cli.*` / `session.*` 前缀。
our sub startup-mark(Str $phase --> Nil) is export {
    return unless $ON;
    my Instant $now = now;
    my $ms = (($now - $LAST) * 1000).round(0.1);
    $LAST = $now;
    my $err = $*ERR;
    try {
        $err.say("startup.{$phase}={$ms}ms");
        $err.flush;
    }
    Nil
}
