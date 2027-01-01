package Selecto::Domain::V3::Check::Derived;

# Loaded by Check.pm to define methods on the same checker object.
package Selecto::Domain::V3::Check;

# Part 2 of Selecto::Domain::V3::Check:
# Derived tables (query, values, entries, repeat), type inference/checking,
# fixed-value walking, and dependency cycle detection (leans_on_itself / circles).

use 5.034;
use strict;
use warnings;
no overloading;

use Cpanel::JSON::XS                ();
use Selecto::Domain::V3::Decode     ();
use Selecto::Domain::V3::JSONSchema ();
use Selecto::Domain::V3::Values     ();

my $DERIVED_JSON = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1);

# ---- Derived tables ----

sub _derived {
    my ( $self, $id ) = @_;
    my $table = $self->{tables}{$id};
    return 0 unless ref($table) eq 'HASH';
    return ( defined( $table->{query} )
          || defined( $table->{values} )
          || defined( $table->{entries} ) ) ? 1 : 0;
}

sub _from {
    my ( $self, $id ) = @_;
    my $table = $self->{tables}{$id};
    return '' unless ref($table) eq 'HASH';
    if ( my $entries = _obj( $table->{entries} ) ) {
        return _text( $entries->{from} );
    }
    if ( my $query = _obj( $table->{query} ) ) {
        return _text( $query->{from} );
    }
    return '';
}

sub _picks {
    my ($selected) = @_;
    my @found;
    for my $entry ( @{ _arr($selected) // [] } ) {
        if ( _is_text($entry) ) {
            push @found,
              {
                name      => "$entry",
                field     => "$entry",
                aggregate => '',
                of        => '',
                value     => undef
              };
            next;
        }
        my $one  = _obj($entry) or next;
        my %next = (
            name      => _text( $one->{as} ),
            field     => '',
            aggregate => _text( $one->{aggregate} ),
            of        => _text( $one->{field} ),
            value     => $one->{value},
        );
        if ( my $val = _arr( $one->{value} ) ) {
            if (   @$val == 2
                && _text( $val->[0] ) eq 'field'
                && index( _text( $val->[1] ), '.' ) < 0 )
            {
                $next{field} = _text( $val->[1] );
                $next{value} = undef;
            }
        }
        push @found, \%next;
    }
    return \@found;
}

sub _origin {
    my ( $self, $id, $column ) = @_;
    my $table = $self->{tables}{$id};
    return '' unless ref($table) eq 'HASH';
    if ( my $entries = _obj( $table->{entries} ) ) {
        return ''
          if $column eq _text( $entries->{value} )
          || $column eq _text( $entries->{position} )
          || !$self->_stored( $id, $column );
        return $column;
    }
    my $passed = sub {
        my ($q) = @_;
        return '' unless ref($q) eq 'HASH';
        for my $one ( @{ _picks( $q->{select} ) } ) {
            return $one->{field} if $one->{name} eq $column;
        }
        return '';
    };
    my $query = _obj( $table->{query} );
    my $field = $passed->($query);
    if ( my $repeat = _obj( $query->{repeat} ) ) {
        return '' if $passed->($repeat) ne $field;
    }
    return $field;
}

sub _rows_of {
    my ( $self, $id, @above ) = @_;
    my $table = $self->{tables}{$id};
    return undef          unless ref($table) eq 'HASH';
    return $table->{rows} unless $self->_derived($id);
    return 'shared' if defined $table->{values};
    my $from = $self->_from($id);
    return undef
      if !$self->{tables}{$from} || $from eq $id || grep { $_ eq $from } @above;
    my $rows   = $self->_rows_of( $from, @above, $id );
    my $scopes = _obj($rows);
    return $rows unless $scopes;
    my %here;
    my $cols = _obj( $table->{columns} ) // {};

    for my $scope ( keys %$scopes ) {
        my $col = _text( $scopes->{$scope} );
        $here{$scope} = "\x00$col";
        for my $name ( sort keys %$cols ) {
            if ( $self->_origin( $id, $name ) eq $col ) {
                $here{$scope} = $name;
            }
        }
    }
    return \%here;
}

sub _traced {
    my ( $self, $id, $on ) = @_;
    my $max = scalar( keys %{ $self->{tables} } );
    for (
        my $seen = 0 ;
        $self->_derived($id)
          && !defined( $self->{tables}{$id}{entries} )
          && $seen <= $max ;
        ++$seen
      )
    {
        my %before;
        for my $left ( keys %$on ) {
            $before{$left} = $self->_origin( $id, _text( $on->{$left} ) );
        }
        $id = $self->_from($id);
        $on = \%before;
    }
    return ( $id, $on );
}

sub _derived_tables {
    my ($self) = @_;
    for my $id ( @{ $self->_ids() } ) {
        next unless $self->_derived($id);
        my $table = $self->{tables}{$id};
        my $at    = _table_pointer($id);
        my $cols  = _obj( $table->{columns} ) // {};
        for my $name ( sort keys %$cols ) {
            my $col = _obj( $cols->{$name} ) or next;
            for my $key (
                qw(write required value_from default normalize rules transitions refers_to)
              )
            {
                if ( defined $col->{$key} ) {
                    $self->_add(
                        'derived_table_read_only',
                        "$at/columns/$name/$key",
                        "nobody writes to $id: its rows are made by the domain"
                    );
                }
            }
        }
        if ( defined $table->{values} ) {
            $self->_fixed_rows( $id, $at );
            next;
        }
        my $part = defined( $table->{entries} ) ? '/entries' : '/query';
        my $from = $self->_from($id);
        if ( !$self->{tables}{$from} ) {
            $self->_add( 'association_target_not_found',
                "$at$part/from", "there is no schema $from" );
        }
        elsif ( $self->_leans_on_itself( "table $id", 'where' ) ) {
            $self->_add( 'derived_table_cycle', "$at$part/from",
                "$id would be made from itself" );
        }
        elsif ( defined $table->{entries} ) {
            $self->_entries_of( $id, $at );
        }
        else {
            $self->_derived_query( $id, $at );
        }
    }
}

sub _fixed_rows {
    my ( $self, $id, $at ) = @_;
    my %seen;
    my $rows = _arr( $self->{tables}{$id}{values} ) // [];
    my $pk   = _list( $self->{tables}{$id}{primary_key} );
    for my $i ( 0 .. $#$rows ) {
        my $row    = _obj( $rows->[$i] ) // {};
        my $row_at = "$at/values/$i";
        for my $name ( sort keys %$row ) {
            if ( !$self->_stored( $id, $name ) ) {
                $self->_add( 'derived_columns_differ', "$row_at/$name",
                    "$id has no column $name" );
            }
        }
        my @key;
        for my $name (@$pk) {
            my $val = $row->{$name};
            if ( defined $val ) {
                my $ct = $self->_column_type( $id, $name );
                my ( $form, $wrong ) =
                  Selecto::Domain::V3::Values::written( $ct, $val );
                $val = $form    if $wrong eq '';
                $val = lc($val) if _is_text($val) && $ct eq 'citext';
            }
            else {
                $self->_add( 'derived_key_not_unique', $row_at,
                    "the row has no $name, which is in the primary key" );
            }
            push @key, $val;
        }
        my $form = $DERIVED_JSON->encode( \@key );
        if ( $seen{$form}++ ) {
            $self->_add( 'derived_key_not_unique', $row_at,
                "another row has the key $form" );
        }
    }
}

sub _entries_of {
    my ( $self, $id, $at ) = @_;
    my $entries  = _obj( $self->{tables}{$id}{entries} ) // {};
    my $from     = $self->_from($id);
    my $field    = _text( $entries->{field} );
    my $value    = _text( $entries->{value} );
    my $position = _text( $entries->{position} );

    if ( $self->_shows_in( $from, $field, "$at/entries/field", '' ) ) {
        my $col = _obj( _obj( $self->{tables}{$from}{columns} )->{$field} )
          // {};
        if ( _text( $col->{type} ) ne 'array' ) {
            $self->_add( 'derived_columns_differ', "$at/entries/field",
                    "$field is of type "
                  . _text( $col->{type} )
                  . ', and only an array has entries' );
        }
        elsif ($self->_stored( $id, $value )
            && $self->_column_type( $id, $value ) ne _text( $col->{items} ) )
        {
            $self->_add(
                'derived_columns_differ',
                "$at/columns/$value",
                'the entries are of type ' . _text( $col->{items} )
            );
        }
        $self->_carried( $id, $value, [$field], 1, $at );
    }
    if ( $value eq $position || !$self->_stored( $id, $value ) ) {
        $self->_add(
            'derived_columns_differ',
            "$at/entries/value",
            "$id has no column $value for the entry alone"
        );
    }
    if (
        !$self->_stored( $id, $position )
        || Selecto::Domain::V3::Values::key_kind(
            $self->_column_type( $id, $position )
        ) ne 'integer'
      )
    {
        $self->_add(
            'derived_columns_differ',
            "$at/entries/position",
            "$id has no column $position of type integer or bigint"
        );
    }
    my $cols = _obj( $self->{tables}{$id}{columns} ) // {};
    for my $name ( sort keys %$cols ) {
        if ( $self->_origin( $id, $name ) ne '' ) {
            $self->_passes( $id, $name, $name, "$at/columns/$name", $at );
        }
    }
    my $pk = _list( $self->{tables}{$id}{primary_key} );
    if (   !( grep { $_ eq $position } @$pk )
        || !$self->_keyed( $id, _list( $self->{tables}{$from}{primary_key} ) ) )
    {
        $self->_add( 'derived_key_not_unique', "$at/primary_key",
            "an entry is known by the primary key of $from and $position" );
    }
}

sub _derived_query {
    my ( $self, $id, $whole ) = @_;
    my $query  = _obj( $self->{tables}{$id}{query} ) // {};
    my $from   = $self->_from($id);
    my $groups = _list( $query->{group_by} );
    my $chosen = _picks( $query->{select} );
    my $grouped =
      ( @$groups > 0 || grep { $_->{aggregate} ne '' } @$chosen ) ? 1 : 0;
    my $at     = "$whole/query";
    my %in_grp = map { $_ => 1 } @$groups;

    my $alone = sub {
        my ( $path, $p_at ) = @_;
        if ( $grouped && !$in_grp{$path} ) {
            $self->_add( 'query_not_grouped', $p_at,
                "$path is not in group_by, so a group has many values of it" );
        }
    };

    my $names = $self->_selects( $id, $chosen, "$at/select", $whole, $alone );
    my %name_set = map { $_ => 1 } @$names;
    my $cols     = _obj( $self->{tables}{$id}{columns} ) // {};
    for my $name ( sort keys %$cols ) {
        if ( $self->_stored( $id, $name ) && !$name_set{$name} ) {
            $self->_add( 'derived_columns_differ', "$whole/columns/$name",
                "the query does not select $name" );
        }
    }
    my $wheres = _arr( $query->{where} ) // [];
    for my $i ( 0 .. $#$wheres ) {
        $self->_fixed_filter( $from, $wheres->[$i], "$at/where/$i" );
    }
    for my $key (qw(group_by per)) {
        my $list = _list( $query->{$key} );
        for my $i ( 0 .. $#$list ) {
            my $p_at = "$at/$key/$i";
            if (   $self->_shows_in( $from, $list->[$i], $p_at, 'group' )
                && $key eq 'per' )
            {
                $alone->( $list->[$i], $p_at );
            }
        }
    }
    my $shows =
      $from eq 'source'
      ? sub { $self->_shown(@_) }
      : sub { $self->_shows_in( $from, @_ ) };

    my $orders = _arr( $query->{order_by} ) // [];
    for my $i ( 0 .. $#$orders ) {
        my $o_at = "$at/order_by/$i";
        my $by   = _arr( $orders->[$i] )->[0];
        if ( ref($by) eq 'ARRAY' ) {
            $self->_call( $from, $by, 'order', $o_at, "$o_at/2",
                sub { $shows->( $_[0], $_[1], 'select' ) } );
            if ($grouped) {
                $self->_add( 'query_not_grouped', $o_at,
                    'a query with groups sorts by its columns' );
            }
        }
        elsif ( !$name_set{ _text($by) } ) {
            if ( $shows->( _text($by), $o_at, 'order' ) ) {
                $alone->( _text($by), $o_at );
            }
        }
        else {
            my $kind = $self->_kind_at( $id, _text($by) );
            if ( !Selecto::Domain::V3::Values::has_order($kind) ) {
                $self->_unordered( $kind, _text($by), $o_at );
            }
        }
    }
    if ( my $repeat = _obj( $query->{repeat} ) ) {
        $self->_repeats( $id, $from, $repeat, $names, "$at/repeat", $whole );
        return;
    }
    my $single =
         defined( $query->{limit} )
      && Selecto::Domain::V3::Decode::is_number( $query->{limit} )
      && $query->{limit} == 1;
    my $unique =
        $grouped
      ? $self->_keyed( $id, $groups )
      : $self->_keyed( $id, _list( $self->{tables}{$from}{primary_key} ) );
    if (   !$unique
        && !( $single && $self->_keyed( $id, _list( $query->{per} ) ) ) )
    {
        $self->_add( 'derived_key_not_unique', "$whole/primary_key",
            'two rows of the query may have this key' );
    }
}

sub _selects {
    my ( $self, $id, $chosen, $at, $whole, $alone ) = @_;
    my $from = $self->_from($id);
    my ( @names, %seen );
    for my $i ( 0 .. $#$chosen ) {
        my $one  = $chosen->[$i];
        my $s_at = "$at/$i";
        if ( $seen{ $one->{name} } || !$self->_stored( $id, $one->{name} ) ) {
            $self->_add( 'derived_columns_differ', $s_at,
                "$one->{name} is selected twice, or $id has no such column" );
            next;
        }
        $seen{ $one->{name} } = 1;
        push @names, $one->{name};
        if ( $one->{field} ne '' ) {
            $alone->( $one->{field}, $s_at );
            $self->_passes( $id, $one->{name}, $one->{field}, $s_at, $whole );
        }
        elsif ( $one->{aggregate} ne '' ) {
            my @val = ( $one->{aggregate} );
            if ( $one->{of} ne '' ) {
                push @val, [ 'field', $one->{of} ];
                next
                  unless $self->_shows_in( $from, $one->{of}, $s_at,
                    'aggregate' );
                $self->_carried( $id, $one->{name}, [ $one->{of} ], 0, $whole );
            }
            elsif ( $one->{aggregate} ne 'count' ) {
                $self->_add( 'query_field_not_found', $s_at,
                    "$one->{aggregate} of which column?" );
                next;
            }
            $self->_holds( $id, $one->{name},
                $self->_type_of( $from, $id, \@val, $s_at ), $whole );
        }
        else {
            my @fields;
            _walk_value(
                $one->{value},
                sub {
                    my ($path) = @_;
                    $alone->( $path, $s_at );
                    my $col =
                      _obj( _obj( $self->{tables}{$from}{columns} )->{$path} );
                    if ( !$col ) {
                        $self->_add( 'query_field_not_found', $s_at,
                            "$from has no column $path" );
                    }
                    elsif ( Selecto::Domain::V3::Check::_unread($col) ) {
                        $self->_add( 'hidden_field_used', $s_at,
                            "nobody reads $path" );
                    }
                    else {
                        push @fields, $path;
                    }
                },
                sub {
                    my ( $path, $inner ) = @_;
                    $self->_exists( $from, $path, $inner, $s_at );
                    $self->_tells( $id, $one->{name}, $path, $inner, $s_at,
                        $whole );
                }
            );
            $self->_no_values( $from, $one->{value}, $s_at );
            $self->_else_last( $one->{value}, $s_at );
            $self->_holds( $id, $one->{name},
                $self->_type_of( $from, $id, $one->{value}, $s_at ), $whole );
            $self->_carried( $id, $one->{name}, \@fields, 1, $whole );
        }
    }
    return \@names;
}

sub _holds {
    my ( $self, $id, $name, $kind, $whole ) = @_;
    my $here = $self->_kind_at( $id, $name );
    if ( !Selecto::Domain::V3::Values::stands_for( $kind, $here ) ) {
        $self->_add(
            'derived_columns_differ',
            "$whole/columns/$name",
            "the value is of type $kind, and the column of type $here"
        );
    }
}

sub _passes {
    my ( $self, $id, $name, $field, $at, $whole ) = @_;
    my $from = $self->_from($id);
    return unless $self->_shows_in( $from, $field, $at, '' );
    my $there = _obj( _obj( $self->{tables}{$from}{columns} )->{$field} ) // {};
    my $here  = _obj( _obj( $self->{tables}{$id}{columns} )->{$name} )    // {};
    for my $key (qw(type items storage)) {
        if ( !_equal( $there->{$key}, $here->{$key} ) ) {
            $self->_add(
                'derived_columns_differ',
                "$whole/columns/$name",
                "$id says something else for $key than $from for $field"
            );
        }
    }
    $self->_carried( $id, $name, [$field], 1, $whole );
}

sub _carried {
    my ( $self, $id, $name, $fields, $itself, $whole ) = @_;
    $self->_limited( $id, $name, $self->_from($id), $fields, $itself, $whole );
}

sub _limited {
    my ( $self, $id, $name, $from, $fields, $itself, $whole ) = @_;
    my $here = _obj( _obj( $self->{tables}{$id}{columns} )->{$name} ) // {};
    for my $field (@$fields) {
        my $there = _obj( _obj( $self->{tables}{$from}{columns} )->{$field} )
          // {};
        if ( defined( $there->{capability} )
            && !_equal( $there->{capability}, $here->{capability} ) )
        {
            $self->_add( 'column_limit_dropped', "$whole/columns/$name",
"$field needs the capability $there->{capability}, and so does what is made from it"
            );
        }
        if (   $itself
            && _is_false( $there->{selectable} )
            && !_is_false( $here->{selectable} ) )
        {
            $self->_add(
                'column_limit_dropped',
                "$whole/columns/$name",
                "$field is not selectable, and so is what is made from it"
            );
        }
    }
}

sub _tells {
    my ( $self, $id, $name, $path, $inner, $at, $whole ) = @_;
    my $from = $self->_from($id);
    my $here = _obj( _obj( $self->{tables}{$id}{columns} )->{$name} ) // {};
    my $visit;
    $visit = sub {
        my ( $way, $filter ) = @_;
        if ( $self->_closed( $from, $way ) ) {
            $self->_add( 'hidden_field_used', $at,
                "an association on the way $way is hidden" );
            return;
        }
        my $to       = $self->_end( $from, $way );
        my $field_cb = sub {
            my ($fpath) = @_;
            my $col = $self->_resolve( $to, $fpath );
            if (   Selecto::Domain::V3::Check::_unread($col)
                || $self->_closed( $to, _way_to($fpath) )
                || ( $from eq 'source' && $self->_hidden_path( $way, $fpath ) )
              )
            {
                $self->_add( 'hidden_field_used', $at, "nobody reads $fpath" );
            }
            elsif ( $col
                && defined( $col->{capability} )
                && !_equal( $col->{capability}, $here->{capability} ) )
            {
                $self->_add( 'column_limit_dropped', "$whole/columns/$name",
"$fpath needs the capability $col->{capability}, and so does what is made from it"
                );
            }
        };
        _walk_filter( $filter, $field_cb, _fields_only($field_cb),
            sub { my ( $ep, $ei ) = @_; $visit->( "$way.$ep", $ei ) } );
    };
    $visit->( $path, $inner );
    undef $visit;
}

sub _keyed {
    my ( $self, $id, $columns ) = @_;
    my %held = map { $_ => 1 } values %{ $self->_scopes( $self->_from($id) ) };
    for my $name ( @{ _list( $self->{tables}{$id}{primary_key} ) } ) {
        my $orig = $self->_origin( $id, $name );
        $held{$orig} = 1 if $orig ne '';
    }
    for my $col (@$columns) {
        return 0 unless $held{$col};
    }
    return 1;
}

sub _repeats {
    my ( $self, $id, $from, $repeat, $names, $at, $whole ) = @_;
    my $on = _obj( $repeat->{on} ) // {};
    for my $left ( sort keys %$on ) {
        my $right = _text( $on->{$left} );
        $self->_key( $id,   $left,  "$at/on/$left" );
        $self->_key( $from, $right, "$at/on/$left" );
        if (   $self->_column_type( $id, $left ) eq 'unknown'
            || $self->_column_type( $from, $right ) eq 'unknown' )
        {
            $self->_add( 'unknown_type_compared', "$at/on/$left",
                'nothing says how a column of type unknown compares' );
        }
    }
    my $chosen = _picks( $repeat->{select} );
    my $again  = $self->_selects( $id, $chosen, "$at/select", $whole, sub { } );
    my %again_s = map { $_ => 1 } @$again;
    my %names_s = map { $_ => 1 } @$names;
    for my $name (@$names) {
        if ( !$again_s{$name} ) {
            $self->_add( 'derived_columns_differ', "$at/select",
                "the rows found later have no $name" );
        }
    }
    my $from_scopes = $self->_scopes($from);
    my $base_picks  = _picks( _obj( $self->{tables}{$id}{query} )->{select} );
    for my $scope ( sort keys %$from_scopes ) {
        my $col = _text( $from_scopes->{$scope} );
        for my $one (@$base_picks) {
            if (   $one->{field} eq $col
                && $self->_origin( $id, $one->{name} ) ne $col )
            {
                $self->_add( 'derived_columns_differ', "$at/select",
"$one->{name} says whose the row is, so the rows found later pass $col on as well"
                );
            }
        }
    }
    for my $i ( 0 .. $#$chosen ) {
        my $one = $chosen->[$i];
        _walk_previous(
            $one->{value},
            sub {
                my ($name) = @_;
                if ( !$names_s{$name} ) {
                    $self->_add( 'query_field_not_found', "$at/select/$i",
                        "the row before has no column $name" );
                }
                $self->_limited( $id, $one->{name}, $id, [$name], 1, $whole );
            }
        );
    }
    my $wheres = _arr( $repeat->{where} ) // [];
    for my $i ( 0 .. $#$wheres ) {
        $self->_fixed_filter( $from, $wheres->[$i], "$at/where/$i" );
    }
}

sub _walk_previous {
    my ( $value, $found ) = @_;
    my $entries = _arr($value);
    return unless $entries && @$entries >= 2;
    my $op = _text( $entries->[0] );
    return if $op eq 'literal' || $op eq 'field' || $op eq 'json_text';
    if ( $op eq 'previous' ) {
        $found->( _text( $entries->[1] ) );
        return;
    }
    if ( $op eq 'case' ) {
        for my $branch ( @$entries[ 1 .. $#$entries ] ) {
            my $pair = _arr($branch) or next;
            _walk_previous( $pair->[1], $found ) if @$pair >= 2;
        }
        return;
    }
    for my $entry ( @$entries[ 1 .. $#$entries ] ) {
        _walk_previous( $entry, $found );
    }
}

sub _owner_kept {
    my ( $self, $id, $column, $at ) = @_;
    my $max = scalar( keys %{ $self->{tables} } );
    for (
        my $seen = 0 ;
        $self->_derived($id)
          && !defined( $self->{tables}{$id}{entries} )
          && $seen <= $max ;
        ++$seen
      )
    {
        my $query = _obj( $self->{tables}{$id}{query} ) // {};
        my $field = $self->_origin( $id, $column );
        my $per   = _list( $query->{per} );
        my $kept  = $field ne ''
          && ( !defined( $query->{limit} ) || grep { $_ eq $field } @$per );
        if ( my $repeat = _obj( $query->{repeat} ) ) {
            $kept = $kept
              && _text( ( _obj( $repeat->{on} ) // {} )->{$column} ) eq $field;
        }
        if ( !$kept ) {
            $self->_add( 'owned_rows_without_owner', $at,
"the query of $id mixes the rows of several owners: select $column as it is, and name it in group_by, in per, and in on and select of repeat"
            );
            return;
        }
        $id     = $self->_from($id);
        $column = $field;
    }
}

# ---- Type checking (types.go) ----

sub _kind_at {
    my ( $self, $id, $path ) = @_;
    return Selecto::Domain::V3::Values::kind_of(
        $self->_resolve( $id, $path ) );
}

sub _fixed_type {
    my ( $value, $named ) = @_;
    $named //= '';
    return '' if !defined($value);
    my ( undef, $wrong ) =
      Selecto::Domain::V3::Values::written( $named, $value );
    return '' if $wrong ne '';
    return $named ne '' ? $named : 'boolean'
      if Selecto::Domain::V3::Decode::is_bool($value);
    return $named ne '' ? $named : 'string' if _is_text($value);
    return $named ne '' ? $named : 'integer';
}

sub _type_of {
    my ( $self, $from, $before, $value, $at ) = @_;
    my $entries = _arr($value);
    return '' unless $entries && @$entries;
    my $name = _text( $entries->[0] );
    if ( $name eq 'field' ) {
        return $self->_kind_at( $from, _text( $entries->[1] ) );
    }
    if ( $name eq 'previous' ) {
        return Selecto::Domain::V3::Values::kind_of(
            _obj(
                _obj( $self->{tables}{$before}{columns} )
                  ->{ _text( $entries->[1] ) }
            )
        );
    }
    return 'utc_datetime' if $name eq 'now';
    if ( $name eq 'literal' ) {
        return _fixed_type( $entries->[1],
            @$entries > 2 ? _text( $entries->[2] ) : '' );
    }
    if ( $name eq 'json_text' ) {
        my $kind = $self->_kind_at( $from, _text( $entries->[1] ) );
        if ( $kind ne '' && $kind ne 'json' ) {
            $self->_add( 'value_type_mismatch', $at,
                "json_text takes json, and gets $kind" );
        }
        return 'string';
    }
    my $op    = $Selecto::Domain::V3::Values::OPERATIONS{$name} // {};
    my @parts = @$entries[ 1 .. $#$entries ];
    @parts = ( $parts[0] ) if ( $name eq 'cast' || $name eq 'round' ) && @parts;
    my $common = $name eq 'avg' ? 'decimal' : '';

    for my $raw_part (@parts) {
        my $part = $name eq 'case' ? _arr($raw_part)->[1] : $raw_part;
        my $kind = $self->_type_of( $from, $before, $part, $at );
        next if $kind eq '';
        if ( $op->{takes} && !$op->{takes}->($kind) ) {
            $self->_add( 'value_type_mismatch', $at,
                "$name takes $op->{what}, and gets $kind" );
        }
        elsif (!$op->{takes}
            && !Selecto::Domain::V3::Values::stands_for( $common, $kind )
            && !Selecto::Domain::V3::Values::stands_for( $kind,   $common ) )
        {
            $self->_add( 'value_type_mismatch', $at,
                "$name gives values of one type, and here of $common and $kind"
            );
        }
        elsif ( Selecto::Domain::V3::Values::stands_for( $common, $kind ) ) {
            $common = $kind;
        }
    }
    return _text( $entries->[2] ) if $name eq 'cast';
    return $op->{gives} if defined( $op->{gives} ) && $op->{gives} ne '';
    return $common;
}

sub _computed_type {
    my ( $self, $id, $column, $at ) = @_;
    my $computed = _obj( $column->{computed} ) // {};
    my $here     = Selecto::Domain::V3::Values::kind_of($column);
    my $kind     = 'boolean';                                       # predicate
    my $ckind    = _text( $computed->{kind} );
    if ( $ckind eq 'expression' ) {
        $kind = $self->_type_of( $id, $id, $computed->{expression}, $at );
    }
    elsif ( $ckind eq 'call' ) {
        my $form = $self->_form_of( $id, $computed );
        my $ret  = defined($form) ? _text( $form->{returns} ) : '';
        if ( $ret eq '' ) {
            my $fn = _obj( ( _obj( $self->{raw}{functions} ) // {} )
                ->{ _text( $computed->{function} ) } );
            $ret = _text( ( $fn // {} )->{returns} );
        }
        $kind = $ret;
    }
    elsif ( $ckind eq 'bucket' ) {
        $kind = $self->_type_of( $id, $id,
            [ 'bucket', [ 'field', $computed->{field} ] ], $at );
    }
    elsif ( $ckind eq 'temporal_delta' ) {
        my $to =
          _text( $computed->{to} ) eq 'now'
          ? ['now']
          : [ 'field', $computed->{to} ];
        my $u =
          $Selecto::Domain::V3::Values::UNITS{ _text( $computed->{unit} ) }
          // '';
        $kind = $self->_type_of( $id, $id,
            [ $u, [ 'field', $computed->{from} ], $to ], $at );
    }
    elsif ( $ckind eq 'association_aggregate' ) {
        my $fn    = _text( $computed->{function} );
        my $field = _text( $computed->{field} );
        my $to    = $self->_leads_to( $id, _text( $computed->{association} ) );
        my $of    = $self->_kind_at( $to, $field );
        return if $of eq '';
        if ( $of eq 'unknown' ) {
            $self->_unordered( $of, $field, $at );
            return;
        }
        $kind = $self->_type_of( $to, $id, [ $fn, [ 'field', $field ] ], $at );
    }
    if ( !Selecto::Domain::V3::Values::stands_for( $kind, $here ) ) {
        $self->_add( 'value_type_mismatch', $at,
            "the value is of type $kind, and the column of type $here" );
    }
}

sub _unordered {
    my ( $self, $kind, $path, $at ) = @_;
    if ( $kind eq 'unknown' ) {
        $self->_add( 'unknown_type_compared', $at,
            "nothing says how $path compares, because its type is unknown" );
    }
    else {
        $self->_add( 'value_type_mismatch', $at,
            "$path is of type $kind, which has no order" );
    }
}

sub _fits {
    my ( $self, $id, $this, $filter, $at ) = @_;
    my $entries = _arr($filter);
    return unless $entries && @$entries >= 2;
    my $op = _text( $entries->[0] );
    return if $op eq 'exists' || $op eq 'is_null' || $op eq 'not_null';
    if ( $op eq 'and' || $op eq 'or' ) {
        for my $child ( @{ _arr( $entries->[1] ) // [] } ) {
            $self->_fits( $id, $this, $child, $at );
        }
        return;
    }
    if ( $op eq 'not' ) {
        my %seen;
        my $field = sub {
            my ($path) = @_;
            return if $seen{$path}++ || !$self->_many( $id, $path );
            $self->_add( 'not_along_many', $at,
"not beside $path: say whether no row is so, with not around an exists, or that some row is not so, with ne, not_in or not_null"
            );
        };
        _walk_filter( $entries->[1], $field, _fields_only($field), sub { } );
        $self->_fits( $id, $this, $entries->[1], $at );
        return;
    }
    my $path = _text( $entries->[1] );
    my $kind = $self->_kind_at( $id, $path );
    return if $kind eq '';
    my ( $what, $fits ) = Selecto::Domain::V3::Values::suits( $op, $kind );
    if ( !$fits && ( $kind eq 'unknown' || $what eq '' ) ) {
        $self->_unordered( $kind, $path, $at );
    }
    elsif ( !$fits ) {
        $self->_add( 'value_type_mismatch', $at,
            "$op takes $what, and $path is of type $kind" );
    }
    _walk_filter(
        $filter,
        sub { },
        sub {
            my ( $source, $name ) = @_;
            my $table =
              $source eq 'field' ? $id : $source eq 'this' ? $this : '';
            return if $table eq '';
            my $other = $self->_kind_at( $table, $name );
            if ( $other eq 'unknown' ) {
                $self->_unordered( $other, $name, $at );
            }
            elsif ( $kind ne 'unknown'
                && !Selecto::Domain::V3::Values::stands_for( $kind,  $other )
                && !Selecto::Domain::V3::Values::stands_for( $other, $kind ) )
            {
                $self->_add( 'value_type_mismatch', $at,
                    "$path is of type $kind, and $name of type $other" );
            }
        },
        sub { }
    );
}

# _suited checks that comparators suit the type of their column.
sub _suited {
    my ( $self, $comparators, $kind, $path, $at ) = @_;
    my $list = _list($comparators);
    for my $i ( 0 .. $#$list ) {
        my $word = $list->[$i];
        next if $kind eq '' || $word eq 'is_null' || $word eq 'not_null';
        my $cat = "$at/$i";
        my ( $what, $fits ) =
          Selecto::Domain::V3::Values::suits( $word, $kind );
        if ( !$fits && ( $kind eq 'unknown' || $what eq '' ) ) {
            $self->_unordered( $kind, $path, $cat );
        }
        elsif ( !$fits ) {
            $self->_add( 'value_type_mismatch', $cat,
                "$word takes $what, and $path is of type $kind" );
        }
    }
}

# _parameter_types checks that each parameter has the type of what it stands for.
sub _parameter_types {
    my ( $self, $id, $filter, $at, $parameters ) = @_;
    my $entries = _arr($filter);
    return unless $entries && @$entries >= 2;
    my $word = _text( $entries->[0] );
    if ( $word eq 'and' || $word eq 'or' ) {
        for my $child ( @{ _arr( $entries->[1] ) // [] } ) {
            $self->_parameter_types( $id, $child, $at, $parameters );
        }
        return;
    }
    if ( $word eq 'not' ) {
        $self->_parameter_types( $id, $entries->[1], $at, $parameters );
        return;
    }
    if ( $word eq 'exists' ) {
        my $to = $self->_reach( $id, _text( $entries->[1] ) );
        $self->_parameter_types( $to, $entries->[2], $at, $parameters )
          if $to ne '' && @$entries == 3;
        return;
    }
    my $column = $self->_resolve( $id, _text( $entries->[1] ) );
    my $kind   = _text( ( $column // {} )->{type} );
    my $whole  = 0;
    my ( undef, $fits ) = Selecto::Domain::V3::Values::suits( $word,
        Selecto::Domain::V3::Values::kind_of($column) );
    return unless $fits;
    my $last = @$entries > 2 ? $entries->[2] : undef;
    if ( $word eq 'in' || $word eq 'not_in' ) {
        ( undef, $whole ) = _handed($last);
    }
    elsif ($word eq 'array_contains'
        || $word eq 'array_contained'
        || $word eq 'array_overlap' )
    {
        $kind = _text( ( $column // {} )->{items} );
        ( undef, $whole ) = _handed($last);
    }
    elsif ( $word eq 'on' || $word eq 'date_shortcut' ) {
        $kind = 'string';
    }
    _walk_filter(
        $filter,
        sub { },
        sub {
            my ( $source, $name ) = @_;
            my $given =
              _text( ( _obj( ( $parameters // {} )->{$name} ) // {} )->{type} );
            return
                 if $source ne 'param'
              || $given eq ''
              || ( $whole && $given eq 'array' );
            if (   !Selecto::Domain::V3::Values::stands_for( $given, $kind )
                && !Selecto::Domain::V3::Values::stands_for( $kind, $given ) )
            {
                $self->_add( 'value_type_mismatch', $at,
"the parameter $name is of type $given, and stands for $kind"
                );
            }
        },
        sub { }
    );
}

# ---- Dependency cycles (leans.go) ----

sub _leans_on_itself {
    my ( $self, $start, @without ) = @_;
    my %skip = map { $_ => 1 } @without;
    my %seen;
    my $visit;
    $visit = sub {
        my ($part) = @_;
        for my $next ( @{ $self->_leans_on($part) } ) {
            my ($kind) = split / /, $next, 2;
            next if $skip{$kind} || $seen{$next};
            $seen{$next} = 1;
            return 1 if $next eq $start || $visit->($next);
        }
        return 0;
    };
    my $res = $visit->($start);
    undef $visit;
    return $res;
}

sub _circles {
    my ($self) = @_;
    for my $id ( sort keys %{ $self->{tables} } ) {
        my $standing = $self->_standing($id);
        for my $name ( sort keys %$standing ) {
            my $place = "$id/associations/$name";
            for my $part ( '', '/through' ) {
                if ( $self->_leans_on_itself("where $place$part") ) {
                    $self->_add(
                        'association_filter_cycle',
                        _table_pointer($place) . "$part/where",
"to know the rows of $name, a core would have to know them already"
                    );
                }
            }
        }
    }
}

# Include the starting column. Both overlays and required filters need
# transitive dependencies, including those reached through other columns.
sub _dependencies {
    my ( $self, $part ) = @_;
    my @pending = ($part);
    my %seen;
    while (@pending) {
        my $next = pop @pending;
        next if $seen{$next}++;
        push @pending, @{ $self->_leans_on($next) };
    }
    return keys %seen;
}

sub _limits_on_themselves {
    my ($self) = @_;
    my $all = $self->{raw}{required_filters} // [];
    my ( %limits, %counts );
    for my $i ( 0 .. $#$all ) {
        my $field = sub {
            my ($path) = @_;
            if ( $path =~ /\A([^.]+)\./ ) {
                $limits{$1}{$i} = 1;
                return;
            }
            my $columns = $self->{tables}{source}{columns};
            return unless ( $columns->{$path} // {} )->{computed};
            for my $part ( $self->_dependencies("column source.$path") ) {
                next unless $part =~ /\Acolumn source\.(.+)\z/;
                my $computed = $columns->{$1}{computed};
                $counts{$i}{ $computed->{association} } = 1
                  if $computed->{kind} eq 'association_aggregate';
            }
        };
        _walk_filter( $all->[$i], $field, _fields_only($field), sub { } );
    }

    # A count depends on each filter that limits the rows it counts.
    for my $start ( sort keys %counts ) {
        my @pending = ($start);
        my %seen;
        while (@pending) {
            my $i = pop @pending;
            next if $seen{$i}++;
            push @pending, keys %{ $limits{$_} // {} }
              for keys %{ $counts{$i} // {} };
        }
        $self->_add( 'computed_cycle', "/required_filters/$start",
'it needs a number over rows, and which rows these are depends on it'
        ) if $seen{$start} > 1;
    }
}

sub _leans_on {
    my ( $self, $part ) = @_;
    my @needs;
    my $add   = sub { push @needs, "$_[0] $_[1]" };
    my $along = sub {
        my ( $table, $path ) = @_;
        for my $name ( split /\./, $path ) {
            next if $name eq '' || $table eq '';
            $add->( 'association', $self->_place( $table, $name ) );
            $table = $self->_leads_to( $table, $name );
        }
        return $table;
    };
    my $field_cb = sub {
        my ($table) = @_;
        return sub {
            my ($path) = @_;
            return if $path eq '';
            my $to = $self->_schema( $along->( $table, _way_to($path) ) );
            return if $to eq '';
            my $idx  = rindex( $path, '.' );
            my $name = $idx >= 0 ? substr( $path, $idx + 1 ) : $path;
            my $col  = _obj( _obj( $self->{tables}{$to}{columns} )->{$name} );
            $add->( 'column', "$to.$name" )
              if $col && defined( $col->{computed} );
        };
    };
    my $filters_cb;
    my $exists_cb = sub {
        my ($table) = @_;
        return sub {
            my ( $path, $inner ) = @_;
            my $to = $along->( $table, $path );
            $filters_cb->( $to, [$inner] ) if defined($inner) && $to ne '';
        };
    };
    $filters_cb = sub {
        my ( $table, $all ) = @_;
        my $f = $field_cb->($table);
        my $e = $exists_cb->($table);
        for my $one (@$all) {
            _walk_filter( $one, $f, _fields_only($f), $e );
        }
    };

    my ( $kind, $place ) = split / /, $part, 2;
    if ( $kind eq 'column' ) {
        my $cut   = rindex( $place, '.' );
        my $table = substr( $place, 0, $cut );
        my $cname = substr( $place, $cut + 1 );
        my $comp =
          _obj( _obj( _obj( $self->{tables}{$table}{columns} )->{$cname} )
              ->{computed} ) // {};
        if ( _text( $comp->{kind} ) eq 'association_aggregate' ) {
            my $to = $along->( $table, _text( $comp->{association} ) );
            if ( $to ne '' ) {
                $field_cb->($to)->( _text( $comp->{field} ) );
                $filters_cb->( $to, _arr( $comp->{where} ) // [] );
            }
        }
        else {
            _walk_computed( $comp, $field_cb->($table), $exists_cb->($table) );
        }
    }
    elsif ( $kind eq 'association' ) {
        my $cut    = rindex( $place, '/associations/' );
        my $holder = substr( $place, 0, $cut );
        my $aname  = substr( $place, $cut + length('/associations/') );
        my $a      = _obj( $self->_standing($holder)->{$aname} ) // {};
        $add->( 'table',
            $self->_schema( $self->_leads_to( $holder, $aname ) ) );
        my $f = $field_cb->($holder);
        for my $col ( keys %{ _obj( $a->{on} ) // {} } ) {
            $f->($col);
        }
        if ( my $through = _obj( $a->{through} ) ) {
            $add->( 'table', _text( $through->{schema} ) );
            $add->( 'where', "$place/through" );
        }
        $add->( 'where', $place );
    }
    elsif ( $kind eq 'where' ) {
        my $is_through = ( $place =~ s{/through\z}{} ) ? 1 : 0;
        my $cut        = rindex( $place, '/associations/' );
        my $holder     = substr( $place, 0, $cut );
        my $aname      = substr( $place, $cut + length('/associations/') );
        my $a          = _obj( $self->_standing($holder)->{$aname} ) // {};
        if ($is_through) {
            my $th = _obj( $a->{through} ) // {};
            $filters_cb->( _text( $th->{schema} ), _arr( $th->{where} ) // [] );
        }
        else {
            $filters_cb->(
                $self->_leads_to( $holder, $aname ),
                _arr( $a->{where} ) // []
            );
        }
    }
    elsif ( $kind eq 'table' ) {
        my $from = $self->_from($place);
        if ( $from ne '' && $self->{tables}{$from} ) {
            $add->( 'table', $from );
            if ( $from eq 'source' ) {
                $filters_cb->(
                    $from, _arr( $self->{raw}{required_filters} ) // []
                );
            }
            my $read = $field_cb->($from);
            if ( my $entries = _obj( $self->{tables}{$place}{entries} ) ) {
                $read->( _text( $entries->{field} ) );
                for my $name (
                    keys %{ _obj( $self->{tables}{$place}{columns} ) // {} } )
                {
                    $read->( $self->_origin( $place, $name ) );
                }
            }
            my $query = _obj( $self->{tables}{$place}{query} );
            if ($query) {
                for my $qpart ( $query, _obj( $query->{repeat} ) ) {
                    next unless $qpart;
                    for my $one ( @{ _picks( $qpart->{select} ) } ) {
                        $read->( $one->{field} );
                        $read->( $one->{of} );
                        _walk_value( $one->{value}, $read,
                            $exists_cb->($from) );
                    }
                    $filters_cb->( $from, _arr( $qpart->{where} ) // [] );
                }
                my $base_picks = _picks( $query->{select} );
                my %sel_names  = map { $_->{name} => 1 } @$base_picks;
                for my $entry ( @{ _arr( $query->{order_by} ) // [] } ) {
                    my $pair = _arr($entry);
                    next unless $pair && @$pair;
                    my $by = _text( $pair->[0] );
                    $read->($by) if $by ne '' && !$sel_names{$by};
                    if ( ref( $pair->[0] ) eq 'ARRAY' ) {
                        $read->($_) for @{ $self->_selectors( $pair->[0] ) };
                    }
                }
                for my $name (
                    @{ _list( $query->{group_by} ) },
                    @{ _list( $query->{per} ) }
                  )
                {
                    $read->($name);
                }
            }
        }
    }
    undef $filters_cb;
    return \@needs;
}

# ---- Fixed values walker (values.go) ----

sub _fixed_values {
    my ($self) = @_;
    $self->_each_value(
        sub {
            my ( $kind, $value, $at ) = @_;
            my ( undef, $wrong ) =
              Selecto::Domain::V3::Values::written( $kind, $value );
            if ( $wrong ne '' ) {
                $self->_add( 'value_form', $at,
                    "invalid value of type $kind: $wrong" );
            }
        }
    );
}

sub _each_value {
    my ( $self, $visit ) = @_;
    my $one = sub {
        my ( $holder, $key, $kind, $at ) = @_;
        return unless ref($holder) eq 'HASH' && defined( $holder->{$key} );
        my $val    = $holder->{$key};
        my $is_arr = ref($val) eq 'ARRAY';
        my $is_obj = ref($val) eq 'HASH';
        if ( $is_arr || $is_obj ) {
            my $fits =
                 $kind eq 'json'
              || ( $is_arr && ( $kind eq 'array' || $kind eq 'collection' ) )
              || ( $is_obj && $kind eq 'object' );
            if ( $key eq 'default' && !$fits ) {
                $visit->( $kind, $val, "$at/$key" );
            }
        }
        else {
            $visit->( $kind, $val, "$at/" . _escape($key) );
        }
    };
    my $choices = sub {
        my ( $val, $kind, $at ) = @_;
        my $arr = _arr($val) or return;
        for my $i ( 0 .. $#$arr ) {
            my $entry = _obj( $arr->[$i] ) or next;
            $one->( $entry, 'value', $kind, "$at/$i" );
        }
    };
    my $all = sub {
        my ( $items, $from_i, $kind, $at ) = @_;
        return unless ref($items) eq 'ARRAY';
        for my $i ( $from_i .. $#$items ) {
            my $v = $items->[$i];
            next if !defined($v) || ref($v) eq 'ARRAY' || ref($v) eq 'HASH';
            $visit->( $kind, $v, "$at/$i" );
        }
    };
    my $filters = sub {
        my ( $id, $val, $at ) = @_;
        my $arr = _arr($val) or return;
        for my $i ( 0 .. $#$arr ) {
            $self->_filter_values( $id, $arr->[$i], "$at/$i", $all );
        }
    };

    for my $id ( @{ $self->_ids() } ) {
        my $table = _table_pointer($id);
        my $vals  = _arr( $self->{tables}{$id}{values} ) // [];
        for my $i ( 0 .. $#$vals ) {
            my $row = _obj( $vals->[$i] ) or next;
            for my $name ( sort keys %$row ) {
                $one->(
                    $row, $name, $self->_column_type( $id, $name ),
                    "$table/values/$i"
                );
            }
        }
        if ( my $query = _obj( $self->{tables}{$id}{query} ) ) {
            my $qfrom = _text( $query->{from} );
            for my $pair ( [ "$table/query", $query ],
                [ "$table/query/repeat", _obj( $query->{repeat} ) ] )
            {
                my ( $qat, $part ) = @$pair;
                next unless $part;
                $filters->( $qfrom, $part->{where}, "$qat/where" );
                my $sels = _arr( $part->{select} ) // [];
                for my $i ( 0 .. $#$sels ) {
                    my $sobj = _obj( $sels->[$i] ) or next;
                    $self->_expression_values( $qfrom, $sobj->{value},
                        "$qat/select/$i/value", $all );
                }
            }
        }
        my $cols = _obj( $self->{tables}{$id}{columns} ) // {};
        for my $name ( sort keys %$cols ) {
            my $col  = _obj( $cols->{$name} ) or next;
            my $cat  = "$table/columns/$name";
            my $kind = _text( $col->{type} );
            $one->( $col, 'default', $kind, $cat );
            $choices->( $col->{choices},     $kind, "$cat/choices" );
            $choices->( $col->{value_tones}, $kind, "$cat/value_tones" );
            $all->( _arr( $col->{value_order} ), 0, $kind, "$cat/value_order" );
            if ( my $trans = _obj( $col->{transitions} ) ) {
                my @seen;
                for my $tfrom ( sort keys %$trans ) {
                    my $key =
                      Selecto::Domain::V3::Values::keyed( $kind, $tfrom );
                    my $at = "$cat/transitions/" . _escape($tfrom);
                    $self->_add( 'transition_twice', $at,
                        'another key means the same value' )
                      if grep {
                        Selecto::Domain::V3::Values::alike( $kind, $_, $key )
                      } @seen;
                    push @seen, $key;
                    $visit->( $kind, $key, $at );
                    $all->(
                        _arr( $trans->{$tfrom} ),
                        0, $kind, "$cat/transitions/" . _escape($tfrom)
                    );
                }
            }
            if ( my $refers = _obj( $col->{refers_to} ) ) {
                $filters->(
                    _text( $refers->{schema} ),
                    $refers->{where}, "$cat/refers_to/where"
                );
            }
            if ( my $comp = _obj( $col->{computed} ) ) {
                $self->_computed_values( $id, $comp, "$cat/computed", $one,
                    $all, $filters );
            }
        }
    }

    for my $id ( sort keys %{ $self->{tables} } ) {
        my $standing = $self->_standing($id);
        for my $name ( sort keys %$standing ) {
            my $a  = _obj( $standing->{$name} ) or next;
            my $at = _table_pointer($id) . "/associations/$name";
            $filters->(
                $self->_leads_to( $id, $name ),
                $a->{where}, "$at/where"
            );
            if ( my $th = _obj( $a->{through} ) ) {
                $filters->(
                    _text( $th->{schema} ),
                    $th->{where}, "$at/through/where"
                );
            }
        }
    }

    $filters->( 'source', $self->{raw}{required_filters}, '/required_filters' );
    my $segments =
      _obj( ( _obj( $self->{raw}{query_library} ) // {} )->{segments} ) // {};
    for my $id ( sort keys %$segments ) {
        my $seg = _obj( $segments->{$id} ) or next;
        my $sat = "/query_library/segments/$id";
        $filters->( 'source', $seg->{filters}, "$sat/filters" );
        my $params = _obj( $seg->{parameters} ) // {};
        for my $pname ( sort keys %$params ) {
            my $p = _obj( $params->{$pname} ) or next;
            $one->(
                $p, 'default', _text( $p->{type} ),
                "$sat/parameters/$pname"
            );
        }
    }
    $self->_action_values( $one, $choices, $filters );
}

sub _computed_values {
    my ( $self, $id, $computed, $at, $one, $all, $filters ) = @_;
    my $ckind = _text( $computed->{kind} );
    if ( $ckind eq 'expression' ) {
        $self->_expression_values( $id, $computed->{expression},
            "$at/expression", $all );
    }
    elsif ( $ckind eq 'predicate' ) {
        $self->_filter_values( $id, $computed->{expression},
            "$at/expression", $all );
    }
    elsif ( $ckind eq 'bucket' ) {
        my $col  = $self->_resolve( $id, _text( $computed->{field} ) );
        my $kind = _text( ( $col // {} )->{type} );
        return unless Selecto::Domain::V3::Values::is_number_type($kind);
        my $buckets = _arr( $computed->{buckets} ) // [];
        for my $i ( 0 .. $#$buckets ) {
            my $b = _obj( $buckets->[$i] ) or next;
            $one->( $b, 'min', $kind, "$at/buckets/$i" );
            $one->( $b, 'max', $kind, "$at/buckets/$i" );
        }
    }
    elsif ( $ckind eq 'association_aggregate' ) {
        my $to = $self->_leads_to( $id, _text( $computed->{association} ) );
        $filters->( $to, $computed->{where}, "$at/where" );
        my $kind =
          _text( $computed->{function} ) eq 'count'
          ? 'integer'
          : _text( ( $self->_resolve( $to, _text( $computed->{field} ) ) // {} )
            ->{type} );
        $one->( $computed, 'default', $kind, $at );
    }
}

sub _action_values {
    my ( $self, $one, $choices, $filters ) = @_;
    my $actions = _obj( $self->{raw}{actions} ) // {};
    for my $id ( sort keys %$actions ) {
        my $action = _obj( $actions->{$id} ) or next;
        my $at     = '/actions/' . _escape($id);
        $filters->( 'source', $action->{if}, "$at/if" );
        my @parts  = ($action);
        my @places = ($at);
        my $cases  = _arr( $action->{cases} ) // [];
        for my $i ( 0 .. $#$cases ) {
            push @parts,  _obj( $cases->[$i] ) // {};
            push @places, "$at/cases/$i";
        }
        my $types = sub {
            my (@ps) = @_;
            my %kinds;
            for my $part (@ps) {
                for my $word (qw(insert update upsert)) {
                    my $set = _obj( $part->{$word} ) or next;
                    for my $col ( sort keys %$set ) {
                        my $pair = _arr( $set->{$col} );
                        if (   $pair
                            && @$pair == 2
                            && _text( $pair->[0] ) eq 'input' )
                        {
                            $kinds{ _text( $pair->[1] ) } =
                              $self->_column_type( 'source', $col );
                        }
                    }
                }
            }
            for my $part (@ps) {
                my $inps = _obj( $part->{inputs} ) or next;
                for my $name ( keys %$inps ) {
                    my $k = _text( ( _obj( $inps->{$name} ) // {} )->{type} );
                    $kinds{$name} = $k if $k ne '';
                }
            }
            return \%kinds;
        };
        for my $i ( 0 .. $#parts ) {
            my $part = $parts[$i];
            for my $word (qw(insert update upsert)) {
                my $set = _obj( $part->{$word} ) or next;
                for my $col ( sort keys %$set ) {
                    $one->(
                        $set, $col, $self->_column_type( 'source', $col ),
                        "$places[$i]/$word"
                    );
                }
            }
            my $kinds = $i > 0 ? $types->( $action, $part ) : $types->(@parts);
            if ( my $when = _obj( $part->{when} ) ) {
                for my $name ( sort keys %$when ) {
                    $one->(
                        $when, $name, $kinds->{$name} // '',
                        "$places[$i]/when"
                    );
                }
            }
            $self->_input_values( _obj( $part->{inputs} ),
                $kinds, "$places[$i]/inputs", $one, $choices, $filters );
        }
        my $g_inputs = _obj( ( _obj( $action->{groups} ) // {} )->{inputs} );
        $self->_input_values( $g_inputs, {}, "$at/groups/inputs", $one,
            $choices, $filters );
    }
}

sub _input_values {
    my ( $self, $inputs, $kinds, $at, $one, $choices, $filters ) = @_;
    return unless ref($inputs) eq 'HASH';
    for my $name ( sort keys %$inputs ) {
        my $inp  = _obj( $inputs->{$name} ) or next;
        my $own  = _text( $inp->{type} );
        my $kind = $own ne '' ? $own : ( $kinds->{$name} // '' );
        my $iat  = "$at/" . _escape($name);
        $one->( $inp, 'default', $kind, $iat );
        $choices->( $inp->{choices}, $kind, "$iat/choices" );
        my ( $target, $limited ) = _referred( $inp->{refers_to} );
        $filters->( $target, $limited->{where}, "$iat/refers_to/where" )
          if $limited;
        $self->_input_values( _obj( $inp->{item} ),
            {}, "$iat/item", $one, $choices, $filters );
    }
}

sub _filter_values {
    my ( $self, $id, $filter, $at, $all ) = @_;
    my $entries = _arr($filter);
    return unless $entries && @$entries >= 2;
    my $word = _text( $entries->[0] );
    if ( $word eq 'and' || $word eq 'or' ) {
        my $children = _arr( $entries->[1] ) // [];
        for my $i ( 0 .. $#$children ) {
            $self->_filter_values( $id, $children->[$i], "$at/1/$i", $all );
        }
        return;
    }
    if ( $word eq 'not' ) {
        $self->_filter_values( $id, $entries->[1], "$at/1", $all );
        return;
    }
    if ( $word eq 'exists' ) {
        my $to = $self->_reach( $id, _text( $entries->[1] ) );
        $self->_filter_values( $to, $entries->[2], "$at/2", $all )
          if $to ne '' && @$entries == 3;
        return;
    }
    my $col  = $self->_resolve( $id, _text( $entries->[1] ) );
    my $kind = _text( ( $col // {} )->{type} );
    my ( undef, $fits ) = Selecto::Domain::V3::Values::suits( $word, $kind );
    return unless $fits;
    if (   $word eq 'eq'
        || $word eq 'ne'
        || $word eq 'gt'
        || $word eq 'gte'
        || $word eq 'lt'
        || $word eq 'lte'
        || $word eq 'between' )
    {
        $all->( $entries, 2, $kind, $at );
    }
    elsif ($word eq 'in'
        || $word eq 'not_in'
        || $word eq 'array_contains'
        || $word eq 'array_contained'
        || $word eq 'array_overlap' )
    {
        my $last = @$entries > 2 ? $entries->[2] : undef;
        my ( undef, $given ) = _handed($last);
        return if $given;
        $kind = _text( ( $col // {} )->{items} )
          if index( $word, 'array' ) == 0;
        $all->( _arr($last), 0, $kind, "$at/2" );
    }
    elsif ( $word eq 'on' ) {
        $all->( $entries, 2, ( $kind eq 'date' ? 'days' : 'period' ), $at );
    }
    elsif ( $word eq 'date_shortcut' ) {
        $all->( $entries, 2, $word, $at );
    }
    elsif ($word eq 'is_null'
        || $word eq 'not_null'
        || $word eq 'json_contains' )
    {
        return;
    }
    else {
        $all->( $entries, 2, 'string', $at );
    }
}

sub _expression_values {
    my ( $self, $id, $value, $at, $all ) = @_;
    my $entries = _arr($value);
    return unless $entries && @$entries >= 2;
    my $op = _text( $entries->[0] );
    return if $op eq 'field' || $op eq 'json_text';
    if ( $op eq 'literal' ) {
        my $t = @$entries > 2 ? _text( $entries->[2] ) : '';
        $all->( [ $entries->[0], $entries->[1] ], 1, $t, $at );
        return;
    }
    for my $i ( 1 .. $#$entries ) {
        my $eat = "$at/$i";
        if (   $op eq 'case'
            && ref( $entries->[$i] ) eq 'ARRAY'
            && @{ $entries->[$i] } == 2 )
        {
            my $pair = $entries->[$i];
            if ( _text( $pair->[0] ) ne 'else' ) {
                $self->_filter_values( $id, $pair->[0], "$eat/0", $all );
            }
            $self->_expression_values( $id, $pair->[1], "$eat/1", $all );
        }
        else {
            $self->_expression_values( $id, $entries->[$i], $eat, $all );
        }
    }
}

1;
