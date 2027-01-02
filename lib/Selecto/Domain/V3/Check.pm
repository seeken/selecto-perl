package Selecto::Domain::V3::Check;

use 5.034;
use strict;
use warnings;
no overloading;

use Encode                              ();
use Scalar::Util                        ();
use Selecto::Domain::V3::Decode         ();
use Selecto::Domain::V3::JSONSchema     ();
use Selecto::Domain::V3::Values         ();
use Selecto::Domain::V3::Overlay        ();
use Selecto::Domain::V3::Check::Derived ();

# Reference-conformant Domain v3 checker, warnings, Explorer settings validator,
# and overlay composer. Implements spec/domain-v3.md and passes all cases in
# selecto-protocol/spec/fixtures/domain-v3/domain.cases.json.

my @SETTING = qw(insert update upsert);
my %SETTING = map { $_ => 1 } @SETTING;

my %DATA_RULE_OPS = map { $_ => 1 } qw(
  presence.required presence.non_null presence.absent
  type.is text.nonblank text.length text.pattern
  text.prefix text.suffix text.contains
  number.gt number.gte number.lt number.lte
  number.range number.integer number.multiple_of
  membership.in membership.not_in collection.count
  collection.sum collection.unique_by value.eq value.neq
  all any not path.test value.compare_path
);

# ---- Public API ----

# Check raw decoded hashref; returns \@findings ([{code, pointer, message}, ...]).
sub check_raw {
    my ( $class, $document, %opts ) = @_;
    my $d = $class->_new_state( $document, %opts );
    $d->_form();
    if ( !@{ $d->{findings} } ) {
        $d->_meaning();
        # Once the form has passed, independent warnings stand beside
        # semantic errors. A loader interested only in errors pays no cost.
        ${ $opts{warnings} } = $class->warnings($document) if $opts{warnings};
    }
    return _tidy( $d->{findings} );
}

# Check JSON string or Perl hashref; returns { valid, errors, warnings, fingerprint }.
sub check {
    my ( $class, $input, $decoded ) = @_;
    my $doc;
    my $non_doubles;
    my $ok = eval {
        $doc = Selecto::Domain::V3::Decode->decode($input);
        $non_doubles =
          !ref($input)
          ? Selecto::Domain::V3::Decode->scan_non_doubles($input)
          : undef;
        1;
    };
    if ( !$ok ) {
        my $err = $@;
        my $code =
          ( ref($err) && eval { $err->isa('Selecto::Error') } )
          ? $err->code
          : 'invalid_domain';
        my $ptr =
            ( ref($err) && eval { $err->isa('Selecto::Error') } )
          ? ( $err->details->{pointer} // '' )
          : '';
        my $msg =
          ( ref($err) && eval { $err->isa('Selecto::Error') } )
          ? $err->message
          : "$err";
        return {
            valid    => JSON::PP::false,
            errors   => [ { code => $code, pointer => $ptr, message => $msg } ],
            warnings => [],
            fingerprint => undef,
        };
    }
    $$decoded = $doc if $decoded;
    my $warnings = [];
    my $errors = $class->check_raw( $doc, non_doubles => $non_doubles,
        warnings => \$warnings, collect_siblings => 1 );
    if (@$errors) {
        return {
            valid       => JSON::PP::false,
            errors      => $errors,
            warnings    => $warnings,
            fingerprint => undef,
        };
    }
    my $fp       = Selecto::Domain::V3::Decode->fingerprint($doc);
    return {
        valid       => JSON::PP::true,
        errors      => [],
        warnings    => $warnings,
        fingerprint => $fp,
    };
}

sub warnings {
    my ( $class, $document ) = @_;
    my $d = $class->_new_state($document);
    $d->_read();
    my @ids = grep { !$d->_derived($_) } @{ $d->_ids() };
    for my $open (@ids) {
        for my $closed (@ids) {
            next
              unless _same_table(
                _text( $d->{tables}{$open}{source_table} ),
                _text( $d->{tables}{$closed}{source_table} )
              );
            my $cols = _obj( $d->{tables}{$open}{columns} ) // {};
            for my $name ( sort keys %$cols ) {
                my $open_h   = _unread( _obj( $cols->{$name} ) );
                my $closed_c = _obj(
                    ( _obj( $d->{tables}{$closed}{columns} ) // {} )->{$name} );
                my $closed_h = _unread($closed_c);
                if (   $d->_stored( $open, $name )
                    && $d->_stored( $closed, $name )
                    && !$open_h
                    && $closed_h )
                {
                    $d->_add(
                        'hidden_disagree',
                        _table_pointer($open) . "/columns/$name",
"$closed describes the same table and shows nobody $name, and this entry shows it"
                    );
                }
            }
        }
    }
    for my $id ( @{ $d->_ids } ) {
        my $columns = $d->{tables}{$id}{columns} // {};
        for my $name ( sort keys %$columns ) {
            my $computed = $columns->{$name}{computed} // next;
            my $buckets  = $computed->{buckets}        // next;
            my $at =
                _table_pointer($id)
              . '/columns/'
              . _escape($name)
              . '/computed/buckets';
            for my $i ( 1 .. $#$buckets ) {
                my $one = $buckets->[$i];
                for my $first ( @$buckets[ 0 .. $i - 1 ] ) {
                    next
                      if defined $first->{max}
                      && defined $one->{min}
                      && !Selecto::Domain::V3::Values::less( $one->{min},
                        $first->{max} );
                    next
                      if defined $one->{max}
                      && defined $first->{min}
                      && !Selecto::Domain::V3::Values::less( $first->{min},
                        $one->{max} );
                    $d->_add( 'buckets_overlap', "$at/$i",
"$first->{label} comes before $one->{label} and gets the values that both hold"
                    );
                    last;
                }
            }
        }
    }
    my $actions = _obj( $d->{raw}{actions} ) // {};
    for my $name ( sort keys %$actions ) {
        $d->_unseen( _obj( $actions->{$name} ),
            '/actions/' . _escape($name) . '/confirmation/show' );
    }
    return _tidy( $d->{findings} );
}

sub _unseen {
    my ( $self, $action, $at ) = @_;
    return unless ref($action) eq 'HASH';
    my $confirmation = _obj( $action->{confirmation} ) // {};
    my $show         = _list( $confirmation->{show} );
    return if !_is_true( $confirmation->{required} ) || !@$show;
    my %shown = map { $_ => 1 } @$show;
    my ( @missing, %seen );
    my $src_cols = _obj( ( $self->{tables}{source} // {} )->{columns} ) // {};

    for my $value ( $action, @{ _arr( $action->{cases} ) // [] } ) {
        my $vobj = _obj($value) or next;
        for my $word (qw(insert update upsert)) {
            my $set = _obj( $vobj->{$word} ) or next;
            for my $name ( sort keys %$set ) {
                my $col = _obj( $src_cols->{$name} );
                if (   $self->_stored( 'source', $name )
                    && !_unread($col)
                    && !_is_false( $col->{selectable} )
                    && !$shown{$name}
                    && !$seen{$name}++ )
                {
                    push @missing, $name;
                }
            }
        }
    }
    if (@missing) {
        $self->_add( 'change_not_shown', $at,
                'the action sets '
              . join( ', ', @missing )
              . ' too, and whoever confirms it is not told' );
    }
}

# Beside returns warnings about lookups that go through another domain.
# @others are the other registered domains (v3 hashrefs or Selecto::Domain objects).
sub beside {
    my ( $class, $document, @others ) = @_;
    @others = @{ $others[0] } if @others == 1 && ref( $others[0] ) eq 'ARRAY';
    my $raw =
      ( Scalar::Util::blessed($document) && $document->can('as_document') )
      ? $document->as_document
      : $document;
    my $d = $class->_new_state($raw);
    $d->_read();
    my %known;
    for my $other (@others) {
        next unless defined $other;
        my $oraw =
          ( Scalar::Util::blessed($other) && $other->can('as_document') )
          ? $other->as_document
          : $other;
        next unless ref($oraw) eq 'HASH';
        my $one = $class->_new_state($oraw);
        $one->_read();
        $known{ _text( $oraw->{name} ) } = $one;
    }
    $known{ _text( $raw->{name} ) } = $d;
    for my $id ( @{ $d->_ids() } ) {
        $d->_searched_by( $id, \%known );
    }
    return _tidy( $d->{findings} );
}

# Find the other domain named by this table's lookup.domain, recording warnings
# on $self if it is missing or does not fit, and returning its checker state if valid.
sub _searched_by {
    my ( $self, $id, $known ) = @_;
    my $table  = $self->{tables}{$id} or return;
    my $before = scalar @{ $self->{findings} };
    my $lookup = _obj( $table->{lookup} );
    my $name   = $lookup ? _text( $lookup->{domain} ) : '';
    return if $name eq '';

    my $at    = _table_pointer($id) . '/lookup/domain';
    my $other = ref($known) eq 'HASH' ? $known->{$name} : undef;
    if ( !$other ) {
        $self->_add( 'lookup_domain_not_found', $at,
            "no domain $name is registered, so $id offers nothing until it is"
        );
        return;
    }
    my $source = $other->{tables}{source};
    for my $key (qw(source_table rows)) {
        if ( !_equal( $table->{$key}, $source->{$key} ) ) {
            $self->_add( 'lookup_domain_differs', $at,
                "$name differs in $key from $id" );
        }
    }
    my @key    = sort @{ _list( $table->{primary_key} ) };
    my @theirs = sort @{ _list( $source->{primary_key} ) };
    if ( join( "\0", @key ) ne join( "\0", @theirs ) ) {
        $self->_add( 'lookup_domain_differs', $at,
            "$name has another primary key" );
    }
    else {
        my $one = $self->_row_key_only($id);
        if ( $one ne '' ) {
            my $mine_k = Selecto::Domain::V3::Values::key_kind(
                $self->_column_type( $id, $one ) );
            my $theirs_k = Selecto::Domain::V3::Values::key_kind(
                $other->_column_type( 'source', $one ) );
            if ( $mine_k ne $theirs_k ) {
                $self->_add( 'lookup_domain_differs', $at,
                    "$name gives the key $one another type" );
            }
        }
    }
    if ( _text( $other->{raw}{tenants} ) eq 'all' ) {
        $self->_add( 'lookup_domain_differs', $at,
            "$name is a report over all tenants" );
    }
    my $other_lookup = _obj( $source->{lookup} );
    if ( !$other_lookup || defined( $other_lookup->{domain} ) ) {
        $self->_add( 'lookup_domain_without_lookup', $at,
            "the starting table of $name does not say itself how it is searched"
        );
    }
    return if @{ $self->{findings} } > $before;
    return $other;
}

sub check_explorer {
    my ( $class, $document ) = @_;
    my $ann = _obj( $document->{annotations} );
    return [] unless $ann && exists $ann->{explorer};
    my $settings = $ann->{explorer};
    my $d        = $class->_new_state($document);
    my $reg      = Selecto::Domain::V3::JSONSchema->default_registry;
    if ( my $err =
        $reg->validate( 'explorer-settings.v1.schema.json', $settings ) )
    {
        $d->_add( $err->{code}, '/annotations/explorer' . $err->{pointer},
            $err->{message} );
        return _tidy( $d->{findings} );
    }
    $d->_read();
    $d->_explorer( _obj($settings) // {} );
    return _tidy( $d->{findings} );
}

sub compose {
    my ( $class, $base, @overlays ) = @_;
    return Selecto::Domain::V3::Overlay->compose( $base, @overlays );
}

# ---- Internal state & helpers ----

sub _new_state {
    my ( $class, $document, %opts ) = @_;
    return bless {
        raw                => $document,
        findings           => [],
        seen_f             => {},
        tables             => {},
        further            => {},
        normalized         => {},
        non_doubles        => $opts{non_doubles} // [],
        parser_diagnostics => $opts{parser_diagnostics},
        collect_siblings   => $opts{collect_siblings},
    }, $class;
}

sub _add {
    my ( $self, $code, $pointer, $msg, $cause ) = @_;
    my $key = "$pointer\0$code\0$msg";
    return if $self->{seen_f}{$key}++;
    my $finding = { code => $code, pointer => $pointer, message => $msg };

    # Preserve the common validator's report shape. The parser can also
    # expose the same operation-specific error as field-rule lowering.
    $finding->{cause} = $cause if $self->{parser_diagnostics} && defined $cause;
    push @{ $self->{findings} }, $finding;
}

sub _tidy {
    my ($findings) = @_;
    my @sorted =
      sort { $a->{pointer} cmp $b->{pointer} || $a->{code} cmp $b->{code} }
      @$findings;
    my ( @out, $prev_p, $prev_c );
    for my $f (@sorted) {
        next
          if defined($prev_p)
          && $f->{pointer} eq $prev_p
          && $f->{code} eq $prev_c;
        push @out, $f;
        ( $prev_p, $prev_c ) = ( $f->{pointer}, $f->{code} );
    }
    return \@out;
}

sub _escape { return Selecto::Domain::V3::Decode::escape_pointer( $_[0] ) }
sub _obj    { return ref( $_[0] ) eq 'HASH'  ? $_[0] : undef }
sub _arr    { return ref( $_[0] ) eq 'ARRAY' ? $_[0] : undef }
sub _equal  { return Selecto::Domain::V3::JSONSchema::_equal( $_[0], $_[1] ) }

sub _is_text {
    my ($v) = @_;
    return
         defined($v)
      && !ref($v)
      && !Selecto::Domain::V3::Decode::is_number($v) ? 1 : 0;
}

sub _text {
    my ($v) = @_;
    return _is_text($v) ? "$v" : '';
}

sub _is_true {
    return Selecto::Domain::V3::Decode::is_bool( $_[0] ) && ${ $_[0] } ? 1 : 0;
}

sub _is_false {
    return Selecto::Domain::V3::Decode::is_bool( $_[0] ) && !${ $_[0] } ? 1 : 0;
}

sub _list {
    my ($v) = @_;
    return [] unless defined $v;
    return ["$v"]                                     if _is_text($v);
    return [ map { "$_" } grep { _is_text($_) } @$v ] if ref($v) eq 'ARRAY';
    return [];
}

sub _table_pointer {
    my ($id) = @_;
    return '/source' if $id eq 'source';
    return "/$id"    if index( $id, 'source/' ) == 0;
    return "/schemas/$id";
}

sub _last_segment {
    my ($ptr) = @_;
    my $idx = rindex( $ptr, '/' );
    return $idx >= 0 ? substr( $ptr, $idx + 1 ) : $ptr;
}

sub _same_table {
    my ( $left, $right ) = @_;
    $left  = lc($left);
    $right = lc($right);
    return 1 if $left eq $right;
    return 1
      if length($left) > length($right)
      && substr( $left, -length($right) - 1 ) eq ".$right";
    return 1
      if length($right) > length($left)
      && substr( $right, -length($left) - 1 ) eq ".$left";
    return 0;
}

sub _way_to {
    my ($path) = @_;
    my $idx = rindex( $path, '.' );
    return $idx > 0 ? substr( $path, 0, $idx ) : '';
}

sub _referred {
    my ($value) = @_;
    if ( my $limited = _obj($value) ) {
        return ( _text( $limited->{schema} ), $limited );
    }
    return ( _text($value), undef );
}

# ---- Reading tables (inline `to` tables and associations-of-associations) ----

sub _read {
    my ($self) = @_;
    $self->{tables}     = {};
    $self->{further}    = {};
    $self->{normalized} = {};
    $self->_enter( 'source', _obj( $self->{raw}{source} ) );
    my $schemas = _obj( $self->{raw}{schemas} ) // {};
    for my $id ( sort keys %$schemas ) {
        next if $id eq 'source';
        $self->_enter( $id, _obj( $schemas->{$id} ) );
    }
    $self->_lead();
}

sub _enter {
    my ( $self, $id, $table ) = @_;
    return unless ref($table) eq 'HASH';
    my $named;
    $named = sub {
        my ( $at, $assocs ) = @_;
        return $assocs unless ref($assocs) eq 'HASH';
        my %to = %$assocs;
        for my $name ( sort keys %to ) {
            my $a_at  = "$at/associations/$name";
            my $raw_a = _obj( $to{$name} ) or next;
            my %a     = %$raw_a;
            if ( defined $a{associations} ) {
                $a{associations} = $named->( $a_at, $a{associations} );
            }
            if ( my $inside = _obj( $a{to} ) ) {
                $self->_enter( "$a_at/to", $inside );
                $a{to} = "$a_at/to";
            }
            $to{$name} = \%a;
        }
        return \%to;
    };
    my %copy = %$table;
    $copy{associations} = $named->( $id, $copy{associations} )
      if defined $copy{associations};
    undef $named;
    $self->{tables}{$id} = \%copy;
}

sub _ids {
    my ($self) = @_;
    return [
        grep { !exists $self->{further}{$_} }
        sort keys %{ $self->{tables} }
    ];
}

sub _schema {
    my ( $self, $id ) = @_;
    return
      exists( $self->{further}{$id} ) ? $self->{further}{$id}{schema} : $id;
}

sub _standing {
    my ( $self, $id ) = @_;
    return $self->{further}{$id}{own} if exists $self->{further}{$id};
    return _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {};
}

sub _place {
    my ( $self, $id, $name ) = @_;
    $id = $self->_schema($id) unless defined $self->_standing($id)->{$name};
    return "$id/associations/$name";
}

sub _lead {
    my ($self) = @_;
    $self->{further} = {};
    my $visit;
    $visit = sub {
        my ($id) = @_;
        my $standing = $self->_standing($id);
        for my $name ( sort keys %$standing ) {
            my $a   = _obj( $standing->{$name} ) or next;
            my $own = _obj( $a->{associations} ) or next;
            my $to  = _text( $a->{to} );
            next unless $self->{tables}{$to};
            my %tbl   = %{ $self->{tables}{$to} };
            my %whole = %{ _obj( $tbl{associations} ) // {} };
            @whole{ keys %$own } = values %$own;
            $tbl{associations} = \%whole;
            my $fid = "$id/associations/$name";
            $self->{tables}{$fid}  = \%tbl;
            $self->{further}{$fid} = { schema => $to, own => $own };
            $visit->($fid);
        }
    };
    for my $id ( sort keys %{ $self->{tables} } ) {
        $visit->($id);
    }
    undef $visit;
}

# ---- Form validation (JSON Schema) ----

sub _form {
    my ($self) = @_;
    my $ver = $self->{raw}{schema_version};
    my $is_v3 =
         defined($ver)
      && Selecto::Domain::V3::Decode::is_number($ver)
      && Selecto::Domain::V3::JSONSchema::_has_type( 'integer', $ver )
      && $ver == 3;
    if ( !$is_v3 ) {
        $self->_add( 'invalid_schema_version', '/schema_version',
            'schema_version must be 3' );
        return;
    }
    $self->_read();
    for my $id ( @{ $self->_ids() } ) {
        my $tbl = $self->{tables}{$id};
        if (  !exists( $tbl->{rows} )
            && keys(%$tbl) > 0
            && !$self->_derived($id) )
        {
            $self->_add(
                'rows_undeclared',
                _table_pointer($id) . '/rows',
"$id does not say whose rows it holds: a tenant's, shared, or owned"
            );
        }
    }
    return if @{ $self->{findings} };

    my $reg = Selecto::Domain::V3::JSONSchema->default_registry;
    if ( my $err = $reg->validate( 'domain.v3.schema.json', $self->{raw},
            collect_siblings => $self->{collect_siblings} ) ) {
        for my $finding ( $err, @{ $err->{siblings} // [] } ) {
            $self->_add( @{$finding}{qw(code pointer message)} );
        }
    }
}

# ---- Semantic validation ----

sub _meaning {
    my ($self) = @_;
    $self->_tenants();
    for my $id ( @{ $self->_ids() } ) {
        $self->_table($id);
        $self->_columns($id);
        my $assocs = _obj( $self->{tables}{$id}{associations} ) // {};
        for my $name ( sort keys %$assocs ) {
            $self->_association( $id, $name );
        }
    }
    for my $id ( sort keys %{ $self->{further} } ) {
        $self->_leads_on($id);
    }
    $self->_paths();
    $self->_writes();
    $self->_actions();
    $self->_functions();
    $self->_library();
    $self->_derived_tables();
    $self->_circles();
    $self->_limits_on_themselves();
    $self->_references();
    $self->_fixed_values();
    $self->_synonyms();

    for my $key ( sort keys %{ $self->{raw} } ) {
        next if $key eq 'annotations';
        $self->_doubles( $self->{raw}{$key}, '/' . _escape($key) );
    }
    for my $pair ( @{ $self->{non_doubles} // [] } ) {
        my ( $at, $typed ) = @$pair;
        my $told =
          ( grep { $_->{pointer} eq $at } @{ $self->{findings} } ) ? 1 : 0;
        if ( !$told ) {
            $self->_add( 'invalid_domain', $at,
"$typed is not exactly a double, and the fingerprint would hold another number; write it as a text"
            );
        }
    }
}

# _doubles refuses a number that the fingerprint would write as another one.
sub _doubles {
    my ( $self, $value, $at ) = @_;
    return unless defined $value;
    return if Selecto::Domain::V3::Decode::is_bool($value);
    my $ref = ref($value);
    if ( $ref eq 'HASH' ) {
        for my $key ( sort keys %$value ) {
            $self->_doubles( $value->{$key}, $at . '/' . _escape($key) );
        }
        return;
    }
    if ( $ref eq 'ARRAY' ) {
        for my $i ( 0 .. $#$value ) {
            $self->_doubles( $value->[$i], "$at/$i" );
        }
        return;
    }
    return if $ref;
    return unless Selecto::Domain::V3::Decode::is_number($value);
    if ( Selecto::Domain::V3::Decode::is_integer_sv($value) ) {
        my $flags = B::svref_2object( \$value )->FLAGS;
        my $typed =
          ( $flags & B::SVf_IVisUV() )
          ? sprintf( '%u', $value )
          : sprintf( '%d', $value );
        if ( !Selecto::Domain::V3::Decode::is_exact_double($typed) ) {
            my $told =
              ( grep { $_->{pointer} eq $at } @{ $self->{findings} } ) ? 1 : 0;
            if ( !$told ) {
                $self->_add( 'invalid_domain', $at,
"$typed is not exactly a double, and the fingerprint would hold another number; write it as a text"
                );
            }
        }
    }
    elsif ( !Selecto::Domain::V3::Decode::is_finite_number($value) ) {
        my $told =
          ( grep { $_->{pointer} eq $at } @{ $self->{findings} } ) ? 1 : 0;
        if ( !$told ) {
            $self->_add( 'invalid_domain', $at,
"$value is not exactly a double, and the fingerprint would hold another number; write it as a text"
            );
        }
    }
}

# ---- Whose rows / tenancy ----

sub _scopes     { return _obj( $_[0]->_rows_of( $_[1] ) ) // {} }
sub _shared     { return _text( $_[0]->_rows_of( $_[1] ) ) eq 'shared' ? 1 : 0 }
sub _owned_rows { return _text( $_[0]->_rows_of( $_[1] ) ) eq 'owned'  ? 1 : 0 }

sub _tenants {
    my ($self) = @_;
    my @seen;
    for my $id ( @{ $self->_ids() } ) {
        next if $self->_derived($id);
        my $at     = _table_pointer($id) . '/rows';
        my $scopes = $self->_scopes($id);
        if ( keys(%$scopes) > 0 && !defined( $scopes->{tenant} ) ) {
            $self->_add( 'scope_without_tenant', $at,
"$id names a scope and not the tenant, so equal values of two tenants would meet"
            );
        }
        for my $scope ( sort keys %$scopes ) {
            my $col = _text( $scopes->{$scope} );
            if ( $self->_column_type( $id, $col ) eq 'unknown' ) {
                $self->_add( 'unknown_type_compared', "$at/$scope",
                    'nothing says how a scope of type unknown compares' );
            }
            if ( !$self->_stored( $id, $col ) ) {
                $self->_add( 'rows_column_not_found', "$at/$scope",
                    "$id has no stored column $col" );
            }
        }
        for my $other (@seen) {
            if (
                _same_table(
                    _text( $self->{tables}{$id}{source_table} ),
                    _text( $self->{tables}{$other}{source_table} )
                )
                && !_equal(
                    $self->{tables}{$id}{rows},
                    $self->{tables}{$other}{rows}
                )
              )
            {
                $self->_add( 'rows_disagree', $at,
"$other and $id describe one table and disagree about whose rows it holds"
                );
                last;
            }
        }
        push @seen, $id;
    }
    $self->_owners();
    $self->_own_circle();
    if ( $self->_owned_rows('source') ) {
        $self->_add( 'owned_rows_without_owner', '/source/rows',
            'nothing stands above the starting table, so nothing owns its rows'
        );
    }
    if ( _text( $self->{raw}{tenants} ) eq 'all' ) {
        if ( keys( %{ $self->_scopes('source') } ) == 0 ) {
            $self->_add( 'tenants_all_without_tenant', '/tenants',
'a domain over all tenants starts on a table that says which column holds the tenant'
            );
        }
        if ( defined $self->{raw}{writes} ) {
            $self->_add( 'tenants_all_writes', '/writes',
"a domain over all tenants is only read; write through the tenant's own domain"
            );
        }
    }
}

sub _owners {
    my ($self) = @_;
    my @seen;
    for my $parent ( @{ $self->_ids() } ) {
        my $assocs = _obj( $self->{tables}{$parent}{associations} ) // {};
        for my $name ( sort keys %$assocs ) {
            my $a  = _obj( $assocs->{$name} ) or next;
            my $to = $self->_leads_to( $parent, $name );
            next
              unless _is_true( $a->{owned} )
              && $self->_owned_rows($to)
              && !$self->_derived($parent);
            my ( $held, $on ) = $self->_traced( $to, _obj( $a->{on} ) // {} );
            my $one = {
                table  => _text( $self->{tables}{$held}{source_table} ),
                parent => _text( $self->{tables}{$parent}{source_table} ),
                on     => $on,
            };
            if ( defined $self->{tables}{$held}{entries} ) {
                my $from = $self->_from($held);
                my $same = _same_table( $one->{parent},
                    _text( $self->{tables}{$from}{source_table} ) );
                for my $left ( keys %$on ) {
                    $same = $same && $left eq _text( $on->{$left} );
                }
                if ( !$same ) {
                    $self->_add(
                        'owners_disagree',
                        _table_pointer($parent) . "/associations/$name/owned",
"the entries of an array belong to the row of $from that has it"
                    );
                }
                next;
            }
            for my $other (@seen) {
                if (
                    _same_table( $one->{table}, $other->{table} )
                    && (   !_same_table( $one->{parent}, $other->{parent} )
                        || !_equal( $one->{on}, $other->{on} ) )
                  )
                {
                    $self->_add(
                        'owners_disagree',
                        _table_pointer($parent) . "/associations/$name/owned",
                        "the rows of $to have another owner already"
                    );
                    last;
                }
            }
            push @seen, $one;
        }
    }
}

sub _own_circle {
    my ($self) = @_;
    my @edges;
    for my $id ( @{ $self->_ids() } ) {
        my $assocs = _obj( $self->{tables}{$id}{associations} ) // {};
        for my $name ( sort keys %$assocs ) {
            my $a  = _obj( $assocs->{$name} ) or next;
            my $to = $self->_leads_to( $id, $name );
            next
              unless _is_true( $a->{owned} )
              && $to ne ''
              && !$self->_derived($id)
              && !$self->_derived($to);
            my $on   = _obj( $a->{on} ) // {};
            my @vals = sort map { _text($_) } values %$on;
            my $wk   = $self->_whole_key( $to, $id );
            if ( join( "\0", @vals ) eq join( "\0", @$wk ) ) {
                push @edges,
                  {
                    from => _text( $self->{tables}{$id}{source_table} ),
                    to   => _text( $self->{tables}{$to}{source_table} ),
                    at   => _table_pointer($id) . "/associations/$name/owned",
                  };
            }
        }
    }
    for my $one (@edges) {
        my @reached = ( $one->{to} );
        for ( my $i = 0 ; $i < @reached ; $i++ ) {
            if ( _same_table( $reached[$i], $one->{from} ) ) {
                $self->_add( 'ownership_contradiction', $one->{at},
"the rows of $one->{from} would own themselves in a circle, and none could be stored first"
                );
                last;
            }
            for my $next (@edges) {
                if ( _same_table( $next->{from}, $reached[$i] )
                    && !grep { $_ eq $next->{to} } @reached )
                {
                    push @reached, $next->{to};
                }
            }
        }
    }
}

our $RETARGET_OWNED_ROOT = 0;

sub _step {
    my ( $self, $from, $to, $at ) = @_;
    if ( $self->_shared($from) && keys( %{ $self->_scopes($to) } ) > 0 ) {
        return 1
          if ref($RETARGET_OWNED_ROOT) eq 'HASH'
          ? $RETARGET_OWNED_ROOT->{$from}
          : ( $RETARGET_OWNED_ROOT && $from eq 'source' );
        $self->_add( 'shared_to_tenant', $at,
            "$from is shared and $to holds rows of tenants" );
        return 0;
    }
    if (   _text( $self->{raw}{tenants} ) eq 'all'
        && $self->_owned_rows($from)
        && keys( %{ $self->_scopes($to) } ) > 0 )
    {
        $self->_add( 'tenants_all_unpaired', $at,
"$from has no tenant column, so over all tenants nothing pairs it with $to"
        );
        return 0;
    }
    return 1;
}

# ---- Tables ----

sub _table {
    my ( $self, $id ) = @_;
    my $table = $self->{tables}{$id};
    my $at    = _table_pointer($id);
    for my $col ( @{ _list( $table->{primary_key} ) } ) {
        if ( !$self->_stored( $id, $col ) ) {
            $self->_add( 'primary_key_not_found', "$at/primary_key",
                "$id has no stored column $col" );
        }
    }
    my $columns = _obj( $table->{columns} ) // {};
    if ( exists $table->{field_order} ) {
        my $names = _list( $table->{field_order} );
        if ( @$names != keys(%$columns)
            || grep { !exists $columns->{$_} } @$names )
        {
            $self->_add( 'invalid_field_order', "$at/field_order",
                'field_order names every column once' );
        }
    }
    if (   defined( $table->{row_revision} )
        && defined( $columns->{row_revision} ) )
    {
        $self->_add(
            'invalid_domain',
            "$at/columns/row_revision",
            'requests have the revision of a row under this name'
        );
    }
    if ( my $rev = _obj( $table->{row_revision} ) ) {
        for my $col ( @{ _list( $rev->{columns} ) } ) {
            if ( !$self->_stored( $id, $col ) ) {
                $self->_add(
                    'write_field_not_found',
                    "$at/row_revision/columns",
                    "$id has no stored column $col"
                );
            }
            elsif ( _is_true( $columns->{$col}{write_only} ) ) {
                $self->_add(
                    'hidden_field_used',
                    "$at/row_revision/columns",
                    "a caller has to send $col, and nobody gets it back"
                );
            }
        }
    }
    if ( my $uks = _obj( $table->{unique_keys} ) ) {
        for my $key ( sort keys %$uks ) {
            for my $col ( @{ _list( $uks->{$key} ) } ) {
                if ( !$self->_stored( $id, $col ) ) {
                    $self->_add(
                        'write_field_not_found',
                        "$at/unique_keys/$key",
                        "$id has no stored column $col"
                    );
                }
            }
        }
    }
    $self->_rules($id);
    if ( exists $table->{label_field} ) {
        my $label = _text( $table->{label_field} );
        if ( !exists $columns->{$label} ) {
            $self->_add( 'query_field_not_found', "$at/label_field",
                "$id has no column $label" );
        }
        elsif ( _unread( _obj( $columns->{$label} ) ) ) {
            $self->_add( 'hidden_field_used', "$at/label_field",
                "nobody reads $label" );
        }
    }
    $self->_lookup( $id, $table, "$at/lookup" );
    my $assocs = _obj( $table->{associations} ) // {};
    for my $name ( sort keys %$columns ) {
        if ( defined( $columns->{$name} ) && defined( $assocs->{$name} ) ) {
            $self->_add(
                'name_used_twice',
                "$at/associations/$name",
                "$name is a column and an association"
            );
        }
    }
}

sub _own_filter {
    my ( $self, $id, $filter, $at, $code ) = @_;
    my $field_cb = sub {
        my ($field) = @_;
        my $col =
          _obj( ( _obj( $self->{tables}{$id}{columns} ) // {} )->{$field} );
        if ( !$col ) {
            $self->_add( $code, $at, "$field is no column of $id" );
        }
        elsif ( defined( $col->{computed} )
            && !$self->_computed_here( $id, $col ) )
        {
            $self->_add( $code, $at, "$field is not stored in $id" );
        }
    };
    $self->_fits( $id, '', $filter, $at );
    _walk_filter(
        $filter,
        $field_cb,
        sub {
            my ( $kind, $name ) = @_;
            if ( $kind eq 'field' ) {
                $field_cb->($name);
            }
            else {
                $self->_add( $code, $at, "$kind $name is no fixed value" );
            }
        },
        sub { $self->_add( $code, $at, 'exists asks about another table' ) }
    );
}

sub _condition {
    my ( $self, $filter, $at ) = @_;
    my $code  = 'invalid_action_precondition';
    my $field = sub {
        my ($name) = @_;
        $self->_add( $code, $at,
            "$name is no stored column of the row. exists asks about other rows"
        ) unless $self->_stored( 'source', $name );
    };
    $self->_fits( 'source', '', $filter, $at );
    _walk_filter(
        $filter, $field,
        sub {
            my ( $kind, $name ) = @_;
            return $field->($name) if $kind eq 'field';
            $self->_add( $code, $at,
                "$kind $name is no value that an action knows" )
              unless $kind eq 'context';
        },
        sub {
            my ( $path, $inner ) = @_;
            $self->_exists( 'source', $path, $inner, $at );
            $self->_values( $inner, $at, {}, 1 );
        }
    );
}

sub _computed_here {
    my ( $self, $id, $col ) = @_;
    return $self->_only_here( $id, $col, {} );
}

sub _only_here {
    my ( $self, $id, $col, $seen ) = @_;
    my $comp = _obj( $col->{computed} ) // {};
    my $here = _text( $comp->{kind} ) ne 'association_aggregate' ? 1 : 0;
    _walk_computed(
        $comp,
        sub {
            my ($field) = @_;
            my $next =
              _obj( ( _obj( $self->{tables}{$id}{columns} ) // {} )->{$field} );
            if ( !$next ) {
                $here = 0;
            }
            elsif ( defined( $next->{computed} ) && !$seen->{$field} ) {
                $seen->{$field} = 1;
                $here = $here && $self->_only_here( $id, $next, $seen );
            }
        },
        sub { $here = 0 }
    );
    return $here;
}

sub _stored {
    my ( $self, $id, $name ) = @_;
    my $col = _obj(
        ( _obj( ( $self->{tables}{$id} // {} )->{columns} ) // {} )->{$name} );
    return ( $col && !defined( $col->{computed} ) ) ? 1 : 0;
}

sub _whole_key {
    my ( $self, $to, $from ) = @_;
    my $to_scopes   = $self->_scopes($to);
    my $from_scopes = $self->_scopes($from);
    my @key;
    for my $col ( @{ _list( ( $self->{tables}{$to} // {} )->{primary_key} ) } )
    {
        my $paired = 0;
        for my $scope ( keys %$to_scopes ) {
            if ( _text( $to_scopes->{$scope} ) eq $col
                && defined( $from_scopes->{$scope} ) )
            {
                $paired = 1;
                last;
            }
        }
        push @key, $col unless $paired;
    }
    return [ sort @key ];
}

sub _row_key { return $_[0]->_whole_key( $_[1], $_[1] ) }

sub _row_key_only {
    my $k = $_[0]->_row_key( $_[1] );
    return @$k == 1 ? $k->[0] : '';
}

# _key_part returns the pairs of $on without the scopes of $to if they equal $to's whole row_key, else undef.
sub _key_part {
    my ( $self, $on, $to ) = @_;
    return undef unless ref($on) eq 'HASH' && defined($to) && $to ne '';
    my %scope_cols = map { _text($_) => 1 } values %{ $self->_scopes($to) };
    my %part;
    for my $here ( keys %$on ) {
        my $there = _text( $on->{$here} );
        $part{$here} = $on->{$here} unless $scope_cols{$there};
    }
    return undef unless keys %part;
    my @vals = sort map { _text($_) } values %part;
    my $rk   = $self->_row_key($to);
    return undef
      unless @vals == @$rk && join( "\0", @vals ) eq join( "\0", @$rk );
    return \%part;
}

# ---- Columns ----

sub _columns {
    my ( $self, $id ) = @_;
    my $at     = _table_pointer($id) . '/columns/';
    my $cols   = _obj( $self->{tables}{$id}{columns} ) // {};
    my $scopes = $self->_scopes($id);
    my $pk     = _list( $self->{tables}{$id}{primary_key} );

    for my $name ( sort keys %$cols ) {
        my $col = _obj( $cols->{$name} ) or next;
        if ( exists $col->{description} ) {
            my $text = _text( $col->{description} );
            if ( $text !~ /\S/u || $text =~ /[\x00-\x09\x0b-\x1f\x7f]/ ) {
                $self->_add( 'invalid_domain', "$at$name/description",
                    'A column description needs visible text without control characters except line feeds.' );
            }
        }
        $self->_suited( $col->{comparators},
            Selecto::Domain::V3::Values::kind_of($col),
            $name, "$at$name/comparators" );
        if ( my $link = _obj( $col->{link} ) ) {
            my $lf = _text( $link->{id_field} );
            my $lc = $lf ne '' ? $self->_resolve( $id, $lf ) : undef;
            if ( $lc && _is_true( $lc->{write_only} ) ) {
                $self->_add(
                    'hidden_field_used',
                    "$at$name/link/id_field",
                    "$lf is only written, so no link shows it"
                );
            }
        }
        if (   _is_true( $col->{write_only} )
            && !defined( $col->{write} )
            && !defined( $col->{computed} )
            && !( $id eq 'source' && $self->_set_by_action($name) ) )
        {
            $self->_add( 'invalid_domain', "$at$name",
"nobody sets $name: write_only needs write, or an action that sets the column"
            );
        }
        if ( my $comp = _obj( $col->{computed} ) ) {
            $self->_computed( $id, $comp, "$at$name/computed" );
            $self->_computed_type( $id, $col, "$at$name/computed" );
            if ( $self->_leans_on_itself( "column $id.$name", 'table', 'where' )
              )
            {
                $self->_add( 'computed_cycle', "$at$name/computed",
                    "$name is computed from itself" );
            }
        }
        my $is_scope = ( grep { _text($_) eq $name } values %$scopes ) ? 1 : 0;
        if ( $is_scope
            && ( defined( $col->{write} ) || defined( $col->{value_from} ) ) )
        {
            $self->_add( 'scope_column_written', "$at$name",
                "Selecto writes $name itself: it says whose the row is" );
        }
        my @writers = ( @{ _list( $col->{write} ) }, @{ _host_writes($col) } );
        my $changes =
          ( grep { $_ eq 'update' || $_ eq 'fill' } @writers ) ? 1 : 0;
        if ( ( grep { $_ eq $name } @$pk ) && $changes ) {
            $self->_add( 'key_column_written', "$at$name",
                "$name is in the primary key, and a row keeps its key" );
        }
        elsif ( @writers && $self->_owner_key( $id, $name ) ) {
            $self->_add( 'key_column_written', "$at$name",
                "a row gets $name from the row that owns it" );
        }
        elsif ( $changes && $self->_owner_key_elsewhere( $id, $name ) ) {
            $self->_add( 'key_column_written', "$at$name",
"another entry for this table says that $name shows which row owns a row, and that never changes"
            );
        }
        if ( exists $col->{refers_to} ) {
            my $rat = "$at$name/refers_to";
            $self->_reference( $id, $name, $col->{refers_to}, $rat );
            $self->_names( Selecto::Domain::V3::Values::kind_of($col),
                $col->{refers_to}, $rat );
        }
        if (   _is_true( $col->{required} )
            && !$is_scope
            && $self->_never_filled( $id, $name, $col ) )
        {
            $self->_add( 'required_never_filled', "$at$name/required",
"an insert needs $name, and neither the caller, the host, the row above nor a default gives it"
            );
        }
    }
}

sub _set_by_action {
    my ( $self, $name ) = @_;
    my $actions = _obj( $self->{raw}{actions} ) // {};
    for my $aname ( sort keys %$actions ) {
        my $action = _obj( $actions->{$aname} ) or next;
        for my $one ( $action, @{ _arr( $action->{cases} ) // [] } ) {
            my $h = _obj($one) or next;
            for my $word (@SETTING) {
                my $map = _obj( $h->{$word} ) or next;
                return 1 if exists $map->{$name};
            }
        }
    }
    return 0;
}

sub _reference {
    my ( $self, $id, $name, $value, $at ) = @_;
    my ( $target, $limited ) = _referred($value);
    if (
        $self->_refers_to(
            $id, $name, $target, $at, defined($limited) ? 1 : 0
        )
      )
    {
        my $wheres = _arr( ( $limited // {} )->{where} ) // [];
        for my $i ( 0 .. $#$wheres ) {
            $self->_own_filter( $target, $wheres->[$i], "$at/where/$i",
                'invalid_reference_filter' );
        }
    }
}

# _names makes sure that a value of this type can be the primary key of the table.
sub _names {
    my ( $self, $kind, $value, $at ) = @_;
    my ($target) = _referred($value);
    if (   $self->{tables}{$target}
        && !$self->_derived($target)
        && @{ $self->_row_key($target) } == 1 )
    {
        $self->_pair( $kind,
            $self->_kind_at( $target, $self->_row_key_only($target) ), $at );
    }
}

sub _held {
    my ( $self, $id, $name ) = @_;
    my @found;
    my $col = _obj( ( _obj( $self->{tables}{$id}{columns} ) // {} )->{$name} )
      // {};
    my ($t) = _referred( $col->{refers_to} );
    push @found, $t if $t ne '';
    for my $g ( @{ $self->_guards($id) } ) {
        my $a  = $g->{association};
        my $to = _text( $a->{to} );
        my $on = $self->_key_part( _obj( $a->{on} ), $to );
        if ( $on && keys(%$on) == 1 && defined( $on->{$name} ) ) {
            push @found, $to;
        }
    }
    return \@found;
}

sub _input_reference {
    my ( $self, $input, $columns, $at ) = @_;
    return unless ref($input) eq 'HASH';
    if ( my $item = _obj( $input->{item} ) ) {
        for my $name ( sort keys %$item ) {
            $self->_input_reference( _obj( $item->{$name} ),
                [], "$at/item/" . _escape($name) );
        }
    }
    return unless exists $input->{refers_to};
    my $value = $input->{refers_to};
    my ( $target, $limited ) = _referred($value);
    $self->_reference( 'source', '', $value, "$at/refers_to" );
    my $kind = Selecto::Domain::V3::Values::kind_of($input);
    if ( $kind eq '' && @{ $columns // [] } > 0 ) {
        $kind = $self->_kind_at( 'source', $columns->[0] );
    }
    $self->_names( $kind, $value, "$at/refers_to" );
    if ( _text( $self->{raw}{tenants} ) eq 'all'
        && keys( %{ $self->_scopes($target) } ) > 0 )
    {
        $self->_add( 'tenants_all_unpaired', "$at/refers_to",
            "over all tenants nothing says whose row of $target is meant" );
    }
    for my $column ( @{ $columns // [] } ) {
        my $held = $self->_held( 'source', $column );
        if ( @$held && !grep { $_ eq $target } @$held ) {
            $self->_add( 'reference_contradicted', "$at/refers_to",
                "the input goes to $column, which refers to $held->[0]" );
        }
        elsif ( @$held && !$limited ) {
            $self->_add( 'reference_declared_twice', "$at/refers_to",
                "$column refers to $target already" );
        }
    }
}

sub _lookup {
    my ( $self, $id, $table, $at ) = @_;
    my $lookup = _obj( $table->{lookup} ) or return;
    my $cols   = _obj( $table->{columns} ) // {};
    my $own    = sub { $self->_shows_in( $id, @_ ) };

    if ( $self->_owned_rows($id) ) {
        $self->_add( 'owned_rows_without_owner', $at,
"the rows of $id belong to the row above them, so nothing refers to one"
        );
    }
    my $key = $self->_row_key($id);
    if ( @$key != 1 ) {
        $self->_add( 'reference_key_not_single', $at,
"the primary key of $id has several columns, and a lookup gives one value"
        );
    }
    else {
        $own->( $key->[0], $at, 'select' );
    }
    return if defined $lookup->{domain};
    my $label = _text( $table->{label_field} );
    my $named =
      defined( $cols->{$label} ) && !_unread( _obj( $cols->{$label} ) );
    $own->( $label, $at, 'select' ) if $named;

    my $searched = sub {
        my ( $name, $sat ) = @_;
        my $col  = _obj( $cols->{$name} ) // {};
        my $only = _list( $col->{comparators} );
        my $ct   = _text( $col->{type} );
        if (   _is_false( $col->{filterable} )
            || ( @$only && !grep { $_ eq 'text_contains_ci' } @$only )
            || ( $ct ne 'string' && $ct ne 'citext' ) )
        {
            $self->_add( 'invalid_lookup_search', $sat,
                "$name is no text that callers may search with text_contains_ci"
            );
        }
    };
    $own->( $label, $at, 'order' ) if !defined( $lookup->{order_by} ) && $named;
    $searched->( $label, $at )     if !defined( $lookup->{search} )   && $named;

    my $s_list = _list( $lookup->{search} );
    for my $i ( 0 .. $#$s_list ) {
        my $sat = "$at/search/$i";
        $searched->( $s_list->[$i], $sat )
          if $own->( $s_list->[$i], $sat, 'filter' );
    }
    my $show_list = _list( $lookup->{show} );
    for my $i ( 0 .. $#$show_list ) {
        $own->( $show_list->[$i], "$at/show/$i", 'select' );
    }
    my $ord_list = _arr( $lookup->{order_by} ) // [];
    for my $i ( 0 .. $#$ord_list ) {
        $own->(
            _text( _arr( $ord_list->[$i] )->[0] ),
            "$at/order_by/$i", 'order'
        );
    }
}

sub _refers_to {
    my ( $self, $id, $column, $target, $at, $limited ) = @_;
    if ( !$self->{tables}{$target} ) {
        $self->_add( 'association_target_not_found',
            $at, "there is no schema $target" );
        return 0;
    }
    if ( $self->_derived($target) ) {
        $self->_add( 'derived_table_read_only', $at,
"the rows of $target are made by the domain, so no write can hold on to one"
        );
        return 0;
    }
    if ( $self->_owned_rows($target) ) {
        $self->_add( 'owned_rows_without_owner', $at,
"the rows of $target belong to the row above them, so nothing shows whose row $column names"
        );
        return 0;
    }
    my $rk = $self->_row_key($target);
    if ( @$rk != 1 ) {
        $self->_add( 'reference_key_not_single', $at,
"the primary key of $target has several columns; declare an association"
        );
    }
    $self->_step( $id, $target, $at );
    if (
        $column ne ''
        && $self->_belongs(
            $id, $target, { $column => $self->_row_key_only($target) }
        )
      )
    {
        $self->_add( 'ownership_contradiction', $at,
"the row of $target belongs to the one that this column identifies, so it cannot be there first"
        );
    }
    return 1 if $limited;
    if (
        $self->_column_type( $target, $self->_row_key_only($target) ) eq
        'unknown'
        || ( $column ne '' && $self->_column_type( $id, $column ) eq 'unknown' )
      )
    {
        $self->_add( 'unknown_type_compared', $at,
            'nothing says how a column of type unknown compares' );
    }
    for my $g ( @{ $self->_guards($id) } ) {
        my $a = $g->{association};
        next if ref( $a->{where} ) eq 'ARRAY' && @{ $a->{where} };
        my $on = $self->_key_part( _obj( $a->{on} ), $target );
        if (   _text( $a->{to} ) eq $target
            && $on
            && keys(%$on) == 1
            && defined( $on->{$column} ) )
        {
            $self->_add( 'reference_declared_twice', $at,
                "the association $g->{name} guards $column already" );
        }
    }
    return 1;
}

sub _guards {
    my ( $self, $id ) = @_;
    my @found;
    my $assocs = _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {};
    for my $name ( sort keys %$assocs ) {
        my $a = _obj( $assocs->{$name} ) or next;
        push @found, { name => $name, association => $a }
          if !$self->_derived( _text( $a->{to} ) ) && !_is_true( $a->{owned} );
    }
    return \@found;
}

# _between gives the key by which columns of this table name the row of a join table, or undef.
# A key that is this table's own says nothing: the row of the join table comes after this one.
sub _between {
    my ( $self, $id, $association ) = @_;
    my $through = _obj( $association->{through} ) or return undef;
    my $to      = _text( $through->{schema} );
    my $on      = $self->_key_part( _obj( $through->{from} ), $to );
    return undef if !$on || $self->_derived($to);
    my @on_keys = sort keys %$on;
    my $rk      = $self->_row_key($id);
    return undef
      if @on_keys == @$rk && join( "\0", @on_keys ) eq join( "\0", @$rk );
    return undef if $self->_belongs( $id, $to, $on );
    return _obj( $through->{from} );
}

sub _belongs {
    my ( $self, $id, $to, $on ) = @_;
    return 0 unless ref($on) eq 'HASH' && keys(%$on) > 0;
    my $id_tbl = _text( ( $self->{tables}{$id} // {} )->{source_table} );
    my $to_tbl = _text( ( $self->{tables}{$to} // {} )->{source_table} );
    for my $holder ( @{ $self->_ids() } ) {
        my $assocs = _obj( $self->{tables}{$holder}{associations} ) // {};
        for my $a ( values %$assocs ) {
            next unless ref($a) eq 'HASH' && _is_true( $a->{owned} );
            my $a_to = _text( $a->{to} );
            my $kp   = $self->_key_part( _obj( $a->{on} ), $a_to );
            if (
                   $kp
                && _equal( $kp, $on )
                && _same_table( _text( $self->{tables}{$holder}{source_table} ),
                    $id_tbl )
                && _same_table(
                    _text( ( $self->{tables}{$a_to} // {} )->{source_table} ),
                    $to_tbl
                )
              )
            {
                return 1;
            }
        }
    }
    return 0;
}

sub _owner_key {
    my ( $self, $id, $column ) = @_;
    for my $parent ( @{ $self->_ids() } ) {
        my $assocs = _obj( $self->{tables}{$parent}{associations} ) // {};
        for my $a ( values %$assocs ) {
            next unless ref($a) eq 'HASH';
            if ( _text( $a->{to} ) eq $id && _is_true( $a->{owned} ) ) {
                my $on = _obj( $a->{on} ) // {};
                return 1 if grep { _text($_) eq $column } values %$on;
            }
        }
    }
    return 0;
}

# _owner_key_elsewhere reports whether another entry for the same database table says so.
sub _owner_key_elsewhere {
    my ( $self, $id, $column ) = @_;
    my $table = _text( ( $self->{tables}{$id} // {} )->{source_table} );
    return 0 if $table eq '';
    for my $other ( @{ $self->_ids() } ) {
        next if $other eq $id;
        my $name = _text( ( $self->{tables}{$other} // {} )->{source_table} );
        return 1
          if $name ne ''
          && _same_table( $table, $name )
          && $self->_owner_key( $other, $column );
    }
    return 0;
}

sub _never_filled {
    my ( $self, $id, $name, $col ) = @_;
    return 0 unless defined $self->{raw}{writes};
    my $inserted = 0;
    if ( $id eq 'source' ) {
        my $w = _obj( $self->{raw}{writes} ) // {};
        $inserted =
          ( defined( $w->{insert} ) || defined( $w->{upsert} ) ) ? 1 : 0;
    }
    for my $parent ( @{ $self->_ids() } ) {
        my $assocs = _obj( $self->{tables}{$parent}{associations} ) // {};
        for my $a ( values %$assocs ) {
            next unless ref($a) eq 'HASH';
            if (   _text( $a->{to} ) eq $id
                && _is_true( $a->{owned} )
                && grep { $_ eq 'insert' } @{ _list( $a->{write} ) } )
            {
                $inserted = 1;
                my $on = _obj( $a->{on} ) // {};
                return 0 if grep { _text($_) eq $name } values %$on;
            }
        }
    }
    return 0 unless $inserted;
    return 0 if grep { $_ eq 'insert' } @{ _list( $col->{write} ) };
    return 0 if defined $col->{default};
    return 0
      if defined( $col->{value_from} ) && grep { $_ eq 'insert' }
      @{ _host_writes($col) };
    return 1;
}

sub _host_writes {
    my ($col) = @_;
    return [] unless defined $col->{value_from};
    my $on = _list( ( _obj( $col->{value_from} ) // {} )->{on} );
    return @$on ? $on : ['insert'];
}

sub _computed {
    my ( $self, $id, $computed, $at ) = @_;
    my $field_cb = sub {
        my ($from) = @_;
        return sub {
            my ($path) = @_;
            if ( !$self->_resolve( $from, $path ) ) {
                $self->_add( 'query_field_not_found', $at,
                    "$path is no field that $from reaches" );
            }
        };
    };
    my $buckets = _arr( $computed->{buckets} ) // [];
    for my $i ( 0 .. $#$buckets ) {
        my $b = _obj( $buckets->[$i] ) or next;
        if ( Selecto::Domain::V3::Values::less( $b->{max}, $b->{min} ) ) {
            $self->_add( 'invalid_bucket', "$at/buckets/$i",
                'max is less than min' );
        }
    }
    my $ckind = _text( $computed->{kind} );
    if ( $ckind eq 'association_aggregate' ) {
        my $name = _text( $computed->{association} );
        my $to   = $self->_leads_to( $id, $name );
        if ( $to eq '' ) {
            $self->_add( 'association_target_not_found',
                "$at/association", "$id has no association $name" );
            return;
        }
        $field_cb->($to)->( _text( $computed->{field} ) );
        my $wheres = _arr( $computed->{where} ) // [];
        for my $i ( 0 .. $#$wheres ) {
            $self->_fixed_filter( $to, $wheres->[$i], "$at/where/$i" );
        }
        return;
    }
    if ( $ckind eq 'predicate' ) {
        $self->_fixed_filter( $id, $computed->{expression}, "$at/expression" );
        return;
    }
    _walk_computed( $computed, $field_cb->($id),
        sub { $self->_exists( $id, $_[0], $_[1], $at ) } );
    my @single = @{ _value_fields( $computed->{expression} ) };
    if ( $ckind eq 'call' ) {
        $self->_called( $id, $computed, $at );
        for my $argument ( @{ _arr( $computed->{args} ) // [] } ) {
            push @single, @{ _value_fields($argument) };
        }
    }
    for my $k (qw(from to field)) {
        my $v = _text( $computed->{$k} );
        push @single, $v if $v ne '' && !( $k ne 'field' && $v eq 'now' );
    }
    for my $path (@single) {
        if ( $self->_many( $id, $path ) ) {
            $self->_add( 'value_along_many', $at,
                "$path may have several values for one row" );
        }
    }
    $self->_no_values( $id, $computed->{expression}, $at );
    $self->_else_last( $computed->{expression}, $at );
}

sub _called {
    my ( $self, $id, $computed, $at ) = @_;
    my $fname   = _text( $computed->{function} );
    my $fn      = _obj( ( _obj( $self->{raw}{functions} ) // {} )->{$fname} );
    my $allowed = _list( ( $fn // {} )->{allowed_in} );
    if (@$allowed) {
        my %allowed_set = map { $_ => 1 } @$allowed;
        for my $place (qw(select filter order group)) {
            if ( !$allowed_set{$place} ) {
                $self->_add( 'invalid_function_call', $at,
                    "a column stands in $place too, and $fname may not" );
                return;
            }
        }
    }
    if ( _text( ( $fn // {} )->{reads} ) eq 'tenanted' && $self->_shared($id) )
    {
        $self->_add( 'shared_to_tenant', $at,
            "$id is shared by all tenants, and $fname reads rows of one" );
    }
    my @given;
    for my $argument ( @{ _arr( $computed->{args} ) // [] } ) {
        my $arg_arr = _arr($argument) // [];
        push @given, $arg_arr->[1];
    }
    my $form = $self->_form_of( $id, $computed );
    if ( defined($fn) && _text( $fn->{kind} ) ne 'table' && !defined($form) ) {
        $self->_add( 'invalid_function_call', $at,
            "$fname does not take these arguments" );
        return;
    }
    $self->_call( $id, [ 'udf', $computed->{function}, \@given ],
        'select', $at, "$at/args", sub { } );
}

sub _form_of {
    my ( $self, $id, $computed ) = @_;
    my $given = _arr( $computed->{args} ) // [];
    my $fname = _text( $computed->{function} );
    my $fn    = _obj( ( _obj( $self->{raw}{functions} ) // {} )->{$fname} );
    my $found;
    for my $form ( @{ _forms($fn) } ) {
        my ( $i, $fits, @wanted, @values ) = ( 0, 1 );
        for my $arg ( @{ _arr( ( _obj($form) // {} )->{args} ) // [] } ) {
            my $a      = _obj($arg) or next;
            my $source = _text( $a->{source} );
            next if $source eq 'tenant' || $source eq '';
            my $is_field =
              ( $i < @$given
                  && _text( ( _arr( $given->[$i] ) // [] )->[0] ) eq 'field' )
              ? 1
              : 0;
            $fits =
                 $fits
              && $i < @$given
              && ( ( $source eq 'selector' ? 1 : 0 ) == $is_field );
            if ($fits) {
                push @wanted, [ $source, _text( $a->{type} ) ];
                push @values, ( _arr( $given->[$i] ) // [] )->[1];
            }
            $i++;
        }
        if (   $fits
            && $i == @$given
            && ( !defined($found) || $self->_typed( $id, \@wanted, \@values ) )
          )
        {
            $found = _obj($form);
        }
    }
    return $found;
}

sub _value_fields {
    my ($value) = @_;
    my $entries = _arr($value);
    return [] unless $entries && @$entries;
    my $op = _text( $entries->[0] );
    return []                         if $op eq 'literal';
    return [ _text( $entries->[1] ) ] if $op eq 'field' || $op eq 'json_text';
    my @fields;
    for my $raw ( @$entries[ 1 .. $#$entries ] ) {
        my $entry = $op eq 'case' ? _arr($raw)->[1] : $raw;
        push @fields, @{ _value_fields($entry) };
    }
    return \@fields;
}

sub _else_last {
    my ( $self, $value, $at ) = @_;
    if ( !_ends_with_else($value) ) {
        $self->_add( 'invalid_domain', $at,
            'a case has a condition, and else is its last branch' );
    }
}

sub _ends_with_else {
    my ($value) = @_;
    my $entries = _arr($value);
    return 1 unless $entries && @$entries;
    my $op = _text( $entries->[0] );
    return 1 if $op eq 'literal' || $op eq 'json_text';
    for my $i ( 1 .. $#$entries ) {
        my $entry = $entries->[$i];
        if ( $op eq 'case' ) {
            my $pair = _arr($entry) or return 0;
            if ( _text( $pair->[0] ) eq 'else'
                && ( $i == 1 || $i < $#$entries ) )
            {
                return 0;
            }
            $entry = $pair->[1];
        }
        return 0 unless _ends_with_else($entry);
    }
    return 1;
}

sub _no_values {
    my ( $self, $id, $expr, $at ) = @_;
    my $entries = _arr($expr);
    return unless $entries && @$entries;
    my $op = _text( $entries->[0] );
    return if $op eq 'literal' || $op eq 'json_text';
    if ( $op eq 'case' ) {
        for my $branch ( @$entries[ 1 .. $#$entries ] ) {
            my $pair = _arr($branch) or next;
            if ( _text( $pair->[0] ) eq 'else' ) {
                $self->_no_values( $id, $pair->[1], $at );
            }
            else {
                $self->_fits( $id, '', $pair->[0], $at );
                $self->_values( $pair->[0], $at, {}, 0 );
                $self->_no_values( $id, $pair->[1], $at );
            }
        }
        return;
    }
    for my $entry ( @$entries[ 1 .. $#$entries ] ) {
        $self->_no_values( $id, $entry, $at );
    }
}

sub _walk_computed {
    my ( $computed, $field_cb, $exists_cb ) = @_;
    for my $key (qw(from to field)) {
        my $name = _text( $computed->{$key} );
        $field_cb->($name)
          if $name ne '' && !( $key ne 'field' && $name eq 'now' );
    }
    for my $argument ( @{ _arr( $computed->{args} ) // [] } ) {
        _walk_value( $argument, $field_cb, $exists_cb );
    }
    if ( _text( $computed->{kind} ) eq 'predicate' ) {
        _walk_filter(
            $computed->{expression}, $field_cb,
            _fields_only($field_cb), $exists_cb
        );
    }
    else {
        _walk_value( $computed->{expression}, $field_cb, $exists_cb );
    }
}

sub _fields_only {
    my ($field_cb) = @_;
    return sub {
        my ( $kind, $name ) = @_;
        $field_cb->($name) if $kind eq 'field';
    };
}

# ---- Associations ----

sub _leads_to {
    my ( $self, $id, $assoc ) = @_;
    my $to = _text(
        (
            _obj(
                (
                    _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {}
                )->{$assoc}
            ) // {}
        )->{to}
    );
    return '' unless $self->{tables}{$to};
    my $pl = $self->_place( $id, $assoc );
    return $pl if exists $self->{further}{$pl};
    return $to;
}

sub _leads_on {
    my ( $self, $id ) = @_;
    my $schema   = $self->_schema($id);
    my $standing = $self->_standing($id);
    my $s_cols   = _obj( $self->{tables}{$schema}{columns} )      // {};
    my $s_assocs = _obj( $self->{tables}{$schema}{associations} ) // {};
    for my $name ( sort keys %$standing ) {
        my $same  = "$schema/associations/$name";
        my $taken = ( $id eq $same || index( $id, "$same/" ) == 0 ) ? 1 : 0;
        if ( defined( $s_cols->{$name} )
            || ( !$taken && defined( $s_assocs->{$name} ) ) )
        {
            $self->_add(
                'name_used_twice',
                _table_pointer($id) . "/associations/$name",
                "$schema has $name already"
            );
        }
        $self->_association( $id, $name );
    }
}

sub _association {
    my ( $self, $id, $name ) = @_;
    my $a =
      _obj( ( _obj( $self->{tables}{$id}{associations} ) // {} )->{$name} )
      or return;
    my $at = _table_pointer($id) . "/associations/$name";
    my $to = $self->_leads_to( $id, $name );
    if ( $to eq '' ) {
        $self->_add( 'association_target_not_found',
            "$at/to", 'there is no schema ' . _text( $a->{to} ) );
        return;
    }
    if ( defined( $a->{write} ) && $self->_derived($to) ) {
        $self->_add( 'derived_table_read_only', "$at/write",
            "nobody writes to $to: its rows are made by the domain" );
    }
    if ( my $th = _obj( $a->{through} ) ) {
        $self->_through( $id, $to, $th, "$at/through" );
        $self->_outer( _text( $th->{schema} ), $a->{join}, "$at/join" )
          unless $self->_owned_rows($to);
        if ( ( _text( $a->{join} ) eq 'right' || _text( $a->{join} ) eq 'full' )
            && !$self->_owned_rows( _text( $th->{schema} ) )
            && !$self->_owned_rows($to) )
        {
            $self->_add( 'invalid_domain', "$at/join",
                'a bridged association cannot use right or full join' );
        }
    }
    else {
        $self->_direct( $id, $to, $a, $at );
    }
    $self->_outer( $to, $a->{join}, "$at/join" );
    if (   !_is_true( $a->{owned} )
        && $self->_schema($id) eq $id
        && !$self->_derived($id)
        && !$self->_derived($to)
        && !$self->_owned_rows($to)
        && $self->_belongs( $id, $to,
            $self->_key_part( _obj( $a->{on} ), $to ) ) )
    {
        $self->_add( 'ownership_contradiction', $at,
'another association by this key says owned, and this one would be a reference; write owned here too'
        );
    }
    my $wheres = _arr( $a->{where} ) // [];
    for my $i ( 0 .. $#$wheres ) {
        $self->_meets( $id, $to, $wheres->[$i], "$at/where/$i" );
    }
    for my $col ( @{ _list( $a->{identity} ) } ) {
        $self->_key( $to, $col, "$at/identity" );
    }
    $self->_sought( $to, _list( $a->{identity} ), "$at/identity" );
    my $ubs = _arr( $a->{unique_by} ) // [];
    for my $i ( 0 .. $#$ubs ) {
        for my $col ( @{ _list( $ubs->[$i] ) } ) {
            $self->_key( $to, $col, "$at/unique_by/$i" );
        }
    }
    if ( Selecto::Domain::V3::Values::less( $a->{max_items}, $a->{min_items} ) )
    {
        $self->_add( 'invalid_relationship_bounds', "$at/max_items",
            'max_items is less than min_items' );
    }
    elsif (_text( $a->{cardinality} ) eq 'one'
        && Selecto::Domain::V3::Values::less( 1, $a->{min_items} ) )
    {
        $self->_add( 'invalid_relationship_bounds', "$at/min_items",
            'the association leads to one row at most' );
    }
}

sub _meets {
    my ( $self, $id, $to, $filter, $at ) = @_;
    $self->_filter( $to, $filter, $at );
    $self->_fits( $to, $id, $filter, $at );
    $self->_values( $filter, $at, {}, 1 );
    _walk_filter(
        $filter,
        sub { },
        sub {
            my ( $kind, $name ) = @_;
            $self->_key( $id, $name, $at ) if $kind eq 'this';
        },
        sub { }
    );
}

sub _key {
    my ( $self, $id, $col, $at ) = @_;
    if ( !$self->_stored( $id, $col ) ) {
        $self->_add( 'association_key_not_found', $at,
            "$id has no stored column $col" );
    }
}

sub _direct {
    my ( $self, $id, $to, $a, $at ) = @_;
    my $on    = _obj( $a->{on} ) // {};
    my $known = scalar @{ $self->{findings} };
    for my $left ( sort keys %$on ) {
        my $right = _text( $on->{$left} );
        if (
            !defined(
                ( _obj( $self->{tables}{$id}{columns} ) // {} )->{$left}
            )
          )
        {
            $self->_add( 'association_key_not_found', "$at/on/$left",
                "$id has no column $left" );
        }
        $self->_key( $to, $right, "$at/on/$left" );
        if (   $self->_column_type( $id, $left ) eq 'unknown'
            || $self->_column_type( $to, $right ) eq 'unknown' )
        {
            $self->_add( 'unknown_type_compared', "$at/on/$left",
                'nothing says how a column of type unknown compares' );
        }
        elsif ( !$self->_owned_rows($to) ) {

            # The key of an owned row is held to more, below.
            $self->_pair(
                $self->_kind_at( $id, $left ),
                $self->_kind_at( $to, $right ),
                "$at/on/$left"
            );
        }
    }
    return if @{ $self->{findings} } > $known;
    return unless $self->_step( $id, $to, $at );

    my $owned   = _is_true( $a->{owned} );
    my @on_keys = sort keys %$on;
    my $wk      = $self->_whole_key( $id, $to );
    if ( $owned && $self->_derived($id) ) {
        $self->_add( 'ownership_contradiction', "$at/owned",
"the rows of $id are made by the domain and own none; start from the table that has them"
        );
    }
    elsif (
           $self->_owned_rows($to)
        && !$owned
        && !(
               $self->_schema($id) ne $id
            && $self->_owns( $id, $self->_schema($to), $on )
        )
      )
    {
        $self->_add( 'owned_rows_without_owner', $at,
                "the rows of $to belong to the row above them, and "
              . _last_segment($at)
              . ' does not say that it owns them' );
    }
    elsif ( $owned && $self->_owned_rows($to) && $self->_shared($id) ) {
        $self->_add( 'ownership_contradiction', "$at/owned",
"$id is shared, so the rows that it owns are shared too: say so in $to"
        );
    }
    elsif ( $owned && $self->_shared($to) && !$self->_shared($id) ) {
        $self->_add( 'ownership_contradiction', "$at/owned",
"$to says that everybody shares its rows, so no row of $id owns them"
        );
    }
    elsif ( $owned && join( "\0", @on_keys ) ne join( "\0", @$wk ) ) {
        $self->_add( 'owned_key_not_primary', "$at/on",
            "rows are owned by the whole primary key of $id" );
    }
    elsif ( $owned && $self->_owned_rows($to) ) {
        $self->_compared( $id, $to, $a, $at );
        for my $col ( sort map { _text($_) } values %$on ) {
            $self->_owner_kept( $to, $col, $at );
        }
    }
    if ( defined( $a->{key_compare} ) && !$self->_owned_rows($to) ) {
        $self->_add( 'invalid_domain', "$at/key_compare",
"$to says itself whose its rows are, so nothing hangs on how the key compares"
        );
    }
}

sub _compared {
    my ( $self, $id, $to, $a, $at ) = @_;
    my $on    = _obj( $a->{on} ) // {};
    my $words = 0;
    for my $left ( sort keys %$on ) {
        my $here = Selecto::Domain::V3::Values::key_kind(
            $self->_column_type( $id, $left ) );
        my $there = Selecto::Domain::V3::Values::key_kind(
            $self->_column_type( $to, _text( $on->{$left} ) ) );
        if ( $here ne $there ) {
            $self->_add( 'owner_key_types_differ', "$at/on/$left",
"the two columns are a $here and a $there, and the database would convert one"
            );
            return;
        }
        $words = 1 if $here eq 'string' || $here eq 'citext';
    }
    if (   $words
        && _text( $a->{key_compare} ) ne 'same'
        && !defined( $self->{tables}{$to}{entries} ) )
    {
        $self->_add( 'owner_key_compare_undeclared', $at,
"a text key may take a for A in one column only; say key_compare, or name the tenant column of $to"
        );
    }
}

sub _column_type {
    my ( $self, $id, $col ) = @_;
    return _text(
        (
            _obj(
                ( _obj( ( $self->{tables}{$id} // {} )->{columns} ) // {} )
                ->{$col}
            ) // {}
        )->{type}
    );
}

# _pair makes sure that the database can compare the two columns of a key at all.
sub _pair {
    my ( $self, $here, $there, $at ) = @_;
    $here  //= '';
    $there //= '';
    return
         if $here eq 'unknown'
      || $there eq 'unknown'
      || Selecto::Domain::V3::Values::stands_for( $here,  $there )
      || Selecto::Domain::V3::Values::stands_for( $there, $here )
      || ( Selecto::Domain::V3::Values::is_moment_type($here)
        && Selecto::Domain::V3::Values::is_moment_type($there) );
    $self->_add( 'value_type_mismatch', $at,
        "a value of type $here is never one of type $there" );
}

# _cast_to gives the type of a column of the key after target_key_cast. Everything has a text,
# and only a text or a whole number becomes a whole number.
sub _cast_to {
    my ( $cast, $kind ) = @_;
    my $c = _text($cast);
    if (
        $c eq 'string'
        || (
            $c eq 'integer'
            && (   Selecto::Domain::V3::Values::is_text_type($kind)
                || Selecto::Domain::V3::Values::key_kind($kind) eq 'integer' )
        )
      )
    {
        return $c;
    }
    return $kind;
}

sub _through {
    my ( $self, $id, $to, $th, $at ) = @_;
    my $table = _text( $th->{schema} );
    if ( !$self->{tables}{$table} || $table eq 'source' ) {
        $self->_add( 'association_target_not_found',
            "$at/schema", "there is no schema $table" );
        return;
    }
    my $known = scalar @{ $self->{findings} };
    my $from  = _obj( $th->{from} ) // {};
    my $rest  = _obj( $th->{to} )   // {};
    my $pair  = sub {
        my ( $left, $right, $col, $other, $pat, $cast ) = @_;
        $self->_key( $left,  $col,   $pat );
        $self->_key( $right, $other, $pat );
        if (   $self->_column_type( $left, $col ) eq 'unknown'
            || $self->_column_type( $right, $other ) eq 'unknown' )
        {
            $self->_add( 'unknown_type_compared', $pat,
                'nothing says how a column of type unknown compares' );
        }
        else {
            $self->_pair( _cast_to( $cast, $self->_kind_at( $left, $col ) ),
                _cast_to( $cast, $self->_kind_at( $right, $other ) ), $pat );
        }
    };
    for my $left ( sort keys %$from ) {
        $pair->(
            $id, $table, $left, _text( $from->{$left} ),
            "$at/from/$left", undef
        );
    }
    for my $left ( sort keys %$rest ) {
        $pair->(
            $table,         $to, $left, _text( $rest->{$left} ),
            "$at/to/$left", $th->{target_key_cast}
        );
    }
    my $wheres = _arr( $th->{where} ) // [];
    for my $i ( 0 .. $#$wheres ) {
        $self->_meets( $id, $table, $wheres->[$i], "$at/where/$i" );
    }
    return
         if @{ $self->{findings} } > $known
      || !$self->_step( $id,    $table, $at )
      || !$self->_step( $table, $to,    $at );
    if ( $self->_owned_rows($table) && !$self->_owns( $id, $table, $from ) ) {
        $self->_add( 'owned_rows_without_owner', $at,
"the rows of $table belong to the row above them; declare an owned association from $id with the same key"
        );
    }
    if ( $self->_owned_rows($to) ) {
        $self->_add( 'owned_rows_without_owner', $at,
"the rows of $to belong to the row above them, and a join table owns nothing"
        );
    }
}

sub _owns {
    my ( $self, $id, $to, $on ) = @_;
    my $assocs = _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {};
    for my $a ( values %$assocs ) {
        next unless ref($a) eq 'HASH';
        return 1
          if _text( $a->{to} ) eq $to
          && _is_true( $a->{owned} )
          && _equal( $a->{on}, $on );
    }
    return 0;
}

# ---- Paths ----

sub _resolve {
    my ( $self, $id, $path ) = @_;
    return if !defined($path) || $path eq '';
    my $table = $self->_reach( $id, _way_to($path) );
    return if $table eq '';
    my $idx = rindex( $path, '.' );
    my $col = $idx >= 0 ? substr( $path, $idx + 1 ) : $path;
    return _obj(
        ( _obj( ( $self->{tables}{$table} // {} )->{columns} ) // {} )->{$col}
    );
}

sub _reach {
    my ( $self, $id, $way ) = @_;
    return $id if !defined($way) || $way eq '';
    my %taken;
    for my $step ( split /\./, $way ) {
        my $one = $self->_place( $id, $step );
        $id = $self->_leads_to( $id, $step );
        return '' if $id eq '' || $taken{$one}++;
    }
    return $id;
}

sub _end {
    my ( $self, $id, $way ) = @_;
    for my $step ( split /\./, $way ) {
        next if $step eq '' || $id eq '';
        $id = $self->_leads_to( $id, $step );
    }
    return $id;
}

sub _closed {
    my ( $self, $id, $way ) = @_;
    return 0 if !defined($way) || $way eq '';
    for my $step ( split /\./, $way ) {
        my $a =
          _obj( ( _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {} )
            ->{$step} );
        return 1 if $a && _is_true( $a->{hidden} );
        $id = $self->_leads_to( $id, $step );
        return 0 if $id eq '';
    }
    return 0;
}

sub _many {
    my ( $self, $id, $path ) = @_;
    return 0 unless $self->_resolve( $id, $path );
    my $way = _way_to($path);
    return 0 if $way eq '';
    for my $step ( split /\./, $way ) {
        my $a =
          _obj( ( _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {} )
            ->{$step} );
        return 1 if $a && _text( $a->{cardinality} ) eq 'many';
        $id = $self->_leads_to( $id, $step );
        return 0 if $id eq '';
    }
    return 0;
}

sub _shown { return $_[0]->_shows_on( '', $_[1], $_[2], $_[3] ) }

sub _shows_on {
    my ( $self, $way, $path, $at, $place ) = @_;
    return 0
      unless $self->_shows_in( $self->_reach( 'source', $way ), $path, $at,
        $place );
    if ( $self->_hidden_path( $way, $path ) ) {
        $self->_add( 'hidden_field_used', $at, "$path is hidden on this path" );
        return 0;
    }
    return 1;
}

sub _unread {
    my ($col) = @_;
    return 0 unless ref($col) eq 'HASH';
    return ( _is_true( $col->{hidden} ) || _is_true( $col->{write_only} ) )
      ? 1
      : 0;
}

sub _written_by {
    my ( $self, $path ) = @_;
    my $way = _way_to($path);
    return 0 if $way eq '';
    my $id  = 'source';
    my $may = [qw(insert update)];
    for my $step ( split /\./, $way ) {
        my $write = _list(
            (
                _obj(
                    (
                        _obj( ( $self->{tables}{$id} // {} )->{associations} )
                          // {}
                    )->{$step}
                ) // {}
            )->{write}
        );
        my %may_set = map { $_ => 1 } @$may;
        if ( !$may_set{update} ) {
            $write = [ grep { $_ eq 'insert' && $may_set{insert} } @$write ];
        }
        $may = $write;
        return 0 unless @$may;
        $id = $self->_leads_to( $id, $step );
    }
    my $col     = $self->_resolve( 'source', $path ) // {};
    my %may_set = map { $_ => 1 } @$may;
    for my $one ( @{ _list( $col->{write} ) } ) {
        return 1 if $may_set{$one} || ( $one eq 'fill' && $may_set{update} );
    }
    return 0;
}

sub _hidden_path {
    my ( $self, $way, $path ) = @_;
    my $full = $way ne '' ? "$way.$path" : $path;
    return ( grep { $_ eq $full } @{ _list( $self->{raw}{hidden_paths} ) } )
      ? 1
      : 0;
}

sub _shows_in {
    my ( $self, $id, $path, $at, $place ) = @_;
    my $col = $self->_resolve( $id, $path );
    if ( !$col ) {
        $self->_add( 'query_field_not_found', $at,
            "$path is no field that $id reaches" );
        return 0;
    }
    if ( _is_true( $col->{hidden} ) ) {
        $self->_add( 'hidden_field_used', $at, "$path is hidden" );
        return 0;
    }
    if ( _unread($col) ) {
        $self->_add( 'hidden_field_used', $at,
            "callers only write $path, and nobody reads it" );
        return 0;
    }
    if ( $self->_closed( $id, _way_to($path) ) ) {
        $self->_add( 'hidden_field_used', $at,
            "an association on the way to $path is hidden" );
        return 0;
    }
    if ( $place eq 'select' && _is_false( $col->{selectable} ) ) {
        $self->_add( 'field_not_selectable', $at, "$path is not selectable" );
        return 0;
    }
    my $kind = Selecto::Domain::V3::Values::kind_of($col);
    if (
        (
            ( $place eq 'order' || $place eq 'group' )
            && !Selecto::Domain::V3::Values::has_order($kind)
        )
        || ( $place eq 'aggregate' && _text( $col->{type} ) eq 'unknown' )
      )
    {
        $self->_unordered( $kind, $path, $at );
        return 0;
    }
    return 1;
}

sub _imports {
    my ($self)  = @_;
    my $imports = _obj( $self->{raw}{imports} ) or return;
    my $writes  = _obj( $self->{raw}{writes} ) // {};
    if (   !defined( $writes->{insert} )
        && !defined( $writes->{update} )
        && !defined( $writes->{upsert} ) )
    {
        $self->_add( 'import_not_writable', '/imports',
            'writes opens neither insert nor update' );
        return;
    }
    my $fields     = _obj( $imports->{fields} ) // {};
    my $scopes     = $self->_scopes('source');
    my %scope_cols = map { _text($_) => 1 } values %$scopes;
    for my $field ( sort keys %$fields ) {
        my $fspec   = _obj( $fields->{$field} ) // {};
        my $matches = _is_true( $fspec->{match_only} );
        if ( $matches && !$self->_stored( 'source', $field ) ) {
            $self->_add(
                'write_field_not_found',
                "/imports/fields/$field",
                "the starting table has no stored column $field"
            );
        }
        elsif (
            $scope_cols{$field}
            || (   !$matches
                && !$self->_permits( 'insert', $field )
                && !$self->_permits( 'update', $field ) )
          )
        {
            $self->_add( 'import_not_writable', "/imports/fields/$field",
                "$field does not say write" );
        }
    }
    my $ksets = _arr( $imports->{key_sets} ) // [];
    for my $i ( 0 .. $#$ksets ) {
        my $kset    = _obj( $ksets->[$i] ) // {};
        my $at      = "/imports/key_sets/$i/fields";
        my $kfields = _list( $kset->{fields} );
        $self->_sought( 'source', $kfields, $at );
        for my $j ( 0 .. $#$kfields ) {
            my $kf = $kfields->[$j];
            if ( !$self->_stored( 'source', $kf ) ) {
                $self->_add( 'write_field_not_found', "$at/$j",
                    "the starting table has no stored column $kf" );
            }
            elsif ( !defined $fields->{$kf} ) {
                $self->_add( 'invalid_import', "$at/$j",
"$kf is not among the fields of the import, so nothing gives its value"
                );
            }
        }
        for my $pair (
            [ 'allowed_on_match',   'default_on_match' ],
            [ 'allowed_on_missing', 'default_on_missing' ]
          )
        {
            my ( $allowed, $chosen ) = @$pair;
            if ( defined( $kset->{$allowed} ) && defined( $kset->{$chosen} ) ) {
                my $val = _text( $kset->{$chosen} );
                if ( !grep { $_ eq $val } @{ _list( $kset->{$allowed} ) } ) {
                    $self->_add(
                        'invalid_import',
                        "/imports/key_sets/$i/$chosen",
                        "$val is not in $allowed"
                    );
                }
            }
        }
    }
    my $imp_actions = _obj( $imports->{actions} )   // {};
    my $dom_actions = _obj( $self->{raw}{actions} ) // {};
    for my $name ( sort keys %$imp_actions ) {
        my $at = '/imports/actions/' . _escape($name);
        if ( !defined $dom_actions->{$name} ) {
            $self->_add( 'import_not_writable', $at,
                "there is no action $name" );
            next;
        }
        my ($inputs) = $self->_inputs_of($name);
        my $imp_inps =
          _obj( ( _obj( $imp_actions->{$name} ) // {} )->{inputs} ) // {};
        for my $input ( sort keys %$imp_inps ) {
            if ( !defined $inputs->{$input} ) {
                $self->_add(
                    'action_input_not_found',
                    "$at/inputs/" . _escape($input),
                    "the action $name has no input $input"
                );
            }
        }
        my $action_inps =
          _obj( ( _obj( $dom_actions->{$name} ) // {} )->{inputs} ) // {};
        for my $input ( sort keys %$action_inps ) {
            my $one = _obj( $action_inps->{$input} ) // {};
            if (   _is_true( $one->{required} )
                && !defined( $one->{default} )
                && !defined( $imp_inps->{$input} ) )
            {
                $self->_add( 'invalid_import', "$at/inputs",
"the action $name needs the input $input, and nothing fills it"
                );
            }
        }
    }
}

sub _outer {
    my ( $self, $id, $kind, $at ) = @_;
    my $k = _text($kind);
    if ( $self->_owned_rows($id) && ( $k eq 'right' || $k eq 'full' ) ) {
        $self->_add( 'owned_rows_unmatched', $at,
            "a $k join keeps rows of $id that belong to no row of the tenant" );
    }
}

# ---- Data Rules static checking (rules.go) ----

my %RULE_PRESENCE = map { $_ => 1 } qw(
  present not_null absent
  presence.required presence.non_null presence.absent
);

my %RULE_AS_TEXTS = map { $_ => 1 } (
    qw(eq neq one_of not_one_of integer),
    'type integer',
    qw(value.eq value.neq membership.in membership.not_in number.integer),
);

my %RULE_BESIDES =
  map { $_ => 1 } qw(message id on stage enforcement version match);

sub _path_of {
    my ($path) = @_;
    return ["$path"] if _is_text($path);
    return _list($path);
}

sub _each_check {
    my ( $rule, $path, $visit ) = @_;
    return unless ref($rule) eq 'HASH';
    my $under = sub { [ @$path, @{ _path_of( $_[0] ) } ] };
    my $op    = _text( $rule->{op} );
    if ( $op ne '' ) {
        if ( $op eq 'all' || $op eq 'any' ) {
            for my $child ( @{ _arr( $rule->{rules} ) // [] } ) {
                _each_check( _obj($child), $path, $visit );
            }
        }
        elsif ( $op eq 'not' ) {
            _each_check( _obj( $rule->{rule} ), $path, $visit );
        }
        elsif ( $op eq 'path.test' ) {
            _each_check( _obj( $rule->{test} ),
                _path_of( $rule->{path} ), $visit );
        }
        elsif ( $op eq 'value.compare_path' ) {
            $visit->( $path,                     $op, 0 );
            $visit->( _path_of( $rule->{path} ), $op, 0 );
        }
        elsif ( $op eq 'collection.sum' ) {
            $visit->( $path,                     $op, 0 );
            $visit->( $under->( $rule->{path} ), $op, 1 );
        }
        elsif ( $op eq 'collection.unique_by' ) {
            $visit->( $path, $op, 0 );
            for my $inner ( @{ _arr( $rule->{paths} ) // [] } ) {
                $visit->( $under->($inner), $op, 1 );
            }
        }
        elsif ( $op eq 'type.is' ) {
            $visit->( $path, 'type ' . _text( $rule->{type} ), 0 );
        }
        else {
            $visit->( $path, $op, 0 );
        }
        return;
    }
    for my $word ( sort keys %$rule ) {
        my $value = $rule->{$word};
        if ( $word eq 'all' || $word eq 'any' ) {
            for my $child ( @{ _arr($value) // [] } ) {
                _each_check( _obj($child), $path, $visit );
            }
        }
        elsif ( $word eq 'not' ) {
            _each_check( _obj($value), $path, $visit );
        }
        elsif ( $word eq 'when' ) {
            my $test = _obj($value) // {};
            my $about =
              defined( $test->{field} ) ? _path_of( $test->{field} ) : $path;
            _each_check( $test, $about, $visit );
        }
        elsif ( $word eq 'field' ) {

            # of a when
        }
        elsif ( $word eq 'equals_field' ) {
            $visit->( $path,            $word, 0 );
            $visit->( _path_of($value), $word, 0 );
        }
        elsif ( $word eq 'compare_field' ) {
            $visit->( $path,                                       $word, 0 );
            $visit->( _path_of( ( _obj($value) // {} )->{field} ), $word, 0 );
        }
        elsif ( $word eq 'sum' ) {
            $visit->( $path,                                       $word, 0 );
            $visit->( $under->( ( _obj($value) // {} )->{field} ), $word, 1 );
        }
        elsif ( $word eq 'unique_by' ) {
            $visit->( $path, $word, 0 );
            for my $inner ( @{ _arr($value) // [] } ) {
                $visit->( $under->($inner), $word, 1 );
            }
        }
        elsif ( $word eq 'type' ) {
            $visit->( $path, 'type ' . _text($value), 0 );
        }
        elsif ( !$RULE_BESIDES{$word} ) {
            $visit->( $path, $word, 0 );
        }
    }
}

sub _askable {
    my ( $self, $rule, $path, $root, $at ) = @_;
    _each_check(
        $rule, $path,
        sub {
            my ( $p, $word, $sum ) = @_;
            my $called = join( '.', @$p );
            my ( $kind, $there ) = $root->( $p, $sum );
            if ( !$there ) {
                $self->_add( 'invalid_rules', $at,
                    "$called names nothing that a check could read" );
            }
            elsif ( $kind eq 'float' && !$RULE_PRESENCE{$word} ) {
                $self->_add( 'invalid_rules', $at,
                    "$called is a float, and a check reads exact numbers only"
                );
            }
            elsif ( $kind eq 'decimal' && $RULE_AS_TEXTS{$word} ) {
                $self->_add( 'invalid_rules', $at,
"$word compares $called as a text, and 1.5 may be written as 1.50; between and multiple_of compare numbers"
                );
            }
        }
    );
}

sub _below {
    my ( $self, $id, $rule, $path ) = @_;
    my $found = 0;
    my $root  = $self->_row($id);
    _each_check(
        $rule, $path,
        sub {
            my ( $p, undef, $sum ) = @_;
            my ($kind) = $root->( $p, $sum );
            $found ||= ( $kind eq 'rows' ) ? 1 : 0;
        }
    );
    return $found;
}

sub _row {
    my ( $self, $id ) = @_;
    return sub {
        my ( $path, $sum ) = @_;
        return ( '', 0 ) if !@$path;
        my $assocs = _obj( ( $self->{tables}{$id} // {} )->{associations} );
        if ( $assocs && defined( $assocs->{ $path->[0] } ) ) {
            if ( $sum && @$path == 2 ) {
                my $to = $self->_leads_to( $id, $path->[0] );
                return (
                    $self->_column_type( $to, $path->[1] ),
                    $self->_stored( $to, $path->[1] )
                );
            }
            return ( 'rows', @$path == 1 ? 1 : 0 );
        }
        my $kind = $self->_column_type( $id, $path->[0] );
        if ( @$path > 1 ) {
            return ( $kind,
                ( $kind eq 'json' || ( $sum && $kind eq 'array' ) ) ? 1 : 0 );
        }
        return ( $kind, $self->_stored( $id, $path->[0] ) );
    };
}

sub _given {
    my ( $self, $inputs, $goes ) = @_;
    return sub {
        my ( $path, $sum ) = @_;
        return ( '', 0 ) if !@$path || !defined( $inputs->{ $path->[0] } );
        my $input = _obj( $inputs->{ $path->[0] } ) // {};
        if ( @$path == 2 && defined( $input->{item} ) ) {
            my $entry = ( _obj( $input->{item} ) // {} )->{ $path->[1] };
            return (
                _text( ( _obj($entry) // {} )->{type} ),
                ( $sum && defined($entry) ) ? 1 : 0
            );
        }
        my $kind = _text( $input->{type} );
        if (   $kind eq ''
            && ref($goes) eq 'HASH'
            && ref( $goes->{ $path->[0] } ) eq 'ARRAY'
            && @{ $goes->{ $path->[0] } } )
        {
            $kind = $self->_column_type( 'source', $goes->{ $path->[0] }[0] );
        }
        if ( @$path > 1 ) {
            return (
                $kind,
                (
                         $kind eq ''
                      || $kind eq 'json'
                      || $kind eq 'object'
                      || ( $sum && $kind eq 'collection' )
                ) ? 1 : 0
            );
        }
        return ( $kind, 1 );
    };
}

sub _long_norm {
    my ($normalizer) = @_;
    my @words = map { _text( ( _obj($_) // {} )->{op} ) }
      @{ _arr( $normalizer->{steps} ) // [] };
    return join( ' ', @words );
}

sub _short_norm {
    my ($normalize) = @_;
    my @words = map { "text.$_" } @{ _list($normalize) };
    return join( ' ', @words );
}

sub _pipelines {
    my ( $self, $tables, $scope, $action, $name, $own, $at ) = @_;
    return unless defined $own;
    my $short_line = _short_norm($own);
    for my $id (@$tables) {
        my $rules = _obj( ( $self->{tables}{$id} // {} )->{rules} ) or next;
        my $binds = _obj( $rules->{bindings} )    // {};
        my $norms = _obj( $rules->{normalizers} ) // {};
        for my $value ( values %$binds ) {
            my $binding    = _obj($value) or next;
            my $subject    = _obj( $binding->{subject} ) // {};
            my $normalizer = _obj(
                $norms->{
                    _text( ( _obj( $binding->{normalizer} ) // {} )->{id} )
                }
            );
            next unless $normalizer;
            my $spath = _list( $subject->{path} );
            if (   _text( $subject->{scope} ) eq $scope
                && _text( $subject->{action} ) eq $action
                && @$spath == 1
                && $spath->[0] eq $name
                && $short_line ne _long_norm($normalizer) )
            {
                $self->_add( 'invalid_rules', "$at/normalize",
                    "rules normalizes $name in another way" );
            }
        }
    }
}

sub _inputs_of {
    my ( $self, $name ) = @_;
    my $action = _obj( ( _obj( $self->{raw}{actions} ) // {} )->{$name} ) // {};
    my ( %inputs, %goes );
    for my $one ( $action, @{ _arr( $action->{cases} ) // [] } ) {
        my $h    = _obj($one) or next;
        my $inps = _obj( $h->{inputs} ) // {};
        for my $iname ( keys %$inps ) {
            $inputs{$iname} = $inps->{$iname};
        }
        for my $word (@SETTING) {
            my $map = _obj( $h->{$word} ) // {};
            for my $col ( sort keys %$map ) {
                my $pair = _list( $map->{$col} );
                if ( @$pair == 2 && $pair->[0] eq 'input' ) {
                    push @{ $goes{ $pair->[1] } }, $col;
                }
            }
        }
    }
    return ( \%inputs, \%goes );
}

sub _input_rules {
    my ( $self, $action, $inputs, $all, $goes, $operation, $at ) = @_;
    return unless ref($inputs) eq 'HASH';
    for my $name ( sort keys %$inputs ) {
        my $input = _obj( $inputs->{$name} ) or next;
        my $iat   = "$at/" . _escape($name);
        if ( $action ne '' ) {
            $self->_pipelines( $self->_ids(), 'action_input', $action, $name,
                $input->{normalize}, $iat );
        }
        my $rlist = _arr( $input->{rules} ) // [];
        for my $i ( 0 .. $#$rlist ) {
            my $rule = _obj( $rlist->[$i] ) or next;
            my $rat  = "$iat/rules/$i";
            $self->_askable( $rule, [$name], $self->_given( $all, $goes ),
                $rat );
            if ( defined $rule->{on} ) {
                my $on = _list( $rule->{on} );
                if ( !grep { $_ eq $operation } @$on ) {
                    $self->_add(
                        'invalid_rules',
                        $rat,
'the action does none of the writes in on, so nothing asks this rule',
                        'rule_never_applies'
                    );
                }
            }
        }
        if ( my $item = _obj( $input->{item} ) ) {
            $self->_input_rules( '', $item, $item, undef, $operation,
                "$iat/item" );
        }
    }
}

sub _rules {
    my ( $self, $id ) = @_;
    my $table   = $self->{tables}{$id};
    my $at      = _table_pointer($id);
    my $columns = _obj( $table->{columns} ) // {};
    for my $name ( sort keys %$columns ) {
        my $col = _obj( $columns->{$name} ) or next;
        my $cat = "$at/columns/" . _escape($name);
        $self->_pipelines( [$id], 'candidate', '', $name, $col->{normalize},
            $cat );
        my $rlist = _arr( $col->{rules} ) // [];
        for my $i ( 0 .. $#$rlist ) {
            my $rule = _obj( $rlist->[$i] ) or next;
            my $rat  = "$cat/rules/$i";
            $self->_askable( $rule, [$name], $self->_row($id), $rat );
            my $on = _list( $rule->{on} );
            if ( @$on == 1 && $on->[0] eq 'delete' ) {
                $self->_add( 'invalid_rules', $rat,
                    'a delete writes no column, so nothing asks this rule' );
            }
            elsif (
                ( grep { $_ eq 'delete' } @$on )
                && ( _text( $rule->{stage} ) eq 'input'
                    || $self->_below( $id, $rule, [$name] ) )
              )
            {
                $self->_add( 'invalid_rules', $rat,
'a delete sends no values and takes the rows below along, so this has nothing to check'
                );
            }
        }
    }
    my $rules = _obj( $table->{rules} ) or return;
    $at .= '/rules';
    my $err = _validate_data_rules_contract($rules);
    if ( defined $err ) {
        $self->_add( 'invalid_rules', $at, $err );
        return;
    }
    my %pipelines;
    my $defs  = _obj( $rules->{definitions} ) // {};
    my $norms = _obj( $rules->{normalizers} ) // {};
    my $binds = _obj( $rules->{bindings} )    // {};
    for my $name ( sort keys %$binds ) {
        my $bat     = "$at/bindings/" . _escape($name);
        my $binding = _obj( $binds->{$name} ) or next;
        my $subject = _obj( $binding->{subject} ) // {};
        my $scope   = _text( $subject->{scope} );
        my $action  = _text( $subject->{action} );
        my $path    = _list( $subject->{path} );
        my $root    = $self->_row($id);
        if ( $scope eq 'action_input' ) {
            if (
                !defined( ( _obj( $self->{raw}{actions} ) // {} )->{$action} ) )
            {
                $self->_add( 'invalid_rules', $bat,
                    "$name is for the action $action, and there is none" );
                next;
            }
            $root = $self->_given( $self->_inputs_of($action) );
        }
        my $def =
          _obj( $defs->{ _text( ( _obj( $binding->{rule} ) // {} )->{id} ) } )
          // {};
        my $test      = _obj( $def->{test} ) // {};
        my $condition = _obj( $binding->{condition} );
        $self->_askable( $test,      $path, $root, $bat );
        $self->_askable( $condition, $path, $root, $bat ) if defined $condition;
        my $on    = _list( $binding->{operations} );
        my $below = 0;

        if ( $scope ne 'action_input' ) {
            $below = $self->_below( $id, $test, $path )
              || (
                defined($condition)
                ? $self->_below( $id, $condition, $path )
                : 0
              );
        }
        if (   ( $below || $scope eq 'input' )
            && ( !@$on || grep { $_ eq 'delete' } @$on ) )
        {
            $self->_add( 'invalid_rules', $bat,
"$name holds for a delete too, which sends no values and takes the rows below along; operations names the others"
            );
        }
        my $normalizer = _obj(
            $norms->{ _text( ( _obj( $binding->{normalizer} ) // {} )->{id} ) }
        );
        next unless $normalizer;
        if ( $scope eq 'input' ) {
            $self->_add( 'invalid_rules', $bat,
"$name normalizes in the stage input, and nothing stores what comes out"
            );
        }
        my $where = "$scope\n$action\n" . join( "\n", @$path );
        my $line  = _long_norm($normalizer);
        my $pool = $scope eq 'action_input' ? $self->{normalized} : \%pipelines;
        if ( exists( $pool->{$where} ) && $pool->{$where} ne $line ) {
            $self->_add( 'invalid_rules', $bat,
"$name and another normalizer change the same value in different ways"
            );
        }
        $pool->{$where} = $line;
    }
}

sub _elsewhere {
    my ( $self, $alias, $target ) = @_;
    my %taken;
    my $table = 'source';
    for my $step (@$target) {
        my $assocs = _obj( $self->{tables}{$table}{associations} ) // {};
        for my $name ( sort keys %$assocs ) {
            my $pl = $self->_place( $table, $name );
            next if $name eq $step || $taken{$pl};
            my %without = ( %taken, $pl => 1 );
            return 1
              if $name eq $alias
              || $self->_finds( $alias, $self->_leads_to( $table, $name ),
                \%without );
        }
        $taken{ $self->_place( $table, $step ) } = 1;
        $table = $self->_leads_to( $table, $step );
    }
    return 0;
}

sub _finds {
    my ( $self, $alias, $table, $taken ) = @_;
    my %seen;
    my @next = ($table);
    while (@next) {
        my $cur = shift @next;
        next if $seen{$cur}++;
        my $assocs = _obj( ( $self->{tables}{$cur} // {} )->{associations} )
          // {};
        for my $name ( keys %$assocs ) {
            next     if $taken->{ $self->_place( $cur, $name ) };
            return 1 if $name eq $alias;
            push @next, $self->_leads_to( $cur, $name );
        }
    }
    return 0;
}

sub _paths {
    my ($self)  = @_;
    my $source  = $self->{tables}{source};
    my $aliases = _obj( $self->{raw}{path_aliases} ) // {};
    for my $alias ( sort keys %$aliases ) {
        my $at   = "/path_aliases/$alias";
        my @path = split /\./, _text( $aliases->{$alias} );
        my $to   = $self->_reach( 'source', join( '.', @path ) );
        if ( $to eq '' || @path < 2 ) {
            $self->_add( 'join_path_not_found', $at,
                'an alias names a path of two associations or more' );
            next;
        }
        if (
               defined( ( _obj( $source->{columns} ) // {} )->{$alias} )
            || defined( ( _obj( $source->{associations} ) // {} )->{$alias} )
            || ( $alias ne $self->_schema($to)
                && defined( $self->{tables}{$alias} ) )
            || $self->_elsewhere( $alias, \@path )
          )
        {
            $self->_add( 'name_used_twice', $at,
                "$alias names a column, a schema or another association already"
            );
        }
    }
    my $hpaths = _list( $self->{raw}{hidden_paths} );
    for my $i ( 0 .. $#$hpaths ) {
        my $p  = $hpaths->[$i];
        my $at = "/hidden_paths/$i";
        if ( index( $p, '.' ) < 0 ) {
            $self->_add( 'invalid_hidden_path', $at,
                "$p is no path; write hidden in the column" );
        }
        elsif ( !$self->_resolve( 'source', $p ) ) {
            $self->_add( 'query_field_not_found', $at, "$p names no field" );
        }
        elsif ( $self->_written_by($p) ) {
            $self->_add( 'invalid_hidden_path', $at,
"callers write $p in the rows below; take the write away, or say write_only in the column"
            );
        }
    }
    $self->_selected( $self->{raw}{default_selected},
        '/default_selected', 'select' );
    $self->_selected( $self->{raw}{required_selected},
        '/required_selected', 'select' );
    $self->_selected( $self->{raw}{required_group_by},
        '/required_group_by', 'group' );
    my $rgb = _arr( $self->{raw}{required_group_by} ) // [];
    for my $i ( 0 .. $#$rgb ) {
        my $col = $self->_resolve( 'source', _text( $rgb->[$i] ) );
        if ( $col && _is_false( $col->{selectable} ) && !_unread($col) ) {
            $self->_add( 'field_not_selectable', "/required_group_by/$i",
                    "a group shows its value, and "
                  . _text( $rgb->[$i] )
                  . " is not selectable" );
        }
    }
    if ( my $page = _obj( $self->{raw}{pagination} ) ) {
        if (
            Selecto::Domain::V3::Values::less(
                $page->{max_limit}, $page->{default_limit}
            )
          )
        {
            $self->_add(
                'invalid_pagination',
                '/pagination/default_limit',
                'default_limit is more than max_limit'
            );
        }
    }
    $self->_ordered( $self->{raw}{required_order_by}, '/required_order_by' );
    my $rfs = _arr( $self->{raw}{required_filters} ) // [];
    for my $i ( 0 .. $#$rfs ) {
        $self->_filter( 'source', $rfs->[$i], "/required_filters/$i" );
        $self->_values( $rfs->[$i], "/required_filters/$i", {}, 1 );
    }
    my $filters = _obj( $self->{raw}{filters} ) // {};
    for my $id ( sort keys %$filters ) {
        my $entry = _obj( $filters->{$id} ) or next;
        my $at    = "/filters/$id";
        my $f     = _text( $entry->{field} );
        $self->_shown( $f, "$at/field", 'filter' );
        my $col     = $self->_resolve( 'source', $f ) // {};
        my $allowed = _list( $col->{comparators} );
        my %allow_s = map               { $_ => 1 } @$allowed;
        my $wider   = @$allowed && grep { !$allow_s{$_} }
          @{ _list( $entry->{comparators} ) };

        if ( $wider || _is_false( $col->{filterable} ) ) {
            $self->_add( 'filter_widens_column', $at,
                'the column allows less than this entry offers' );
        }
        $self->_suited( $entry->{comparators},
            Selecto::Domain::V3::Values::kind_of($col),
            $f, "$at/comparators" );
    }
    $self->_imports();
    if ( my $retarget = _obj( $self->{raw}{retarget} ) ) {
        my $targets = _obj( $retarget->{targets} ) // {};
        for my $path ( sort keys %$targets ) {
            my $at = "/retarget/targets/$path";
            my $to = $self->_reach( 'source', $path );
            if ( $to eq '' ) {
                $self->_add( 'join_path_not_found', $at,
                    "$path is no path of associations" );
                next;
            }
            if ( defined( $self->{tables}{$to}{values} ) ) {
                $self->_add( 'invalid_domain', $at,
                    "$path is a values relation and cannot be a retarget target"
                );
            }
            if ( $self->_closed( 'source', $path ) ) {
                $self->_add( 'hidden_field_used', $at,
                    "an association on the path $path is hidden" );
            }
            my $ds =
              _arr( ( _obj( $targets->{$path} ) // {} )->{default_selected} )
              // [];
            for my $i ( 0 .. $#$ds ) {
                my $dat = "$at/default_selected/$i";
                my $show =
                  sub { $self->_shows_on( $path, $_[0], $_[1], 'select' ) };
                if ( ref( $ds->[$i] ) eq 'ARRAY' ) {
                    $self->_call( $to, $ds->[$i], 'select', $dat, "$dat/2",
                        $show );
                }
                else {
                    $show->( _text( $ds->[$i] ), $dat );
                }
            }
        }
    }
    my $ratios = _obj( $self->{raw}{ratio_measures} ) // {};
    for my $id ( sort keys %$ratios ) {
        my $r = _obj( $ratios->{$id} ) or next;
        for my $part (qw(numerator denominator)) {
            my $field = _text( ( _obj( $r->{$part} ) // {} )->{field} );
            $self->_shown( $field, "/ratio_measures/$id/$part", 'aggregate' );
        }
    }
}

sub _selected {
    my ( $self, $entries, $at, $place ) = @_;
    my $arr = _arr($entries) or return;
    for my $i ( 0 .. $#$arr ) {
        my $eat = "$at/$i";
        if ( ref( $arr->[$i] ) eq 'ARRAY' ) {
            $self->_call( 'source', $arr->[$i], $place, $eat, "$eat/2",
                sub { $self->_shown( $_[0], $_[1], 'select' ) } );
        }
        else {
            $self->_shown( _text( $arr->[$i] ), $eat, $place );
        }
    }
}

sub _ordered {
    my ( $self, $entries, $at ) = @_;
    my $arr = _arr($entries) or return;
    for my $i ( 0 .. $#$arr ) {
        my $pair = _arr( $arr->[$i] ) or next;
        $self->_selected( [ $pair->[0] ], "$at/$i", 'order' );
    }
}

sub _call {
    my ( $self, $from, $call, $place, $at, $arguments, $show ) = @_;
    my $fname = _text( $call->[1] );
    my $fn    = _obj( ( _obj( $self->{raw}{functions} ) // {} )->{$fname} );
    if ( !$fn ) {
        $self->_add( 'function_not_found', $at,
            "$fname is not declared under functions" );
        return;
    }
    my $allowed = _list( $fn->{allowed_in} );
    if ( ( @$allowed && !grep { $_ eq $place } @$allowed )
        || _text( $fn->{kind} ) eq 'table' )
    {
        $self->_add( 'invalid_function_call', $at,
            "$fname may not stand in $place" );
    }
    my $given = _arr( $call->[2] ) // [];
    my @fits;
    for my $form ( @{ _forms($fn) } ) {
        my @wanted;
        for my $arg ( @{ _arr( ( _obj($form) // {} )->{args} ) // [] } ) {
            my $a   = _obj($arg) or next;
            my $src = _text( $a->{source} );
            if ( $src ne 'tenant' && $src ne '' ) {
                push @wanted, [ $src, _text( $a->{type} ) ];
            }
        }
        push @fits, \@wanted if @wanted == @$given;
    }
    if ( !@fits ) {
        $self->_add( 'invalid_function_call', $at,
            "$fname does not take " . scalar(@$given) . ' arguments' );
        return;
    }
    my @meant = grep { $self->_typed( $from, $_, $given ) } @fits;
    if ( @meant > 1 ) {
        $self->_add( 'invalid_function_call', $at,
"several forms of $fname fit these arguments, so nothing says which one is meant"
        );
        return;
    }
    my $chosen = @meant ? $meant[0] : $fits[0];
    for my $i ( 0 .. $#$chosen ) {
        my ( $src, $kind ) = @{ $chosen->[$i] };
        my $aat = "$arguments/$i";
        if ( $src eq 'selector' ) {
            $show->( _text( $given->[$i] ), $aat );
            my $col =
              _text( ( $self->_resolve( $from, _text( $given->[$i] ) ) // {} )
                ->{type} );
            if ( $col ne ''
                && !Selecto::Domain::V3::Values::taken_as( $col, $kind ) )
            {
                $self->_add( 'value_type_mismatch', $aat,
                        "$fname takes $kind here, and "
                      . _text( $given->[$i] )
                      . " is of type $col" );
            }
        }
        elsif ( defined( $given->[$i] )
            && !( ref( $given->[$i] ) eq 'ARRAY' && $kind eq 'array' ) )
        {
            my ( undef, $wrong ) =
              Selecto::Domain::V3::Values::written( $kind, $given->[$i] );
            if ( $wrong ne '' ) {
                $self->_add( 'value_form', $aat,
                    "invalid argument of type $kind: $wrong" );
            }
        }
    }
}

sub _typed {
    my ( $self, $from, $wanted, $given ) = @_;
    for my $i ( 0 .. $#$wanted ) {
        my ( $src, $kind ) = @{ $wanted->[$i] };
        if ( $src eq 'selector' ) {
            my $col =
              _text( ( $self->_resolve( $from, _text( $given->[$i] ) ) // {} )
                ->{type} );
            return 0
              if $col eq ''
              || !Selecto::Domain::V3::Values::taken_as( $col, $kind );
        }
        elsif ( defined( $given->[$i] )
            && !( ref( $given->[$i] ) eq 'ARRAY' && $kind eq 'array' ) )
        {
            my ( undef, $wrong ) =
              Selecto::Domain::V3::Values::written( $kind, $given->[$i] );
            return 0 if $wrong ne '';
        }
    }
    return 1;
}

sub _selectors {
    my ( $self, $call ) = @_;
    my @found;
    return \@found unless ref($call) eq 'ARRAY' && @$call == 3;
    my $fn = _obj(
        ( _obj( $self->{raw}{functions} ) // {} )->{ _text( $call->[1] ) } );
    my $args = _arr( $call->[2] ) // [];
    for my $form ( @{ _forms($fn) } ) {
        my $i = 0;
        for my $arg ( @{ _arr( ( _obj($form) // {} )->{args} ) // [] } ) {
            my $a   = _obj($arg) or next;
            my $src = $a->{source};
            if ( _text($src) eq 'selector' ) {
                push @found, _text( $args->[$i] ) if $i < @$args;
            }
            if ( defined($src) && _text($src) ne 'tenant' && _text($src) ne '' )
            {
                $i++;
            }
        }
    }
    return \@found;
}

sub _forms {
    my ($fn) = @_;
    return [] unless ref($fn) eq 'HASH';
    my $overloads = _arr( $fn->{overloads} );
    return ( $overloads && @$overloads ) ? $overloads : [$fn];
}

sub _filter {
    my ( $self, $id, $filter, $at ) = @_;
    my $field_cb = sub {
        my ($path) = @_;
        if ( !$self->_resolve( $id, $path ) ) {
            $self->_add( 'query_field_not_found', $at,
                "$path is no field of this domain" );
        }
    };
    $self->_fits( $id, '', $filter, $at );
    _walk_filter( $filter, $field_cb, _fields_only($field_cb),
        sub { $self->_exists( $id, $_[0], $_[1], $at ) } );
}

sub _probes {
    my ( $self, $way, $filter, $at ) = @_;
    my $entries = _arr($filter);
    return unless $entries && @$entries >= 2;
    my $op = _text( $entries->[0] );
    if ( $op eq 'and' || $op eq 'or' ) {
        for my $child ( @{ _arr( $entries->[1] ) // [] } ) {
            $self->_probes( $way, $child, $at );
        }
        return;
    }
    if ( $op eq 'not' ) {
        $self->_probes( $way, $entries->[1], $at );
        return;
    }
    if ( $op eq 'exists' ) {
        if ( @$entries == 3 ) {
            my $nw =
              $way ne ''
              ? "$way." . _text( $entries->[1] )
              : _text( $entries->[1] );
            $self->_probes( $nw, $entries->[2], $at );
        }
        return;
    }
    my $secret   = $self->_closed( 'source', $way );
    my $asked    = 0;
    my $id       = $self->_end( 'source', $way );
    my $field_cb = sub {
        my ($path) = @_;
        my $col = $self->_resolve( $id, $path );
        $secret ||=
             _unread($col)
          || $self->_closed( $id, _way_to($path) )
          || $self->_hidden_path( $way, $path );
    };
    _walk_filter(
        $filter,
        $field_cb,
        sub {
            my ( $kind, $name ) = @_;
            $asked = 1 if $kind eq 'param';
            $field_cb->($name) if $kind eq 'field';
        },
        sub { }
    );
    if ( $secret && $asked ) {
        $self->_add( 'hidden_field_used', $at,
'a caller could find out a hidden field by trying values of the parameter'
        );
    }
}

sub _fixed_filter {
    my ( $self, $id, $filter, $at ) = @_;
    $self->_filter( $id, $filter, $at );
    $self->_values( $filter, $at, {}, 0 );
}

sub _exists {
    my ( $self, $id, $path, $inner, $at ) = @_;
    my $to = $self->_reach( $id, $path );
    if ( $to eq '' ) {
        $self->_add( 'join_path_not_found', $at,
            "$path is no path of associations" );
    }
    elsif ( defined $inner ) {
        $self->_filter( $to, $inner, $at );
    }
}

sub _values {
    my ( $self, $filter, $at, $parameters, $context ) = @_;
    _walk_filter(
        $filter,
        sub { },
        sub {
            my ( $kind, $name ) = @_;
            if ( $kind eq 'param' && !defined( $parameters->{$name} ) ) {
                $self->_add( 'unknown_parameter', $at,
                    "$name is no parameter here" );
            }
            if ( $kind eq 'context' && !$context ) {
                $self->_add( 'context_not_allowed', $at,
'only required_filters, the where of an association and the if of an action take a value of the host'
                );
            }
        },
        sub {
            my ( undef, $inner ) = @_;
            $self->_values( $inner, $at, $parameters, $context )
              if defined $inner;
        }
    );
}

# ---- Writes and actions ----

sub _sought {
    my ( $self, $id, $names, $at ) = @_;
    my $cols = _obj( ( $self->{tables}{$id} // {} )->{columns} ) // {};
    for my $i ( 0 .. $#$names ) {
        my $name = $names->[$i];
        if ( _is_true( ( _obj( $cols->{$name} ) // {} )->{write_only} ) ) {
            $self->_add( 'hidden_field_used', "$at/$i",
                "a caller could find a row by the value of $name" );
        }
    }
}

sub _offers {
    my ( $self, $form, $at ) = @_;
    return unless ref($form) eq 'HASH';
    my $ask = sub {
        my ( $field, $fat, $condition ) = @_;
        my $name = _text($field);
        return if $name eq '';
        my $col = $self->_resolve( 'source', $name );
        if ( $col && _is_true( $col->{write_only} ) ) {
            $self->_add( 'hidden_field_used', $fat,
                "$name is only written, so no page shows it" );
        }
        elsif ( $condition && $col && Selecto::Domain::V3::Values::kind_of($col) ne 'boolean' ) {
            $self->_add( 'invalid_domain', $fat, 'offer_if must name a boolean field' );
        }
    };
    $ask->( $form->{offer_if}, "$at/offer_if", 1 );
    $ask->( $form->{target_field}, "$at/target_field" );
    my $details = _arr( $form->{row_details} ) // [];
    for my $i ( 0 .. $#$details ) {
        $ask->(
            ( _obj( $details->[$i] ) // {} )->{field},
            "$at/row_details/$i/field"
        );
    }
}

sub _returned {
    my ( $self, $fields, $at ) = @_;
    return if _text($fields) eq 'all';
    my $list = _list($fields);
    my $cols = _obj( ( $self->{tables}{source} // {} )->{columns} ) // {};
    for my $i ( 0 .. $#$list ) {
        my $f = $list->[$i];
        if ( !defined $cols->{$f} ) {
            $self->_add( 'write_field_not_found', "$at/$i",
                "the starting table has no column $f" );
        }
        else {
            $self->_shown( $f, "$at/$i", 'select' );
        }
    }
}

sub _writes {
    my ($self) = @_;
    my $writes = _obj( $self->{raw}{writes} ) // {};
    my $own    = sub {
        my ( $names, $at ) = @_;
        for my $name (@$names) {
            if ( !$self->_stored( 'source', $name ) ) {
                $self->_add( 'write_field_not_found', $at,
                    "the starting table has no stored column $name" );
            }
        }
    };
    for my $op (qw(insert update delete upsert)) {
        my $settings = _obj( $writes->{$op} ) or next;
        my $at       = "/writes/$op";
        $self->_returned( $settings->{returning}, "$at/returning" )
          if defined $settings->{returning};
        my $cts = _arr( $settings->{conflict_targets} ) // [];
        for my $i ( 0 .. $#$cts ) {
            my $ct_list = _list( $cts->[$i] );
            $own->( $ct_list, "$at/conflict_targets/$i" );
            $self->_sought( 'source', $ct_list, "$at/conflict_targets/$i" );
        }
        if ( my $card = _arr( $settings->{expected_cardinality} ) ) {
            if ( @$card == 3
                && Selecto::Domain::V3::Values::less( $card->[2], $card->[1] ) )
            {
                $self->_add(
                    'invalid_expected_cardinality',
                    "$at/expected_cardinality",
                    'the second number is less than the first'
                );
            }
        }
    }
    my $upd = _obj( $writes->{update} );
    $self->_may_leave( $upd->{may_leave}, '/writes/update/may_leave', undef )
      if $upd && defined( $upd->{may_leave} );
}

sub _may_leave {
    my ( $self, $fields, $at, $by ) = @_;
    my %limited;
    my $lim = sub { $limited{ $_[0] } = 1 };
    for my $f ( @{ _arr( $self->{raw}{required_filters} ) // [] } ) {
        _walk_filter( $f, $lim, _fields_only($lim), sub { } );
    }
    my $list = _list($fields);
    for my $i ( 0 .. $#$list ) {
        if ( !$limited{ $list->[$i] } ) {
            $self->_add( 'may_leave_not_limited', "$at/$i",
                "no required filter names $list->[$i] outside an exists" );
        }
        elsif ( defined($by) && !$self->_sets( $by, 'source', $list->[$i] ) ) {
            $self->_add( 'may_leave_not_limited', "$at/$i",
                "the action sets nothing that changes $list->[$i]" );
        }
    }
}

sub _apart {
    my ($filters) = @_;
    my @found;
    for my $filter ( @{ _arr($filters) // [] } ) {
        my $parts = _arr($filter);
        if ( $parts && @$parts == 2 && _text( $parts->[0] ) eq 'and' ) {
            push @found, @{ _apart( $parts->[1] ) };
        }
        else {
            push @found, $filter;
        }
    }
    return \@found;
}

sub _given_by {
    my ( $self, $action ) = @_;
    my %by;
    my $cols = _obj( ( $self->{tables}{source} // {} )->{columns} ) // {};
    for my $name ( sort keys %$cols ) {
        my $hw = _host_writes( _obj( $cols->{$name} ) // {} );
        push @{ $by{source} }, $name if grep { $_ eq 'update' } @$hw;
    }
    if ( ref($action) eq 'HASH' ) {
        for my $one ( $action, @{ _arr( $action->{cases} ) // [] } ) {
            next unless ref($one) eq 'HASH';
            my $upd = _obj( $one->{update} ) // {};
            push @{ $by{source} }, sort keys %$upd;
            my $patches = _obj( $one->{collection_patches} ) // {};
            for my $patch ( values %$patches ) {
                next unless ref($patch) eq 'HASH';
                my $to =
                  $self->_leads_to( 'source', _text( $patch->{target} ) );
                $by{$to} = ['*'] if $to ne '';
            }
        }
    }
    return \%by;
}

sub _sets {
    my ( $self, $by, $id, $path ) = @_;
    return $self->_changes( $by, $id, $path, $id eq 'source' ? 1 : 0, {} );
}

sub _changes {
    my ( $self, $by, $id, $path, $own, $asked ) = @_;
    my $seen = "$id $path $own";
    return 0 if $asked->{$seen}++;

    my $gives = sub {
        my ( $tid, $col ) = @_;
        if ( $tid eq 'source' ) {
            return ( $own && grep { $_ eq $col } @{ $by->{source} // [] } )
              ? 1
              : 0;
        }
        my $target_tbl =
          _text( ( $self->{tables}{$tid} // {} )->{source_table} );
        for my $below ( keys %$by ) {
            next if $below eq 'source';
            my $bcols = $by->{$below};
            next unless ref($bcols) eq 'ARRAY' && @$bcols;
            if (
                _same_table(
                    _text( ( $self->{tables}{$below} // {} )->{source_table} ),
                    $target_tbl
                )
                && ( $bcols->[0] eq '*' || grep { $_ eq $col } @$bcols )
              )
            {
                return 1;
            }
        }
        return 0;
    };

    if ( index( $path, '.' ) >= 0 ) {
        my ( $step, $rest ) = split /\./, $path, 2;
        my $a =
          _obj( ( _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {} )
            ->{$step} ) // {};
        my $to    = $self->_leads_to( $id, $step );
        my $found = 0;
        my $key   = sub {
            my ( $from, $f_own, $on, $kto ) = @_;
            my $on_h = _obj($on) // {};
            for my $here ( keys %$on_h ) {
                $found ||= $self->_changes( $by, $from, $here, $f_own, $asked )
                  if $from ne '';
                $found ||= $self->_changes( $by, $kto, _text( $on_h->{$here} ),
                    0, $asked );
            }
        };
        my $limit = sub {
            my ( $lto, $where ) = @_;
            for my $filter ( @{ _arr($where) // [] } ) {
                for my $field ( @{ _fields_of($filter) } ) {
                    $found ||= $self->_changes( $by, $lto, $field, 0, $asked );
                }
                _walk_filter(
                    $filter,
                    sub { },
                    sub {
                        my ( $kind, $name ) = @_;
                        $found ||=
                          $self->_changes( $by, $id, $name, $own, $asked )
                          if $kind eq 'this';
                    },
                    sub { }
                );
            }
        };
        $key->( $id, $own, $a->{on}, $to );
        if ( my $th = _obj( $a->{through} ) ) {
            my $between = _text( $th->{schema} );
            $key->( $id,      $own, $th->{from}, $between );
            $key->( $between, 0,    $th->{to},   $to );
            $limit->( $between, $th->{where} );
        }
        $limit->( $to, $a->{where} );
        return ( $found || $self->_changes( $by, $to, $rest, 0, $asked ) )
          ? 1
          : 0;
    }

    my $computed = _obj(
        (
            _obj(
                ( _obj( ( $self->{tables}{$id} // {} )->{columns} ) // {} )
                ->{$path}
            ) // {}
        )->{computed}
    );
    if ( !$computed ) {
        return ( $path ne '' && $gives->( $id, $path ) ) ? 1 : 0;
    }
    my $found = 0;
    my $reads =
      sub { $found ||= $self->_changes( $by, $id, $_[0], $own, $asked ) };
    if ( _text( $computed->{kind} ) eq 'association_aggregate' ) {
        my $behind = _text( $computed->{association} ) . '.';
        $reads->( $behind . _text( $computed->{field} ) );
        for my $filter ( @{ _arr( $computed->{where} ) // [] } ) {
            for my $field ( @{ _fields_of($filter) } ) {
                $reads->( $behind . $field );
            }
        }
        return $found ? 1 : 0;
    }
    _walk_computed(
        $computed,
        $reads,
        sub {
            my ( $epath, $inner ) = @_;
            for my $field (
                @{
                    _fields_of(
                        [
                            'exists', $epath,
                            ( defined($inner) ? ($inner) : () )
                        ]
                    )
                }
              )
            {
                $reads->($field);
            }
        }
    );
    return $found ? 1 : 0;
}

sub _fields_of {
    my ($filter) = @_;
    my @fields;
    my $add = sub { push @fields, $_[0] };
    _walk_filter(
        $filter, $add,
        _fields_only($add),
        sub {
            my ( $path, $inner ) = @_;
            if ( !defined $inner ) {
                $add->("$path.");
                return;
            }
            for my $field ( @{ _fields_of($inner) } ) {
                $add->("$path.$field");
            }
        }
    );
    return \@fields;
}

sub _lifted {
    my ( $self, $filter, $leaves, $by ) = @_;
    my %leave_set = map { $_ => 1 } @{ $leaves // [] };
    my $named     = 0;
    my $name_cb   = sub {
        my ($field) = @_;
        $named ||=
          ( $leave_set{$field} && $self->_sets( $by, 'source', $field ) )
          ? 1
          : 0;
    };
    _walk_filter( $filter, $name_cb, _fields_only($name_cb), sub { } );
    return 0 unless $named;
    for my $field ( @{ _fields_of($filter) } ) {
        return 0
          if !$leave_set{$field} && $self->_sets( $by, 'source', $field );
    }
    return 1;
}

sub _done {
    my ($one) = @_;
    return [] unless ref($one) eq 'HASH';
    return [ grep { defined $one->{$_} }
          qw(insert update upsert delete host events) ];
}

sub _part {
    my ( $c, $key ) = @_;
    if ( $c->{one} && defined $c->{one}{$key} ) {
        return ( $c->{one}{$key}, "$c->{place}/$key" );
    }
    return ( $c->{action}{$key}, "$c->{at}/$key" );
}

sub _actions {
    my ($self) = @_;
    my $actions = _obj( $self->{raw}{actions} ) // {};
    for my $id ( sort keys %$actions ) {
        my $action = _obj( $actions->{$id} ) or next;
        my $at     = '/actions/' . _escape($id);
        my $cases  = _arr( $action->{cases} ) // [];
        my @commands;
        if ( !@$cases ) {
            push @commands,
              {
                action => $action,
                one    => undef,
                at     => $at,
                place  => $at,
                inputs => _obj( $action->{inputs} ) // {},
              };
        }
        else {
            for my $i ( 0 .. $#$cases ) {
                my $one  = _obj( $cases->[$i] ) // {};
                my %inps = (
                    %{ _obj( $action->{inputs} ) // {} },
                    %{ _obj( $one->{inputs} )    // {} },
                );
                push @commands,
                  {
                    action => $action,
                    one    => $one,
                    at     => $at,
                    place  => "$at/cases/$i",
                    inputs => \%inps,
                  };
            }
        }

        my ( $word, $clear ) = ( '', 1 );
        for my $c (@commands) {
            my $base = _done($action);
            my $own  = _done( $c->{one} );
            my @all  = ( @$base, @$own );
            $clear = $clear && @$base < 2 && @$own < 2 && @all > 0;
            if ($clear) {
                $clear =
                     $all[0] eq $all[-1]
                  && ( @all == 1   || $SETTING{ $all[0] } )
                  && ( $word eq '' || $word eq $all[0] );
                $word = $all[0];
                $c->{word} = $word;
            }
        }
        if ( !$clear ) {
            $self->_add( 'action_write_unclear', $at,
'an action does exactly one of insert, update, upsert, delete, host and events, and its cases do the same one'
            );
            next;
        }

        my %goes;
        my $existing =
          ( $word eq 'update' || $word eq 'delete' || $word eq 'host' ) ? 1 : 0;
        for my $c (@commands) {
            my $own       = $self->_command($c);
            my $operation = $word;
            if ( $word eq 'host' ) {
                my ($host) = _part( $c, 'host' );
                $operation = _text( ( _obj($host) // {} )->{counts_as} );
            }
            elsif ( $word eq 'events' ) {
                $operation = '';
            }
            $self->_input_rules( $id, _obj( $action->{inputs} ),
                $c->{inputs}, $own, $operation, "$at/inputs" );
            $self->_input_rules( $id, _obj( ( $c->{one} // {} )->{inputs} ),
                $c->{inputs}, $own, $operation, "$c->{place}/inputs" );
            for my $name ( keys %$own ) {
                if (
                    !defined(
                        ( _obj( ( $c->{one} // {} )->{inputs} ) // {} )->{$name}
                    )
                  )
                {
                    push @{ $goes{$name} }, @{ $own->{$name} };
                }
            }
            my $case_inps = _obj( ( $c->{one} // {} )->{inputs} ) // {};
            for my $name ( sort keys %$case_inps ) {
                my $iat = "$c->{place}/inputs/" . _escape($name);
                $self->_input_type( _obj( $c->{inputs}{$name} ),
                    $own->{$name} // [], $iat );
                $self->_input_reference( _obj( $c->{inputs}{$name} ),
                    $own->{$name} // [], $iat );
            }
            my ($host) = _part( $c, 'host' );
            if ( defined $host ) {
                my $counts = _text( ( _obj($host) // {} )->{counts_as} );
                $existing =
                  $existing && ( $counts eq 'update' || $counts eq 'delete' );
            }
        }
        my $a_inps = _obj( $action->{inputs} ) // {};
        for my $name ( sort keys %$a_inps ) {
            my $iat = "$at/inputs/" . _escape($name);
            $self->_input_type( _obj( $a_inps->{$name} ),
                $goes{$name} // [], $iat );
            $self->_input_reference( _obj( $a_inps->{$name} ),
                $goes{$name} // [], $iat );
        }
        $self->_offers( _obj( $action->{form} ), "$at/form" );
        if ( defined( $action->{groups} )
            && ( $word ne 'host' || !defined( $action->{targets} ) ) )
        {
            $self->_add( 'invalid_action_groups', "$at/groups",
'only a command of the host takes groups, and it needs targets to divide'
            );
        }
        my $g_inps = _obj( ( _obj( $action->{groups} ) // {} )->{inputs} );
        if ($g_inps) {
            my %all = ( %{ $commands[0]{inputs} // {} }, %$g_inps );
            my ($host) = _part( $commands[0], 'host' );
            $self->_input_rules( '', $g_inps, \%all, \%goes,
                _text( ( _obj($host) // {} )->{counts_as} ),
                "$at/groups/inputs" );
        }
        for my $name ( sort keys %{ $g_inps // {} } ) {
            $self->_input_reference( _obj( $g_inps->{$name} ),
                [], "$at/groups/inputs/" . _escape($name) );
        }
        my $ifs = _arr( $action->{if} ) // [];
        for my $i ( 0 .. $#$ifs ) {
            $self->_condition( $ifs->[$i], "$at/if/$i" );
        }
        if ( @$ifs && !$existing ) {
            $self->_add( 'action_preconditions_unsupported_operation', "$at/if",
'if asks about a row that exists, so the action updates or deletes'
            );
        }
        if ( defined( $action->{may_leave} ) && $word ne 'update' ) {
            $self->_add( 'may_leave_not_limited', "$at/may_leave",
                'only an update takes a row out of a required filter' );
        }
        elsif ( defined $action->{may_leave} ) {
            $self->_may_leave( $action->{may_leave}, "$at/may_leave",
                $self->_given_by($action) );
        }
        if ( my $targets = _obj( $action->{targets} ) ) {
            if (
                defined( $targets->{min} )
                && Selecto::Domain::V3::Values::less(
                    $targets->{max}, $targets->{min}
                )
              )
            {
                $self->_add( 'invalid_action_targets', "$at/targets",
                    'max is less than min' );
            }
        }
        if ( defined( $action->{targets} )
            && ( $word eq 'insert' || $word eq 'upsert' ) )
        {
            $self->_add( 'invalid_action_targets', "$at/targets",
                'an insert or upsert starts from no row' );
        }
        my $shows = _list( ( _obj( $action->{confirmation} ) // {} )->{show} );
        for my $i ( 0 .. $#$shows ) {
            my $f = $shows->[$i];
            my $col =
              _obj( ( _obj( $self->{tables}{source}{columns} ) // {} )->{$f} );
            if ( !$col || _unread($col) || _is_false( $col->{selectable} ) ) {
                $self->_add(
                    'invalid_action_confirmation',
                    "$at/confirmation/show/$i",
                    "$f is no field of the starting table that the domain shows"
                );
            }
        }
    }
}

sub _input_type {
    my ( $self, $input, $columns, $at ) = @_;
    return unless ref($input) eq 'HASH';
    return if defined $input->{type};
    my @cols = @$columns;
    if (@cols) {
        my $first_t = $self->_column_type( 'source', $cols[0] );
        for my $c (@cols) {
            if ( $self->_column_type( 'source', $c ) ne $first_t ) {
                @cols = ();
                last;
            }
        }
    }
    if ( !@cols ) {
        $self->_add( 'action_input_type_undeclared', $at,
'the input goes to no column, or to columns of different types, so it says its type'
        );
    }
}

sub _command {
    my ( $self, $c ) = @_;
    $self->_check_inputs( _obj( ( $c->{one} // {} )->{when} ),
        $c->{inputs}, "$c->{place}/when" );
    my ($host) = _part( $c, 'host' );
    if (
        _text( $self->{raw}{tenants} ) eq 'all'
        && ( $c->{word} ne 'host'
            || defined( ( _obj($host) // {} )->{counts_as} ) )
      )
    {
        $self->_add( 'tenants_all_writes', $c->{place},
"a domain over all tenants is only read; write through the tenant's own domain"
        );
    }
    my ( $ret, $ret_at ) = _part( $c, 'returning' );
    $self->_returned( $ret, $ret_at ) if defined $ret;

    my ( $ct, $ct_at ) = _part( $c, 'conflict_target' );
    if ( ( defined($ct) ? 1 : 0 ) != ( $c->{word} eq 'upsert' ? 1 : 0 ) ) {
        $self->_add( 'conflict_target_not_declared', $c->{place},
'an upsert says by which columns it recognises an existing row, and nothing else has a conflict_target'
        );
    }
    my $ct_list = _list($ct);
    for my $i ( 0 .. $#$ct_list ) {
        if ( !$self->_stored( 'source', $ct_list->[$i] ) ) {
            $self->_add( 'write_field_not_found', "$ct_at/$i",
                "the starting table has no stored column $ct_list->[$i]" );
        }
    }
    my ( $patches, $p_at ) = _part( $c, 'collection_patches' );
    if ( defined($patches) && !$SETTING{ $c->{word} } ) {
        $self->_add( 'action_write_unclear', $c->{place},
            'the rows below are written with an insert, update or upsert' );
    }
    my $p_obj = _obj($patches) // {};
    for my $name ( sort keys %$p_obj ) {
        my $patch = _obj( $p_obj->{$name} ) or next;
        my $pat   = "$p_at/" . _escape($name);
        my $tgt   = _text( $patch->{target} );
        my $assoc = _obj(
            ( _obj( $self->{tables}{source}{associations} ) // {} )->{$tgt} );
        if ( !$assoc || !defined( $assoc->{write} ) ) {
            $self->_add( 'association_not_writable', "$pat/target",
                "$tgt is no association that may be written" );
        }
        elsif ( !defined( $assoc->{left_out} ) && $c->{word} ne 'insert' ) {
            $self->_add( 'left_out_undeclared', "$pat/target",
"the list may leave out rows below, and left_out of $tgt does not say what happens to them"
            );
        }
        my $from_inp = _text( $patch->{from_input} );
        $self->_check_inputs( { $from_inp => 1 },
            $c->{inputs}, "$pat/from_input" );
        my $place =
          defined(
            ( _obj( ( $c->{one} // {} )->{inputs} ) // {} )->{$from_inp} )
          ? $c->{place}
          : $c->{at};
        my $changes = ( $c->{word} ne 'insert' && grep { $_ eq 'update' }
              @{ _list( ( $assoc // {} )->{write} ) } ) ? 1 : 0;
        my $item = _obj( ( _obj( $c->{inputs}{$from_inp} ) // {} )->{item} );
        $self->_entries( $self->_leads_to( 'source', $tgt ),
            $item, $changes, "$place/inputs/" . _escape($from_inp) . '/item' );
    }
    if ( $c->{word} eq 'host' ) {
        my ($host_part) = _part( $c, 'host' );
        my $counts = _text( ( _obj($host_part) // {} )->{counts_as} );
        if ( $counts eq 'insert' || $counts eq 'upsert' ) {
            if ( defined $c->{action}{targets} ) {
                $self->_add( 'invalid_action_targets', "$c->{at}/targets",
'the command makes rows and says which, so the action has no targets'
                );
            }
        }
        elsif ( $counts eq 'update' || $counts eq 'delete' ) {
            if ( !defined $c->{action}{targets} ) {
                $self->_add( 'invalid_action_targets', $c->{at},
'the command writes rows that are there, so the action has targets'
                );
            }
        }
    }
    if ( $c->{word} eq 'events' ) {
        my ( $ev, $ev_at ) = _part( $c, 'events' );
        my $ev_obj = _obj($ev) // {};
        for my $event ( @{ _list( $ev_obj->{possible_events} ) } ) {
            if ( !defined( ( _obj( $self->{raw}{events} ) // {} )->{$event} ) )
            {
                $self->_add(
                    'event_not_found',
                    "$ev_at/possible_events",
                    "$event is not declared under events"
                );
            }
        }
        my $sname = _text( $ev_obj->{stream_id} );
        if ( $sname ne '' ) {
            my $byte_len = length( Encode::encode_utf8($sname) );
            if ( $byte_len > 500 ) {
                $self->_add( 'value_form', "$ev_at/stream_id",
"a stream has a name of at most 500 bytes, and this one has $byte_len"
                );
            }
        }
        if ( my $stream = _arr( $ev_obj->{stream_id} ) ) {
            if ( _text( $stream->[0] ) eq 'input' ) {
                $self->_check_inputs( { _text( $stream->[1] ) => 1 },
                    $c->{inputs}, "$ev_at/stream_id" );
            }
            elsif ( _text( $stream->[0] ) eq 'target'
                && !defined( $c->{action}{targets} ) )
            {
                $self->_add( 'invalid_action_targets', $c->{at},
                    'the stream is that of a row, so the action has targets' );
            }
            elsif (
                _text( $stream->[0] ) eq 'target'
                && Selecto::Domain::V3::Values::less(
                    1, ( _obj( $c->{action}{targets} ) // {} )->{max}
                )
              )
            {
                $self->_add(
                    'invalid_action_targets',
                    "$c->{at}/targets",
                    'the stream is that of one row, so max of targets is 1'
                );
            }
        }
    }
    return {} unless $SETTING{ $c->{word} };

    my ( %goes, %set, %places );
    my $base_set = _obj( $c->{action}{ $c->{word} } ) // {};
    for my $name ( keys %$base_set ) {
        $set{$name}    = $base_set->{$name};
        $places{$name} = "$c->{at}/$c->{word}/" . _escape($name);
    }
    my $case_set = _obj( ( $c->{one} // {} )->{ $c->{word} } ) // {};
    for my $name ( sort keys %$case_set ) {
        my $sat = "$c->{place}/$c->{word}/" . _escape($name);
        if ( exists $set{$name} ) {
            $self->_add( 'action_write_unclear', $sat,
                "the action sets $name already, and a case only adds" );
        }
        $set{$name}    = $case_set->{$name};
        $places{$name} = $sat;
    }
    if ( !keys(%set) && $c->{word} ne 'insert' && !defined($patches) ) {
        $self->_add( 'action_write_unclear', $c->{place}, 'it sets nothing' );
    }

    my $columns = _obj( $self->{tables}{source}{columns} ) // {};
    my %scopes  = map { _text($_) => 1 } values %{ $self->_scopes('source') };
    my %pk = map { $_ => 1 } @{ _list( $self->{tables}{source}{primary_key} ) };
    my ( %fixed, %empties );

    for my $name ( sort keys %set ) {
        my $sat = $places{$name};
        my $val = $set{$name};
        if ( !$self->_stored( 'source', $name ) ) {
            $self->_add( 'write_field_not_found', $sat,
                "the starting table has no stored column $name" );
            next;
        }
        if ( $scopes{$name} ) {
            $self->_add( 'scope_column_written', $sat,
                "Selecto writes $name itself: it says whose the row is" );
        }
        elsif ( $c->{word} eq 'update' && $pk{$name} ) {
            $self->_add( 'primary_key_written', $sat,
                'a primary key never changes' );
        }
        elsif (
            $c->{word} eq 'update'
            && (   $self->_owner_key( 'source', $name )
                || $self->_owner_key_elsewhere( 'source', $name ) )
          )
        {
            $self->_add( 'scope_column_written', $sat,
                "$name shows which row owns this one, and never changes" );
        }
        if ( ref($val) ne 'ARRAY' ) {
            $fixed{$name} = $val;
            next;
        }
        my $tag = _text( $val->[0] );
        if ( $tag eq 'null' ) {
            $empties{$name} = 1;
            if ( _is_true( ( _obj( $columns->{$name} ) // {} )->{required} ) ) {
                $self->_add( 'required_never_filled', $sat,
                    "$name is required, and the action empties it" );
            }
        }
        elsif ( $tag eq 'input' ) {
            my $inp = _text( $val->[1] );
            $self->_check_inputs( { $inp => 1 }, $c->{inputs}, $sat );
            push @{ $goes{$inp} }, $name;
            my $when = _obj( ( $c->{one} // {} )->{when} );
            if ( $when && defined( $when->{$inp} ) ) {
                $fixed{$name} = $when->{$inp};
            }
        }
    }

    for my $name ( sort keys %$columns ) {
        my $col = _obj( $columns->{$name} ) or next;
        if (   $c->{word} ne 'update'
            && _is_true( $col->{required} )
            && !exists( $set{$name} )
            && !defined( $col->{default} )
            && !$scopes{$name}
            && !grep { $_ eq 'insert' } @{ _host_writes($col) } )
        {
            $self->_add( 'required_never_filled', $c->{place},
                "$name is required, and the action inserts a row without it" );
        }
        if (   $c->{word} eq 'update'
            && defined( $col->{transitions} )
            && exists( $fixed{$name} ) )
        {
            $self->_transition( $c, $name, _obj( $col->{transitions} ) // {},
                $fixed{$name} );
        }
    }

    my %leaves = map { $_ => 1 } @{ _list( $c->{action}{may_leave} ) };
    for my $filter ( @{ _apart( $self->{raw}{required_filters} ) } ) {
        my $parts = _arr($filter);
        next unless $parts && @$parts >= 2 && _is_text( $parts->[1] );
        my $name = _text( $parts->[1] );
        next unless exists( $fixed{$name} ) || $empties{$name};
        my $val = $empties{$name} ? undef : $fixed{$name};
        if ( _excludes( $self->_column_type( 'source', $name ), $parts, $val )
            && ( $c->{word} ne 'update' || !$leaves{$name} ) )
        {
            $self->_add( 'action_leaves_filter', $places{$name},
"a required filter excludes this value of $name, and may_leave does not name it"
            );
        }
    }
    return \%goes;
}

sub _entries {
    my ( $self, $id, $item, $changes, $at ) = @_;
    return unless defined($id) && $id ne '' && ref($item) eq 'HASH';
    my $assocs = _obj( ( $self->{tables}{$id} // {} )->{associations} ) // {};
    my $cols   = _obj( ( $self->{tables}{$id} // {} )->{columns} )      // {};
    for my $name ( sort keys %$item ) {
        my $below = _obj( $assocs->{$name} );
        my $field = _obj( $item->{$name} ) // {};
        my $fat   = "$at/" . _escape($name);
        if ( !$below ) {
            my $col = _obj( $cols->{$name} );
            if ( !defined( $field->{type} ) && defined( $field->{refers_to} ) )
            {
                $self->_names( Selecto::Domain::V3::Values::kind_of($col),
                    $field->{refers_to}, "$fat/refers_to" );
            }
            next;
        }
        if ( !defined $below->{write} ) {
            $self->_add( 'association_not_writable', $fat,
                "$name is no association that may be written" );
            next;
        }
        if ( _text( $field->{type} ) ne 'collection' ) {
            $self->_add( 'action_input_type_undeclared',
                $fat,
                "$name holds rows below the entry, so it is a collection" );
            next;
        }
        if ( $changes && !defined( $below->{left_out} ) ) {
            $self->_add( 'left_out_undeclared', $fat,
"the list may leave out rows below, and left_out of $name does not say what happens to them"
            );
        }
        my $sub_changes =
          ( $changes && grep { $_ eq 'update' } @{ _list( $below->{write} ) } )
          ? 1
          : 0;
        $self->_entries(
            $self->_leads_to( $id, $name ),
            _obj( $field->{item} ),
            $sub_changes, "$fat/item"
        );
    }
}

sub _excludes {
    my ( $kind, $filter, $value ) = @_;
    my $same =
      sub { Selecto::Domain::V3::Values::alike( $kind, $value, $_[0] ) };
    my $op = _text( $filter->[0] );
    return defined($value)  ? 1 : 0 if $op eq 'is_null';
    return !defined($value) ? 1 : 0 if $op eq 'not_null';
    if ( $op eq 'eq' || $op eq 'in' ) {
        my ( $states, $known ) = _allows($filter);
        return 1 if !defined($value);
        return ( $known && !grep { $same->($_) } @$states ) ? 1 : 0;
    }
    if ( $op eq 'ne' || $op eq 'not_in' ) {
        my $is_list = ref( $filter->[2] ) eq 'ARRAY';
        my $states;
        if ( $op eq 'ne' && !$is_list ) {
            $states = [ $filter->[2] ];
        }
        elsif ($is_list) {
            $states = $filter->[2];
        }
        if (
            ( $op eq 'ne' && $is_list )
            || (
                   $states
                && @$states == 2
                && (   _text( $states->[0] ) eq 'context'
                    || _text( $states->[0] ) eq 'param' )
            )
          )
        {
            $states = [];
        }
        return ( !defined($value)
              || ( $states && grep { $same->($_) } @$states ) ) ? 1 : 0;
    }
    return !defined($value) ? 1 : 0;
}

sub _allows {
    my ($filter) = @_;
    my $op       = _text( $filter->[0] );
    my $is_list  = ref( $filter->[2] ) eq 'ARRAY';
    if ( $op eq 'eq' && !$is_list ) {
        return ( [ $filter->[2] ], 1 );
    }
    if ( $op eq 'in' && $is_list ) {
        my $given     = $filter->[2];
        my $is_handed = @$given == 2
          && ( _text( $given->[0] ) eq 'context'
            || _text( $given->[0] ) eq 'param' );
        if ( !$is_handed && !grep { ref($_) eq 'ARRAY' } @$given ) {
            return ( $given, 1 );
        }
    }
    return ( [], 0 );
}

sub _transition {
    my ( $self, $c, $name, $steps, $to ) = @_;
    my $kind  = $self->_column_type( 'source', $name );
    my $leads = sub {
        my ($state) = @_;
        return 1
          if Selecto::Domain::V3::Values::alike( $kind,
            Selecto::Domain::V3::Values::keyed( $kind, $state ), $to );
        for my $from ( sort keys %$steps ) {
            if (
                Selecto::Domain::V3::Values::alike(
                    $kind,
                    Selecto::Domain::V3::Values::keyed( $kind, $from ),
                    Selecto::Domain::V3::Values::keyed( $kind, $state )
                )
                && grep { Selecto::Domain::V3::Values::alike( $kind, $_, $to ) }
                @{ _arr( $steps->{$from} ) // [] }
              )
            {
                return 1;
            }
        }
        return 0;
    };
    my $named = 0;
    my @from;
    for my $f ( @{ _arr( $c->{action}{if} ) // [] } ) {
        my $parts = _arr($f);
        next unless $parts && @$parts == 3 && _text( $parts->[1] ) eq $name;
        my ( $states, $known ) = _allows($parts);
        next unless $known;
        if ($named) {
            my @inter;
            for my $s (@$states) {
                push @inter, $s
                  if
                  grep { Selecto::Domain::V3::Values::alike( $kind, $_, $s ) }
                  @from;
            }
            @from = @inter;
        }
        else {
            @from  = @$states;
            $named = 1;
        }
    }
    for my $state (@from) {
        my $s_str =
          Selecto::Domain::V3::Decode::is_bool($state)
          ? ( $$state ? 'true' : 'false' )
          : "$state";
        if ( !$leads->($s_str) ) {
            $self->_add( 'transition_not_declared', $c->{place},
                "$name has no step from $s_str to $to" );
        }
    }
    if ( !$named && !grep { $leads->($_) } sort keys %$steps ) {
        $self->_add( 'transition_not_declared', $c->{place},
            "$name has no step to $to" );
    }
}

sub _permits {
    my ( $self, $op, $col ) = @_;
    my $write = _list(
        (
            _obj( ( _obj( $self->{tables}{source}{columns} ) // {} )->{$col} )
              // {}
        )->{write}
    );
    my $ins = ( grep { $_ eq 'insert' } @$write )                 ? 1 : 0;
    my $upd = ( grep { $_ eq 'update' || $_ eq 'fill' } @$write ) ? 1 : 0;
    return
         ( $op eq 'insert' && $ins )
      || ( $op eq 'update' && $upd )
      || ( $op eq 'upsert' && $ins ) ? 1 : 0;
}

sub _check_inputs {
    my ( $self, $used, $declared, $at ) = @_;
    return unless ref($used) eq 'HASH';
    for my $name ( sort keys %$used ) {
        if ( !defined $declared->{$name} ) {
            $self->_add( 'action_input_not_found', $at,
                "$name is no input of the action" );
        }
    }
}

# ---- Functions, query library, references ----

sub _all_scopes {
    my ($self) = @_;
    my %names = ( tenant => 1 );
    for my $id ( @{ $self->_ids() } ) {
        $names{$_} = 1 for keys %{ $self->_scopes($id) };
    }
    return [ sort keys %names ];
}

sub _functions {
    my ($self)    = @_;
    my $functions = _obj( $self->{raw}{functions} ) // {};
    my $scopes    = $self->_all_scopes();
    my %scope_set = map { $_ => 1 } @$scopes;

    for my $id ( sort keys %$functions ) {
        my $fn = _obj( $functions->{$id} ) or next;
        my $at = "/functions/$id";
        for my $form ( @{ _forms($fn) } ) {
            my %given;
            for my $arg ( @{ _arr( ( _obj($form) // {} )->{args} ) // [] } ) {
                my $a = _obj($arg) or next;
                if ( my $src_obj = _obj( $a->{source} ) ) {
                    my $sc = _text( $src_obj->{scope} );
                    $given{$sc}++ if $sc ne '';
                }
                elsif ( _text( $a->{source} ) eq 'tenant' ) {
                    $given{tenant}++;
                }
            }
            if ( _text( $fn->{reads} ) ne 'tenanted' ) {
                if ( keys %given ) {
                    $self->_add( 'function_tenant_undeclared', $at,
"only a function that reads tenants' tables is given the tenant or a scope"
                    );
                }
                next;
            }
            if ( _text( $self->{raw}{tenants} ) eq 'all' ) {
                $self->_add( 'tenants_all_unpaired', $at,
'over all tenants there is no tenant to give to the function'
                );
                last;
            }
            if ( $self->_shared('source') ) {
                $self->_add( 'shared_to_tenant', $at,
'the domain starts on a table that all tenants share, and the function reads those of one'
                );
                last;
            }
            for my $sc ( sort keys %given ) {
                if ( $given{$sc} > 1 ) {
                    $self->_add( 'function_tenant_undeclared', $at,
                        "the function takes the scope $sc twice" );
                }
                if ( !$scope_set{$sc} ) {
                    $self->_add( 'function_tenant_undeclared', $at,
                        "no table names a scope $sc" );
                }
            }
            for my $sc (@$scopes) {
                if ( !$given{$sc} ) {
                    $self->_add( 'function_tenant_undeclared', $at,
"a function that reads tenants' tables takes each scope of the domain once, and nothing gives this one $sc"
                    );
                }
            }
        }
        my %taken;
        for my $form ( @{ _forms($fn) } ) {
            my @types;
            for my $arg ( @{ _arr( ( _obj($form) // {} )->{args} ) // [] } ) {
                my $a   = _obj($arg) or next;
                my $src = _text( $a->{source} );
                if ( $src ne 'tenant' && $src ne '' ) {
                    push @types, _text( $a->{type} );
                }
            }
            my $key = join( ' ', @types );
            if ( $taken{$key}++ ) {
                $self->_add( 'function_forms_alike', "/functions/$id/overloads",
'two forms take arguments of the same types, so a call fits both'
                );
            }
        }
    }
}

sub _library {
    my ($self) = @_;
    my $lib    = _obj( $self->{raw}{query_library} ) or return;
    my $root   = '/query_library/';
    my $known  = sub {
        my ( $section, $name, $at ) = @_;
        if ( !defined( ( _obj( $lib->{$section} ) // {} )->{$name} ) ) {
            ( my $sing = $section ) =~ s/s\z//;
            $self->_add( 'query_library_not_found', $at,
                "there is no $sing $name" );
        }
    };
    my %next = ( segments => {}, projections => {} );

    my $segs = _obj( $lib->{segments} ) // {};
    for my $id ( sort keys %$segs ) {
        my $seg = _obj( $segs->{$id} ) or next;
        my $at  = "${root}segments/$id";
        my $fl  = _arr( $seg->{filters} )    // [];
        my $pm  = _obj( $seg->{parameters} ) // {};
        for my $i ( 0 .. $#$fl ) {
            my $fat = "$at/filters/$i";
            $self->_filter( 'source', $fl->[$i], $fat );
            $self->_values( $fl->[$i], $fat, $pm, 0 );
            $self->_probes( '', $fl->[$i], $fat );
            $self->_parameter_types( 'source', $fl->[$i], $fat, $pm );
        }
        my @uses = @{ _list( $seg->{segments} ) };
        for my $grp ( @{ _arr( $seg->{segment_groups} ) // [] } ) {
            push @uses, @{ _list( ( _obj($grp) // {} )->{segments} ) };
        }
        $known->( 'segments', $_, $at ) for @uses;
        $next{segments}{$id} = \@uses;
    }

    my $projs = _obj( $lib->{projections} ) // {};
    for my $id ( sort keys %$projs ) {
        my $proj = _obj( $projs->{$id} ) or next;
        my $at   = "${root}projections/$id";
        $self->_selected( $proj->{fields}, "$at/fields", 'select' );
        $self->_branches( 'source', '', _arr( $proj->{associations} ) // [],
            "$at/associations" );
        my $uses = _list( $proj->{projections} );
        $known->( 'projections', $_, $at ) for @$uses;
        $next{projections}{$id} = $uses;
    }

    for my $section (qw(segments projections)) {
        my $graph = $next{$section};
        for my $id ( sort keys %$graph ) {
            if ( _circular( $graph, $id ) ) {
                $self->_add( 'query_library_cycle', "$root$section/$id",
                    "$id contains itself" );
            }
        }
    }

    my $ords = _obj( $lib->{orderings} ) // {};
    for my $id ( sort keys %$ords ) {
        my $ord = _obj( $ords->{$id} ) or next;
        $self->_ordered( $ord->{order_by}, "${root}orderings/$id/order_by" );
    }

    my $views = _obj( $lib->{views} ) // {};
    for my $id ( sort keys %$views ) {
        my $view = _obj( $views->{$id} ) or next;
        my $at   = "${root}views/$id";
        $known->( 'segments', $_, "$at/segments" )
          for @{ _list( $view->{segments} ) };
        $known->(
            'projections', _text( $view->{projection} ),
            "$at/projection"
        ) if defined $view->{projection};
        $known->( 'orderings', _text( $view->{ordering} ), "$at/ordering" )
          if defined $view->{ordering};
    }

    my $spgs = _obj( $lib->{segment_picker_groups} ) // {};
    for my $id ( sort keys %$spgs ) {
        my $spg = _obj( $spgs->{$id} ) or next;
        my %choice_segs;
        for my $ch ( @{ _arr( $spg->{choices} ) // [] } ) {
            my $seg = _text( ( _obj($ch) // {} )->{segment} );
            $choice_segs{$seg} = 1 if length $seg;
            $known->(
                'segments', $seg, "${root}segment_picker_groups/$id/choices"
            );
        }
        if ( defined $spg->{default} ) {
            my $def = _text( $spg->{default} );
            $self->_add(
                'query_library_not_found',
                "${root}segment_picker_groups/$id/default",
                "default $def is not a choice of segment picker group $id"
            ) unless $choice_segs{$def};
        }
    }
}

sub _branches {
    my ( $self, $id, $way, $branches, $at ) = @_;
    for my $i ( 0 .. $#$branches ) {
        my $branch = _obj( $branches->[$i] ) or next;
        my $bat    = "$at/$i";
        my $name   = _text( $branch->{name} );
        my $to     = $self->_leads_to( $id, $name );
        if ( $to eq '' ) {
            $self->_add( 'association_target_not_found',
                $bat, "$id has no association $name" );
            next;
        }
        if ( $self->_closed( $id, $name ) ) {
            $self->_add( 'hidden_field_used', $bat,
                "the association $name is hidden" );
            next;
        }
        my $path = $way ne '' ? "$way.$name" : $name;
        if ( $self->_reach( 'source', $path ) eq '' ) {
            $self->_add( 'join_path_not_found', $bat,
                "the path takes $name twice" );
            next;
        }
        my $fields = _list( $branch->{fields} );
        for my $j ( 0 .. $#$fields ) {
            my $fat = "$bat/fields/$j";
            if (   $self->_shows_in( $to, $fields->[$j], $fat, 'select' )
                && $self->_hidden_path( $path, $fields->[$j] ) )
            {
                $self->_add( 'hidden_field_used', $fat,
                    "$fields->[$j] is hidden on this path" );
            }
        }
        $self->_branches( $to, $path, _arr( $branch->{associations} ) // [],
            "$bat/associations" );
    }
}

sub _circular {
    my ( $graph, $start ) = @_;
    my %seen;
    my $visit;
    $visit = sub {
        my ($id) = @_;
        for my $next ( @{ $graph->{$id} // [] } ) {
            return 1 if $next eq $start;
            next     if $seen{$next}++;
            return 1 if $visit->($next);
        }
        return 0;
    };
    my $res = $visit->($start);
    undef $visit;
    return $res;
}

sub _references {
    my ($self) = @_;
    my %plain =
      map { $_ => 1 } qw(on from to where set when rows values default);
    my $caps = _obj( $self->{raw}{capabilities} ) // {};
    my $walk;
    $walk = sub {
        my ( $val, $at ) = @_;
        if ( ref($val) eq 'HASH' ) {
            for my $key ( sort keys %$val ) {
                if (   _is_text( $val->{$key} )
                    && $key eq 'capability'
                    && !defined( $caps->{ $val->{$key} } ) )
                {
                    $self->_add( 'capability_not_found', "$at/$key",
                        "capabilities has no entry $val->{$key}" );
                }
                if (   index( $at, '/actions/' ) == 0
                    && $SETTING{$key}
                    && $at !~ m{/inputs\z} )
                {
                    next;
                }
                if (
                      !$plain{$key}
                    || $at =~ m{/(?:columns|associations|inputs)\z}
                    || $at eq '/actions'
                    || ( $key eq 'to'
                        && defined( ( _obj( $val->{$key} ) // {} )->{columns} )
                    )
                  )
                {
                    $walk->( $val->{$key}, "$at/$key" );
                }
            }
        }
        elsif ( ref($val) eq 'ARRAY' ) {
            return if @$val > 0 && _text( $val->[0] ) ne '';
            for my $i ( 0 .. $#$val ) {
                $walk->( $val->[$i], "$at/$i" );
            }
        }
    };
    for
      my $section (qw(source schemas filters functions actions published_views))
    {
        $walk->( $self->{raw}{$section}, "/$section" )
          if defined $self->{raw}{$section};
    }
    undef $walk;
}

# ---- Explorer settings validation (explorer.go) ----

sub _explorer {
    my ( $self, $settings ) = @_;
    my $root  = '/annotations/explorer';
    my $shown = sub {
        my ( $path, $at, $place ) = @_;
        my $before = scalar @{ $self->{findings} };
        $self->_shown( $path, $at, $place );
        return @{ $self->{findings} } == $before ? 1 : 0;
    };
    my $updates =
      defined( ( _obj( $self->{raw}{writes} ) // {} )->{update} ) ? 1 : 0;
    my $known = sub {
        my ( $section, $name, $code, $at ) = @_;
        if ( $name ne '' && !defined( $section->{$name} ) ) {
            $self->_add( $code, $at, "there is no entry $name" );
        }
    };

    my $editors = _obj( $settings->{editors} ) // {};
    for my $id ( sort keys %$editors ) {
        my $ed     = _obj( $editors->{$id} ) or next;
        my $at     = "$root/editors/" . _escape($id);
        my %seen;
        my $fields = _arr( $ed->{fields} ) // [];
        for my $i ( 0 .. $#$fields ) {
            my $fat   = "$at/fields/$i";
            my $field = _obj( $fields->[$i] );
            my $path =
              $field ? _text( $field->{field} ) : _text( $fields->[$i] );
            $self->_add( 'invalid_domain', $fat, 'duplicate editor field' )
              if $seen{$path}++;
            my $rcol = $self->_resolve( 'source', $path );
            if (   $rcol
                && _is_true( $rcol->{write_only} )
                && !_is_true( ( $field // {} )->{readonly} )
                && $updates
                && $self->_permits( 'update', $path ) )
            {
                next;
            }
            if (   $shown->( $path, $fat, 'select' )
                && !_is_true( ( $field // {} )->{readonly} )
                && !( $updates && $self->_permits( 'update', $path ) ) )
            {
                $self->_add( 'editor_field_not_writable', $fat,
                    "an update may not set $path; say readonly" );
            }
        }
        my $colls = _arr( $ed->{collections} ) // [];
        for my $i ( 0 .. $#$colls ) {
            my $cat = "$at/collections/$i";
            my $c   = _obj( $colls->[$i] ) or next;
            my $cfs = _arr( $c->{fields} ) // [];
            for my $j ( 0 .. $#$cfs ) {
                my $cf   = _obj( $cfs->[$j] );
                my $path = $cf ? _text( $cf->{field} ) : _text( $cfs->[$j] );
                $shown->( $path, "$cat/fields/$j", 'select' );
            }
            my $ords = _arr( $c->{order_by} ) // [];
            for my $j ( 0 .. $#$ords ) {
                my $oat = "$cat/order_by/$j";
                my $by  = _arr( $ords->[$j] )->[0];
                if ( ref($by) eq 'ARRAY' ) {
                    $self->_call( 'source', $by, 'order', $oat, "$oat/2",
                        sub { $self->_shown( $_[0], $_[1], 'select' ) } );
                }
                else {
                    $shown->( _text($by), $oat, 'order' );
                }
            }
        }
        my $acts = _list( $ed->{actions} );
        for my $i ( 0 .. $#$acts ) {
            $known->(
                _obj( $self->{raw}{actions} ) // {},
                $acts->[$i], 'action_not_found', "$at/actions/$i"
            );
            my $action = _obj( ( _obj( $self->{raw}{actions} ) // {} )->{ $acts->[$i] } );
            $self->_add( 'invalid_domain', "$at/actions/$i", 'a row editor cannot run a group action' )
              if $action && exists $action->{groups};
        }
    }

    my $dacts = _obj( $settings->{detail_actions} ) // {};
    for my $id ( sort keys %$dacts ) {
        my $da  = _obj( $dacts->{$id} ) or next;
        my $at  = "$root/detail_actions/" . _escape($id);
        my $rfs = _list( $da->{required_fields} );
        my $valid_fields = 1;
        for my $i ( 0 .. $#$rfs ) {
            $valid_fields = 0 unless $shown->( $rfs->[$i], "$at/required_fields/$i", 'select' );
        }
        my $payload = _obj( $da->{payload} ) // {};
        my $tf      = _text( $payload->{target_field} );
        $shown->( $tf, "$at/payload/target_field", 'select' ) if $tf ne '';
        if ( _text( $da->{type} ) eq 'record_editor' ) {
            for my $key (qw(url_template target allow referrer_policy sandbox)) {
                $self->_add( 'invalid_domain', "$at/payload/$key",
                    'an editor does not open an external link' ) if exists $payload->{$key};
            }
            # An editor opens one row. When required_fields is omitted,
            # the row key is implicit. An explicit projection must retain it.
            my $targets = $tf ne '' ? [$tf] : _list( $self->{raw}{source}{primary_key} );
            my %required = map { $_ => 1 } @{ exists $da->{required_fields} ? $rfs : $targets };
            # Validate the target against a usable projection only. A
            # hidden or missing required field already invalidates it.
            $self->_add( 'invalid_domain', "$at/required_fields", 'editor target not requested' )
              if $valid_fields && grep { !$required{$_} } @$targets;
            my $title = _text( $payload->{title} // $da->{name} );
            my @names = $title =~ /\{\{\s*([^{}]+?)\s*\}\}/g;
            $title =~ s/\{\{[^{}]+\}\}//g;
            my $where = exists $payload->{title} ? "$at/payload/title" : "$at/name";
            $self->_add( 'invalid_domain', $where, 'invalid editor title placeholder' )
              if $title =~ /[{}]/ || grep { !$required{$_} } @names;
        }
        $known->(
            $editors,           _text( $payload->{editor} ),
            'editor_not_found', "$at/payload/editor"
        );
        $known->(
            _obj( $self->{raw}{capabilities} ) // {},
            _text( $da->{capability} ),
            'capability_not_found', "$at/capability"
        );
    }

    my $comps = _obj( $settings->{components} ) // {};
    my $fphp  = _list( $comps->{filter_picker_hidden_paths} );
    for my $i ( 0 .. $#$fphp ) {
        my $p = $fphp->[$i];
        if (  !$self->_resolve( 'source', $p )
            && $self->_reach( 'source', $p ) eq '' )
        {
            $self->_add(
                'query_field_not_found',
                "$root/components/filter_picker_hidden_paths/$i",
                "$p names no field and no association"
            );
        }
    }
    my $pvip = _list( $comps->{picker_visible_id_paths} );
    for my $i ( 0 .. $#$pvip ) {
        $shown->(
            $pvip->[$i], "$root/components/picker_visible_id_paths/$i", 'filter'
        );
    }
    my $fchoices = _obj( $comps->{filter_choices} ) // {};
    for my $path ( sort keys %$fchoices ) {
        my $fc   = _obj( $fchoices->{$path} ) // {};
        my $cond = _obj( $fc->{conditional} );
        if ( !$cond || $self->_resolve( 'source', $path ) ) {
            $shown->(
                $path, "$root/components/filter_choices/" . _escape($path),
                'filter'
            );
        }
        if ($cond) {
            for my $key (qw(when_field present_field absent_field)) {
                my $f = _text( $cond->{$key} );
                $shown->(
                    $f,
                    "$root/components/filter_choices/"
                      . _escape($path)
                      . "/conditional/$key",
                    'filter'
                ) if $f ne '';
            }
        }
    }

    # Check fixed choice values in filter_choices and editors
    my $check_choices = sub {
        my ( $holder, $path, $at ) = @_;
        my $col = $self->_resolve( 'source', $path );
        if ( !$col && ( my $cond = _obj( $holder->{conditional} ) ) ) {
            $col = $self->_resolve( 'source', _text( $cond->{present_field} ) );
        }
        my $kind = _text( ( $col // {} )->{type} );
        my $chs  = _arr( $holder->{choices} ) // [];
        for my $i ( 0 .. $#$chs ) {
            my $e = _obj( $chs->[$i] ) or next;
            next unless defined $e->{value};
            my ( undef, $wrong ) =
              Selecto::Domain::V3::Values::written( $kind, $e->{value} );
            $self->_add( 'value_form', "$at/choices/$i/value", $wrong )
              if $wrong ne '';
        }
    };
    for my $path ( sort keys %$fchoices ) {
        $check_choices->(
            _obj( $fchoices->{$path} ) // {},
            $path, "$root/components/filter_choices/" . _escape($path)
        );
    }
    for my $id ( sort keys %$editors ) {
        my $fs = _arr( ( _obj( $editors->{$id} ) // {} )->{fields} ) // [];
        for my $i ( 0 .. $#$fs ) {
            my $f = _obj( $fs->[$i] ) or next;
            $check_choices->(
                $f,
                _text( $f->{field} ),
                "$root/editors/" . _escape($id) . "/fields/$i"
            );
        }
    }
}

# ---- Walking filters and values ----

sub _handed {
    my ($val) = @_;
    my $pair = _arr($val);
    return ( '', 0 ) unless $pair && @$pair == 2;
    my $op = _text( $pair->[0] );
    return ( '', 0 ) unless $op eq 'param' || $op eq 'context';
    return _is_text( $pair->[1] ) ? ( "$pair->[1]", 1 ) : ( '', 0 );
}

sub _walk_filter {
    my ( $filter, $field_cb, $operand_cb, $exists_cb ) = @_;
    my $entries = _arr($filter);
    return unless $entries && @$entries;
    my $op = _text( $entries->[0] );
    if ( $op eq 'and' || $op eq 'or' ) {
        for my $child ( @{ _arr( $entries->[1] ) // [] } ) {
            _walk_filter( $child, $field_cb, $operand_cb, $exists_cb );
        }
        return;
    }
    if ( $op eq 'not' ) {
        _walk_filter( $entries->[1], $field_cb, $operand_cb, $exists_cb );
        return;
    }
    if ( $op eq 'exists' ) {
        my $inner = @$entries == 3 ? $entries->[2] : undef;
        $exists_cb->( _text( $entries->[1] ), $inner );
        return;
    }
    if (   $op eq 'array_contains'
        || $op eq 'array_contained'
        || $op eq 'array_overlap'
        || $op eq 'json_contains' )
    {
        $field_cb->( _text( $entries->[1] ) );
        my ( $name, $ok ) = _handed( $entries->[2] );
        $operand_cb->( _text( $entries->[2][0] ), $name ) if $ok;
        return;
    }
    $field_cb->( _text( $entries->[1] ) );
    my @rest = @$entries[ 2 .. $#$entries ];
    if ( ( $op eq 'in' || $op eq 'not_in' ) && @$entries >= 3 ) {
        my ( undef, $ok ) = _handed( $entries->[2] );
        @rest = @{ _arr( $entries->[2] ) // [] } unless $ok;
    }
    for my $val (@rest) {
        if ( ref($val) eq 'ARRAY' && @$val >= 2 ) {
            $operand_cb->( _text( $val->[0] ), _text( $val->[1] ) );
        }
    }
}

sub _walk_value {
    my ( $value, $field_cb, $exists_cb ) = @_;
    my $entries = _arr($value);
    return unless $entries && @$entries;
    my $op = _text( $entries->[0] );
    return if $op eq 'literal' || $op eq 'now';
    if ( $op eq 'field' || $op eq 'json_text' ) {
        $field_cb->( _text( $entries->[1] ) );
        return;
    }
    if ( $op eq 'case' ) {
        for my $branch ( @$entries[ 1 .. $#$entries ] ) {
            my $pair = _arr($branch) or next;
            if ( _text( $pair->[0] ) ne 'else' ) {
                _walk_filter( $pair->[0], $field_cb, _fields_only($field_cb),
                    $exists_cb );
            }
            _walk_value( $pair->[1], $field_cb, $exists_cb );
        }
        return;
    }
    for my $entry ( @$entries[ 1 .. $#$entries ] ) {
        _walk_value( $entry, $field_cb, $exists_cb );
    }
}

# ---- Data Rules contract check (matches internal/contract/data_rules.go) ----

sub _only_keys {
    my ( $hash, @allowed ) = @_;
    return 0 unless ref($hash) eq 'HASH';
    my %ok = map { $_ => 1 } @allowed;
    for my $k ( keys %$hash ) {
        return 0 unless $ok{$k};
    }
    return 1;
}

sub _valid_rule_version {
    my ($v) = @_;
    return 0 if !defined($v) || ref($v);
    my $digits =
      Selecto::Domain::V3::Decode::is_number($v)
      ? (
        Selecto::Domain::V3::Decode::is_integer_sv($v)
        ? sprintf( '%d', $v )
        : Selecto::Domain::V3::Decode::_jcs_number($v)
      )
      : "$v";
    return length($digits) <= 4096 && $digits =~ /\A[1-9][0-9]*\z/ ? 1 : 0;
}

sub _validate_data_rule_test {
    my ( $test, $depth ) = @_;
    return 'rule AST exceeds depth 16' if $depth > 16;
    return 'rule test must be an object' unless ref($test) eq 'HASH';
    my $op = _text( $test->{op} );
    return qq{unsupported rule operator "$op"} unless $DATA_RULE_OPS{$op};
    if ( $op eq 'text.pattern' ) {
        require Selecto::Pattern;
        return 'invalid ascii_v1 pattern'
          unless eval { Selecto::Pattern->compile( $test->{pattern} ); 1 };
    }
    if ( $op eq 'all' || $op eq 'any' ) {
        return "$op contains unknown members"
          unless _only_keys( $test, qw(op rules) );
        my $children = _arr( $test->{rules} );
        return "$op requires child rules" unless $children && @$children;
        for my $c (@$children) {
            return "$op child must be an object" unless ref($c) eq 'HASH';
            my $err = _validate_data_rule_test( $c, $depth + 1 );
            return $err if defined $err;
        }
    }
    elsif ( $op eq 'value.compare_path' || $op eq 'path.test' ) {
        my $path = _arr( $test->{path} );
        return 'invalid related semantic path'
          unless $path && @$path && !grep { !_is_text($_) || $_ eq '' } @$path;
        if ( $op eq 'value.compare_path' ) {
            my $cmp = _text( $test->{comparison} );
            return 'invalid related comparison'
              unless _only_keys( $test, qw(op path comparison) )
              && ( grep { $cmp eq $_ } qw(eq neq gt gte lt lte) );
        }
        else {
            return 'path.test contains unknown members'
              unless _only_keys( $test, qw(op path test) );
            return 'path.test requires a child test'
              unless ref( $test->{test} ) eq 'HASH';
            return _validate_data_rule_test( $test->{test}, $depth + 1 );
        }
    }
    elsif ( $op eq 'not' ) {
        return 'not contains unknown members'
          unless _only_keys( $test, qw(op rule) );
        return 'not requires a child rule'
          unless ref( $test->{rule} ) eq 'HASH';
        return _validate_data_rule_test( $test->{rule}, $depth + 1 );
    }
    return;
}

sub _validate_data_rules_contract {
    my ($val) = @_;
    return 'data-rules contract envelope is invalid'
      unless _only_keys( $val, qw(schema definitions normalizers bindings) )
      && _text( $val->{schema} ) eq 'selecto.data_rules.v1';
    my $defs = _obj( $val->{definitions} )
      // return 'data-rules definitions must be an object';
    my $norms = _obj( $val->{normalizers} )
      // return 'data-rules normalizers must be an object';
    my $binds = _obj( $val->{bindings} )
      // return 'data-rules bindings must be an object';

    for my $id ( sort keys %$defs ) {
        my $e = _obj( $defs->{$id} );
        return qq{data-rules definition "$id" is invalid}
          unless $id ne ''
          && $e
          && _only_keys( $e, qw(version test message) )
          && _valid_rule_version( $e->{version} );
        return qq{data-rules definition "$id" test must be an object}
          unless ref( $e->{test} ) eq 'HASH';
        my $err = _validate_data_rule_test( $e->{test}, 0 );
        return qq{data-rules definition "$id": $err} if defined $err;
    }
    for my $id ( sort keys %$norms ) {
        my $e = _obj( $norms->{$id} );
        return qq{data-rules normalizer "$id" is invalid}
          unless $id ne ''
          && $e
          && _only_keys( $e, qw(version steps) )
          && _valid_rule_version( $e->{version} );
        my $steps = _arr( $e->{steps} );
        return qq{data-rules normalizer "$id" steps are invalid}
          unless $steps && @$steps;
        for my $i ( 0 .. $#$steps ) {
            my $s = _obj( $steps->[$i] );
            return qq{data-rules normalizer "$id" step $i is invalid}
              unless $s
              && _only_keys( $s, qw(op profile) )
              && _text( $s->{op} ) ne '';
        }
    }
    my $ref_check = sub {
        my ( $ref, $reg ) = @_;
        return 'reference is invalid'
          unless ref($ref) eq 'HASH' && _only_keys( $ref, qw(id version) );
        my $rid = _text( $ref->{id} );
        my $e   = _obj( $reg->{$rid} );
        return 'reference does not resolve by id and version'
          unless $rid ne ''
          && $e
          && _valid_rule_version( $ref->{version} )
          && $ref->{version} == $e->{version};
        return;
    };
    for my $id ( sort keys %$binds ) {
        my $e = _obj( $binds->{$id} );
        return qq{data-rules binding "$id" is invalid}
          unless $id ne ''
          && $e
          && _only_keys( $e,
            qw(subject operations rule normalizer condition enforcement) );
        my $sub = _obj( $e->{subject} );
        return qq{data-rules binding "$id": subject is invalid}
          unless $sub && _only_keys( $sub, qw(scope path action) );
        my $scope = _text( $sub->{scope} );
        return qq{data-rules binding "$id": subject scope is invalid}
          unless grep { $scope eq $_ }
          qw(input action_input candidate transaction evidence);
        my $path = _arr( $sub->{path} );
        return qq{data-rules binding "$id": subject path is invalid}
          unless $path && @$path && !grep { !_is_text($_) || $_ eq '' } @$path;
        my $act = _text( $sub->{action} );
        return
          qq{data-rules binding "$id": action is required only for action_input}
          if ( $scope eq 'action_input' ? 1 : 0 ) != ( $act ne '' ? 1 : 0 );
        my $rerr = $ref_check->( $e->{rule}, $defs );
        return qq{data-rules binding "$id" rule: $rerr} if defined $rerr;

        if ( exists $e->{normalizer} ) {
            my $nerr = $ref_check->( $e->{normalizer}, $norms );
            return qq{data-rules binding "$id" normalizer: $nerr}
              if defined $nerr;
        }
        if ( exists $e->{condition} ) {
            return qq{data-rules binding "$id" condition is invalid}
              unless ref( $e->{condition} ) eq 'HASH';
            my $cerr = _validate_data_rule_test( $e->{condition}, 0 );
            return qq{data-rules binding "$id" condition: $cerr}
              if defined $cerr;
        }
    }
    return;
}

sub _synonym_fold {
    my ($s) = @_;
    $s =~ tr/A-Z/a-z/;
    return $s;
}

sub _synonyms {
    my ($self)  = @_;
    my $doc     = $self->{raw};
    my $source  = _obj( $doc->{source} )  // {};
    my $schemas = _obj( $doc->{schemas} ) // {};

    my $check_list = sub {
        my ( $raw, $ptr, $pool, $forbidden ) = @_;
        return unless exists $raw->{synonyms};
        my $list = $raw->{synonyms};
        if ( ref($list) ne 'ARRAY' || !@$list || @$list > 20 ) {
            $self->_add( 'invalid_domain', "$ptr/synonyms",
                'synonyms must be an array of 1 to 20 strings' );
            return;
        }
        my %local;
        for my $i ( 0 .. $#$list ) {
            my $item = $list->[$i];
            if ( !_is_text($item) || length($item) < 1 || length($item) > 100 )
            {
                $self->_add( 'invalid_domain', "$ptr/synonyms/$i",
                    'synonym must be a string of 1 to 100 characters' );
                next;
            }
            if (   $item =~ /\A /
                || $item =~ / \z/
                || $item =~ /  /
                || $item =~ /[\x00-\x1f\x7f]/ )
            {
                $self->_add( 'invalid_domain', "$ptr/synonyms/$i",
'synonym contains forbidden whitespace or control characters'
                );
                next;
            }
            my $key = _synonym_fold($item);
            if ( $local{$key}++ ) {
                $self->_add(
                    'invalid_domain',
                    "$ptr/synonyms/$i",
                    'duplicate synonym under ASCII case folding'
                );
                next;
            }
            if ( $forbidden && $forbidden->{$key} ) {
                $self->_add(
                    'invalid_domain',
                    "$ptr/synonyms/$i",
                    'synonym collides with a declared identifier'
                );
                next;
            }
            if ( $pool && $pool->{$key}++ ) {
                $self->_add( 'invalid_domain', "$ptr/synonyms/$i",
                    'synonym is already taken by another field or association'
                );
                next;
            }
        }
    };

    # Domain-level synonyms: own pool, cannot collide with domain name.
    my %domain_forbid;
    my $dname = _text( $doc->{name} );
    $domain_forbid{ _synonym_fold($dname) } = 1 if $dname ne '';
    $check_list->( $doc, '', undef, \%domain_forbid );

# Collect declared identifier namespace: root columns, root associations, and 1-hop assoc.col paths.
    my %declared;
    my $src_cols   = _obj( $source->{columns} )      // {};
    my $src_assocs = _obj( $source->{associations} ) // {};
    $declared{ _synonym_fold($_) } = 1 for keys %$src_cols, keys %$src_assocs;
    for my $aname ( keys %$src_assocs ) {
        my $assoc = _obj( $src_assocs->{$aname} ) or next;
        my $to    = $assoc->{to};
        my $ttbl =
          ref($to) eq 'HASH'
          ? $to
          : ( _is_text($to) ? _obj( $schemas->{$to} ) : undef );
        next unless $ttbl;
        my $tcols = _obj( $ttbl->{columns} ) // {};
        $declared{ _synonym_fold("$aname.$_") } = 1 for keys %$tcols;
    }

    my %shared_pool;
    for my $cname ( sort keys %$src_cols ) {
        my $col = _obj( $src_cols->{$cname} ) or next;
        $check_list->(
            $col, "/source/columns/$cname", \%shared_pool, \%declared
        );
    }
    for my $aname ( sort keys %$src_assocs ) {
        my $assoc = _obj( $src_assocs->{$aname} ) or next;
        $check_list->(
            $assoc, "/source/associations/$aname", \%shared_pool, \%declared
        );
        if ( my $inline = _obj( $assoc->{to} ) ) {
            my $icols = _obj( $inline->{columns} ) // {};
            for my $cname ( sort keys %$icols ) {
                my $col = _obj( $icols->{$cname} ) or next;
                $check_list->(
                    $col, "/source/associations/$aname/to/columns/$cname",
                    \%shared_pool, \%declared
                );
            }
            my $iassocs = _obj( $inline->{associations} ) // {};
            for my $a2 ( sort keys %$iassocs ) {
                my $nested = _obj( $iassocs->{$a2} ) or next;
                $self->_add(
                    'invalid_domain',
                    "/source/associations/$aname/to/associations/$a2/synonyms",
                    'synonyms are not allowed on related associations'
                ) if exists $nested->{synonyms};
            }
        }
    }
    for my $sname ( sort keys %$schemas ) {
        my $stbl  = _obj( $schemas->{$sname} ) or next;
        my $scols = _obj( $stbl->{columns} ) // {};
        for my $cname ( sort keys %$scols ) {
            my $col = _obj( $scols->{$cname} ) or next;
            $check_list->(
                $col,          "/schemas/$sname/columns/$cname",
                \%shared_pool, \%declared
            );
        }
        my $sassocs = _obj( $stbl->{associations} ) // {};
        for my $a2 ( sort keys %$sassocs ) {
            my $nested = _obj( $sassocs->{$a2} ) or next;
            $self->_add(
                'invalid_domain',
                "/schemas/$sname/associations/$a2/synonyms",
                'synonyms are not allowed on related associations'
            ) if exists $nested->{synonyms};
        }
    }
    return;
}

1;
