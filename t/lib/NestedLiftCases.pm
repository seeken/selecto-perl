package NestedLiftCases;

# Nested inserts that run through the stored-rule graph admission (an owned
# relationship with collection flags) store what the scalar insert stores
# when no rule reads the field, and keep their refusal when a rule does.
# Each class is a pair: the accepted nested row, read back equal to the row
# the scalar insert stores from the same values, and the same field with a
# rule that reads it, refused as before. Synthetic data only. Used by
# t/api_nested_insert_lift.t (SQLite) and t/api_nested_insert_lift_live.t
# (PostgreSQL).

use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();

my $T      = JSON::PP::true;
my @TABLES = qw(lf_orders lf_items lf_marks);
my $SCOPE  = { tenant => { required => $T, field => 'tenant_id',
        satisfied_by => ['trusted_context'] } };
my $UTC    = '2026-01-02T03:04:05Z';

sub _ddl {
    my ($kind) = @_;
    my $pg = $kind eq 'postgresql';
    my ( $id, $temp ) = $pg ? ( 'SERIAL PRIMARY KEY', 'TEMP ' ) : ( 'INTEGER PRIMARY KEY', '' );
    my %t = $pg
      ? ( ts => 'TIMESTAMPTZ', naive => 'TIMESTAMP', dbl => 'DOUBLE PRECISION',
          json => 'JSONB', uuid => 'UUID', kind => 'pg_temp.lf_kind', code => 'CHAR(4)' )
      : ( ts => 'TEXT', naive => 'TEXT', dbl => 'REAL', json => 'TEXT', uuid => 'TEXT',
          kind => 'TEXT', code => 'TEXT' );
    return (
        ( $pg ? q{DO $$ BEGIN CREATE TYPE pg_temp.lf_kind AS ENUM ('plain', 'urgent');}
              . q{ EXCEPTION WHEN duplicate_object THEN NULL; END $$} : () ),
        "CREATE ${temp}TABLE lf_orders (id $id, tenant_id TEXT NOT NULL, reference TEXT,"
          . " due_at $t{ts}, stamped_at $t{ts}, touched_at $t{ts})",
        "CREATE ${temp}TABLE lf_items (id $id, tenant_id TEXT NOT NULL, order_id INTEGER NOT NULL,"
          . " position INTEGER, at_utc $t{ts}, at_naive $t{naive}, ratio $t{dbl}, doc $t{json},"
          . " token $t{uuid}, flag BOOLEAN, qty INTEGER, amount $t{dbl}, num_text INTEGER,"
          . " kind $t{kind}, code $t{code}, stamped_at $t{ts}, touched_at $t{ts})",
        "CREATE ${temp}TABLE lf_marks (id $id, tenant_id TEXT NOT NULL, item_id INTEGER NOT NULL,"
          . " at_utc $t{ts})",
    );
}

sub _relation {
    my ( $table, %columns ) = @_;
    my $tenant_field = delete $columns{tenant_field};
    return {
        source_table => $table,
        rows => ($tenant_field ? { tenant => $tenant_field } : 'shared'),
        primary_key => 'id',
        field_order => [ sort keys %columns ],
        columns => {
            map { ( $_ => ref( $columns{$_} ) ? $columns{$_} : { type => $columns{$_} } ) } keys %columns,
        },
    };
}

my %ITEM_TYPES = (
    position => 'integer', at_utc => 'utc_datetime', at_naive => 'naive_datetime',
    ratio => 'float', doc => 'json', token => 'uuid', flag => 'boolean', qty => 'integer',
    amount => 'decimal', num_text => 'string', kind => 'string', code => 'string',
);
my $HIDDEN = { type => 'utc_datetime', hidden => $T };

sub _stamp_cols {
    my ($enabled) = @_;
    return (
        stamped_at => { %$HIDDEN, ( $enabled ? ( value_from => { clock => 'now', on => ['insert'] } ) : () ) },
        touched_at => { %$HIDDEN, ( $enabled ? ( value_from => { clock => 'now', on => [ 'insert', 'update' ] } ) : () ) },
    );
}

sub _marks_schema {
    return _relation( 'lf_marks', tenant_field => 'tenant_id', id => 'integer', tenant_id => 'string',
        item_id => 'integer', at_utc => { type => 'utc_datetime', write => ['insert'] } );
}

sub _items_schema {
    my (%o) = @_;
    my %cols = (
        id        => 'integer',
        tenant_id => 'string',
        order_id  => $o{root} ? { type => 'integer', write => ['insert'] } : 'integer',
        ( map { ( $_ => { type => $ITEM_TYPES{$_}, write => [ 'insert', ( $o{updatable} ? 'update' : () ) ] } ) } keys %ITEM_TYPES ),
        _stamp_cols( $o{stamp} ),
    );
    my $rel = _relation( 'lf_items', tenant_field => 'tenant_id', %cols );
    $rel->{rules} = _reads( [ $o{rule} ], { op => 'presence.required' } ) if $o{rule};
    $rel->{rules} = _trimmed( $o{trim} ) if $o{trim};
    if ( $o{marks} ) {
        $rel->{associations} = {
            marks => {
                to          => 'marks',
                on          => { id => 'item_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => ['insert'],
                max_items   => 5,
            },
        };
    }
    return $rel;
}

# The child domain in scalar form (order_id insertable).
sub items_domain {
    my (%o) = @_;
    my $src = _items_schema(%o);
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => $o{root} ? 'Lift_items_scalar' : 'Lift_items',
        label          => $o{root} ? 'Lift items (scalar)' : 'Lift items',
        source         => $src,
        ( $o{marks} ? ( schemas => { marks => _marks_schema() } ) : () ),
        writes         => { insert => {}, ( $o{updatable} ? ( update => {} ) : () ) },
    };
}

# A required rule on one field with a trimming normalizer.
sub _trimmed {
    my ($field) = @_;
    my $rules = _reads( [$field], { op => 'presence.required' } );
    $rules->{normalizers} = { trim => { version => 1, steps => [ { op => 'text.trim', profile => 'ascii_v1' } ] } };
    $rules->{bindings}{reads}{normalizer} = { id => 'trim', version => 1 };
    return $rules;
}

# A stored (candidate-stage) data rule that reads one path.
sub _reads {
    my ( $path, $test, %extra ) = @_;
    return { schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => { reads => { version => 1, test => $test } },
        bindings => { reads => { subject => { scope => 'candidate', path => $path },
            rule => { id => 'reads', version => 1 }, %extra } } };
}

# The root domain. %o: items => child options, stamp => root stamps,
# rule => 1 for a reading rule on the root, count => 1 for a root rule that
# reads the items collection.
sub orders_domain {
    my (%o) = @_;
    my $item_opts = $o{items} // {};
    my $source = _relation( 'lf_orders', tenant_field => 'tenant_id',
        id        => 'integer',
        tenant_id => 'string',
        reference => { type => 'string', write => ['insert'] },
        due_at    => { type => 'utc_datetime', write => ['insert'] },
        _stamp_cols( $o{stamp} ),
    );
    $source->{associations} = {
        items => {
            to          => 'items',
            on          => { id => 'order_id' },
            join        => 'left',
            cardinality => 'many',
            owned       => $T,
            write       => [ 'insert', ( $item_opts->{updatable} ? 'update' : () ) ],
            max_items   => 5,
        },
    };
    $source->{rules} = _reads( ['items'], { op => 'collection.count', max => 5 }, operations => [qw(insert update)] ) if $o{count};
    $source->{rules} = _reads( ['reference'], { op => 'presence.required' } ) if $o{rule};
    my %schemas = ( items => _items_schema(%$item_opts) );
    $schemas{marks} = _marks_schema() if $item_opts->{marks};
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'Lift_orders',
        label          => 'Lift orders',
        source         => $source,
        schemas        => \%schemas,
        writes         => { insert => { returning => ['id'] } },
    };
}

sub _case {
    my ( $name, $code ) = @_;
    subtest $name => sub {
        my $ok = eval { $code->(); 1 };
        fail( 'the case died: ' . ( $@ // '' ) ) unless $ok;
    };
}

sub _error {
    my ($run) = @_;
    my $ok = eval { $run->(); 1 };
    return undef if $ok;
    my $error = $@;
    return $error if blessed($error) && $error->isa('Selecto::Error');
    return Selecto::Error->new( code => 'untyped', message => "$error" );
}

sub _show {
    my ($error) = @_;
    return 'accepted' unless $error;
    return join ' | ', $error->code, $error->message,
      JSON::PP->new->canonical->encode( $error->details // {} );
}

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    my $pg = $kind eq 'postgresql';
    $dbh->do($_) for _ddl($kind);
    my $handler = Selecto::API::EngineHandler->new;
    my $engine  = sub {
        Selecto::Engine->new( domain => Selecto::Domain->parse( $_[0] ), adapter => $adapter,
            scope => { tenant => 'A' } );
    };
    my $clear = sub { $dbh->do("DELETE FROM $_") for reverse @TABLES };
    my $count = sub { my $n = 0; $n += ( $dbh->selectrow_array("SELECT count(*) FROM $_") )[0] for @TABLES; $n };
    my $text  = sub {
        my ( $table, $field ) = @_;
        return $dbh->selectall_arrayref(
            "SELECT CAST($field AS TEXT) FROM $table ORDER BY id");
    };
    my $nested = sub {
        my ( $doc, $assignments ) = @_;
        return _error( sub { $handler->write( $engine->($doc),
            { operation => 'insert', assignments => $assignments } ) } );
    };
    # What the scalar insert stores for these child values.
    my $scalar_store = sub {
        my ( $field, $value ) = @_;
        $clear->();
        my $error = _error( sub { $handler->write( $engine->( items_domain( root => 1 ) ),
            { operation => 'insert', assignments => { order_id => 1, position => 1, $field => $value } } ) } );
        my $stored = $text->( 'lf_items', $field );
        $clear->();
        return ( $error, $stored );
    };

    # Values the old stored-rule admission refused for a nested row (type
    # or physical storage, or a value it would not convert) that the
    # scalar insert stores. PostgreSQL-only classes need its physical types.
    my @classes = (
        [ 'utc_datetime',               at_utc   => $UTC ],
        [ 'naive_datetime',             at_naive => '2026-01-02T03:04:05' ],
        [ 'float',                      ratio    => 0.25 ],
        [ 'json',                       doc      => '{"a": 1, "b": [1, 2]}' ],
        [ 'uuid',                       token    => '0f8fad5b-d9cb-469f-a165-70867728950e' ],
        [ 'coerced boolean "TRUE"',     flag     => 'TRUE' ],
        [ 'coerced integer " 7 "',      qty      => ' 7 ' ],
        ( $pg
          ? ( [ 'PostgreSQL enum declared string',                kind     => 'urgent' ],
              [ 'PostgreSQL CHAR(4) declared string',             code     => 'ab' ],
              [ 'PostgreSQL DOUBLE PRECISION declared decimal',   amount   => '1.25' ],
              [ 'PostgreSQL INTEGER declared string',             num_text => '42' ] )
          : ( [ 'SQLite REAL declared decimal',                   amount   => '1.25' ],
              [ 'SQLite INTEGER declared string',                 num_text => '42' ] ) ),
    );
    for my $class (@classes) {
        my ( $label, $field, $value ) = @$class;
        _case "$kind: $label: accepted nested, stored as the scalar insert stores it" => sub {
            my ( $scalar_error, $want ) = $scalar_store->( $field, $value );
            ok( !$scalar_error, 'the scalar insert accepts it' ) or diag _show($scalar_error);
            my $error = $nested->( orders_domain(), { reference => 'r',
                items => [ { position => 1 }, { position => 2, $field => $value } ] } );
            ok( !$error, 'the nested insert accepts it' ) or diag _show($error);
            is_deeply( [ $text->( 'lf_items', $field )->[1] ], $want, 'the same stored value' );
            $clear->();
        };
        _case "$kind: $label: a rule that reads the field keeps the refusal" => sub {
            my $error = $nested->( orders_domain( items => { rule => $field } ), { reference => 'r',
                items => [ { position => 1, $field => $value }, { position => 2, $field => $value } ] } );
            is( $error && $error->code, 'required_data_rule_pending', 'refused' ) or diag _show($error);
            is( $error && $error->details->{issue}, 'nested_rule_storage_unsupported', 'the nested issue' );
            is( $error && $error->details->{field}, 'items', 'the relationship' );
            is( $error && $error->details->{index}, 0, 'the first row' );
            is( $count->(), 0, 'nothing written' );
            $clear->();
        };
    }

    # A value of the type that a narrower PostgreSQL column cannot hold is the
    # database's answer, as it is for the scalar insert.
    if ($pg) {
        _case "$kind: a value PostgreSQL cannot convert gets the scalar answer" => sub {
            my ($scalar_error) = $scalar_store->( qty => 3_000_000_000 );
            my $error = $nested->( orders_domain(), { reference => 'r', items => [ { position => 1, qty => 3_000_000_000 } ] } );
            is( $error && $error->code, $scalar_error && $scalar_error->code, 'the same code' )
              or diag _show($error), ' / ', _show($scalar_error);
            is( $error && $error->details->{sqlstate}, '22003', 'the conversion state' );
            is( $count->(), 0, 'nothing written' );
        };
    }

    # Host-bound stamps on the root and on the child.
    my $stamped = sub {
        my ( $table, $field ) = @_;
        return [ map { defined( $_->[0] ) && $_->[0] =~ /\A\d{4}-\d\d-\d\d.\d\d:\d\d:\d\d/ ? 'stamped' : $_->[0] }
            @{ $text->( $table, $field ) } ];
    };
    _case "$kind: root created_at/modified_at stamps: accepted nested, stamped as the scalar insert stamps" => sub {
        my $scalar = Selecto::Domain->parse( orders_domain( stamp => 1 ) );
        my $error = _error( sub { $handler->write( Selecto::Engine->new( domain => $scalar, adapter => $adapter,
            scope => { tenant => 'A' } ), { operation => 'insert', assignments => { reference => 's', due_at => $UTC } } ) } );
        ok( !$error, 'the scalar insert accepts it (no rows)' ) or diag _show($error);
        my %want = map { ( $_ => $stamped->( lf_orders => $_ ) ) } qw(stamped_at touched_at due_at);
        is_deeply( \%want, { stamped_at => ['stamped'], touched_at => ['stamped'], due_at => ['stamped'] },
            'the scalar insert stamps both' );
        $clear->();
        $error = $nested->( orders_domain( stamp => 1 ),
            { reference => 'r', due_at => $UTC, items => [ { position => 1 } ] } );
        ok( !$error, 'the nested insert accepts it' ) or diag _show($error);
        is_deeply( { map { ( $_ => $stamped->( lf_orders => $_ ) ) } qw(stamped_at touched_at due_at) }, \%want,
            'stamped the same' );
        $clear->();
    };
    _case "$kind: root stamps: a root rule keeps the refusal" => sub {
        my $error = $nested->( orders_domain( stamp => 1, rule => 1 ),
            { reference => 'r', items => [ { position => 1 } ] } );
        is( $error && $error->code, 'required_data_rule_pending', 'refused' ) or diag _show($error);
        is( $count->(), 0, 'nothing written' );
        $clear->();
    };
    _case "$kind: child created_at/modified_at stamps: accepted nested, stamped as the scalar insert stamps" => sub {
        my $error = _error( sub { $handler->write( $engine->( items_domain( root => 1, stamp => 1 ) ),
            { operation => 'insert', assignments => { order_id => 1, position => 1 } } ) } );
        ok( !$error, 'the scalar insert accepts it' ) or diag _show($error);
        my %want = map { ( $_ => $stamped->( lf_items => $_ ) ) } qw(stamped_at touched_at);
        is_deeply( \%want, { stamped_at => ['stamped'], touched_at => ['stamped'] }, 'the scalar insert stamps both' );
        $clear->();
        $error = $nested->( orders_domain( items => { stamp => 1 } ),
            { reference => 'r', items => [ { position => 1 } ] } );
        ok( !$error, 'the nested insert accepts it' ) or diag _show($error);
        is_deeply( { map { ( $_ => $stamped->( lf_items => $_ ) ) } qw(stamped_at touched_at) }, \%want,
            'stamped the same' );
        $clear->();
    };
    _case "$kind: child stamps: a rule on the child row keeps the refusal" => sub {
        my $error = $nested->( orders_domain( items => { stamp => 1, rule => 'position' } ),
            { reference => 'r', items => [ { position => 1 } ] } );
        is( $error && $error->code, 'required_data_rule_pending', 'refused' ) or diag _show($error);
        is( $error && $error->details->{issue}, 'nested_rule_storage_unsupported', 'the nested issue' );
        ok( !@{ ( $error && $error->details->{fields} ) // [] }, 'no hidden field named' );
        is( $count->(), 0, 'nothing written' );
        $clear->();
    };

    # A row whose domain has insert rules keeps the full check, after its
    # normalizers, as before: the normalised value is what is stored and
    # what the storage check sees, and an unread field of that row is
    # still refused.
    _case "$kind: a normalised child field is checked after normalisation, as before" => sub {
        my $error = $nested->( orders_domain( items => { trim => 'code' } ),
            { reference => 'r', items => [ { position => 1, code => ' ab ' } ] } );
        if ($pg) {
            is( $error && $error->code, 'required_data_rule_pending', 'CHAR(4) refused' ) or diag _show($error);
            is_deeply( $error && $error->details,
                { issue => 'nested_rule_storage_unsupported', field => 'items', index => 0 }, 'the row' );
            is( $count->(), 0, 'nothing written' );
        }
        else {
            ok( !$error, 'accepted' ) or diag _show($error);
            is_deeply( $text->( lf_items => 'code' ), [ ['ab'] ], 'the normalised value is stored' );
        }
        $clear->();
    };
    _case "$kind: a row with its own insert rule is checked in full" => sub {
        my $error = $nested->( orders_domain( items => { rule => 'position' } ),
            { reference => 'r', items => [ { position => 1, at_utc => $UTC } ] } );
        is( $error && $error->code, 'required_data_rule_pending', 'refused' ) or diag _show($error);
        is_deeply( $error && $error->details->{fields}, ['at_utc'], 'the unread field' );
        is( $count->(), 0, 'nothing written' );
        $clear->();
    };

    # A rule that applies only to update does not read an inserted row.
    _case "$kind: a child rule for update only leaves inserted rows lifted" => sub {
        my $doc = orders_domain( items => { rule => 'at_utc', updatable => 1 } );
        $doc->{schemas}{items}{rules}{bindings}{reads}{operations} = ['update'];
        my $error = $nested->( $doc, { reference => 'r',
            items => [ { position => 1, at_utc => $UTC, flag => 'TRUE', doc => '{"a": 1}' } ] } );
        ok( !$error, 'accepted' ) or diag _show($error);
        is( $count->(), 2, 'two rows' );
        $clear->();
    };

    # A string the JSON encoder refuses (a lone surrogate) in a row whose
    # domain has rules, none for insert, gets the scalar insert's answer:
    # stored on SQLite, the database's conversion refusal on PostgreSQL.
    _case "$kind: a lone surrogate beside an update-only rule gets the scalar answer" => sub {
        my $update_only = sub {
            my ($doc) = @_;
            my $items = $doc->{schemas} && $doc->{schemas}{items} ? $doc->{schemas}{items} : $doc->{source};
            $items->{rules}{bindings}{reads}{operations} = ['update'];
            return $doc;
        };
        my $surrogate = "\x{D800}";
        my $scalar = _error( sub { $handler->write( $engine->( $update_only->( items_domain( root => 1, rule => 'position', updatable => 1 ) ) ),
            { operation => 'insert', assignments => { order_id => 1, position => 1, code => $surrogate } } ) } );
        my $scalar_rows = $count->();
        $clear->();
        my $error = $nested->( $update_only->( orders_domain( items => { rule => 'position', updatable => 1 } ) ),
            { reference => 'r', items => [ { position => 1, code => $surrogate } ] } );
        is( $error && $error->code, $scalar && $scalar->code, 'the same code' ) or diag _show($error), ' / ', _show($scalar);
        is( $error && $error->details->{sqlstate}, $scalar && $scalar->details->{sqlstate}, 'the same SQLSTATE' );
        is( $count->(), $scalar_rows ? $scalar_rows + 1 : 0, 'stored as the scalar insert stores it' );
        is( $error && $error->code, $pg ? 'query_error' : undef, 'typed: stored, or the database refusal' );
        $clear->();
    };

    # A rule of any ancestor that reads into its collection reads the rows
    # below it: the child, and through the core graph (the API nests one
    # level) the grandchild, keep the full check.
    _case "$kind: a root rule that reads the collection keeps the child refusal" => sub {
        my $error = $nested->( orders_domain( count => 1 ),
            { reference => 'r', items => [ { position => 1, at_utc => $UTC } ] } );
        is( $error && $error->code, 'required_data_rule_pending', 'child refused' ) or diag _show($error);
        is( $error && $error->details->{field}, 'items', 'the child relationship' );
        is( $count->(), 0, 'nothing written' );
        $clear->();
    };
    my $three = sub {
        my (%o) = @_;
        my $engine = $engine->( orders_domain( %o, items => { marks => 1 } ) );
        my $graph  = Selecto::Write::Graph->new( nodes => [
            { id => 'order', command => Selecto::Write::Command->new( operation => 'insert',
                relation => 'lf_orders', assignments => { reference => 'r' },
                metadata => { returning => ['id'] } ) },
            { id => 'item', command => Selecto::Write::Command->new( operation => 'insert',
                relation => 'lf_items', assignments => { position => 1 },
                metadata => { returning => ['id'] } ),
              bindings => [ { field => 'order_id', from => 'order', key => 'id' } ] },
            { id => 'mark', command => Selecto::Write::Command->new( operation => 'insert',
                relation => 'lf_marks', assignments => { at_utc => $UTC } ),
              bindings => [ { field => 'item_id', from => 'item', key => 'id' } ] },
        ] );
        return _error( sub { $engine->execute_graph($graph) } );
    };
    _case "$kind: core graph: a root rule that reads the collection keeps the grandchild refusal" => sub {
        my $error = $three->( count => 1 );
        is( $error && $error->code, 'required_data_rule_pending', 'grandchild refused' ) or diag _show($error);
        is( $error && $error->details->{graph_node}, 'mark', 'at the grandchild' ) or diag _show($error);
        is( $count->(), 0, 'nothing written' );
        $clear->();
    };
    _case "$kind: core graph: without the root rule the grandchild is accepted" => sub {
        my $error = $three->();
        ok( !$error, 'accepted' ) or diag _show($error);
        like( $text->( lf_marks => 'at_utc' )->[0][0] // '', qr/\A2026-01-02/, 'stored' );
        is( $count->(), 3, 'three rows' );
        $clear->();
    };
}

1;
