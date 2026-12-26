use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API                 ();
use Selecto::API::EngineHandler  ();
use Selecto::Domain              ();
use Selecto::Engine              ();
use Selecto::Expression          ();
use Selecto::PostgreSQL::Merge   ();
use Selecto::Write               ();
use TestPostgreSQL               ();

# Canonical nested update deltas (AW015-AW020): POST /write with operation
# update and explicit {create, update, delete} child changes, on SQLite and on
# a disposable PostgreSQL. Synthetic data only.

my $T = JSON::PP::true;
my $F = JSON::PP::false;
my $SCOPE = { tenant => { required => $T, field => 'tenant_id',
        satisfied_by => ['trusted_context'] } };

sub source_of {
    my ( $table, %columns ) = @_;
    return { source_table => $table, primary_key => 'id', tenant_field => 'tenant_id',
        fields  => [ sort keys %columns ],
        columns => { map { ( $_ => ref( $columns{$_} ) ? $columns{$_} : { type => $columns{$_} } ) }
              keys %columns },
        associations => {} };
}

sub choices {
    my (%o) = @_;
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Choices',
        source => source_of( 'delta_choices', id => 'integer', group_id => 'integer',
            tenant_id => 'integer', label => 'string', price_cents => 'integer',
            locked => 'string', stamp => 'string', vendor_id => 'integer', served_on => 'date',
            internal_note => { type => 'string', internal => $T } ),
        schemas => { vendor => source_of( 'delta_vendors', id => 'integer', tenant_id => 'integer' ) }, joins => {},
        writes  => {
            operations => { map { ( $_ => { enabled => $T } ) } @{ $o{child_ops} // [qw(insert update delete)] } },
            scope      => $SCOPE,
            fields     => {
                group_id      => { insertable => $T, immutable => $T },
                tenant_id     => { insertable => $T, immutable => $T },
                label         => { insertable => $T, updatable => $T, required => $T },
                price_cents   => { insertable => $T, updatable => $T, required => $T },
                locked        => { insertable => $T, updatable => $T, immutable => $T },
                stamp         => { insertable => $T, updatable => $T, server_managed => $T },
                vendor_id     => { insertable => $T, updatable => $T },
                served_on     => { insertable => $T, updatable => $T },
                internal_note => { insertable => $T, updatable => $T },
            },
            constraints => { foreign_keys => { vendor_id => { source => 'input',
                references => { relation => 'delta_vendors', field => 'id', tenant_field => 'tenant_id' } } } },
        },
    };
}

sub groups {
    my (%o) = @_;
    return Selecto::Domain->parse( {
        schema_version => 1, domain_version => '1.0.0', name => 'Groups', domain_fingerprint => 'sha256:delta-groups',
        source => source_of( 'delta_groups', id => 'integer', tenant_id => 'integer',
            title => 'string', note => 'string', opened_at => 'naive_datetime',
            version => 'integer', update_count => 'integer' ),
        schemas => {}, joins => {},
        writes  => {
            ( $o{revision} ? ( row_revision => { columns => [qw(title version)], required => $T } ) : () ),
            operations => { map { ( $_ => { enabled => $T } ) } @{ $o{root_ops} // [qw(insert update delete)] } },
            scope      => $SCOPE,
            fields     => {
                tenant_id => { insertable => $T, immutable => $T },
                title     => { insertable => $T, updatable => $T, required => $T, required_on => ['update'] },
                note      => { insertable => $T, updatable => $T },
                opened_at => { insertable => $T, updatable => $T },
            },
            relationships => { choices => {
                writable => $T, ownership => 'owned', cardinality => 'many',
                allowed_ops => $o{ops} // [qw(insert update delete)],
                child_key => 'group_id', parent_key => 'id', identity_fields => ['id'],
                max_items => 4, domain => choices(%o), %{ $o{edge} // {} },
            } },
        },
    } );
}

sub rows {
    my ($dbh) = @_;
    return join ',', map { "$_->[0]:$_->[1]" } @{ $dbh->selectall_arrayref(
        'SELECT label, price_cents FROM delta_choices WHERE group_id = 1 ORDER BY label') };
}
sub count_updates { return 0 + ( $_[0]->selectrow_array('SELECT update_count FROM delta_groups WHERE id = 1') )[0] }

# A POST /write through the public API with its own status mapping.
sub client {
    my ( $adapter, $domain, $tenant ) = @_;
    my $engine  = Selecto::Engine->new( domain => $domain, adapter => $adapter, scope => { tenant => $tenant // 7 } );
    my $handler = Selecto::API::EngineHandler->new;
    my $api     = Selecto::API->new( domain => $domain, base_path => '/api' );
    return sub {
        my ( $body, %headers ) = @_;
        my $response = $api->request(
            { method => 'POST', path => '/api/write', body => $body, headers => \%headers },
            { write => sub {
                my ( $sent, $params ) = @_;
                my $data = eval { $handler->write( $engine, $sent, $params ) };
                return [ 'ok', $data ] unless $@;
                my $error = $@;
                die $error unless blessed($error) && $error->isa('Selecto::Error');
                return [ 'error', { code => $error->code, message => $error->message, details => $error->details } ];
            } } );
        return ( $response->{status}, JSON::PP->new->decode( $response->{body} ) );
    };
}

sub delta {
    my ( $choices, %more ) = @_;
    my $assign = delete( $more{assignments} ) // {};
    return { operation => 'update', filters => [ { field => 'id', op => 'eq', value => 1 } ],
        assignments => { %$assign, choices => $choices }, %more };
}

sub accepted {
    my ( $client, $body, $name, %headers ) = @_;
    my ( $status, $answer ) = $client->( $body, %headers );
    is $status, 200, $name or diag explain $answer;
    is_deeply $answer->{data}, { operation => 'update', affected_rows => 1 }, "$name: the answer is the root row only";
}

sub refused {
    my ( $client, $body, $want, $code, $issue, $name, %headers ) = @_;
    my ( $status, $answer ) = $client->( $body, %headers );
    is $status, $want, "$name: status" or diag explain $answer;
    ref($code) ? like( $answer->{error}{code}, $code, "$name: code" ) : is( $answer->{error}{code}, $code, "$name: code" );
    is $answer->{error}{details}{issue}, $issue, "$name: issue" if defined $issue;
    return $answer->{error}{details};
}

my $SEED = [
    q{INSERT INTO delta_vendors (id, tenant_id) VALUES (1, 7), (2, 8)},
    q{INSERT INTO delta_groups (id, tenant_id, title, version) VALUES (1, 7, 'Meal Plan', 1), (2, 8, 'Theirs', 1), (3, 7, 'Second', 1)},
    q{INSERT INTO delta_choices (id, group_id, tenant_id, label, price_cents) VALUES
        (10, 1, 7, 'Veg', 2500), (11, 1, 7, 'Meat', 3000), (20, 2, 8, 'Theirs', 9900), (30, 3, 7, 'Sibling', 100)},
];

sub sqlite {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do($_) for
      'CREATE TABLE delta_vendors (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL)',
      'CREATE TABLE delta_groups (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL,'
      . ' note TEXT, opened_at TEXT, version INTEGER NOT NULL DEFAULT 1, update_count INTEGER NOT NULL DEFAULT 0)',
      'CREATE TRIGGER delta_groups_count AFTER UPDATE ON delta_groups BEGIN'
      . ' UPDATE delta_groups SET update_count = OLD.update_count + 1 WHERE id = NEW.id; END',
      'CREATE TABLE delta_choices (id INTEGER PRIMARY KEY, group_id INTEGER NOT NULL REFERENCES delta_groups(id),'
      . ' tenant_id INTEGER NOT NULL, label TEXT NOT NULL, price_cents INTEGER NOT NULL, locked TEXT, stamp TEXT,'
      . ' vendor_id INTEGER REFERENCES delta_vendors(id), served_on DATE, internal_note TEXT)',
      @$SEED;
    return $dbh;
}

my $EDIT = {
    create => [ { label => 'Vegan', price_cents => 2700 } ],
    update => [ { id => 10, price_cents => 2600 } ],
    delete => [ { id => 11 } ],
};

subtest 'refusals' => sub {
    my $dbh     = sqlite();
    my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
    my $client  = client( $adapter, groups() );
    my $before  = rows($dbh);
    my @bad     = ( 422, 'invalid_api_write' );
    my $case    = sub {
        my ( $name, $choices, @want ) = @_;
        return refused( $client, delta($choices), @want, $name );
    };
    $case->( 'bare array', [ { label => 'X', price_cents => 1 } ], @bad, 'nested_delta_not_object' );
    $case->( 'empty array', [],      @bad, 'nested_delta_not_object' );
    $case->( 'null',        undef,   @bad, 'nested_delta_not_object' );
    $case->( 'scalar',      'all',   @bad, 'nested_delta_not_object' );
    $case->( 'unknown key', { replace => [] }, @bad, 'nested_delta_unknown_op' );
    $case->( 'core mode key', { mode => 'full_set', create => [] }, @bad, 'nested_delta_unknown_op' );
    $case->( 'empty object', {}, @bad, 'nested_delta_empty' );
    $case->( 'empty arrays', { create => [], update => [], delete => [] }, @bad, 'nested_delta_empty' );
    $case->( 'create not an array', { create => { label => 'A' } }, @bad, 'nested_items_not_array' );
    $case->( 'delete null', { delete => undef }, @bad, 'nested_items_not_array' );
    my $details = $case->( 'above max_items', {
        create => [ map { { label => $_, price_cents => 1 } } qw(A B C) ],
        update => [ { id => 10, price_cents => 4 } ], delete => [ { id => 11 } ] },
        @bad, 'nested_items_above_maximum' );
    is $details->{maximum}, 4, 'the ceiling is the declared max_items, over all three arrays';
    $details = $case->( 'update without identity', { update => [ { price_cents => 9 } ] }, @bad, 'nested_identity_missing' );
    is_deeply [ @$details{qw(field index operation fields)} ], [ 'choices', 0, 'update', ['id'] ], 'the refusal names the item';
    $case->( 'update null identity', { update => [ { id => undef, price_cents => 9 } ] }, @bad, 'nested_identity_missing' );
    $case->( 'delete without identity', { delete => [ {} ] }, @bad, 'nested_identity_missing' );
    $case->( 'delete null identity', { delete => [ { id => undef } ] }, @bad, 'nested_identity_missing' );
    $case->( 'identity object', { delete => [ { id => { gt => 0 } } ] }, @bad, 'nested_value_not_scalar' );
    $case->( 'one row updated and deleted', { update => [ { id => 10, price_cents => 9 } ], delete => [ { id => 10 } ] },
        @bad, 'nested_duplicate_identity' );
    $case->( 'one row updated twice', { update => [ map { { id => $_, price_cents => 9 } } 10, '10' ] }, @bad, 'nested_duplicate_identity' );
    $case->( 'one row deleted twice', { delete => [ { id => 10 }, { id => '010' } ] }, @bad, 'nested_duplicate_identity' );
    $case->( 'update with identity only', { update => [ { id => 10 } ] }, @bad, 'nested_update_empty' );
    $case->( 'delete with a field', { delete => [ { id => 11, label => 'Meat' } ] }, @bad, 'nested_delete_extra_fields' );
    $case->( 'item not an object', { update => [10] }, @bad, 'nested_item_not_object' );
    $case->( 'create naming an identity', { create => [ { id => 12, label => 'A', price_cents => 1 } ] }, @bad, 'nested_identity_supplied' );
    $case->( 'create missing a required field', { create => [ { label => 'A' } ] },
        422, 'missing_required_write_fields', 'nested_missing_required_write_fields' );
    my @field = (
        [ 'immutable field', locked => 'x', 403, 'operation_forbidden', 'nested_child_field_not_writable' ],
        [ 'parent key',      group_id      => 3,     @bad, 'nested_parent_key_supplied' ],
        [ 'tenant field',    tenant_id     => 8,     @bad, 'nested_tenant_field_supplied' ],
        [ 'server managed',  stamp         => 'now', @bad, 'nested_server_managed_field' ],
        [ 'internal field',  internal_note => 'x',   @bad, 'nested_child_field_unknown' ],
        [ 'unknown field',   nope          => 'x',   @bad, 'nested_child_field_unknown' ],
        [ 'marker',          '$op'         => 'x',   @bad, 'nested_operation_marker' ],
        [ 'object value',    label         => {},    @bad, 'nested_value_not_scalar' ],
        [ 'bad date',        served_on     => '2026-02-30', @bad, undef ],
    );
    for (@field) {
        my ( $name, $field, $value, @want ) = @$_;
        $case->( "update $name", { update => [ { id => 10, $field => $value } ] }, @want );
    }
    $case->( 'too many fields', { update => [ { id => 10, map { ( "f$_" => 1 ) } 1 .. 20 } ] }, @bad, 'nested_api_ceiling_exceeded' );

    my $good = { delete => [ { id => 11 } ] };
    for my $member ( [ expected_count => 2 ], [ returning => ['id'] ], [ conflict_target => ['id'] ], [ upsert_update_fields => ['title'] ] ) {
        my $got = refused( $client, delta( $good, @$member ), @bad, 'nested_member_unsupported', "with $member->[0]" );
        is $got->{field}, $member->[0], 'the member is named';
    }
    refused( $client, { %{ delta($good) }, filters => [] }, @bad, undef, 'without filters' );
    refused( $client, { %{ delta($good) }, operation => 'delete' }, @bad, 'nested_operation_not_insert', 'on delete' );
    refused( $client, delta( $good, assignments => { note => 'x' } ), 422, 'missing_required_write_fields', undef,
        'root fields still answer the root required_on rule' );

    for my $removed (qw(insert update delete)) {
        my $operation = $removed eq 'insert' ? 'create' : $removed;
        my $item = { create => { label => 'A', price_cents => 1 }, update => { id => 10, price_cents => 1 }, delete => { id => 11 } }->{$operation};
        my @left = grep { $_ ne $removed } qw(insert update delete);
        for ( [ relationship => ops => \@left ], [ 'child domain' => child_ops => \@left ] ) {
            my ( $by, @options ) = @$_;
            my $limited = client( $adapter, groups(@options) );
            my $got = refused( $limited, delta( { $operation => [$item] } ), 403, 'write_operation_not_enabled',
                'nested_delta_op_not_allowed', "$operation not allowed by the $by" );
            is $got->{operation}, $operation, 'the operation is named';
        }
    }
    my $scoped = Selecto::Engine->new( domain => groups(), adapter => $adapter );
    ok !eval { Selecto::API::EngineHandler->new->write( $scoped, delta($good) ); 1 }, 'no trusted tenant is refused';
    is $@->code, 'missing_tenant_scope', 'and says so';

    is rows($dbh), $before, 'no refusal changed a row';
    is count_updates($dbh), 0, 'and none wrote the root';
};

subtest 'insert-only relationships keep their answers' => sub {
    my $dbh    = sqlite();
    $dbh->do('DROP TRIGGER delta_groups_count');
    my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
    my $domain = groups( ops => ['insert'] );
    my $client = client( $adapter, $domain );
    refused( $client, delta($_), 422, 'invalid_api_write', 'nested_operation_not_insert', 'update of an insert-only relationship' )
      for $EDIT, [ { label => 'A', price_cents => 1 } ];
    for my $of ( $domain, groups() ) {
        my ( $status, $answer ) = client( $adapter, $of )->( { operation => 'insert', assignments => {
            title => 'New', choices => [ { label => 'One', price_cents => 1 } ] } } );
        is $status, 200, 'an insert still takes an array' or diag explain $answer;
        is $answer->{data}{operation}, 'insert', 'and answers as an insert';
    }
    my $update_only = client( $adapter, groups( ops => ['update'] ) );
    refused( $update_only, { operation => 'insert', assignments => { title => 'New', choices => [ { label => 'A', price_cents => 1 } ] } },
        403, 'write_operation_not_enabled', 'nested_delta_op_not_allowed', 'insert through an update-only relationship' );
    refused( client( $adapter, groups( edge => $_ ) ), delta($EDIT), 422, 'invalid_api_write', 'nested_operation_not_insert',
        'a relationship whose deltas the API cannot express stays insert-only' )
      for { conflict => { child_field => 'stamp' } }, { write => { modes => ['append_only'], create => $T, update => $T } };
};

subtest 'OpenAPI' => sub {
    my $schema = sub {
        my $domain = groups(@_);
        my $api = Selecto::API->new( domain => $domain, base_path => '/api' );
        Selecto::API::EngineHandler->new->describe_openapi($api);
        my $r = $api->request( { method => 'GET', path => '/api/openapi.json' }, {} );
        return JSON::PP->new->decode( $r->{body} )->{components}{schemas}{SelectoWrite}{properties}{assignments}{properties}{choices};
    };
    my $both = $schema->();
    is_deeply $both->{'x-selecto-operations'}, [qw(insert update)], 'both root operations are published';
    is_deeply $both->{'x-selecto-delta-operations'}, [qw(create update delete)], 'and every delta operation';
    is_deeply [ map { $_->{type} } @{ $both->{oneOf} } ], [qw(array object)], 'an array or a delta object';
    my $delta = $both->{oneOf}[1];
    ok !$delta->{additionalProperties}, 'the delta is closed';
    is $delta->{minProperties}, 1, 'and not empty';
    is_deeply [ sort keys %{ $delta->{properties} } ], [qw(create delete update)], 'with one array per operation';
    is $delta->{properties}{update}{maxItems}, 4, 'bounded by max_items';
    my $update = $delta->{properties}{update}{items};
    is_deeply [ sort keys %{ $update->{properties} } ], [qw(id label price_cents served_on vendor_id)], 'only identity and updatable fields';
    is_deeply $update->{required}, ['id'], 'an update must name its row';
    is $update->{properties}{id}{type}, 'integer', 'an identity is not nullable';
    is_deeply [ keys %{ $delta->{properties}{delete}{items}{properties} } ], ['id'], 'a delete takes its identity only';
    ok !exists $delta->{properties}{create}{items}{properties}{id}, 'a create names no identity';

    my $only = $schema->( ops => ['insert'] );
    is $only->{type}, 'array', 'an insert-only relationship stays an array';
    is_deeply $only->{'x-selecto-operations'}, ['insert'], 'of inserts';
    ok !exists $only->{'x-selecto-delta-operations'}, 'with no delta operations';
    my $mutating = $schema->( ops => [qw(update delete)] );
    is $mutating->{type}, 'object', 'a relationship without insert takes the delta only';
    is_deeply $mutating->{'x-selecto-operations'}, ['update'], 'on update';
    is_deeply $mutating->{'x-selecto-delta-operations'}, [qw(update delete)], 'with the allowed operations';
    ok !exists $mutating->{properties}{create}, 'and no create';
};

# What every backend does. $sql, when given, returns and clears the statements
# prepared since it was last called.
sub end_to_end {
    my ( $kind, $dbh, $adapter, $reset, $sql ) = @_;
    my $client = client( $adapter, groups() );

    subtest "$kind: child-only delta" => sub {
        $reset->();
        $sql->() if $sql;
        accepted( $client, delta($EDIT), 'create, update and delete' );
        is rows($dbh), 'Veg:2600,Vegan:2700', 'every child change is stored';
        is count_updates($dbh), 0, 'the parent trigger did not fire';
        if ($sql) {
            my @writes = grep { /\A\s*(?:INSERT|UPDATE|DELETE|MERGE)\b/i } $sql->();
            is scalar(@writes), 1, 'one statement writes the children, none the root' or diag explain \@writes;
            like $writes[0], qr/\AMERGE INTO "delta_choices" .*merge_action\(\)/s, 'and it is a MERGE that returns merge_action()';
        }
        is_deeply $dbh->selectrow_arrayref(q{SELECT group_id, tenant_id FROM delta_choices WHERE label = 'Vegan'}),
          [ 1, 7 ], 'the server set the parent key and tenant';
        accepted( $client, delta( { delete => [ { id => 10 } ] } ), 'a single delete' );
        is rows($dbh), 'Vegan:2700', 'only the named row went';
    };

    subtest "$kind: rows the parent does not own" => sub {
        $reset->();
        my $before = rows($dbh);
        for my $foreign ( [ 'another tenant', 20 ], [ 'another parent', 30 ], [ 'nobody', 999 ] ) {
            my ( $whose, $id ) = @$foreign;
            for my $change ( { delete => [ { id => $id } ] }, { update => [ { id => $id, price_cents => 1 } ] } ) {
                my ($operation) = keys %$change;
                refused( $client, delta( { create => [ { label => 'Ghost', price_cents => 100 } ], %$change } ),
                    422, qr/\A(?:cardinality_mismatch|ambiguous_candidate_identity)\z/, undef, "$operation of a row of $whose" );
                is rows($dbh), $before, 'the sibling create rolled back';
            }
        }
        is_deeply $dbh->selectcol_arrayref('SELECT price_cents FROM delta_choices WHERE id IN (20, 30) ORDER BY id'),
          [ 9900, 100 ], 'the other rows are as they were';
        for my $root ( 2, 999 ) {
            refused( $client, { %{ delta($EDIT) }, filters => [ { field => 'id', op => 'eq', value => $root } ] },
                422, 'cardinality_mismatch', undef, "root $root" );
        }
    };

    subtest "$kind: final collection and references" => sub {
        $reset->();
        my $before = rows($dbh);
        refused( $client, delta( { create => [ map { { label => $_, price_cents => 1 } } qw(A B C) ] } ),
            422, 'invalid_graph', undef, 'a delta that leaves more than max_items' );
        refused( $client, delta( { update => [ { id => 10, price_cents => 1 }, { id => 11, vendor_id => 2 } ] } ),
            422, qr/./, undef, 'a reference to another tenant' );
        is rows($dbh), $before, 'nothing changed';
        accepted( $client, delta( { update => [ { id => 10, vendor_id => 1 }, { id => 11, served_on => '2026-01-02' } ] } ), 'a reference of this tenant' );
        is_deeply $dbh->selectrow_arrayref('SELECT (SELECT vendor_id FROM delta_choices WHERE id = 10), (SELECT served_on FROM delta_choices WHERE id = 11)'),
          [ 1, '2026-01-02' ], 'each row changed only its own fields';
        is rows($dbh), $before, 'and kept the rest';
    };

    subtest "$kind: row revision" => sub {
        $reset->();
        my $guarded = client( $adapter, groups( revision => 1 ) );
        my $token = sub {
            my $engine = Selecto::Engine->new( domain => groups( revision => 1 ), adapter => $adapter, scope => { tenant => 7 } );
            return Selecto::API::EngineHandler->new->resource( $engine, { id => 1, fields => 'title' } )->{row_revision};
        };
        my $before = rows($dbh);
        refused( $guarded, delta($EDIT), 428, 'row_revision_required', undef, 'a missing revision' );
        is rows($dbh), $before, 'nothing changed';
        my $fresh = $token->();
        accepted( $guarded, delta($EDIT), 'a fresh If-Match', 'If-Match' => qq{"$fresh"} );
        is count_updates($dbh), 0, 'the anchor checked the revision without writing the root';
        $dbh->do('UPDATE delta_groups SET version = version + 1 WHERE id = 1');
        $before = rows($dbh);
        my $create = { create => [ { label => 'Late', price_cents => 1 } ] };
        refused( $guarded, delta($create), 412, 'stale_revision', undef, 'a stale If-Match', 'If-Match' => qq{"$fresh"} );
        refused( $guarded, delta( $create, row_revision => $fresh ), 412, 'stale_revision', undef, 'a stale row_revision' );
        is rows($dbh), $before, 'nothing changed';
        accepted( $guarded, delta( $create, row_revision => $token->() ), 'a fresh row_revision' );
    };
}

{
    my $dbh = sqlite();
    my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
    my $reset = sub {
        $dbh->do("DELETE FROM $_") for qw(delta_choices delta_groups delta_vendors);
        $dbh->do($_) for @$SEED;
    };
    end_to_end( 'SQLite', $dbh, $adapter, $reset );

    subtest 'SQLite: root and children' => sub {
        $reset->();
        my $client = client( $adapter, groups() );
        my $body = delta( { update => [ { id => 10, label => 'Vegetarian' } ] }, assignments => { title => 'v2' } );
        refused( $client, $body, 422, 'required_data_rule_pending', 'nested_rule_storage_unsupported',
            'SQLite does not write a table with triggers' );
        $dbh->do('DROP TRIGGER delta_groups_count');
        accepted( $client, $body, 'root and child' );
        is rows($dbh), 'Meat:3000,Vegetarian:2500', 'the child changed';
        is( ( $dbh->selectrow_array('SELECT title FROM delta_groups WHERE id = 1') )[0], 'v2', 'and the root' );
        refused( $client, delta( { delete => [ { id => 20 } ] }, assignments => { title => 'v3' } ),
            422, qr/\A(?:cardinality_mismatch|ambiguous_candidate_identity)\z/, undef, 'a failed child' );
        is( ( $dbh->selectrow_array('SELECT title FROM delta_groups WHERE id = 1') )[0], 'v2', 'rolls the root back' );
    };
}

# A MERGE has no form for some rows; each must fall back to ordered statements.
subtest 'rows that are not merged' => sub {
    # The table, as its catalog has been read.
    our $table = { plain => 1, stamp => 'r', unique => [ ['id'] ], own => [],
        columns => { map { ( $_ => 1 ) } qw(id label price_cents) } };
    { package TestDelta::Adapter; our @ISA = ('Selecto::SQL::ExactTenant'); sub name { 'postgresql' }
        sub new { bless { pg_server_major => $_[1], dbh => { private_selecto_merge_tables => { delta_choices => $table } } }, $_[0] } }
    my $E = 'Selecto::Expression';
    my $node = sub {
        my ( $id, $operation, $assign, $predicate, %more ) = @_;
        my $guards = delete $more{guards};
        my $command = Selecto::Write::Command->new( operation => $operation, relation => 'delta_choices',
            assignments => $assign, ( $predicate ? ( predicate => $predicate ) : () ), %more,
            metadata => { __selecto_insert_types => { id => 'integer', label => 'string', price_cents => 'integer' } } );
        $command = $command->with_foreign_key_guards($guards) if $guards;
        return { id => $id, command => $command };
    };
    my $merge = sub { Selecto::PostgreSQL::Merge->compile_run( TestDelta::Adapter->new( $_[0] ), [ @_[ 1 .. $#_ ] ] ) };
    my $delete = $node->( d => 'delete', {}, $E->eq( id => 11 ) );
    my $update = $node->( u => 'update', { price_cents => 1 }, $E->eq( id => 10 ) );
    my $insert = $node->( i => 'insert', { label => 'A', price_cents => 1 } );
    ok $merge->( 17, $insert, $update, $delete ), 'plain rows are merged on PostgreSQL 17';
    ok !$merge->( 16, $insert, $update, $delete ), 'and not before it';
    ok !$merge->( 17, $delete, $node->( u => 'update', { price_cents => 1 }, $E->eq( id => 10 ),
        guards => [ { field => 'vendor_id', relation => 'delta_vendors', target_field => 'id', value => 1 } ] ) ),
      'a row with a reference guard is not merged';
    ok !$merge->( 17, $delete, $node->( u => 'update', { price_cents => 1 }, $E->all( $E->eq( id => 10 ), $E->eq( price_cents => 2 ) ) ) ),
      'nor one that changes a field it is matched by';
    ok !$merge->( 17, $delete, $node->( i => 'insert', { label => 'A' }, $E->eq( label => 'B' ) ) ),
      'nor an insert that breaks its own condition';
    ok $merge->( 17, $delete, $node->( i => 'insert', { label => 'A' }, $E->eq( label => 'A' ) ) ),
      'an insert that meets it is merged';
};

SKIP: {
    skip 'a disposable PostgreSQL is not configured', 1 unless TestPostgreSQL->configured;
    my $dbh = TestPostgreSQL->connect;
    my $schema = "selecto_perl_api_delta_$$";
    my $owner = $$;
    my $drop = sub {
        return unless $dbh && $$ == $owner;
        delete $dbh->{Callbacks};
        $dbh->rollback unless $dbh->{AutoCommit};
        $dbh->do('SET client_min_messages = warning');
        $dbh->do("DROP SCHEMA IF EXISTS $schema CASCADE");
        my ($left) = $dbh->selectrow_array( 'SELECT count(*) FROM pg_namespace WHERE nspname = ?', undef, $schema );
        return $left;
    };
    my $ok = eval {
        $drop->();
        $dbh->do($_) for "CREATE SCHEMA $schema", "SET search_path TO $schema",
          'CREATE TABLE delta_vendors (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL)',
          'CREATE TABLE delta_groups (id BIGSERIAL PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL,'
          . ' note TEXT, opened_at TIMESTAMP, version INTEGER NOT NULL DEFAULT 1, update_count INTEGER NOT NULL DEFAULT 0)',
          'CREATE FUNCTION delta_count() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN'
          . ' NEW.update_count := OLD.update_count + 1; RETURN NEW; END $$',
          'CREATE TRIGGER delta_groups_count BEFORE UPDATE ON delta_groups FOR EACH ROW EXECUTE FUNCTION delta_count()',
          'CREATE TABLE delta_choices (id BIGSERIAL PRIMARY KEY,'
          . ' group_id BIGINT NOT NULL REFERENCES delta_groups(id) ON DELETE CASCADE, tenant_id INTEGER NOT NULL,'
          . ' label TEXT NOT NULL, price_cents INTEGER NOT NULL, locked TEXT, stamp TEXT,'
          . ' vendor_id INTEGER REFERENCES delta_vendors(id), served_on DATE, internal_note TEXT)';
        my $reset = sub {
            $dbh->do('TRUNCATE delta_choices, delta_groups, delta_vendors');
            $dbh->do($_) for @$SEED;
            $dbh->do(q{SELECT setval(pg_get_serial_sequence('delta_choices', 'id'), 100)});
        };
        my @sql;
        $dbh->{Callbacks} = { prepare => sub { push @sql, $_[1]; return } };
        my $sql = sub { my @seen = @sql; @sql = (); return @seen };
        my $adapter = Selecto->adapter( postgresql => ( dbh => $dbh ) );
        my $major = Selecto::PostgreSQL::Merge->server_major($adapter);
        note "PostgreSQL $major";
        end_to_end( 'PostgreSQL', $dbh, $adapter, $reset, $major >= 17 ? $sql : undef );
        my $client = client( $adapter, groups() );
        my $title = sub { ( $dbh->selectrow_array('SELECT title FROM delta_groups WHERE id = 1') )[0] };

        subtest 'PostgreSQL: root and children' => sub {
            $reset->();
            $sql->();
            accepted( $client, delta( { create => [ { label => 'Keto', price_cents => 2900 } ],
                update => [ { id => 10, label => 'Vegetarian' } ] },
                assignments => { title => 'v2', opened_at => '2026-01-02 03:04:05' } ), 'root and children' );
            my @writes = grep { /\A\s*(?:WITH|INSERT|UPDATE|DELETE|MERGE)\b/i && /delta_(?:groups|choices)/ && !/\A\s*SELECT/i } $sql->();
            is count_updates($dbh), 1, 'the parent trigger fired once';
            is $title->(), 'v2', 'the root changed';
            is rows($dbh), 'Keto:2900,Meat:3000,Vegetarian:2500', 'and the children';
            is scalar( grep { /\AMERGE INTO "delta_choices"/ } @writes ), 1, 'in one MERGE' if $major >= 17;
            refused( $client, delta( { delete => [ { id => 20 } ] }, assignments => { title => 'v3' } ),
                422, qr/\A(?:cardinality_mismatch|ambiguous_candidate_identity)\z/, undef, 'a failed child' );
            is $title->(), 'v2', 'rolls the root back';
            is count_updates($dbh), 1, 'and its trigger';
        };

        subtest 'PostgreSQL: what a parent trigger does is checked' => sub {
            my $trigger = sub {
                my ( $timing, $body ) = @_;
                $dbh->do("CREATE OR REPLACE FUNCTION delta_extra() RETURNS trigger LANGUAGE plpgsql AS \$\$ BEGIN $body RETURN NEW; END \$\$");
                $dbh->do("CREATE $timing ON delta_groups @{[ $timing =~ /CONSTRAINT/ ? 'DEFERRABLE INITIALLY DEFERRED' : '' ]} FOR EACH ROW EXECUTE FUNCTION delta_extra()");
            };
            my $body = delta( { update => [ { id => 10, price_cents => 1 } ] }, assignments => { title => 'v2' } );
            my $extra = q{INSERT INTO delta_choices (group_id, tenant_id, label, price_cents)
                SELECT NEW.id, NEW.tenant_id, 'extra' || n, 1 FROM generate_series(1, 3) n;};
            for my $case ( [ 'rows beyond max_items', 'TRIGGER delta_extra AFTER UPDATE', $extra, 'invalid_graph' ],
                [ 'a new root key', 'TRIGGER delta_extra BEFORE UPDATE', 'NEW.id := 77;', undef ],
                [ 'a deferred trigger', 'CONSTRAINT TRIGGER delta_extra AFTER UPDATE', $extra, 'required_data_rule_pending' ] )
            {
                my ( $name, $timing, $work, $code ) = @$case;
                $reset->();
                my $before = rows($dbh);
                $trigger->( $timing, $work );
                refused( $client, $body, 422, $code // qr/./, undef, $name );
                $dbh->do('DROP TRIGGER delta_extra ON delta_groups');
                is $title->(), 'Meal Plan', 'the root rolled back';
                is rows($dbh), $before, 'with the children';
            }
        };
        1;
    };
    my $error = $@;
    is $drop->(), 0, 'the test schema is gone';
    $dbh->disconnect;
    die $error unless $ok;
}

done_testing;
