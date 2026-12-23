use 5.034;
use strict;
use warnings;
use FindBin      qw($Bin);
use JSON::PP     ();
use Storable     qw(dclone);
use Scalar::Util qw(refaddr);
use Test::More;
use DBI;
use lib "$Bin/lib";
use TestSelecto;
use Selecto;
use Selecto::PostgreSQL;
use Selecto::SQLite;
use Selecto::API::EngineHandler;
use Selecto::API::Explorer;
use Selecto::API::RemoteQuery;
use Selecto::CannedPage;
use Selecto::Domain::DSL;

# The cases hold for every runtime. "set" replaces members of the domain.
open my $file, '<', "$Bin/fixtures/path_aliases.json" or die $!;
my $CASES = JSON::PP->new->utf8->decode( do { local $/; <$file> } );
my $X     = 'Selecto::Expression';

sub contract {
    my (%set) = @_;
    my $domain = dclone( $CASES->{domain} );
    for my $path ( keys %set ) {
        my @steps = split m{/}, $path;
        my $last  = pop @steps;
        my $at    = $domain;
        $at = $at->{$_} //= {} for @steps;
        if   ( defined $set{$path} ) { $at->{$last} = dclone( \$set{$path} )->$* }
        else                         { delete $at->{$last} }
    }
    return $domain;
}

sub domain { return Selecto::Domain->parse( contract(@_) ) }

sub refusal {
    my ($code) = @_;
    return eval { $code->(); 1 } ? undef : $@;
}

sub database {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:',
        '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_)
      for 'CREATE TABLE tickets (id INTEGER PRIMARY KEY, assignee_id INTEGER)',
'CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, manager_id INTEGER)',
      q{INSERT INTO people VALUES (1,'Ann',NULL),(2,'Bo',1),(3,'Cy',2)},
      'INSERT INTO tickets VALUES (1,2),(2,3),(3,1)';
    return $dbh;
}

sub engine {
    my ( $domain, %options ) = @_;
    return Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( sqlite => ( dbh => database() ) ),
        %options
    );
}

subtest 'an alias that could mean something else refuses the domain' => sub {
    ok( domain(), 'the domain of the cases loads' );
    for my $case ( @{ $CASES->{refused} } ) {
        my $raw   = contract( %{ $case->{set} } );
        my $error = refusal( sub { Selecto::Domain->parse($raw) } );
        subtest $case->{name} => sub {
            isa_ok( $error, 'Selecto::Error' ) or return diag $error;
            is( $error->code, 'invalid_domain', 'code' );
            is( $error->details->{reason}, $case->{reason}, 'reason' )
              or diag $error->message;
            ok(
                (
                    grep { $_->{code} eq $case->{reason} }
                      @{ Selecto::Domain->check($raw)->{errors} }
                ),
                'check reports it'
            );
        };
    }
    for my $case ( @{ $CASES->{accepted} } ) {
        is( refusal( sub { domain( %{ $case->{set} } ) } ),
            undef, "accepted: $case->{name}" );
    }
};

subtest 'an alias is the full path under another name' => sub {
    my $engine = engine( domain() );
    my $build  = sub {
        my ($path) = @_;
        my $name = "$path.name";
        return $engine->query->select( 'id', $name,
            $X->coalesce( $X->field($name), $X->literal('-') )->as('either') )
          ->where(
            $X->any(
                [
                    $X->eq( $name, 'Ann' ),
                    $X->not( $X->is_null("$path.manager.name") )
                ]
            )
        )->order_by( $name, 'desc' );
    };
    my $short = $build->('manager');
    my $full  = $build->('assignee.manager');
    is( $engine->compile($short)->sql, $engine->compile($full)->sql, 'SQL' );
    my $result = $engine->all($short);
    is_deeply( $result, $engine->all($full), 'rows' );
    is( $result->{columns}[1], 'assignee.manager.name',
        'the result has the full path' );
    is(
        $engine->compile(
            $engine->query->select('manager.name')->group_by('manager.name')
        )->sql,
        $engine->compile(
            $engine->query->select('assignee.manager.name')
              ->group_by('assignee.manager.name')
        )->sql,
        'groups'
    );
    is( $engine->validate_query($short) ? 1 : 0, 1, 'the query is valid' );
    is_deeply( $engine->query_filters($short), $engine->query_filters($full),
        'filters' );

    my $code = sub {
        my ( $on, $name ) = @_;
        my $error =
          refusal( sub { $on->compile( $on->query->select($name) ) } );
        return $error && $error->code;
    };
    is( $code->( $engine, 'manager' ), 'unknown_field',
        'an alias alone names no field' );
    is( $code->( $engine, 'Manager.name' ),
        'unknown_association', 'an alias has its case' );
    is(
        $code->( engine( domain( path_aliases => undef ) ), 'manager.name' ),
        'unknown_association',
        'the name means nothing without the alias'
    );
};

subtest 'every place that takes a name' => sub {
    my $domain = domain(
        'schemas/people/fields'       => [qw(id name manager_id data tags)],
        'schemas/people/columns/data' => { type => 'jsonb' },
        'schemas/people/columns/tags' => { type => 'array', items => 'string' },
    );
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto::PostgreSQL->new( dbh => TestSelecto::DBH->new )
    );
    my $query = sub { $engine->query->select( 'id', @_ ) };
    my %place = (
        cte => sub {
            $engine->query->with_cte(
                led => $domain,
                $query->("$_[0].name"),
                join => { owner_key => 'id', related_key => 'id' }
            )->select( 'id', 'led.id' );
        },
        'lateral join' => sub {
            $engine->query->lateral_join(
                led => $domain,
                $query->( $X->field("$_[0].id")->as('lead') ),
                correlations => { id => 'id' }
            )->select( 'id', 'led.lead' );
        },
        union => sub {
            $query->("$_[0].name")
              ->union_all( $domain, $query->("$_[0].name") )
              ->order_by("$_[0].name");
        },
        quantified => sub {
            my ($path) = @_;
            $query->()->where(
                $X->compare_any(
                    'eq', "$path.id",
                    sub { $_[0]->query->select("$path.id") }
                )
            );
        },
        exists => sub {
            $query->()->where(
                $X->exists( "$_[0].manager", $X->eq( 'name', 'Ann' ) ) );
        },
        window => sub {
            $query->(
                $X->window(
                    'sum', "$_[0].id",
                    partition_by => ["$_[0].name"],
                    order_by     => [ [ "$_[0].id", 'desc' ] ]
                )->as('total')
            );
        },
        value => sub {
            $query->(
                $X->value(
                    [
                        'case',
                        [
                            [
                                'and',
                                [ 'eq', "$_[0].name", [ 'field', 'assignee.name' ] ],
                                [ 'not', [ 'in', "$_[0].id", [1] ] ],
                                [ 'exists', $_[0] ]
                            ],
                            [ 'field', "$_[0].name" ]
                        ],
                        [ 'else', [ 'literal', 'none', 'string' ] ]
                    ]
                )->as('who')
            );
        },
        'JSON rowset' => sub {
            $engine->query->json_rowset( "$_[0].data", 'items',
                { sku => 'string' } )->select( 'id', 'items.sku' );
        },
        'array rowset' => sub {
            $engine->query->array_rowset( "$_[0].tags", 'tag' )
              ->select( 'id', 'tag.value' );
        },
        'text search' => sub {
            $query->()->where( $X->text_search( ["$_[0].name"], 'ann' ) );
        },
        rollup => sub {
            $engine->query->select( "$_[0].name",
                $X->grouping("$_[0].name")->as('total') )
              ->group_by_rollup("$_[0].name");
        },
        aggregate =>
          sub { $engine->query->select( $X->count_distinct("$_[0].id") ) },
    );
    for my $name ( sort keys %place ) {
        my ( $short, $full ) = map {
            my $statement = $engine->compile( $place{$name}->($_) );
            [ $statement->sql, $statement->params, $statement->columns ]
        } 'manager', 'assignee.manager';
        is_deeply( $short, $full, $name );
    }
    my $error = refusal(
        sub {
            $engine->compile(
                $engine->query->with_cte(
                    manager => $domain,
                    $query->(),
                    join => { owner_key => 'id', related_key => 'id' }
                )->select('manager.id')
            );
        }
    );
    is( $error && $error->code, 'invalid_query',
        'a query source cannot be named like an alias' );

    # The names of a retargeted query are those of the target.
    my $target = $engine->query->where( $X->eq( 'manager.name', 'Ann' ) )
      ->retarget('assignee')->select( 'name', 'manager.name' );
    is_deeply( $engine->compile($target)->columns,
        [ 'name', 'manager.name' ], 'retarget' );
};

subtest 'an alias keeps the limits of its path' => sub {
    my $domain = domain( redact_fields => ['assignee.manager.name'] );
    my $engine = engine($domain);
    my $seen   = sub {
        my ( $run, $name ) = @_;
        my $error = refusal( sub { $run->($name) } ) or return 'no refusal';
        return [ $error->code, $error->message, $error->details ];
    };
    my $handler = Selecto::API::EngineHandler->new;
    my %surface = (
        query => sub {
            $handler->query( $engine, { select => [ 'id', $_[0] ] } );
        },
        filter => sub {
            $handler->query(
                $engine,
                {
                    select  => ['id'],
                    filters => [ { field => $_[0], op => 'eq', value => 'Ann' } ]
                }
            );
        },
        'filter array' => sub {
            $handler->query( $engine,
                { select => ['id'], filters => [ [ 'eq', $_[0], 'Ann' ] ] } );
        },
        order => sub {
            $handler->query( $engine,
                { select => ['id'], order_by => [ { field => $_[0] } ] } );
        },
        resource => sub {
            $handler->resource( $engine, { id => 1, fields => [ $_[0] ] } );
        },
    );
    for my $name ( sort keys %surface ) {
        my $full = $seen->( $surface{$name}, 'assignee.manager.name' );
        isnt( $full, 'no refusal', "$name: the full path is hidden" );
        is_deeply( $seen->( $surface{$name}, 'manager.name' ),
            $full, "$name: so is the alias" );
    }
    my $explorer = Selecto::API::Explorer->new(
        id          => 'tickets',
        publication => 'tickets-v1',
        clock       => '2026-01-01T00:00:00Z'
    );
    my $error    = refusal(
        sub {
            $explorer->prepare(
                $engine,
                {
                    format         => 'selecto.explorer-query',
                    format_version => 1,
                    query          => { select => ['manager.name'] }
                }
            );
        }
    );
    is( $error && $error->code, 'hidden_field', 'Explorer' );
    is(
        eval { $domain->resolve('manager.name'); 1 },
        undef, 'the domain itself knows full paths only'
    );
    is( $domain->full_path('manager.name'),
        'assignee.manager.name', 'full_path gives them' );
};

subtest 'API requests' => sub {
    my $engine  = engine( domain() );
    my $handler = Selecto::API::EngineHandler->new(
        aggregate_selections => 1,
        filter_groups        => 1
    );
    my $body = sub {
        my ($path) = @_;
        return {
            select  => [ 'id', "$path.name", { field => "$path.id", alias => 'lead' } ],
            filters => [
                [ 'or', [ 'eq', "$path.name", 'Ann' ], [ 'exists', $path ] ],
                {
                    any => [
                        { field => "$path.id", op => 'eq', value => 1 },
                        { field => 'id',       op => 'eq', value => 9 }
                    ]
                }
            ],
            order_by   => [ { field => "$path.name" } ],
            row_format => 'objects'
        };
    };
    my $request = $body->('manager');
    my $result  = $handler->query( $engine, $request );
    is_deeply( $result->{rows},
        [ { id => 1, 'assignee.manager.name' => 'Ann', lead => 1 } ], 'rows' );
    is_deeply( $result, $handler->query( $engine, $body->('assignee.manager') ),
        'the same answer' );
    is_deeply( $request, $body->('manager'), 'the request is left as it was' );
    is_deeply(
        $handler->query(
            $engine,
            {
                select   => [ 'manager.name', { aggregate => 'count', alias => 'n' } ],
                group_by => ['assignee.manager.name'],
            }
        )->{columns},
        [ 'assignee.manager.name', 'n' ],
        'a group and a selection may spell it differently'
    );
    is( refusal(
            sub {
                $handler->query( $engine,
                    { select => [ 'manager.name', 'assignee.manager.name' ] } );
            }
        )->code,
        'invalid_api_query',
        'both spellings are one selection'
    );
    is_deeply( $handler->resource( $engine, { id => 1, fields => 'manager.name' } ),
        { id => 1, 'assignee.manager.name' => 'Ann' }, 'resource' );

    my $remote = Selecto::API::RemoteQuery->new->query(
        $engine,
        {
            format         => 'selecto.remote-query',
            format_version => 1,
            query          => {
                select   => [ 'id', { field => 'manager.name', alias => 'who' } ],
                filters  => [ { field => 'manager.name', op => 'eq', value => 'Ann' } ],
                order_by => [ { field => 'manager.name' } ]
            }
        }
    );
    is( $remote->{data}{columns}[1]{field}, 'assignee.manager.name', 'remote' );
    is_deeply( $remote->{data}{rows}, [ [ 1, 'Ann' ] ], 'remote rows' );

    # The Explorer offers related fields of one step, so an alias helps it only
    # where the rows are those of a target.
    my $targeted = engine(
        domain( retarget => { targets => { assignee => { label => 'Who' } } } ) );
    my $explorer = Selecto::API::Explorer->new(
        id          => 'tickets',
        publication => 'tickets-v1',
        clock       => '2026-01-01T00:00:00Z'
    );
    my ( $short, $full ) = map {
        my $name = "$_.name";
        $explorer->prepare(
            $targeted,
            {
                format         => 'selecto.explorer-query',
                format_version => 1,
                query          => {
                    retarget => 'assignee',
                    select   => [ $name, { aggregate => 'count', field => $name, alias => 'n' } ],
                    group_by => [$name],
                    filters  => [ { field => 'assignee.id', op => 'eq', value => 2 } ],
                    order_by => [ { field => $name, direction => 'asc' } ]
                }
            }
        )->{normalized_request}{query};
    } 'manager', 'assignee.manager';
    is_deeply( $short, $full, 'Explorer' );
    is_deeply( $short->{group_by}, ['assignee.manager.name'],
        'the prepared request has the full path' );
};

subtest 'a canned page' => sub {
    my $domain = domain();
    my $engine = engine($domain);
    my $query  = $engine->query;
    my $given  = {
        id     => 'who',
        kind   => 'text',
        field  => 'manager.name',
        op     => 'starts_with',
        label  => 'Who'
    };
    my $view = {
        id    => 'list',
        kind  => 'detail',
        label => 'List',
        query => $query->select( 'id', 'manager.name' )
    };
    my $page = Selecto::CannedPage->new(
        id       => 'tickets',
        domain   => $domain,
        dataset  => { query => $query, entity_key => 'id' },
        views    => [$view],
        controls => [$given]
    );
    is_deeply( $page->run( $engine, {} )->{columns},
        [ 'id', 'assignee.manager.name' ], 'columns' );
    is( $given->{field}, 'manager.name', 'the definition is left as it was' );
    is( $view->{query}->selections->[1]->arguments->[0],
        'manager.name', 'so is its view' );
};

subtest 'loading' => sub {
    my $domain = domain();
    is_deeply( $domain->path_aliases, { manager => 'assignee.manager' },
        'path_aliases' );
    $domain->path_aliases->{manager} = 'id';
    is( $domain->full_path('manager.name'),
        'assignee.manager.name', 'the returned map is a copy' );
    is( $domain->full_path('manager.manager.name'),
        'assignee.manager.manager.name', 'a path that goes on from the alias' );
    is( $domain->full_path($_), $_, "$_ has no alias" )
      for 'id', 'assignee.name', 'manager', 'managers.name';
    my $plain = domain( path_aliases => undef );
    is_deeply( $plain->path_aliases, {}, 'none' );
    isnt( $domain->fingerprint, $plain->fingerprint,
        'they are part of the fingerprint' );
    is_deeply(
        Selecto::Domain->parse( $domain->as_contract )->path_aliases,
        { manager => 'assignee.manager' },
        'the contract keeps them'
    );
    my ($overlaid) =
      $plain->compose( { path_aliases => { boss => 'assignee.manager' } } );
    is( $overlaid->full_path('boss.name'),
        'assignee.manager.name', 'an overlay adds one' );
    my $error = refusal(
        sub { $domain->compose( { default_selected => ['manager.name'] } ) } );
    is( $error && $error->details->{reason},
        'path_alias_in_declaration', 'and is checked with the domain' );
    is_deeply(
        Selecto::Domain::DSL->new->path_alias( boss => 'assignee.manager' )
          ->overlay,
        { path_aliases => { boss => 'assignee.manager' } },
        'path_alias of the builder'
    );

    my %short = (
        name         => 'Tickets',
        table        => 'tickets',
        primary_key  => 'id',
        fields       => { id => 'integer' },
        associations => {
            assignee => {
                table        => 'people',
                owner_key    => 'id',
                related_key  => 'id',
                fields       => { id => 'integer' },
                associations => {
                    manager => {
                        table       => 'people',
                        owner_key   => 'id',
                        related_key => 'id',
                        fields      => { id => 'integer' }
                    }
                }
            }
        }
    );
    my $named = Selecto::Domain->new( %short,
        path_aliases => { manager => 'assignee.manager' } );
    is( $named->full_path('manager.id'),
        'assignee.manager.id', 'a domain built in code' );
    isnt( $named->fingerprint, Selecto::Domain->new(%short)->fingerprint,
        'with its own fingerprint' );
    is(
        refusal(
            sub {
                Selecto::Domain->new( %short,
                    path_aliases => { id => 'assignee.manager' } );
            }
        )->details->{reason},
        'path_alias_ambiguous',
        'is checked too'
    );
    is_deeply( Selecto::Domain->project( contract(), $_ )->{path_aliases},
        { manager => 'assignee.manager' }, "projection $_" )
      for qw(query ui api query_contract);
};

done_testing;
