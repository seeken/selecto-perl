use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestPostgreSQL;

{
    package IsolationOwner;
    sub new { bless {pg_server_version => $_[1], calls => [], fail => $_[2]}, $_[0] }
    sub do {
        my ($self, @args) = @_;
        push @{$self->{calls}}, \@args;
        die "synthetic private driver detail\n" if $self->{fail};
        return 1;
    }
}
{
    local $ENV{SELECTO_PERL_TEST_POSTGRES_URL} =
      'postgres://fixture_role:synthetic_password@db.example:5433/base';
    my $owner = IsolationOwner->new(180000);
    no warnings 'redefine';
    local *TestPostgreSQL::connect = sub { $owner };
    TestPostgreSQL->isolate_database;
    my ($dsn, $user, $password) = TestPostgreSQL->connection;
    is $user, 'fixture_role', 'isolated URL preserves explicit user';
    is $password, 'synthetic_password', 'isolated URL preserves explicit password';
    like $dsn, qr/dbname=selecto_test_\d+_\d+;host=db\.example;port=5433/,
      'isolation changes only the database';
}
for my $version (120000, 130000, 180000) {
    my $owner = IsolationOwner->new($version);
    ok(TestPostgreSQL->_drop_isolated_database($owner, 'selecto_test_fixture'),
      "cleanup succeeds on PostgreSQL $version");
    if ($version < 130000) {
        like $owner->{calls}[0][0], qr/pg_terminate_backend/, 'terminate before DROP';
        is_deeply [@{$owner->{calls}[0]}[1,2]], [undef, 'selecto_test_fixture'],
          'termination scopes to the isolated database with a bound name';
        is $owner->{calls}[1][0], 'DROP DATABASE IF EXISTS "selecto_test_fixture"',
          'pre-13 DROP omits FORCE';
    } else {
        is_deeply $owner->{calls}, [['DROP DATABASE IF EXISTS "selecto_test_fixture" WITH (FORCE)']],
          '13+ uses FORCE';
    }
}
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    ok !TestPostgreSQL->_drop_isolated_database(IsolationOwner->new(120000, 1), 'selecto_test_fixture'),
      'cleanup failure is returned';
    like join('', @warnings), qr/cleanup failed.*manual cleanup required/, 'failure cannot leak silently';
    unlike join('', @warnings), qr/private driver detail/, 'diagnostic omits driver details';
}
{
    require IPC::Open3;
    require Symbol;
    my ($output, $error) = (Symbol::gensym(), Symbol::gensym());
    my $pid = IPC::Open3::open3(undef, $output, $error, $^X, '-It/lib', '-MTestPostgreSQL', '-e', q{
        package FailedCleanupOwner;
        sub do { die "synthetic private driver detail\n" if $_[1] =~ /DROP DATABASE/; 1 }
        package main;
        no warnings 'redefine';
        local *TestPostgreSQL::connect = sub { bless {pg_server_version => 120000}, 'FailedCleanupOwner' };
        local $ENV{SELECTO_PERL_TEST_POSTGRES_URL} = 'postgres://fixture_role@db.example:5433/base';
        TestPostgreSQL->isolate_database;
    });
    my $diagnostic = do { local $/; <$error> };
    waitpid($pid, 0);
    is $? >> 8, 1, 'END cleanup failure makes the process fail';
    like $diagnostic, qr/cleanup failed.*manual cleanup required/, 'END cleanup failure is visible';
    unlike $diagnostic, qr/private driver detail/, 'END cleanup failure does not expose driver text';
}
done_testing;
