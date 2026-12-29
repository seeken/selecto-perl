package NestedLiftGuardCases;

# The conditions that keep the nested-insert lift safe
# (Selecto::WriteRules::_graph_read_set), one case each: a row is narrowed
# to the fields its governance reads only when it is inserted, its domain
# has no insert rules and no ancestor's rules (any stage, any dependency,
# for that ancestor's own operation) read into its collection; unique_by
# (edge or write), identity_fields and the parent_key of its own
# relationships stay read. Each case would store or answer differently if
# its condition were dropped. Synthetic data only. Used by
# t/api_nested_lift_guards.t (SQLite) and t/api_nested_lift_guards_live.t
# (PostgreSQL).

use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();

my $T   = JSON::PP::true;
my $UTC = '2026-01-02T03:04:05Z';
my %OPS = map { ( $_ => { enabled => $T } ) } qw(insert update delete);

sub _columns_for {
    my ( $types, $writable ) = @_;
    my %w = map { ( $_ => 1 ) } @$writable;
    return {
        map { ( $_ => { type => $types->{$_}, ( $w{$_} ? ( write => [ 'insert', 'update' ] ) : () ) } ) }
          keys %$types,
    };
}

sub _relation {
    my ( $table, $types, $writable, $rules ) = @_;
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %$types ],
        columns      => _columns_for( $types, $writable ),
        ( $rules ? ( rules => $rules ) : () ),
    };
}

# A rules document: name => [ stage, path, test, %binding ].
sub rules {
    my (%b) = @_;
    my $r = { schema => 'selecto.data_rules.v1', normalizers => {}, definitions => {}, bindings => {} };
    for my $name ( sort keys %b ) {
        my ( $stage, $path, $test, %more ) = @{ $b{$name} };
        $r->{definitions}{$name} = { version => 1, test => $test };
        $r->{bindings}{$name} = { subject => { scope => $stage, path => $path },
            rule => { id => $name, version => 1 }, %more };
    }
    return $r;
}

# %o: rules, edge => extra edge keys, items => items options.
sub orders_domain {
    my (%o) = @_;
    my $item_opts = $o{items} // {};
    my $edge_opts = $o{edge}  // {};

    my $items = _relation(
        'lg_items',
        { id => 'integer', order_id => 'integer', position => 'integer',
          qty => 'integer', at_utc => 'utc_datetime', note => 'string', code => 'integer' },
        [qw(position qty at_utc note code)],
        $item_opts->{rules},
    );
    my %schemas = ( items => $items );
    if ( $item_opts->{marks} ) {
        $items->{primary_key} = 'code';
        $items->{columns}{code}{write} = ['insert'];
        $schemas{marks} = _relation(
            'lg_marks',
            { id => 'integer', item_code => 'integer', n => 'integer' },
            ['n'],
        );
        $items->{associations} = {
            marks => {
                to          => 'marks',
                on          => { code => 'item_code' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => ['insert'],
                max_items   => 5,
            },
        };
    }

    my $source = _relation(
        'lg_orders',
        { id => 'integer', reference => 'string', total => 'integer' },
        [qw(reference total)],
        $o{rules},
    );
    $source->{associations} = {
        items => {
            to          => 'items',
            on          => { id => 'order_id' },
            join        => 'left',
            cardinality => 'many',
            owned       => $T,
            write       => [qw(insert update delete)],
            identity    => ['id'],
            max_items   => 5,
            %$edge_opts,
        },
    };
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'Guard_orders',
        label          => 'Guard orders',
        source         => $source,
        schemas        => \%schemas,
        writes         => { insert => { returning => ['id'] }, update => { returning => ['id'] }, delete => { returning => ['id'] } },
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
    my %d = %{ $error->details // {} };
    delete @d{qw(outcomes obligations)};
    return join ' | ', $error->code, $error->message, JSON::PP->new->canonical->encode( \%d );
}

sub _case {
    my ( $name, $code ) = @_;
    subtest $name => sub {
        my $ok = eval { $code->(); 1 };
        fail( 'the case died: ' . ( $@ // '' ) ) unless $ok;
    };
}

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    my $pg = $kind eq 'postgresql';
    my ( $id, $temp ) = $pg ? ( 'SERIAL PRIMARY KEY', 'TEMP ' ) : ( 'INTEGER PRIMARY KEY', '' );
    my $ts = $pg ? 'TIMESTAMPTZ' : 'TEXT';
    $dbh->do("CREATE ${temp}TABLE lg_orders (id $id, reference TEXT, total INTEGER)");
    $dbh->do("CREATE ${temp}TABLE lg_items (id $id, order_id INTEGER NOT NULL, position INTEGER, qty INTEGER,"
        . " at_utc $ts, note TEXT, code INTEGER UNIQUE)");
    $dbh->do("CREATE ${temp}TABLE lg_marks (id $id, item_code INTEGER, n INTEGER)");
    my $handler = Selecto::API::EngineHandler->new;
    my $engine  = sub { Selecto::Engine->new( domain => Selecto::Domain->parse( $_[0] ), adapter => $adapter ) };
    my $reset   = sub {
        $dbh->do("DELETE FROM $_") for qw(lg_marks lg_items lg_orders);
        $dbh->do(q{INSERT INTO lg_orders (id, reference, total) VALUES (900, 'seed', 1)});
        $dbh->do(q{INSERT INTO lg_items (id, order_id, position, qty, note) VALUES (901, 900, 1, 5, 'seeded')});
    };
    my $state = sub {
        return {
            orders => $dbh->selectall_arrayref('SELECT id, reference FROM lg_orders ORDER BY id'),
            items  => $dbh->selectall_arrayref('SELECT id, qty, CAST(at_utc AS TEXT), note, code FROM lg_items ORDER BY id'),
            marks  => $dbh->selectall_arrayref('SELECT item_code, n FROM lg_marks ORDER BY id'),
        };
    };
    my $nested = sub {
        my ( $doc, $assignments ) = @_;
        return _error( sub { $handler->write( $engine->($doc), { operation => 'insert', assignments => $assignments } ) } );
    };
    my $command = sub {
        my ( $operation, $table, $assignments, $row ) = @_;
        return Selecto::Write::Command->new( operation => $operation, relation => $table,
            assignments => $assignments,
            ( defined $row ? ( predicate => Selecto::Expression->eq( 'id', $row ), expected_count => 1 ) : () ),
            metadata => { returning => ['id'] } );
    };
    # nodes: [ id, command, parent id or undef ]
    my $graph = sub {
        my ( $doc, @nodes ) = @_;
        return _error( sub {
            $engine->($doc)->execute_graph( Selecto::Write::Graph->new( nodes => [ map { {
                id => $_->[0], command => $_->[1],
                ( $_->[2] ? ( bindings => [ { field => 'order_id', from => $_->[2], key => 'id' } ] ) : () ),
            } } @nodes ] ) );
        } );
    };
    # The answer the full check gives a nested row: refused at that row.
    my $refused_row = sub {
        my ( $error, $label, $index ) = @_;
        is( $error && $error->code, 'required_data_rule_pending', "$label: refused" ) or diag _show($error);
        is( $error && $error->details->{issue}, 'nested_rule_storage_unsupported', "$label: the nested issue" );
        is( $error && $error->details->{field}, 'items', "$label: the items row" );
        is( $error && $error->details->{index}, $index // 0, "$label: the row" ) if defined $index;
    };
    my $refused_node = sub {
        my ( $error, $label, $node ) = @_;
        is( $error && $error->code, 'required_data_rule_pending', "$label: refused" ) or diag _show($error);
        is( $error && $error->details->{graph_node}, $node, "$label: at node $node" );
    };

    # An update node keeps the full check, even beside a lifted insert and
    # under an update-only rule (the operation guard).
    my $update_only = orders_domain( items => { rules => rules(
        q => [ candidate => ['qty'], { op => 'number.gt', bound => '0' }, operations => ['update'] ] ) } );
    for my $case ( [ "qty ' 7 '", { qty => ' 7 ' } ], [ 'at_utc', { qty => 2, at_utc => $UTC } ] ) {
        my ( $label, $set ) = @$case;
        _case "$kind: an update node under an update-only rule keeps the full check ($label)" => sub {
            $reset->();
            my $before = $state->();
            my $error = $graph->( $update_only,
                [ o => $command->( update => 'lg_orders', { reference => 'x' }, 900 ) ],
                [ a => $command->( insert => 'lg_items', { position => 2, %$set } ), 'o' ],
                [ u => $command->( update => 'lg_items', $set, 901 ), 'o' ] );
            $refused_node->( $error, 'the update row', 'u' );
            is_deeply( $state->(), $before, 'nothing written' );
        };
    }

    # unique_by fields are read, whether declared on the edge or under its
    # write key (which the handler does not admit: the core graph).
    _case "$kind: unique_by [at_utc] on the edge is read: the same instant twice is refused" => sub {
        $reset->();
        my $before = $state->();
        my $error = $nested->( orders_domain( edge => { unique_by => [ ['at_utc'] ] } ),
            { reference => 'r', items => [ { position => 1, at_utc => $UTC },
                { position => 2, at_utc => '2026-01-02T04:04:05+01:00' } ] } );
        $refused_row->( $error, 'a unique_by row' );
        is_deeply( $state->(), $before, 'nothing written' );
    };
    _case "$kind: unique_by [at_utc] on the association is read (core graph): the same instant twice is refused" => sub {
        $reset->();
        my $before = $state->();
        my $error = $graph->( orders_domain( edge => { unique_by => [ ['at_utc'] ] } ),
            [ o => $command->( insert => 'lg_orders', { reference => 'r' } ) ],
            [ i1 => $command->( insert => 'lg_items', { position => 1, at_utc => $UTC } ), 'o' ],
            [ i2 => $command->( insert => 'lg_items', { position => 2, at_utc => '2026-01-02T04:04:05+01:00' } ), 'o' ] );
        is( $error && $error->code, 'required_data_rule_pending', 'refused' ) or diag _show($error);
        like( $error && $error->details->{graph_node} // '', qr/\Ai[12]\z/, 'at an item row' );
        is_deeply( $state->(), $before, 'nothing written' );
    };

    # An ancestor's rule widens its rows to the full check through every
    # dependency, not only its subject: a test or a condition that reads
    # the collection.
    my %reach = (
        'a test that reads the collection' => rules( p => [ candidate => ['reference'],
            { op => 'path.test', path => ['items'], test => { op => 'collection.sum', path => ['qty'], max => '10' } },
            operations => [qw(insert update)] ] ),
        'a condition that reads the collection' => rules( p => [ candidate => ['reference'],
            { op => 'value.eq', value => 'never' },
            operations => [qw(insert update)],
            condition => { op => 'path.test', path => ['items'], test => { op => 'collection.count', min => 1 } } ] ),
    );
    for my $label ( sort keys %reach ) {
        _case "$kind: a parent rule with $label keeps the full check on its rows" => sub {
            $reset->();
            my $before = $state->();
            my $error = $nested->( orders_domain( rules => $reach{$label} ),
                { reference => 'r', items => [ { position => 1, qty => ' 6 ', at_utc => $UTC },
                    { position => 2, qty => ' 6 ', at_utc => $UTC } ] } );
            $refused_row->( $error, 'the row' );
            is_deeply( $state->(), $before, 'nothing written' );
        };
    }

    # Every stage of an ancestor's rules, not only candidate. (An input-stage
    # rule over the collection answers invalid_type before any storage
    # check, so it has no case here.)
    for my $stage (qw(transaction evidence)) {
        _case "$kind: a parent $stage-stage rule that reads the collection keeps the full check" => sub {
            $reset->();
            my $before = $state->();
            my $error = $nested->( orders_domain( rules => rules(
                    p => [ $stage => ['items'], { op => 'collection.count', max => 5 }, operations => [qw(insert update)] ] ) ),
                { reference => 'r', items => [ { position => 1, qty => 1, at_utc => $UTC } ] } );
            $refused_row->( $error, 'the row' );
            is_deeply( $state->(), $before, 'nothing written' );
        };
    }

    # The ancestor's rules for the ancestor's own operation: an update root
    # with an update-only rule over the collection widens an inserted row.
    _case "$kind: an update parent's update-only rule over the collection keeps the inserted row's full check" => sub {
        $reset->();
        my $before = $state->();
        my $error = $graph->( orders_domain( rules => rules( p => [ candidate => ['items'],
                    { op => 'collection.sum', path => ['qty'], max => '10' }, operations => ['update'] ] ) ),
            [ o => $command->( update => 'lg_orders', { reference => 'x' }, 900 ) ],
            [ i => $command->( insert => 'lg_items', { position => 2, qty => ' 6 ', at_utc => $UTC } ), 'o' ] );
        $refused_node->( $error, 'the inserted row', 'i' );
        is_deeply( $state->(), $before, 'nothing written' );
    };

    # The parent_key of the row's own relationships is read.
    _case "$kind: a row's own relationship key is read (code ' 7 ')" => sub {
        $reset->();
        my $before = $state->();
        my $error = $nested->( orders_domain( items => { marks => 1 } ),
            { reference => 'r', items => [ { position => 1, code => ' 7 ' } ] } );
        $refused_row->( $error, 'the row', 0 );
        is_deeply( $state->(), $before, 'nothing written' );
        $reset->();
        ok( !$nested->( orders_domain( items => { marks => 1 } ),
            { reference => 'r', items => [ { position => 1, code => 7 } ] } ), 'code 7 is accepted' );
    };

    # identity_fields are read (a native graph: the handler refuses a row
    # that names its identity).
    _case "$kind: identity_fields are read (position ' 7 ')" => sub {
        $reset->();
        my $before = $state->();
        my $error = $graph->( orders_domain( edge => { identity => ['position'] } ),
            [ o => $command->( insert => 'lg_orders', { reference => 'r' } ) ],
            [ i => $command->( insert => 'lg_items', { position => ' 7 ' } ), 'o' ] );
        $refused_node->( $error, 'the row', 'i' );
        is_deeply( $state->(), $before, 'nothing written' );
    };
}

1;
