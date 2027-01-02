use strict;
use warnings;

# A lookup whose SQL has the values in another order than they are compiled in.
# Both tenants use the same numbers, so a value in the wrong place shows a wrong
# row. Writes and queries are asked too: they find the order on their own.
use DBI;
use FindBin;
use File::Spec;
use JSON::PP ();
use Test::More;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Lookup;
use Selecto::SQLite;
use Selecto::Write;

my $path = File::Spec->catfile( $FindBin::Bin, 'fixtures', 'domain-v3',
    'value-order.cases.json' );
open my $fh, '<:raw', $path or die "cannot read $path: $!";
my $cases = JSON::PP->new->decode( do { local $/; <$fh> } );
close $fh;

# RFC 7396: null deletes, an object goes into the object that is there.
sub merged {
    my ( $base, $change ) = @_;
    return $change if ref($change) ne 'HASH';
    my %out = ref($base) eq 'HASH' ? %$base : ();
    for my $name ( keys %$change ) {
        if ( defined $change->{$name} ) {
            $out{$name} = merged( $out{$name}, $change->{$name} );
        }
        else { delete $out{$name} }
    }
    return \%out;
}

sub setup {
    my ($case) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 } );
    for my $table ( sort keys %{ $cases->{columns} } ) {
        my @columns = @{ $cases->{columns}{$table} };
        my $list    = join ', ', map {
            qq{"$_" } . ( $_ eq 'label' ? 'TEXT' : 'INTEGER' )
        } @columns;
        my $marks = join ', ', ('?') x @columns;
        $dbh->do(qq{CREATE TABLE "$table" ($list)});
        $dbh->do( qq{INSERT INTO "$table" VALUES ($marks)}, {}, @$_ )
          for @{ $cases->{rows}{$table} };
    }
    my $domain = Selecto::Domain->parse(
        merged( $cases->{domain}, $case->{change} // {} ) );
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto::SQLite->new( dbh => $dbh ),
        scope   => { tenant => 1 },
    );
    return ( $dbh, $engine );
}

for my $case ( @{ $cases->{lookups} } ) {
    my ( $dbh, $engine ) = setup($case);
    my $ask = {
        format         => 'selecto.lookup',
        format_version => 1,
        for            => { column => 'rack_id' },
    };
    my $got = eval { Selecto::Lookup->execute( $engine, $ask, tenant => 1 ) };
    is_deeply(
        $got && [ map { 0 + $_->{key} } @{ $got->{rows} } ],
        $case->{keys}, "lookup $case->{id}"
    ) or diag( $@ || explain $got );
}

for my $case ( @{ $cases->{writes} } ) {
    my ( $dbh, $engine ) = setup($case);
    my $done = eval {
        $engine->execute_write(
            Selecto::Write::Command->new(
                operation   => 'update',
                relation    => 'parcels',
                assignments => { weight => $case->{weight} },
                predicate   => Selecto::Expression->eq( 'id', $case->{key} ),
                expected_count => 1,
            )
        );
    };
    my $error = $@;
    my ($weight) = $dbh->selectrow_array(
        'SELECT weight FROM parcels WHERE id = ?', {}, $case->{key} );
    is( $weight == $case->{weight} ? 1 : 0,
        $case->{allowed} ? 1 : 0, "write $case->{id}" )
      or diag($error);
}

{
    my @values;
    my $adapter = bless {}, 'Selecto::SQLite';
    my ( $first, $second ) =
      map { Selecto::Lookup::_bind_scalar( $adapter, $_, \@values ) } qw(a b);
    is_deeply(
        [
            Selecto::Lookup::_place_values(
                $adapter, qq{"x?" ON $second AND $second WHERE "y""z" = $first},
                \@values
            )
        ],
        [ '"x?" ON ? AND ? WHERE "y""z" = ?', qw(b b a) ],
        'the finished text gives the order'
    );
    for my $bad ( "\x017\x01", "\x010", qq{"\x010\x01"} ) {
        ok(
            !eval {
                Selecto::Lookup::_place_values( $adapter, $bad, \@values );
                1;
            },
            'an unknown value is refused'
        );
    }
}

done_testing;
