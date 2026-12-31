use Test;
use lib 'lib';

use Rakuish::REPL::Keymap::Bindings;
use Rakuish::REPL::Keymap::Modes;
use Rakuish::REPL::Keymap::Overlay;
use Rakuish::REPL::Keymap::View;
use Rakuish::REPL::Keymap::Services;
use Rakuish::REPL::Session;

# 150-keymap-layers.t —— 1.58.0 / ADR-0112 同进程 Keymap 分层
#
# 验证 Bindings / Modes / Overlay / View / Services 各自可独立测试，
# 以及历史提示排序与 `!` 命令补全不混入 Raku 内置名。

%*ENV<RAKUISH_NO_SNAPSHOT> = '1';
%*ENV<RAKUISH_NO_RC> = '1';

class FakeIC {
    method edit-unicode-input() { }
}

class FakeCLI {
    has @.bound;
    method bind-key($k, $v) { @!bound.push("$k=$v"); True }
    method input-class() { FakeIC }
}

# ── 1. Bindings：纯键位表与 duck-typed 绑定 ─────────────────────────────
{
    my %vi = vi-actions();
    is %vi<Escape>, 'vi-normal', 'vi Escape 动作';
    is %vi<vi-i>, 'vi-insert', 'vi-i 动作';
    is %vi<vi-j>, 'history-next', 'vi-j 历史动作';

    my %vi-map = keymap-preset('vi');
    is %vi-map<Alt-x>, 'delete-char-forward', 'vi 预设含 Alt-x';
    is %vi-map<Alt-b>, 'move-word-back', 'vi 预设共享 Alt-b';
    my %helix = keymap-preset('helix');
    is %helix<Alt-d>, 'delete-to-start', 'helix 预设 Alt-d 语义';
    is %helix<Alt-c>, 'move-word-forward', 'helix 预设 Alt-c';
    is keymap-preset('emacs').elems, 0, 'emacs 不改默认 keymap';

    is interaction-bindings()<ShiftTab>, 'complete-list', 'ShiftTab 交互绑定';
    is interaction-bindings()<Ctrl-R>, 'history-search', 'Ctrl-R 交互绑定';
    is unicode-bindings()<Ctrl-X>, 'unicode-input', 'Ctrl-X 符号输入绑定';

    my $cli = FakeCLI.new;
    is bind-keys($cli, %('Alt-b' => 'move-word-back', 'Ctrl-I' => 'smart-complete')), 2,
        'bind-keys 绑定全部合法键';
    is $cli.bound.elems, 2, 'bind-keys 记录到目标';
    is bind-keys(Nil, %('a' => 'b')), 0, 'bind-keys 对空目标安全返回';

    my $filtered = FakeCLI.new;
    is bind-keys($filtered, %('a' => 'x', 'b' => 'y'),
                 :allowed(-> $k, $v { $k eq 'a' })), 1,
        'bind-keys 尊重 allowed 过滤';
    is apply-keymap(FakeCLI.new, 'vi'), keymap-preset('vi').elems,
        'apply-keymap 绑定整套预设';
    is apply-keymap(FakeCLI.new, 'emacs'), 0, 'emacs apply-keymap 为空操作';

    my $full = FakeCLI.new;
    is bind-interaction-keys($full),
        interaction-bindings().elems + unicode-bindings().elems,
        '支持 unicode 动作的 CLI 同时绑定符号输入键';
    is bind-interaction-keys(Nil), 0, 'bind-interaction-keys 对空目标安全返回';
}

# ── 2. Modes：纯按键路由 ───────────────────────────────────────────────
{
    ok synthetic-escape("\x80"), '0x80 识别为合成 Escape';
    nok synthetic-escape("a"), '普通字符不是合成 Escape';
    nok synthetic-escape(Any), '未定义输入不是合成 Escape';

    is route-key('Ctrl-M', :uni-mode), 'unicode-accept', '符号输入 Enter 接受';
    is route-key('Ctrl-I', :uni-mode), 'Ctrl-I', '符号输入 Tab 交给 keymap';
    is route-key('ShiftTab', :uni-mode), 'ShiftTab', '符号输入 ShiftTab 交给 keymap';
    is route-key('F1', :uni-mode), 'ignore', '符号输入吞掉无关已定义键';
    is route-key('Backspace', :uni-mode), 'Backspace', '符号输入保留退格';
    nok route-key(Any, :uni-mode).defined, '符号输入可打印字符原样透传';

    is route-key('Ctrl-M', :uni-mode, :menu-open), 'menu-accept',
        '符号菜单 Enter 接受（不是提交求值）';
    is route-key('Escape', :uni-mode, :menu-open), 'menu-cancel', '符号菜单 Esc 取消';
    is route-key('Ctrl-X', :uni-mode, :menu-open), 'unicode-cancel', '符号菜单 Ctrl-X 取消';
    is route-key('ShiftTab', :uni-mode, :menu-open), 'menu-prev', '符号菜单 ShiftTab 上移';
    is route-key('Ctrl-I', :uni-mode, :menu-open), 'menu-next', '符号菜单 Ctrl-I 下移';
    is route-key('F1', :uni-mode, :menu-open), 'ignore', '符号菜单吞掉无关键';

    is route-key('Ctrl-M', :menu-open), 'menu-accept', '候选菜单 Enter 接受';
    is route-key('Escape', :menu-open), 'menu-cancel', '候选菜单 Esc 取消';
    is route-key('CursorUp', :menu-open), 'menu-prev', '候选菜单上移';
    is route-key('KeypadTab', :menu-open), 'menu-next', '候选菜单下移';
    is route-key('Alt-k', :menu-open, :keymap(%('Alt-k' => 'history-prev'))),
        'menu-cancel', '菜单打开时历史键收敛为关闭菜单';
    is route-key('a', :menu-open), 'a', '菜单打开时可打印字符交给编辑器';

    is route-key('a'), 'a', '普通路由原样返回键名';
    nok route-key(Any).defined, '普通路由透传可打印字符';

    my $delegate = vi-delegate();
    ok route-vi-input('a') === $delegate, 'vi insert 可打印字符委托基类';
    is route-vi-input('a', :vi-mode<normal>), 'vi-a', 'vi normal 可打印字符映射 vi-action';
    is route-vi-input("\e", :vi-mode<normal>), 'Escape', 'vi 原始 ESC 映射为 Escape';
    ok route-vi-input('a', :uni-mode, :vi-mode<normal>) === $delegate,
        '符号输入优先于 vi normal';
    is route-vi-input('x', :vi-mode<normal>, :menu-open), 'vi-x',
        'vi normal + 菜单仍把可打印字符映射 vi 动作';
    ok route-vi-input('x', :vi-mode<insert>, :menu-open) === $delegate,
        'vi insert + 菜单委托基类处理导航';
}

# ── 3. Overlay：覆盖层 UI 状态迁移 ────────────────────────────────────
{
    my $ov = Rakuish::REPL::Keymap::Overlay.new;
    is $ov.menu-win, 8, '菜单窗口固定 8 行';
    ok $ov.highlight-on, '高亮默认开启';
    nok $ov.blocks-background-refresh, '无覆盖层时允许后台刷新';

    $ov.set-menu(('a', 'b', 'c'), ('a', 'b', 'c'));
    is $ov.menu-items.elems, 3, 'set-menu 载入候选';
    is $ov.menu-idx, 0, 'set-menu 回到第一项';
    $ov.menu-open = True;
    ok $ov.blocks-background-refresh, '菜单打开阻止后台刷新';
    ok $ov.move-menu(1), '菜单可下移';
    is $ov.menu-idx, 1, '菜单下标前进';
    ok $ov.move-menu(-2), '菜单可负向循环';
    is $ov.menu-idx, 2, '负向下标回绕到末尾';
    $ov.menu-drawn = 4;
    is $ov.close-menu, 4, 'close-menu 返回已画行数';
    nok $ov.menu-open, 'close-menu 关闭菜单';
    is $ov.menu-drawn, 0, 'close-menu 清空已画行数';
    nok $ov.move-menu(1), '菜单关闭时 move-menu 不移动';

    my @many = (^20).map({ "item-$_" });
    $ov.set-menu(@many, @many);
    $ov.menu-open = True;
    $ov.menu-idx = 10;
    is $ov.menu-scroll(8), 3, '高亮项超出下沿时滚动窗口';
    $ov.menu-idx = 0;
    is $ov.menu-scroll(8), 0, '高亮项在上沿外时窗口回到 0';
    $ov.menu-idx = 19;
    is $ov.menu-scroll(8), 12, '滚动窗口不超过最大偏移';
    is $ov.menu-last-index(8), 20, 'menu-last-index 扣除窗口偏移';

    $ov.uni-mode = True;
    $ov.sig-hint = 'foo(Int)';
    $ov.sig-hint-drawn = 1;
    $ov.search-active = True;
    $ov.search-query = 'say';
    $ov.highlight-on = False;
    $ov.reset-line;
    nok $ov.uni-mode, 'reset-line 关闭符号输入态';
    nok $ov.menu-open, 'reset-line 关闭菜单';
    is $ov.sig-hint, '', 'reset-line 清空签名提示';
    is $ov.sig-hint-drawn, 0, 'reset-line 清空提示行数';
    ok $ov.search-active, 'reset-line 保留检索态';
    is $ov.search-query, 'say', 'reset-line 保留检索词';
    nok $ov.highlight-on, 'reset-line 不改高亮开关';

    $ov.menu-open = True;
    $ov.uni-mode = True;
    $ov.reset-editor;
    nok $ov.menu-open, 'reset-editor 清菜单';
    nok $ov.uni-mode, 'reset-editor 清符号输入态';
    $ov.sig-hint-drawn = 1;
    ok $ov.blocks-background-refresh, '签名提示条打开阻止后台刷新';
}

# ── 4. View：候选归一化、宽度、滚动与菜单行 ────────────────────────────
{
    my &cw = -> $ch { $ch eq '界' ?? 2 !! 1 };
    is fit-width('ab界d', 4, &cw), 'ab界', 'fit-width 按显示宽度截断宽字符';
    is pad-width('ab界', 6, &cw), 'ab界  ', 'pad-width 按显示宽度补齐';
    is pad-width('abc界', 4, &cw), 'abc ', 'pad-width 超宽时截掉宽字符并补齐';

    my ($items, $labels) = normalize-candidates(
        ('say ', 'say', 'cli ', "bad\x1bname", '   ', 'cli'));
    is-deeply $labels.List, ('say', 'cli', 'badname').List,
        'normalize-candidates 去尾随空白/控制字符并去重';
    is-deeply $items.List, ('say ', 'cli ', "bad\x1bname").List,
        'normalize-candidates 同标签保留带空格的原始插入串';
    my ($it2, $lb2) = normalize-candidates(('go', 'go ', 'go'));
    is-deeply $it2.List, ('go ',).List, '后出现的更长原始候选替换较短项';
    is-deeply $lb2.List, ('go',).List, '替换后标签仍去尾随空白';

    is scroll-offset(0, 20, 0, 8), 0, 'scroll-offset 首项不滚动';
    is scroll-offset(8, 20, 0, 8), 1, 'scroll-offset 到窗口下沿推进';
    is scroll-offset(19, 20, 0, 8), 12, 'scroll-offset 不超过最大偏移';
    is scroll-offset(2, 20, 5, 8), 2, 'scroll-offset 向上收回窗口';
    is scroll-offset(0, 3, 10, 8), 0, 'scroll-offset 候选少于窗口时归零';

    my %pal = 'b-cyan' => '<C>', reset => '<R>', gray => '<G>';
    my $lines = menu-lines(
        &cw,
        -> $s { $s eq 'git ' ?? 'git [opts]' !! '' },
        -> $s { '' },
        :items(('git ', 'ls ', 'raku ')),
        :labels(('git', 'ls', 'raku')),
        :idx(1), :off(0), :term(40), :pal(%pal), :win(8),
    );
    is $lines.elems, 4, 'menu-lines 输出可见行 + 页脚';
    ok $lines[0].contains('git') && $lines[0].contains('git [opts]'),
        '菜单首行显示名称与签名摘要';
    ok $lines[1].contains('❯') && $lines[1].contains('ls'),
        '高亮行带 ❯ 前缀';
    ok $lines[3].contains('2/3'), '页脚显示当前项/总数';
    ok $lines[3].contains('<G>'), '页脚使用灰色';

    my $detail = menu-lines(
        &cw,
        -> $s { '' },
        -> $s { $s eq '$x' ?? 'Int $x' !! '' },
        :items(('$x',)), :labels(('$x',)),
        :idx(0), :off(0), :term(40), :pal(%pal), :win(8),
    );
    ok $detail[0].contains('Int $x'), '无外层签名时右列显示参数详情';

    my $narrow = menu-lines(
        &cw,
        -> $s { 'very-long-signature' },
        -> $s { '' },
        :items(('a',)), :labels(('a',)),
        :idx(0), :off(0), :term(20), :pal(%pal), :win(8),
    );
    nok $narrow[0].contains('very-long-signature'),
        '窄终端退回单列，不挤签名列';
    ok $narrow[0].contains('❯'), '窄终端仍保留高亮前缀';

    my @ten = (^10).map({ "c$_" });
    my $windowed = menu-lines(
        &cw,
        -> $s { '' },
        -> $s { '' },
        :items(@ten), :labels(@ten),
        :idx(4), :off(4), :term(40), :pal(%pal), :win(3),
    );
    is $windowed.elems, 4, 'menu-lines 按 off/win 截取窗口';
    ok $windowed[0].contains('c4'), '窗口从 off 对应候选开始';
    ok $windowed[3].contains('5/10'), '页脚计数包含窗口偏移';
}

# ── 5. Services：provider 槽位、缓存、历史快照与符号表 ─────────────────
{
    my $svc = Rakuish::REPL::Keymap::Services.new;
    is $svc.completions('x', 1).elems, 0, '默认 completion provider 返回空';
    is $svc.marks-for('x', '').elems, 0, '默认 marks provider 返回空';

    $svc.set-completion-provider(-> $l, $p { ('sync-a', 'sync-b', '') });
    is-deeply $svc.candidates('x', 1).List, ('sync-a', 'sync-b').List,
        '无 live 缓存时回退同步 provider 并过滤空串';
    $svc.set-live-complete(:cache(-> $l, $p { ('live-a', '') }));
    is-deeply $svc.candidates('x', 1).List, ('live-a',).List,
        'live 缓存命中优先于同步 provider';
    $svc.set-live-complete(:cache(-> $l, $p { Nil }));
    is-deeply $svc.candidates('x', 1).List, ('sync-a', 'sync-b').List,
        'live 缓存未就绪时回退同步 provider';

    my Int $mcalls = 0;
    $svc.set-marks-provider(-> $line { $mcalls++; ('m1',) });
    is-deeply $svc.marks-for('abc', '').List, ('m1',).List, 'marks-for 返回同步 marks';
    is-deeply $svc.marks-for('abc', '').List, ('m1',).List, 'marks-for 第二次命中缓存';
    is $mcalls, 1, '同步 marks 缓存只调用一次 provider';
    $svc.marks-for('abc', 'cont');
    is $mcalls, 2, '续行源码改变时缓存失效';
    $svc.set-async-marks(:enabled(True), :cache(-> $l, $c { ('async-m',) }));
    is-deeply $svc.marks-for('abc', '').List, ('async-m',).List,
        '异步 marks 模式读缓存';
    is $mcalls, 2, '异步 marks 模式不调用同步 provider';
    $svc.set-async-marks(:enabled(False));

    $svc.set-history-provider(-> { ('a', 'b', 'a', 'c') });
    is-deeply $svc.history().List, ('a', 'b', 'a', 'c').List,
        'history() 返回真实历史并刷新快照';
    is-deeply $svc.history-snapshot().List, ('a', 'b', 'a', 'c').List,
        'history-snapshot 保留完整历史';
    is-deeply $svc.history-hint().List, ('b', 'a', 'c').List,
        'history-hint 去重并保持旧→新顺序';
    $svc.set-history-provider(-> { ('  x  ', 'x', '') });
    $svc.history();
    is-deeply $svc.history-hint().List, ('x',).List,
        'history-hint 去空白、去重';

    my @many = (^80).map({ "line-$_" }).List;
    $svc.set-history-provider(-> { @many });
    $svc.history();
    is $svc.history-snapshot().elems, 80, '快照保留全部历史条目';
    is $svc.history-hint().elems, 64, 'history-hint 最多保留最近 64 条';
    is $svc.history-hint()[*-1], 'line-79', 'history-hint 末条是最新历史';
    is $svc.history-hint()[0], 'line-16', 'history-hint 只截取最近 64 条';

    my Int $provider-calls = 0;
    $svc.set-history-provider(-> { $provider-calls++; ('main-only',) });
    is-deeply $svc.render-history().List, ('main-only',).List,
        '主线程 render-history 可刷新真实 provider';
    is $provider-calls, 1, '主线程调用一次 provider';
    $provider-calls = 0;
    my Int $bg-calls = 0;
    $svc.set-history-provider(-> { $bg-calls++; ('bg-should-not-see',) });
    my List $bg-got = ().List;
    my $thr = Thread.start({ $bg-got = $svc.render-history().List });
    $thr.join;
    is $bg-calls, 0, '后台线程 render-history 不调用真实 history provider';
    is-deeply $bg-got.List, ('main-only',).List,
        '后台线程 render-history 只读主线程快照';

    $svc.set-symbol-table((
        %(name => 'foo', kind => 'sub', sig => '(Int $x)', sigs => ('(Int)', '(Str)')),
        %(name => 'Bar', kind => 'type'),
        %(name => 'ignored', kind => 'var'),
        %(name => '', kind => 'sub'),
    ));
    is $svc.sym-kind('foo'), 'sub', '符号表记录 sub';
    is $svc.sym-kind('Bar'), 'type', '符号表记录 type';
    is $svc.sym-kind('ignored'), '', '符号表忽略非 sub/type';
    is $svc.symbol-sig('foo'), '(Int $x)', '符号表保留主签名';
    is-deeply $svc.symbol-sigs('foo').List, ('(Int)', '(Str)').List,
        '符号表保留重载签名列表';
    is $svc.sym-kinds().elems, 2, 'sym-kinds 只含有效条目';

    my $cli = 42;
    $svc.set-current-cli($cli);
    is $svc.current-cli, $cli, 'current-cli 保存当前编辑器';
    ok $svc.render-lock().defined, 'render-lock 返回共享锁对象';
}

# ── 6. 历史提示排序与 `!` 补全不混入 Raku 内置名 ──────────────────────
{
    my $s = Rakuish::REPL::Session.new(:snapshot-on(False));
    my @p-hist = $s.completions('p', 1, :history-hint(['pairs'])).List;
    is @p-hist.head(1), 'pairs', 'history-hint 把用过的词提升到首位';
    my @p-plain = $s.completions('p', 1).List;
    is @p-plain.head(1), 'print', '无 history-hint 时保持来源优先级';

    my @bang = $s.completions('! r', 3, :history-hint(['raku -v', 'return'])).List;
    nok @bang.first({ .Str.trim eq '! return' }),
        '! r 不出现 Raku 内置名 return';
    nok @bang.first({ .Str.trim eq '! repeat' }),
        '! r 不出现 Raku 内置名 repeat';
    ok @bang.first({ .Str.trim eq '! raku' }),
        '! r 仍包含历史/path 里的 raku';
    ok @bang.all.starts-with('! '),
        '! r 候选保持 ! 命令形态';
}

done-testing;
