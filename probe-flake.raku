
use lib 'lib';
use Rakuish::Executor;
use Rakuish::Parser;
use Rakuish::Control;
require ::('Rakuish::Builtin::Core');
require ::('Rakuish::Builtin::Objects');
my $ex = Rakuish::Executor::Executor.new;
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }
my %tally;
for ^20 -> $k {
  $ex.capture-mode(True);
  my $r = try { $ex.run(Rakuish::Parser::parse-ast(q{ls lib | raku -e 'say ($*IN.slurp.lines.grep(*.chars).elems ?? "MANY" !! "NONE")' | echo})) };
  my $out = $ex.out-buffer;
  $ex.capture-mode(False);
  my $tag = $out.contains("MANY") ?? "MANY" !! ($out.contains("NONE") ?? "NONE" !! "OTHER:" ~ $out.substr(0,30));
  %tally{$tag}++;
}
say %tally;
