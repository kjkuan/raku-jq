# JQ

Run [jq](https://jqlang.org) programs on Raku data using libjq, or write them
directly in Raku code.

```raku
use Slang::JQ;

my %data = users => [ { name => 'Ann', age => 40 }, { name => 'Bob', age => 20 } ];
my $min = 30;

.say for jq { .users[] | select(.age > $min) | .name }(%data);    # Ann
```

## Installing

Needs a C compiler and the libjq shared library, 1.6 or later (`libjq1` on
Debian/Ubuntu); its headers are not needed. Set `JQ_LIBRARY` to the path of the
library if it isn't found.

    zef install .

To work from a checkout: `zef install --deps-only .`, `zef build .`, then use `raku -I.`

## `jq { ... }` (Slang::JQ)

Evaluates to a callable that takes the input and returns a lazy `Seq` of outputs.

- It is checked when your Raku code is compiled, so mistakes are reported then.
- A `$name` not bound by the jq program is a Raku scalar, read on each call as in a
  closure. jq names have no hyphens: `$a-b` means `$a - b`.
- Only scalars can be used. For an array, use `my $list = @array`.
- It can be passed around: `@docs.map(jq { .id })` (each result is a `Seq`).
- `.run-json($text)` runs it on JSON text instead of Raku data.
- A `}` inside a jq `#` comment doesn't end the block.

In the REPL, slangs only last for the line they are loaded on. Use the `jq` sub there, or
load the slang on the same line: `use Slang::JQ; my $f = jq { .a };`

## Without the slang (JQ)

```raku
use JQ;

jq('.users[] | select(.age > $min)', %data, :min(30));    # recent programs are cached

my $f = JQ.new(program => '.a * $n', vars => ['n'], lib => ['jq-modules']);
$f({ :a(2) }, :n(3)).head;                                # 6
$f.run-json('{"a":1} {"a":2}'.encode, :n(3));             # Str or Blob, many documents
```

## Errors

All are `X::JQ`: `X::JQ::Compile`, `X::JQ::Input` (bad JSON), `X::JQ::Runtime`
(`.value` is what was passed to `error`) and `X::JQ::Halt` (`halt_error`; has
`.exit-code`). As results are lazy, all but the first are thrown when the results are
consumed: write `try jq(...).eager`, not `try jq(...)`.

## Raku++

Both modules also work with [Raku++](https://github.com/ash/rakupp) (tested with 5.13.0).
There, an undeclared Raku variable in a `jq { ... }` block is reported when the block is
evaluated, rather than at compile time.

## Notes

- The jq language version is that of libjq, which may differ from your `jq` command.
- Data is passed as JSON, so jq's number precision applies, and hashes lose key order.
- `$ENV` is the environment the process started with; changes to `%*ENV` aren't seen.
