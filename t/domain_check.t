use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP   ();
use File::Temp qw(tempdir);
use Selecto::Domain;
use Selecto::Domain::Check;

sub document {
    return {
        schema_version => 3,
        name           => 'Items',
        source         => {
            source_table => 'items',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id => {
                    type        => 'integer',
                    description => 'Identifier',
                },
            },
        },
    };
}

my $good   = document();
my $result = Selecto::Domain->check($good);
ok $result->{valid}, 'canonical v3 domain valid';
is_deeply $result->{errors},   [], 'no errors';
is_deeply $result->{warnings}, [], 'no warnings';
is $result->{schema_version}, 3, 'schema_version is 3';
is $result->{fingerprint}, Selecto::Domain->parse($good)->fingerprint,
  'same loaded fingerprint';

my $bad = document();
$bad->{source}{associations} = {
    one => { to => 'absent', on => { id => 'id' }, cardinality => 'one', join => 'left' },
    two => { to => 'absent', on => { id => 'id' }, cardinality => 'one', join => 'left' },
};
$result = Selecto::Domain->check($bad);
ok !$result->{valid}, 'broken association targets invalid';
ok !exists $result->{fingerprint}, 'invalid domain has no fingerprint';
ok scalar( grep { $_->{pointer} eq '/source/associations/one/to' } @{ $result->{errors} } ),
  'first broken reference';
ok scalar( grep { $_->{pointer} eq '/source/associations/two/to' } @{ $result->{errors} } ),
  'second broken reference';

$bad = document();
$bad->{source}{columns}{id}{write} = [ 'update', 'fill' ];
$bad->{writes} = { update => {} };
$result = Selecto::Domain->check($bad);
ok !$result->{valid},                         'conflicting write flags (update + fill) invalid';
ok !eval { Selecto::Domain->parse($bad); 1 }, 'load refuses conflicting write flags';

my $pointer = Selecto::Domain::Check->diagnostic(
    { code => 'unknown_field', path => [ 'a~/b', 0 ] }, 'error' );
is $pointer->{pointer}, '/a~0~1b/0', 'RFC 6901 escaping';

for my $probe ( '{', '[]', 'null' ) {
    ok !Selecto::Domain->check($probe)->{valid},
      'malformed or nonobject refused';
}
$result =
  Selecto::Domain->check( ' ' x ( Selecto::Domain::Check::MAX_BYTES() + 1 ) );
is $result->{errors}[0]{code}, 'invalid_domain', 'byte limit refused';

$bad = document();
my $node = $bad;
for ( 1 .. 66 ) { $node = $node->{deep} = {} }
is( Selecto::Domain->check($bad)->{errors}[0]{code},
    'invalid_domain', 'depth limit refused' );

$bad = document();
$bad->{description} = 'x' x 65537;
is( Selecto::Domain->check($bad)->{errors}[0]{code},
    'invalid_domain', 'bounded strings refused' );

$bad = document();
$bad->{cycle} = $bad;
ok !Selecto::Domain->check($bad)->{valid}, 'cycle refused';

$result = Selecto::Domain->check( document(),
    adapter_config => { adapter => 'sqlite', context => { role => 'reader' } }
);
ok scalar( grep { $_->{code} eq 'unsupported_feature' } @{ $result->{adapter_errors} } ),
  'non-RLS adapter refuses context offline';

my $dir = tempdir( CLEANUP => 1 );
open my $fh, '>:raw', "$dir/domain.json" or die $!;
print $fh JSON::PP->new->encode( $bad = document() );
close $fh;
sub cli { system $^X, '-Ilib', 'bin/selecto-domain', @_; return $? >> 8 }
is cli( 'check', "$dir/domain.json" ), 0, 'CLI valid';

# Trigger a Domain v3 warning (hidden_disagree: two entries for the same table disagree on hidden)
my $with_warn = document();
$with_warn->{source}{columns}{secret} = { type => 'string', hidden => JSON::PP::true };
$with_warn->{schemas}{items_copy} = {
    source_table => 'items',
    rows         => 'shared',
    primary_key  => 'id',
    columns      => {
        id     => { type => 'integer' },
        secret => { type => 'string' },
    },
};
open $fh, '>:raw', "$dir/warn.json" or die $!;
print $fh JSON::PP->new->encode($with_warn);
close $fh;
my $warn_check = Selecto::Domain->check($with_warn);
ok $warn_check->{valid} && @{ $warn_check->{warnings} } >= 1, 'warnings do not invalidate';
is cli( 'check', '--format', 'json', "$dir/warn.json" ), 0, 'CLI warning status';
is cli( 'check', '--strict', "$dir/warn.json" ), 1, 'CLI strict warnings fail';
is cli( 'check', "$dir/absent.json" ), 2, 'CLI unreadable status';
is cli( 'check', '--format', 'wrong', "$dir/domain.json" ), 2, 'CLI usage status';

my $unicode = document();
$unicode->{label} = "Items \x{e9} \x{1f600}";
my $unicode_result = Selecto::Domain->check($unicode);
ok $unicode_result->{valid}, 'unicode label valid';
isnt(
    Selecto::Domain->check( JSON::PP->new->utf8->encode($unicode) )->{fingerprint},
    $unicode_result->{fingerprint},
    'byte scalars are character strings, never implicitly decoded'
);
is(
    Selecto::Domain->check( JSON::PP->new->encode($unicode) )->{fingerprint},
    $unicode_result->{fingerprint},
    'Unicode JSON text preserves the authored fingerprint'
);

is( Selecto::Domain->check(undef)->{errors}[0]{code},
    'invalid_domain', 'undefined input is malformed, not oversized' );

my $unknowns = document();
$unknowns->{'a~/b'} = 1;
my $unknown_result = Selecto::Domain->check($unknowns);
is_deeply(
    [ map { $_->{pointer} } @{ $unknown_result->{errors} } ],
    ['/a~0~1b'],
    'unknown key has RFC 6901 escaped location'
);

for my $version ( 1, 2, 4, 1.5, '3' ) {
    my $unsupported = document();
    $unsupported->{schema_version} = $version;
    my $r = Selecto::Domain->check($unsupported);
    ok(
        !$r->{valid}
          && !defined( $r->{schema_version} )
          && $r->{errors}[0]{code} eq 'invalid_schema_version',
        "unsupported schema version $version is refused with invalid_schema_version"
    );
    ok(
        !eval { Selecto::Domain->parse($unsupported); 1 },
        "load refuses unsupported schema version $version"
    );
}

sub pointers {
    [ map { $_->{pointer} } @{ Selecto::Domain->check( $_[0] )->{errors} } ]
}

my $siblings = document();
$siblings->{source}{columns}{left} = {
    type        => 'integer',
    description => 'Calculated value',
    computed    => { kind => 'unknown' },
};
is_deeply(
    pointers($siblings),
    ['/source/columns/left/computed'],
    'invalid computed kind points to computed field'
);

my $rule_domain = document();
$rule_domain->{source}{rules} = {
    schema      => 'selecto.data_rules.v1',
    normalizers => {},
    bindings    => {},
    definitions => {
        compare => {
            version => 1,
            test    => { op => 'value.compare_path', comparison => 'eq', path => ['start'] },
        },
    },
};
$rule_domain->{actions}{submit} = {
    inputs => { start => { type => 'integer' }, finish => { type => 'integer' } },
    host   => { command => 'submit' },
};
$rule_domain->{source}{rules}{bindings}{compare} = {
    subject    => { scope => 'action_input', action => 'submit', path => ['finish'] },
    operations => ['update'],
    rule       => { id => 'compare', version => 1 },
};
ok( Selecto::Domain->check($rule_domain)->{valid}, 'action input rule bindings validate in v3' );
ok( eval { Selecto::Domain->parse($rule_domain); 1 }, 'native load shares action-input reference admission' );

my $expression = document();
$expression->{source}{columns}{broken} = {
    type        => 'integer',
    description => 'Calculated value',
    computed    => {
        kind       => 'expression',
        expression => [ 'not_a_real_operator', 'private-value' ],
    },
};
my $expression_result = Selecto::Domain->check($expression);
ok(
    !$expression_result->{valid}
      && !grep( { $_->{code} !~ /\A[a-z][a-z0-9_]*\z/ } @{ $expression_result->{errors} } ),
    'expression failure messages cannot become wire diagnostic codes'
);
unlike( JSON::PP->new->encode($expression_result),
    qr/private-value/, 'diagnostic messages do not echo expression values' );

open $fh, '>:raw', "$dir/unicode.json" or die $!;
my $cli_unicode = { %$unicode, label => "Items \x{e9}" };
print $fh JSON::PP->new->utf8->encode($cli_unicode);
close $fh;
open my $cli_output, '-|', $^X, '-Ilib', 'bin/selecto-domain', 'check',
  '--format', 'json', "$dir/unicode.json"
  or die $!;
my $cli_bytes = do { local $/; <$cli_output> };
close $cli_output;
is( JSON::PP->new->utf8->decode($cli_bytes)->{domain},
    $cli_unicode->{name},
    'CLI emits UTF-8 JSON cleanly' );

subtest 'wire metadata, sibling findings and fixed messages' => sub {
    my $doc = document();
    $doc->{source}{columns}{$_} = { type => 'integer', computed => { kind => 'unknown' } }
      for qw(left right);
    my $invalid = Selecto::Domain->check($doc);
    is $invalid->{domain}, 'Items', 'report the decoded name on a validation refusal';
    is $invalid->{schema_version}, 3, 'the version remains available on invalid declarations';
    ok !$invalid->{valid} && !exists $invalid->{fingerprint}, 'never fingerprint a refused document';
    is_deeply [map { $_->{pointer} } @{$invalid->{errors}}],
        [qw(/source/columns/left/computed /source/columns/right/computed)], 'both declarations have findings';
    is $invalid->{errors}[0]{message}, 'Domain validation failed: invalid_domain.', 'fixed message';
    is $invalid->{errors}[0]{suggestion},
        'Correct this declaration using the domain schema and the diagnostic code.', 'fixed suggestion';
    $doc = document();
    $doc->{source}{columns}{id}{rules} = [ map { +{ "rule_$_" => JSON::PP::true } } 0..10 ];
    my $rules = Selecto::Domain->check($doc);
    is_deeply [map { $_->{path}[-1] } @{$rules->{errors}}], [0..10], 'indices are ordered numerically';
    is( JSON::PP->new->encode($rules->{errors}[10]{path}[-1]), '10', 'indices are JSON numbers' );
    $doc = document();
    $doc->{source}{columns}{id}{type} = undef;
    $doc->{source}{columns}{code} = { type => undef };
    is_deeply [map { $_->{pointer} } @{Selecto::Domain->check($doc)->{errors}}],
        [qw(/source/columns/code/type /source/columns/id/type)], 'all null types refused at authored locations';
    $doc = { %$with_warn, required_filters => [['eq', 'missing', 1]] };
    my $both = Selecto::Domain->check($doc);
    ok !$both->{valid}, 'a semantic error still refuses the load';
    is $both->{warnings}[0]{message}, 'Domain authoring advice: hidden_disagree.', 'independent warning retained';
    is( Selecto::Domain->check('bad JSON')->{domain}, undef, 'cannot extract a domain from malformed text' );
};

subtest 'rule patterns are checked before loading' => sub {
    my $doc = document();
    $doc->{source}{rules} = {
        schema => 'selecto.data_rules.v1', normalizers => {}, bindings => {},
        definitions => { check => {version => 1,
            test => { op => 'text.pattern', pattern => '(', profile => 'ascii_v1', match => 'full' } } },
    };
    my $result = Selecto::Domain->check($doc);
    is $result->{errors}[0]{code}, 'invalid_rules', 'malformed pattern refused';
    is $result->{errors}[0]{pointer}, '/source/rules', 'identify the rule contract';
    ok !eval { Selecto::Domain->parse($doc); 1 }, 'the load path refuses it too';
    $doc->{source}{rules}{definitions}{check}{test}{pattern} = '[A-Z]+';
    ok( Selecto::Domain->check($doc)->{valid}, 'valid pattern accepted' );
};

done_testing;
