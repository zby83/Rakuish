
use lib 'lib';
use Rakuish::Executor;
use Rakuish::Parser;
require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');
my $ex = Rakuish::Executor::Executor.new;
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }
sub rc(Str $line) {
  $ex.capture-mode(True);
  my $r = try { $ex.run(Rakuish::Parser::parse-ast($line)) };
  my $out = $ex.out-buffer; my $err = $ex.err-buffer; $ex.capture-mode(False);
  say "--- $line"; say "   out=[", $out.substr(0,200).subst("\n","\\n",:g), "] err=[", $err.substr(0,200).subst("\n","\\n",:g), "]";
}
rc('ls lib');
rc('ls lib | where name =~ ".rakumod"');
rc(q{ls lib | where name =~ '.rakumod'});
rc('ls lib | select name');
