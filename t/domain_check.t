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
        schema_version => 2,
        name           => 'Items',
        source         => {
            source_table => 'items',
            primary_key  => 'id',
            columns      =>
              { id => { type => 'integer', description => 'Identifier' } }
        },
        schemas => {},
        joins   => {}
    };
}
subtest 'database_schema belongs on the domain only' => sub {
    my $doc = document();
    $doc->{database_schema} = 'warehouse';
    my $check = Selecto::Domain->check($doc);
    is_deeply $check->{errors}, [], 'domain accepts the schema';
    is_deeply $check->{warnings}, [], 'no warning';
    $doc->{source}{database_schema} = 'warehouse';
    is_deeply [ map { [ $_->{code}, $_->{pointer} ] }
          @{ Selecto::Domain->check($doc)->{errors} } ],
      [ [ 'unknown_domain_key', '/source/database_schema' ] ], 'source refuses the key';
    delete $doc->{source}{database_schema};
    my $parent = document();
    $parent->{writes}{relationships}{items}{domain} = $doc;
    is_deeply [ map { $_->{pointer} } @{ Selecto::Domain->check($parent)->{errors} } ],
      ['/writes/relationships/items/domain/database_schema'], 'child cannot change the schema';
};

my $good   = document();
my $result = Selecto::Domain->check($good);
ok $result->{valid}, 'canonical domain valid';
is_deeply $result->{errors},   [], 'no errors';
is_deeply $result->{warnings}, [], 'no warnings';
is $result->{fingerprint}, Selecto::Domain->parse($good)->fingerprint,
  'same loaded fingerprint';
my $bad = document();
$bad->{tenant} = { field => 'missing', pins => [ [ 'nope', 1 ] ] };
$bad->{writes}{scope}{tenant} = {};
$result = Selecto::Domain->check($bad);
is_deeply [ map { $_->{code} } @{ $result->{errors} } ],
  [qw(invalid_tenant_field invalid_tenant_pin writes_scope_tenant_removed)],
  'collect all v2 errors in deterministic order';
ok !exists $result->{fingerprint}, 'invalid domain has no fingerprint';
$bad = document();
$bad->{source}{associations} = {
    one => { queryable => 'absent', owner_key => 'id', related_key => 'id' },
    two => { queryable => 'absent', owner_key => 'id', related_key => 'id' }
};
$result = Selecto::Domain->check($bad);
ok
  scalar( grep { $_->{pointer} eq '/source/associations/one/queryable' }
      @{ $result->{errors} } ), 'first broken reference';
ok
  scalar( grep { $_->{pointer} eq '/source/associations/two/queryable' }
      @{ $result->{errors} } ), 'second broken reference';
$bad = document();
$bad->{writes}{fields}{id} =
  { updatable => JSON::PP::true, immutable => JSON::PP::true };
$result = Selecto::Domain->check($bad);
ok !$result->{valid},                         'conflicting write flags invalid';
ok !eval { Selecto::Domain->parse($bad); 1 }, 'load refuses same flags';
my $pointer = Selecto::Domain::Check->diagnostic(
    { code => 'unknown_field', path => [ 'a~/b', 0 ] }, 'error' );
is $pointer->{pointer}, '/a~0~1b/0', 'RFC 6901 escaping';
$bad = document();
delete $bad->{source}{columns}{id}{description};
$result = Selecto::Domain->check($bad);
ok $result->{valid} && @{ $result->{warnings} } == 1,
  'warnings do not invalidate';
my $v1 = document();
$v1->{schema_version} = 1;
$v1->{source}{fields} = ['id'];
ok
  scalar( grep { $_->{code} eq 'domain_schema_deprecated' }
      @{ Selecto::Domain->check($v1)->{warnings} } ), 'v1 deprecation';

for my $probe ( '{', '[]', 'null' ) {
    ok !Selecto::Domain->check($probe)->{valid},
      'malformed or nonobject refused';
}
$result =
  Selecto::Domain->check( ' ' x ( Selecto::Domain::Check::MAX_BYTES() + 1 ) );
is $result->{errors}[0]{code}, 'domain_input_too_large', 'byte limit';
$bad = document();
my $node = $bad;
for ( 1 .. 66 ) { $node = $node->{deep} = {} }
is( Selecto::Domain->check($bad)->{errors}[0]{code},
    'domain_input_too_deep', 'depth checked before parser' );
$bad = document();
$bad->{name} = 'x' x 65537;
is( Selecto::Domain->check($bad)->{errors}[0]{code},
    'domain_string_too_long', 'bounded strings' );
$bad = document();
$bad->{cycle} = $bad;
ok !Selecto::Domain->check($bad)->{valid}, 'cycle refused';
$result = Selecto::Domain->check( document(),
    adapter_config => { adapter => 'sqlite', context => { role => 'reader' } }
);
ok
  scalar( grep { $_->{code} eq 'unsupported_feature' } @{ $result->{adapter_errors} } ),
  'non-RLS adapter refuses context offline';
my $dir = tempdir( CLEANUP => 1 );
open my $fh, '>:raw', "$dir/domain.json" or die $!;
print $fh JSON::PP->new->encode( $bad = document() );
close $fh;
sub cli { system $^X, '-Ilib', 'bin/selecto-domain', @_; return $? >> 8 }
is cli( 'check', "$dir/domain.json" ), 0, 'CLI valid';
delete $bad->{source}{columns}{id}{description};
open $fh, '>:raw', "$dir/domain.json" or die $!;
print $fh JSON::PP->new->encode($bad);
close $fh;
is cli( 'check', '--format', 'json', "$dir/domain.json" ), 0,
  'CLI warning status';
is cli( 'check', '--strict', "$dir/domain.json" ), 1,
  'CLI strict warnings fail';
is cli( 'check', "$dir/absent.json" ), 2, 'CLI unreadable status';
is cli( 'check', '--format', 'wrong', "$dir/domain.json" ), 2,
  'CLI usage status';
my $unicode = document();
$unicode->{name} = "Items \x{e9} \x{1f600}";
my $unicode_result = Selecto::Domain->check($unicode);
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
my $several = document();
$several->{source}{columns}{id}{description} = [];
$several->{source}{columns}{second} = { type => 'string', description => [] };
my $several_result = Selecto::Domain->check($several);
is_deeply(
    [ map { $_->{pointer} } @{ $several_result->{errors} } ],
    [ '/source/columns/id', '/source/columns/second' ],
'independent column failures are all reported without dependent primary-key noise'
);
my $unknowns = document();
$unknowns->{'a~/b'}        = 1;
$unknowns->{other_unknown} = 1;
my $unknown_result = Selecto::Domain->check($unknowns);
is_deeply(
    [ map { $_->{pointer} } @{ $unknown_result->{errors} } ],
    [ '/a~0~1b', '/other_unknown' ],
    'all unknown keys have escaped locations'
);
my $many_pins = document();
$many_pins->{tenant} =
  { field => 'id', pins => [ map { [ 'absent', $_ ] } 0 .. 11 ] };
is_deeply(
    [
        map { $_->{path}[-1] } @{ Selecto::Domain->check($many_pins)->{errors} }
    ],
    [ 0 .. 11 ],
    'array path indices sort numerically'
);
my $numeric_name = document();
$numeric_name->{name} = 123;
is(
    JSON::PP->new->encode( Selecto::Domain->check($numeric_name)->{domain} ),
    '"123"',
    'native scalar name normalization preserves the JSON string result type'
);

for my $version ( 3, 1.5, '2' ) {
    my $unsupported = document();
    $unsupported->{schema_version} = $version;
    $unsupported->{source}{fields} =
      [ keys %{ $unsupported->{source}{columns} } ];
    my $r = Selecto::Domain->check($unsupported);
    ok(
        !$r->{valid}
          && !defined( $r->{schema_version} )
          && $r->{errors}[0]{code} eq 'invalid_schema_version',
        'unsupported schema version is refused with a typed diagnostic'
    );
    ok(
        !eval { Selecto::Domain->parse($unsupported); 1 },
        'load shares schema-version admission'
    );
}
ok(!Selecto::Validation::Collector->current, 'collector scope ends after check');

sub pointers {
    [ map { $_->{pointer} } @{ Selecto::Domain->check( $_[0] )->{errors} } ]
}
my $siblings = document();
$siblings->{detail_actions} = {
    map {
        $_ => {
            name            => 'Open item',
            type            => 'external_link',
            required_fields => [ 'absent_a', 'absent_b' ],
            payload         => { url_template => '/items/{{absent_a}}' }
        }
    } qw(first second)
};
for my $field (qw(left right)) {
    $siblings->{source}{columns}{$field} = {
        type        => 'integer',
        description => 'Calculated value',
        computed    => { kind => 'unknown' }
    };
}
is_deeply(
    pointers($siblings),
    [
        '/detail_actions/first/required_fields/0',
        '/detail_actions/first/required_fields/1',
        '/detail_actions/second/required_fields/0',
        '/detail_actions/second/required_fields/1',
        '/source/columns/left/computed',
        '/source/columns/right/computed'
    ],
    'computed and action siblings collect every independent refusal'
);
my $editors = document();
$editors->{writes}{operations}{update}{enabled} = JSON::PP::true;
$editors->{editors} =
  { map { $_ => { fields => [ 'absent_a', 'absent_b' ] } } qw(first second) };
is_deeply(
    pointers($editors),
    [
        map { ( "/editors/$_/fields/0", "/editors/$_/fields/1" ) }
          qw(first second)
    ],
    'every editor and field is checked'
);
my $sugar = document();
$sugar->{writes}{fields}{id}{rules} =
  [ { future_check => 1 }, { another_check => 1 } ];
is_deeply(
    pointers($sugar),
    [ '/writes/fields/id/rules/0', '/writes/fields/id/rules/1' ],
    'field rules keep submitted locations and collect sibling failures'
);
my $rule_domain = document();
$rule_domain->{rules} = {
    schema      => 'selecto.data_rules.v1',
    normalizers => {},
    bindings    => {},
    definitions => {
        map { $_ => { version => 1, test => { op => 'unsupported.operator' } } }
          qw(first second)
    }
};
is_deeply(
    pointers($rule_domain),
    [ '/rules/definitions/first/test/op', '/rules/definitions/second/test/op' ],
'canonical definitions collect sibling operators without aggregate duplicates'
);
$rule_domain->{rules}{definitions} = {
    compare => {
        version => 1,
        test    =>
          { op => 'value.compare_path', comparison => 'eq', path => ['start'] }
    }
};
$rule_domain->{actions}{submit} = {
    inputs =>
      { start => { type => 'integer' }, finish => { type => 'integer' } },
    execution => { operation => 'update' }
};
$rule_domain->{rules}{bindings}{compare} = {
    subject =>
      { scope => 'action_input', action => 'submit', path => ['finish'] },
    operations => ['update'],
    rule       => { id => 'compare', version => 1 }
};
ok(
    Selecto::Domain->check($rule_domain)->{valid},
    'related paths resolve against action inputs'
);
ok(
    eval { Selecto::Domain->parse($rule_domain); 1 },
    'native load shares action-input reference admission'
);

for my $scope (qw(evidence transaction)) {
    $rule_domain->{rules}{bindings}{compare}{subject} =
      { scope => $scope, path => ['host_value'] };
    ok( Selecto::Domain->check($rule_domain)->{valid},
        "$scope paths remain host-owned" );
}
$rule_domain->{rules}{bindings} = {};
ok(
    Selecto::Domain->check($rule_domain)->{valid},
    'unbound definitions have no invented candidate scope'
);
$sugar->{writes}{fields}{id}{rules} = [ { equals_field => 'absent' } ];
is_deeply(
    pointers($sugar),
    ['/writes/fields/id/rules/0'],
    'lowered semantic refusal points to submitted rule'
);
my $expression = document();
$expression->{source}{columns}{broken} = {
    type        => 'integer',
    description => 'Calculated value',
    computed    => {
        kind       => 'expression',
        expression => [ 'not_a_real_operator', 'private-value' ]
    }
};
my $expression_result = Selecto::Domain->check($expression);
ok(
    !$expression_result->{valid}
      && !
      grep( { $_->{code} !~ /\A[a-z][a-z0-9_]*\z/ }
        @{ $expression_result->{errors} } ),
    'expression failure messages cannot become wire diagnostic codes'
);
unlike( JSON::PP->new->encode($expression_result),
    qr/private-value/, 'diagnostic messages do not echo expression values' );

open $fh, '>:raw', "$dir/unicode.json" or die $!;
my $cli_unicode = {%$unicode, name => "Items \x{e9}"};
print $fh JSON::PP->new->utf8->encode($cli_unicode);
close $fh;
open my $cli_output, '-|', $^X, '-Ilib', 'bin/selecto-domain', 'check',
  '--format', 'json', "$dir/unicode.json"
  or die $!;
my $cli_bytes = do { local $/; <$cli_output> };
close $cli_output;
is( JSON::PP->new->utf8->decode($cli_bytes)->{domain},
    $cli_unicode->{name},
    'CLI emits UTF-8 JSON even without a supplementary character' );
done_testing;
