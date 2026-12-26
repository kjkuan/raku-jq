use v6.d;
use NativeCall;
use JSON::Fast;

#| Base class of everything this module throws.
class X::JQ is Exception {
    has Str $.reason;
    method message { $!reason }
}

#| The jq program doesn't compile.
class X::JQ::Compile is X::JQ {
    has Str $.program;
}

#| The input isn't valid JSON.
class X::JQ::Input is X::JQ {
    method message { "Invalid JSON input: $.reason" }
}

#| The jq program raised an error; C<.value> is what it passed to C<error>.
class X::JQ::Runtime is X::JQ {
    has $.value;
    method message { $!value ~~ Str:D ?? $!value !! to-json($!value, :!pretty) }
}

#| The jq program called C<halt_error>.
class X::JQ::Halt is X::JQ::Runtime {
    has Int $.exit-code;
}

my constant SHIM = %?RESOURCES<libraries/rjq>;
my sub shim { SHIM.IO.absolute }

my class Handle is repr('CPointer') {
    sub rjq_free(Handle) is native(&shim) { * }
    submethod DESTROY { rjq_free(self) }
}

my sub rjq_load(Str --> Str)                  is native(&shim) { * }
my sub rjq_new(--> Handle)                    is native(&shim) { * }
my sub rjq_compile(Handle, Str, Blob, int32, Blob, int32, int32 --> int32)
                                              is native(&shim) { * }
my sub rjq_errors(Handle --> Str)             is native(&shim) { * }
my sub rjq_start(Handle, Blob, int32, Blob, int32 --> int32)
                                              is native(&shim) { * }
my sub rjq_next(Handle --> int32)             is native(&shim) { * }
my sub rjq_text(Handle --> Str)               is native(&shim) { * }
my sub rjq_exit_code(Handle --> int32)        is native(&shim) { * }

my $load-lock = Lock.new;
my $loaded    = False;
my sub ensure-libjq {
    $load-lock.protect: {
        unless $loaded {
            with rjq_load(%*ENV<JQ_LIBRARY> // '') {
                X::JQ.new(reason => "Can't load libjq ($_). Install it (e.g. the libjq1 "
                    ~ "package), or set JQ_LIBRARY to its path.").throw;
            }
            $loaded = True;
        }
    }
}

my sub encode-json($data) { to-json($data, :!pretty).encode('utf8') }

#| A compiled jq program. Safe to share between threads, and to run again while the
#| results of an earlier run are still being consumed.
class JQ does Callable {
    has Str $.program is required;
    has     @.vars;     #= names of the variables given at run time, without the C<$>
    has     @.lib;      #= directories to search for jq modules
    has     $!lock = Lock.new;
    has     @!idle;     # compiled Handles not in use
    has     $!baked;    # variables must be compiled in; see TWEAK

    my class Results does Iterator {
        has $.handle;
        has &.release;

        method !finish { &!release($!handle); $!handle = Nil }

        method pull-one {
            return IterationEnd without $!handle;
            my $status = rjq_next($!handle);
            return from-json(rjq_text($!handle)) if $status == 1;

            my $value = $status ?? from-json(rjq_text($!handle)) !! Nil;
            my $exit-code = rjq_exit_code($!handle);
            self!finish;
            given $status {
                when 2 { X::JQ::Runtime.new(:$value).throw }
                when 3 { X::JQ::Halt.new(:$value, :$exit-code).throw }
                when 4 { X::JQ::Input.new(reason => ~$value).throw }
            }
            IterationEnd
        }
    }

    submethod TWEAK {
        ensure-libjq;
        @!vars = @!vars.map(*.Str).unique.sort;
        for @!vars {
            X::JQ.new(reason => "Not a valid jq variable name: '$_'").throw
                unless /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* $/;
        }
        X::JQ.new(reason => 'A jq program cannot contain NUL characters').throw
            if $!program.contains("\0");

        # jq compiles the values of variables into the program. To compile only once,
        # we instead pass them along with the input to a wrapped program. The program
        # is first compiled as is, so that errors refer to the source as written.
        my $plain = self!compile($!program, %(@!vars.map(* => Any)));
        if @!vars {
            # Fails for programs starting with directives, such as `import`.
            try @!idle.push: self!compile-wrapped;
            $!baked = True if $!;
        }
        else {
            @!idle.push: $plain;
        }
    }

    method !compile(Str $program, %vars, Bool :$wrapped = False) {
        my $handle = rjq_new() // X::JQ.new(reason => "Can't initialize libjq").throw;
        my $args = encode-json(%vars);
        my $libs = encode-json([@!lib.map({ .IO.absolute })]);
        rjq_compile($handle, $program, $args, $args.bytes, $libs, $libs.bytes, +$wrapped)
            or X::JQ::Compile.new(reason => rjq_errors($handle).trim, :$!program).throw;
        $handle
    }

    method !compile-wrapped {
        self!compile: '.[1] as {' ~ @!vars.map('$' ~ *).join(', ')
            ~ "} | .[0] | (\n$!program\n)", {}, :wrapped
    }

    method !start(Blob $json, %vars) {
        unless %vars.keys.sort eqv @!vars.Seq {
            my @missing = @!vars.grep({ %vars{$_}:!exists });
            my @unknown = %vars.keys.grep(none(@!vars)).sort;
            X::JQ.new(reason => join '; ',
                ("missing jq variables: @missing[]" if @missing),
                ("unknown jq variables: @unknown[]" if @unknown)).throw;
        }
        my $handle = $!baked
            ?? self!compile($!program, %vars)
            !! $!lock.protect({ @!idle ?? @!idle.pop !! Nil })
               // (@!vars ?? self!compile-wrapped !! self!compile($!program, {}));
        my $vars = encode-json(%vars);
        rjq_start($handle, $json, $json.bytes, $vars, $vars.bytes)
            or X::JQ.new(reason => 'Out of memory').throw;

        Seq.new: Results.new: :$handle, release => -> $h {
            $!lock.protect({ @!idle.push: $h }) unless $!baked;
        }
    }

    #| Run the program on some Raku data. Returns a lazy Seq of its outputs.
    method run($data = Any, *%vars --> Seq) { self!start(encode-json($data), %vars) }

    #| Run the program on JSON text, which may hold any number of documents.
    multi method run-json(Str:D $json, *%vars --> Seq)  { self!start($json.encode('utf8'), %vars) }
    multi method run-json(Blob:D $json, *%vars --> Seq) { self!start($json, %vars) }

    method CALL-ME($data = Any, *%vars) { self.run($data, |%vars) }
    method arity { 0 }
    method count { 1 }
    method gist  { "jq \{$!program\}" }

    my %cache;
    my $cache-lock = Lock.new;
    my constant CACHE-SIZE = 256;

    #| Like C<.new>, but reuses recently compiled programs.
    method cached(Str:D $program, :@vars --> JQ) {
        my $key = (|@vars.sort, $program).join("\0");
        $cache-lock.protect({ %cache{$key} }) // do {
            my $jq = JQ.new(:$program, :@vars);
            $cache-lock.protect: {
                %cache = () if %cache >= CACHE-SIZE;
                %cache{$key} = $jq;
            }
        }
    }

    #| Compile a program whose free variables aren't known. Its C<.vars> tells them.
    method discover(Str:D $program --> JQ) {
        my @vars;
        loop {
            my $jq = try JQ.cached($program, :@vars);
            return $jq with $jq;
            my $error = $!;
            $error.rethrow unless $error ~~ X::JQ::Compile;
            my @new = $error.message
                .match(/ 'error: $' (<[A..Z a..z _]> <[A..Z a..z 0..9 _]>*) ' is not defined' /, :g)
                .map(*[0].Str).grep(none(@vars)).unique;
            $error.rethrow unless @new;
            @vars.append: @new;
        }
    }
}

#| Run a jq program on some data, with any named arguments as its variables.
sub jq(Str:D $program, $data = Any, *%vars --> Seq) is export {
    JQ.cached($program, vars => %vars.keys).run($data, |%vars)
}
