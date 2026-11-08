
use lib 'lib';
use Rakuish::Executor;
require ::('Rakuish::Builtin::Core'); require ::('Rakuish::Builtin::Objects');
say "core:   ", &::('Rakuish::Builtin::Core::core-builtins')().keys.sort.join(" ");
say "object: ", &::('Rakuish::Builtin::Objects::object-builtins')().keys.sort.join(" ");
use Rakuish::Platform;
my @m = Rakuish::Platform.^methods.grep(*.name ne 'new').map(*.name).unique.sort;
say "plat: ", @m.join(" ");
