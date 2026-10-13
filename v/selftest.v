module selftest

import os
import shell_lexer
import shell_parser
import shell_expand
import rakuish

// ── Rakuish shell 层回归测试 ──────────────────────────────────────
// 跑法：cd v && /home/zby/v/v -o rakuish . && ./rakuish --selftest
// （不用 v test —— 它把 _test.v 当独立文件编译，不走工程模块解析，
//  import 同目录模块会 not found。实测踩的坑。）
//
// V 字符串备忘（本轮连踩三次）：
//   · 反引号字符串不支持 $（会被当字符字面量，直接编译错）
//   · 单引号字符串**支持** ${} 与 $NAME 插值 —— 消息文本里的 $
//     会被当变量插值报 undefined ident；含 $ 字面量一律双引号 + \$
//   · 多返回值 (string, string) 不能直接 << 进数组 ——
//     函数改返回 [2]string 固定数组字面量
//   · V 0.5 的 match 未经验证，main 里用 if-else 链更稳

fn t_lex_quotes_kept_in_text() [2]string {
	toks := shell_lexer.lex("echo 'a \$B' \"c d\"")
	if toks.len != 3 {
		return ['lexer: 引号词切分', "期望 3 个 token，实际 ${toks.len}"]
	}
	if toks[1].text != "'a \$B'" {
		return ['lexer: 单引号文本保留', "期望 'a \$B'，实际 ${toks[1].text}"]
	}
	if toks[2].text != "\"c d\"" {
		return ['lexer: 双引号文本保留', "期望 \"c d\"，实际 ${toks[2].text}"]
	}
	if !toks[1].quoted {
		return ['lexer: quoted 标记', '单引号词 quoted 应为 true']
	}
	return ['lexer: 引号保留', '']
}

fn t_lex_append_redirect() [2]string {
	toks := shell_lexer.lex('echo hi >> log.txt')
	if toks.len != 4 || toks[2].text != '>>' {
		return ['lexer: >> 追加', "token2=${toks[2].text}（曾把 >> 拆成两个 >）"]
	}
	return ['lexer: >> 追加', '']
}

fn t_lex_pipe_and_semi() [2]string {
	toks := shell_lexer.lex('a | b ; c')
	if toks.len != 5 || toks[1].text != '|' || toks[3].text != ';' {
		return ['lexer: 管道与分号', "toks.len=${toks.len}"]
	}
	return ['lexer: 管道与分号', '']
}

fn t_parser_pipeline_structure() [2]string {
	pipes := shell_parser.parse('echo hi | tr a-z A-Z ; ls -l')
	if pipes.len != 2 {
		return ['parser: 流水线条数', "期望 2，实际 ${pipes.len}"]
	}
	if pipes[0].commands.len != 2 || pipes[0].commands[0].args.len != 2 {
		return ['parser: 管道内命令', "commands.len=${pipes[0].commands.len}"]
	}
	if pipes[1].commands.len != 1 {
		return ['parser: 分号后命令', "commands.len=${pipes[1].commands.len}"]
	}
	return ['parser: 流水线结构', '']
}

fn t_expand_arg_single_quote_literal() [2]string {
	os.setenv('RK_TEST', 'xyz', true)
	// bash 语义：单引号内一切原样（「先剥壳后展开」在这里出错）
	got := shell_expand.expand_arg("'a \$RK_TEST'")
	if got != "a \$RK_TEST" {
		return ['expand: 单引号不展开', "期望 a \$RK_TEST，实际 ${got}"]
	}
	return ['expand: 单引号不展开', '']
}

fn t_expand_arg_double_quote_expands() [2]string {
	os.setenv('RK_TEST', 'xyz', true)
	got := shell_expand.expand_arg("\"a \$RK_TEST\"")
	if got != 'a xyz' {
		return ['expand: 双引号展开', "期望 a xyz，实际 ${got}"]
	}
	return ['expand: 双引号展开', '']
}

fn t_expand_arg_bare_var() [2]string {
	os.setenv('RK_TEST', 'xyz', true)
	if shell_expand.expand_arg("a\$RK_TEST") != 'axyz' {
		return ['expand: 裸变量拼接', '拼接失败']
	}
	if shell_expand.expand_arg("\${RK_TEST}b") != 'xyzb' {
		return ['expand: 花括号变量', '花括号形式失败']
	}
	return ['expand: 裸变量与花括号', '']
}

fn t_expand_arg_escaped_dollar() [2]string {
	os.setenv('RK_TEST', 'xyz', true)
	// 裸 \$ 与双引号内 \$ 都应该是字面 $，且阻止后续展开
	if shell_expand.expand_arg("a\\\$RK_TEST") != "a\$RK_TEST" {
		return ['expand: 裸反斜杠美元', '未阻止展开']
	}
	if shell_expand.expand_arg("\"a\\\$RK_TEST\"") != "a\$RK_TEST" {
		return ['expand: 双引号内转义美元', '未阻止展开']
	}
	return ['expand: 转义美元符', '']
}

fn t_expand_arg_mixed_quotes() [2]string {
	os.setenv('RK_TEST', 'xyz', true)
	got := shell_expand.expand_arg("x'y'\$RK_TEST\"z\"")
	if got != 'xyxyzz' {
		return ['expand: 混合引号', "期望 xyxyzz（x+y+xyz+z），实际 ${got}"]
	}
	return ['expand: 混合引号', '']
}

fn t_detect_escape_eval() [2]string {
	e := rakuish.detect_escape("eval \"my \$x = 1\"")
	if !e.is_escape || e.code != "my \$x = 1" {
		return ['逃逸层: eval 识别', "is_escape=${e.is_escape} code=${e.code}"]
	}
	e2 := rakuish.detect_escape('echo hi')
	if e2.is_escape {
		return ['逃逸层: 普通行不误判', 'echo hi 被当成逃逸']
	}
	return ['逃逸层: eval 识别', '']
}

fn t_raku_block() [2]string {
	if !rakuish.raku_block_open('raku {') || !rakuish.raku_block_open('raku{') {
		return ['raku 块: 开块识别', 'raku { 未识别']
	}
	if rakuish.raku_block_open('echo hi') {
		return ['raku 块: 普通行不误判', 'echo hi 被当成 raku 块']
	}
	return ['raku 块: 识别', '']
}

fn t_run_line_shell_routing() [2]string {
	os.setenv('RK_NAME', 'rakuish', true)
	mut s := rakuish.Session{
		vars: {}
	}
	// 批处理模式（passthrough=false）走 execute_opt 捕获 stdout
	out := rakuish.run_line(mut s, "echo \$RK_NAME")
	if out.is_raku {
		return ['路由: 普通行走 shell', '被误判为逃逸']
	}
	if out.stdout.trim_space() != 'rakuish' {
		return ['路由: 外部命令输出', "期望 rakuish，实际 ${out.stdout.trim_space()}"]
	}
	return ['路由: 普通行走 shell', '']
}

fn t_run_line_export_then_expand() [2]string {
	mut s := rakuish.Session{
		vars: {}
	}
	rakuish.run_line(mut s, 'export RK_EXPORTED=yes')
	out := rakuish.run_line(mut s, "echo \$RK_EXPORTED")
	if out.stdout.trim_space() != 'yes' {
		return ['内建: export 后展开', "期望 yes，实际 ${out.stdout.trim_space()}"]
	}
	if !out.env_prefix.contains('RK_EXPORTED') {
		return ['白皮书 §4: env_prefix', '前缀里没有 RK_EXPORTED']
	}
	return ['内建: export 与 env_prefix', '']
}

fn t_run_line_escape_returns_code() [2]string {
	mut s := rakuish.Session{
		vars: {}
	}
	out := rakuish.run_line(mut s, 'eval "1 + 1"')
	if !out.is_raku || out.stdout != '1 + 1' {
		return ['路由: 逃逸行交回代码', "is_raku=${out.is_raku} code=${out.stdout}"]
	}
	return ['路由: 逃逸行交回代码', '']
}

pub fn run() int {
	mut cases := [][2]string{}
	cases << t_lex_quotes_kept_in_text()
	cases << t_lex_append_redirect()
	cases << t_lex_pipe_and_semi()
	cases << t_parser_pipeline_structure()
	cases << t_expand_arg_single_quote_literal()
	cases << t_expand_arg_double_quote_expands()
	cases << t_expand_arg_bare_var()
	cases << t_expand_arg_escaped_dollar()
	cases << t_expand_arg_mixed_quotes()
	cases << t_detect_escape_eval()
	cases << t_raku_block()
	cases << t_run_line_shell_routing()
	cases << t_run_line_export_then_expand()
	cases << t_run_line_escape_returns_code()
	mut pass := 0
	mut fail := 0
	for c in cases {
		if c[1] == '' {
			pass++
			println('  ok   ${c[0]}')
		} else {
			fail++
			println('  FAIL ${c[0]} —— ${c[1]}')
		}
	}
	println('')
	println('selftest: ${pass} 通过 / ${fail} 失败（共 ${pass + fail} 项）')
	return fail
}
