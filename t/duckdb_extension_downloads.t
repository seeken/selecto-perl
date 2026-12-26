use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Selecto;
use Selecto::Statement;

plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };

# DuckDB downloads an extension that a statement needs. The adapter turns that off
# before its first statement, unless the host keeps it.
sub connection {
    my ($downloads) = @_;
    my $dbh = DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do( 'SET autoinstall_known_extensions = ' . ( $downloads // 'true' ) );
    return $dbh;
}

sub setting {
    return lc( ( $_[0]->selectrow_array(
q{SELECT CAST(current_setting('autoinstall_known_extensions') AS VARCHAR)}) )[0] );
}

sub statement {
    return Selecto::Statement->new( sql => 'SELECT 7', params => [], columns => ['id'],
        adapter_name => 'duckdb' );
}
my %read = (
    execute_query => sub { $_[0]->execute_query( statement() )->{rows}[0][0] },
    stream_query  => sub { my $s = $_[0]->stream_query( statement() ); my $r = $s->next; $s->close; $r->[0] },
);

for my $name ( sort keys %read ) {
    my $dbh = connection();
    is $read{$name}->( Selecto->adapter( duckdb => ( dbh => $dbh ) ) ), 7, "$name reads";
    is setting($dbh), 'false', "$name turned the downloads off";

    $dbh = connection();
    $read{$name}->( Selecto->adapter( duckdb => ( dbh => $dbh, extension_downloads => 1 ) ) );
    is setting($dbh), 'true', "$name leaves them to a host that keeps them";

    $dbh = connection();
    $dbh->do('BEGIN');
    is $read{$name}->( Selecto->adapter( duckdb => ( dbh => $dbh ) ) ), 7, "$name reads in a transaction";
    is setting($dbh), 'false', "$name turned them off there too";

    for my $downloads (qw(false true)) {
        $dbh = connection($downloads);
        $dbh->do('SET lock_configuration = true');
        my $value = eval { $read{$name}->( Selecto->adapter( duckdb => ( dbh => $dbh ) ) ) };
        my $error = $@;
        $value //= ref($error) ? $error->code : $error;
        is $value, $downloads eq 'false' ? 7 : 'invalid_connection',
            "$name with a locked configuration, downloads $downloads";
    }
}

done_testing;
