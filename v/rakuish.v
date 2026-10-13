module rakuish

import os
import shell_lexer
import shell_parser
import shell_expand
import raku_engine

// ── Rakuish v0.2：bash 式外壳 + Raku 逃逸层 ──────────────────────
//
// 路由规则（shell-design §1 的核心契约：**外壳层永不解析 Raku**）：
//   · 一行输入**默认**按 shell 解析执行（管道/重定向/glob/$VAR/内建）
//   · 只有两种形式穿过逃逸层进 Raku 引擎：
//       eval "Raku 代码"        —— 字符串边界
//       raku { ... }            —— 多行块
//   两个 parser 靠这个字符串边界隔开，各自只认自己的语法。
//
// 这样就**没有**「print 是内建还是 lpr」「_ 是不是变量」这类歧义 ——
// 外壳层根本不碰 Raku 语法。

pub struct ExecOutcome {
pub:
	handled bool     // 是否被内建处理掉了（true 则不该走外部命令）
	ok bool
	stdout string
	code int
	is_raku bool     // true 表示 stdout 里装的是待送引擎的 Raku 代码
	// shell → Raku 的 %*ENV 镜像前缀（白皮书 §4 字符串桥）。
	// 每次 export/set 之后都会变，调用方在送引擎前写到 engine.env_prefix。
	env_prefix string
}

pub struct Escape {
pub:
	is_escape bool
	code string
}

// ── 逃逸层：判定这一行是否该进引擎 ────────────────────────────────
pub fn detect_escape(line string) Escape {
	mut t := line.trim_space()
	if t.len < 4 {
		return Escape{ is_escape: false, code: '' }
	}
	if t.starts_with('eval ') || t.starts_with('eval(') {
		body := t[4..].trim_space()
		if body.len >= 2 {
			first := body[0]
			last := body[body.len - 1]
			if (first == `"` && last == `"`) || (first == 0x27 && last == 0x27) {
				return Escape{ is_escape: true, code: body[1..body.len - 1] }
			}
		}
		if body != '' {
			return Escape{ is_escape: true, code: body }
		}
	}
	return Escape{ is_escape: false, code: '' }
}

// raku { ... } 多行块
pub fn raku_block_open(line string) bool {
	t := line.trim_space()
	return t.starts_with('raku {') || t.starts_with('raku{')
}

pub fn raku_block_body(line string) string {
	t := line.trim_space()
	if t.starts_with('raku {') {
		return t[6..]
	}
	if t.starts_with('raku{') {
		return t[5..]
	}
	return t
}

// ── 会话 ──────────────────────────────────────────────────────────
fn C.chdir(&u8) int

pub struct Session {
pub mut:
	vars map[string]string
	// true = 外部命令直接继承 stdio（交互式 REPL 用，保留颜色/进度条）；
	// false = 捕获 stdout（批处理/测试用）
	passthrough bool
}

// 归一化路径（处理 .. 与重复 /）
fn normalize(path string) string {
	mut parts := []string{}
	for seg in path.split('/') {
		if seg == '..' {
			// V 数组没有 delete_at；用 slice 截掉最后一个元素
			if parts.len > 0 {
				parts = parts[..parts.len - 1]
			}
		} else if seg == '.' || seg == '' {
			continue
		} else {
			parts << seg
		}
	}
	return '/' + parts.join('/')
}

// cd：必须**在进程内**切换目录（fork 出去切了没用）
fn do_cd(target string) ExecOutcome {
	mut path := target
	if path == '' {
		path = os.getenv('HOME')
	}
	path = shell_expand.expand_vars(path)
	if path.starts_with('~') {
		path = os.getenv('HOME') + path[1..]
	}
	if !path.starts_with('/') {
		path = os.getwd() + '/' + path
	}
	norm := normalize(path)
	if !os.exists(norm) || !os.is_dir(norm) {
		return ExecOutcome{ handled: true, ok: false, stdout: 'cd: 没有那个目录: ${target}', code: 1 }
	}
	if unsafe { C.chdir(&char(norm.str)) } != 0 {
		return ExecOutcome{ handled: true, ok: false, stdout: 'cd: 失败', code: 1 }
	}
	return ExecOutcome{ handled: true, ok: true, stdout: '', code: 0 }
}

// 内建命令（必须在进程内生效）
fn run_builtin(mut s Session, name string, args []string) ExecOutcome {
	if name == 'cd' {
		mut t := ''
		if args.len > 0 {
			t = args[0]
		}
		return do_cd(t)
	}
	if name == 'export' {
		for a in args {
			pos := a.index('=') or { continue }
			key := a[..pos]
			val := a[pos + 1..]
			s.vars[key] = val
			os.setenv(key, val, true)
		}
		return ExecOutcome{ handled: true, ok: true, stdout: '', code: 0 }
	}
	if name == 'set' {
		if args.len >= 2 {
			s.vars[args[0]] = args[1]
		}
		return ExecOutcome{ handled: true, ok: true, stdout: '', code: 0 }
	}
	return ExecOutcome{ handled: false, ok: false, stdout: '', code: 127 }
}

// 把单个参数重新引用成 shell 安全的词。
// 批处理模式走 shell 字符串，unquote 之后 "a b" 变成裸值，
// 不重新加引号会被 shell 拆成两个词（实测踩坑：多行 echo 的第二段
// 被当成独立命令执行，报 sh: not found）。
fn shq(s string) string {
	if s.len == 0 {
		return "''"
	}
	mut safe := true
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == 32 || c == 9 || c == 34 || c == 0x27 || c == 36 || c == 96 || c == 92
			|| c == 42 || c == 63 || c == 91 || c == 35 || c == 126 {
			safe = false
			break
		}
		i++
	}
	if safe {
		return s
	}
	mut r := ''
	i = 0
	for i < s.len {
		c := s[i]
		if c == 34 || c == 36 || c == 96 || c == 92 {
			r += '\\'
		}
		r += c.ascii_str()
		i++
	}
	return '"' + r + '"'
}

// ── 执行一行 shell 命令（单命令 MVP；管道后面补）─────────────────
fn run_shell(mut s Session, cmd shell_parser.Command) ExecOutcome {
	if cmd.args.len == 0 {
		return ExecOutcome{ handled: false, ok: true, stdout: '', code: 0 }
	}
	// expand_arg = 引号感知的「展开 + 剥引号」一步完成
	//（先剥后展会把单引号内容也展开 —— 实测踩坑）
	name := shell_expand.expand_arg(cmd.args[0])
	mut rest := []string{}
	for i in 1 .. cmd.args.len {
		rest << shell_expand.expand_arg(cmd.args[i])
	}
	// 内建？
	bi := run_builtin(mut s, name, rest)
	if bi.handled {
		return bi
	}
	if s.passthrough {
		// REPL 模式：参数数组直通 execvp（**不走 shell**）——
		// 引号语义天然保留（"a b" 是一个参数）、无注入风险、
		// stdio 直接继承（颜色/进度条/交互式子命令都不丢）
		mut argv := []string{}
		argv << name
		for a in rest {
			argv << a
		}
		code := os.system_args(argv)
		if code < 0 {
			return ExecOutcome{
				handled: false
				ok: false
				stdout: '${name}: 命令未找到'
				code: 127
			}
		}
		return ExecOutcome{ handled: false, ok: code == 0, stdout: '', code: code }
	}
	// 批处理模式：拼回带引号的命令行交给 shell 捕获 stdout
	// （不能裸 join —— unquote 之后 "a b" 是裸值，会被 shell 拆成两个词）
	mut cmdline := shq(name)
	for a in rest {
		cmdline += ' ' + shq(a)
	}
	r := os.execute_opt(cmdline) or {
		msg := err.msg()
		code := 127
		if !msg.contains('ENOENT') && !msg.contains('not found') {
			// 程序跑起来了但退出码非 0 —— execute_opt 会把输出当错误返回
			return ExecOutcome{ handled: false, ok: false, stdout: msg, code: 1 }
		}
		return ExecOutcome{
			handled: false
			ok: false
			stdout: '${name}: 命令未找到'
			code: code
		}
	}
	return ExecOutcome{ handled: false, ok: true, stdout: r.output, code: r.exit_code }
}

// ── 顶层：一行的完整处理 ──────────────────────────────────────────
// 注意：run_line **不接管引擎**（见文件头「V 坑 33」）——
// 逃逸行只把代码原样返回（code 字段），由调用方送进引擎。
// 这样彻底避开 V 的可变引用传参死结。
pub fn run_line(mut s Session, line string) ExecOutcome {
	mut t := line.trim_space()
	if t == '' {
		return ExecOutcome{ handled: false, ok: true, stdout: '', code: 0 }
	}
	// ① 先看是不是逃逸层
	esc := detect_escape(t)
	if esc.is_escape {
		// 把 Raku 代码交回调用方执行（run_line 不碰引擎）
		return ExecOutcome{
			handled: true
			ok: true
			stdout: esc.code
			code: 0
			is_raku: true
			env_prefix: raku_engine.make_env_prefix(s.vars)
		}
	}
	// ② 默认按 shell 解析
	pipes := shell_parser.parse(t)
	mut last := ExecOutcome{ handled: false, ok: true, stdout: '', code: 0 }
	for p in pipes {
		for c in p.commands {
			last = run_shell(mut s, c)
			if !last.ok {
				return with_env(last, s)
			}
		}
	}
	// 注意：env_prefix 必须在**所有** return 之前重新生成 ——
	// export/set 是处理过程中才改 s.vars 的，函数开头算的那份是旧值。
	return with_env(last, s)
}

// 给结果补上当前的 %*ENV 镜像前缀。
// V 不支持 `mut x.field = ...`（那是声明语法），所以重新构造。
fn with_env(r ExecOutcome, s Session) ExecOutcome {
	return ExecOutcome{
		handled: r.handled
		ok: r.ok
		stdout: r.stdout
		code: r.code
		is_raku: r.is_raku
		env_prefix: raku_engine.make_env_prefix(s.vars)
	}
}