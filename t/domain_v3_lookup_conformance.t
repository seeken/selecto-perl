use strict;
use warnings;
use FindBin;
use File::Spec;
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

my $FIXTURE = $ENV{SELECTO_LOOKUP_V1_CASES}
  || File::Spec->catfile( $FindBin::Bin, 'fixtures', 'domain-v3', 'lookup.cases.json' );
plan skip_all => "lookup.cases.json not found at $FIXTURE" unless -f $FIXTURE;

open my $fh, '<:raw', $FIXTURE or die "cannot read $FIXTURE: $!";
local $/;
my $cases_doc = Selecto::Domain::V3::Decode->decode(<$fh>);
close $fh;

# Load the fixture domain and all registered `others` domains with native Domain v3
my $domain = Selecto::Domain->parse( $cases_doc->{domain} );
isa_ok( $domain, 'Selecto::Domain', 'lookup fixture domain parses cleanly as v3' );

my @other_domains;
for my $other_doc ( @{ $cases_doc->{others} // [] } ) {
    my $od = Selecto::Domain->parse($other_doc);
    isa_ok( $od, 'Selecto::Domain', "other domain $other_doc->{name} parses cleanly as v3" );
    push @other_domains, $od;
}

# Build an in-memory SQLite DB with all tables & rows from lookup.cases.json.
# Multiple schemas and `others` domains may refer to the same physical source_table
# with complementary columns, so collect the column union per source_table first.
my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, AutoCommit => 1 } );
my $adapter = Selecto::SQLite->new( dbh => $dbh );

my %table_cols;
my $collect_table = sub {
    my ($tbl) = @_;
    my $tname = $tbl->{source_table} or return;
    for my $col ( keys %{ $tbl->{columns} // {} } ) {
        $table_cols{$tname}{$col} //= $tbl->{columns}{$col}{type};
    }
};

my $schemas = $cases_doc->{domain}{schemas} // {};
$collect_table->( $cases_doc->{domain}{source} );
$collect_table->( $schemas->{$_} ) for sort keys %$schemas;
$collect_table->( $_->{source} )   for @{ $cases_doc->{others} // [] };

for my $tname ( sort keys %table_cols ) {
    my @cols = sort keys %{ $table_cols{$tname} };
    my @ddl  = map {
        my $t    = $table_cols{$tname}{$_} // 'string';
        my $sqlt = ( $t eq 'integer' || $t eq 'bigint' || $t eq 'boolean' ) ? 'INTEGER' : 'TEXT';
        "\"$_\" $sqlt";
    } @cols;
    $dbh->do( "CREATE TABLE \"$tname\" (" . join( ', ', @ddl ) . ')' );
}

my %populated_table;
for my $sname ( sort keys %{ $cases_doc->{rows} // {} } ) {
    my $tbl   = $schemas->{$sname}
      // ( ( $cases_doc->{domain}{source}{source_table} // '' ) eq $sname || $sname eq 'source' ? $cases_doc->{domain}{source} : undef )
      or next;
    my $tname = $tbl->{source_table};
    next if $populated_table{$tname}++;
    my @cols = sort keys %{ $table_cols{$tname} };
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
    my $id       = $case->{id};
    my $caller   = $callers->{ $case->{caller} };
    my $ask      = $case->{request};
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
        domains      => \@other_domains,
        ( exists( $caller->{max_rows} ) ? ( max_rows => $caller->{max_rows} ) : () ),
        ( exists( $caller->{fields} )   ? ( fields   => $caller->{fields} )   : () ),
        ( exists( $caller->{filters} )  ? ( filters  => $caller->{filters} )  : () ),
        ( exists( $caller->{others} )   ? ( others   => $caller->{others} )   : () ),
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

subtest 'a host condition does not stand in for a missing area scope' => sub {
    my $expr = 'Selecto::Expression';
    my $bound = $domain->with_required_predicate(
        $expr->any($expr->eq('van_id', 1), $expr->eq('id', 1)));
    my $ask = {format => 'selecto.lookup', format_version => 1, for => {column => 'van_id'}};
    my $eng = Selecto::Engine->new(domain => $bound, adapter => $adapter, scope => {tenant => 7});
    eval { Selecto::Lookup->execute($eng, $ask) };
    my $err = $@;
    is $err->code, 'missing_tenant_scope', 'tenant alone leaves the searched table area unbound';
    eval { Selecto::Lookup->execute($eng->with_scope(area => 9), $ask) };
    $err = $@;
    is $err->code, 'operation_forbidden', 'even with both scopes the mixed condition must be enforced';
};

# Verify Selecto::Lookup->describe for lookup.domain and caller isolation
{
    my $office = $callers->{office};
    my $d_open = Selecto::Lookup->describe(
        $domain,
        { column => 'contact_id' },
        tenant       => $office->{tenant},
        capabilities => $office->{capabilities},
        domains      => \@other_domains,
        others       => $office->{others},
    );
    is_deeply(
        $d_open,
        { lookup => { search => JSON::PP::true, domain => 'contacts' } },
        'describe exposes lookup.domain when caller may use both domains'
    );

    my $jobs_only = $callers->{jobs_only};
    my $d_denied = Selecto::Lookup->describe(
        $domain,
        { column => 'contact_id' },
        tenant       => $jobs_only->{tenant},
        capabilities => $jobs_only->{capabilities},
        domains      => \@other_domains,
        others       => $jobs_only->{others},
    );
    is( $d_denied, undef, 'describe hides lookup and domain name when caller lacks access to other domain' );

    my $d_bad = Selecto::Lookup->describe(
        $domain,
        { column => 'listed_id' },
        tenant       => $office->{tenant},
        capabilities => $office->{capabilities},
        domains      => \@other_domains,
        others       => $office->{others},
    );
    is( $d_bad, undef, 'describe hides lookup when target domain chains to a third domain' );
}

done_testing;
