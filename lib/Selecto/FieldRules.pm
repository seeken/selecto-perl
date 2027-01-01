package Selecto::FieldRules;
use 5.034;
use strict;
use Selecto::Validation::Collector ();
use warnings;
use JSON::PP              ();
use Selecto::DataRules    ();
use Selecto::RuleTest     ();
use Selecto::ExactMath    ();
use Selecto::Limits       ();
use Selecto::Error        ();
use Hash::Util::FieldHash qw(fieldhash);
fieldhash my %SOURCE_PATHS;
sub _source_paths { $SOURCE_PATHS{ $_[1] } // {} }

sub _validation_entry { Selecto::Validation::Collector->capture(@_) }

sub _fail { Selecto::Error->throw( 'invalid_field_rules', $_[0] ) }

sub _object {
    _fail("$_[1] must be an object") unless ref( $_[0] ) eq 'HASH';
    $_[0];
}

sub _keys {
    my ( $v, @keys ) = @_;
    my %ok = map { $_ => 1 } @keys;
    _fail(
        'unknown field rule option; use the documented field rules vocabulary')
      if grep { !$ok{$_} } keys %$v;
}

sub _path {
    my ($v) = @_;
    $v = [$v] unless ref($v);
    _fail('field reference must be a field name or a nonempty path array')
      unless ref($v) eq 'ARRAY' && @$v && !grep {
            !defined($_)
          || ref($_)
          || Selecto::RuleTest::kind($_) ne 'text'
          || !length($_)
      } @$v;
    return [@$v];
}
my %SIMPLE = (
    gt          => 'number.gt',
    gte         => 'number.gte',
    lt          => 'number.lt',
    lte         => 'number.lte',
    integer     => 'number.integer',
    multiple_of => 'number.multiple_of',
    prefix      => 'text.prefix',
    suffix      => 'text.suffix',
    contains    => 'text.contains',
    nonblank    => 'text.nonblank',
    present     => 'presence.required',
    not_null    => 'presence.non_null',
    absent      => 'presence.absent',
    type        => 'type.is',
    one_of      => 'membership.in',
    not_one_of  => 'membership.not_in',
    eq          => 'value.eq',
    neq         => 'value.neq'
);

sub test {
    my ( $class, $rule, $depth ) = @_;
    $depth //= 0;
    _fail('field rule depth exceeds 16') if $depth > 16;
    _object( $rule, 'field rule' );
    my @checks = grep { exists $rule->{$_} } (
        keys %SIMPLE,
        qw(between length pattern count sum unique_by equals_field compare_field all any not)
    );
    _fail('a field rule must contain exactly one check') unless @checks == 1;
    my $check = $checks[0];
    _keys(
        $rule, $check,
        $depth ? () : qw(message when id on stage enforcement version),
        $check eq 'pattern' ? 'match' : ()
    );
    my $v = $rule->{$check};
    my $test;

    if ( exists $SIMPLE{$check} ) {
        $test = { op => $SIMPLE{$check} };
        if ( $check =~ /\A(?:integer|nonblank|present|not_null|absent)\z/ ) {
            _fail("$check must be true") unless JSON::PP::is_bool($v) && $v;
        }
        else {
            my $key =
                $check =~ /\A(?:gt|gte|lt|lte)\z/          ? 'bound'
              : $check eq 'multiple_of'                    ? 'factor'
              : $check =~ /\A(?:prefix|suffix|contains)\z/ ? 'text'
              : $check eq 'type'                           ? 'type'
              : $check =~ /one_of/                         ? 'values'
              :                                              'value';
            $test->{$key} = $v;
            $test->{type} = 'text'
              if $check eq 'type' && defined($v) && !ref($v) && $v eq 'string';
        }
    }
    elsif ( $check eq 'between' ) {
        _object( $v, 'between' );
        _keys( $v, qw(min max exclusive_min exclusive_max) );
        for (qw(exclusive_min exclusive_max)) {
            _fail('exclusive bounds must be Boolean')
              if exists( $v->{$_} ) && !JSON::PP::is_bool( $v->{$_} );
        }
        $test = {
            op          => 'number.range',
            min         => $v->{min},
            max         => $v->{max},
            include_min =>
              ( $v->{exclusive_min} ? JSON::PP::false : JSON::PP::true ),
            include_max =>
              ( $v->{exclusive_max} ? JSON::PP::false : JSON::PP::true )
        };
    }
    elsif ( $check eq 'length' || $check eq 'count' || $check eq 'sum' ) {
        _object( $v, $check );
        _keys( $v, qw(min max is), $check eq 'sum' ? 'field' : () );
        $test = {
            op => $check eq 'length' ? 'text.length' : "collection.$check",
            map { ( $_ eq 'is' ? 'exact' : $_ ) => $v->{$_} }
              grep { exists $v->{$_} } qw(min max is)
        };
        if ( $check ne 'sum' ) {
            for my $key ( grep { exists $test->{$_} } qw(min max exact) ) {
                my $work = 0;
                my $n    = Selecto::RuleTest::number( $test->{$key},
                    Selecto::Limits->new, \$work, 1 );
                _fail(
'length/count bounds must be nonnegative portable exact integers'
                  )
                  unless defined($n)
                  && $n->is_int
                  && !$n->is_neg
                  && $n->bcmp(
                    Selecto::ExactMath->rational('9007199254740991') ) <= 0;
                $test->{$key} = 0 + $n->bstr;
            }
        }
        $test->{unit} = 'unicode_scalar'     if $check eq 'length';
        $test->{path} = _path( $v->{field} ) if $check eq 'sum';
    }
    elsif ( $check eq 'pattern' ) {
        $test = {
            op      => 'text.pattern',
            pattern => $v,
            profile => 'ascii_v1',
            match   => $rule->{match} // 'full',
            flags   => []
        };
    }
    elsif ( $check eq 'unique_by' ) {
        _fail('unique_by must be a nonempty array of field references')
          unless ref($v) eq 'ARRAY' && @$v;
        $test =
          { op => 'collection.unique_by', paths => [ map { _path($_) } @$v ] };
    }
    elsif ( $check eq 'equals_field' || $check eq 'compare_field' ) {
        if ( $check eq 'equals_field' ) { $v = { field => $v, op => 'eq' } }
        _object( $v, 'compare_field' );
        _keys( $v, qw(field op) );
        $test = {
            op         => 'value.compare_path',
            path       => _path( $v->{field} ),
            comparison => $v->{op}
        };
    }
    elsif ( $check eq 'not' ) {
        $test = { op => 'not', rule => scalar $class->test( $v, $depth + 1 ) };
    }
    else {
        _fail("$check requires a nonempty array")
          unless ref($v) eq 'ARRAY' && @$v;
        $test = {
            op    => $check,
            rules => [ map { scalar $class->test( $_, $depth + 1 ) } @$v ]
        };
    }

# Shared admission owns exact numbers, literals, patterns and resource ceilings.
    Selecto::RuleTest->compile( $test, Selecto::Limits->new );
    return wantarray ? ( $test, $check ) : $test;
}

sub _condition {
    my ( $class, $v ) = @_;
    _object( $v, 'when' );
    my %check     = %$v;
    my $has_field = exists $check{field};
    my $field     = delete $check{field};

    # Conditions have their own AST root. Reject binding metadata explicitly
    # rather than pretending the condition root is already a nested child.
    _fail('when accepts checks only')
      if grep { exists $check{$_} }
      qw(message when id on stage enforcement version);
    my $test = $class->test( \%check );
    return $has_field
      ? { op => 'path.test', path => _path($field), test => $test }
      : $test;
}

sub _steps {
    my ($pipeline) = @_;
    _fail('normalize must be a nonempty array')
      unless ref($pipeline) eq 'ARRAY' && @$pipeline;
    my %profile = (
        trim      => 'ascii_whitespace_v1',
        uppercase => 'ascii_v1',
        lowercase => 'ascii_v1',
        nfc       => 'unicode_nfc_v1'
    );
    return [
        map {
            _fail(
'unknown normalizer; use trim, uppercase, lowercase, nfc, line_endings or empty_to_null'
              )
              unless defined($_)
              && !ref($_)
              && /\A(?:trim|uppercase|lowercase|nfc|line_endings|empty_to_null)\z/;
            {
                op => "text.$_",
                exists( $profile{$_} ) ? ( profile => $profile{$_} ) : ()
            }
        } @$pipeline
    ];
}

sub _aliases {
    my ($validators) = @_;
    _fail('validators must be an array; use rules')
      unless ref($validators) eq 'ARRAY';
    my @rules;
    my %number = (
        greater_than             => 'gt',
        greater_than_or_equal_to => 'gte',
        less_than                => 'lt',
        less_than_or_equal_to    => 'lte'
    );
    for my $entry (@$validators) {
        _fail('unsupported validator; use field rules')
          unless ref($entry) eq 'ARRAY' && @$entry == 2;
        my ( $kind, $v ) = @$entry;
        if ( $kind eq 'number' ) {
            _fail('number validator must use bound pairs; use gt/gte/lt/lte')
              unless ref($v) eq 'ARRAY' && @$v;
            for my $p (@$v) {
                _fail('unsupported number validator; use gt/gte/lt/lte')
                  unless ref($p) eq 'ARRAY'
                  && @$p == 2
                  && exists $number{ $p->[0] };
                push @rules, { $number{ $p->[0] } => $p->[1] };
            }
        }
        elsif ( $kind eq 'length' ) {
            _fail('length validator must use bound pairs; use length')
              unless ref($v) eq 'ARRAY';
            my %bounds;
            for my $p (@$v) {
                _fail('unsupported length validator; use length {min,max,is}')
                  unless ref($p) eq 'ARRAY'
                  && @$p == 2
                  && $p->[0] =~ /\A(?:min|max|is)\z/;
                _fail('duplicate length bound; use one length rule')
                  if exists $bounds{ $p->[0] };
                $bounds{ $p->[0] } = $p->[1];
            }
            push @rules, { length => \%bounds };
        }
        elsif ( $kind eq 'format' ) {
            _object( $v, 'format validator' );
            _keys( $v, qw(source opts) );
            _fail('format flags are unsupported; use pattern with ascii_v1')
              unless !exists( $v->{opts} )
              || (
                ref( $v->{opts} ) eq 'ARRAY'
                ? !@{ $v->{opts} }
                : defined( $v->{opts} )
                && $v->{opts} eq ''
              );
            push @rules, { pattern => $v->{source} };
        }
        elsif ( $kind eq 'inclusion' || $kind eq 'exclusion' ) {
            push @rules,
              { ( $kind eq 'inclusion' ? 'one_of' : 'not_one_of' ) => $v };
        }
        else {
            my %replace = (
                confirmation  => 'equals_field',
                required_if   => 'when',
                forbidden_if  => 'when with absent',
                conditional   => 'when',
                compare       => 'compare_field',
                acceptance    => 'eq true',
                validate_with =>
                  'supported field rules or authoritative evidence',
                module => 'supported field rules or authoritative evidence'
            );
            _fail( 'unsupported validator; use '
                  . ( $replace{$kind} // 'field rules' ) );
        }
    }
    return \@rules;
}

# Returns an independent lowered Domain and nonsemantic origin metadata. Only
# rules, writes and actions are changed: with shared => 1 the rest of the result
# is the given Domain's own.
sub lower {
    my ( $class, $given, %options ) = @_;
    require Selecto::Domain;
    my $publication = delete $options{publication};
    my $raw = $publication
      ? Selecto::Domain::Publication::_clone_with_rules( $given, %options )
      : Selecto::Domain::_clone_with_rules( $given, %options );
    _object( $raw, 'domain' );
    my $writes = $raw->{writes} // {};
    _object( $writes, 'writes' );
    _fail(
'writes.validations is not enforced; use field rules with when or compare_field'
    ) if exists $writes->{validations};
    if ( exists $writes->{constraints} ) {
        _fail(
'list writes.constraints is not enforced; use field rules (count, unique_by, all/any)'
        ) if ref( $writes->{constraints} ) eq 'ARRAY';
        _object( $writes->{constraints}, 'writes.constraints' );
        _fail(
'unenforced writes constraint; use field rules or constraints.foreign_keys/optimistic_lock'
          )
          if grep {
                 $_ ne 'foreign_keys'
              && $_ ne 'composite_keys'
              && $_ ne 'optimistic_lock'
          }
          keys %{ $writes->{constraints} };
    }
    if ( ref( $writes->{constraints} ) eq 'HASH'
        && exists( $writes->{constraints}{optimistic_lock} ) )
    {
        my $lock = $writes->{constraints}{optimistic_lock};
        _object( $lock, 'optimistic_lock' );
        _keys( $lock, 'field' );
        my $revision = $writes->{row_revision};
        my $column =
          ref($revision) eq 'HASH'
          ? (
            $revision->{column} // (
                ref( $revision->{columns} ) eq 'ARRAY'
                  && @{ $revision->{columns} } == 1
                ? $revision->{columns}[0]
                : undef
            )
          )
          : undef;
        _fail(
'constraints.optimistic_lock is not enforced alone; use required writes.row_revision on the same column'
          )
          unless defined( $lock->{field} )
          && !ref( $lock->{field} )
          && defined($column)
          && !ref($column)
          && $lock->{field} eq $column
          && JSON::PP::is_bool( $revision->{required} )
          && $revision->{required};
    }
    my $rules_invalid =
      exists( $raw->{rules} ) && ref( $raw->{rules} ) ne 'HASH';
    my $rules =
       !$rules_invalid && defined( $raw->{rules} )
      ? $raw->{rules}
      : {
        schema      => 'selecto.data_rules.v1',
        definitions => {},
        normalizers => {},
        bindings    => {}
      };
    my %source_paths;
    my %origins =
      ref( $rules->{bindings} ) eq 'HASH'
      ? map { $_ => 'top-level' } keys %{ $rules->{bindings} }
      : ();
    my @locations;
    for my $kind (qw(fields relationships)) {
        my $specs = $writes->{$kind} // {};
        next unless ref($specs) eq 'HASH';
        push @locations, map { [ $_, $specs->{$_}, 'candidate', undef, $kind ] }
          sort keys %$specs;
    }
    my $actions = $raw->{actions} // {};
    _object( $actions, 'actions' );
    for my $action ( sort keys %$actions ) {
        _validation_entry(
            sub {
                Selecto::Error->throw(
                    'invalid_domain',
                    'action declaration must be an object',
                    { path => [] }
                ) unless ref( $actions->{$action} ) eq 'HASH';
                my $inputs = $actions->{$action}{inputs} // {};
                _object( $inputs, 'action inputs' );
                push @locations, map {
                    [
                        "$action.$_",   $inputs->{$_},
                        'action_input', $action,
                        'inputs',       $_
                    ]
                } sort keys %$inputs;
                if ( ref( $actions->{$action}{groups} ) eq 'HASH' ) {
                    for my $gname ( sort keys %{ $actions->{$action}{groups} } )
                    {
                        my $g = $actions->{$action}{groups}{$gname};
                        next
                          unless ref($g) eq 'HASH'
                          && ref( $g->{inputs} ) eq 'HASH';
                        push @locations, map {
                            [
                                "$action.$gname.$_", $g->{inputs}{$_},
                                'action_input',      $action,
                                'inputs',            $_
                            ]
                        } sort keys %{ $g->{inputs} };
                    }
                }
            },
            [ 'actions', $action, 'inputs' ]
        );
    }
    my $changed = 0;
    for my $loc (@locations) {
        _validation_entry(
            sub {
                my ( $prefix, $spec, $stage, $action, $kind, $input ) = @$loc;
                return unless ref($spec) eq 'HASH';
                my @location_path =
                  defined($action)
                  ? ( 'actions', $action, 'inputs', $input )
                  : ( 'writes', $kind, $prefix );
                if ( $kind eq 'fields' ) {
                    for my $mask (qw(required_on forbidden_on)) {
                        next unless exists $spec->{$mask};
                        my $ops = $spec->{$mask};
                        Selecto::Error->throw(
                            'invalid_write_field_operation',
'field operation masks accept insert, update and upsert only',
                            { path => [ 'writes', 'fields', $prefix, $mask ] }
                          )
                          unless ref($ops) eq 'ARRAY' && !grep {
                                !defined($_)
                              || ref($_)
                              || !/\A(?:insert|update|upsert)\z/
                          } @$ops;
                    }
                }
                if ( $kind eq 'relationships' ) {
                    if (
                        (
                            JSON::PP::is_bool( $spec->{host_persisted} )
                            && ${ $spec->{host_persisted} }
                        )
                        || (   defined( $spec->{host_persisted} )
                            && !ref( $spec->{host_persisted} )
                            && "$spec->{host_persisted}" eq '1' )
                      )
                    {
                        my $has_writable =
                          ( JSON::PP::is_bool( $spec->{writable} )
                              && ${ $spec->{writable} } )
                          || ( defined( $spec->{writable} )
                            && !ref( $spec->{writable} )
                            && "$spec->{writable}" eq '1' )
                          || ( JSON::PP::is_bool( $spec->{enabled} )
                            && ${ $spec->{enabled} } )
                          || ( defined( $spec->{enabled} )
                            && !ref( $spec->{enabled} )
                            && "$spec->{enabled}" eq '1' )
                          || defined( $spec->{write} )
                          || ( ref( $spec->{allowed_ops} ) eq 'ARRAY'
                            && @{ $spec->{allowed_ops} } );
                        Selecto::Error->throw(
                            'invalid_write_relationship_option',
'host_persisted relationship cannot enable native nested writes',
                            { path => [ 'writes', 'relationships', $prefix ] }
                        ) if $has_writable;
                    }
                    my $write = $spec->{write} // {};
                    for my $options ( $spec, $write ) {
                        _fail('relationship write options must be an object')
                          unless ref($options) eq 'HASH';
                        for my $bound (qw(min_items max_items)) {
                            next unless exists $options->{$bound};
                            my $raw_bound = $options->{$bound};
                            _fail(
'relationship item bounds must be nonnegative integers'
                              )
                              unless defined($raw_bound)
                              && !ref($raw_bound)
                              && "$raw_bound" =~ /\A[0-9]{1,9}\z/;
                        }
                        next unless exists $options->{unique_by};
                        my $groups = $options->{unique_by};
                        my $source = $spec->{domain}{source} // {};
                        my %fields =
                          map { $_ => 1 } @{ $source->{fields} // [] };
                        $fields{$_} = 1 for keys %{ $source->{columns} // {} };
                        _fail(
'relationship unique_by requires declared child field groups; use relationship rules with unique_by'
                          )
                          unless ref($groups) eq 'ARRAY' && @$groups && !grep {
                            ref($_) ne 'ARRAY' || !@$_ || grep {
                                    !defined($_)
                                  || ref($_)
                                  || !/\A[A-Za-z_][A-Za-z0-9_]*\z/
                                  || !$fields{$_}
                            } @$_
                          } @$groups;
                    }
                    my $min = $write->{min_items} // $spec->{min_items} // 0;
                    require Selecto::Write::Policy;
                    $min = 1
                      if Selecto::Write::Policy::_relationship_required($spec)
                      && $min < 1;
                    my $max = $write->{max_items} // $spec->{max_items};
                    _fail('relationship item bounds are inconsistent')
                      if defined($max) && $max < $min;
                }
                _fail(
'field validations is unsupported; use rules (validators is the deprecated alias)'
                ) if exists $spec->{validations};
                Selecto::Error->throw( 'invalid_field_rules',
                    'field constraints is not enforced; use field rules' )
                  if exists $spec->{constraints};
                Selecto::Error->throw(
                    'unsupported_write_field_validation',
                    'null validators is unsupported; use rules'
                  )
                  if exists( $spec->{validators} )
                  && !defined( $spec->{validators} );
                return
                     unless exists( $spec->{rules} )
                  || exists( $spec->{normalize} )
                  || exists( $spec->{validators} );
                _fail(
'relationship normalize is unsupported; put normalize on child fields'
                ) if $kind eq 'relationships' && exists $spec->{normalize};
                _fail('validators is only a write-field alias; use rules')
                  if $kind ne 'fields' && exists $spec->{validators};
                my $entries = delete( $spec->{rules} ) // [];
                _fail('rules must be an array') unless ref($entries) eq 'ARRAY';
                my @entries = map { [ $_, 'field rule' ] } @$entries;
                push @entries,
                  map { [ $_, 'validator alias' ] }
                  @{ _aliases( delete $spec->{validators} ) }
                  if exists $spec->{validators};
                my $steps =
                  exists( $spec->{normalize} )
                  ? _steps( delete $spec->{normalize} )
                  : undef;

        # Normalization is a location declaration, independent of the masks
        # and stages of sibling predicates. Only this generated binding owns it.
                if ($steps) {
                    push @entries,
                      [
                        {
                            any => [
                                { present => JSON::PP::true },
                                { absent  => JSON::PP::true }
                            ],
                            id => "$prefix.normalize"
                        },
                        'field rule',
                        1
                      ];
                }
                my $normalizer_id = "$prefix.normalize";
                if ($steps) {
                    _fail(
"duplicate normalizer id $normalizer_id; use a top-level normalizer binding"
                    ) if exists $rules->{normalizers}{$normalizer_id};
                    $rules->{normalizers}{$normalizer_id} =
                      { version => 1, steps => $steps };
                }
                for my $entry_index ( 0 .. $#entries ) {
                    my $entry = $entries[$entry_index];
                    my ( $source_rule, $source_origin, $source_pipeline ) =
                      @$entry;
                    my $source_path = [
                        @location_path,
                        $source_pipeline                      ? ('normalize')
                        : $source_origin eq 'validator alias' ? ('validators')
                        :   ( 'rules', $entry_index )
                    ];
                    _validation_entry(
                        sub {
                            my ( $rule, $origin, $pipeline ) = @$entry;
                            my ( $test, $check ) = $class->test($rule);
                            my $id = $rule->{id} // "$prefix.$check";
                            _fail('field rule id must be a nonempty string')
                              unless defined($id)
                              && !ref($id)
                              && Selecto::RuleTest::kind($id) eq 'text'
                              && length($id);
                            _fail(
                                "duplicate rule id $id; supply an explicit id")
                              if exists( $rules->{bindings}{$id} )
                              || exists( $rules->{definitions}{$id} );
                            my $scope = $rule->{stage} // $stage;
                            _fail(
'action inputs require action_input stage; write fields cannot use action_input'
                              )
                              if ( $scope eq 'action_input' ) !=
                              ( $stage eq 'action_input' );
                            _fail(
'on must be a nonempty array of operations; delete requires explicit inclusion'
                              )
                              if exists( $rule->{on} )
                              && ( ref( $rule->{on} ) ne 'ARRAY'
                                || !@{ $rule->{on} } );
                            my $version = $rule->{version} // 1;
                            Selecto::DataRules::_positive($version)
                              if Selecto::Validation::Collector->current;
                            my $operations = $rule->{on}
                              // [qw(insert update upsert)];

                            if ( defined $action ) {
                                my $act = $actions->{$action};
                                my ($operation) = grep { exists $act->{$_} }
                                  qw(insert update upsert delete host events);
                                if (  !defined($operation)
                                    && ref( $act->{cases} ) eq 'ARRAY'
                                    && @{ $act->{cases} } )
                                {
                                    ($operation) =
                                      grep { exists $act->{cases}[0]{$_} }
                                      qw(insert update upsert delete host events);
                                }
                                $operation //=
                                  ref( $act->{execution} ) eq 'HASH'
                                  ? $act->{execution}{operation}
                                  : undef;
                                _fail(
'action input rules require an action operation (insert, update, upsert, delete, host, or events)'
                                  )
                                  unless defined($operation)
                                  && !ref($operation)
                                  && $operation =~
/\A(?:insert|update|upsert|delete|host|events)\z/;
                                Selecto::Error->throw( 'rule_never_applies',
"action $action input rule excludes operation $operation"
                                  )
                                  if exists( $rule->{on} )
                                  && !grep { $_ eq $operation } @$operations;
                                $operations = [$operation]
                                  unless exists $rule->{on};
                            }
                            elsif ( $kind eq 'fields' ) {
                                my $insert = $spec->{insertable} // 0;
                                my $update = ( $spec->{updatable} // 0 )
                                  && !$spec->{immutable};
                                ( $insert, $update ) = ( 0, 0 )
                                  if $spec->{server_managed};
                                my %writable = (
                                    insert => $insert,
                                    update => $update,
                                    upsert => ( $insert || $update )
                                );
                                $writable{$_} = 0
                                  for @{ $spec->{forbidden_on} // [] };
                                Selecto::Error->throw( 'rule_never_applies',
"field $prefix rule has no writable operation"
                                  )
                                  if exists( $rule->{on} )
                                  && !grep { $writable{$_} } @$operations;
                            }
                            $rules->{definitions}{$id} =
                              { version => $version, test => $test };

                            if ( exists $rule->{message} ) {
                                _fail('field rule message must be a string')
                                  unless defined( $rule->{message} )
                                  && !ref( $rule->{message} )
                                  && Selecto::RuleTest::kind( $rule->{message} )
                                  eq 'text';
                                $rules->{definitions}{$id}{message} =
                                  { default => $rule->{message} };
                            }
                            $rules->{bindings}{$id} = {
                                subject => {
                                    scope => $scope,
                                    path  => [ $input // $prefix ],
                                    defined($action) ? ( action => $action )
                                    : ()
                                },
                                operations => $operations,
                                rule => { id => $id, version => $version },
                                enforcement => $rule->{enforcement}
                                  // 'required',
                                $pipeline
                                ? ( normalizer =>
                                      { id => $normalizer_id, version => 1 } )
                                : (),
                                exists( $rule->{when} )
                                ? ( condition =>
                                      $class->_condition( $rule->{when} ) )
                                : ()
                            };
                            $origins{$id}      = $origin;
                            $source_paths{$id} = $source_path;
                            $changed           = 1;
                        },
                        $source_path
                    );
                }
            },
            [
                defined( $loc->[3] )
                ? ( 'actions', $loc->[3], 'inputs', $loc->[5] )
                : ( 'writes', $loc->[4], $loc->[0] )
            ]
        );
    }
    $raw->{rules} = $rules
      if !$rules_invalid && ( $changed || exists $raw->{rules} );
    if ( $changed || exists $raw->{rules} ) {
        my $candidate = $rules_invalid ? $raw->{rules} : $rules;
        my $parsed =
          _validation_entry( sub { Selecto::DataRules->parse($candidate) },
            ['rules'] );
        $raw->{rules} = $parsed->{raw} if $parsed;
    }

    # Publication children have already been checked at their own authored
    # paths by load_nested_domains. Lower them when their own engine loads
    # them. Recursing here would lower twice and attribute errors to the root.
    # A v3 document instead contains compiled child records.

    if ( !$publication && ref( $writes->{relationships} ) eq 'HASH' ) {
        for my $rel ( sort keys %{ $writes->{relationships} } ) {
            my $rspec = $writes->{relationships}{$rel};
            next
              unless ref($rspec) eq 'HASH' && ref( $rspec->{domain} ) eq 'HASH';
            my ($child_lowered) =
              $class->lower( $rspec->{domain}, shared => 1 );
            $rspec->{domain} = $child_lowered;
        }
    }
    $SOURCE_PATHS{$raw} = \%source_paths;
    return ( $raw, \%origins );
}

1;

__END__







=head1 NAME







Selecto::FieldRules - lower field-local authoring into portable Data Rules







=head1 DESCRIPTION







C<lower($domain_hash)> returns an independent lowered Domain and a separate



binding-origin map. Native Domain loading and portable contract compilation



call this pass before admission. C<test($short_rule)> builds a canonical test;



all exact-number, pattern and resource admission remains in L<Selecto::RuleTest>.







Application authors normally use L<Selecto::Domain::DSL/field_rule>,



C<relationship_rule>, C<input_rule>, C<normalize_field> and C<normalize_input>.



See F<docs/field-rules-authoring.md>
for locations, defaults, stable IDs, failed-only authored messages, pending
obligations and rejected legacy forms.







=cut
