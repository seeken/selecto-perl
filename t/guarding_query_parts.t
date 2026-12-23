use strict;
use warnings;
use FindBin ();
use Test::More;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain          ();
use Selecto::Engine          ();
use Selecto::Expression      ();
use Selecto::Query           ();
use Selecto::QueryEnforcement ();
use Selecto::Write           ();
use Selecto::Write::Operation ();

# A write guarded by a query repeats the query's filter. Where something else
# decides the query's rows too, the write is refused before any SQL; otherwise
# it changes the rows that the query returns.
my $E    = 'Selecto::Expression';
my $yes  = JSON::PP::true;
my $code = 'query_enforcement_unsupported_query';

sub source {
    my ( $table, $fields, $associations ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [ sort keys %$fields ],
        columns      => { map { $_ => { type => $fields->{$_} } } keys %$fields },
        associations => $associations // {},
    };
}

sub declaration {
    my ($owner_join) = @_;
    my $on = { owner_key => 'owner_id', related_key => 'id' };
    my $values = { rows => [ [2] ], columns => ['id'] };
    my $by_id  = { owner_key => 'id', related_key => 'id' };
    return {
        schema_version => 1,
        name           => 'Items',
        source         => source(
            'gqp_items',
            { id => 'integer', owner_id => 'integer', val => 'integer', doc => 'json', day => 'date' },
            { mates => { queryable => 'owners', %$on, cardinality => 'many' }, map { $_ => { queryable => 'owners', %$on } } qw(owner maybe) }
        ),
        schemas => {
            owners => source(
                'gqp_owners',
                { id => 'integer', name => 'string', city_id => 'integer' },
                { city => { queryable => 'cities', owner_key => 'city_id', related_key => 'id' } }
            ),
            cities => source( 'gqp_cities', { id => 'integer', name => 'string' } ),
        },
        joins => {
            owner => { type => $owner_join },
            maybe => { type => 'left', joins => { city => { type => 'inner' } } },
        },
        query_members => {
            values => {
                pick_inner => { %$values, join => { %$by_id, type => 'inner' } },
                pick_left  => { %$values, join => { %$by_id, type => 'left' } },
            },
            ctes => {
                map {
                    ( "own_$_" => { source => 'owners', query => { select => ['id'] }, join => { %$on, type => $_ } } )
                } qw(inner left)
            },
        },
        writes => {
            operations => {
                insert => { enabled => $yes },
                map { $_ => { enabled => $yes, bulk => $yes, expected_cardinality => 'many' } } qw(update delete)
            },
            fields => { map { $_ => { insertable => $yes, updatable => $yes } } qw(id owner_id val) },
        },
    };
}

my $owners = Selecto::Domain->parse(
    {
        schema_version => 1,
        name           => 'Owners',
        schemas        => {},
        joins          => {},
        source         => source( 'gqp_owners', { id => 'integer', name => 'string' } ),
    }
);

sub connect_to {
    my ($kind) = @_;
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
      if $kind eq 'sqlite';
    my $postgres = $kind eq 'postgresql';
    my $url = $ENV{ 'SELECTO_PERL_TEST_' . ( $postgres ? 'POSTGRES' : uc $kind ) . '_URL' } or return;
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts( $url, $postgres ? () : $kind ),
        { RaiseError => 1, PrintError => 0, $postgres ? () : ( mariadb_client_found_rows => 1 ) }
    );
    $dbh->do( $postgres ? 'SET client_min_messages TO warning' : q{SET time_zone = '+00:00'} );
    return $dbh;
}

sub drop {
    my ($dbh) = @_;
    $dbh->do("DROP TABLE IF EXISTS gqp_$_") for qw(items owners cities);
    return;
}

# Items 1 and 2 have an owner, and only item 3 has an element in its document.
sub create {
    my ( $dbh, $kind ) = @_;
    my $json = { sqlite => 'TEXT', postgresql => 'JSONB' }->{$kind} // 'JSON';
    drop($dbh);
    $dbh->do('CREATE TABLE gqp_cities (id INTEGER PRIMARY KEY, name VARCHAR(20))');
    $dbh->do('CREATE TABLE gqp_owners (id INTEGER PRIMARY KEY, name VARCHAR(20), city_id INTEGER)');
    $dbh->do(q{INSERT INTO gqp_owners VALUES (1, 'ann', NULL)});
    $dbh->do("CREATE TABLE gqp_items (id INTEGER PRIMARY KEY, owner_id INTEGER, val INTEGER, doc $json, day DATE)");
    return;
}

sub fill {
    my ($dbh) = @_;
    $dbh->do('DELETE FROM gqp_items');
    $dbh->do( 'INSERT INTO gqp_items VALUES (?, ?, 0, ?, ?)',
        undef, $_, $_ <= 2 ? 1 : 9, $_ == 3 ? '[{"k":1}]' : '[]', "2020-01-0$_" )
      for 1 .. 4;
    return;
}

sub error_of {
    my ($run) = @_;
    return undef if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error : die $error;
}

my $ids    = sub { Selecto::Query->new->select('id') };
my $by_id  = { owner_key => 'id', related_key => 'id' };
my $on     = { owner_key => 'owner_id', related_key => 'id' };
my $values = sub {
    my ( $query, $type ) = @_;
    return $query->with_values( [ [2] ], columns => ['id'], as => 'v', join => { %$by_id, type => $type } );
};
my $cte = sub { $_[0]->with_cte( 'c', $owners, $ids->(), join => { %$on, type => $_[1] } ) };
my $recursive = sub {
    $_[0]->with_recursive_cte( 'r', $owners, $ids->(), $ids->(), max_depth => 2,
        join           => { %$on,    type => $_[1] },
        recursive_join => { %$by_id, type => 'inner' } );
};
my $subquery = sub {
    $_[0]->subquery_join( 's', $owners, $ids->(), on => [ { left => 'owner_id', right => 'id' } ], type => $_[1] );
};
my $lateral = sub {
    $_[0]->lateral_join( 'l', $owners, $ids->(), correlations => { id => 'owner_id' }, type => $_[1] );
};
my $rowset   = sub { $_[0]->json_rowset( 'doc', 'j', { k => 'integer' }, type => $_[1] ) };
my $array    = sub { $_[0]->array_rowset( 'doc', 'a', type => $_[1] ) };
my $function = sub { $_[0]->function_lateral( 'generate_series', [ 1, 0 ], as => 'g', type => $_[1] ) };

# Name, the query made from one that filters id > 0, and what is refused: the
# part and its name.
my @refused = (
    [ 'values, inner',   sub { $values->( $_[0], 'inner' ) },    'values source', 'v' ],
    [ 'CTE, inner',      sub { $cte->( $_[0], 'inner' ) },       'CTE',           'c' ],
    [ 'recursive, inner', sub { $recursive->( $_[0], 'inner' ) }, 'CTE',          'r' ],
    [ 'subquery, inner', sub { $subquery->( $_[0], 'inner' ) },  'subquery join', 's' ],
    [ 'lateral, inner',  sub { $lateral->( $_[0], 'inner' ) },   'lateral join',  'l' ],
    [ 'lateral, cross',  sub { $lateral->( $_[0], 'cross' ) },   'lateral join',  'l' ],
    [ 'JSON, inner',     sub { $rowset->( $_[0], 'inner' ) },    'JSON rowset',   'j' ],
    [ 'JSON, cross',     sub { $rowset->( $_[0], 'cross' ) },    'JSON rowset',   'j' ],
    [ 'array, inner',    sub { $array->( $_[0], 'inner' ) },     'array rowset',  'a' ],
    [ 'array, cross',    sub { $array->( $_[0], 'cross' ) },     'array rowset',  'a' ],
    [ 'function, inner', sub { $function->( $_[0], 'inner' ) },  'table function', 'g' ],
    [ 'function, cross', sub { $function->( $_[0], 'cross' ) },  'table function', 'g' ],
    [ 'member values',   sub { $_[0]->with_member('pick_inner') }, 'values source', 'pick_inner' ],
    [ 'member CTE',      sub { $_[0]->with_member('own_inner') }, 'CTE',         'own_inner' ],
    [ 'selected inner association', sub { $_[0]->select('owner.name') },     'association', 'owner' ],
    [ 'ordered by inner association', sub { $_[0]->order_by('owner.name') }, 'association', 'owner' ],
    [ 'inner behind left', sub { $_[0]->select('maybe.city.name') }, 'association', 'maybe.city' ],
    [ 'inner beside left sources', sub { $subquery->( $values->( $_[0], 'left' ), 'inner' ) }, 'subquery join', 's' ],
    [ 'group by',  sub { $_[0]->replace_selections('owner_id')->group_by('owner_id') }, 'grouping' ],
    [ 'rollup',    sub { $_[0]->group_by_rollup('id') },   'grouping' ],
    (
        map { my ( $name, $expression ) = @$_; [ "$name of an inner association", sub { $_[0]->select($expression) }, 'association', 'owner' ] }
          [ 'window',     $E->row_number( partition_by => ['owner.name'] ) ],
          [ 'window order', $E->row_number( order_by => [ [ 'owner.name', 'desc' ] ] ) ],
          [ 'lag',        $E->lag( 'owner.name', 1, 'none', order_by => ['id'] ) ],
          [ 'case',       $E->case( [ $E->gt( 'id', 1 ), $E->field('owner.name') ], else => $E->literal('x') ) ],
          [ 'case condition', $E->case( [ $E->eq( 'owner.name', 'ann' ), $E->literal('y') ], else => $E->literal('x') ) ],
          [ 'coalesce',   $E->coalesce( $E->field('owner.name'), $E->literal('x') ) ],
          [ 'trim',       $E->trim('owner.name') ],
          [ 'nullif',     $E->nullif( $E->field('owner.name'), 'ann' ) ],
          [ 'cast',       $E->cast( $E->field('owner.id'), 'string' ) ],
          [ 'sum',        $E->add( $E->field('owner.id'), $E->field('id') ) ],
          [ 'comparison', $E->eq( 'id', $E->field('owner.id') ) ],
          [ 'IN',         $E->in( 'owner.id', [ 1, 2 ] ) ],
          [ 'text match', $E->text_contains( 'owner.name', 'a' ) ],
          [ 'not',        $E->not( $E->any( $E->eq( 'id', 1 ), $E->is_null('owner.name') ) ) ],
          [ 'search',     $E->text_search( ['owner.name'], 'ann' ) ],
          [ 'rank',       $E->text_rank( [ 'id', 'owner.name' ], 'ann' ) ],
    ),
    [ 'window over a count', sub { $_[0]->select( $E->row_number( order_by => [ [ $E->count, 'asc' ] ] ) ) }, 'aggregate' ],
    [ 'count',     sub { $_[0]->select( $E->count ) },     'aggregate' ],
    [ 'order by count', sub { $_[0]->order_by( $E->count ) }, 'aggregate' ],
    map {
        my $operation = $_;
        [ $operation, sub { $_[0]->$operation( $_[1]->query->select('id')->where( $E->eq( 'id', 2 ) ) ) }, 'set operation', $operation =~ s/_all//r ]
    } qw(union union_all intersect except),
);
my @kept = (
    [ 'a filter alone', sub { $_[0] } ],
    [ 'values, left',   sub { $values->( $_[0], 'left' ) } ],
    [ 'CTE, left',      sub { $cte->( $_[0], 'left' ) } ],
    [ 'recursive, left', sub { $recursive->( $_[0], 'left' ) } ],
    [ 'CTE, not joined', sub { $_[0]->with_cte( 'c', $owners, $ids->() ) } ],
    [ 'subquery, left', sub { $subquery->( $_[0], 'left' ) } ],
    [ 'lateral, left',  sub { $lateral->( $_[0], 'left' ) }, 'lateral' ],
    [ 'JSON, left',     sub { $rowset->( $_[0], 'left' ) } ],
    [ 'member values, left', sub { $_[0]->with_member('pick_left') } ],
    [ 'member CTE, left',    sub { $_[0]->with_member('own_left') } ],
    [ 'selected left association',   sub { $_[0]->select('maybe.name') } ],
    [ 'ordered by left association', sub { $_[0]->order_by('maybe.name') } ],
    [ 'case over exists', sub { $_[0]->select( $E->case( [ $E->exists('owner'), $E->literal(1) ], else => $E->literal(0) ) ) } ],
    [ 'related values',   sub { $_[0]->select( $E->related_collection( 'mates', [ 'id', 'name' ] ) ) } ],
    [ 'as_of',         sub { $_[0]->as_of('2020-01-03') } ],
    [ 'symbolic as_of', sub { $_[0]->as_of('yesterday') } ],
    [ 'as_of and a date', sub { $_[0]->as_of('2020-01-03')->where( $E->gte( 'day', '2020-01-02' ) ) } ],
    [ 'group by the key', sub { $_[0]->group_by('id') } ],
    [ 'count by the key', sub { $_[0]->select( $E->count )->group_by('id') } ],
    [ 'window',        sub { $_[0]->select( $E->row_number( order_by => ['id'] ) ) } ],
);

my $base = sub { $_[0]->query->select('id')->where( $E->all( $E->gt( 'id', 0 ), $E->lt( 'id', 4 ) ) ) };
my $document = declaration('inner');
my $domain   = Selecto::Domain->parse($document);

my %guard = (
    update => sub {
        my ( $engine, $query ) = @_;
        $engine->execute_write( $engine->enforce_query( command('update'), $query ) );
    },
    delete => sub {
        my ( $engine, $query ) = @_;
        $engine->execute_write( $engine->enforce_query( command('delete'), $query ) );
    },
    evidence => sub {
        my ( $engine, $query ) = @_;
        $engine->execute_write( $engine->enforce_query_evidence( command('update'),
                Selecto::QueryEnforcement->capture( $engine->domain, $query ) ) );
    },
    portable => sub {
        my ( $engine, $query ) = @_;
        my $operation = Selecto::Write::Operation->new($document)->update( { val => 1 } )
          ->filter( [ 'val', 0 ] )->expected_cardinality('many')->enforce_query($query);
        $engine->execute_write(
            $operation->compile( storage_backend => $engine->adapter->name )->{command} );
    },
);

sub command {
    my ( $operation, @ids ) = @_;
    return Selecto::Write::Command->new(
        operation      => $operation,
        relation       => 'gqp_items',
        assignments    => $operation eq 'update' ? { val => 1 } : {},
        predicate      => $E->in( 'id', @ids ? \@ids : [ 1 .. 4 ] ),
        expected_count => undef,
    );
}

sub changed {
    my ($dbh) = @_;
    my %same = map { $_ => 1 } @{ $dbh->selectcol_arrayref('SELECT id FROM gqp_items WHERE val = 0') };
    return join ',', grep { !$same{$_} } 1 .. 4;
}

for my $kind (qw(sqlite postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh = connect_to($kind) or plan skip_all => "no $kind URL";
        create( $dbh, $kind );
        my $engine = Selecto::Engine->new(
            adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ),
            domain  => $domain
        );
        my $statements = 0;
        my $count      = sub { $statements++; return };
        for my $guard ( sort keys %guard ) {
            for my $case (@refused) {
                my ( $name, $build, $part, $label ) = @$case;
                fill($dbh);
                my $query = $build->( $base->($engine), $engine );
                $statements = 0;
                local $dbh->{Callbacks} = { map { $_ => $count } qw(prepare prepare_cached do begin_work) };
                my $error = error_of( sub { $guard{$guard}->( $engine, $query ) } );
                my $sent  = $statements;
                $dbh->{Callbacks} = undef;
                is_deeply(
                    [ $error ? ( $error->code, $error->details ) : 'written', $sent, changed($dbh) ],
                    [ $code, { part => $part, defined $label ? ( name => $label ) : () }, 0, '' ],
                    "$guard: $name is refused before any SQL"
                );
            }
            for my $case (@kept) {
                my ( $name, $build, $feature ) = @$case;
                next if $feature && !$engine->adapter->supports('lateral_join');
                fill($dbh);
                my $query = $build->( $base->($engine), $engine );
                my %read  = map { $_->[0] => 1 } @{ $engine->all($query)->{rows} };
                my $error = error_of( sub { $guard{$guard}->( $engine, $query ) } );
                is( $error ? $error->message : changed($dbh),
                    join( ',', sort keys %read ), "$guard: $name changes the rows the query returns" );
            }
        }

        # What the domain adds to every query counts too, but not for the
        # filter of a write itself, nor for keys in the command.
        my %policies = (
            'default_selected'  => [ [ 'id', 'owner.name' ],      'association', 'owner' ],
            'required_selected' => [ ['owner.name'],              'association', 'owner' ],
            'required_order_by' => [ [ [ 'owner.name', 'asc' ] ], 'association', 'owner' ],
            'required_group_by' => [ ['owner_id'],                'grouping' ],
        );
        for my $policy ( sort keys %policies ) {
            my ( $value, $part, $label ) = @{ $policies{$policy} };
            local $document->{$policy} = $value;
            my $with = Selecto::Engine->new(
                adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ),
                domain  => Selecto::Domain->parse($document)
            );
            my $query = $with->query->where( $E->lt( 'id', 4 ) );
            for my $guard ( sort keys %guard ) {
                fill($dbh);
                my $error = error_of( sub { $guard{$guard}->( $with, $query ) } );
                is_deeply(
                    [ $error ? ( $error->code, $error->details ) : 'written', changed($dbh) ],
                    [ $code, { part => $part, defined $label ? ( name => $label ) : () }, '' ],
                    "$guard: $policy is refused"
                );
            }
            fill($dbh);
            is( error_of( sub { $with->execute_write( command( 'update', 1, 2 ) ) } ), undef, "$policy: keys in the command are accepted" );
            is( changed($dbh), '1,2', "$policy: and only their rows change" );
            fill($dbh);
            my $fluent = sub { $with->write->update->assignments( { val => 1 } )->filter( $E->eq( 'id', 3 ) )->execute };
            is( error_of($fluent), undef, "$policy: a fluent write is accepted" );
            is( changed($dbh), '3', "$policy: and changes the rows of its filter" );
        }
        drop($dbh);
        $dbh->disconnect;
    };
}

# The write compares the stored column of the name that the query filters on.
subtest 'a field that the query defines differently' => sub {
    my $dbh = connect_to('sqlite');
    create( $dbh, 'sqlite' );
    my $make = sub {
        return Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => Selecto::Domain->parse( $_[0] ) );
    };
    my $with = sub {
        my %columns = @_;
        my $changed = declaration('inner');
        for my $name ( keys %columns ) {
            push @{ $changed->{source}{fields} }, $name unless $changed->{source}{columns}{$name};
            $changed->{source}{columns}{$name} = $columns{$name};
        }
        return $changed;
    };
    my $computed = sub { $with->( day => { type => 'integer', computed => { kind => 'expression', expression => [ 'coalesce', [ 'field', 'val' ], [ 'literal', 1 ] ] } } ) };
    my @cases = (
        [ 'computed',                $computed->(), undef,         $E->eq( 'day', 0 ), $code, { part => 'computed field', name => 'day' } ],
        [ 'computed in an or',       $computed->(), undef,         $E->any( $E->eq( 'id', 1 ), $E->not( $E->eq( 'day', 1 ) ) ), $code, { part => 'computed field', name => 'day' } ],
        [ 'computed for the query',  $computed->(), $document,     $E->eq( 'day', 0 ), $code, { part => 'computed field', name => 'day' } ],
        [ 'computed for the write',  $document,     $computed->(), $E->eq( 'day', 1 ), 'query_source_mismatch', { field => 'day' } ],
        [ 'another type',            $with->( day => { type => 'string' } ), $document, $E->eq( 'day', '2020-01-02' ), 'query_source_mismatch', { field => 'day' } ],
        [ 'another storage',         $with->( day => { type => 'utc_datetime', storage => 'naive_utc' } ), $with->( day => { type => 'utc_datetime' } ),
            $E->gt( 'day', '2020-01-02' ), 'query_source_mismatch', { field => 'day' } ],
        [ 'a computed field beside', $computed->(), $document,     $E->eq( 'id', 1 ), undef, '1' ],
    );
    for my $case (@cases) {
        my ( $name, $reads, $writes, $filter, $expected, $details ) = @$case;
        my $reader = $make->($reads);
        my $writer = $writes ? $make->($writes) : $reader;
        my $query  = $reader->query->select('id')->where($filter);
        my %ways   = (
            ( map { my $operation = $_; ( $operation => sub { $writer->execute_write( $writer->enforce_query( command($operation), $query ) ) } ) } qw(update delete) ),
            captured => sub { $writer->execute_write( command('update')->with_query_enforcement( Selecto::QueryEnforcement->capture( $writer->domain, $query ) ) ) },
            portable => sub {
                $writer->execute_write(
                    Selecto::Write::Operation->new( $writes // $reads )->update( { val => 1 } )->filter( [ 'val', 0 ] )
                      ->expected_cardinality('many')->enforce_query($query)->compile( storage_backend => 'sqlite' )->{command} );
            },
        );
        for my $way ( sort keys %ways ) {
            fill($dbh);
            my $error = error_of( $ways{$way} );
            is_deeply( [ $error ? ( $error->code, $error->details ) : ( undef, changed($dbh) ) ], [ $expected, $details ], "$name, $way" );
            is( changed($dbh), '', "$name, $way: changes nothing" ) if $expected;
        }
    }
    drop($dbh);
    $dbh->disconnect;
};

# A query that reads another schema cannot guard a write of this one.
subtest 'a read prefix' => sub {
    my $dbh = connect_to('postgresql') or plan skip_all => 'no postgresql URL';
    $dbh->do('DROP SCHEMA IF EXISTS gqp_other CASCADE');
    create( $dbh, 'postgresql' );
    fill($dbh);
    $dbh->do('CREATE SCHEMA gqp_other');
    $dbh->do('CREATE TABLE gqp_other.gqp_items AS SELECT * FROM gqp_items WHERE id = 2');
    my $plain = Selecto::Engine->new( adapter => Selecto->adapter( postgresql => ( dbh => $dbh ) ), domain => $domain );
    my $query = $base->( $plain->with_read_context( { prefix => 'gqp_other' } ) );
    for my $guard ( sort keys %guard ) {
        my $error = error_of( sub { $guard{$guard}->( $plain, $query ) } );
        is( $error && $error->code, 'query_source_mismatch', "$guard is refused" );
    }
    is( changed($dbh), '', 'and changes nothing' );
    $dbh->do('DROP SCHEMA gqp_other CASCADE');
    drop($dbh);
    $dbh->disconnect;
};

my $dbh = connect_to('sqlite');
create( $dbh, 'sqlite' );
my $engine = Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => $domain );

subtest 'an insert' => sub {
    fill($dbh);
    my $insert = sub {
        my ($query) = @_;
        $engine->execute_write( $engine->enforce_query(
                Selecto::Write::Command->new( operation => 'insert', relation => 'gqp_items',
                    assignments => { id => 9, owner_id => 1, val => 0 } ), $query ) );
    };
    my $query = $engine->query->select('id')->where( $E->eq( 'id', 9 ) );
    my $error = error_of( sub { $insert->( $values->( $query, 'inner' ) ) } );
    is( $error && $error->code, $code, 'is refused under an inner join' );
    is( error_of( sub { $insert->( $values->( $query, 'left' ) ) } ), undef, 'is done under a left join' );
};

subtest 'a left join does not become inner later' => sub {
    my $left = $values->( $base->($engine), 'left' );
    for my $later (
        [ 'a second source',    sub { $subquery->( $left, 'inner' ) }, $code ],
        [ 'a set operation',    sub { $left->intersect( $base->($engine) ) }, $code ],
        [ 'a filter on the source', sub { $left->where( $E->not_null('v.id') ) }, 'query_rule_unsupported_field' ],
      )
    {
        my ( $name, $build, $expected ) = @$later;
        $guard{update}->( $engine, $left );
        my $error = error_of( sub { $guard{update}->( $engine, $build->() ) } );
        is( $error && $error->code, $expected, "$name added later is refused" );
    }
    my $error = error_of( sub { $values->( $left, 'inner' ) } );
    is( $error && $error->code, 'invalid_query', 'the source is not replaced by an inner one' );

    my @engines = map {
        Selecto::Engine->new(
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
            domain  => Selecto::Domain->parse( declaration($_) )
        )
    } qw(left inner);
    my $evidence = Selecto::QueryEnforcement->capture( $engines[0]->domain,
        $base->( $engines[0] )->select('owner.name') );
    fill($dbh);
    $error = error_of(
        sub {
            $engines[1]->execute_write( $engines[1]->enforce_query_evidence( command('update'), $evidence ) );
        }
    );
    is( $error && $error->code, 'query_source_mismatch', 'evidence of a domain with a left join is refused where it is inner' );
    is( changed($dbh), '', 'and changes nothing' );
};

subtest 'a window over an association reads it' => sub {
    fill($dbh);
    for my $over ( [ partition_by => ['owner.name'] ], [ order_by => [ [ 'owner.name', 'desc' ] ] ] ) {
        my $query = $engine->query->select( 'id', $E->row_number(@$over) )->where( $E->gt( 'id', 0 ) );
        my $read = eval { join ',', sort map { $_->[0] } @{ $engine->all($query)->{rows} } };
        is( $read, '1,2', "$over->[0] joins it" );
    }
};

subtest 'two queries guard one write' => sub {
    my @queries = map { $engine->query->where($_) } $E->lt( 'id', 4 ), $E->gt( 'id', 1 );
    my $evidence = sub { Selecto::QueryEnforcement->capture( $engine->domain, $_[0] ) };
    my %twice = (
        enforce_query => sub {
            my $command = command('update');
            $command = $engine->enforce_query( $command, $_ ) for @_;
            return $command;
        },
        with_query_enforcement => sub {
            my $command = command('update');
            $command = $command->with_query_enforcement( $evidence->($_) ) for @_;
            return $command;
        },
        portable => sub {
            my $operation = Selecto::Write::Operation->new($document)->update( { val => 1 } )
              ->filter( [ 'val', 0 ] )->expected_cardinality('many');
            $operation = $operation->enforce_query($_) for @_;
            return $operation->compile( storage_backend => 'sqlite' )->{command};
        },
    );
    for my $way ( sort keys %twice ) {
        for my $order ( [ 0, 1 ], [ 1, 0 ] ) {
            fill($dbh);
            $engine->execute_write( $twice{$way}->( @queries[@$order] ) );
            is( changed($dbh), '2,3', "$way: the write is held to both" );
        }
    }
};

subtest 'the same filter of another source' => sub {
    my $other = declaration('inner');
    $other->{name} = 'Other';
    my @evidence = map {
        my $of     = Selecto::Domain->parse($_);
        my $engine = Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => connect_to('sqlite') ) ), domain => $of );
        Selecto::QueryEnforcement->capture( $of, $base->($engine) );
    } declaration('inner'), $other;
    my $guarded = command('update')->with_query_enforcement( $evidence[0] );
    my $error   = error_of( sub { $guarded->with_query_enforcement( $evidence[1] ) } );
    is( $error && $error->code, 'query_source_mismatch', 'is refused as a second guard' );
    is( error_of( sub { $guarded->with_query_enforcement( $evidence[0] ) } ), undef, 'the same guard twice is accepted' );
};

subtest 'codes that stay' => sub {
    for my $case (
        [ 'a filter on an association', sub { $_[0]->where( $E->eq( 'owner.name', 'ann' ) ) }, 'query_rule_unsupported_field' ],
        [ 'a declared join',            sub { $_[0]->join('owner') },     'query_rule_unsupported_field' ],
        [ 'a retargeted query',         sub { $_[0]->retarget('owner') }, 'invalid_query' ],
      )
    {
        my ( $name, $build, $expected ) = @$case;
        my $error = error_of( sub { $engine->enforce_query( command('update'), $build->( $base->($engine) ) ) } );
        is( $error && $error->code, $expected, $name );
    }
};

# A filter that counts from today would name other rows in the write, whose
# clock is not the query's as_of. No write accepts one.
subtest 'relative dates' => sub {
    my %relative = (
        'today'       => $E->date_shortcut( 'day', 'today' ),
        'last 7 days' => $E->date_shortcut( 'day', 'last_7_days' ),
        'on'          => $E->on( 'day', '2020-01' ),
    );
    for my $name ( sort keys %relative ) {
        my $limited = Selecto::Engine->new(
            adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
            domain  => $domain->with_required_predicate( $relative{$name} )
        );
        my %query = (
            'a filter'               => [ $engine,  $base->($engine)->where( $relative{$name} ) ],
            'a filter inside not'    => [ $engine,  $base->($engine)->where( $E->not( $relative{$name} ) ) ],
            'a limit of the domain'  => [ $limited, $base->($limited) ],
        );
        for my $place ( sort keys %query ) {
            my ( $with, $query ) = @{ $query{$place} };
            fill($dbh);
            $query = $query->as_of('2020-01-03');
            is( error_of( sub { $with->all($query) } ), undef, "$name in $place can be read" );
            for my $guard ( sort keys %guard ) {
                my $error = error_of( sub { $guard{$guard}->( $with, $query ) } );
                like( $error && $error->code, qr/\Aquery_rule_unsupported_predicate\z/, "$guard: $name in $place is refused" );
            }
            is( changed($dbh), '', "$name in $place changes nothing" );
        }
    }
    my $segment = declaration('inner');
    $segment->{query_library} =
      { segments => { recent => { filters => [ [ 'date_shortcut', 'day', 'last_7_days' ] ] } } };
    my $error = error_of(
        sub {
            my $with = Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
                domain => Selecto::Domain->parse($segment) );
            $guard{update}->( $with, $with->apply_segment( $base->($with), 'recent' ) );
        }
    );
    is( $error && $error->code, 'invalid_query_library', 'a segment cannot hold one' );
};

# What limits the query's engine limits its rows too, and so the write, also
# one of another engine.
subtest 'the limits of the engine that reads' => sub {
    $document->{source}{tenant_field} = 'owner_id';
    my $with_tenant = Selecto::Domain->parse($document);
    my $make        = sub {
        my ( $of, @options ) = @_;
        return Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), domain => $of, @options );
    };
    my $open  = $make->($domain);
    my $both  = sub { $_[0]->with_scope_predicate( $E->in( 'owner_id', [ 1, 9 ] ) ) };
    my $ones  = $E->eq( 'owner_id', 1 );
    my $all   = $make->($with_tenant);
    my $bound = $make->( $with_tenant, scope => { tenant => 1 } );
    my $tenant_filter = $all->require_tenant_filter( 'owner_id', 1 );
    my %engines = (
        'a limited domain'          => [ $make->( $domain->with_required_predicate($ones) ), $open ],
        'a bound tenant'            => [ $bound, $all ],
        'a read context'            => [ $all->with_read_context( { tenant_id => 1 } )->apply_tenant_scope, $all ],
        'a required tenant filter'  => [ $tenant_filter, $all ],
        'the same engine, bound'    => [ ($bound) x 2 ],
    );
    for my $name ( sort keys %engines ) {
        my ( $reads, $writes ) = @{ $engines{$name} };
        my $query = $base->($reads);
        fill($dbh);
        is( join( ',', map { $_->[0] } @{ $reads->all($query)->{rows} } ), '1,2', "$name: the query returns 1 and 2" );
        for my $way (
            [ enforce_query => sub { $writes->enforce_query( $_[0], $query ) } ],
            [ with_query_enforcement => sub { $_[0]->with_query_enforcement( Selecto::QueryEnforcement->capture( $writes->domain, $query ) ) } ],
            [ captured => sub { $writes->enforce_query_evidence( $_[0], Selecto::QueryEnforcement->capture( $writes->domain, $query ) ) } ],
          )
        {
            for my $operation (qw(update delete)) {
                fill($dbh);
                $writes->execute_write( $way->[1]->( $both->( command($operation) ) ) );
                is( changed($dbh), '1,2', "$name, $way->[0]: the $operation reaches the same rows" );
            }
        }
    }
    my @sent;
    $dbh->{Callbacks} = { ChildCallbacks => { execute => sub { push @sent, $_[0]{Statement}; return } } };
    $bound->execute_write( $bound->enforce_query( $both->( command('update') ), $base->($bound) ) );
    $dbh->{Callbacks} = undef;
    my ($update) = grep { /\A\s*UPDATE\b/i } @sent;
    my $named = () = ( $update // '' ) =~ /\bowner_id"? = \?(?=.*\bRETURNING\b)/gs;
    is( $named, 1, 'a tenant that binds the write is not required twice' ) or diag $update;

    # The engine that runs the write need not be the one that made it.
    my $declared = { %$document, writes => { %{ $document->{writes} }, scope => { tenant => { field => 'owner_id' } } } };
    for my $case ( [ 'a command limited to both', $with_tenant, $both ], [ 'writes.scope', Selecto::Domain->parse($declared), sub { $_[0] } ] ) {
        my ( $held, $of, $limit ) = @$case;
        my ( $ones, $nines, $none ) = map { $make->( $of, $_ ? ( scope => { tenant => $_ } ) : () ) } 1, 9, undef;
        my $query    = $base->($ones);
        my $evidence = Selecto::QueryEnforcement->capture( $of, $query );
        my %made     = (
            enforce_query  => sub { $ones->enforce_query( $_[0], $query ) },
            captured       => sub { $ones->enforce_query_evidence( $_[0], $evidence ) },
            governed_write => sub { $ones->governed_write( $ones->enforce_query( $_[0], $query ) ) },
        );
        for my $way ( sort keys %made ) {
            for my $operation (qw(update delete)) {
                my $command = $made{$way}->( $limit->( command($operation) ) );
                for my $runner ( [ '9', $nines ], [ 'no tenant', $none ], [ 'the same tenant', $ones ] ) {
                    my ( $who, $engine ) = @$runner;
                    my $name = "$held, $way, $operation, run by $who";
                    fill($dbh);
                    my $error = error_of( sub { $engine->execute_write($command) } );
                    is( scalar( grep { $_ > 2 } split /,/, changed($dbh) ), 0, "$name: no row of 9 changes" );
                    is( changed($dbh), '1,2', "$name: its rows change" ) if $who eq 'the same tenant';
                    is( $error && $error->code, 'tenant_mismatch', "$name: is refused" ) if $who eq '9';
                }
            }
        }
    }

    my $owners_engine = $make->($owners);
    my $error = error_of( sub { $open->enforce_query( command('update'), $owners_engine->query->where( $E->eq( 'id', 1 ) ) ) } );
    is( $error && $error->code, 'query_source_mismatch', 'a query of another relation is refused' );
    delete $document->{source}{tenant_field};
};

for my $kind (qw(sqlite postgresql)) {
  subtest "the keys read first, in the same transaction: $kind" => sub {
    my $dbh = connect_to($kind) or plan skip_all => "no $kind URL";
    create( $dbh, $kind );
    my $engine = Selecto::Engine->new( adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ), domain => $domain );
    my $inner = sub { $subquery->( $base->( $_[0] ), 'inner' ) };
    my %write = (
        'in the filter of a guard' => sub {
            my ( $tx, $keys ) = @_;
            $tx->enforce_query( command('update'), $tx->query->where( $E->in( 'id', $keys ) ) );
        },
        'in the command' => sub { command( 'update', @{ $_[1] } ) },
    );
    for my $way ( sort keys %write ) {
        fill($dbh);
        $engine->transaction(
            sub {
                my ($tx) = @_;
                my $query = $inner->($tx);
                $query = $query->for_share if $kind eq 'postgresql';
                my @keys = map { $_->[0] } @{ $tx->all($query)->{rows} };
                while ( my @some = splice @keys, 0, 1 ) {
                    $tx->execute_write( $write{$way}->( $tx, \@some ) );
                }
            }
        );
        is( changed($dbh), '1,2', "$way change the rows that the query returns" );
    }
    drop($dbh);
    $dbh->disconnect;
  };
}

# The code of docs/migration.md, "Queries that cannot guard a write", as it is
# there but for the names of the example.
{
    open my $in, '<:encoding(UTF-8)', "$FindBin::Bin/../docs/migration.md" or die "docs/migration.md: $!";
    my $text = do { local $/; <$in> };
    my ($section) = $text =~ /^## Queries that cannot guard a write\n(.*?)(?=^## )/ms;
    our ( $documented, $keys_of );
    my ($code) = $section =~ /```perl\n(\$engine->transaction.*?)```/s or die 'the example is missing';
    $code =~ s/\$tx->query->select\('id'\)->with_cte\(\.\.\.\)/\$keys_of->(\$tx)/ or die 'its query is missing';
    $code =~ s/'orders'/'gqp_items'/                                        or die 'its relation is missing';
    $code =~ s/status => 'closed'/val => 1/                                  or die 'its assignment is missing';
    $documented = eval "sub { my (\$engine) = \@_; $code }" or die $@;

    my $twice = sub { $_[0]->with_values( [ [1], [1], [2] ], columns => ['owner'], as => 'v', join => { owner_key => 'owner_id', related_key => 'owner', type => 'inner' } ) };
    my %keys  = (
        'an inner source'            => [ {}, sub { $subquery->( $base->( $_[0] ), 'inner' ) } ],
        'a key that comes twice'     => [ {}, sub { $twice->( $base->( $_[0] ) ) } ],
        'required_selected'          => [ { required_selected => ['owner_id'] }, sub { $base->( $_[0] )->where( $E->lt( 'id', 3 ) ) } ],
        'required_order_by'          => [ { required_order_by => [ [ 'owner.name', 'asc' ] ] }, sub { $base->( $_[0] )->where( $E->lt( 'id', 3 ) ) } ],
    );
    for my $kind (qw(sqlite postgresql mysql mariadb)) {
        subtest "the documented way, keys first: $kind" => sub {
            my $dbh = connect_to($kind) or plan skip_all => "no $kind URL";
            create( $dbh, $kind );
            for my $name ( sort keys %keys ) {
                my ( $policy, $query ) = @{ $keys{$name} };
                local @$document{ keys %$policy } = values %$policy;
                my $engine = Selecto::Engine->new( adapter => Selecto->adapter( $kind => ( dbh => $dbh ) ), domain => Selecto::Domain->parse($document) );
                fill($dbh);
                local $keys_of = $kind eq 'postgresql' && $name ne 'a key that comes twice' ? sub { $query->( $_[0] )->for_share } : $query;
                is( error_of( sub { $documented->($engine) } ), undef, "$name: it runs" );
                is( changed($dbh), '1,2', "$name: it changes the rows of the query" );
            }
            drop($dbh);
            $dbh->disconnect;
        };
    }
}

# A guard refuses aggregates by a list of kinds. Each constructor of an
# expression is named here, so that a new one is put on that list or not.
subtest 'the list of aggregates' => sub {
    my %aggregate = (
        count => [], grouping => ['id'], ratio_of_sums => [ 'id', 'val' ], dimension_display => [ 'id', 'val' ], count_bucket => [ 'id', 1, 2 ],
        map { $_ => ['id'] } qw(count_field count_distinct sum sum_zero avg min max stddev_samp stddev_pop stddev
          var_samp var_pop variance true_count false_count true_percentage)
    );
    my %other = map { $_ => 1 } qw(
      field literal structured_compare trim window row_number rank dense_rank window_sum window_avg lag lead
      related_rows related_collection related_sum related_count related_values text_search text_rank bucket
      datetime_format date_trunc date_shortcut on epoch_datetime value coalesce nullif case cast json_text
      add subtract multiply divide is_null not_null eq ne gt gte lt lte starts_with starts_with_ci text_contains
      text_contains_ci ends_with ends_with_ci between in array_contains array_contained array_overlap json_contains
      json_exists compare_any compare_all all any not exists
    );
    my %no_expression = map { $_ => 1 } qw(new as kind arguments alias_name from_filter_ast field_references association_references
      validate_references quantified_sources);
    open my $in, '<', $INC{'Selecto/Expression.pm'} or die $!;
    my @constructors = grep { !$no_expression{$_} } map { /^sub ([a-z]\w*)/ ? $1 : () } <$in>;
    is_deeply( [ grep { !$aggregate{$_} && !$other{$_} } @constructors ], [], 'every constructor is named' );
    is_deeply( [ grep { my $name = $_; !grep { $_ eq $name } @constructors } sort keys %aggregate ], [], 'and exists' );
    my $engine = Selecto::Engine->new( adapter => Selecto->adapter( sqlite => ( dbh => connect_to('sqlite') ) ), domain => $domain );
    for my $name ( sort keys %aggregate ) {
        my $query = $base->($engine)->select( $E->$name( @{ $aggregate{$name} } ) );
        my $error = error_of( sub { Selecto::QueryEnforcement->capture( $domain, $query ) } );
        is( $error && $error->details->{part}, 'aggregate', "$name is refused" );
    }
};

done_testing;
