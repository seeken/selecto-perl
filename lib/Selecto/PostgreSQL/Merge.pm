package Selecto::PostgreSQL::Merge;
use 5.034;
use strict;
use warnings;

use Scalar::Util qw(blessed);
use Selecto::Error ();
use Selecto::Write ();

use constant ROW_ID_COL => '__selecto_row_id';
use constant OP_COL     => '__selecto_op';
use constant ACTION_COL => '__selecto_action';

my %CAST_TYPES = (
    integer        => 'BIGINT',
    int            => 'BIGINT',
    bigint         => 'BIGINT',
    smallint       => 'BIGINT',
    serial         => 'BIGINT',
    bigserial      => 'BIGINT',
    decimal        => 'NUMERIC',
    numeric        => 'NUMERIC',
    money          => 'NUMERIC',
    float          => 'DOUBLE PRECISION',
    string         => 'TEXT',
    text           => 'TEXT',
    boolean        => 'BOOLEAN',
    date           => 'DATE',
    datetime       => 'TIMESTAMP',
    naive_datetime => 'TIMESTAMP',
    timestamp      => 'TIMESTAMP',
    utc_datetime   => 'TIMESTAMPTZ',
    timestamptz    => 'TIMESTAMPTZ',
    uuid           => 'UUID',
);

sub server_major {
    my ( $class, $adapter ) = @_;
    return 0 unless blessed($adapter) && $adapter->name eq 'postgresql';
    return $adapter->{pg_server_major} if defined $adapter->{pg_server_major};
    return $adapter->{_pg_server_major} if defined $adapter->{_pg_server_major};
    my $dbh = $adapter->{dbh};
    return 0 unless $dbh;
    my $ver;
    my $ok = eval {
        ($ver) = $dbh->selectrow_array("SELECT current_setting('server_version_num')::int");
        1;
    };
    return 0 unless $ok && defined($ver) && $ver =~ /\A\d+\z/;
    my $major = int( $ver / 10000 );
    $adapter->{_pg_server_major} = $major if $major > 0;
    return $major;
}

sub _quote_ident {
    my ($name) = @_;
    return undef unless defined($name) && $name =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
    return qq{"$name"};
}

sub _extract_eq_preds {
    my ( $out, @exprs ) = @_;
    for my $e (@exprs) {
        next unless defined $e;
        return 0 unless blessed($e) && $e->isa('Selecto::Expression');
        my $kind = $e->kind;
        my $args = $e->arguments;
        if ( $kind eq 'all' || $kind eq 'and' ) {
            my @children = ( @$args == 1 && ref( $args->[0] ) eq 'ARRAY' )
              ? @{ $args->[0] }
              : @$args;
            return 0 unless _extract_eq_preds( $out, @children );
        }
        elsif ( $kind eq 'eq' ) {
            my ( $left, $right ) = @$args;
            my $field;
            if ( blessed($left) && $left->isa('Selecto::Expression') && $left->kind eq 'field' ) {
                $field = $left->arguments->[0];
            }
            elsif ( !ref($left) ) {
                $field = $left;
            }
            else {
                return 0;
            }
            return 0 unless defined($field) && $field =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
            my $val;
            if ( blessed($right) && $right->isa('Selecto::Expression') && $right->kind eq 'literal' ) {
                $val = $right->arguments->[0];
            }
            elsif ( !ref($right) ) {
                $val = $right;
            }
            else {
                return 0;
            }
            if ( exists $out->{$field} ) {
                return 0 unless defined( $out->{$field} ) && defined($val) && "$out->{$field}" eq "$val";
            }
            $out->{$field} = $val;
        }
        else {
            return 0;
        }
    }
    return 1;
}

sub compile_run {
    my ( $class, $adapter, $prepared_nodes ) = @_;
    return undef unless ref($prepared_nodes) eq 'ARRAY' && @$prepared_nodes >= 2;
    return undef unless $class->server_major($adapter) >= 17;

    my $relation = $prepared_nodes->[0]{command}->relation;
    return undef unless defined _quote_ident($relation);

    my ( $has_ins, $has_upd, $has_del ) = ( 0, 0, 0 );
    my ( $match_set, $insert_set );
    my ( %update_set, %returning_set, %field_types, %expected_actions );
    my ( @row_preds, @row_assigns );

    for my $i ( 0 .. $#$prepared_nodes ) {
        my $entry = $prepared_nodes->[$i];
        my $cmd   = $entry->{command};
        my $meta  = $cmd->metadata // {};

        return undef if $entry->{reference_only};
        return undef if $cmd->relation ne $relation;
        return undef if ( $cmd->expected_count // 0 ) != 1;
        return undef if $cmd->query_enforcement;

        # A reference guard is part of the row's own statement; MERGE has no
        # form for it here.
        return undef if @{ $cmd->foreign_key_guards // [] };
        return undef if defined( $meta->{row_revision} ) || $meta->{__selecto_row_revision};
        return undef if ref( $meta->{__selecto_host_bound_fields} ) eq 'ARRAY' && @{ $meta->{__selecto_host_bound_fields} };
        return undef if ref( $meta->{__selecto_post_image} ) eq 'HASH' && keys %{ $meta->{__selecto_post_image} };

        if ( ref( $meta->{__selecto_insert_types} ) eq 'HASH' ) {
            $field_types{$_} //= $meta->{__selecto_insert_types}{$_}
              for keys %{ $meta->{__selecto_insert_types} };
        }
        if ( ref( $entry->{field_types} ) eq 'HASH' ) {
            $field_types{$_} //= $entry->{field_types}{$_}
              for keys %{ $entry->{field_types} };
        }
        if ( ref( $meta->{returning} ) eq 'ARRAY' ) {
            $returning_set{$_} = 1 for @{ $meta->{returning} };
        }

        my $assigns = $cmd->assignments // {};
        my %plain_assigns;
        for my $k ( keys %$assigns ) {
            my $v = $assigns->{$k};
            if ( blessed($v) && $v->isa('Selecto::Expression') ) {
                return undef unless $v->kind eq 'literal';
                $plain_assigns{$k} = $v->arguments->[0];
            }
            elsif ( ref($v) ) {
                return undef;
            }
            else {
                $plain_assigns{$k} = $v;
            }
        }
        $row_assigns[$i] = \%plain_assigns;

        my $op = $cmd->operation;
        if ( $op eq 'insert' ) {
            $has_ins = 1;
            $expected_actions{ $entry->{id} } = 'INSERT';
            my @keys = sort keys %plain_assigns;
            return undef unless @keys;
            if ( !defined $insert_set ) {
                $insert_set = { map { $_ => 1 } @keys };
            }
            else {
                return undef unless scalar(@keys) == scalar( keys %$insert_set );
                for my $k (@keys) { return undef unless $insert_set->{$k} }
            }

            # An insert's own conditions must already hold for its values.
            my %conditions;
            return undef unless _extract_eq_preds( \%conditions, $cmd->predicate, $cmd->scope_predicate );
            for my $k ( keys %conditions ) {
                return undef
                  unless defined( $conditions{$k} )
                  && defined( $plain_assigns{$k} )
                  && "$conditions{$k}" eq "$plain_assigns{$k}";
            }
            $row_preds[$i] = {};
        }
        elsif ( $op eq 'update' ) {
            $has_upd = 1;
            $expected_actions{ $entry->{id} } = 'UPDATE';
            return undef unless keys %plain_assigns;
            $update_set{$_} = 1 for keys %plain_assigns;
            my %preds;
            return undef unless _extract_eq_preds( \%preds, $cmd->predicate, $cmd->scope_predicate );
            return undef unless keys %preds;

            # One source column cannot hold both the matched and the new value.
            return undef if grep { exists $preds{$_} } keys %plain_assigns;
            if ( !defined $match_set ) {
                $match_set = { map { $_ => 1 } keys %preds };
            }
            else {
                return undef unless scalar( keys %preds ) == scalar( keys %$match_set );
                for my $k ( keys %preds ) { return undef unless $match_set->{$k} }
            }
            $row_preds[$i] = \%preds;
        }
        elsif ( $op eq 'delete' ) {
            $has_del = 1;
            $expected_actions{ $entry->{id} } = 'DELETE';
            my %preds;
            return undef unless _extract_eq_preds( \%preds, $cmd->predicate, $cmd->scope_predicate );
            return undef unless keys %preds;
            if ( !defined $match_set ) {
                $match_set = { map { $_ => 1 } keys %preds };
            }
            else {
                return undef unless scalar( keys %preds ) == scalar( keys %$match_set );
                for my $k ( keys %preds ) { return undef unless $match_set->{$k} }
            }
            $row_preds[$i] = \%preds;
        }
        else {
            return undef;
        }
    }

    my @match_fields  = $match_set  ? sort keys %$match_set  : ();
    my @insert_fields = $insert_set ? sort keys %$insert_set : ();
    my @update_fields = sort keys %update_set;
    my @returning     = sort keys %returning_set;

    my %data_seen;
    my @data_fields = sort grep { !$data_seen{$_}++ } ( @match_fields, @insert_fields, @update_fields );

    my %casts;
    for my $f (@data_fields) {
        return undef unless defined _quote_ident($f);
        my $t    = lc( $field_types{$f} // '' );
        my $cast = $CAST_TYPES{$t};
        return undef unless defined $cast;
        $casts{$f} = $cast;
    }

    my @source_cols = ( ROW_ID_COL, OP_COL, @data_fields, map { "__set_$_" } @update_fields );
    my @params;
    my @tuples;
    my $bind = sub {
        my ( $val, $cast ) = @_;
        push @params, $val;
        return sprintf( 'CAST($%d AS %s)', scalar(@params), $cast );
    };

    for my $i ( 0 .. $#$prepared_nodes ) {
        my $entry   = $prepared_nodes->[$i];
        my $op      = $entry->{command}->operation;
        my $assigns = $row_assigns[$i];
        my $preds   = $row_preds[$i];

        my @cells = (
            $bind->( $entry->{id}, 'TEXT' ),
            $bind->( $op,          'TEXT' ),
        );
        for my $f (@data_fields) {
            my $val;
            if ( $op eq 'insert' ) {
                $val = $assigns->{$f};
            }
            elsif ( exists $preds->{$f} ) {
                $val = $preds->{$f};
            }
            elsif ( exists $assigns->{$f} ) {
                $val = $assigns->{$f};
            }
            push @cells, $bind->( $val, $casts{$f} );
        }
        for my $uf (@update_fields) {
            my $is_set = ( $op eq 'update' && exists $assigns->{$uf} ) ? 1 : 0;
            push @cells, $bind->( $is_set, 'BOOLEAN' );
        }
        push @tuples, '(' . join( ', ', @cells ) . ')';
    }

    my $q_op = _quote_ident(OP_COL);
    my $on   = @match_fields
      ? join(
        ' AND ',
        "source.$q_op <> 'insert'",
        map {
            my $q = _quote_ident($_);
            "target.$q = source.$q";
        } @match_fields
      )
      : 'FALSE';

    my @clauses;
    if ($has_del) {
        push @clauses, "WHEN MATCHED AND source.$q_op = 'delete' THEN DELETE";
    }
    if ($has_upd) {
        my @sets = map {
            my $q  = _quote_ident($_);
            my $qs = _quote_ident("__set_$_");
            "$q = CASE WHEN source.$qs THEN source.$q ELSE target.$q END";
        } @update_fields;
        push @clauses, "WHEN MATCHED AND source.$q_op = 'update' THEN UPDATE SET " . join( ', ', @sets );
    }
    if ($has_ins) {
        my $cols = join( ', ', map { _quote_ident($_) } @insert_fields );
        my $vals = join( ', ', map { 'source.' . _quote_ident($_) } @insert_fields );
        push @clauses, "WHEN NOT MATCHED AND source.$q_op = 'insert' THEN INSERT ($cols) VALUES ($vals)";
    }

    my $q_rid = _quote_ident(ROW_ID_COL);
    my $q_act = _quote_ident(ACTION_COL);
    my @ret   = (
        "source.$q_rid AS $q_rid",
        "merge_action() AS $q_act",
        map {
            my $q = _quote_ident($_);
            "target.$q AS $q";
        } @returning,
    );

    my $sql = sprintf(
        'MERGE INTO %s AS target USING (VALUES %s) AS source (%s) ON %s %s RETURNING %s',
        _quote_ident($relation),
        join( ', ', @tuples ),
        join( ', ', map { _quote_ident($_) } @source_cols ),
        $on,
        join( ' ', @clauses ),
        join( ', ', @ret ),
    );

    return {
        sql              => $sql,
        params           => \@params,
        returning_fields => \@returning,
        expected_actions => \%expected_actions,
        relation         => $relation,
    };
}

sub execute_run {
    my ( $class, $adapter, $compiled, $prepared_nodes ) = @_;
    my $dbh = $adapter->{dbh};
    Selecto::Error->throw( 'invalid_connection', 'PostgreSQL MERGE requires an active dbh' )
      unless $dbh;

    my $sth = $dbh->prepare( $compiled->{sql} );
    $sth->execute( @{ $compiled->{params} } );
    my $rows = $sth->fetchall_arrayref( {} );

    my %results;
    my $expected = $compiled->{expected_actions};
    my $ret_fields = $compiled->{returning_fields};

    for my $row (@$rows) {
        my $rid    = $row->{ ROW_ID_COL() };
        my $action = uc( $row->{ ACTION_COL() } // '' );
        my $want   = defined($rid) ? $expected->{$rid} : undef;
        Selecto::Error->throw(
            'cardinality_mismatch',
            'PostgreSQL MERGE action did not match expected row operation',
            { row_id => $rid, expected => $want, actual => $action },
          )
          unless defined($want) && $action eq $want && !exists( $results{$rid} );

        my %vals;
        for my $rf (@$ret_fields) {
            $vals{$rf} = $row->{$rf} if exists $row->{$rf};
        }
        $results{$rid} = Selecto::Write::Result->new(
            operation     => lc($action),
            affected_rows => 1,
            values        => \%vals,
            metadata      => { strategy => 'merge' },
        );
    }

    if ( scalar( keys %results ) != scalar(@$prepared_nodes) ) {
        Selecto::Error->throw(
            'cardinality_mismatch',
            'PostgreSQL MERGE affected fewer rows than expected',
            { expected => scalar(@$prepared_nodes), actual => scalar( keys %results ) },
        );
    }

    return \%results;
}

1;
