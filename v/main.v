module main

import os
import rakuish
import raku_engine

fn ck(name string, cond bool) bool {
	if cond {
		return true
	}
	println('  FAIL: ${name}')
	return false
}

fn main() {
	mut passed := 0
	mut failed := 0
	println('Rakuish v0.2 — 集成测试')
	println('')

	println('[1] 逃逸层识别（纯函数）')
	mut e1 := rakuish.detect_escape(r'eval "(1..10).sum"')
	if ck('eval "..." 识别为逃逸', e1.is_escape) { passed++ } else { failed++ }
	if ck('eval 剥掉引号', e1.code == '(1..10).sum') { passed++ } else { failed++ }
	mut e2 := rakuish.detect_escape('ls -l /tmp')
	if ck('裸命令不是逃逸', !e2.is_escape) { passed++ } else { failed++ }
	mut e3 := rakuish.detect_escape('echo hi')
	if ck('echo 不是逃逸', !e3.is_escape) { passed++ } else { failed++ }

	println('[2] raku 多行块')
	if ck('raku { 开启块', rakuish.raku_block_open('raku {')) { passed++ } else {
		failed++
	}
	if ck('raku 无花括号不算', !rakuish.raku_block_open('raku 1+1')) {
		passed++
	} else {
		failed++
	}

	println('[3] shell 层路由（不启引擎）')
	mut s0 := rakuish.Session{ vars: {} }
	mut o1 := rakuish.run_line(mut s0, 'echo shell-route-ok')
	if ck('echo 走 shell 而非引擎', !o1.is_raku) { passed++ } else { failed++ }
	mut o2 := rakuish.run_line(mut s0, r'eval "1+1"')
	if ck('eval 标记为引擎行', o2.is_raku) { passed++ } else { failed++ }
	if ck('eval 代码原样返回', o2.stdout == '1+1') { passed++ } else { failed++ }

	println('')
	println('断言 通过 ${passed} / 失败 ${failed}')
	println('')

	// 引擎部分单独跑，便于定位卡住的位置
	println('[4] 引擎端到端')
	prog := os.getenv_opt('RAKUISH_ENGINE') or { '/home/zby/.rakupp/bin/rakupp' }
	mut eng := raku_engine.start(prog, []) or {
		println('  引擎启动失败: ${err}')
		exit(1)
	}
	println('  引擎已启动 pid=${eng.pid}')
	mut r1 := raku_engine.eval_line(mut eng, 'my $x = 42')
	println('  my $x = 42      -> ${r1.trim_space()}')
	mut r2 := raku_engine.eval_line(mut eng, '$x * 2')
	println('  $x * 2          -> ${r2.trim_space()}')
	if ck('状态跨调用存活', r2.trim_space() == '84') { passed++ } else { failed++ }
	mut r3 := raku_engine.eval_line(mut eng, '1/0')
	println('  1/0             -> ${r3.trim_space()}')
	mut r4 := raku_engine.eval_line(mut eng, '"still-alive"')
	println('  "still-alive"   -> ${r4.trim_space()}')
	if ck('错误不杀引擎', r4.trim_space() == 'still-alive') { passed++ } else {
		failed++
	}
	raku_engine.stop(mut eng)

	println('')
	println('总计 通过 ${passed} / 失败 ${failed}')
	if failed > 0 {
		exit(1)
	}
}
