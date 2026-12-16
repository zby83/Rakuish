use Test;

# 启动探针（1.31.1）：`RAKUISH_STARTUP_PROFILE=1` 才向 stderr 打阶段耗时，
# 默认必须完全静默；探针不能污染 stdout（`-e` 的求值结果）。
#
# 这里跑真实子进程而不是在进程内改环境变量：`Rakuish::Startup` 的开关在
# 模块加载时就定死了，同进程改 env 不会生效，也测不到「默认静默」。

my @cmd = '-Ilib', 'bin/rakuish', '-e', '1';

# 子进程继承测试进程的环境（避免 `run(:env)` 在 Windows 上与 rakuish 引擎
# 子进程的组合问题）；输出走文件句柄而不是管道，避免等不到 EOF。
sub run-rakuish() {
    my $of = $*TMPDIR.add("rakuish-profile-out-{$*PID}-{now.Int}.txt");
    my $ef = $*TMPDIR.add("rakuish-profile-err-{$*PID}-{now.Int}.txt");
    my $oh = $of.open(:w);
    my $eh = $ef.open(:w);
    my $p = run($*EXECUTABLE, |@cmd, :out($oh), :err($eh));
    my Int $code = $p.exitcode;
    $oh.close;
    $eh.close;
    my Str $out = $of.e ?? $of.slurp !! '';
    my Str $err = $ef.e ?? $ef.slurp !! '';
    $of.unlink if $of.e;
    $ef.unlink if $ef.e;
    ($code, $out, $err);
}

%*ENV<RAKUISH_STARTUP_PROFILE> = '1';
my ($code, $out, $err) = run-rakuish();
is $code, 0, '带探针的 -e 正常退出';
like $err, /'startup.cli.enter='/, '探针输出 cli.enter';
# 1.33.0 / Phase 1：`-e` 用 minimal 构造，快照阶段被显式跳过 —— 探针应
# 覆盖「minimal」标记，且**不该**有 snapshot 标记（-e 保持无副作用）。
like $err, /'startup.session.minimal='/, '探针覆盖 Session 最小模式阶段';
unlike $err, /'startup.session.snapshot='/, 'minimal -e 不落快照阶段（无副作用）';
like $err, /'startup.cli.e-execute='/, '探针覆盖求值阶段';
unlike $out, /'startup\.'/, '探针只写 stderr，不污染 stdout';

%*ENV<RAKUISH_STARTUP_PROFILE>:delete;
my ($code2, $out2, $err2) = run-rakuish();
is $code2, 0, '不设开关时 -e 正常退出';
unlike $err2, /'startup\.'/, '不设开关时完全静默';

done-testing;
