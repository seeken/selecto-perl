use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Time::HiRes qw(time);
use Selecto;
use Selecto::API ();
use Selecto::Domain;
use Selecto::Engine;

# A read for a public caller ends after five seconds on MySQL and MariaDB, unless the
# host says otherwise. The host's own reads have no limit.
is( Selecto::API::error_status('query_timeout'), 504, 'the status of a read that took too long' );

for my $bad ( -1, 'soon', 1.5, [] ) {
    ok !eval { Selecto->adapter( mysql => ( dbh => bless( {}, 'Handle' ), public_read_timeout_ms => $bad ) ); 1 },
        "public_read_timeout_ms $bad is refused";
}

sub outcome {
    my ($read) = @_;
    my $start  = time;
    my $value  = eval { $read->() };
    my $error  = $@;
    return ( $value // ( blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error" ),
        time - $start );
}

for my $specification ( [ 'mysql', 'SELECTO_PERL_TEST_MYSQL_URL', 'max_execution_time', 1000 ],
    [ 'mariadb', 'SELECTO_PERL_TEST_MARIADB_URL', 'max_statement_time', 1 ] )
{
    my ( $backend, $environment, $variable, $second ) = @$specification;
    subtest $backend => sub {
        plan skip_all => "$environment is not configured"
            unless defined( $ENV{$environment} ) && $ENV{$environment} ne '';
        plan skip_all => 'Selecto::Certification is not installed'
            unless eval { require Selecto::Certification; 1 };
        plan skip_all => 'DBD::MariaDB is not installed' unless eval { require DBD::MariaDB; 1 };
        my ( $dsn, $user, $password ) =
            Selecto::Certification::_connection_parts( $ENV{$environment}, $backend );
        my $dbh = DBI->connect( $dsn, $user, $password,
            { RaiseError => 1, PrintError => 0, AutoCommit => 1, mariadb_client_found_rows => 1 } );
        $dbh->do($_) for q{SET time_zone = '+00:00'}, q{SET NAMES utf8mb4},
            'DROP VIEW IF EXISTS timeout_slow', 'DROP TABLE IF EXISTS timeout_notes',
            'CREATE TABLE timeout_notes (id INTEGER PRIMARY KEY, tenant_id INTEGER)';
        $dbh->do( 'INSERT INTO timeout_notes VALUES '
                . join ',', map { "($_, " . ( 7 + $_ % 2 ) . ')' } 1 .. 400 );

        # More than a minute's work for each row.
        $dbh->do( 'CREATE VIEW timeout_slow AS SELECT id, tenant_id FROM timeout_notes '
                . 'WHERE BENCHMARK(2000000000, MD5(id)) = 1' );

        my $engine = sub {
            my ( $table, %options ) = @_;
            my $public = delete $options{public};
            my $made   = Selecto::Engine->new(
                domain => Selecto::Domain->parse( {
                    name   => 'Notes',
                    source => {
                        source_table => $table,
                        primary_key  => 'id',
                        tenant_field => 'tenant_id',
                        fields       => [qw(id tenant_id)],
                        columns      => { map { $_ => { type => 'integer' } } qw(id tenant_id) },
                        associations => {}
                    },
                    schemas => {},
                    joins   => {}
                } ),
                adapter => Selecto->adapter( $backend => ( dbh => $dbh, %options ) ),
                scope   => { tenant => 7 }
            );
            return $public ? $made->assert_tenant_boundary( access => 'read' ) : $made;
        };
        my $all    = sub { my ($e) = @_; sub { scalar @{ $e->all( $e->query->select('id') )->{rows} } } };
        my $stream = sub {
            my ($e) = @_;
            return sub { my $s = $e->stream( $e->query->select('id') ); my $n = 0; $n++ while $s->next; $n };
        };
        my $session = sub { 0 + ( $dbh->selectrow_array("SELECT \@\@SESSION.$variable") )[0] };

        # Longer than any limit here, so that the test ends where one does not hold.
        $dbh->do( "SET SESSION $variable = " . 20 * $second );
        my ( $value, $spent ) = outcome( $all->( $engine->( 'timeout_slow', public => 1 ) ) );
        is $value, 'query_timeout', 'a slow public read ends';
        ok $spent > 4 && $spent < 15, "after five seconds ($spent)";
        is $session->(), 20 * $second, 'the session is as before';
        is_deeply [ map { $_->( $engine->( 'timeout_notes', public => 1 ) )->() } $all, $stream ],
            [ 200, 200 ], 'a quick one is answered, with the rows of the tenant';

        for my $read ( $all, $stream ) {
            ( $value, $spent ) = outcome(
                $read->( $engine->( 'timeout_slow', public => 1, public_read_timeout_ms => 300 ) ) );
            is $value, 'query_timeout', 'the host sets another limit';
            ok $spent < 4, "it holds ($spent)";
        }
        # The limit of the test's own session stands in for "no limit".
        $dbh->do( "SET SESSION $variable = " . 6 * $second );
        for my $free ( $engine->('timeout_slow'),
            $engine->( 'timeout_slow', public => 1, public_read_timeout_ms => 0 ) )
        {
            ( $value, $spent ) = outcome( $all->($free) );
            isnt $value, 0, 'the read of the host, and one with the limit off, end by the session';
            ok $spent > 5.5, "later than five seconds ($spent)";
        }

        $dbh->do( "SET SESSION $variable = " . 0.3 * $second );
        for my $e ( $engine->( 'timeout_slow', public => 1 ), $engine->('timeout_slow') ) {
            ( $value, $spent ) = outcome( $all->($e) );
            isnt $value, 0, 'a stricter limit of the session';
            ok $spent < 4, "stays ($spent)";
        }
        is $session->(), 0.3 * $second, 'and is put back';
        $dbh->do($_) for 'DROP VIEW timeout_slow', 'DROP TABLE timeout_notes';
    };
}

done_testing;
