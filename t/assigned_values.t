use 5.034;
use strict;
use warnings;
use lib 't/lib';
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Write              ();
use Selecto::Write::Operation   ();

# A value that the type of its column cannot hold is refused in every kind of write,
# before any statement, whether or not a condition reads the column.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my ( $yes, $no ) = ( JSON::PP::true, JSON::PP::false );
my $uuid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
my %HOLDS = (
    integer      => [ 5, '-5', ' 5', '+010', '9223372036854775807' ],
    decimal      => [ 1.5, '1e5', ' .5 ', '-0010.50', '12345678901234567890.123' ],
    boolean      => [ $yes, $no, 1, 0, 'true', 'FALSE' ],
    uuid         => [ $uuid, uc $uuid, "{$uuid}", $uuid =~ s/-//gr ],
    string       => [ 'a', '', 5, 'NaN', '0x10' ],
    date         => [ '2024-02-29', '2000-02-29' ],
    time         => [ '9:30', '09:30:15.25', '23:59:60', '09:30+02' ],
    utc_datetime => [ '2026-03-01', '2026-03-01 09:30', '2026-03-01T09:30:15.123456Z', '2026-03-01 09:30:15+02:00' ],
    naive_datetime => ['2026-03-01T09:30:15'],
    json           => [ '{"a":1}' ],
);
my %OTHER = (
    integer      => [ 'abc', '', '1.5', '5.0', '0x10', '9223372036854775808', 'NaN', $yes ],
    decimal      => [ 'abc', '', '1,5', '1.5x', '0x10', '0b1', 'NaN', '-Infinity', $no ],
    boolean      => [ 'maybe', '', 'yes', 2, -1 ],
    uuid         => [ 'abc', '', 5, substr( $uuid, 1 ) ],
    string       => [$yes],
    date         => [ 'soon', '', '2026-02-29', '1900-02-29', '2026-13-01', '2026-00-10', '2026-04-31', '2026-03-01 09:30', '01/03/2026', 'today', $yes ],
    time         => [ 'noon', '', '25:00', '09:60', '2026-03-01', '9' ],
    utc_datetime => [ 'soon', '', '2026-03-01T', '2026-03-01 25:00', '2026-02-30 09:30', '2026-03-01 09:30 nowhere', 1772357400 ],
    naive_datetime => ['now'],
);

sub world {
    my ( $type, $rules ) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do('CREATE TABLE things (id INTEGER PRIMARY KEY, v, w)');
    $dbh->do('CREATE TABLE parts (id INTEGER PRIMARY KEY, thing_id INTEGER, v)');
    $dbh->do(q{INSERT INTO things VALUES (1, 'kept', 'kept')});
    $dbh->do(q{INSERT INTO parts VALUES (1, 1, 'kept')});
    my %all   = map { ( $_ => { enabled => $yes } ) } qw(insert update);
    my $table = sub {
        my ( $name, @fields ) = @_;
        return { source_table => $name, primary_key => 'id', fields => [@fields], associations => {},
            columns => { map { ( $_ => { type => /\A[vw]\z/ ? $type : 'integer' } ) } @fields } };
    };
    my $grant = sub { return { map { ( $_ => { insertable => $yes, updatable => $yes } ) } @_ } };
    my $domain = Selecto::Domain->parse( {
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:things', name => 'Things', ( $rules ? ( rules => $rules ) : () ), source => $table->(qw(things id v w)), schemas => {}, joins => {},
        actions => {
            put => { type => 'detail_action', inputs => { v => { type => 'string' } },
                execution => { kind => 'updato', operation => 'update', set => { v => [ 'input', 'v' ] } } },
        },
        writes => {
            operations => { %all, upsert => { enabled => $yes, conflict_targets => [ ['id'] ] } },
            fields     => $grant->(qw(id v w)),
            relationships => { parts => {
                cardinality => 'many', ownership => 'owned', writable => $yes, parent_key => 'id', child_key => 'thing_id', identity_fields => ['id'], max_items => 5,
                allowed_ops => [qw(insert update)], write => { modes => [qw(append_only delta)], omission => 'unchanged' },
                domain => { schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:parts', name => 'Parts', source => $table->(qw(parts id thing_id v)), schemas => {}, joins => {},
                    writes => { operations => {%all}, fields => $grant->(qw(id thing_id v)) } },
            } },
        },
    } );
    return ( $dbh, Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) ) );
}

sub refusal {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    return $error;
}

my $write = sub { return Selecto::Write::Command->new( relation => 'things', @_ ) };
my $id    = Selecto::Expression->eq( 'id', 1 );
my %WAYS  = (
    insert => sub { $_[0]->execute_write( $write->( operation => 'insert', assignments => { id => 2, v => $_[1] } ) ) },
    update => sub { $_[0]->execute_write( $write->( operation => 'update', assignments => { v => $_[1] }, predicate => $id ) ) },
    upsert => sub {
        $_[0]->execute_write( $write->( operation => 'upsert', assignments => { id => 1, v => $_[1] },
            metadata => { conflict_target => ['id'], upsert_update_fields => ['v'] } ) );
    },
    literal => sub {
        $_[0]->execute_write( $write->( operation => 'update', predicate => $id,
            assignments => { v => Selecto::Write::Expression->literal( $_[1] ) } ) );
    },
    coalesce => sub {
        $_[0]->execute_write( $write->( operation => 'update', predicate => $id,
            assignments => { v => Selecto::Write::Expression->coalesce( Selecto::Write::Expression->field('w'), Selecto::Write::Expression->literal( $_[1] ) ) } ) );
    },
    batch => sub { $_[0]->execute_batch( Selecto::Write::Batch->new( $write->( operation => 'insert', assignments => { id => 2, v => $_[1] } ) ) ) },
    draft => sub { $_[0]->write->insert->assignments( { id => 2, v => $_[1] } )->execute },
    'nested insert' => sub {
        my $graph = Selecto::Write::Operation->new( $_[0]->domain->as_contract )
          ->insert( { id => 2, parts => [ { id => 2, v => $_[1] } ] } )->compile( storage_backend => 'sqlite' )->{command};
        $_[0]->execute_graph($graph);
    },
    published => sub { Selecto::API::EngineHandler->new->write( $_[0], { operation => 'insert', assignments => { id => 2, v => $_[1] } } ) },
    'published row' => sub {
        Selecto::API::EngineHandler->new->write( $_[0], { operation => 'insert', assignments => { id => 2, parts => [ { v => $_[1] } ] } } );
    },
);

my $json = JSON::PP->new->allow_nonref;
for my $type ( sort keys %HOLDS ) {
    subtest $type => sub {
        for my $value ( @{ $HOLDS{$type} } ) {
            for my $way (qw(insert update)) {
                my ( $dbh, $engine ) = world($type);
                my $error = refusal( sub { $WAYS{$way}->( $engine, $value ) } );
                is( $error && $error->code, undef, $json->encode($value) . " is stored by the $way" );
            }
        }
        for my $value ( @{ $OTHER{$type} // [] } ) {
            for my $way (qw(insert update)) {
                my ( $dbh, $engine ) = world($type);
                my $error = refusal( sub { $WAYS{$way}->( $engine, $value ) } );
                is( $error && $error->code, 'invalid_value', $json->encode($value) . " is refused by the $way" );
                is_deeply( $error && $error->details, { field => 'v', type => $type }, 'the details name the field and its type' );
                is( $dbh->selectrow_array(q{SELECT count(*) FROM things WHERE id = 1 AND v = 'kept'}), 1, 'the row is as before' );
                is( $dbh->selectrow_array('SELECT count(*) FROM things'), 1, 'no row is added' );
            }
        }
    };
}
for my $way ( sort keys %WAYS ) {
    my ( $dbh, $engine ) = world('decimal');
    is( refusal( sub { $WAYS{$way}->( $engine, 2.5 ) } ), undef, "$way: a decimal is stored" );
    ( $dbh, $engine ) = world('decimal');
    my $error = refusal( sub { $WAYS{$way}->( $engine, 'abc' ) } );
    is( $error && $error->code, 'invalid_value', "$way: text for a decimal is refused" );
    is( $dbh->selectrow_array("SELECT count(*) FROM $_"), 1, "$way: $_ is as before" ) for qw(things parts);
}

# A null is a value of every type.
{
    my ( $dbh, $engine ) = world('decimal');
    is( refusal( sub { $WAYS{update}->( $engine, undef ) } ), undef, 'null is stored' );
}

# An input rule reads what the caller sent, so it comes before the check of the type.
{
    my $rules = {
        schema      => 'selecto.data_rules.v1',
        definitions => { short => { version => 1, test => { op => 'any', rules => [ { op => 'value.eq', value => undef }, { op => 'text.length', max => 3 } ] } } },
        normalizers => { empty => { version => 1, steps => [ { op => 'text.trim', profile => 'ascii_whitespace_v1' }, { op => 'text.empty_to_null' } ] } },
        bindings    => { v => { subject => { scope => 'input', path => ['v'] }, rule => { id => 'short', version => 1 }, normalizer => { id => 'empty', version => 1 } } },
    };
    for my $case ( [ ' ', undef ], [ 'long text', 'data_rule_failed' ], [ ' abc ', 'invalid_value' ] ) {
        for my $way (qw(insert update)) {
            my ( $dbh, $engine ) = world( 'decimal', $rules );
            my $error = refusal( sub { $WAYS{$way}->( $engine, $case->[0] ) } );
            is( $error && $error->code, $case->[1], "$way with an input rule: '$case->[0]'" );
        }
    }
}
done_testing;
