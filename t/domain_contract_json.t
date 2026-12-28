use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Selecto::Domain;
use Selecto::Expression;
use Selecto ();
use DBI ();

my $json = JSON::PP->new->canonical;

sub relation {
    my ( $table, %extra ) = @_;
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [qw(id label site_id)],
        columns      => {
            id      => { type => 'integer' },
            label   => { type => 'string' },
            site_id => { type => 'integer' },
        },
        %extra,
    };
}

sub base {
    return {
        schema_version => 3,
        name           => 'Synthetic_items',
        label          => 'Synthetic items',
        source         => relation('contract_items'),
    };
}

sub roundtrip {
    my ( $raw, $name ) = @_;
    my $domain = Selecto::Domain->parse( $raw, strict => 1 );
    my $data   = $domain->contract_json;
    is( $json->encode($data), $json->encode( $domain->contract_json ), "$name encodes identically twice" );
    my $copy = Selecto::Domain->parse( $json->decode( $json->encode($data) ), strict => 1 );
    is( $json->encode( $copy->contract_json ), $json->encode( $domain->contract_json ), "$name export is idempotent" );
    is( $copy->fingerprint, $domain->fingerprint, "$name roundtrip preserves RFC 8785 fingerprint" );
    for my $field ( keys %{ $raw->{source}{columns} } ) {
        is( $copy->field_is_public($field), $domain->field_is_public($field), "$name preserves visibility of $field" );
    }
    for my $join ( keys %{ $raw->{source}{associations} // {} } ) {
        my $schema = $raw->{source}{associations}{$join}{to};
        next if ref($schema) || $schema eq 'source';
        for my $field ( keys %{ $raw->{schemas}{$schema}{columns} } ) {
            is(
                $copy->field_is_public("$join.$field"),
                $domain->field_is_public("$join.$field"),
                "$name preserves joined visibility of $join.$field"
            );
        }
    }
    $data->{name} = 'Changed_copy';
    is( $domain->name, 'Synthetic_items', "$name returns a detached copy" );
    return $domain;
}

subtest 'unknown top-level keys fail closed' => sub {
    my $raw = base();
    $raw->{synthetic_unknown} = {};
    eval { Selecto::Domain->parse( $raw, strict => 1 ) };
    is( $@->code, 'unknown_domain_key', 'unknown top-level key refused' );
};

subtest 'boolean positions preserve types and omit trusted host scope' => sub {
    my $raw = base();
    $raw->{source}{columns}{label} = {
        type         => 'string',
        hidden       => JSON::PP::true,
        nullable     => JSON::PP::true,
        filterable   => JSON::PP::false,
        selectable   => JSON::PP::true,
        sortable     => JSON::PP::true,
        groupable    => JSON::PP::true,
        aggregatable => JSON::PP::false,
    };
    $raw->{annotations} = {
        custom => { number => 17, fraction => 1.25, fraction_string => '1.25', string => '17', hidden => '1' },
    };
    my $domain = roundtrip( $raw, 'flags' );
    my $data   = $domain->contract_json;
    for my $key (qw(hidden nullable filterable selectable sortable groupable aggregatable)) {
        ok( JSON::PP::is_bool( $data->{source}{columns}{label}{$key} ), "$key is JSON boolean" );
    }
    like( $json->encode($data), qr/"number":17/,               'number stays numeric' );
    like( $json->encode($data), qr/"string":"17"/,             'string stays string' );
    like( $json->encode($data), qr/"fraction":1\.25/,          'fraction stays numeric' );
    like( $json->encode($data), qr/"fraction_string":"1\.25"/, 'numeric-looking fraction stays a string' );
    is( $data->{annotations}{custom}{hidden}, '1', 'arbitrary annotation data named hidden stays a string' );

    my $scoped = $domain->with_required_predicate( Selecto::Expression->eq( 'id', 93271 ) );
    is( $json->encode( $scoped->contract_json ), $json->encode( $domain->contract_json ), 'required predicate omitted from export' );
    unlike( $json->encode( $scoped->contract_json ), qr/93271|required_predicate/, 'trusted scope never serialized' );

    my $tenanted = base();
    $tenanted->{source}{rows} = { tenant => 'site_id' };
    my $td  = Selecto::Domain->parse($tenanted);
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', undef, undef, { RaiseError => 1, PrintError => 0 } );
    my $engine = Selecto::Engine->new( domain => $td, adapter => Selecto->adapter( 'sqlite', dbh => $dbh ) )
      ->with_scope( tenant => 'private-scope-value' );
    unlike( $json->encode( $engine->read_domain->contract_json ), qr/private-scope-value|required_predicate/, 'engine tenant omitted from export' );
    $dbh->disconnect;
};

subtest 'write and action boolean flags round trip cleanly' => sub {
    my $raw = base();
    $raw->{source}{columns}{label}{write} = ['update'];
    $raw->{writes} = {
        update => { bulk => JSON::PP::false, require_filter => JSON::PP::true },
    };
    $raw->{actions} = {
        inspect => {
            inputs => { note => { type => 'string', required => JSON::PP::true } },
            update => { label => [ 'input', 'note' ] },
        },
    };
    my $d = roundtrip( $raw, 'write and action flags' );
    my $c = $d->contract_json;
    ok( JSON::PP::is_bool( $c->{actions}{inspect}{inputs}{note}{required} ), 'action input required preserved' );
    ok( JSON::PP::is_bool( $c->{writes}{update}{bulk} ),                     'write bulk preserved' );
    ok( JSON::PP::is_bool( $c->{writes}{update}{require_filter} ),           'write require_filter preserved' );
};

for my $type (qw(left inner right full)) {
    subtest "$type join shape round trip" => sub {
        my $raw = base();
        $raw->{schemas}{sites} = relation('contract_sites');
        $raw->{source}{associations}{site} = {
            to          => 'sites',
            on          => { site_id => 'id' },
            cardinality => 'one',
            join        => $type,
        };
        roundtrip( $raw, $type );

        $raw->{schemas}{areas} = relation('contract_areas');
        $raw->{schemas}{sites}{associations}{area} = {
            to          => 'areas',
            on          => { site_id => 'id' },
            cardinality => 'one',
            join        => 'inner',
        };
        roundtrip( $raw, "$type nested association" );

        # right and full joins take a direct association only (not through or lateral_lookup)
        my $direct_only = $type eq 'right' || $type eq 'full';
        $raw->{schemas}{bridges} = {
            source_table => 'contract_bridges',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id      => { type => 'integer' },
                item_id => { type => 'integer' },
                site_id => { type => 'integer' },
            },
        };
        my $through_raw = dclone($raw);
        delete $through_raw->{source}{associations}{site}{on};
        $through_raw->{source}{associations}{site}{through} = {
            schema => 'bridges',
            from   => { id => 'item_id' },
            to     => { site_id => 'id' },
        };
        if ($direct_only) {
            ok( !eval { Selecto::Domain->parse( $through_raw, strict => 1 ); 1 }, "$type through association refuses" );
        }
        else {
            roundtrip( $through_raw, "$type through association" );
        }

        my $lookup_raw = dclone($raw);
        $lookup_raw->{source}{associations}{site}{join_strategy} = 'lateral_lookup';
        if ($direct_only) {
            ok( !eval { Selecto::Domain->parse( $lookup_raw, strict => 1 ); 1 }, "$type lateral_lookup refuses" );
        }
        else {
            roundtrip( $lookup_raw, "$type lateral_lookup association" );
        }
    };
}

subtest 'inline values derived table and annotations round trip' => sub {
    my $raw = base();
    $raw->{schemas}{sites} = {
        primary_key => 'id',
        columns     => {
            id      => { type => 'integer' },
            label   => { type => 'string' },
            site_id => { type => 'integer' },
        },
        values => [ { id => 7, label => '007', site_id => 8 } ],
    };
    $raw->{source}{associations}{site} = {
        to          => 'sites',
        on          => { site_id => 'id' },
        cardinality => 'one',
        join        => 'left',
    };
    $raw->{source}{columns}{label}{text_case} = 'uppercase';
    $raw->{pagination} = { default_limit => 20, max_limit => 100 };
    $raw->{annotations} = { ui => { number => 5, text => '5' } };
    my $domain = roundtrip( $raw, 'inline values and metadata' );
    like( $json->encode( $domain->contract_json->{schemas}{sites}{values} ),
        qr/"id":7,"label":"007","site_id":8/, 'inline numeric and string cell types survive export' );

    # Annotations do not affect the RFC 8785 fingerprint
    my $without_ann = dclone($raw);
    delete $without_ann->{annotations};
    is( $domain->fingerprint, Selecto::Domain->parse($without_ann)->fingerprint,
        'annotations are excluded from RFC 8785 fingerprint' );
};

done_testing;
