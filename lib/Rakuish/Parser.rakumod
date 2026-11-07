unit module Rakuish::Parser;

use Rakuish::Parser::AST;
use Rakuish::Parser::Lexer;
use Rakuish::Parser::Parser;

# ── 门面：源字符串 → AST（纯函数，无 IO）────────────────────────────
our sub parse-ast(Str $src --> CommandLine) is export {
    Rakuish::Parser::Parser::parse($src);
}

our sub parse-tokens(Str $src --> List) is export {
    Rakuish::Parser::Lexer::lex($src);
}
