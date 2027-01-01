package Selecto::PostgreSQL::Merge;
use 5.034;
use strict;
use warnings;

use Cpanel::JSON::XS ();
use Scalar::Util     qw(blessed);
use Selecto::Error   ();
use Selecto::Write   ();

use constant ROW_ID_COL => '__selecto_row_id';
use constant OP_COL     => '__selecto_op';
use constant ACTION_COL => '__selecto_action';
use constant CHECK_COL  => '__selecto_check';
use constant CHOICE_COL => '__selecto_choice';
use constant SCOPE_COL  => '__selecto_in_scope';

# The declared types a run may carry, by the kind of value they hold. Values are
# bound as the column's own type, never cast to these.
my %VALUE_KINDS = (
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

# Type names of pg_catalog. It is searched first, so for a relation of one of
# these names the name does not mean the relation's row type.
my %CATALOG_TYPE = map { ( $_ => 1 ) } qw(
  aclitem any anyarray anycompatible anycompatiblearray anycompatiblemultirange
  anycompatiblenonarray anycompatiblerange anyelement anyenum anymultirange
  anynonarray anyrange bit bool box bpchar bytea char cid cidr circle cstring
  date datemultirange daterange event_trigger fdw_handler float4 float8
  gtsvector index_am_handler inet int2 int2vector int4 int4multirange int4range
  int8 int8multirange int8range internal interval json jsonb jsonpath
  language_handler line lseg macaddr macaddr8 money name numeric nummultirange
  numrange oid oidvector path point polygon record refcursor regclass
  regcollation regconfig regdictionary regnamespace regoper regoperator regproc
  regprocedure regrole regtype table_am_handler text tid time timestamp
  timestamptz timetz trigger tsm_handler tsmultirange tsquery tsrange
  tstzmultirange tstzrange tsvector txid_snapshot unknown uuid varbit varchar
  void xid xid8 xml
);

sub server_major {
    my ( $class, $adapter ) = @_;
    return 0 unless blessed($adapter) && $adapter->name eq 'postgresql';
    return $adapter->{pg_server_major}  if defined $adapter->{pg_server_major};
    return $adapter->{_pg_server_major} if defined $adapter->{_pg_server_major};
    my $dbh = $adapter->{dbh};
    return 0 unless $dbh;
    my $ver;
    my $ok = eval {
        ($ver) = $dbh->selectrow_array(
            "SELECT current_setting('server_version_num')::int");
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
        next     unless defined $e;
        return 0 unless blessed($e) && $e->isa('Selecto::Expression');
        my $kind = $e->kind;
        my $args = $e->arguments;
        if ( $kind eq 'all' || $kind eq 'and' ) {
            my @children =
              ( @$args == 1 && ref( $args->[0] ) eq 'ARRAY' )
              ? @{ $args->[0] }
              : @$args;
            return 0 unless _extract_eq_preds( $out, @children );
        }
        elsif ( $kind eq 'eq' ) {
            my ( $left, $right ) = @$args;
            my $field;
            if (   blessed($left)
                && $left->isa('Selecto::Expression')
                && $left->kind eq 'field' )
            {
                $field = $left->arguments->[0];
            }
            elsif ( !ref($left) ) {
                $field = $left;
            }
            else {
                return 0;
            }
            return 0
              unless defined($field) && $field =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
            my $val;
            if (   blessed($right)
                && $right->isa('Selecto::Expression')
                && $right->kind eq 'literal' )
            {
                $val = $right->arguments->[0];
            }
            elsif ( !ref($right) ) {
                $val = $right;
            }
            else {
                return 0;
            }
            if ( exists $out->{$field} ) {
                return 0
                  unless defined( $out->{$field} )
                  && defined($val)
                  && "$out->{$field}" eq "$val";
            }
            $out->{$field} = $val;
        }
        else {
            return 0;
        }
    }
    return 1;
}

# The matched values as one string, equal for two spellings of one value (1 and
# 01, a uuid in either case). A type of many spellings adds nothing to it.
sub _match_key {
    my ( $values, $kinds ) = @_;
    return join "\0", map {
        my $value = lc( $values->{$_} // '' );
        $value =~ s/[\s{}+-]+//g;
        $value =~ s/\A0+(?=\d)//;
        $value =~ s/(\.\d*?)0+\z/$1/ if $kinds->{$_} eq 'NUMERIC';
        $value =~ s/\.\z//           if $kinds->{$_} eq 'NUMERIC';
        $value;
    } grep { $kinds->{$_} =~ /\A(?:BIGINT|NUMERIC|TEXT|UUID)\z/ }
      sort keys %$values;
}

# Whether two rows of the run may name one stored row. MERGE refuses to change
# a row twice and does not see a row that the same run inserts.
sub _may_share_row {
    my ( $nodes, $row_preds, $row_assigns, $match_set, $kinds ) = @_;
    return 0 unless $match_set;
    my %seen;
    for my $i ( 0 .. $#$nodes ) {
        my $command = $nodes->[$i]{command};
        my $values  = $row_preds->[$i];
        if ( $command->operation eq 'insert' ) {
            my $assigned = $row_assigns->[$i];
            my $primary  = $command->metadata->{__selecto_primary_key} // 'id';

            # The database generates this row's key: no other row names it.
            next
              if grep { $match_set->{$_} && !exists $assigned->{$_} }
              ref($primary) eq 'ARRAY' ? @$primary : $primary;
            return 1 if grep { !exists $assigned->{$_} } keys %$match_set;
            $values = { map { ( $_ => $assigned->{$_} ) } keys %$match_set };
        }
        return 1 if $seen{ _match_key( $values, $kinds ) }++;
    }
    return 0;
}

# What the table itself says about the order of its rows: the columns of each
# unique index or exclusion constraint, those of its expressions and predicate
# included, and those that refer to rows of the same table. It is read once for
# each connection and table. "stamp" names the indexes and constraints that were
# read; the MERGE computes it again and changes nothing if it differs (see
# compile_run), so a table that has changed since is noticed without a statement
# of its own. An index is never altered in place: a new one has a new oid.
my $STAMP = <<'SQL';
(SELECT pg_catalog.concat_ws(':', c.relkind, c.relhassubclass,
    (SELECT pg_catalog.string_agg(CAST(i.indexrelid AS pg_catalog.text), ',' ORDER BY i.indexrelid)
       FROM pg_catalog.pg_index i WHERE i.indrelid = c.oid AND (i.indisunique OR i.indisexclusion)),
    '/', (SELECT pg_catalog.string_agg(CAST(k.oid AS pg_catalog.text), ',' ORDER BY k.oid)
       FROM pg_catalog.pg_constraint k WHERE k.conrelid = c.oid AND k.confrelid = c.oid AND k.contype = 'f'))
  FROM pg_catalog.pg_class c WHERE c.oid = pg_catalog.to_regclass(CAST(%s AS pg_catalog.text)))
SQL

sub _table_facts {
    my ( $adapter, $relation, $fields ) = @_;
    my $dbh   = $adapter->{dbh};
    my $known = $dbh->{private_selecto_merge_tables} //= {};
    my $facts = $known->{$relation};

    # A column that was not there before may be an indexed one, renamed.
    return $facts if $facts && !grep { !$facts->{columns}{$_} } @$fields;
    my $row;
    my $ok = eval {
        $row = $dbh->selectrow_arrayref(
            'SELECT ' . sprintf( $STAMP, '$1' ) . q{,
            CASE WHEN c.relkind = 'r' AND NOT c.relhassubclass THEN 1 ELSE 0 END,
            CAST((SELECT pg_catalog.json_agg(a.attname) FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) AS pg_catalog.text),
            CAST((SELECT pg_catalog.json_agg(a.attname) FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                  AND NOT a.atthasdef AND a.attidentity = '') AS pg_catalog.text),
            CAST((SELECT pg_catalog.json_agg(pg_catalog.json_build_array(
                    CASE WHEN i.indexprs IS NULL AND NOT i.indnullsnotdistinct THEN 1 ELSE 0 END,
                    (SELECT pg_catalog.json_agg(
                    CASE WHEN a.attgenerated = '' THEN CAST(a.attname AS pg_catalog.text) ELSE '*' END)
                FROM pg_catalog.pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0
                 AND (a.attnum = ANY((CAST(i.indkey AS pg_catalog.int2[]))[0 : i.indnkeyatts - 1])
                  OR EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                    WHERE d.classid = CAST('pg_catalog.pg_class' AS pg_catalog.regclass) AND d.objid = i.indexrelid
                      AND d.refclassid = CAST('pg_catalog.pg_class' AS pg_catalog.regclass)
                      AND d.refobjid = c.oid AND d.refobjsubid = a.attnum
                      AND (i.indexprs IS NOT NULL OR i.indpred IS NOT NULL))))))
                FROM pg_catalog.pg_index i WHERE i.indrelid = c.oid AND (i.indisunique OR i.indisexclusion)) AS pg_catalog.text),
            CAST((SELECT pg_catalog.json_agg(DISTINCT CAST(a.attname AS pg_catalog.text))
                FROM pg_catalog.pg_constraint k JOIN pg_catalog.pg_attribute a
                  ON a.attrelid = k.conrelid AND a.attnum = ANY(k.conkey)
                WHERE k.conrelid = c.oid AND k.confrelid = c.oid AND k.contype = 'f') AS pg_catalog.text)
            FROM pg_catalog.pg_class c WHERE c.oid = pg_catalog.to_regclass(CAST($1 AS pg_catalog.text))},
            undef, _quote_ident($relation)
        );
        1;
    };
    die $adapter->normalize_error($@) unless $ok;
    delete $known->{$relation};
    return unless $row;
    my $json = Cpanel::JSON::XS->new->utf8(0);
    my ( $columns, $blank, $unique, $own ) =
      map { defined($_) ? $json->decode($_) : [] } @{$row}[ 2 .. 5 ];
    return $known->{$relation} = {
        stamp   => $row->[0],
        plain   => $row->[1],
        columns => { map { ( $_ => 1 ) } @$columns },
        blank   => { map { ( $_ => 1 ) } @$blank },
        unique  => [ map { $_->[1] // ['*'] } @$unique ],
        nulls   => [ map { $_->[0] } @$unique ],
        own     => $own,
    };
}

# Whether the outcome depends on the order of the rows, by what the domain
# declares and the table has. MERGE changes them in the order of its join, so a
# unique value that one row gives up and another takes may collide, and it checks
# a reference between them only at the end, when a row that a sibling refers to
# is gone.
sub _depends_on_order {
    my ( $nodes, $row_assigns, $match_set, $facts ) = @_;
    my $metadata = $nodes->[0]{command}->metadata;
    my $unique   = $metadata->{__selecto_unique_keys} // {};
    for my $key ( values %$unique, @{ $facts->{unique} } ) {
        my $any = grep { $_ eq '*' } @$key;
        my ( $updated, $touched ) = ( 0, 0 );
        for my $i ( 0 .. $#$nodes ) {
            my $update   = $nodes->[$i]{command}->operation eq 'update';
            my $assigned = $any
              || grep { exists $row_assigns->[$i]{$_} } @$key;
            $updated++ if $update && $assigned;
            $touched++ if !$update || $assigned;
        }
        return 1 if $updated && $touched > 1;
    }

    # A new row may take the unique value of a deleted one. Not if it leaves a
    # part of it null, nor if the rows are matched by the whole key: then
    # _may_share_row has compared the values.
    my @deleted =
      grep { $nodes->[$_]{command}->operation eq 'delete' } 0 .. $#$nodes;
    my @new =
      grep { $nodes->[$_]{command}->operation eq 'insert' } 0 .. $#$nodes;
    for my $n ( @deleted && @new ? 0 .. $#{ $facts->{unique} } : () ) {
        my $key = $facts->{unique}[$n];
        next unless grep { !$match_set->{$_} } @$key;
        for my $i (@new) {
            return 1
              unless $facts->{nulls}[$n]
              && grep { $facts->{blank}{$_} && !defined $row_assigns->[$i]{$_} }
              @$key;
        }
    }
    my @own = (
        @{ $metadata->{__selecto_self_references} // [] },
        @{ $facts->{own} }
    );
    for my $i ( 0 .. $#$nodes ) {
        last unless @own;
        return 1
          if $nodes->[$i]{command}->operation eq 'delete'
          || grep { defined $row_assigns->[$i]{$_} } @own;
    }
    return 0;
}

# Each public operation yields one result even in a list. A declined plan
# or an ordered fallback must not shift the next result into its place.
sub new_rows_first { return scalar _new_rows_first(@_); }
sub compile_run    { return scalar _compile_run(@_); }
sub execute_run    { return scalar _execute_run(@_); }

# The new rows of a run, where they go first, in a MERGE of their own. Beside
# changes of stored rows a MERGE inserts in the order of the planner's join, and
# the rows would take the keys that the database generates in that order. One new
# row, and rows that bring their keys, have no order to keep.
sub _new_rows_first {
    my ( $class, $adapter, $nodes ) = @_;
    my @new = grep { $_->{command}->operation eq 'insert' } @$nodes;
    return if @new < 2 || @new == @$nodes;
    my @generated = grep {
        my $command     = $_->{command};
        my $assignments = $command->assignments;
        my $primary     = $command->metadata->{__selecto_primary_key};
        !defined($primary)
          || grep { !exists $assignments->{$_} }
          ref($primary) eq 'ARRAY' ? @$primary : $primary;
    } @new;
    return if @generated < 2;
    return $class->compile_run( $adapter, $nodes, independent => 1 )
      ? \@new
      : undef;
}

# With independent it only answers whether one MERGE could take the rows, that is
# whether none of them depends on another.
sub _compile_run {
    my ( $class, $adapter, $prepared_nodes, %options ) = @_;
    return
      unless ref($prepared_nodes) eq 'ARRAY' && @$prepared_nodes >= 2;
    return unless $class->server_major($adapter) >= 17;

    my $relation = $prepared_nodes->[0]{command}->relation;
    return unless defined _quote_ident($relation);

    my ( $has_ins,    $has_upd, $has_del ) = ( 0, 0, 0 );
    my ( $match_set,  $insert_set );
    my ( %update_set, %returning_set, %field_types, %expected_actions );
    my %row_returning;
    my ( @row_preds, @row_assigns, @row_checks, @row_choices );

    for my $i ( 0 .. $#$prepared_nodes ) {
        my $entry = $prepared_nodes->[$i];
        my $cmd   = $entry->{command};
        my $meta  = $cmd->metadata // {};

        return if $entry->{reference_only};
        return if $cmd->relation ne $relation;
        return if ( $cmd->expected_count // 0 ) != 1;
        return if $cmd->query_enforcement;

        # A reference guard is part of the row's own statement. MERGE has a form
        # for the one of a parent that a field of the row chooses, unless it may
        # be a row of the same run.
        my @guards = @{ $cmd->foreign_key_guards // [] };
        return
          if grep { !$_->{parents} || $_->{conflict} || $_->{generated} }
          @guards;
        return
          if grep { $_->{relation} eq $relation }
          map { @{ $_->{parents} } } @guards;
        return if grep { $_->{above} } map { @{ $_->{parents} } } @guards;
        $row_choices[$i] = \@guards if @guards;
        return
          if defined( $meta->{row_revision} )
          || $meta->{__selecto_row_revision};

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
            $row_returning{ $entry->{id} } = [ @{ $meta->{returning} } ];
        }

        my $assigns = $cmd->assignments // {};
        my %plain_assigns;
        for my $k ( keys %$assigns ) {
            my $v = $assigns->{$k};
            if ( blessed($v) && $v->isa('Selecto::Expression') ) {
                return unless $v->kind eq 'literal';
                $plain_assigns{$k} = $v->arguments->[0];
            }
            elsif ( ref($v) ) {
                return;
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
            return unless @keys;
            if ( !defined $insert_set ) {
                $insert_set = { map { $_ => 1 } @keys };
            }
            else {
                return
                  unless scalar(@keys) == scalar( keys %$insert_set );
                for my $k (@keys) { return unless $insert_set->{$k} }
            }

            # An insert's own conditions must already hold for its values.
            my %conditions;
            return
              unless _extract_eq_preds( \%conditions, $cmd->predicate,
                $cmd->scope_predicate );
            for my $k ( keys %conditions ) {
                return
                     unless defined( $conditions{$k} )
                  && defined( $plain_assigns{$k} )
                  && "$conditions{$k}" eq "$plain_assigns{$k}";
            }
            $row_preds[$i]  = {};
            $row_checks[$i] = [ sort keys %conditions ];
        }
        elsif ( $op eq 'update' ) {
            $has_upd = 1;
            $expected_actions{ $entry->{id} } = 'UPDATE';
            return unless keys %plain_assigns;
            $update_set{$_} = 1 for keys %plain_assigns;
            my %preds;
            return
              unless _extract_eq_preds( \%preds, $cmd->predicate,
                $cmd->scope_predicate );
            return unless keys %preds;

            # One source column cannot hold both the matched and the new value.
            return if grep { exists $preds{$_} } keys %plain_assigns;
            if ( !defined $match_set ) {
                $match_set = { map { $_ => 1 } keys %preds };
            }
            else {
                return
                  unless scalar( keys %preds ) == scalar( keys %$match_set );
                for my $k ( keys %preds ) {
                    return unless $match_set->{$k};
                }
            }
            $row_preds[$i] = \%preds;

            # The stored row must still meet the scope of the update, whose
            # values are among those that it is matched by.
            my %scope;
            return
              unless _extract_eq_preds( \%scope,
                $meta->{__selecto_post_image_scope} );
            for my $k ( keys %scope ) {
                return
                     unless defined( $scope{$k} )
                  && defined( $preds{$k} )
                  && "$scope{$k}" eq "$preds{$k}";
            }
            $row_checks[$i] = [ sort keys %scope ];
        }
        elsif ( $op eq 'delete' ) {
            $has_del = 1;
            $expected_actions{ $entry->{id} } = 'DELETE';
            my %preds;
            return
              unless _extract_eq_preds( \%preds, $cmd->predicate,
                $cmd->scope_predicate );
            return unless keys %preds;
            if ( !defined $match_set ) {
                $match_set = { map { $_ => 1 } keys %preds };
            }
            else {
                return
                  unless scalar( keys %preds ) == scalar( keys %$match_set );
                for my $k ( keys %preds ) {
                    return unless $match_set->{$k};
                }
            }
            $row_preds[$i] = \%preds;
        }
        else {
            return;
        }
    }

    my @match_fields  = $match_set  ? sort keys %$match_set  : ();
    my @insert_fields = $insert_set ? sort keys %$insert_set : ();
    my @update_fields = sort keys %update_set;
    my @returning     = sort keys %returning_set;

    my %data_seen;
    my @data_fields = sort grep { !$data_seen{$_}++ }
      ( @match_fields, @insert_fields, @update_fields );

    my %kinds;
    for my $f (@data_fields) {
        return unless defined _quote_ident($f);
        $kinds{$f} = $VALUE_KINDS{ lc( $field_types{$f} // '' ) };
        return unless defined $kinds{$f};
    }
    return if $CATALOG_TYPE{$relation};
    return
      if _may_share_row( $prepared_nodes, \@row_preds, \@row_assigns,
        $match_set, \%kinds );

   # A view, a partitioned table or one with descendants has keys that belong to
   # another relation.
    return
      if _depends_on_order( $prepared_nodes, \@row_assigns, $match_set,
        { unique => [], own => [] } );
    my $facts = _table_facts( $adapter, $relation, \@data_fields );
    return unless $facts && $facts->{plain};
    return
      if _depends_on_order( $prepared_nodes, \@row_assigns, $match_set,
        $facts );
    return 1 if $options{independent};

    # What the database stored, after its triggers and the types of its columns,
    # is compared with the scope that the row was written under. Rows with
    # different fields to compare say which ones are theirs.
    my %checks;
    push @{
        $checks{ join ', ',
            map { _quote_ident($_) } @{ $row_checks[$_] // [] } }
      },
      $_
      for 0 .. $#$prepared_nodes;
    my @checks = sort keys %checks;
    my %check_of;
    for my $n ( 0 .. $#checks ) {
        $check_of{$_} = $n for @{ $checks{ $checks[$n] } };
    }
    my $chooses_check = @checks > 1;

# The rows of one operation mostly have the same guards; if not, each says which.
    my ( @choices, %choice_of, %same );
    my $text =
      sub { Cpanel::JSON::XS->new->canonical->allow_nonref->encode( $_[0] ) };
    for my $i ( 0 .. $#$prepared_nodes ) {
        my $guards = $row_choices[$i] // [];
        my $op     = $prepared_nodes->[$i]{command}->operation;
        my $n      = $same{ $text->( [ $op, $guards ] ) } //= do {
            push @choices, { op => $op, guards => $guards, row => $i };
            $#choices;
        };
        $choice_of{$i} = $n;
    }
    my %choices_of_op;
    $choices_of_op{ $_->{op} }++ for @choices;
    my $chooses_choice = @row_choices && grep { $_ > 1 } values %choices_of_op;

    my @source_cols = (
        ROW_ID_COL,
        OP_COL,
        ( $chooses_check  ? CHECK_COL  : () ),
        ( $chooses_choice ? CHOICE_COL : () ),
        @data_fields,
        map { "__set_$_" } @update_fields
    );
    my @params;
    my @tuples;
    my $bind = sub {
        my ( $val, $cast ) = @_;
        push @params, $val;
        return sprintf( 'CAST($%d AS %s)', scalar(@params), $cast );
    };

    # A NULL of the column's type in the first row gives the untyped parameters
    # below it that type too, as "column = $1" does in a statement of its own.
    # A cast to the declared type would fail on an enum or uuid column declared
    # string, and change an instant or a number stored as another type.
    my $bind_field = sub {
        my ( $val, $field, $first ) = @_;
        push @params, $val;
        my $param = '$' . scalar(@params);
        return $param unless $first;
        return sprintf( 'COALESCE(%s, (CAST(NULL AS %s)).%s)',
            $param, _quote_ident($relation), _quote_ident($field) );
    };

    for my $i ( 0 .. $#$prepared_nodes ) {
        my $entry   = $prepared_nodes->[$i];
        my $op      = $entry->{command}->operation;
        my $assigns = $row_assigns[$i];
        my $preds   = $row_preds[$i];

        my @cells = (
            $bind->( $entry->{id}, 'TEXT' ),
            $bind->( $op,          'TEXT' ),
            ( $chooses_check  ? $bind->( $check_of{$i},  'INTEGER' ) : () ),
            ( $chooses_choice ? $bind->( $choice_of{$i}, 'INTEGER' ) : () ),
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
            push @cells, $bind_field->( $val, $f, $i == 0 );
        }
        for my $uf (@update_fields) {
            my $is_set = ( $op eq 'update' && exists $assigns->{$uf} ) ? 1 : 0;
            push @cells, $bind->( $is_set, 'BOOLEAN' );
        }
        push @tuples, '(' . join( ', ', @cells ) . ')';
    }

    # The columns of the tenant and of the host's limits are compared exactly.
    my %exact;
    for my $entry (@$prepared_nodes) {
        my $command = $entry->{command};
        my $columns = $adapter->_write_identity_columns($command);
        $exact{$_} ||= $columns->{$_} for keys %$columns;
        for my $node (
            Selecto::SQL::_comparison_nodes(
                Selecto::SQL::_host_scope($command),
                $command->metadata->{__selecto_post_image_scope}
            )
          )
        {
            next if Selecto::SQL::_is_key_comparison($node);
            my $field = Selecto::SQL::_write_field( $node->arguments->[0] );
            $exact{$field} ||= $adapter->_identity_type( $field_types{$field} );
        }
    }
    my $same = sub {
        my $q = _quote_ident( $_[0] );
        return $adapter->_identity_equal_sql( "target.$q", "source.$q",
            $exact{ $_[0] } );
    };

    my $q_op = _quote_ident(OP_COL);
    my $on =
      @match_fields
      ? join( ' AND ',
        "source.$q_op <> 'insert'",
        map { $same->($_) } @match_fields )
      : 'FALSE';

   # A row that does not fit its parent gets no action, and its absence from the
   # result refuses the run, as a guard in a statement of its own.
    my $fits = sub {
        my ($op) = @_;
        return '' unless @row_choices;
        my ( @when, $any );
        for my $n ( grep { $choices[$_]{op} eq $op } 0 .. $#choices ) {
            my $choice = $choices[$n];
            my $row    = $op eq 'update' ? 'target' : 'source';
            my @sql    = map {
                $adapter->_parent_choice_sql(
                    $prepared_nodes->[ $choice->{row} ]{command},
                    $_,
                    $row,
                    ( $_->{new_key} ? 'source.' : "$row." )
                      . $adapter->_sql_name( $_->{field} ),
                    \@params,
                    sub { 'source.' . $adapter->_sql_name( $_[0] ) }
                );
            } @{ $choice->{guards} };
            $any = 1 if @sql;
            push @when, [ $n, @sql ? join( ' AND ', @sql ) : 'TRUE' ];
        }
        return '' unless $any;
        return " AND $when[0][1]" if @when == 1;
        return
            ' AND CASE source.'
          . _quote_ident(CHOICE_COL)
          . join( '', map { " WHEN $_->[0] THEN $_->[1]" } @when ) . ' END';
    };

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
        push @clauses,
            "WHEN MATCHED AND source.$q_op = 'update'"
          . $fits->('update')
          . ' THEN UPDATE SET '
          . join( ', ', @sets );
    }
    if ($has_ins) {
        my $cols = join( ', ', map { _quote_ident($_) } @insert_fields );
        my $vals =
          join( ', ', map { 'source.' . _quote_ident($_) } @insert_fields );
        push @clauses,
            "WHEN NOT MATCHED AND source.$q_op = 'insert'"
          . $fits->('insert')
          . " THEN INSERT ($cols) VALUES ($vals)";
    }

    my @conditions = map {
        my $row = $checks{$_}[0];
        join( ' AND ', map { $same->($_) } @{ $row_checks[$row] // [] } )
          || 'TRUE'
    } @checks;
    my $in_scope =
      $chooses_check
      ? 'CASE source.'
      . _quote_ident(CHECK_COL)
      . join( '', map { " WHEN $_ THEN $conditions[$_]" } 0 .. $#conditions )
      . ' END'
      : $conditions[0];
    my $checks_scope = grep { $_ ne 'TRUE' } @conditions;
    my $q_rid        = _quote_ident(ROW_ID_COL);
    my $q_act        = _quote_ident(ACTION_COL);
    my @ret          = (
        "source.$q_rid AS $q_rid",
        "merge_action() AS $q_act",
        ( $checks_scope ? "$in_scope AS " . _quote_ident(SCOPE_COL) : () ),
        map {
            my $q = _quote_ident($_);
            "target.$q AS $q";
        } @returning,
    );

    push @params, _quote_ident($relation), $facts->{stamp};
    my $sql = sprintf(
'MERGE INTO %s AS target USING (SELECT * FROM (VALUES %s) AS source (%s)'
          . ' WHERE %s = CAST($%d AS pg_catalog.text)) AS source ON %s %s RETURNING %s',
        _quote_ident($relation),
        join( ', ', @tuples ),
        join( ', ', map { _quote_ident($_) } @source_cols ),
        sprintf( $STAMP =~ s/\s+/ /gr, '$' . ( @params - 1 ) ),
        scalar(@params),
        $on,
        join( ' ',  @clauses ),
        join( ', ', @ret ),
    );

    return {
        sql              => $sql,
        params           => \@params,
        returning_fields => \@returning,
        row_returning    => \%row_returning,
        expected_actions => \%expected_actions,
        relation         => $relation,
        checks_scope     => $checks_scope,
    };
}

sub _execute_run {
    my ( $class, $adapter, $compiled, $prepared_nodes ) = @_;
    my $dbh = $adapter->{dbh};
    Selecto::Error->throw( 'invalid_connection',
        'PostgreSQL MERGE requires an active dbh' )
      unless $dbh;

    # The rows that are checked against their parents are locked first.
    $adapter->_lock_checked_rows( map { $_->{command} } @$prepared_nodes )
      if grep { @{ $_->{command}->foreign_key_guards // [] } } @$prepared_nodes;
    my $sth = $dbh->prepare( $compiled->{sql} );
    $sth->execute( @{ $compiled->{params} } );
    my $rows = $sth->fetchall_arrayref( {} );

    # Nothing was changed: the table is no longer the one that was read, or no
    # row is there. Ordered statements decide, and the table is read again.
    if ( !@$rows ) {
        delete( ( $dbh->{private_selecto_merge_tables} // {} )
            ->{ $compiled->{relation} } );
        return;
    }

    my %results;
    my %command  = map { ( $_->{id} => $_->{command} ) } @$prepared_nodes;
    my $expected = $compiled->{expected_actions};

    for my $row (@$rows) {
        my $rid    = $row->{ ROW_ID_COL() };
        my $action = uc( $row->{ ACTION_COL() } // '' );
        my $want   = defined($rid) ? $expected->{$rid} : undef;
        Selecto::Error->throw(
            'cardinality_mismatch',
            'PostgreSQL MERGE action did not match expected row operation',
            { row_id => $rid, expected => $want, actual => $action },
          )
          unless defined($want)
          && $action eq $want
          && !exists( $results{$rid} );
        if ( $compiled->{checks_scope} && !$row->{ SCOPE_COL() } ) {

           # A trigger that rewrote a new row is named, as by its own statement.
            $adapter->_insert_scope_failure( $command{$rid} )
              if $action eq 'INSERT';
            Selecto::Error->throw(
                'query_rule_violation',
                'written row no longer satisfies its trusted scope',
                { truth_value => 'false_or_unknown', graph_node => $rid }
            );
        }

        my %vals;
        for my $rf ( @{ $compiled->{row_returning}{$rid} // [] } ) {
            $vals{$rf} = $row->{$rf} if exists $row->{$rf};
        }
        $results{$rid} = Selecto::Write::Result->new(
            operation     => lc($action),
            affected_rows => 1,
            values        => \%vals,
            metadata      => { strategy => 'merge' },
        );
    }

    # The first row that is missing is refused as its own statement would be.
    for my $node (@$prepared_nodes) {
        next if exists $results{ $node->{id} };
        Selecto::Error->throw(
            'cardinality_mismatch',
            Selecto::SQL::_unexpected_rows( $node->{command} ),
            { expected => 1, graph_node => $node->{id} },
        );
    }

    return \%results;
}

1;
