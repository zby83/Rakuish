module main

import os
import raku_engine

fn main() {
	println('常驻 Raku 引擎测试')
	println('')
	prog := os.getenv_opt('RAKUISH_ENGINE') or { '/home/zby/.rakupp/bin/rakupp' }
	mut e := raku_engine.start(prog, []) or {
		println('启动失败: ${err}')
		exit(1)
	}
	println('引擎 ${prog} pid=${e.pid}')
	println('')

	for code in [
		'my $x = 42',
		'$x * 2',
		'my $y = $x + 1',
		'$y',
		'1/0',
		'"after error"',
		'(1..5).sum',
		'"a,b,c".split(",")',
	] {
		out := raku_engine.eval_line(mut e, code)
		println('>>> ${code}')
		println('    ${out}')
	}
	raku_engine.stop(mut e)
	println('')
	println('done')
}
