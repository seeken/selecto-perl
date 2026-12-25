package TestDatabases;
use 5.034;
use strict;
use warnings;
use DBI ();

# The databases that a test can reach: SQLite and DuckDB in memory if their drivers
# are installed, the servers if their URL is set as well.
#
#   for my $name (TestDatabases::names()) { my $dbh = TestDatabases::connect_to($name); ... }

my %DRIVER = ( sqlite => 'SQLite', postgresql => 'Pg', duckdb => 'DuckDB', mysql => 'MariaDB', mariadb => 'MariaDB' );
my %URL    = (
    postgresql => 'SELECTO_PERL_TEST_POSTGRES_URL',
    mysql      => 'SELECTO_PERL_TEST_MYSQL_URL',
    mariadb    => 'SELECTO_PERL_TEST_MARIADB_URL',
);

sub names {
    return grep { ( !$URL{$_} || $ENV{ $URL{$_} } ) && eval "require DBD::$DRIVER{$_}; 1" }
      qw(sqlite postgresql duckdb mysql mariadb);
}

sub connect_to {
    my ($name) = @_;
    my %attributes = ( RaiseError => 1, PrintError => 0, AutoCommit => 1 );
    return DBI->connect( "dbi:$DRIVER{$name}:dbname=:memory:", '', '', \%attributes ) unless $URL{$name};
    require Selecto::Certification;
    my $dbh = DBI->connect( Selecto::Certification::_connection_parts( $ENV{ $URL{$name} }, $name ), \%attributes );
    $dbh->do('SET client_min_messages TO warning') if $name eq 'postgresql';
    return $dbh;
}

1;
