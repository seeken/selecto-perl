use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API ();
use Selecto::API::EngineHandler;
use lib 't/lib';
use TestPostgreSQL;

# An insert whose condition reads an assigned value is refused before anything is
# stored if the condition cannot judge the value. The code says why: invalid_value
# if it is no value of the type of its column, and query_rule_not_evaluable if it
# is one in a form that is not compared.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $yes = JSON::PP::true;
my $x   = 'Selecto::Expression';
my %TYPE = (
    decimal => { sqlite => 'NUMERIC', postgresql => 'NUMERIC', other => '16' },
    integer => { sqlite => 'INTEGER', postgresql => 'BIGINT',  other => '16' },
    boolean => { sqlite => 'BOOLEAN', postgresql => 'BOOLEAN', other => '1' },
    uuid    => { sqlite => 'TEXT',    postgresql => 'UUID',    other => 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab' },
    string  => { sqlite => 'TEXT',    postgresql => 'TEXT',    other => 'other' },
);
my %INVALID = (
    decimal => [ 'abc', '', '1.5x', '1,5', '1e', $yes, { a => 1 }, [1] ],
    integer => [ 'abc', '', '1.5', '5.0', '1e1', 'NaN', '9223372036854775808', '-9223372036854775809', ( '0' x 30 ) . 'x', $yes, [1] ],
    boolean => [ 'maybe', '', 'yes', 't', 2, -1, {} ],
    uuid    => [ 'not-a-uuid', '', 5, 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa', [1] ],
    string  => [ $yes, { a => 1 }, ['a'] ],
);
my %UNCOMPARED = (
    decimal => [ '0x10', '0b1', 'NaN', 'Infinity', '-inf', ' 1.5', '+1.5', '01', '.5', '5.' ],
    integer => [ ' 5', '0x10' ],
    boolean => [ 'true', 'false' ],
    uuid    => [ 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA', '{aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa}', 'aaaaaaaaaaaa4aaa8aaaaaaaaaaaaaaa' ],
    string  => [ 'NaN', 'Infinity' ],
);

sub error_of {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    my $error = $@;
    return $error if blessed($error) && $error->isa('Selecto::Error');
    die $error;
}

for my $backend ( 'sqlite', TestPostgreSQL->configured ? 'postgresql' : () ) {
    my $db = $backend eq 'sqlite'
      ? DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
      : TestPostgreSQL->connect;
    $db->do('SET client_min_messages TO warning') if $backend eq 'postgresql';
    my $adapter = Selecto->adapter( $backend => ( dbh => $db ) );
    my $create = sub {
        my ($type) = @_;
        $db->do('DROP TABLE IF EXISTS invalid_values');
        $db->do("CREATE TABLE invalid_values (id INTEGER PRIMARY KEY, v $type)");
    };
    my $count = sub { scalar $db->selectrow_array('SELECT count(*) FROM invalid_values') };
    my $engine = sub {
        my ( $type, $guard, @actions ) = @_;
        my $domain = Selecto::Domain->parse( {
            schema_version => 3,
            name => 'Values',
            source => {
                source_table => 'invalid_values',
                rows => 'shared',
                primary_key => 'id',
                field_order => [qw(id v)],
                columns => {
                    id => {
                        type => 'integer',
                        write => ['insert'],
                    },
                    v => {
                        type => $type,
                        write => ['insert'],
                    },
                },
            },
            writes => {
                insert => {},
            },
            @actions,
        } );
        $domain = $domain->with_required_predicate($guard) if $guard;
        return Selecto::Engine->new( domain => $domain, adapter => $adapter );
    };
    my $insert = sub {
        return Selecto::Write::Command->new( operation => 'insert', relation => 'invalid_values',
            assignments => { id => 1, v => $_[0] } );
    };

    for my $type ( sort keys %TYPE ) {
        subtest "$backend: $type" => sub {
            $create->( $TYPE{$type}{$backend} );
            my $guarded = $engine->( $type, $x->ne( 'v', $TYPE{$type}{other} ) );
            for my $case ( ( map { [ 'invalid_value', $_ ] } @{ $INVALID{$type} } ),
                ( map { [ 'query_rule_not_evaluable', $_ ] } @{ $UNCOMPARED{$type} } ) )
            {
                my ( $code, $value ) = @$case;
                my $label = JSON::PP->new->allow_nonref->encode($value);
                my $error = error_of( sub { $guarded->execute_write( $insert->($value) ) } );
                is( $error && $error->code, $code, "$label: $code" );
                is_deeply( $error && $error->details,
                    { field => 'v', $code eq 'invalid_value' ? ( type => $type ) : () }, "$label: the details name the field" );
                unlike( $error->message, qr/\Q$value\E/, "$label: the message does not repeat it" )
                  if $code eq 'invalid_value' && !ref($value) && length($value) > 2;
            }
            is( $count->(), 0, 'nothing is stored' );
        };
    }

    subtest "$backend: every way to insert" => sub {
        $create->('NUMERIC');
        my @action = ( actions => { add => { inputs => { v => { type => 'string' } }, insert => { id => 1, v => [ 'input', 'v' ] } } } );
        my $guard   = $x->lt( 'v', 16 );
        my $guarded = $engine->( 'decimal', $guard, @action );
        my $open    = $engine->('decimal');
        my $bad     = $insert->('abc');
        my %ways    = (
            execute  => sub { $guarded->execute_write($bad) },
            preview  => sub { $guarded->preview_write($bad) },
            literal  => sub { $guarded->execute_write( $insert->( Selecto::Write::Expression->literal('abc') ) ) },
            batch    => sub { $guarded->execute_batch( Selecto::Write::Batch->new($bad) ) },
            graph    => sub { $guarded->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'root', command => $bad } ] ) ) },
            draft    => sub { $guarded->write->insert->assignments( { id => 1, v => 'abc' } )->execute },
            action   => sub { $guarded->write->action('add')->inputs( v => 'abc' )->execute },
            enforced => sub { $open->execute_write( $open->enforce_query( $bad, $open->query->where($guard) ) ) },
            tooling  => sub {
                $adapter->execute_write_unsafe( Selecto::Write::Command->new( operation => 'insert', relation => 'invalid_values',
                    assignments => { id => 1, v => 'abc' }, scope_predicate => $guard,
                    metadata => { field_types => { id => 'integer', v => 'decimal' } } ) );
            },
        );
        for my $way ( sort keys %ways ) {
            my $error = error_of( $ways{$way} );
            is( $error && $error->code, 'invalid_value', $way );
        }
        my $error = error_of( sub { Selecto::API::EngineHandler->new->write( $guarded, { operation => 'insert', assignments => { id => 1, v => 'abc' } } ) } );
        is( $error && $error->code, 'invalid_value', 'the write handler' );
        is( Selecto::API::error_status( $error->code, $error->details ), 422, 'which is a 422, as before' );
        is( $count->(), 0, 'nothing is stored' );
    };

    subtest "$backend: a literal of the condition is not the caller's value" => sub {
        $create->('NUMERIC');
        my $error = error_of( sub { $engine->( 'decimal', $x->ne( 'v', 'abc' ) )->execute_write( $insert->('1') ) } );
        is( $error && $error->code, 'query_rule_not_evaluable', 'the condition cannot be evaluated' );
    };

    subtest "$backend: the tenant of an insert and an upsert, and a data rule" => sub {
        $db->do('DROP TABLE IF EXISTS invalid_values');
        $db->do('CREATE TABLE invalid_values (id INTEGER PRIMARY KEY, org BIGINT, v BIGINT, UNIQUE (org, id))');
        my $domain = Selecto::Domain->parse( {
            schema_version => 3,
            name => 'Values',
            source => {
                source_table => 'invalid_values',
                primary_key => 'id',
                rows => { tenant => 'org' },
                field_order => [qw(id org v)],
                columns => {
                    id  => { type => 'integer', write => ['insert'] },
                    org => { type => 'integer' },
                    v   => { type => 'integer', write => [ 'insert', 'update' ] },
                },
                rules => { schema => 'selecto.data_rules.v1', normalizers => {},
                definitions => { whole => { version => 1, test => { op => 'type.is', type => 'integer' } } },
                bindings => { v => { subject => { scope => 'candidate', path => ['v'] }, operations => ['delete'],
                    rule => { id => 'whole', version => 1 } } } },
            },
            writes => {
                insert => {},
                upsert => {
                    conflict_targets => [ [qw(org id)] ],
                },
            },
        } );
        my $code = sub {
            my ( $loaded, $tenant, $operation, $value ) = @_;
            my $error = error_of( sub {
                Selecto::Engine->new( domain => $loaded, adapter => $adapter )->with_scope( tenant => $tenant )->execute_write(
                    Selecto::Write::Command->new( operation => $operation, relation => 'invalid_values', assignments => { id => 1, v => $value },
                        $operation eq 'upsert' ? ( metadata => { conflict_target => [qw(org id)], upsert_update_fields => ['v'] } ) : () ) );
            } );
            return $error ? join( ' ', $error->code, $error->details->{field} // '' ) : 'stored';
        };
        is( $code->( $domain, 'abc', $_, 5 ), 'invalid_value org', "$_ for a tenant that its column cannot hold" ) for qw(insert upsert);
        my $contract = $domain->as_document;
        $contract->{source}{rules}{bindings}{v}{operations} = ['insert'];
        is( $code->( Selecto::Domain->parse($contract), 7, 'insert', '99999999999999999999' ),
            'invalid_value v', 'an integer outside 64 bits that a data rule reads' );
        is( $count->(), 0, 'nothing is stored' );
    };
    $db->do('DROP TABLE invalid_values');
    $db->disconnect;
}

done_testing;
