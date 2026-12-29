package NestedTreeCases;

# Nested inserts into a tree-shaped table: parent and child domains over one
# table (tasks and their subtasks). The parent has a required rule,
# amount < 10, on a NUMERIC(10,2) column; "9.996" is stored as 10.00 on
# PostgreSQL, so the rule must see the stored value and refuse it, as the
# scalar insert does. A child row checked in the same table must not change
# the types the parent's rule is projected with. SQLite stores the value as
# sent (9.996 < 10) and accepts, as its scalar insert does. Synthetic data
# only. Used by t/api_nested_tree.t (SQLite) and t/api_nested_tree_live.t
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
use Selecto::Write              ();

my $T   = JSON::PP::true;
my $UTC = '2026-01-02T03:04:05Z';
my %COLUMNS = ( id => 'integer', parent_id => 'integer', title => 'string',
    amount => 'decimal', due => 'utc_datetime' );

sub _below_ten {
    return { schema => 'selecto.data_rules.v1', normalizers => {},
        definitions => { below => { version => 1, test => { op => 'number.lt', bound => '10' } } },
        bindings => { below => { subject => { scope => 'candidate', path => ['amount'] },
            rule => { id => 'below', version => 1 } } } };
}

sub _relation {
    my ( $table, %o ) = @_;
    my %writable = map { ( $_ => 1 ) } qw(title amount due), ( $o{root} ? ('parent_id') : () );
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %COLUMNS ],
        columns      => {
            map {
                ( $_ => { type => $COLUMNS{$_}, ( $writable{$_} ? ( write => ['insert'] ) : () ) } )
            } keys %COLUMNS,
        },
        ( $o{rule} ? ( rules => _below_ten() ) : () ),
    };
}

sub _merge_child {
    my ( $child_doc, $schemas, $prefix ) = @_;
    my $child_src = $child_doc->{source};
    if ( my $cschemas = $child_doc->{schemas} ) {
        my %remap;
        for my $k ( sort keys %$cschemas ) {
            my $nk = "${prefix}_${k}";
            $remap{$k} = $nk;
            $schemas->{$nk} = $cschemas->{$k};
        }
        my $relink;
        $relink = sub {
            my ($rel) = @_;
            return unless ref( $rel->{associations} ) eq 'HASH';
            for my $a ( values %{ $rel->{associations} } ) {
                $a->{to} = $remap{ $a->{to} } if exists $remap{ $a->{to} };
            }
        };
        $relink->($child_src);
        $relink->( $schemas->{$_} ) for values %remap;
    }
    return $child_src;
}

sub domain {
    my ( $name, $table, %o ) = @_;
    ( my $clean_name = $name ) =~ s/\s+/_/g;
    my $source = _relation( $table, rule => $o{rule}, root => $o{root} );
    my %schemas;
    if ( $o{relationships} ) {
        my %assocs;
        for my $rname ( sort keys %{ $o{relationships} } ) {
            my ( $child_key, $child_doc ) = @{ $o{relationships}{$rname} };
            $schemas{$rname} = _merge_child( $child_doc, \%schemas, $rname );
            $assocs{$rname} = {
                to          => $rname,
                on          => { id => $child_key },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => ['insert'],
                max_items   => 5,
            };
        }
        $source->{associations} = \%assocs;
    }
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => $clean_name,
        label          => $name,
        source         => $source,
        ( keys %schemas ? ( schemas => \%schemas ) : () ),
        writes         => { insert => { returning => ['id'] } },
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

sub _answer {
    my ($error) = @_;
    return 'OK' unless $error;
    return join ' ', $error->code, ( ( $error->details // {} )->{rule_code} // () );
}

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    my $pg = $kind eq 'postgresql';
    my ( $id, $temp ) = $pg ? ( 'SERIAL PRIMARY KEY', 'TEMP ' ) : ( 'INTEGER PRIMARY KEY', '' );
    my $num = $pg ? 'NUMERIC(10,2)' : 'NUMERIC';
    my $ts  = $pg ? 'TIMESTAMPTZ'   : 'TEXT';
    $dbh->do("CREATE ${temp}TABLE nt_tasks (id $id, parent_id INTEGER, title TEXT, amount $num, due $ts)");
    $dbh->do("CREATE ${temp}TABLE nt_lines (id $id, parent_id INTEGER, title TEXT, amount $num, due $ts)");
    my $handler = Selecto::API::EngineHandler->new;
    my $engine  = sub { Selecto::Engine->new( domain => Selecto::Domain->parse( $_[0] ), adapter => $adapter ) };
    my $clear   = sub { $dbh->do("DELETE FROM $_") for qw(nt_tasks nt_lines) };
    my $rows    = sub {
        my ($table) = @_;
        return $dbh->selectall_arrayref("SELECT title, CAST(amount AS TEXT) FROM $table ORDER BY id");
    };
    my $insert = sub {
        my ( $doc, $assignments ) = @_;
        $clear->();
        my $error = _error( sub { $handler->write( $engine->($doc),
            { operation => 'insert', assignments => $assignments } ) } );
        return ( _answer($error), { tasks => $rows->('nt_tasks'), lines => $rows->('nt_lines') } );
    };

    # The reference: the scalar insert of the parent row alone.
    my ( $want, $want_rows ) = $insert->( domain( 'Tasks', 'nt_tasks', rule => 1 ),
        { title => 'root', amount => '9.996' } );
    is( $want, $pg ? 'data_rule_failed numeric_bound' : 'OK', "$kind: the scalar insert's answer" );
    my $root_rows = $want_rows->{tasks};

    my $subtasks = domain( 'Subtasks', 'nt_tasks' );
    my $tree     = domain( 'Tasks', 'nt_tasks', rule => 1,
        relationships => { subtasks => [ parent_id => $subtasks ] } );
    for my $case (
        [ 'the child row does not assign amount',   { title => 'child' } ],
        [ 'the child row assigns amount',            { title => 'child', amount => '1.00' } ],
        [ 'the child row assigns a lifted type',     { title => 'child', due => $UTC } ],
      )
    {
        my ( $label, $child ) = @$case;
        my ( $got, $stored ) = $insert->( $tree, { title => 'root', amount => '9.996', subtasks => [$child] } );
        is( $got, $want, "$kind: same table, $label: the scalar insert's answer" );
        is_deeply( $stored->{tasks}[0], $root_rows->[0], "$kind: same table, $label: the root row as the scalar insert stores it" )
          or diag explain $stored;
    }

    # Two sibling collections over the parent's own table.
    my $twins = domain( 'Tasks', 'nt_tasks', rule => 1, relationships => {
        subtasks => [ parent_id => $subtasks ], followups => [ parent_id => domain( 'Followups', 'nt_tasks' ) ] } );
    my ( $got, $stored ) = $insert->( $twins, { title => 'root', amount => '9.996',
        subtasks => [ { title => 'a', amount => '1.00' } ], followups => [ { title => 'b', due => $UTC } ] } );
    is( $got, $want, "$kind: two sibling collections over the parent's table: the scalar insert's answer" );
    is_deeply( $stored->{tasks}[0], $root_rows->[0], "$kind: two sibling collections: the root row as stored by the scalar insert" );

    # Two sibling collections over one other table, one ruled, one not.
    my $lines = domain( 'Orders', 'nt_tasks', relationships => {
        ruled => [ parent_id => domain( 'Ruled lines', 'nt_lines', rule => 1 ) ],
        plain => [ parent_id => domain( 'Plain lines', 'nt_lines' ) ] } );
    my ($line_want) = $insert->( domain( 'Ruled lines', 'nt_lines', rule => 1, root => 1 ),
        { title => 'ruled', amount => '9.996', parent_id => 1 } );
    ($got) = $insert->( $lines, { title => 'o', ruled => [ { title => 'ruled', amount => '9.996' } ],
        plain => [ { title => 'plain', amount => '1.00', due => $UTC } ] } );
    is( $got, $line_want, "$kind: a ruled and an unruled sibling over one table: the scalar insert's answer" );

    # Through the core graph: a same-table descendant two levels down.
    my $three = domain( 'Tasks', 'nt_tasks', rule => 1, relationships => {
        subtasks => [ parent_id => domain( 'Subtasks', 'nt_tasks', relationships => {
            steps => [ parent_id => domain( 'Steps', 'nt_tasks' ) ] } ) ] } );
    $clear->();
    my $error = _error( sub {
        $engine->($three)->execute_graph( Selecto::Write::Graph->new( nodes => [
            { id => 'root', command => Selecto::Write::Command->new( operation => 'insert', relation => 'nt_tasks',
                assignments => { title => 'root', amount => '9.996' }, metadata => { returning => ['id'] } ) },
            { id => 'sub', command => Selecto::Write::Command->new( operation => 'insert', relation => 'nt_tasks',
                assignments => { title => 'sub' }, metadata => { returning => ['id'] } ),
              bindings => [ { field => 'parent_id', from => 'root', key => 'id' } ] },
            { id => 'step', command => Selecto::Write::Command->new( operation => 'insert', relation => 'nt_tasks',
                assignments => { title => 'step', amount => '1.00', due => $UTC } ),
              bindings => [ { field => 'parent_id', from => 'sub', key => 'id' } ] },
        ] ) );
    } );
    is( _answer($error), $want, "$kind: core graph, a same-table row two levels down: the scalar insert's answer" );
    is_deeply( $rows->('nt_tasks')->[0], $root_rows->[0], "$kind: core graph: the root row as the scalar insert stores it" );
    $clear->();
}

1;
