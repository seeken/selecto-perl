use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use DBI              ();
use Scalar::Util     qw(blessed);
use Selecto;
use Selecto::Domain;
use Selecto::Domain::SchemaV2;
use Selecto::Engine;
use Selecto::Expression;

# A joined table says that all tenants share it with "tenant_field": false. One that says
# nothing counts as shared too, and the check lists it.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $json = Cpanel::JSON::XS->new->utf8->canonical;
open my $in, '<:raw', 't/fixtures/tenant_undeclared_cases.json' or die $!;
my $cases = $json->decode( do { local $/; scalar <$in> } )->{cases};
my %of    = map { ( $_->{id} => $_ ) } @$cases;
my $copy  = sub { return $json->decode( $json->encode( $_[0] ) ) };

for my $case ( grep { $_->{expect} eq 'loads' } @$cases ) {
    my $migrated = Selecto::Domain::SchemaV2->migrate( $copy->( $case->{document} ) )->{document};
    for my $form ( [ 'version 1', $case->{document} ], [ 'version 2', $migrated ] ) {
        my ( $name, $document ) = @$form;
        my $result = Selecto::Domain->check($document);
        is_deeply $result->{errors}, [], "$case->{id}, $name: loads";
        my @found = grep { $_->{code} =~ /\A(?:tenant_undeclared|possible_tenant_field)\z/ } @{ $result->{warnings} };
        is_deeply [ map { { code => $_->{code}, path => $_->{path} } } @found ], $case->{warnings}, "$case->{id}, $name: the warnings";

        # What the domain says stays in its own document.
        my $domain = Selecto::Domain->parse($document);
        my %said   = ( as_document => $domain->as_document, contract_json => $domain->contract_json );
        for my $way ( sort keys %said ) {
            my $schemas = $document->{schemas};
            is_deeply { map { ( $_ => $said{$way}{schemas}{$_}{tenant_field} ) } keys %$schemas },
              { map { ( $_ => $schemas->{$_}{tenant_field} ) } keys %$schemas }, "$case->{id}, $name: $way keeps the word";
        }
        is_deeply [ grep { $_->{code} eq 'tenant_undeclared' } @{ Selecto::Domain->check( $said{as_document} )->{warnings} } ],
          [ grep { $_->{code} eq 'tenant_undeclared' } @found ], "$case->{id}, $name: and its check says the same";
    }
}

# Every table without a tenant column says so, or none: the queries are the same.
subtest 'the same SQL' => sub {
    my $E    = 'Selecto::Expression';
    my $says = sub {
        my ( $id, $word ) = @_;
        my $document = $copy->( $of{$id}{document} );
        for my $schema ( values %{ $document->{schemas} } ) {
            next if $schema->{tenant_field} || $schema->{source_table} eq 'lines';
            $word ? ( $schema->{tenant_field} = Cpanel::JSON::XS::false() ) : delete $schema->{tenant_field};
        }
        $document->{joins} = { map { ( $_ => { type => 'left' } ) } keys %{ $document->{source}{associations} } };
        $document->{joins}{product}{joins} = { brand => { type => 'left' } } if $document->{schemas}{brand};
        $document->{joins}{lines}{joins}   = { product => { type => 'left' } } if $document->{schemas}{line};
        $document->{retarget}              = { targets => { product => {} } } if $document->{source}{associations}{product};
        return Selecto::Domain->parse($document);
    };
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    my %queries = (
        'tables further away' => [
            sub { $_[0]->select( 'id', 'product.name', 'product.brand.name' ) },
            sub { $_[0]->select('id')->where( $E->exists( 'product', $E->eq( name => 'pen' ) ) ) },
            sub { $_[0]->select( 'product.brand.name', $E->count->as('n') )->group_by('product.brand.name') },
            sub { $_[0]->retarget('product')->select('name') },
        ],
        'a join table and its target that say nothing' => [
            sub { $_[0]->select( 'id', $E->related_collection( 'tags', ['name'] )->as('tags') ) },
            sub { $_[0]->select('id')->where( $E->exists( 'tags', $E->eq( name => 'new' ) ) ) },
        ],
        'owned rows, and what they lead to' => [
            sub { $_[0]->select( 'id', $E->related_collection( 'lines', ['id'] )->as('lines') ) },
            sub { $_[0]->select('id')->where( $E->exists('lines') ) },
        ],
    );
    for my $id ( sort keys %queries ) {
        for my $scope ( { tenant => 7 }, undef ) {
            my @engines = map {
                Selecto::Engine->new( domain => $says->( $id, $_ ), adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
                    $scope ? ( scope => $scope ) : () )
            } 0, 1;
            my $count = 0;
            for my $build ( @{ $queries{$id} } ) {
                my ( $without, $with ) = map {
                    my $engine   = $_;
                    my $compiled = eval { $engine->compile( $build->( $engine->query ) ) };
                    $compiled ? { sql => $compiled->{sql}, params => $compiled->{params} } : blessed($@) ? { code => $@->code } : die $@;
                } @engines;
                my $about = "$id " . ++$count . ( $scope ? ', tenant 7' : ', no tenant' );
                ok $with->{sql} || !$scope, "$about: is sent" or diag explain $with;
                is_deeply $with, $without, $about;
            }
        }
    }
};

subtest 'an overlay' => sub {
    my $domain = Selecto::Domain->parse( $of{'a joined table that all tenants share'}{document} );
    my $named  = Selecto::Domain->compose( $domain, { name => 'Other' } );
    is_deeply $named->as_document->{schemas}{product}{tenant_field}, Cpanel::JSON::XS::false(), 'keeps the word';
    ok !eval {
        Selecto::Domain->compose( $domain, { source => { associations => { product => { cardinality => 'one', ownership => 'owned' } } } } );
    }, 'and what is added to it may not say otherwise';
    ok blessed($@) && $@->isa('Selecto::Error'), 'as a refusal';
};

done_testing;
