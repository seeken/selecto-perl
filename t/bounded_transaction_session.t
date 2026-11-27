use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use DBI          ();
use Selecto;
use Selecto::BoundedQuery       ();
use Selecto::API::EngineHandler ();
use Selecto::CannedPage         ();
use lib 't/lib';
use TestSelecto;

plan skip_all => 'DBD::SQLite is required'
  unless eval { require DBD::SQLite; 1 };

{

    package BoundedSession::Interrupt;
    use overload
      'bool'   => sub { 0 },
      '""'     => sub { 'synthetic interruption' },
      fallback => 1;
}

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', undef, undef,
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, label TEXT)');
my $domain = TestSelecto::writable_domain(
    name   => 'Records',
    table  => 'records',
    fields => { id => 'integer', label => 'string' }
);
my $adapter = Selecto->adapter( sqlite => dbh => $dbh );
my $engine  = Selecto::Engine->new( domain => $domain, adapter => $adapter );
my $handler = Selecto::API::EngineHandler->new( bounded_results => 1 );
my $page    = Selecto::CannedPage->new(
    id      => 'records',
    domain  => $domain,
    dataset => { query => $engine->query, entity_key => ['id'] },
    views   => [
        {
            id    => 'list',
            kind  => 'detail',
            query => $engine->query->select(qw(id label))
        }
    ]
);

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}

sub rolls_back {
    my ( $label, $work, $expected, $native ) = @_;
    subtest $label => sub {
        my ( $inner, $repeated );
        my $outer = caught(
            sub {
                $engine->transaction(
                    sub {
                        my ($tx) = @_;
                        $tx->write->insert->assignments(
                            { id => 1, label => 'too large' } )->execute;
                        $inner = caught( sub { $work->($tx) } );

                       # A later ordinary query cannot restore a failed session.
                        $repeated = caught(
                            sub { $tx->all( $tx->query->select('id') ) } );
                        return 'caught';
                    }
                );
            }
        );
        ok( defined $inner, 'the bounded or host operation fails' );
        is( refaddr($inner), refaddr($native),
            'native exception retains identity' )
          if defined $native;
        is( eval { $inner->code }, $expected, 'refusal code is preserved' )
          if defined $expected;
        is( refaddr($outer), refaddr($inner),
            'a caught failure still escapes the transaction unchanged' );
        is( refaddr($repeated), refaddr($inner),
            'subsequent work refuses with the primary failure' );
        is( $dbh->selectrow_array('SELECT COUNT(*) FROM records'),
            0, 'prior writes are rolled back' );
        ok( $dbh->{AutoCommit},
            'rollback completes before the handle returns' );
        is_deeply( $engine->all( $engine->query->select('id') )->{rows},
            [], 'the connection is reusable after rollback' );

        # Keep a failing pre-fix assertion from contaminating the next case.
        $dbh->do('DELETE FROM records');
    };
}

rolls_back(
    'bounded transfer result admission',
    sub {
        my ($tx) = @_;
        Selecto::BoundedQuery->all(
            $tx,
            $tx->query->select('label'),
            limits => Selecto::Limits->new( max_result_cell_bytes => 3 )
        );
    },
    'result_limit_exceeded'
);

rolls_back(
    'direct bounded transfer result admission',
    sub {
        my ($tx) = @_;
        no warnings qw(redefine once);
        local *Selecto::SQLite::bounded_direct_supported = sub { 1 };
        my $begin = $adapter->can('begin_query_budget');
        local *Selecto::SQLite::begin_query_budget = sub {
            my ( $self, %options ) = @_;
            delete $options{savepoint};
            return $begin->( $self, %options );
        };
        Selecto::BoundedQuery->all(
            $tx, $tx->query->select('label'),
            max_rows => 1,
            limits   => Selecto::Limits->new( max_result_cell_bytes => 3 )
        );
    },
    'result_limit_exceeded'
);

rolls_back(
    'bounded prepare admission before compilation',
    sub {
        my ($tx) = @_;
        Selecto::BoundedQuery->prepare(
            $tx,
            $tx->query->select('label'),
            collection_json_budget => 0
        );
    },
    'invalid_query'
);

rolls_back(
    'bounded execute option admission',
    sub {
        my ($tx) = @_;
        my $prepared =
          Selecto::BoundedQuery->prepare( $tx, $tx->query->select('label') );
        Selecto::BoundedQuery->execute( $tx, $prepared, timeout_ms => 0 );
    },
    'invalid_query'
);

rolls_back(
    'scalar bundle admission',
    sub {
        my ($tx) = @_;
        Selecto::BoundedQuery->prepare_scalar_column( $tx, undef, undef,
            'total' );
    },
    'invalid_query'
);

for my $phase (
    qw(deadline_admission deadline_cleanup revision_prepare revision_finish))
{
    my $interrupt = bless {}, 'BoundedSession::Interrupt';
    rolls_back(
        "native $phase exception",
        sub {
            my ($tx) = @_;
            no warnings qw(redefine once);
            if ( $phase eq 'deadline_admission' ) {
                local *Selecto::SQLite::begin_query_budget =
                  sub { die $interrupt };
                Selecto::BoundedQuery->all( $tx, $tx->query->select('label') );
            }
            elsif ( $phase eq 'deadline_cleanup' ) {
                require Selecto::QueryBudget;
                my $close = \&Selecto::QueryBudget::close;
                local *Selecto::QueryBudget::close =
                  sub { $close->(@_); die $interrupt };
                Selecto::BoundedQuery->all( $tx, $tx->query->select('label') );
            }
            elsif ( $phase eq 'revision_prepare' ) {
                require Selecto::RowRevision;
                local *Selecto::RowRevision::prepare_read =
                  sub { die $interrupt };
                Selecto::BoundedQuery->all( $tx, $tx->query->select('label') );
            }
            else {
                require Selecto::RowRevision;
                local *Selecto::RowRevision::finish_read =
                  sub { die $interrupt };
                Selecto::BoundedQuery->all( $tx, $tx->query->select('label') );
            }
        },
        undef,
        $interrupt
    );
}

my $future = Selecto::Error->new(
    code    => 'future_bounded_failure',
    message => 'synthetic refusal'
);
rolls_back(
    'unknown deadline refusal',
    sub {
        my ($tx) = @_;
        no warnings qw(redefine once);
        local *Selecto::SQLite::begin_query_budget = sub { die $future };
        Selecto::BoundedQuery->all( $tx, $tx->query->select('label') );
    },
    'future_bounded_failure',
    $future
);

rolls_back(
    'API query admission',
    sub { $handler->query( $_[0], { select => ['label'], unknown => 1 } ) },
    'invalid_api_query'
);
rolls_back(
    'API bounded query result',
    sub {
        Selecto::API::EngineHandler->new(
            bounded_results => 1,
            limits => Selecto::Limits->new( max_result_cell_bytes => 3 )
        )->query( $_[0], { select => ['label'] } );
    },
    'result_limit_exceeded'
);
rolls_back(
    'API resource post-read refusal',
    sub { $handler->resource( $_[0], { id => 99, fields => ['label'] } ) },
    'resource_not_found'
);
rolls_back(
    'canned page admission',
    sub { $page->run( $_[0], { view => 'absent' }, undef, {} ) },
    'invalid_canned_page'
);
rolls_back(
    'canned page bounded result',
    sub {
        $page->run( $_[0], {}, undef,
            { limits => Selecto::Limits->new( max_result_cell_bytes => 3 ) } );
    },
    'result_limit_exceeded'
);

subtest
  'all prepared and host read entry points expire with their transaction engine'
  => sub {
    my ( $escaped, $rows, $scalar );
    $engine->transaction(
        sub {
            ($escaped) = @_;
            $rows = Selecto::BoundedQuery->prepare( $escaped,
                $escaped->query->select('label') );
            $scalar = Selecto::BoundedQuery->prepare(
                $escaped,
                $escaped->query->select(
                    Selecto::Expression->count_distinct('id')->as('total')
                )
            );
        }
    );
    for my $entry (
        [
            'execute prepared bundle',
            sub { Selecto::BoundedQuery->execute( $escaped, $rows ) }
        ],
        [
            'prepare bundle',
            sub {
                Selecto::BoundedQuery->prepare( $escaped,
                    $escaped->query->select('label') );
            }
        ],
        [
            'combine scalar bundle',
            sub {
                Selecto::BoundedQuery->prepare_scalar_column( $escaped, $rows,
                    $scalar, 'total' );
            }
        ],
        [
            'bounded all',
            sub {
                Selecto::BoundedQuery->all( $escaped,
                    $escaped->query->select('label') );
            }
        ],
        [
            'API query',
            sub { $handler->query( $escaped, { select => ['label'] } ) }
        ],
        [
            'API resource',
            sub {
                $handler->resource( $escaped,
                    { id => 1, fields => ['label'] } );
            }
        ],
        [ 'canned page', sub { $page->run( $escaped, {}, undef, {} ) } ],
        [
            'ordinary stream',
            sub { $escaped->stream( $escaped->query->select('label') ) }
        ],
        [
            'write preview',
            sub {
                $escaped->write->insert->assignments(
                    { id => 2, label => 'preview' } )->preview;
            }
        ],
      )
    {
        my ( $label, $work ) = @$entry;
        my $failure = caught($work);
        is( eval { $failure->code },
            'edit_handle_expired', "$label refuses an escaped engine" );
    }
    is( $dbh->{ActiveKids}, 0, 'no expired operation leaves a statement' );
  };

$dbh->disconnect;
done_testing;
