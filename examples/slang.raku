use Slang::JQ;

my %data = users => [
    { name => 'Ann', age => 40, langs => <raku jq> },
    { name => 'Bob', age => 20, langs => ['perl'] },
    { name => 'Cat', age => 31, langs => <raku c> },
];

# $min is a Raku variable; $u is a jq one.
my $min = 30;
my &older = jq { .users[] | select(.age > $min) as $u | "\($u.name) is \($u.age)" };
.say for older(%data);

$min = 35;                      # read on each call, as in a closure
.say for older(%data);

say jq { .users | map(.age) | add / length }(%data).head;
say jq { reduce .users[].langs[] as $l ({}; .[$l] += 1) }(%data).head;
