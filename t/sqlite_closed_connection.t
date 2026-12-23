use 5.034;
use strict;
use warnings;
use Test::More;
use POSIX ();
use Scalar::Util qw(refaddr);
use lib 't/lib';
use Selecto;
use Selecto::SQLite ();
use TestSelecto;
BEGIN { eval { require DBI; require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite is required' }

my $domain = TestSelecto::writable_domain(
    name => 'Records', table => 'records', fields => {id => 'integer', label => 'string'});
sub connection {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef,
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, label TEXT)');
    return $dbh;
}
sub insert { return $_[0]->write->insert->assignments({id => 1, label => 'x'})->execute }

my %operation = (
    read => sub { $_[0]->all($_[0]->query->select('id')) },
    stream => sub { $_[0]->stream($_[0]->query->select('id'))->next },
    write => \&insert,
    transaction => sub { $_[0]->transaction(\&insert) },
    'end a transaction' => sub { $_[0]->adapter->_rollback_transaction; die "no error\n" },
);

# DBD::SQLite ended the whole process here, so each case has one of its own.
for my $name (sort keys %operation) {
    pipe(my $reader, my $writer) or die "pipe: $!";
    my $child = fork // die "fork: $!";
    if (!$child) {
        close $reader;
        my $dbh = connection();
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto::SQLite->new(dbh => $dbh));
        $dbh->disconnect;
        my $error = eval { $operation{$name}->($engine); 1 } ? 'no error' : $@;
        syswrite $writer, ref($error) ? join(' ', $error->code, $error->details->{reason} // '') : "text $error";
        POSIX::_exit(0);
    }
    close $writer;
    my $answer = do { local $/; <$reader> } // '';
    waitpid $child, 0;
    is $?, 0, "$name on a closed connection leaves the process running";
    next if $name eq 'end a transaction';
    is $answer, 'transaction_state_unsafe connection_closed', "$name on a closed connection is refused";
}

subtest 'compiling needs no open connection' => sub {
    my $dbh = connection();
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto::SQLite->new(dbh => $dbh));
    $dbh->disconnect;
    like $engine->adapter->compile($domain, $engine->query->select('id'))->sql, qr/SELECT/, 'a read compiles';
};

subtest 'an interrupted check of the database is not remembered' => sub {
    my $host = bless {}, 'Host::Timeout';
    for my $check (
        ['the version', 'SELECT sqlite_version()', sub { $_[0]->_sqlite_version_at_least(3, 35, 0) }],
        ['JSON', q{SELECT json_valid('[]')}, sub { $_[0]->_json_available }],
    ) {
        my ($name, $sql, $ask) = @$check;
        my $dbh = connection();
        my $adapter = Selecto::SQLite->new(dbh => $dbh);
        my $interrupt = 1;
        $dbh->{Callbacks} = {selectrow_array => sub {
            die $host if $_[1] eq $sql && $interrupt;
            return;
        }};
        my $failure = eval { $ask->($adapter); 1 } ? undef : $@;
        ok ref($failure) && refaddr($failure) == refaddr($host), "$name: the exception reaches the host";
        $interrupt = 0;
        ok $ask->($adapter), "$name: the next question gets the answer of the database";
    }

    my $dbh = connection();
    my $adapter = Selecto::SQLite->new(dbh => $dbh);
    my $fail = 1;
    $dbh->{Callbacks} = {selectrow_array => sub { die "database is locked\n" if $fail; return }};
    ok !$adapter->_sqlite_version_at_least(3, 35, 0), 'without an answer the version counts as too old';
    $fail = 0;
    ok $adapter->_sqlite_version_at_least(3, 35, 0), 'and is asked again';
};

done_testing;
