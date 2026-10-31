unit module Rakuish::Shell::Expand;

use Rakuish::Shell::Lexer;
use Rakuish::Shell::Session;

# Rakuish::Shell::Expand —— 外壳层展开（shell-design §4.3）
#
# 移植自 v/shell_expand.v（V 版 194 行）。
#
# ── 与 V 版的两处实质差异 ──────────────────────────────────────────
# ① **引号感知必须一步到位**（V 版已修对，本版保持）。
#    正确顺序是「按上下文展开 + 同时剥引号」；若拆成「先剥壳、再展开」，
#    单引号上下文就丢了 —— `echo 'a $B'` 会被错误展开成 `a <B的值>`
#    （bash 语义：单引号内一切原样，包括反斜杠）。
#    本版用**一个状态机**同时做两件事，天然不可能出现顺序错。
#
# ② **裸模式的反斜杠转义任意字符**（V 版只认一个白名单）。
#    bash 语义：`\` 后面**任何**字符都被转义（`a\bc` = `abc`）。
#    V 版的 `is_escapable` 白名单会让 `a\bc` 变成 `a` + `\bc`（两个词）。
#
# 变量取值走 `%*ENV`（而不是 V 版的 `os.getenv`）—— 因为 REPL 的
# 环境变量镜像就在 `%*ENV` 里（shell 变量 → Raku 变量的字符串桥），
# 走 `%*ENV` 才能看到 REPL 里刚 export 的变量。

our $BSL    = chr(92);
our $SQUOTE = chr(39);
our $DQUOTE = chr(34);
our $TICK   = chr(96);

# ── 环境变量取值（未定义 → 空串，与 bash 一致）────────────────────
#
# 查表顺序：**会话变量优先**，再退到 `%*ENV`。
#
# 为什么会话变量优先（而不是反过来）：会话变量是 REPL 里**显式设置**的
# （`!export FOO=bar`），它是「用户的意思」；而 `%*ENV` 里可能还留着
# 同名的旧值（例如从父进程继承来的）。bash 的语义也是「后设的覆盖先设的」。
#
# 委托给 `Session::get-var` —— 那边是**唯一**的实现
# （两边各写一份的话，改一处忘另一处就会出现「展开层看到了、
# 内建层看不到」这种极难查的不一致）。
our sub env-get(Str $name, Hash $over = Hash.new --> Str) is export {
    lookup($name, $over)
}

# ── 从 $i（`$` 处）展开一个变量 ───────────────────────────────────
# 返回展开值；`@adv[0]` 写回消耗的字符数。
#
# 用数组当「输出参数」而不是标量：Raku 的 sub 形参默认**不可变**，
# 标量形参改了调用方看不见（`my $x = 0; f($x)` 里 f 改 $x 无效），
# 而数组是**可变容器**且按引用传递 —— 这是 Raku 里传输出参数的标准做法。
our sub expand-var-at(Str $s, Int $i, @adv, Hash $over = Hash.new --> Str) is export {
    @adv[0] = 1;
    return '$' if $i + 1 >= $s.chars;

    my $nx = $s.substr($i + 1, 1);

    # ${VAR}
    if $nx eq '{' {
        my $rest = $s.substr($i + 2);
        # `index` 找不到时返回 **Nil 而不是 -1** —— 直接比 >= 0 会报
        # "Use of Nil in numeric context"。必须 `// -1` 兜住。
        my $close = index($rest, '}') // -1;
        if $close >= 0 {
            my $name = $rest.substr(0, $close);
            @adv[0] = 2 + $close + 1;
            return env-get($name, $over);
        }
        return '${';            # 没闭合 → 当字面量
    }

    # $VAR
    if is-name-char($nx) {
        my $j = $i + 1;
        my $name = q{};
        while $j < $s.chars {
            my $c = $s.substr($j, 1);
            last unless is-name-char($c);
            $name ~= $c;
            $j++;
        }
        @adv[0] = $j - $i;
        return env-get($name, $over);
    }

    '$'                        # 落单的 $ → 字面量
}

# ── 展开一个词（含剥引号）────────────────────────────────────────
# bash 规则：
#   单引号内：一切原样（**连反斜杠都不转义**）
#   双引号内：$VAR 展开；`\` 只对 " \ $ ` 四个字符有转义意义
#   裸位置  ：$VAR 展开；`\` 转义任意字符（反斜杠本身被去掉）
our sub expand-arg(Str $s, Hash $over = Hash.new --> Str) is export {
    my $out = q{};
    my @ch = $s.comb;          # 逐字符必须 `.comb`（`.chars` 是字符数！见 Lexer 文件头）
    my $n = @ch.elems;
    my $i = 0;
    my $mode = 'bare';

    while $i < $n {
        my $c = @ch[$i];

        # ── 单引号段 ──────────────────────────────────────────────
        if $mode eq 'single' {
            if $c eq $SQUOTE { $mode = 'bare' }
            else { $out ~= $c }
            $i++;
            next;
        }

        # ── 双引号段 ──────────────────────────────────────────────
        if $mode eq 'double' {
            if $c eq $DQUOTE { $mode = 'bare'; $i++; next }
            if $c eq $BSL and $i + 1 < $n {
                my $nx = @ch[$i + 1];
                # bash：双引号内反斜杠只对 " \ $ ` 有转义意义，
                # 其余情况反斜杠**保留**（`\n` 在双引号里就是 `\n` 两个字符）
                if $nx eq $DQUOTE or $nx eq $BSL or $nx eq '$' or $nx eq $TICK {
                    $out ~= $nx;
                    $i += 2;
                    next;
                }
            }
            if $c eq '$' {
                my @adv = 0;
                my $txt = expand-var-at($s, $i, @adv, $over);
                $out ~= $txt;
                $i += @adv[0];
                next;
            }
            $out ~= $c;
            $i++;
            next;
        }

        # ── 裸位置 ────────────────────────────────────────────────
        # 词首的 ~ / ~/ → 家目录展开（bash 语义）。
        # 必须在**裸位置**才做：引号里的 `~` 是字面量。
        if $i == 0 and $c eq '~' {
            my $home = env-get('HOME');
            if $i + 1 >= $n {
                $out ~= $home;
                $i++;
                next;
            }
            if @ch[$i + 1] eq '/' {
                $out ~= $home ~ '/';
                $i += 2;
                next;
            }
        }
        if $c eq $SQUOTE { $mode = 'single'; $i++; next }
        if $c eq $DQUOTE { $mode = 'double'; $i++; next }
        if $c eq $BSL and $i + 1 < $n {
            # bash：裸位置反斜杠转义**任意**字符，反斜杠本身去掉
            $out ~= @ch[$i + 1];
            $i += 2;
            next;
        }
        if $c eq '$' {
            my @adv = 0;
            my $txt = expand-var-at($s, $i, @adv, $over);
            $out ~= $txt;
            $i += @adv[0];
            next;
        }
        $out ~= $c;
        $i++;
    }

    $out
}

# ── glob 匹配（不用正则）───────────────────────────────────────────
# 双指针 + 回溯（遇 `*` 记位置，失败就回退一格重试）。
#
# **刻意不用正则**：HANDOFF §4.1 记着两个 Raku 实现在正则上语义不一致且
# **静默给出不同结果**。glob 只是 `*` / `?` 两个元字符，手写匹配器
# 两个实现上必然逐字符一致。
our sub glob-match(Str $name, Str $pat --> Bool) is export {
    my @n = $name.comb;
    my @p = $pat.comb;
    my $i = 0;                # 名字指针
    my $j = 0;                # 模式指针
    my $star = -1;            # 最近一个 `*` 在模式里的位置
    my $mark = 0;             # 回溯时名字要回退到的位置

    while $i < @n.elems {
        if $j < @p.elems and (@p[$j] eq '?' or @p[$j] eq @n[$i]) {
            $i++;
            $j++;
            next;
        }
        if $j < @p.elems and @p[$j] eq '*' {
            $star = $j;
            $mark = $i;
            $j++;
            next;
        }
        if $star >= 0 {
            # 回溯：让 `*` 多吃一个字符
            $j = $star + 1;
            $mark++;
            $i = $mark;
            next;
        }
        return False;
    }
    # 名字用完了，模式剩下的必须全是 `*`
    while $j < @p.elems and @p[$j] eq '*' { $j++ }
    $j == @p.elems
}

# 这个 glob 模式我们**能**处理吗？
# 不能的情况：目录部分也含 glob 字符（`*/foo`）、含字符类（`[abc]`）。
# 这两种交给 sh（bash 的 globstar / 字符类语义我们不实现），
# 半懂半猜比不支持更糟。
our sub glob-supportable(Str $pattern --> Bool) is export {
    return False if $pattern.contains('[') or $pattern.contains(']');
    my $idx = $pattern.rindex('/');
    return True if $idx < 0;
    my $dir = $pattern.substr(0, $idx);
    return False if $dir.contains('*') or $dir.contains('?');
    True
}

# ── glob 展开 ──────────────────────────────────────────────────────
# bash 语义：
#   · 无匹配 → **原样保留**（不是报错、也不是空）
#   · 不匹配以 `.` 开头的隐藏文件（除非模式本身以 `.` 开头）
#   · 结果**按字典序**（bash 排序；`dir()` 给的是 readdir 顺序，不排序）
# 注意：**不要写 `--> List`**。容器返回标注跨实现不兼容
# （MoarVM 拒绝 `--> List`，因为实际给的是 Seq；rakupp 拒绝 `--> Seq`）——
# 这是 Slow.rakumod 文件头记过的坑。这里干脆不标返回类型。
our sub glob-expand(Str $pattern) is export {
    my $dir;
    my $pat;
    my $prefix;

    my $idx = $pattern.rindex('/');
    if $idx >= 0 {
        $dir = $pattern.substr(0, $idx);
        $pat = $pattern.substr($idx + 1);
        $prefix = $dir ~ '/';
        $dir = '.' if $dir eq q{};
    }
    else {
        $dir = '.';
        $pat = $pattern;
        $prefix = q{};
    }

    my @hits;
    my $entries = try { dir($dir) };
    if $entries {
        for @($entries) -> $e {
            # basename **用字符串切**，不用 IO::Path 的方法 ——
            # 实测两个后端的 IO::Path 都**没有** `.name` 方法
            # （MoarVM 与 rakupp 都没有），用了直接报
            # "No such method 'name' for invocant of type 'IO::Path'"。
            my $full = $e.Str;
            my $slash = $full.rindex('/');
            my $name = $slash >= 0 ?? $full.substr($slash + 1) !! $full;
            # 隐藏文件规则：模式不以 `.` 开头时，`*` 不匹配点开头的名字
            next if $name.starts-with('.') and not $pat.starts-with('.');
            next unless glob-match($name, $pat);
            @hits.push: $prefix ~ $name;
        }
    }
    return ($pattern,) if @hits.elems == 0;
    @hits.sort
}

# ── 展开一整条命令的参数 ─────────────────────────────────────────
# 顺序：**先展开（含剥引号）→ 再对「未被引号保护」的词做 glob**。
# glob 必须在展开之后：模式里可能有变量（`$DIR/*.txt`）。
# 而「是否 glob」要看**原始词**里有没有裸位置的 `*`/`?`
# （引号里/转义掉的都不算）—— 判据见 Lexer::has-unquoted-glob。
our sub expand-args(List $args, Hash $over = Hash.new) is export {
    my @out;
    for @($args) -> $raw {
        my $expanded = expand-arg($raw, $over);
        if has-unquoted-glob($raw) {
            for @(glob-expand($expanded)) -> $g { @out.push: $g }
        }
        else {
            @out.push: $expanded;
        }
    }
    @out
}
