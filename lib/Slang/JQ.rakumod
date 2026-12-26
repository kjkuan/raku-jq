use v6.d;
use experimental :rakuast;
use JQ;

#| Mixed into what C<jq { ... }> evaluates to: a closure that runs the program on its
#| argument. Raku variables are read on each call.
role JQ::Closure {
    has JQ $.jq        is rw;
    has    &.variables is rw;

    method run($data = Any) { $!jq.run($data, |&!variables()) }
    method run-json($json)  { $!jq.run-json($json, |&!variables()) }
    method gist             { $!jq.gist }
}

my sub make-closure(Str $program, Str $names, &values) {
    my $jq = JQ.cached($program, vars => $names.words);
    my @names = $names.words;
    my &variables = { %(@names Z=> values()) };
    my $closure = -> $data = Any { $jq.run($data, |variables()) };
    $closure does JQ::Closure;
    $closure.jq = $jq;
    $closure.variables = &variables;
    $closure
}

# What the slang compiles to. The first takes the variables themselves, the second
# a block for each.
sub __jq-slang-term(Str $program, Str $names, |variables) is export {
    make-closure($program, $names, { variables.list.map({ $_<> }) })
}
sub __jq-slang-thunks(Str $program, Str $names, *@blocks) is export {
    $_() for @blocks;    # Raku++ only reports undeclared variables when they are used
    make-closure($program, $names, { @blocks.map({ $_() }) })
}

# Just enough of jq's lexical structure to find the closing brace.
my role Syntax {
    token jq-code {
        [
        | <-[ { } ( ) \[ \] " # ]>+
        | '{' <.jq-code> '}'
        | '(' <.jq-code> ')'
        | '[' <.jq-code> ']'
        | '"' <.jq-string> '"'
        | '#' \N*
        ]*
    }
    token jq-string {
        [
        | <-[ " \\ ]>+
        | '\\(' <.jq-code> ')'
        | '\\' <-[ ( ]>
        ]*
    }
}

# `term` is where this belongs, but Raku++ only lets a slang add to certain rules.
# `value` is one, though it is meant for literals: in Rakudo, that would make for
# confusing errors where a literal has a meaning of its own, as in a signature.
my role Grammar does Syntax {
    token term:sym<jq> {
        'jq' \s* '{' $<jq-program>=[ <.jq-code> ]
        [ '}' || <.panic("Unterminated jq \{ ... } block")> ]
    }
}
my role RakuppGrammar does Syntax {
    token value:sym<jq> {
        <!after [ 'method' | 'sub' ] \s+ >     # Raku++ tries this on their names, too
        'jq' \s* '{' $<jq-program>=[ <.jq-code> ] $<jq-end>=[ '}'? ]
    }
}

my sub discover(Str $program, &fail) {
    my $jq = try JQ.discover($program);
    fail("Error in jq block:\n" ~ $!.message.indent(4)) without $jq;
    $jq.vars
}

# Returns the program's free variables, all of which must be visible Raku scalars.
my sub analyze(Mu $/, Str $program, &is-declared) {
    my @names = discover($program, { $/.panic($_) });
    for @names {
        $/.panic("Variable '\$$_' in jq block is declared neither in jq nor in Raku")
            unless is-declared('$' ~ $_);
    }
    @names
}

my sub call-node(Str $name, Str $program, @names, @args) {
    RakuAST::Call::Name.new(
        name => RakuAST::Name.from-identifier($name),
        args => RakuAST::ArgList.new(
            RakuAST::StrLiteral.new($program),
            RakuAST::StrLiteral.new(@names.join(' ')),
            |@args,
        ),
    )
}

my role Actions {
    method term:sym<jq>(Mu $/) {
        my $program = $/.hash<jq-program>.Str;
        my @names = analyze($/, $program, { $*R.resolve-lexical($_).defined });
        self.attach: $/, call-node('__jq-slang-term', $program, @names,
            @names.map({ RakuAST::Var::Lexical.new('$' ~ $_) }));
    }
}

# Raku++ turns the node back into source, which it then parses in place of the block.
# We can't tell which variables are declared there; see __jq-slang-thunks.
my role RakuppActions {
    method value:sym<jq>(Mu $/) {
        die "Unterminated jq \{ ... } block" unless $/.hash<jq-end>.Str;
        my $program = $/.hash<jq-program>.Str;
        my @names = discover($program, { die $_ });
        $/.make: call-node('__jq-slang-thunks', $program, @names, @names.map({
            RakuAST::Block.new(body => RakuAST::Blockoid.new(RakuAST::StatementList.new(
                RakuAST::Statement::Expression.new(
                    expression => RakuAST::Var::Lexical.new('$' ~ $_)))))
        }));
    }
}

# For Rakudo's older compiler frontend
my role LegacyActions {
    method term:sym<jq>(Mu $/) {
        use QAST:from<NQP>;
        my $program = $/.hash<jq-program>.Str;
        my @names = analyze($/, $program, { $*W.is_lexical($_) });
        my $call := QAST::Op.new(:op<call>, :name<&__jq-slang-term>,
            QAST::SVal.new(:value($program)),
            QAST::SVal.new(:value(@names.join(' '))));
        $call.push: QAST::Var.new(:name('$' ~ $_), :scope<lexical>) for @names;
        $/.make: $call;
    }
}

my constant RAKUPP = $*RAKU.compiler.name eq 'Raku++';

# Raku++ doesn't import what a slang's EXPORT returns, so re-export jq this way. It's in
# an EVAL because Rakudo would otherwise declare a second &jq, clashing with JQ's.
if RAKUPP {
    use MONKEY-SEE-NO-EVAL;
    EVAL 'my package EXPORT::DEFAULT { our &jq := &JQ::EXPORT::DEFAULT::jq }';
}

sub EXPORT {
    my $lang := $*LANG;
    my $grammar := RAKUPP ?? RakuppGrammar !! Grammar;
    my $actions := RAKUPP ?? RakuppActions
        !! $lang.^name.starts-with('Raku::') ?? Actions !! LegacyActions;
    $lang.define_slang: 'MAIN',
        $lang.slang_grammar('MAIN').^mixin($grammar),
        $lang.slang_actions('MAIN').^mixin($actions);
    Map.new: ('&jq' => &jq)
}
