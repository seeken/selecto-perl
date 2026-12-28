use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Mojo::URL ();
use Selecto;
use Selecto::API::Explorer;

# The Explorer names a field by the full path of its associations. Runtimes in
# other languages run the same cases.

eval { require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite required';
my $json  = JSON::PP->new->canonical->allow_nonref;
my $cases = do {
    open my $file, '<', 't/fixtures/explorer_path_cases.json' or die $!;
    local $/;
    $json->decode(<$file>);
};

sub engine {
    my ( $document, $kind, $dbh ) = @_;
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse( $document, strict => 1 ),
        adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ),
    );
}

sub explorer {
    return Selecto::API::Explorer->new( id => 'orders', publication => 'v1', clock => '2026-03-01T12:00:00Z', @_ );
}

sub ask {
    my ( $explorer, $engine, $query ) = @_;
    my $response = $explorer->request(
        $engine,
        {
            method => 'POST', path => $explorer->base_path . '/explorer-query',
            content_type => 'application/json', accept => 'application/json',
            body => { format => 'selecto.explorer-query', format_version => 1, query => $query },
        }
    );
    my $body = $json->decode( $response->{body} );
    return $response->{status} == 200 ? $body->{data}{rows} : [ $response->{status}, $body->{error}{code} ];
}

sub paths { return [ sort map { $_->{path} } @{ $_[0] } ] }
sub rows { my ( $rows, $ordered ) = @_; my @rows = map { $json->encode($_) } @$rows; return $ordered ? \@rows : [ sort @rows ] }

sub exercise {
    my ( $kind, $dbh ) = @_;
    for my $table ( sort keys %{ $cases->{tables} } ) {
        $dbh->do("CREATE TEMP TABLE $table ($cases->{tables}{$table})");
        $dbh->do( "INSERT INTO $table VALUES (" . join( ', ', map { !defined($_) ? 'NULL' : /\A\d+\z/ && $table ne 'ep_contacts' ? $_ : $dbh->quote($_) } @$_ ) . ')' )
          for @{ $cases->{rows}{$table} };
    }
    my $engine   = engine( $cases->{domain}, $kind, $dbh )->with_scope( tenant => 7 );
    my $features = explorer()->features($engine);
    is_deeply paths( $features->{fields} ), $cases->{listed}, 'the list names the full paths';
    is_deeply { map { ( $_->{path} => paths( $_->{fields} ) ) } @{ $features->{retargets} } },
      $cases->{retargets}, 'so does the list of each target';
    for my $case ( @{ $cases->{cases} } ) {
        my $answer = ask( explorer(), $engine, $case->{query} );
        my $label  = $json->encode( $case->{query} );
        if   ( $case->{refused} ) { is_deeply $answer, $case->{refused}, $label }
        else { is_deeply rows( $answer, $case->{ordered} ), rows( $case->{rows}, $case->{ordered} ), $label }
    }
    my $narrow = explorer( field_policy => { id => {}, 'customer.region.country.name' => {} } );
    is_deeply paths( $narrow->features($engine)->{fields} ), [qw(customer.region.country.name id)],
      'a field policy names each path that callers may use';
    is_deeply ask( $narrow, $engine, { select => [ 'id', 'customer.region.name' ] } ), [ 403, 'hidden_field' ],
      'and withholds the others';
    return;
}

subtest 'SQLite' => sub {
    exercise( 'sqlite', DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) );
};

subtest 'PostgreSQL' => sub {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL not set' unless $url;
    plan skip_all => 'DBD::Pg required' unless eval { require DBD::Pg; 1 };
    my $parsed = Mojo::URL->new($url);
    exercise(
        'postgresql',
        DBI->connect(
            'dbi:Pg:host=' . $parsed->host . ';port=' . $parsed->port . ';dbname=' . substr( $parsed->path, 1 ),
            $parsed->username, $parsed->password, { RaiseError => 1, PrintError => 0 }
        )
    );
};

sub relation {
    my ( $table, $targets, @more ) = @_;
    my @fields = ( qw(id name), ( map { "${_}_id" } sort keys %$targets ), @more );
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => \@fields,
        columns => {
            map { ( $_ => { type => $_ eq 'name' ? 'string' : 'integer' } ) } @fields,
        },
        associations => {
            map { ( $_ => { to => $targets->{$_}, on => { "${_}_id" => 'id' }, join => 'left', cardinality => 'one' } ) }
              keys %$targets,
        },
    };
}

# 102 fields of the source, 4 of each of its 100 associations, and the 4 of each
# table beyond while they fit.
subtest 'the list ends at 1,000 fields, and a query may name the others' => sub {
    my @names  = map { sprintf 'a%03d', $_ } 0 .. 99;
    my $engine = engine(
        {
            schema_version => 3,
            domain_version => '1.0.0',
            name => 'Wide',
            source => relation( 'wide', { map { ( $_ => $_ ) } @names } ),
            schemas => {
                leaf => relation( 'leaf', {}, qw(size weight) ),
                map { ( $_ => relation( $_, { left => 'leaf', right => 'leaf' } ) ) } @names,
            },
        },
        'sqlite',
        DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
    );
    my %listed = map { ( $_->{path} => 1 ) } @{ explorer()->features($engine)->{fields} };
    is scalar( keys %listed ), 998;
    ok $listed{'a099.name'} && !$listed{'a099.right.name'};
    my $error = sub {
        my ($field) = @_;
        return eval {
            explorer()->prepare( $engine, { format => 'selecto.explorer-query', format_version => 1, query => { select => [ 'id', $field ] } } );
            1;
        } ? '' : ref($@) ? $@->code : $@;
    };
    is $error->('a099.right.name'),    '';
    is $error->('a099.right.nothing'), 'invalid_field';
};

done_testing;
