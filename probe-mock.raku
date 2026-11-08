
use lib 'lib'; use lib 't/lib';
use MockPlatform;
use Rakuish::Executor;
use Rakuish::Parser;
require ::('Rakuish::Builtin::Core'); require ::('Rakuish::Builtin::Objects');

my $p = MockPlatform::Mock.new;
$p.put-file('/w/a.txt', 'x');
$p.put-dir('/w/sub');
$p.reply('echo', out => "hi\n");
my $ex = Rakuish::Executor::Executor.new(:plat($p));
for &::('Rakuish::Builtin::Core::core-builtins')().values { $ex.register($_) }
for &::('Rakuish::Builtin::Objects::object-builtins')().values { $ex.register($_) }
$ex.capture-mode(True);
my $st = $ex.run(Rakuish::Parser::parse-ast(q{echo "a b" c | echo}));
say "status=", $st.exit-code;
say "out=[", $ex.out-buffer, "]";
say "spawns=", $p.spawns.elems;
for $p.spawns -> %s { say "  exe={%s<exe>} args={%s<args>.raku} out-kind={%s<out>.kind} in-kind={%s<in>.kind}" }
say "ls:";
$ex.run(Rakuish::Parser::parse-ast(q{ls}));
say "  out=[", $ex.out-buffer.subst("\n","\\n",:g), "]";
