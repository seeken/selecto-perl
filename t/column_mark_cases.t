use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Scalar::Util qw(blessed);

BEGIN {
    plan skip_all => 'DBD::SQLite not installed'
      unless eval { require DBI; require DBD::SQLite; 1 };
}
use Selecto;
use Selecto::API                ();
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer      ();
use Selecto::Domain             ();
use Selecto::Engine             ();

# A hidden, internal or redacted mark in the domain's own columns withholds one path
# from the API, the Explorer and the catalogs, as the same name in redact_fields does.
# Servers in other languages run the same cases. GET /domain gives the full contract
# to a host that is authorized to read it, so domain.document is not among these.

my $json  = JSON::PP->new->canonical->allow_nonref;
my $cases = do {
    open my $file, '<:raw', 't/fixtures/column_mark_cases.json' or die $!;
    local $/;
    JSON::PP::decode_json(<$file>);
};
my $document = sub {
    my ( $name, %changes ) = @_;
    return dclone( {
        domain_version => '1.0.0', domain_fingerprint => 'sha256:marks',
        %{ $cases->{base} }, %{ $cases->{domains}{$name} }, %changes
    } );
};

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
my %tables = (
    cm_customers => 'id INTEGER, email TEXT, partner_id INTEGER',
    cm_items     => 'id INTEGER, order_id INTEGER, cost INTEGER, sku TEXT',
    cm_orders    => 'id INTEGER, title TEXT, note TEXT, buyer_id INTEGER, seller_id INTEGER',
);
for my $table ( sort keys %tables ) {
    $dbh->do("CREATE TABLE $table ($tables{$table})");
    $dbh->do( "INSERT INTO $table VALUES (" . join( ',', map { '?' } @$_ ) . ')', undef, @$_ )
      for @{ $cases->{rows}{$table} };
}

my %requests = (
    select    => '{"select":["id","$"]}',
    filter    => '{"select":["id"],"filters":[{"field":"$","op":"eq","value":"x"}]}',
    sort      => '{"select":["id"],"order_by":[{"field":"$","direction":"asc"}]}',
    group     => '{"select":["$",{"aggregate":"count","alias":"n"}],"group_by":["$"]}',
    aggregate => '{"select":[{"aggregate":"max","field":"$","alias":"n"}]}',
    related   => '{"select":["id",["$"]]}',
);
my $names = sub {
    my ( $value, $field ) = @_;
    my $text = ref($value) ? $json->encode($value) : $value;
    return $text =~ /(?<![\w.])\Q$field\E(?![\w.])/ ? 'open' : 'not_listed';
};

# open, not_listed, or the refusal.
my $answer = sub {
    my ( $domain, $surface, $field ) = @_;
    my $engine = Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );
    my ( $kind, $use ) = split /\./, $surface;
    my $explorer = Selecto::API::Explorer->new( base_path => '/x', id => 'orders', publication => 'v1',
        clock => '2026-05-10T02:00:00Z' );
    my $features = $explorer->features($engine);
    return $names->( $features, $field ) if $surface eq 'explorer.list';
    return $names->( $domain->resolve_term($field), $field ) if $surface eq 'catalog.list';
    if ( $surface eq 'api.list' ) {
        my $api = Selecto::API->new( domain => $domain, base_path => '/orders' );
        return $names->(
            $api->request( { method => 'GET', path => '/orders/openapi.json' }, {} )->{body}, $field );
    }
    my $query =
      $surface eq 'api.exists'
      ? do {
        my ( $path, $name ) = split /\./, $field;
        { select => ['id'], filters => [ [ 'exists', $path, [ 'eq', $name, 5 ] ] ] };
      }
      : $json->decode( $requests{$use} =~ s/\$/$field/gr );
    my $error;
    if ( $kind eq 'api' ) {
        my $handler = Selecto::API::EngineHandler->new( aggregate_selections => 1 );
        return 'open' if eval { $handler->query( $engine, $query ); 1 };
        $error = $@;
        $error = blessed($error) && $error->isa('Selecto::Error')
          ? { code => $error->code, message => $error->message, details => $error->details } : "died: $error";
    }
    else {
        my $response = $explorer->request( $engine, {
            method => 'POST', path => '/x/explorer-query', content_type => 'application/json',
            body   => {
                format   => 'selecto.explorer-query', format_version => 1, request_id => 'r',
                domain   => { fingerprint => $features->{domain}{fingerprint} },
                features => { revision => $features->{revision} }, query => $query,
            },
        } );
        return 'open' if $response->{status} == 200;
        $error = { status => $response->{status}, %{ $json->decode( $response->{body} )->{error} } };
    }
    return $json->encode($error);
};

my ( %run, %skipped );
for my $case ( @{ $cases->{cases} } ) {
    my ( $id, $surface, $field, $expected ) = @{$case}{qw(id surface field expected)};
    if ( $surface !~ /\A(?:load|api|explorer|catalog)\b/ ) { $skipped{$surface}++; next }
    $run{$surface}++;
    if ( $expected eq 'invalid_redact_field' ) {
        my ($name) = keys %{ $cases->{domains}{ $case->{domain} }{columns} };
        for my $strict ( 0, 1 ) {
            is( eval { Selecto::Domain->parse( $document->( $case->{domain} ), strict => $strict ); 'loads' },
                undef, "$id, strict $strict" );
            is( $@->message, "columns names $name, which is not a declared field path", 'as a wrong name in redact_fields' );
            is_deeply( [ $@->code, $@->details ],
                [ 'invalid_domain', { path => [ 'columns', $name ], entry => $name } ], 'with its place' );
        }
        next;
    }
    my $domain = eval { Selecto::Domain->parse( $document->( $case->{domain} ), strict => 1 ) };
    ok( $domain, "$id: the domain loads" ) or diag $@;
    next if !$domain || $surface eq 'load';
    my $got = $answer->( $domain, $surface, $field );
    if ( $surface =~ /\Aexplorer/ && $field =~ /\..*\./ ) {

        # The Explorer offers the fields of direct associations only.
        like( $got, $surface eq 'explorer.list' ? qr/\Anot_listed\z/ : qr/"code":"(?:invalid|hidden)_field"/, $id );
    }
    elsif ( $expected eq 'refused' ) {
        my $listed = Selecto::Domain->parse(
            { %{ $document->('none') }, redact_fields => [$field] }, strict => 1 );
        is( $got, $answer->( $listed, $surface, $field ), "$id, as redact_fields answers" );
        like( $got, $surface eq 'api.exists' ? qr/unavailable field/ : qr/"code":"hidden_field"/, "$id is refused" );
    }
    else { is( $got, $expected, $id ) }
}
cmp_ok( $run{$_} // 0, '>', 10, "$_ ran" ) for qw(api.select api.aggregate explorer.sort explorer.aggregate catalog.list);
diag 'other surfaces: ' . join ' ', sort keys %skipped if $ENV{TEST_VERBOSE};
done_testing;
