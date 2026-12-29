package NestedAnchorStorageCases;

# Read anchors (a reference-only update root with a child insert) on every
# kind of storage, from the round 5 review's p_anchor5:
#   A  the anchor's domain has no rules, on a plain table or one the stored
#      rule path refuses (trigger, view, partitioned, inherited, generated
#      column, referenced ON DELETE CASCADE); the child with or without a
#      rule. A rule-less anchor is never projected, so it is accepted as it
#      was before rule-less rows were projected.
#   B  the anchor's rule reads its stored row normalized (lowercase, then
#      [a-z]+), and nothing is written to the anchor.
#   C  the anchor's collection.sum reads a stored child as stored.
# Used by t/api_nested_anchor.t (SQLite) and t/api_nested_anchor_live.t.

use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

my $T = JSON::PP::true;

sub _relation {
    my ( $table, $is_child, $rules ) = @_;
    my %cols = (
        id     => { type => 'integer', write => ['insert'] },
        title  => { type => 'string',  write => $is_child ? ['insert'] : [ 'insert', 'update' ] },
        amount => { type => 'decimal', write => $is_child ? ['insert'] : [ 'insert', 'update' ] },
        ( $is_child ? ( parent_id => { type => 'integer' } ) : () ),
    );
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %cols ],
        columns      => \%cols,
        ( $rules ? ( rules => $rules ) : () ),
    };
}

sub _anchor {
    my ( $table, $rules, $kid_rules ) = @_;
    my $source = _relation( $table, 0, $rules );
    $source->{associations} = {
        kids => {
            to          => 'kids',
            on          => { id => 'parent_id' },
            join        => 'left',
            cardinality => 'many',
            owned       => $T,
            write       => ['insert'],
            max_items   => 9,
        },
    };
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'Anchor',
        source         => $source,
        schemas        => {
            kids => _relation( 'a5_kids', 1, $kid_rules ),
        },
        writes => {
            insert => { returning => [ 'id', 'title' ] },
            update => {},
        },
    };
}

sub _rules {
    my ( $path, $test, %normalizer ) = @_;
    return { schema => 'selecto.data_rules.v1', normalizers => $normalizer{normalizers} // {},
        definitions => { r => { version => 1, test => $test } },
        bindings => { r => { subject => { scope => 'candidate', path => $path }, rule => { id => 'r', version => 1 },
            ( $normalizer{operations} ? ( operations => $normalizer{operations} ) : () ),
            ( $normalizer{use} ? ( normalizer => $normalizer{use} ) : () ) } } };
}

sub _answer {
    my ($run) = @_;
    return 'OK' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : 'DIED ' . ( "$error" =~ s/\s+/ /gr );
}

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    my $pg = $kind eq 'postgresql';
    my ( $temp, $id, $num ) = $pg ? ( 'TEMP ', 'SERIAL PRIMARY KEY', 'NUMERIC(10,2)' ) : ( '', 'INTEGER PRIMARY KEY', 'NUMERIC' );
    $dbh->do("CREATE ${temp}TABLE a5_kids (id $id, parent_id INTEGER, title TEXT, amount $num)");
    my %setup = $pg ? (
        plain       => ["CREATE TEMP TABLE a5_plain (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC(10,2))"],
        trigger     => [ "CREATE TEMP TABLE a5_trig (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC(10,2))",
            "CREATE FUNCTION pg_temp.a5_noop() RETURNS trigger LANGUAGE plpgsql AS \$\$BEGIN RETURN NEW; END\$\$",
            "CREATE TRIGGER a5_t BEFORE UPDATE ON a5_trig FOR EACH ROW EXECUTE FUNCTION pg_temp.a5_noop()" ],
        partitioned => [ "CREATE TEMP TABLE a5_part (id INTEGER, title TEXT, amount NUMERIC(10,2)) PARTITION BY RANGE (id)",
            "CREATE TEMP TABLE a5_part_1 PARTITION OF a5_part FOR VALUES FROM (0) TO (100000)" ],
        inherits    => [ "CREATE TEMP TABLE a5_inh_base (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC(10,2))",
            "CREATE TEMP TABLE a5_inh () INHERITS (a5_inh_base)" ],
        view        => [ "CREATE TEMP TABLE a5_vbase (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC(10,2))",
            "CREATE TEMP VIEW a5_view AS SELECT id, title, amount FROM a5_vbase" ],
        generated   => ["CREATE TEMP TABLE a5_gen (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC(10,2), twice NUMERIC GENERATED ALWAYS AS (amount * 2) STORED)"],
        cascade_ref => [ "CREATE TEMP TABLE a5_ref (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC(10,2))",
            "CREATE TEMP TABLE a5_ref_child (id INTEGER, p INTEGER REFERENCES a5_ref (id) ON DELETE CASCADE)" ],
      ) : (
        plain   => ["CREATE TABLE a5_plain (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC)"],
        trigger => [ "CREATE TABLE a5_trig (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC)",
            "CREATE TRIGGER a5_t BEFORE UPDATE ON a5_trig BEGIN SELECT 1; END" ],
        view    => [ "CREATE TABLE a5_vbase (id INTEGER PRIMARY KEY, title TEXT, amount NUMERIC)",
            "CREATE VIEW a5_view AS SELECT id, title, amount FROM a5_vbase" ],
      );
    my %table = ( plain => 'a5_plain', trigger => 'a5_trig', partitioned => 'a5_part', inherits => 'a5_inh',
        view => 'a5_view', generated => 'a5_gen', cascade_ref => 'a5_ref' );
    my %base = ( view => 'a5_vbase' );
    for my $k ( sort keys %setup ) { $dbh->do($_) for @{ $setup{$k} } }
    my $kid_rule = _rules( ['title'], { op => 'presence.required' } );
    my $engine = sub { Selecto::Engine->new( domain => Selecto::Domain->parse( dclone( $_[0] ) ), adapter => $adapter ) };
    my $graph = sub {
        my ( $e, $table, $row, %kid ) = @_;
        $e->execute_graph( Selecto::Write::Graph->new( nodes => [
            { id => 'r', reference_only => 1, command => Selecto::Write::Command->new( operation => 'update', relation => $table,
                assignments => {}, predicate => Selecto::Expression->eq( 'id', $row ), expected_count => 1,
                metadata => { returning => ['id'] } ) },
            { id => 'c', command => Selecto::Write::Command->new( operation => 'insert', relation => 'a5_kids',
                assignments => { title => 'kid', %kid } ), bindings => [ { field => 'parent_id', from => 'r', key => 'id' } ] } ] ) );
    };
    my $kids = sub { scalar $dbh->selectrow_array("SELECT count(*) FROM a5_kids WHERE title = 'kid'") };

    # A
    for my $kr ( 'a rule', 'no rules' ) {
        for my $k ( sort keys %setup ) {
            my $t = $table{$k};
            for my $flow ( 'core graph', 'editable insert, then related_write' ) {
                next if !$pg && $flow =~ /related_write/;    # no transaction-scoped editable rows
                $dbh->do("DELETE FROM a5_kids");
                $dbh->do( 'DELETE FROM ' . ( $base{$k} // $t ) );
                $dbh->do( 'INSERT INTO ' . ( $base{$k} // $t ) . " (id, title, amount) VALUES (900, 'seed', 1.50)" );
                my $e = $engine->( _anchor( $t, undef, $kr eq 'a rule' ? $kid_rule : undef ) );
                my $got = _answer( sub {
                    if ( $flow eq 'core graph' ) { $e->transaction( sub { $graph->( $_[0], $t, 900 ) } ) }
                    else {
                        $e->transaction( sub {
                            my $row = $_[0]->write->insert->assignments( id => 901, title => 'new', amount => '1.50' )
                              ->return_for_update( 'id', 'title' )->execute->row;
                            $row->related_write('kids')->insert->assignments( title => 'kid' )->execute;
                        } );
                    }
                } );
                my $label = "$kind: a rule-less anchor on a $k table, child with $kr, $flow";
                # SQLite cannot prove ownership through a view (as before).
                my $want = !$pg && $k eq 'view' ? 'ownership_storage_not_evaluable' : 'OK';
                is( $got, $want, "$label: $want" );
                is( $kids->(), $want eq 'OK' ? 1 : 0, "$label: child stored as answered" );
            }
        }
    }

    # B
    my $lower = _rules( ['title'], { op => 'text.pattern', profile => 'ascii_v1', pattern => '[a-z]+', match => 'full' },
        normalizers => { lower => { version => 1, steps => [ { op => 'text.lowercase', profile => 'ascii_v1' } ] } },
        use => { id => 'lower', version => 1 } );
    for my $stored (qw(ABC abc)) {
        for my $kr ( undef, $kid_rule ) {
            my $label = "$kind: an anchor with a lowercase-normalized [a-z]+ rule, stored '$stored', child "
              . ( $kr ? 'with' : 'without' ) . ' a rule';
            $dbh->do("DELETE FROM a5_kids");
            $dbh->do("DELETE FROM a5_plain");
            $dbh->do( "INSERT INTO a5_plain (id, title, amount) VALUES (900, ?, 1.50)", undef, $stored );
            my $e = $engine->( _anchor( 'a5_plain', $lower, $kr ) );
            is( _answer( sub { $e->transaction( sub { $graph->( $_[0], 'a5_plain', 900 ) } ) } ), 'OK',
                "$label: the rule reads the normalized row" );
            is( $kids->(), 1, "$label: the child is stored" );
            is( scalar $dbh->selectrow_array("SELECT title FROM a5_plain WHERE id = 900"), $stored,
                "$label: nothing is written to the anchor" );
        }
    }

    # C
    my $sum = _rules( ['kids'], { op => 'collection.sum', path => ['amount'], max => '9.996' }, operations => [qw(insert update)] );
    for my $send ( '4.996', '5', '4.99' ) {
        for my $kr ( undef, $kid_rule ) {
            $dbh->do("DELETE FROM a5_kids");
            $dbh->do("DELETE FROM a5_plain");
            $dbh->do("INSERT INTO a5_plain (id, title, amount) VALUES (900, 'seed', 1.50)");
            $dbh->do("INSERT INTO a5_kids (parent_id, title, amount) VALUES (900, 'old', 5)");
            my $e = $engine->( _anchor( 'a5_plain', $sum, $kr ) );
            my $got = _answer( sub { $e->transaction( sub { $graph->( $_[0], 'a5_plain', 900, amount => $send ) } ) } );
            # PostgreSQL stores 4.996 as 5.00; SQLite returns fractional
            # decimals as floats, which collection.sum refuses (fails closed).
            my $want = !$pg || $send ne '4.99' ? 'data_rule_failed' : 'OK';
            my $label = "$kind: an anchor's sum <= 9.996 over a stored 5 and a new $send, child "
              . ( $kr ? 'with' : 'without' ) . ' a rule';
            is( $got, $want, "$label: $want" );
            is( $kids->(), $want eq 'OK' ? 1 : 0, "$label: child stored as answered" );
        }
    }
}

1;
