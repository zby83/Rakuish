unit module Rakuish::Parser::Parser;

use Rakuish::Parser::AST;
use Rakuish::Parser::Lexer;
use Rakuish::Control;

# ── 递归下降 Parser（设计文档 §5.1）──────────────────────────────────
# 纯函数：不读环境、不展开变量、不做 glob；永远先解析完整条命令再执行。

our sub parse(Str $src, Str :$origin = '' --> CommandLine) is export {
    my @tk = lex($src).List;
    my Int $p = 0;

    sub peek() { $p < @tk.elems ?? @tk[$p] !! @tk.tail }
    sub advance() { my $t = peek(); $p++; $t }
    sub at(Str $type) { peek().type eq $type }

    sub syn(Str $reason, $tok) {
        X::Rakuish::Syntax.new(
            :source($src), :line($tok.line), :col($tok.col), :$reason
        ).throw;
    }

    sub word-from($tok --> Word) {
        Word.new(
            :line($tok.line), :col($tok.col),
            :parts($tok.parts), :quoted($tok.quoted), :opaque($tok.opaque),
        );
    }

    my @pipelines;
    my @connectors;

    loop {
        my $first = peek();
        my @commands;

        loop {
            my @words;
            my %redirects;
            my Bool $saw-redirect = False;

            while $p < @tk.elems {
                my Str $ty = peek().type;
                last if $ty eq 'pipe' | 'and' | 'or' | 'semi' | 'eof';

                if $ty.starts-with('redir-') {
                    my Str $kind = $ty.substr(6);
                    my $op = advance();
                    my $target = peek();
                    syn("missing redirect target after '{$op.value}'", $target)
                        unless $target.type eq 'word';
                    my $tgt = advance();
                    %redirects{$kind} = RedirectSpec.new(
                        :type($kind), :target(word-from($tgt)),
                        :line($op.line), :col($op.col),
                    );
                    $saw-redirect = True;
                    next;
                }

                my $wt = advance();
                @words.push: word-from($wt);
            }

            syn('empty command', peek()) if @words.elems == 0 && !$saw-redirect;
            syn('redirection without command', $first) if @words.elems == 0;

            @commands.push: SimpleCommand.new(
                :line(@words[0].line), :col(@words[0].col),
                :words(@words.List), :redirects(%redirects),
            );

            last unless at('pipe');
            advance();
            syn('empty pipeline segment', peek())
                if at('pipe') || at('and') || at('or') || at('semi') || at('eof');
        }

        # 同一 pipeline 内的重定向只应出现在单条命令上；多命令时按最后一条处理
        @pipelines.push: Pipeline.new(
            :line($first.line), :col($first.col), :commands(@commands.List),
        );

        my $conn = peek();
        if $conn.type eq 'and' | 'or' | 'semi' {
            @connectors.push($conn.type);
            advance();
            next;
        }
        @connectors.push('end');
        last;
    }

    CommandLine.new(
        :line(1), :col(1),
        :pipelines(@pipelines.List), :connectors(@connectors.List),
    );
}
