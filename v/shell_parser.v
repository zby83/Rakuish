module shell_parser

import shell_lexer

// 外壳层语法（shell-design 4.2）
// Pipeline：; 分隔；每条流水线内 | 分段为 Command；每个 Command 带重定向。
//
// V 坑（已踩）：for 循环变量默认不可变，必须 `mut i := 0`。

pub enum RedirKind {
	in
	out
	append
}

pub struct Redirect {
pub:
	kind RedirKind
	target string
}

pub struct Command {
pub:
	args []string
	redirs []Redirect
}

pub struct Pipeline {
pub:
	commands []Command
	negated bool
}

pub fn parse(line string) []Pipeline {
	toks := shell_lexer.lex(line)
	mut pipes := []Pipeline{}
	mut args := []string{}
	mut cur_redirs := []Redirect{}
	mut cmds := []Command{}
	mut negated := false

	mut i := 0
	for i < toks.len {
		t := toks[i]
		if t.kind == .word {
			args << t.text
		} else {
			// op token
			if t.text == '<' || t.text == '>' || t.text == '>>' {
				// 重定向**属于当前 command** —— 不能在这里 flush，
				// 否则 `echo x >> log` 会把重定向甩给下一个 command。
				mut kind := RedirKind.out
				if t.text == '<' {
					kind = .in
				} else if t.text == '>>' {
					kind = .append
				}
				mut target := ''
				if i + 1 < toks.len {
					i++
					target = toks[i].text
				}
				cur_redirs << Redirect{ kind: kind, target: target }
			} else if t.text == '!' {
				negated = true
			} else {
				// ; | & —— 这里才结束当前 command
				if args.len > 0 || cur_redirs.len > 0 {
					cmds << Command{ args: args.clone(), redirs: cur_redirs.clone() }
				}
				args = []
				cur_redirs = []
				if t.text == ';' {
					if cmds.len > 0 {
						pipes << Pipeline{ commands: cmds.clone(), negated: negated }
					}
					cmds = []
					negated = false
				}
			}
		}
		i++
	}
	// 收尾
	if args.len > 0 || cur_redirs.len > 0 {
		cmds << Command{ args: args.clone(), redirs: cur_redirs.clone() }
	}
	if cmds.len > 0 {
		pipes << Pipeline{ commands: cmds, negated: negated }
	}
	return pipes
}
