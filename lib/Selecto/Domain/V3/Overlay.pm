package Selecto::Domain::V3::Overlay;

use 5.034;
use strict;
use warnings;
no overloading;

use Cpanel::JSON::XS                ();
use Selecto::Domain::V3::Decode     ();
use Selecto::Domain::V3::JSONSchema ();

# Compose lays overlays over a Domain v3 base, in order, and checks the
# finished document. What the base says stands; overlays add, shorten, extend
# growing lists, take away optional/write entries, or change display words.

my $CANONICAL = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1);

sub _places {
    my (@patterns) = @_;
    my $whole = join( '|', @patterns );
    $whole =~
      s/\bT\b/(?:source|schemas\/[^\/]+)(?:(?:\/associations\/[^\/]+)+\/to)*/g;
    $whole =~ s/\bA\b/associations\/[^\/]+(?:\/associations\/[^\/]+)*/g;
    $whole =~ s/\*/[^\/]+/g;
    return qr/\A\/(?:$whole)\z/;
}

# Pre-expand T and A cleanly without word-boundary surprises on /T/ or T/
sub _compile_places {
    my (@patterns) = @_;
    my $T          = '(?:source|schemas/[^/]+)(?:(?:/associations/[^/]+)+/to)*';
    my $A          = 'associations/[^/]+(?:/associations/[^/]+)*';
    my @expanded   = map {
        my $p = $_;
        $p =~ s/\*/[^\/]+/g;
        $p =~ s/T/$T/g;
        $p =~ s/A/$A/g;
        $p;
    } @patterns;
    my $whole = join( '|', @expanded );
    return qr/\A\/(?:$whole)\z/;
}

my $ENTRIES = _compile_places(
    'schemas',          'T/(?:columns|associations)',
    'T/A/associations', 'path_aliases',
    'writes',           'actions',
    'capabilities',     'filters',
    'functions',        'query_library',
    'query_library/*',  'ratio_measures',
    'retarget/targets', 'events',
    'published_views',
);

my $OPTIONAL = _compile_places(
    'schemas',          'T/(?:associations|lookup)',
    'T/A/associations', 'path_aliases',
    'writes',           'actions',
    'capabilities',     'filters',
    'functions',        'query_library',
    'ratio_measures',   'events',
    'published_views',  'imports',
);

my $OPEN = _compile_places(
    'source',           'T/A/to',
    'T/rules',          'T/rules/(?:definitions|normalizers|bindings)',
    'actions/*/inputs', 'actions/*/inputs/*',
    'retarget',         'pagination',
    'extensions',
);

my $WORDS = _compile_places(
    'label',
    'description',
    'synonyms',
    'domain_version',
    'default_selected',
    'json_schemas',
    'annotations',
    'T/(?:label|description|synonyms|field_order|label_field)',
'T/columns/*/(?:label|description|synonyms|format|text_case|choices|value_tones|value_order|link|default_aggregate|default_grouping|picker_hidden)',
    'T/A/(?:label|description|synonyms)',
    'actions/*/(?:label|description|form)',
    'actions/*/inputs/*/(?:label|description|placeholder|control)',
    '(?:capabilities|filters|functions|ratio_measures)/*/(?:label|description)',
    '(?:filters|ratio_measures)/*/synonyms',
'query_library/(?:segments|projections|orderings|views)/*/(?:label|description|synonyms|picker_hidden)',
    'query_library/segment_picker_groups',
    'retarget/targets/*/(?:label|default_selected)',
    'pagination/default_limit',
);

my $GROWS = _compile_places( 'required_filters', 'T/A/where', 'hidden_paths',
    'database_extensions' );
my $PERMITS = _compile_places( 'T/(?:columns|associations)/*/write',
    'writes/update/may_leave', 'actions/*/may_leave' );
my $SHORTENS = _compile_places(
    'T/columns/*/(?:aggregate_functions|comparators)',
    'filters/*/comparators',
    'functions/*/allowed_in'
);
my $LIFTS = _compile_places(
    'tenants',
    'writes/update/may_leave',
    'writes/*/(?:bulk|expected_cardinality)',
    'T/columns/*/computed',
'actions/*/(?:insert|update|upsert|may_leave|targets|cases|collection_patches|groups)',
    'functions/*/(?:args|overloads)',
);
my $LIFTS_BELOW = _compile_places('T/A/(?:left_out|identity)');
my $OF_WRITE =
  _compile_places('T/A/(?:left_out|min_items|max_items|max_changes|identity)');

sub _escape { return Selecto::Domain::V3::Decode::escape_pointer( $_[0] ) }
sub _obj    { return ref( $_[0] ) eq 'HASH'  ? $_[0] : undef }
sub _arr    { return ref( $_[0] ) eq 'ARRAY' ? $_[0] : undef }
sub _equal  { return Selecto::Domain::V3::JSONSchema::_equal( $_[0], $_[1] ) }

sub _list {
    my ($v) = @_;
    return [] unless defined $v;
    return ["$v"] if !ref($v) && !Selecto::Domain::V3::Decode::is_number($v);
    return [
        grep {
                 defined($_)
              && !ref($_)
              && !Selecto::Domain::V3::Decode::is_number($_)
        } @$v
      ]
      if ref($v) eq 'ARRAY';
    return [];
}

sub _holds {
    my ( $list, $item ) = @_;
    return 0 unless ref($list) eq 'ARRAY';
    for my $one (@$list) {
        return 1 if _equal( $one, $item );
    }
    return 0;
}

sub _brief {
    my ($value) = @_;
    my $form = eval { $CANONICAL->encode($value) } // '';
    return length($form) > 80 ? substr( $form, 0, 80 ) . '...' : $form;
}

sub _lay {
    my ( $base, $overlay, $at ) = @_;
    my %result = ref($base) eq 'HASH' ? %$base : ();
    for my $key ( sort keys %$overlay ) {
        my $val     = $overlay->{$key};
        my $next_at = $at . '/' . _escape($key);
        if ( $next_at =~ $GROWS && ref($val) eq 'ARRAY' ) {
            my @whole =
              ref( $result{$key} ) eq 'ARRAY' ? @{ $result{$key} } : ();
            for my $item (@$val) {
                push @whole, $item unless _holds( \@whole, $item );
            }
            $result{$key} = \@whole;
        }
        elsif ( !defined $val ) {
            delete $result{$key};
        }
        elsif ( ref($val) eq 'HASH' ) {
            $result{$key} = _lay( _obj( $result{$key} ) // {}, $val, $next_at );
        }
        else {
            $result{$key} = $val;
        }
    }
    return \%result;
}

sub _filters_growing {
    my ( $found, $associations, $at ) = @_;
    return unless ref($associations) eq 'HASH';
    for my $name ( sort keys %$associations ) {
        my $a    = _obj( $associations->{$name} ) or next;
        my $a_at = $at . '/associations/' . _escape($name);
        $found->{ $a_at . '/where' } = _arr( $a->{where} ) // [];
        _filters_growing( $found, $a->{associations}, $a_at );
        my $to = _obj( $a->{to} );
        _filters_growing( $found, $to->{associations}, $a_at . '/to' ) if $to;
    }
}

sub _growing {
    my ($doc) = @_;
    my %found;
    for my $key (qw(required_filters hidden_paths database_extensions)) {
        $found{"/$key"} = _arr( $doc->{$key} ) // [];
    }
    my $src = _obj( $doc->{source} );
    _filters_growing( \%found, $src->{associations}, '/source' ) if $src;
    my $schemas = _obj( $doc->{schemas} );
    if ($schemas) {
        for my $id ( sort keys %$schemas ) {
            my $tbl = _obj( $schemas->{$id} ) or next;
            _filters_growing( \%found, $tbl->{associations},
                '/schemas/' . _escape($id) );
        }
    }
    return \%found;
}

sub _gather {
    my ( $lists, $doc ) = @_;
    my $g = _growing($doc);
    for my $at ( keys %$g ) {
        $lists->{$at} //= [];
        for my $item ( @{ $g->{$at} } ) {
            push @{ $lists->{$at} }, $item
              unless _holds( $lists->{$at}, $item );
        }
    }
}

# Returns ($composed_doc, \@findings). On failure $composed_doc is undef.
sub compose {
    my ( $class, $base, @overlays ) = @_;
    @overlays = @{ $overlays[0] }
      if @overlays == 1 && ref( $overlays[0] ) eq 'ARRAY';

    require Selecto::Domain::V3::Check;
    my $before = Selecto::Domain::V3::Decode->copy($base);
    my $result = Selecto::Domain::V3::Decode->copy($before);
    my %lists;
    _gather( \%lists, $before );

    for my $ov (@overlays) {
        my $copy = Selecto::Domain::V3::Decode->copy($ov);
        $result = _lay( $result, $copy, '' );
        _gather( \%lists, $result );
    }

    my @findings;
    my $add = sub {
        my ( $code, $ptr, $msg ) = @_;
        push @findings, { code => $code, pointer => $ptr, message => $msg };
    };

    _stands( $before, $result, '', $add );

    my $final_growing = _growing($result);
    for my $at ( sort keys %$final_growing ) {
        my $items = $final_growing->{$at};
        for my $item ( @{ $lists{$at} // [] } ) {
            if ( !_holds( $items, $item ) ) {
                $add->(
                    'overlay_changes_base', $at,
                    'the base or an earlier overlay has '
                      . _brief($item) . ' here'
                );
            }
        }
    }

    _unguarded( $before, $result, $add );
    my ( $old, $new ) =
      map { Selecto::Domain::V3::Check->_new_state($_) } ( $before, $result );
    $_->_read for $old, $new;
    _unprotected( $old, $new, $add );

    if (@findings) {
        return ( undef, Selecto::Domain::V3::Check::_tidy( \@findings ) );
    }

    my $check_findings = Selecto::Domain::V3::Check->check_raw($result);
    if (@$check_findings) {
        return ( undef, $check_findings );
    }
    _loosened( $old, $new, $add );
    return ( undef, Selecto::Domain::V3::Check::_tidy( \@findings ) )
      if @findings;
    return ( $result, [] );
}

sub _stands {
    my ( $base, $result, $place, $add ) = @_;
    my $named = $place =~ $ENTRIES ? 1 : 0;

    for my $key ( sort keys %$base ) {
        my $at     = $place . '/' . _escape($key);
        my $before = $base->{$key};
        my $there  = exists $result->{$key};
        my $after  = $there ? $result->{$key} : undef;
        my $one    = _obj($before);
        my $other  = _obj($after);

        if (   $key eq 'label_field'
            && defined( $base->{lookup} )
            && !defined( ( _obj( $base->{lookup} ) // {} )->{domain} )
            && defined( $result->{lookup} )
            && !_equal( $before, $after ) )
        {
            $add->(
                'overlay_changes_base', $at,
                'the lookup of the base shows this column'
            );
        }
        elsif ( $at =~ $WORDS ) {

            # allowed to change
        }
        elsif ( $at =~ $GROWS ) {
            if ( !ref($before) || ref($before) ne 'ARRAY' ) {
                $add->(
                    'overlay_changes_base', $at,
                    'the base says ' . _brief($before) . ' here'
                );
            }
        }
        elsif ( !$there && ( $named || $at =~ $OPTIONAL || $at =~ $PERMITS ) ) {

            # allowed to remove
        }
        elsif ( !$there
            && $at =~ $OF_WRITE
            && defined( $base->{write} )
            && !defined( $result->{write} ) )
        {
            # write removed, so its write-only bounds may go
        }
        elsif ( !$there
            && $key eq 'left_out'
            && $at =~ $OF_WRITE
            && defined($before)
            && !ref($before)
            && $before eq 'delete'
            && !grep { $_ eq 'delete' } @{ _list( $result->{write} ) } )
        {
            # delete went from write, so left_out: delete may go
        }
        elsif ($at eq '/retarget/targets'
            && $one
            && keys(%$one) > 0
            && $other
            && keys(%$other) == 0 )
        {
            $add->(
                'overlay_changes_base', $at,
'the last target limits where a query may start, and does not go'
            );
        }
        elsif ( !$there ) {
            $add->(
                'overlay_changes_base', $at,
                'the base says this, and an overlay does not take it away'
            );
        }
        elsif ( $at =~ $PERMITS || $at =~ $SHORTENS ) {
            if ( ref($before) ne 'ARRAY' || ref($after) ne 'ARRAY' ) {
                $add->(
                    'overlay_changes_base', $at,
                    'the base says ' . _brief($before) . ' here'
                );
            }
            else {
                for my $item (@$after) {
                    my $is_fill_from_update =
                         defined($item)
                      && !ref($item)
                      && $item eq 'fill'
                      && $key eq 'write'
                      && _holds( $before, 'update' );
                    if ( !_holds( $before, $item ) && !$is_fill_from_update ) {
                        $add->(
                            'overlay_changes_base', $at,
                            "the base does not list $item"
                        );
                    }
                }
            }
        }
        elsif ($one
            && $other
            && ( $named || $at =~ $ENTRIES || $at =~ $OPEN ) )
        {
            _stands( $one, $other, $at, $add );
        }
        elsif ( !_equal( $before, $after ) ) {
            $add->(
                'overlay_changes_base', $at,
                'the base says '
                  . _brief($before)
                  . ', and an overlay does not change it'
            );
        }
    }

    for my $key ( sort keys %$result ) {
        next if exists $base->{$key};
        my $at = $place . '/' . _escape($key);
        if ( $at =~ $LIFTS
            || ( $at =~ $LIFTS_BELOW && defined( $base->{write} ) ) )
        {
            $add->(
                'overlay_changes_base', $at,
'the base leaves this out, and to add it would permit more than the base does'
            );
        }
        elsif (
            $place =~
            m{\A/query_library/(?:segments|projections|orderings|views)\z}
            && ref( $result->{$key} ) eq 'HASH'
            && !grep {
                     $_ ne 'label'
                  && $_ ne 'description'
                  && $_ ne 'synonyms'
                  && $_ ne 'picker_hidden'
            }
            keys %{ $result->{$key} }
          )
        {
            $add->(
                'overlay_changes_base', $at,
                'the base has no entry here to describe or hide'
            );
        }
    }
}

sub _opens {
    my ( $domain, $table, $word ) = @_;
    if ( $table eq 'source' ) {
        my $raw      = $domain->{raw};
        my @commands = ( $raw->{writes} );
        for my $action ( values %{ _obj( $raw->{actions} ) // {} } ) {
            next unless _obj($action);
            push @commands, $action, @{ _arr( $action->{cases} ) // [] };
        }
        for my $one (@commands) {
            next unless _obj($one);
            return 1
              if defined $one->{$word}
              || ( $word eq 'insert' && defined $one->{upsert} );
        }
    }
    for my $id ( keys %{ $domain->{tables} } ) {
        my $standing = $domain->_standing($id);
        for my $name ( keys %$standing ) {
            my $association = _obj( $standing->{$name} ) or next;
            next unless _holds( $association->{write}, $word );
            return 1
              if $domain->_schema( $domain->_leads_to( $id, $name ) ) eq $table;
        }
    }
    return 0;
}

sub _unprotected {
    my ( $before, $after, $add ) = @_;
    for my $id ( sort keys %{ $before->{tables} } ) {
        next unless $after->{tables}{$id};
        for my $name ( sort keys %{ $before->_standing($id) } ) {
            my $said = _obj( $before->_standing($id)->{$name} ) or next;
            my $says = _obj( $after->_standing($id)->{$name} );
            my $at   = Selecto::Domain::V3::Check::_table_pointer(
                "$id/associations/" . _escape($name) );
            if (   defined $said->{min_items}
                && !( $says && defined $says->{write} )
                && _opens( $before, $id, 'insert' )
                && _opens( $after,  $id, 'insert' ) )
            {
                $add->(
                    'overlay_changes_base', $at,
'the base wants rows here for each new row above; take that write away as well'
                );
            }
            if (   Selecto::Domain::V3::Check::_is_true( $said->{owned} )
                && !$says
                && _opens( $before, $id, 'delete' )
                && _opens( $after,  $id, 'delete' ) )
            {
                $add->(
                    'overlay_changes_base', $at,
'rows here keep the row above from being deleted; take that write away as well'
                );
            }
        }
    }
}

# Only limits retained from the base can be weakened by shrinking a path.
sub _asked_to_miss {
    my ( $domain, $base ) = @_;
    my %found;
    my $along = sub {
        my ( $table, $path ) = @_;
        for my $name ( split /\./, $path ) {
            last if $table eq '';
            $found{ $domain->_place( $table, $name ) } = 1;
            $table = $domain->_leads_to( $table, $name );
        }
    };
    my $filter;
    $filter = sub {
        my ( $table, $one,  $negated ) = @_;
        my ( $op,    $path, $inner )   = @$one;
        if ( $op eq 'and' || $op eq 'or' ) {
            $filter->( $table, $_, $negated ) for @$path;
        }
        elsif ( $op eq 'not' ) {
            $filter->( $table, $path, !$negated );
        }
        elsif ( $op eq 'exists' ) {
            $along->( $table, $path ) if $negated;
            my $to = $domain->_reach( $table, $path );
            $filter->( $to, $inner, $negated ) if $to ne '' && defined $inner;
        }
        else {
            my $needed = sub {
                my ($field) = @_;
                my $column = $domain->_resolve( $table, $field );
                return unless $column && $column->{computed};
                my $to = $domain->_schema(
                    $domain->_reach(
                        $table, Selecto::Domain::V3::Check::_way_to($field)
                    )
                );
                $field =~ s/.*\.//;
                for my $part ( $domain->_dependencies("column $to.$field") ) {
                    $found{$1} = 1 if $part =~ /\Aassociation (.+)\z/;
                }
            };
            Selecto::Domain::V3::Check::_walk_filter( $one, $needed,
                Selecto::Domain::V3::Check::_fields_only($needed),
                sub { } );
            $along->( $table, Selecto::Domain::V3::Check::_way_to($path) )
              if ( $op eq 'is_null' && !$negated )
              || ( $op eq 'not_null' && $negated );
        }
    };
    my $stood = sub {
        my ( $table, $all, $before ) = @_;
        for my $one ( @{ $all // [] } ) {
            $filter->( $table, $one, 0 ) if _holds( $before, $one );
        }
    };
    $stood->(
        'source',
        $domain->{raw}{required_filters},
        $base->{raw}{required_filters}
    );
    for my $id ( keys %{ $domain->{tables} } ) {
        for my $name ( keys %{ $domain->_standing($id) } ) {
            my $old = _obj( $base->_standing($id)->{$name} ) or next;
            $stood->(
                $domain->_leads_to( $id, $name ),
                $domain->_standing($id)->{$name}{where},
                $old->{where}
            );
        }
    }
    my $actions  = $domain->{raw}{actions}       // {};
    my $previous = _obj( $base->{raw}{actions} ) // {};
    for my $name ( keys %$actions ) {
        my $old = _obj( $previous->{$name} ) or next;
        $stood->( 'source', $actions->{$name}{if}, $old->{if} );
    }
    undef $filter;
    return \%found;
}

sub _loosened {
    my ( $before, $after, $add ) = @_;
    my $asked = _asked_to_miss( $after, $before );
    for my $id ( sort keys %{ $before->{tables} } ) {
        for my $name ( sort keys %{ $before->_standing($id) } ) {
            my $place = "$id/associations/$name";
            next unless $asked->{$place};
            my $old = _obj( $before->_standing($id)->{$name} ) // {};
            my $new = _obj( $after->_standing($id)->{$name} )  // {};
            next
              unless @{ $new->{where}  // [] } >
              @{ _arr( $old->{where} ) // [] };
            $add->(
                'overlay_changes_base',
                Selecto::Domain::V3::Check::_table_pointer($place) . '/where',
'a limit of the base asks that something is not here, and with fewer rows it lets more through'
            );
        }
    }
}

sub _unguarded {
    my ( $base, $result, $add ) = @_;
    my $after  = Selecto::Domain::V3::Check->_new_state($result);
    my $before = Selecto::Domain::V3::Check->_new_state($base);
    $after->_read();
    $before->_read();

 # An unfinished base may leave out what shows that an association checks a key.
    for my $id ( keys %{ $after->{tables} } ) {
        my $tbl = $after->{tables}{$id};
        my %whole =
          ref( $before->{tables}{$id} ) eq 'HASH'
          ? %{ $before->{tables}{$id} }
          : ();
        for my $k (qw(rows primary_key query values entries)) {
            $whole{$k} = $tbl->{$k}
              if !defined( $whole{$k} ) && defined( $tbl->{$k} );
        }
        $before->{tables}{$id} = \%whole;
    }

    my %kept = map { $_->{says} => 1 } @{ _checked_keys($after) };
    for my $one ( @{ _checked_keys($before) } ) {
        next if $kept{ $one->{says} } || $one->{name} eq '';
        my $holder_assocs =
          _obj( $after->{tables}{ $one->{holder} }{associations} );
        if ( $holder_assocs
            && ( my $a = _obj( $holder_assocs->{ $one->{name} } ) ) )
        {
            if ( Selecto::Domain::V3::Check::_is_true( $a->{owned} )
                && grep { _set_by( $before, $one->{table}, $_ ) }
                @{ $one->{columns} } )
            {
                my $ptr =
                    Selecto::Domain::V3::Check::_table_pointer( $one->{holder} )
                  . '/associations/'
                  . _escape( $one->{name} );
                $add->(
                    'overlay_changes_base', $ptr,
                    'a write of the base checks '
                      . join( ', ', @{ $one->{columns} } )
                      . ' by this association, and what a row owns is not checked'
                );
            }
            next;
        }
        if ( grep { _set_by( $after, $one->{table}, $_ ) }
            @{ $one->{columns} } )
        {
            my $ptr =
                Selecto::Domain::V3::Check::_table_pointer( $one->{holder} )
              . '/associations/'
              . _escape( $one->{name} );
            $add->(
                'overlay_changes_base', $ptr,
                'a write checks '
                  . join( ', ', @{ $one->{columns} } )
                  . ' by this association; take the columns away as well, or keep the check with refers_to'
            );
        }
    }
}

sub _set_by {
    my ( $d, $table, $name ) = @_;
    my $cols = _obj( $d->{tables}{$table}{columns} ) or return 0;
    my $col  = _obj( $cols->{$name} )                or return 0;
    return 1
      if defined( $col->{write} )
      || defined( $col->{value_from} )
      || defined( $col->{default} );
    return 0 unless $table eq 'source';
    my $actions = _obj( $d->{raw}{actions} ) or return 0;
    for my $action ( values %$actions ) {
        next unless ref($action) eq 'HASH';
        my @parts = ( $action, @{ _arr( $action->{cases} ) // [] } );
        for my $part (@parts) {
            next unless ref($part) eq 'HASH';
            for my $kind (qw(insert update upsert)) {
                my $set = _obj( $part->{$kind} ) or next;
                return 1 if exists $set->{$name};
            }
        }
    }
    return 0;
}

sub _checked_keys {
    my ($d) = @_;
    my @found;
    my $add_key = sub {
        my ( $table, $target, $holder, $name, $on ) = @_;
        return unless $d->_key_part( $on, $target );
        my $says = $CANONICAL->encode( [ $table, $target, $on ] );
        push @found,
          {
            table   => $table,
            says    => $says,
            holder  => $holder,
            name    => $name,
            columns => [ sort keys %$on ],
          };
    };

    for my $id ( @{ $d->_ids() } ) {
        for my $g ( @{ $d->_guards($id) } ) {
            my $a       = $g->{association};
            my $to      = Selecto::Domain::V3::Check::_text( $a->{to} );
            my $through = _obj( $a->{through} );
            $add_key->( $id, $to, $id, $g->{name}, _obj( $a->{on} ) );
            if ($through) {
                my $th_schema =
                  Selecto::Domain::V3::Check::_text( $through->{schema} );
                $add_key->(
                    $th_schema, $to, $id, $g->{name}, _obj( $through->{to} )
                );
                $add_key->(
                    $id, $th_schema, $id, $g->{name}, $d->_between( $id, $a )
                );
                if ( my $from = _obj( $through->{from} ) ) {
                    my %near;
                    for my $column ( sort keys %$from ) {
                        $near{
                            Selecto::Domain::V3::Check::_text(
                                $from->{$column}
                            )
                        } = $column;
                    }
                    $add_key->( $th_schema, $id, $id, $g->{name}, \%near );
                }
            }
        }
        my $cols = _obj( $d->{tables}{$id}{columns} ) // {};
        for my $name ( sort keys %$cols ) {
            my $col = _obj( $cols->{$name} ) or next;
            my ($target) =
              Selecto::Domain::V3::Check::_referred( $col->{refers_to} );
            next unless length($target);
            my $rk = $d->_row_key($target);
            $add_key->( $id, $target, $id, '', { $name => $rk->[0] } )
              if @$rk == 1;
        }
    }
    return \@found;
}

1;
