use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::API::Spa;
use Selecto::API::Spa::Wire;
use Selecto::Action::Confirmation;
use Selecto::DBContext;
use Selecto::DateShortcut;
use Selecto::Domain;
use Selecto::Domain::Check;
use Selecto::Domain::V3::Check;
use Selecto::Domain::V3::Decode;
use Selecto::Domain::V3::Values;
use Selecto::Expression;
use Selecto::Lookup;
use Selecto::NestedRows;
use Selecto::PostgreSQL::Merge;
use Selecto::PostgreSQL::Stream;
use Selecto::QueryBinding;
use Selecto::QueryEnforcement;
use Selecto::RuleTest;
use Selecto::SQL;
use Selecto::SQLite;
use Selecto::Stream;
use Selecto::Telemetry;
use Selecto::TenantLimits;
use Selecto::Write::Limits;

# A scalar assignment hides the difference between a missing slot and an
# undefined value. Surround each result with neighbors in list context.
sub absent {
    my ( $what, @values ) = @_;
    is_deeply( \@values, [ 'left', undef, 'right' ], $what );
}

my $domain = bless { table => 'items', primary_key => 'id', fields => {} },
  'Selecto::Domain';
my $assoc = bless {}, 'Selecto::Domain::Association';
is_deeply(
    [
        $assoc->display_field, $assoc->dimension_key,
        $assoc->display_name,  $assoc->display_fallback,
        'end'
    ],
    [ undef, undef, undef, undef, 'end' ],
    'optional association display fields keep their slots'
);
absent( 'unpublished digest', 'left', $domain->bare_fingerprint, 'right' );
absent( 'missing contract before a nested command',
    'left', $domain->as_contract, 'right' );
absent(
    'no capability for an absent path', 'left',
    $domain->lacked_capability(undef),  'right'
);
absent(
    'unsupported domain version',                               'left',
    Selecto::Domain::Check->version( { schema_version => 1 } ), 'right'
);
absent(
    'malformed domain document',           'left',
    Selecto::Domain::Check->version( [] ), 'right'
);
is_deeply(
    [ map { Selecto::Domain::_quote_sql_ident($_) } 'a', undef, 'b' ],
    [ '"a"',                                             undef, '"b"' ],
    'missing quoted key component stays between its neighbors'
);
my $copy =
  Selecto::Domain::V3::Decode->copy( [ 'a', undef, { k => undef, v => 2 } ] );
is_deeply(
    $copy,
    [ 'a', undef, { k => undef, v => 2 } ],
    'JSON null survives array and object copying'
);
my $state = Selecto::Domain::V3::Check->_new_state( {} );
absent(
    'missing association key',             'left',
    $state->_key_part( undef, 'missing' ), 'right'
);
absent(
    'missing through mapping',        'left',
    $state->_between( 'source', {} ), 'right'
);
absent( 'unresolved row scope', 'left', $state->_rows_of('missing'), 'right' );

my $wire  = 'Selecto::API::Spa::Wire';
my $spa   = bless { by_id => {}, base_path => '/api' }, 'Selecto::API::Spa';
my $entry = { fields => { key => { id => 'key', selector => 'id' } } };
is_deeply(
    [ map { $wire->field_id( $entry, $_ ) } 'id', undef, 'unknown', [], 'id' ],
    [ 'key',                                      undef, undef, undef,  'key' ],
    'invalid selector does not shift mapped field ids'
);
absent( 'missing SPA domain', 'left', $spa->descriptor('missing'), 'right' );
absent( 'unhandled SPA request',
    'left', $wire->dispatch( $spa, { method => 'GET', path => '/unknown' } ),
    'right' );
absent(
    'unavailable lookup',                        'left',
    Selecto::Lookup->describe( $domain, undef ), 'right'
);
absent(
    'unresolved lookup input',                'left',
    Selecto::Lookup::_entry( {}, 'missing' ), 'right'
);
absent(
    'optional database context',            'left',
    Selecto::DBContext->validate( {}, {} ), 'right'
);
absent(
    'date without a midnight correction',                         'left',
    Selecto::DateShortcut->first_midnight( '2025-11-02', 'UTC' ), 'right'
);
{

    package TestScalar::Plan;
    sub action { 'submit' }
    sub domain { $_[0]{domain} }
}
my $plan = bless { domain => $domain }, 'TestScalar::Plan';
absent(
    'action without confirmation',                                   'left',
    Selecto::Action::Confirmation->confirmed( $plan, $plan, undef ), 'right'
);

my $field = Selecto::Expression->field('name');
my $sql   = bless {}, 'Selecto::SQL';
absent(
    'missing tenant owner in alias map',               'left',
    Selecto::SQL::_root_tenant_owner( $domain, 's0' ), 'right'
);
absent( 'unplaced tenant in query evidence',
    'left', Selecto::QueryEnforcement::_unplaced_tenant( $domain, {} ),
    'right' );
absent( 'no comparison instant',
    'left', Selecto::QueryEnforcement::instant_of($field), 'right' );
absent(
    'nontruncated expression before value and binds', 'left',
    $sql->_truncated_instant( $domain, $field ),      'right'
);
absent(
    'non-field side of a nested selection', 'left',
    Selecto::NestedRows::_field(undef),     'right'
);
is_deeply(
    [ $sql->_field_form( undef, 'a' ), $sql->_field_form( undef, 'b' ) ],
    [ undef,                           undef ],
    'unresolved lateral forms keep separate child and parent positions'
);
is_deeply(
    [
        map { $sql->_value_form( $domain, $_ ) } [ 'literal', 2, 'integer' ],
        ['current_timestamp'], ['unknown']
    ],
    [ undef, 'local', undef ],
    'unsupported temporal branches do not shift the known one'
);
absent(
    'SQL NULL bind',                               'left',
    Selecto::SQLite->_stored_instant( {}, undef ), 'right'
);
absent( 'invalid MERGE identifier bind',
    'left', Selecto::PostgreSQL::Merge::_quote_ident('bad name'), 'right' );
absent( 'no tenant id for comparison',
    'left',
    Selecto::TenantLimits::_one( { domain => $domain, limits => [] }, 'id' ),
    'right' );
absent(
    'no tenant bounds for column',                         'left',
    Selecto::TenantLimits->ids_on( $domain, undef, 'id' ), 'right'
);
absent(
    'no declared write tenant',                  'left',
    Selecto::Write::Limits->tenant_scope(undef), 'right'
);

my @numbers = map { Selecto::Domain::V3::Values::exact_rat($_) } '2', undef,
  '1/3', '1e1234', 'bad', '4';
is_deeply(
    [ map { defined($_) ? $_->bstr : undef } @numbers ],
    [ '2', undef, undef, undef, undef, '4' ],
    'a rejected rational occupies its input position'
);
absent(
    'missing numeric rule operand',                'left',
    Selecto::RuleTest::number( undef, {}, {}, 0 ), 'right'
);

for my $class (qw(Selecto::Stream Selecto::PostgreSQL::Stream)) {
    my $stream = bless { closed => 1 }, $class;
    absent( "$class end marker", 'left', $stream->_next_unobserved, 'right' );
}
absent( 'no attempted savepoint',
    'left', Selecto::PostgreSQL::Stream::_finish_budget_savepoint( {} ),
    'right' );
for my $carrier (
    undef,
    {},
    { traceparent => 'ff-' . ( 'a' x 32 ) . '-' . ( 'b' x 16 ) . '-01' },
    { traceparent => '00-' . ( 'a' x 32 ) . '-' . ( 'b' x 16 ) . '-01-extra' }
  )
{
    absent(
        'missing or malformed trace parent',   'left',
        Selecto::Telemetry->extract($carrier), 'right'
    );
}

# A MERGE that returns no rows falls back to ordered statements.
{

    package TestScalar::EmptyMerge;
    sub prepare           { return $_[0] }
    sub execute           { return 1 }
    sub fetchall_arrayref { return [] }
}
my $merge = 'Selecto::PostgreSQL::Merge';
absent(
    'no first insert batch',          'left',
    $merge->new_rows_first( {}, [] ), 'right'
);
absent(
    'no compilable MERGE run',     'left',
    $merge->compile_run( {}, [] ), 'right'
);
my $empty = bless {}, 'TestScalar::EmptyMerge';
absent(
    'ordered fallback after an empty MERGE',
    'left',
    $merge->execute_run(
        { dbh => $empty },
        { relation => 'items', sql => 'MERGE', params => [] }, []
    ),
    'right'
);
done_testing;
