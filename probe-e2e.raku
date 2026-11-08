
use lib 'lib';
use Rakuish::Executor;
use Rakuish::Parser;
use Rakuish::Control;
require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');
my $ex = Rakuish::Executor::Executor.new;
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }

sub rc(Str $line) {
  $ex.capture-mode(True);
  my $r = try { $ex.run(Rakuish::Parser::parse-ast($line)) };
  my $out = $ex.out-buffer; my $err = $ex.err-buffer;
  $ex.capture-mode(False);
  say "--- => code=", ($r.defined ?? $r.exit-code !! "ERR"), " out=[", $out.substr(0,80).subst("\n","\\n",:g), "] err=[", $err.substr(0,120).subst("\n","\\n",:g), "]";
}
rc(q{echo hi | raku -e 'say $*IN.slurp.uc' | echo});
rc(q{ls lib | where name =~ '.rakumod'});
rc(q{ls lib | raku -e 'say ($*IN.slurp.lines.grep(*.chars).elems ?? "MANY" !! "NONE")' | echo});
