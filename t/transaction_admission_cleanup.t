use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed refaddr);
use DBI ();
use Selecto;
use Selecto::SQLite ();
use Selecto::PostgreSQL ();
use lib 't/lib';
use TestPostgreSQL ();

{
    package AdmissionCleanup::Interrupt;
    use overload 'bool' => sub { 0 }, '""' => sub { 'synthetic begin interruption' }, fallback => 1;
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}
sub domain {
    return Selecto::Domain->new(
    name => 'Admission',
    rows => 'shared',
    table => 'items',
    fields => {id => 'integer'},
);
}

sub check_admission {
    my ($backend, $connect) = @_;
    for my $after_begin (0, 1) {
        for my $rollback_failure (0, 1) {
            next if $rollback_failure && !$after_begin;
            for my $cause (bless({}, 'AdmissionCleanup::Interrupt'),
                Selecto::Error->new(code => 'future_begin_refusal', message => 'synthetic refusal')) {
                my $dbh = $connect->();
                my @events;
                my $callback_runs = 0;
                $dbh->{Callbacks} = {
                    begin_work => sub {
                        my ($handle) = @_;
                        push @events, 'begin';
                        if ($after_begin) {
                            local $handle->{Callbacks} = {};
                            $handle->begin_work;
                        }
                        die $cause;
                    },
                    rollback => sub {
                        push @events, 'rollback';
                        die bless({}, 'AdmissionCleanup::Interrupt') if $rollback_failure;
                        return;
                    },
                    disconnect => sub { push @events, 'disconnect'; return; },
                };
                my $engine = Selecto::Engine->new(domain => domain(),
                    adapter => Selecto->adapter($backend => (dbh => $dbh)));
                my $error = caught(sub { $engine->transaction(sub { ++$callback_runs }) });
                if ($rollback_failure && blessed($cause) && $cause->isa('Selecto::Error')) {
                    is $error->code, $cause->code, "$backend unsafe cleanup retains unknown refusal code";
                    is $error->details->{transaction_state}, 'unknown', "$backend unsafe state is explicit";
                } else {
                    is refaddr($error), refaddr($cause), "$backend interrupted BEGIN retains its primary exception";
                }
                is $callback_runs, 0, "$backend never runs or retries work after interrupted BEGIN";
                if ($rollback_failure) {
                    ok !$dbh->{Active}, "$backend failed admission cleanup disconnects before return";
                    is_deeply \@events, [qw(begin rollback disconnect)], "$backend admission cleanup is attempted once";
                } else {
                    ok $dbh->{Active} && $dbh->{AutoCommit}, "$backend returns only with idle DBI ownership";
                    is_deeply \@events, [$after_begin ? (qw(begin rollback)) : ('begin')],
                        "$backend rolls back only an admission that actually began";
                    $dbh->{Callbacks} = {};
                    is $dbh->selectrow_array('SELECT 8'), 8, "$backend connection can be reused after cleanup";
                }
                $dbh->{Callbacks} = {} if $dbh->{Active};
                $dbh->disconnect if $dbh->{Active};
            }
        }
    }
}

subtest 'native SQLite interrupted transaction admission owns its DBI cleanup' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    check_admission('sqlite', sub {
        return DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
            {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    });
};

subtest 'native PostgreSQL interrupted transaction admission owns its DBI cleanup' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set' unless TestPostgreSQL->configured;
    plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };
    check_admission('postgresql', sub { return TestPostgreSQL->connect(PrintWarn => 0) });
};

done_testing;
