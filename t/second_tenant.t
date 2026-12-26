use 5.034;
use strict;
use warnings;
use Test::More;
use FindBin ();
use lib "$FindBin::Bin/lib";
use JSON::PP            ();
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();
use TestDatabases       ();

# A host that limits a read to a tenant and a site shows rows of that site only, from
# every joined table that has the column. The cases are the same in every runtime.
my $E     = 'Selecto::Expression';
my $cases = do {
    open my $file, '<:raw', "$FindBin::Bin/fixtures/second_tenant_cases.json" or die $!;
    local $/;
    JSON::PP->new->decode(<$file>);
};
my $domain = Selecto::Domain->parse( $cases->{domain} );

my ( $tenant, $site ) = ( $E->eq( tenant_id => 7 ), $E->eq( site_id => 70 ) );
my @hosts = (
    [ 'tenant and site', 'tenant and site', undef, $E->all( $tenant, $site ) ],
    [ "the engine's tenant, a site", 'tenant and site', 7,     $site ],
    [ 'a list of sites',             'tenant and site', 7,     $E->in( site_id => [70] ) ],
    [ 'tenant only',                 'tenant only',     undef, $tenant ],
);
my %reads = (
    customer             => sub { $_[0]->select( 'id', 'customer.name' ) },
    'has a customer'     => sub { $_[0]->select('id')->where( $E->exists('customer') ) },
    "customer's name is" => sub { $_[0]->select('id')->where( $E->eq( 'customer.name' => 'other site' ) ) },
    line                 => sub { $_[0]->select( 'id', 'lines.id' ) },
    lines => sub { $_[0]->select( 'id', $E->related_rows( 'lines', ['id'] )->as('lines') )->where( $E->eq( id => 2 ) ) },
    customers => sub { $_[0]->where( $E->gt( id => 0 ) )->retarget('customer')->select('id') },
    agent     => sub { $_[0]->select( 'id', 'customer.agent.name' ) },
    'has a customer whose agent is' =>
      sub { $_[0]->select('id')->where( $E->exists( 'customer', $E->eq( 'agent.name' => 'other site' ) ) ) },
    'customers and agents' => sub { $_[0]->where( $E->gt( id => 0 ) )->retarget('customer')->select( 'id', 'agent.name' ) },
    depot       => sub { $_[0]->select( 'id', 'depot.name' ) },
    destination => sub { $_[0]->select( 'id', 'destination.name' ) },
    tags        => sub { $_[0]->select( 'id', 'tags.name' ) },
);

my $json = JSON::PP->new->canonical->allow_nonref;
my $text = sub {
    return join ' ', sort map {
        ( my $row = $json->encode( [ map { defined && !ref && /\A[\[{]/ ? $json->decode($_) : $_ } @$_ ] ) ) =~
          s/"(\d+)"/$1/g;
        $row
    } @{ $_[0] };
};
for my $name ( TestDatabases::names() ) {
    my $dbh  = TestDatabases::connect_to($name);
    my @drop = map { "DROP TABLE IF EXISTS $_" } @{ $cases->{tables} };
    $dbh->do($_) for @drop, @{ $cases->{setup} };
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
    for my $host (@hosts) {
        my ( $label, $limited, $engine_tenant, $limit ) = @$host;
        my $engine = Selecto::Engine->new(
            domain => $domain->with_required_predicate($limit), adapter => $adapter,
            defined $engine_tenant ? ( scope => { tenant => $engine_tenant } ) : () );
        for my $what ( sort keys %{ $cases->{reads} } ) {
            my $got = eval { $text->( $engine->all( $reads{$what}->( Selecto::Query->new ) )->{rows} ) } // "$@";
            is $got, $text->( $cases->{reads}{$what}{$limited} ), "$name: $label, $what";
        }
    }

    # A row that no order leads to has no order that is limited: it is not shown at all.
    for my $join ( grep { $adapter->supports("${_}_join") } sort keys %{ $cases->{outer} } ) {
        my $outer = JSON::PP->new->decode( JSON::PP->new->encode( $cases->{domain} ) );
        $outer->{joins}{customer}{type} = $join;
        for my $host (@hosts) {
            my ( $label, $limited, $engine_tenant, $limit ) = @$host;
            my $engine = Selecto::Engine->new(
                domain  => Selecto::Domain->parse($outer)->with_required_predicate($limit),
                adapter => $adapter,
                defined $engine_tenant ? ( scope => { tenant => $engine_tenant } ) : () );
            my $got = eval { $text->( $engine->all( $reads{customer}->( Selecto::Query->new ) )->{rows} ) } // "$@";
            is $got, $text->( $cases->{outer}{$join}{$limited} ), "$name: $label, $join join";
        }
    }
    $dbh->do($_) for @drop;
    $dbh->disconnect;
}

done_testing;
