# Rakuish::Debug::Grammar::ProfilerReport —— 子进程侧的规则耗时报告
# （1.17.0 / ADR-0082）
#
# 由 gprof 以 `-M` 预载，和 `-M Grammar::Profiler::Simple` 一起用：
# 单独只传本模块时 get-timing() 为空（实测），必须是两个 -M 同时给。
#
# END 是 LIFO：被调试脚本自己的 END 先跑，本报告后跑，因此能拿到完整耗时。
# 输出用稳定的纯文本表格，便于测试直接按行断言。
unit module Rakuish::Debug::Grammar::ProfilerReport;

use Grammar::Profiler::Simple;

END {
    my %timing = get-timing();
    my $out = $*OUT;

    my @rows;
    my Num $total = 0e0;
    for %timing.keys.sort -> $grammar {
        my %rules = %timing{$grammar}<>;
        for %rules.keys.sort -> $rule {
            my %t = %rules{$rule}<>;
            my Num $time  = (%t<time>  // 0e0).Num;
            my Int $calls = (%t<calls> // 0).Int;
            @rows.push(%( :$grammar, :$rule, :$calls, :$time ));
            $total += $time;
        }
    }

    if !@rows {
        $out.say('[gprof] 没有采集到规则耗时：脚本里没有声明 Grammar，'
               ~ '或者没有调用 parse / match / subparse。');
    }
    else {
        $out.say('[gprof] 规则耗时报告（按累计耗时降序；累计值会重复计算嵌套规则）');
        $out.say(sprintf('%-24s %-24s %8s %14s %8s',
            'grammar', 'rule', 'calls', 'time(s)', 'share'));
        for @rows.sort({ -.<time>, .<grammar>, .<rule> }) -> %row {
            my Str $share = $total > 0
                ?? sprintf('%.1f%%', 100 * %row<time> / $total)
                !! '-';
            $out.say(sprintf('%-24s %-24s %8d %14.6f %8s',
                %row<grammar>, %row<rule>, %row<calls>, %row<time>, $share));
        }
        $out.say(sprintf('[gprof] 合计 %d 条规则，%.6f s', @rows.elems, $total));
    }
    $out.flush;
}
