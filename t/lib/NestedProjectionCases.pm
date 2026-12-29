package NestedProjectionCases;

# What a graph's rules read is the value each row's own table stores
# (NUMERIC(10,2) on PostgreSQL: "9.996" is stored as 10.00, "1.001" and
# "1.002" both as 1.00), also for a child row whose domain has no rules of
# its own, which an ancestor's collection rule or its edge's unique_by still
# reads. And a read anchor (a reference-only parent) keeps its one empty
# update whatever its stored decimal looks like. The oracle is the stored
# rows: nothing stored may break a rule that applies to it. Synthetic data
# only. Used by t/api_nested_projection.t (SQLite) and
# t/api_nested_projection_live.t (PostgreSQL).

use 5.034;
use strict;
use warnings;
use Test::More;
use B              ();
use JSON::PP       ();
use Math::BigRat   ();
use Scalar::Util   qw(blessed);
use Storable       qw(dclone);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();
use Selecto::PostgreSQL::RuleCandidates ();

my $T = JSON::PP::true;
my %COLS = ( id => 'integer', parent_id => 'integer', title => 'string', amount => 'decimal',
    d => 'date', due => 'utc_datetime' );

sub _relation {
    my ( $table, %o ) = @_;
    my %writable = map { ( $_ => 1 ) } qw(title amount d due);
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %COLS ],
        columns      => {
            map {
                ( $_ => { type => $COLS{$_}, ( $writable{$_} ? ( write => [ 'insert', 'update' ] ) : () ) } )
            } keys %COLS,
        },
        ( $o{rules} ? ( rules => $o{rules} ) : () ),
    };
}

sub _rule {
    my (%o) = @_;
    my $binding = { subject => { scope => 'candidate', path => $o{path} }, rule => { id => 'r', version => 1 } };
    my $ops = $o{ops} // ( ( $o{path}[0] // '' ) eq 'kids' ? [qw(insert update)] : undef );
    $binding->{operations} = $ops if $ops;
    return { schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => { r => { version => 1, test => $o{test} } }, bindings => { r => $binding } };
}

# %o: rules, rel (relationships), root (parent_id writable)
sub _doc {
    my ( $name, $table, %o ) = @_;
    my $source = _relation( $table, rules => $o{rules} );
    my %schemas;
    if ( $o{rel} ) {
        my %assocs;
        for my $rname ( sort keys %{ $o{rel} } ) {
            my $edge = $o{rel}{$rname};
            $schemas{$rname} = $edge->{schema};
            $assocs{$rname} = {
                to          => $rname,
                on          => { id => 'parent_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => ['insert'],
                max_items   => $edge->{max_items} // 9,
                ( $edge->{unique_by} ? ( unique_by => $edge->{unique_by} ) : () ),
            };
        }
        $source->{associations} = \%assocs;
    }
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => $name,
        source         => $source,
        ( keys %schemas ? ( schemas => \%schemas ) : () ),
        writes => {
            insert => { returning => ['id'] },
            update => { returning => ['id'] },
            delete => { returning => ['id'] },
        },
    };
}

sub _edge {
    my ( $doc, %more ) = @_;
    return { schema => $doc->{source}, %more };
}

sub _answer {
    my ($run) = @_;
    return 'OK' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error')
      ? join( ' ', $error->code, ( $error->details // {} )->{rule_code} // () )
      : 'DIED ' . ( "$error" =~ s/\s+/ /gr );
}

sub _number { Math::BigRat->new( "$_[0]" ) }

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    my $pg = $kind eq 'postgresql';
    my ( $id, $temp ) = $pg ? ( 'SERIAL PRIMARY KEY', 'TEMP ' ) : ( 'INTEGER PRIMARY KEY', '' );
    my ( $num, $ts ) = $pg ? ( 'NUMERIC(10,2)', 'TIMESTAMPTZ' ) : ( 'NUMERIC', 'TEXT' );
    $dbh->do("CREATE ${temp}TABLE $_ (id $id, parent_id INTEGER, title TEXT, amount $num, d DATE, due $ts)")
      for qw(np_a np_b);
    my $engine = sub { Selecto::Engine->new( domain => Selecto::Domain->parse( dclone( $_[0] ) ), adapter => $adapter ) };
    my $handler = Selecto::API::EngineHandler->new;
    my $reset = sub {
        $dbh->do("DELETE FROM $_") for qw(np_a np_b);
        $dbh->do(q{INSERT INTO np_a (id, title, amount) VALUES (900, 'seed', 1)});
    };
    my $kids = sub {
        my ($table) = @_;
        return $dbh->selectall_arrayref(
            "SELECT title, CAST(amount AS TEXT) FROM $table WHERE title LIKE 'ck%' ORDER BY id");
    };
    my $command = sub {
        my ( $operation, $table, $assignments, $row ) = @_;
        return Selecto::Write::Command->new( operation => $operation, relation => $table, assignments => $assignments,
            ( defined $row ? ( predicate => Selecto::Expression->eq( 'id', $row ), expected_count => 1 ) : () ),
            metadata => { returning => ['id'] } );
    };
    my $node = sub {
        my ( $id, $cmd, $from, %o ) = @_;
        return { id => $id, command => $cmd, %o,
            ( defined $from ? ( bindings => [ { field => 'parent_id', from => $from, key => 'id' } ] ) : () ) };
    };

    # --- an ancestor's rule over the collection reads the stored values ---
    my %kid_rules = (
        'no rules'           => undef,
        'an update-only rule' => _rule( path => ['amount'], ops => ['update'], test => { op => 'number.lt', bound => '1000' } ),
        'an insert rule'     => _rule( path => ['amount'], test => { op => 'number.lt', bound => '1000' } ),
    );
    my %reach = (
        'sum max 9.996' => [ _rule( path => ['kids'], test => { op => 'collection.sum', path => ['amount'], max => '9.996' } ),
            ['9.996'], sub { my $s = _number(0); $s += _number( $_->[1] ) for @_; $s <= _number('9.996') } ],
        'unique_by amount' => [ _rule( path => ['kids'], test => { op => 'collection.unique_by', paths => [ ['amount'] ] } ),
            [ '1.001', '1.002' ], sub { my %s; !grep { $s{ _number( $_->[1] )->bstr }++ } @_ } ],
    );
    for my $table (qw(np_a np_b)) {
        for my $kr ( sort keys %kid_rules ) {
            for my $re ( sort keys %reach ) {
                my ( $rules, $amounts, $holds ) = @{ $reach{$re} };
                my $child = _doc( 'Kids', $table, ( $kid_rules{$kr} ? ( rules => $kid_rules{$kr} ) : () ) );
                my $doc = _doc( 'Tasks', 'np_a', rules => $rules, rel => { kids => _edge($child) } );
                my $i = 0;
                my @rows = map { +{ title => 'ck' . $i++, amount => $_ } } @$amounts;
                for my $via ( 'handler', 'graph insert root', 'graph update root' ) {
                    $reset->();
                    my $got = _answer( sub {
                        return $handler->write( $engine->($doc), { operation => 'insert',
                            assignments => { title => 'top', kids => dclone( \@rows ) } } ) if $via eq 'handler';
                        my $k = 0;
                        $engine->($doc)->execute_graph( Selecto::Write::Graph->new( nodes => [
                            $node->( 'r', $via =~ /insert/ ? $command->( insert => 'np_a', { title => 'top' } )
                                : $command->( update => 'np_a', { title => 'top' }, 900 ) ),
                            map { $node->( 'c' . $k++, $command->( insert => $table, {%$_} ), 'r' ) } @rows ] ) );
                    } );
                    my $label = "$kind: $re over a child with $kr in " . ( $table eq 'np_a' ? 'the same table' : 'another table' ) . ", $via";
                    my $stored = $kids->($table);
                    ok( $holds->(@$stored), "$label: no stored row breaks the rule" ) or diag "$got " . explain $stored;
                    unlike( $got, qr/\ADIED/, "$label: typed" ) or diag $got;
                    is( $got, 'data_rule_failed ' . ( $re =~ /sum/ ? 'invalid_collection_sum' : 'duplicate_collection_value' ),
                        "$label: refused as the rule fails on the stored values" ) if $pg;
                }
            }
        }
    }

    # --- an ancestor's collection.unique_by finds equal stored decimals ---
    # SQLite returns a stored fractional decimal as a float; it must compare
    # as the decimal it is, not as "not a number".
    for my $kr ( 'no rules', 'an insert rule' ) {
        for my $pair ( [ '1.5', '1.5' ], [ '1.5', '1.50' ], [ 9.99, '9.99' ], [ '0.1', 0.1 ], [ '1', '1.0' ],
            [ '1.5', '2.5' ], [ '0.1', '0.2' ], [ '1', '1.5' ] )
        {
            # Copies: stringifying a native number would make it a string.
            my @text = map { my $c = $_; my $native = !( B::svref_2object( \$c )->FLAGS & B::SVf_POK() ); $native ? "$c" : "'$c'" } @$pair;
            my $same = _number( ( my $x = $text[0] ) =~ tr/'//dr ) == _number( ( my $y = $text[1] ) =~ tr/'//dr );
            for my $via ( 'handler', 'graph' ) {
                my $child = _doc( 'Kids', 'np_b', ( $kid_rules{$kr} ? ( rules => $kid_rules{$kr} ) : () ) );
                my $doc = _doc( 'Tasks', 'np_a', rules => $reach{'unique_by amount'}[0], rel => { kids => _edge($child) } );
                my $i = 0;
                my @rows = map { +{ title => 'ck' . $i++, amount => $_ } } @$pair;
                $reset->();
                my $got = _answer( sub {
                    return $handler->write( $engine->($doc), { operation => 'insert',
                        assignments => { title => 'top', kids => dclone( \@rows ) } } ) if $via eq 'handler';
                    my $k = 0;
                    $engine->($doc)->execute_graph( Selecto::Write::Graph->new( nodes => [
                        $node->( 'r', $command->( insert => 'np_a', { title => 'top' } ) ),
                        map { $node->( 'c' . $k++, $command->( insert => 'np_b', {%$_} ), 'r' ) } @rows ] ) );
                } );
                my $label = "$kind: unique_by amount over [@text], a child with $kr, $via";
                if ($same) {
                    is( $got, 'data_rule_failed duplicate_collection_value', "$label: refused as a duplicate" );
                    is( scalar @{ $kids->('np_b') }, 0, "$label: nothing stored" );
                }
                else {
                    is( $got, 'OK', "$label: accepted" );
                    is( scalar @{ $kids->('np_b') }, 2, "$label: both stored" );
                }
            }
        }
    }

    # --- the edge's unique_by reads the stored values ---
    for my $kr ( 'no rules', 'an update-only rule' ) {
        for my $set ( [ amount => '1.001', '1.002' ], [ d => '2026-01-02', '20260102' ] ) {
            for my $due ( 0, 1 ) {
                my ( $field, @values ) = @$set;
                my $child = _doc( 'Kids', 'np_b', ( $kid_rules{$kr} ? ( rules => $kid_rules{$kr} ) : () ) );
                my $doc = _doc( 'Tasks', 'np_a', rel => { kids => _edge( $child, unique_by => [ [$field] ] ) } );
                $reset->();
                my $i = 0;
                my $got = _answer( sub { $handler->write( $engine->($doc), { operation => 'insert', assignments => {
                    title => 'top', kids => [ map { +{ title => 'ck' . $i++, $field => $_,
                        ( $due ? ( due => '2026-01-02T03:04:05Z' ) : () ) } } @values ] } } ) } );
                my $stored = $dbh->selectcol_arrayref("SELECT CAST($field AS TEXT) FROM np_b ORDER BY id");
                my $label = "$kind: the edge's unique_by [$field] over a child with $kr"
                  . ( $due ? ', rows that also assign a timestamp' : '' );
                ok( !( @$stored == 2 && $stored->[0] eq $stored->[1] ), "$label: no duplicate stored" )
                  or diag "$got " . explain $stored;
                if ( $field eq 'amount' ) { is( $got, 'invalid_graph', "$label: refused" ) if $pg }
                else { isnt( $got, 'OK', "$label: refused" ) }    # 20260102 is not a date the API admits
            }
        }
    }

    # --- a value its column cannot hold is the database's typed answer ---
    # --- statements per rule-less child: none extra without rules; with a
    # parent rule, one SELECT for the row's casts and a savepoint pair, the
    # storage check reused (no second lock or catalog query) ---
    if ($pg) {
        my $count = _rule( path => ['kids'], test => { op => 'collection.count', max => 1000 } );
        my %per_child;
        for my $ruled ( 0, 1 ) {
            my $doc = _doc( 'Tasks', 'np_a', ( $ruled ? ( rules => $count ) : () ),
                rel => { kids => _edge( _doc( 'Kids', 'np_b' ), max_items => 1000 ) } );
            my $e = $engine->($doc);
            my %statements;
            for my $n ( 10, 30 ) {
                $reset->();
                my $sent = 0;
                local $dbh->{Callbacks} = { map { ( $_ => sub { $sent++; return } ) } qw(do prepare prepare_cached) };
                $e->execute_graph( Selecto::Write::Graph->new( nodes => [
                    $node->( 'r', $command->( insert => 'np_a', { title => 'top' } ) ),
                    map { $node->( "c$_", $command->( insert => 'np_b', { title => "ck$_", amount => '1.25', d => '2026-01-02' } ), 'r' ) } 1 .. $n ] ) );
                $statements{$n} = $sent;
            }
            $per_child{$ruled} = ( $statements{30} - $statements{10} ) / 20;
        }
        note "statements per rule-less child: parent without rules $per_child{0}, with a count rule $per_child{1}";
        cmp_ok( $per_child{0}, '<=', 7.5, "$kind: a graph with no rule runs no projection statement per child" );
        cmp_ok( $per_child{1} - $per_child{0}, '<=', 3, "$kind: a projected rule-less child adds one SELECT and a savepoint pair" );
    }

    if ($pg) {
        for my $case ( [ 'a NUMERIC(10,2) overflow', amount => '123456789012' ], [ 'a date that is not one', d => '2026-02-30' ] ) {
            my ( $what, $field, $value ) = @$case;
            my $child = _doc( 'Kids', 'np_b', rules => $kid_rules{'an update-only rule'} );
            my $doc = _doc( 'Tasks', 'np_a', rules => $reach{'sum max 9.996'}[0], rel => { kids => _edge($child) } );
            # (The handler refuses a malformed date itself, before the core.)
            for my $via ( $field eq 'd' ? () : 'handler', 'graph' ) {
                $reset->();
                my $got = _answer( sub {
                    return $handler->write( $engine->($doc), { operation => 'insert',
                        assignments => { title => 'top', kids => [ { title => 'ck0', $field => $value } ] } } ) if $via eq 'handler';
                    $engine->($doc)->execute_graph( Selecto::Write::Graph->new( nodes => [
                        $node->( 'r', $command->( insert => 'np_a', { title => 'top' } ) ),
                        $node->( 'c', $command->( insert => 'np_b', { title => 'ck0', $field => $value } ), 'r' ) ] ) );
                } );
                # A malformed date does not fit its column's type; only the
                # database knows that a number is too large for its precision.
                my $code = $field eq 'd' ? 'invalid_value' : 'query_error';
                is( $got, $code, "$kind: $what in a projected child row, $via: $code" );
                is( scalar @{ $kids->('np_b') }, 0, "$kind: $what in a projected child row, $via: nothing stored" );
            }

            # The cast runs in its own savepoint: the caller's transaction
            # stays usable after the refusal.
            $reset->();
            $dbh->begin_work;
            my $refused = _answer( sub {
                Selecto::PostgreSQL::RuleCandidates->project( $adapter,
                    $command->( insert => 'np_b', { title => 'ck0', $field => $value } ),
                    { title => 'ck0', $field => $value }, { title => 'string', $field => $field eq 'd' ? 'date' : 'decimal' } );
            } );
            my $usable = eval { $dbh->selectrow_array('SELECT 1') };
            $dbh->rollback;
            is( $refused, 'query_error', "$kind: $what in RuleCandidates->project: query_error" );
            is( $usable, 1, "$kind: $what in RuleCandidates->project: the transaction stays usable" );
        }
    }

    # --- read anchors keep their empty update ---
    my %tests = ( amount => { op => 'number.lt', bound => '100' }, title => { op => 'presence.required' } );
    for my $rule (qw(amount title)) {
        for my $table (qw(np_a np_b)) {
            for my $amount ( '9.99', '1.50', '1' ) {
                for my $flow ( 'graph anchor', 'graph anchor after an update', 'transaction: insert, then anchor',
                    'transaction: related_write' )
                {
                    # SQLite has no transaction-scoped editable rows.
                    next if !$pg && $flow =~ /related_write/;
                    $reset->();
                    $dbh->do( 'UPDATE np_a SET amount = ? WHERE id = 900', undef, $amount );
                    my $child = _doc( 'Lines', $table );
                    my $doc = _doc( 'Orders', 'np_a', rules => _rule( path => [$rule], test => $tests{$rule} ),
                        rel => { kids => _edge($child) } );
                    $doc->{writes}{insert}{returning} = [ 'id', 'title' ];
                    my $e = $engine->($doc);
                    my $anchor = sub {
                        my ( $x, $row ) = @_;
                        $x->execute_graph( Selecto::Write::Graph->new( nodes => [
                            $node->( 'r', $command->( update => 'np_a', {}, $row ), undef, reference_only => 1 ),
                            $node->( 'c', $command->( insert => $table, { title => 'ck' } ), 'r' ) ] ) );
                    };
                    my $got = _answer( sub {
                        if ( $flow eq 'graph anchor' ) { $anchor->( $e, 900 ) }
                        elsif ( $flow =~ /after an update/ ) {
                            $e->execute_write( $command->( update => 'np_a',
                                { $rule => $rule eq 'amount' ? $amount : 'seed2' }, 900 ) );
                            $anchor->( $e, 900 );
                        }
                        elsif ( $flow =~ /insert, then/ ) {
                            $e->transaction( sub {
                                my ($tx) = @_;
                                my $r = $tx->execute_write( $command->( insert => 'np_a', { title => 'new', amount => $amount } ) );
                                $anchor->( $tx, $r->values->{id} );
                            } );
                        }
                        else {
                            $e->transaction( sub {
                                my ($tx) = @_;
                                my $row = $tx->write->insert->assignments( title => 'new', amount => $amount )
                                  ->return_for_update( 'id', 'title' )->execute->row;
                                $row->related_write('kids')->insert->assignments( title => 'ck' )->execute;
                            } );
                        }
                    } );
                    my $label = "$kind: a read anchor with a rule on $rule, stored amount $amount, child in "
                      . ( $table eq 'np_a' ? 'the same table' : 'another table' ) . ", $flow";
                    is( $got, 'OK', "$label: accepted" );
                    is( scalar @{ $kids->($table) }, 1, "$label: the child is stored" );
                }
            }
        }
    }
}

1;
