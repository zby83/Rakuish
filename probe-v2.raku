
use lib 'lib';
require ::('Rakuish::Shell::NewStack');
my &rl = &::('Rakuish::Shell::NewStack::run-line');
my $r = rl("ls lib | raku -e 'say (\$*IN.slurp.lines.grep(*.chars).elems ?? \"MANY\" !! \"NONE\")' | echo", :capture(True));
say "code=", $r.code; say "out=", $r.stdout; say "err=", $r.stderr;
