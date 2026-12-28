use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP ();
use Cpanel::JSON::XS ();
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Lookup;
use Selecto::SQLite;
use Selecto::Domain::V3::Decode;
use Selecto::Domain::V3::JSONSchema;

my $FIXTURE = '/Users/chris/.gemini/antigravity/brain/581845d8-a171-4f18-8817-16b16976f0ff/scratch/selecto-protocol-main/spec/fixtures/lookup/lookup.cases.json';
plan skip_all => "lookup.cases.json not found at $FIXTURE" unless -f $FIXTURE;

open my $fh, '<:raw', $FIXTURE or die "cannot read $FIXTURE: $!";
local $/;
my $cases_doc = Selecto::Domain::V3::Decode->decode(<$fh>);
close $fh;

# Load the fixture domain with native Domain v3
my $domain = Selecto::Domain->parse( $cases_doc->{domain} );
isa_ok( $domain, 'Selecto::Domain', 'lookup fixture domain parses cleanly as v3' );

# Build an in-memory SQLite DB with all tables & rows from lookup.cases.json
my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, AutoCommit => 1 } );
my $adapter = Selecto::SQLite->new( dbh => $dbh );

my $schemas = $cases_doc->{domain}{schemas};
for my $sname ( sort keys %$schemas ) {
    my $tbl   = $schemas->{$sname};
    my $tname = $tbl->{source_table};
    my @cols  = sort keys %{ $tbl->{columns} };
    my @ddl   = map {
        my $t = $tbl->{columns}{$_}{type};
        my $sqlt = ( $t eq 'integer' || $t eq 'bigint' || $t eq 'boolean' ) ? 'INTEGER' : 'TEXT';
        "\"$_\" $sqlt";
    } @cols;
    $dbh->do("CREATE TABLE \"$tname\" (" . join( ', ', @ddl ) . ')');

    my $rows = $cases_doc->{rows}{$sname} // [];
    for my $r (@$rows) {
        my @vals = map {
            my $v = $r->{$_};
            JSON::PP::is_bool($v) ? ( $$v ? 1 : 0 ) : $v;
        } @cols;
        my $ph = join( ', ', ('?') x @cols );
        $dbh->do(
            "INSERT INTO \"$tname\" (" . join( ', ', map { "\"$_\"" } @cols ) . ") VALUES ($ph)",
            {}, @vals
        );
    }
}

my $json = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1);

my $callers = $cases_doc->{callers};
for my $case ( @{ $cases_doc->{cases} } ) {
    my $id     = $case->{id};
    my $caller = $callers->{ $case->{caller} };
    my $ask    = $case->{request};
    my $want_err = $case->{error};

    # Build engine with caller's tenant & extra scopes (if present)
    my %scope;
    $scope{tenant} = $caller->{tenant} if defined $caller->{tenant};
    if ( ref( $caller->{scopes} ) eq 'HASH' ) {
        $scope{$_} = $caller->{scopes}{$_} for keys %{ $caller->{scopes} };
    }
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => $adapter,
        ( keys(%scope) ? ( scope => \%scope ) : () ),
    );

    my %caller_opts = (
        tenant       => $caller->{tenant},
        scopes       => $caller->{scopes} // {},
        capabilities => $caller->{capabilities} // [],
        read_only    => $caller->{read_only},
        ( exists( $caller->{max_rows} ) ? ( max_rows => $caller->{max_rows} ) : () ),
        ( exists( $caller->{fields} )   ? ( fields   => $caller->{fields} )   : () ),
        ( exists( $caller->{filters} )  ? ( filters  => $caller->{filters} )  : () ),
    );

    my $res = eval { Selecto::Lookup->execute( $engine, $ask, %caller_opts ) };
    my $err = $@;

    if ( defined $want_err ) {
        ok( $err && $err->isa('Selecto::Error') && $err->code eq $want_err, "case $id refuses with $want_err" )
          or diag( "case $id: expected $want_err ($case->{status}), got " . ( $err ? $err->code . ' (' . $err->message . ')' : 'SUCCESS ' . $json->encode($res) ) );
        if ( $err && $err->isa('Selecto::Error') && defined $case->{status} ) {
            is( $err->details->{status}, $case->{status}, "case $id HTTP status $case->{status}" );
        }
        if ( $err && $err->isa('Selecto::Error') && ref( $case->{details} ) eq 'HASH' ) {
            for my $dk ( sort keys %{ $case->{details} } ) {
                is_deeply( $err->details->{$dk}, $case->{details}{$dk}, "case $id detail $dk matches" );
            }
        }
    }
    else {
        ok( !$err && ref($res) eq 'HASH', "case $id succeeds" )
          or do { diag("case $id failed: $err"); next; };
        is( $json->encode( $res->{rows} ), $json->encode( $case->{rows} ), "case $id rows match" );
        is( $res->{has_more} ? 1 : 0, $case->{has_more} ? 1 : 0, "case $id has_more matches" );
    }
}

done_testing;
