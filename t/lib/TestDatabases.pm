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

# DBD::DuckDB 0.16 frees no statement and no result: its finish passes the statement where
# the library wants a reference, and it has no DESTROY. Each select then keeps 60 KB, and
# each database that ran a statement keeps its threads after disconnect.
sub _free_duckdb_statements {
    return if DBD::DuckDB->VERSION ne '0.16' || DBD::DuckDB::st->can('DESTROY') == \&_free;
    no warnings qw(once redefine);
    *DBD::DuckDB::st::finish = *DBD::DuckDB::st::DESTROY = \&_free;
    return;
}

sub _free {
    my ($sth) = @_;
    my ( $result, $statement, $types ) = delete @{$sth}{qw(duckdb_res duckdb_stmt duckdb_col_logical_types)};
    DBD::DuckDB::FFI::duckdb_destroy_result($result)        if $result;
    DBD::DuckDB::FFI::duckdb_destroy_prepare( \$statement ) if $statement;
    DBD::DuckDB::FFI::duckdb_destroy_logical_type( \$_ ) for @{ $types // [] };
    return 1;
}

sub connect_to {
    my ($name) = @_;
    _free_duckdb_statements() if $name eq 'duckdb';
    my %attributes = ( RaiseError => 1, PrintError => 0, AutoCommit => 1 );
    return DBI->connect( "dbi:$DRIVER{$name}:dbname=:memory:", '', '', \%attributes ) unless $URL{$name};
    require Selecto::Certification;
    my $dbh = DBI->connect( Selecto::Certification::_connection_parts( $ENV{ $URL{$name} }, $name ), \%attributes );
    $dbh->do('SET client_min_messages TO warning') if $name eq 'postgresql';
    return $dbh;
}

1;
