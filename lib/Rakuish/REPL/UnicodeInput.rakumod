unit module Rakuish::REPL::UnicodeInput;

# Rakuish::REPL::UnicodeInput —— 符号输入模式的符号表（1.2.0 / ADR-0079）。
#
# 只做一件事：名字 → 一个字符。名字匹配刻意保持「精确优先、小写回退」，
# 于是 `Gamma` 给 Γ、`gamma` 给 γ，而 `GAMMA` 也能落到小写那条路上。
# 表里没有的名字返回空串，由调用方决定回退成字面量 `\name`。
#
# 范围是产品决策（用户选定）：集合/逻辑运算符、数学/箭头/希腊字母、
# Emoji/表情。**不做**任意十六进制码位输入 —— 那是另一个功能，
# 混进来会让「输入名字」变成「输入两种语法」。

our %SYMBOLS is export = %(
    # ── 集合 / 逻辑 ──────────────────────────────────────────────
    'in'          => '∈',
    'notin'       => '∉',
    'ni'          => '∋',
    'notni'       => '∌',
    'subset'      => '⊂',
    'supset'      => '⊃',
    'subseteq'    => '⊆',
    'supseteq'    => '⊇',
    'nsubset'     => '⊄',
    'nsupset'     => '⊅',
    'union'       => '∪',
    'cup'         => '∪',
    'intersect'   => '∩',
    'cap'         => '∩',
    'setminus'    => '∖',
    'empty'       => '∅',
    'emptyset'    => '∅',
    'forall'      => '∀',
    'exists'      => '∃',
    'nexists'     => '∄',
    'and'         => '∧',
    'or'          => '∨',
    'not'         => '¬',
    'xor'         => '⊕',
    'oplus'       => '⊕',

    # ── 数学 ────────────────────────────────────────────────────
    'sum'         => '∑',
    'prod'        => '∏',
    'sqrt'        => '√',
    'inf'         => '∞',
    'infinity'    => '∞',
    'partial'     => '∂',
    'nabla'       => '∇',
    'integral'    => '∫',
    'approx'      => '≈',
    'ne'          => '≠',
    'neq'         => '≠',
    'le'          => '≤',
    'leq'         => '≤',
    'ge'          => '≥',
    'geq'         => '≥',
    'equiv'       => '≡',
    'pm'          => '±',
    'mp'          => '∓',
    'times'       => '×',
    'div'         => '÷',
    'cdot'        => '⋅',
    'degree'      => '°',

    # ── 箭头 ────────────────────────────────────────────────────
    'larr'        => '←',
    'leftarrow'   => '←',
    'rarr'        => '→',
    'rightarrow'  => '→',
    'uarr'        => '↑',
    'uparrow'     => '↑',
    'darr'        => '↓',
    'downarrow'   => '↓',
    'harr'        => '↔',
    'leftrightarrow' => '↔',
    'implies'     => '⇒',
    'iff'         => '⇔',
    'mapsto'      => '↦',

    # ── 希腊字母（小写）─────────────────────────────────────────
    'alpha'       => 'α',
    'beta'        => 'β',
    'gamma'       => 'γ',
    'delta'       => 'δ',
    'epsilon'     => 'ε',
    'zeta'        => 'ζ',
    'eta'         => 'η',
    'theta'       => 'θ',
    'iota'        => 'ι',
    'kappa'       => 'κ',
    'lambda'      => 'λ',
    'mu'          => 'μ',
    'nu'          => 'ν',
    'xi'          => 'ξ',
    'omicron'     => 'ο',
    'pi'          => 'π',
    'rho'         => 'ρ',
    'sigma'       => 'σ',
    'tau'         => 'τ',
    'upsilon'     => 'υ',
    'phi'         => 'φ',
    'chi'         => 'χ',
    'psi'         => 'ψ',
    'omega'       => 'ω',

    # ── 希腊字母（大写）─────────────────────────────────────────
    'Gamma'       => 'Γ',
    'Delta'       => 'Δ',
    'Theta'       => 'Θ',
    'Lambda'      => 'Λ',
    'Xi'          => 'Ξ',
    'Pi'          => 'Π',
    'Sigma'       => 'Σ',
    'Phi'         => 'Φ',
    'Psi'         => 'Ψ',
    'Omega'       => 'Ω',

    # ── Emoji / 表情 ────────────────────────────────────────────
    'smile'       => '😄',
    'heart'       => '❤️',
    'thumbsup'    => '👍',
    'clap'        => '👏',
    'wave'        => '👋',
    'eyes'        => '👀',
    'thinking'    => '🤔',
    'cool'        => '😎',
    'tada'        => '🎉',
    'party'       => '🎉',
    'rocket'      => '🚀',
    'fire'        => '🔥',
    'star'        => '⭐',
    'sparkles'    => '✨',
    'check'       => '✅',
    'cross'       => '❌',
    'x'           => '❌',
    'warning'     => '⚠️',
    'bug'         => '🐛',
    'coffee'      => '☕',
    'cat'         => '🐱',
    'dog'         => '🐶',
    'rainbow'     => '🌈',
    'zap'         => '⚡',
    'bulb'        => '💡',
    'lock'        => '🔒',
    'key'         => '🔑',
    'gift'        => '🎁',
    'music'       => '🎵',
    'book'        => '📚',
    'trophy'      => '🏆',
    '100'         => '💯',
    'robot'       => '🤖',
    'computer'    => '💻',
);

# 分类视图（`help unicode` 用）。顺序即展示顺序。这里只列名字，字符仍从
# %SYMBOLS 取；分类与总表的并集一致性由 t/104 守着（防新增符号忘记归类）。
our constant SYMBOL-GROUPS is export = (
    '集合 / 逻辑' => <in notin ni notni subset supset subseteq supseteq nsubset
                     nsupset union cup intersect cap setminus empty emptyset forall
                     exists nexists and or not xor oplus>,
    '数学' => <sum prod sqrt inf infinity partial nabla integral approx ne neq le
              leq ge geq equiv pm mp times div cdot degree>,
    '箭头' => <larr leftarrow rarr rightarrow uarr uparrow darr downarrow harr
              leftrightarrow implies iff mapsto>,
    '希腊字母（小写）' => <alpha beta gamma delta epsilon zeta eta theta iota kappa
                        lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi
                        omega>,
    '希腊字母（大写）' => <Gamma Delta Theta Lambda Xi Pi Sigma Phi Psi Omega>,
    'Emoji / 表情' => <smile heart thumbsup clap wave eyes thinking cool tada party
                     rocket fire star sparkles check cross x warning bug coffee cat
                     dog rainbow zap bulb lock key gift music book trophy 100 robot
                     computer>,
);

# 名字 → 字符。允许前导反斜杠（用户可能连 `\` 一起敲）、允许首尾空白；
# 精确名优先，找不到再按小写试一次。未知返回空串。
our sub symbol-char(Str $name --> Str) is export {
    my Str $n = $name.trim;
    $n = $n.substr(1).trim while $n.starts-with(chr(92));
    return '' unless $n.chars;
    return %SYMBOLS{$n} if %SYMBOLS{$n}:exists;
    my Str $lc = $n.lc;
    %SYMBOLS{$lc}:exists ?? %SYMBOLS{$lc} !! '';
}

# 全部可输入名字（去重、排序）。菜单 / 文档 / 测试从这里取，避免各写一份。
our sub symbol-names(--> List) is export {
    %SYMBOLS.keys.sort.List;
}
