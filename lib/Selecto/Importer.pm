package Selecto::Importer;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;

use Mojo::Base -base, -signatures;
use Digest::SHA              qw(sha256_hex);
use Encode                   qw(decode encode FB_CROAK LEAVE_SRC);
use JSON::PP                 ();
use Cpanel::JSON::XS         ();
use Scalar::Util             qw(blessed);
use Text::CSV                ();
use Selecto::DateShortcut    ();
use Selecto::Domain          ();
use Selecto::Error           ();
use Selecto::Limits          ();
use Selecto::OperationBudget ();
use bytes                    ();

has 'domain';
has limits         => sub { Selecto::Limits->new };
has max_file_bytes => sub { $_[0]->limits->get('max_file_bytes') };
has max_total_decoded_bytes =>
  sub { $_[0]->limits->get('max_total_decoded_bytes') };
has max_total_cells => sub { $_[0]->limits->get('max_total_cells') };
has max_columns     => 200;
has max_rows        => 50_000;
has max_sample_rows => 25;
has max_cell_bytes  => 1_048_576;

sub new ( $class, @args ) {
    my $self = $class->SUPER::new(@args);
    Selecto::Error->throw( 'invalid_importer',
        'limits must be a Selecto::Limits' )
      unless blessed( $self->limits ) && $self->limits->isa('Selecto::Limits');
    Selecto::Error->throw( 'invalid_importer',
        'importer requires a Selecto domain' )
      unless blessed( $self->domain ) && $self->domain->isa('Selecto::Domain');
    for my $name (
        qw(max_columns max_rows max_sample_rows max_cell_bytes max_file_bytes max_total_decoded_bytes max_total_cells)
      )
    {
        my $value = $self->$name;
        Selecto::Error->throw( 'invalid_importer',
            "$name must be a positive integer" )
          unless defined($value)
          && !ref($value)
          && "$value" =~ /\A[1-9][0-9]*\z/;
        $self->$name( 0 + $value );
    }
    $self->_contract;
    return $self;
}

sub contract ($self) { return _clone( $self->_contract ); }

# A request-scoped domain can carry a required visibility predicate.  That
# predicate is vital for query/write authorization but is not part of the
# portable importer configuration authored in the browser.  Prefer the
# canonical, published fingerprint when the domain has one.
sub domain_fingerprint ($self) {
    my $contract = $self->domain->contract;
    return $contract->{domain_fingerprint}
      if ref($contract) eq 'HASH'
      && defined( $contract->{domain_fingerprint} )
      && !ref( $contract->{domain_fingerprint} )
      && length( $contract->{domain_fingerprint} );
    return $self->domain->fingerprint;
}

sub inspect_csv ( $self, $content, %options ) {
    Selecto::Error->throw( 'invalid_import_file',
        'CSV content must be a scalar' )
      if !defined($content) || ref($content);
    Selecto::Error->throw(
        'import_file_limit_exceeded',
        'Import file exceeds its byte limit',
        { maximum_bytes => $self->max_file_bytes }
      )
      if do { use bytes; length($content) }
      > $self->max_file_bytes;
    my $bytes = eval {
            utf8::is_utf8($content)
          ? encode( 'UTF-8', "$content", FB_CROAK )
          : "$content";
    };
    Selecto::Error->throw( 'invalid_import_file', 'CSV content must be UTF-8' )
      if $@ || !eval { decode( 'UTF-8', "$bytes", FB_CROAK ); 1 };
    my $delimiter = $options{delimiter} // ',';
    Selecto::Error->throw( 'invalid_import_file',
        'CSV delimiter must be one character' )
      if ref($delimiter) || length($delimiter) != 1;
    my $header = exists( $options{header} ) ? $options{header} : 1;
    Selecto::Error->throw( 'invalid_import_file',
        'CSV header setting must be boolean' )
      if ref($header);

    my $csv = Text::CSV->new(
        {
            binary           => 1,
            auto_diag        => 0,
            sep_char         => $delimiter,
            allow_whitespace => 0,
        }
      )
      or Selecto::Error->throw( 'invalid_import_file',
        'CSV parser could not be initialized' );
    open my $fh, '<:encoding(UTF-8)',
      \$bytes
      or Selecto::Error->throw( 'invalid_import_file',
        'CSV content cannot be read' );

    my ( @columns, @rows );
    my ( $record_number, $total_bytes, $total_cells ) = ( 0, 0, 0 );
    while ( my $row = $csv->getline($fh) ) {
        $record_number++;
        Selecto::Error->throw(
            'import_column_limit_exceeded',
            'Import file has too many columns',
            {
                maximum => $self->max_columns,
                columns => scalar(@$row),
            }
        ) if @$row > $self->max_columns;
        $total_cells += @$row;
        Selecto::Error->throw(
            'import_total_cell_limit_exceeded',
            'Import file has too many cells',
            { maximum => $self->max_total_cells }
        ) if $total_cells > $self->max_total_cells;
        for my $index ( 0 .. $#$row ) {
            next unless defined $row->[$index];
            my $cell_bytes = bytes::length( $row->[$index] );
            $total_bytes += $cell_bytes;
            Selecto::Error->throw(
                'import_decoded_limit_exceeded',
                'Import decoded cells exceed their byte limit',
                { maximum_bytes => $self->max_total_decoded_bytes }
            ) if $total_bytes > $self->max_total_decoded_bytes;
            Selecto::Error->throw(
                'import_cell_limit_exceeded',
                'Import file contains a cell that is too large',
                {
                    maximum_bytes => $self->max_cell_bytes,
                    row           => $record_number,
                    column        => $index + 1,
                }
            ) if $cell_bytes > $self->max_cell_bytes;
        }
        if ( $record_number == 1 ) {
            my @headers =
              $header
              ? map { defined($_) ? "$_" : '' } @$row
              : map { 'Column ' . ( $_ + 1 ) } 0 .. $#$row;
            my %occurrences;
            @columns = map {
                my $label = $headers[$_] // '';
                $occurrences{ lc $label }++;
                {
                    id         => 'c' . ( $_ + 1 ),
                    ordinal    => $_ + 1,
                    header     => $label,
                    occurrence => $occurrences{ lc $label },
                    label      => length($label)
                    ? $label
                      . (
                        $occurrences{ lc $label } > 1
                        ? ' #' . $occurrences{ lc $label }
                        : ''
                      )
                    : 'Column ' . ( $_ + 1 )
                };
            } 0 .. $#headers;
            next if $header;
        }
        Selecto::Error->throw(
            'import_row_limit_exceeded',
            'Import file has too many rows',
            {
                maximum => $self->max_rows,
            }
        ) if @rows >= $self->max_rows;
        my %values = map { $_->{id} => $row->[ $_->{ordinal} - 1 ] } @columns;
        push @rows,
          {
            row_number    => scalar(@rows) + 1,
            physical_line => $csv->record_number,
            values        => \%values
          };
    }
    my ( $code, $message, $position, $record, $field ) = $csv->error_diag;
    if ( defined($code) && $code != 0 && $code != 2012 ) {
        Selecto::Error->throw(
            'import_parser_error',
            'CSV parsing failed',
            {
                parser        => 'Text::CSV',
                code          => "$code",
                message       => "$message",
                physical_line => $record,
                defined($field) ? ( field => $field ) : (),
            }
        );
    }
    Selecto::Error->throw( 'import_file_empty', 'Import file has no rows' )
      unless $record_number;

    return {
        format      => 'csv',
        delimiter   => $delimiter,
        header      => $header ? JSON::PP::true : JSON::PP::false,
        sha256      => 'sha256:' . sha256_hex($bytes),
        columns     => \@columns,
        rows        => \@rows,
        sample_rows => [
            @rows[
              0 .. (
                    $#rows < $self->max_sample_rows - 1
                  ? $#rows
                  : $self->max_sample_rows - 1
              )
            ]
        ],
        row_count => scalar(@rows),
    };
}

sub normalize_configuration ( $self, $configuration, %options ) {
    _object( $configuration, 'import configuration' );
    my $budget = Selecto::OperationBudget->new(
        limits => $self->limits,
        code   => 'import_configuration_limit_exceeded'
    );
    $budget->check_tree( $configuration, label => 'import configuration' );
    _reject_unknown(
        $configuration,
        [
            qw(
              config_version domain_fingerprint upload_id profile parser rows mappings actions match idempotency errors parameters
            )
        ],
        'import configuration'
    );
    my $contract    = $self->_contract;
    my $fingerprint = $self->domain_fingerprint;
    Selecto::Error->throw(
        'import_domain_changed',
        'Import configuration does not match the current domain',
        {
            expected => $fingerprint,
            received => $configuration->{domain_fingerprint},
        }
      )
      if defined( $configuration->{domain_fingerprint} )
      && $configuration->{domain_fingerprint} ne $fingerprint;
    Selecto::Error->throw( 'invalid_import_configuration',
        'config_version must be 1' )
      unless ( $configuration->{config_version} // 1 ) == 1;
    my $columns = $options{columns} // [];
    Selecto::Error->throw( 'invalid_import_configuration',
        'columns must be an array' )
      unless ref($columns) eq 'ARRAY';
    my %columns = map { $_->{id} => $_ }
      grep { ref($_) eq 'HASH' && defined( $_->{id} ) } @$columns;

    my $mappings = $configuration->{mappings} // [];
    Selecto::Error->throw( 'invalid_import_configuration',
        'mappings must be an array' )
      unless ref($mappings) eq 'ARRAY';
    my %fields = %{ $contract->{fields} };
    my %mapped;
    my @normalized;
    for my $mapping (@$mappings) {
        _object( $mapping, 'import mapping' );
        _reject_unknown(
            $mapping,
            [qw(target source transforms blank_policy)],
            'import mapping'
        );
        my $target = _string( $mapping->{target}, 'import mapping target' );
        Selecto::Error->throw(
            'import_field_not_enabled',
            "Field $target is not enabled for importing",
            { field => $target }
        ) unless exists $fields{$target};
        Selecto::Error->throw(
            'invalid_import_configuration',
            "Field $target is mapped more than once",
            { field => $target }
        ) if $mapped{$target}++;
        _object( $mapping->{source}, "import mapping $target source" );
        _reject_unknown(
            $mapping->{source},
            [qw(kind column_id value name)],
            "import mapping $target source"
        );
        my $kind = _string( $mapping->{source}{kind},
            "import mapping $target source kind" );
        my %allowed_sources =
          map { $_ => 1 } @{ $fields{$target}{sources} // [] };
        Selecto::Error->throw(
            'import_source_not_allowed',
            "Source $kind is not allowed for $target",
            {
                field  => $target,
                source => $kind,
            }
        ) unless $allowed_sources{$kind};
        my %source = ( kind => $kind );

        if ( $kind eq 'column' ) {
            my $column_id = _string(
                $mapping->{source}{column_id},
                "import mapping $target column_id"
            );
            Selecto::Error->throw(
                'import_column_missing',
                "Column $column_id is not present in this upload",
                {
                    field     => $target,
                    column_id => $column_id,
                }
            ) unless exists $columns{$column_id};
            $source{column_id} = $column_id;
        }
        elsif ( $kind eq 'static' ) {
            Selecto::Error->throw( 'invalid_import_configuration',
                "Static source for $target requires value" )
              unless exists $mapping->{source}{value};
            _charge_value( $budget, $mapping->{source}{value} );
            $source{value} = _clone( $mapping->{source}{value} );
        }
        elsif ( $kind eq 'parameter' ) {
            $source{name} = _string( $mapping->{source}{name},
                "import mapping $target parameter name" );
        }
        elsif ( $kind eq 'trusted' ) {
            $source{name} = $fields{$target}{trusted_provider};
            Selecto::Error->throw( 'invalid_import_contract',
                "Trusted source $target has no provider" )
              unless defined( $source{name} ) && length( $source{name} );
        }
        else {
            Selecto::Error->throw(
                'invalid_import_configuration',
                "Unknown import source $kind",
                { field => $target }
            );
        }
        my $transforms = $mapping->{transforms} // [];
        Selecto::Error->throw( 'invalid_import_configuration',
            "Transforms for $target must be an array" )
          unless ref($transforms) eq 'ARRAY';
        my %allowed_transforms =
          map { $_ => 1 } @{ $fields{$target}{transforms} // [] };
        for my $transform (@$transforms) {
            Selecto::Error->throw(
                'import_transform_not_allowed',
                "Transform $transform is not allowed for $target",
                {
                    field     => $target,
                    transform => $transform,
                }
              )
              unless defined($transform)
              && !ref($transform)
              && $allowed_transforms{$transform};
        }
        my $blank_policy = $mapping->{blank_policy}
          // $fields{$target}{blank_policy} // 'omit';
        Selecto::Error->throw(
            'invalid_import_configuration',
            "Invalid blank policy for $target",
            { field => $target }
        ) unless $blank_policy =~ /\A(?:omit|empty|null|error)\z/;
        push @normalized,
          {
            target       => $target,
            source       => \%source,
            transforms   => [@$transforms],
            blank_policy => $blank_policy,
          };
    }
    my $actions = $configuration->{actions} // [];
    Selecto::Error->throw( 'invalid_import_configuration',
        'import actions must be an array' )
      unless ref($actions) eq 'ARRAY';
    my %published_actions = %{ $contract->{actions} // {} };
    my %mapped_actions;
    my @normalized_actions;
    for my $configured (@$actions) {
        _object( $configured, 'import action' );
        _reject_unknown( $configured, [qw(action inputs)], 'import action' );
        my $action_id = _string( $configured->{action}, 'import action id' );
        Selecto::Error->throw(
            'import_action_not_enabled',
            "Action $action_id is not enabled for importing",
            { action => $action_id }
        ) unless exists $published_actions{$action_id};
        Selecto::Error->throw(
            'invalid_import_configuration',
            "Action $action_id is configured more than once",
            { action => $action_id }
        ) if $mapped_actions{$action_id}++;
        my $inputs = $configured->{inputs};
        _object( $inputs, "import action $action_id inputs" );
        my %input_specs = %{ $published_actions{$action_id}{inputs} };
        my %normalized_inputs;

        for my $name ( keys %$inputs ) {
            Selecto::Error->throw(
                'import_action_input_not_enabled',
                "Action input $action_id.$name is not enabled for importing",
                {
                    action => $action_id,
                    input  => $name,
                }
            ) unless exists $input_specs{$name};
            my $mapping = $inputs->{$name};
            _object( $mapping, "import action $action_id input $name" );
            _reject_unknown(
                $mapping,
                [qw(source transforms blank_policy)],
                "import action $action_id input $name"
            );
            _object( $mapping->{source},
                "import action $action_id input $name source" );
            _reject_unknown(
                $mapping->{source},
                [qw(kind column_id value name)],
                "import action $action_id input $name source"
            );
            my $kind = _string( $mapping->{source}{kind},
                "import action $action_id input $name source kind" );
            my %allowed_sources =
              map { $_ => 1 } @{ $input_specs{$name}{sources} // [] };
            Selecto::Error->throw(
                'import_source_not_allowed',
                "Source $kind is not allowed for action $action_id input $name",
                {
                    action => $action_id,
                    input  => $name,
                    source => $kind,
                }
            ) unless $allowed_sources{$kind};
            my %source = ( kind => $kind );

            if ( $kind eq 'column' ) {
                my $column_id = _string( $mapping->{source}{column_id},
                    "import action $action_id input $name column_id" );
                Selecto::Error->throw(
                    'import_column_missing',
                    "Column $column_id is not present in this upload",
                    {
                        action    => $action_id,
                        input     => $name,
                        column_id => $column_id,
                    }
                ) unless exists $columns{$column_id};
                $source{column_id} = $column_id;
            }
            elsif ( $kind eq 'static' ) {
                Selecto::Error->throw( 'invalid_import_configuration',
"Static source for action $action_id input $name requires value"
                ) unless exists $mapping->{source}{value};
                _charge_value( $budget, $mapping->{source}{value} );
                $source{value} = _clone( $mapping->{source}{value} );
            }
            elsif ( $kind eq 'parameter' ) {
                $source{name} = _string( $mapping->{source}{name},
                    "import action $action_id input $name parameter name" );
            }
            elsif ( $kind eq 'trusted' ) {
                $source{name} = $input_specs{$name}{trusted_provider};
                Selecto::Error->throw( 'invalid_import_contract',
                    "Trusted action input $action_id.$name has no provider" )
                  unless defined( $source{name} ) && length( $source{name} );
            }
            my $transforms = $mapping->{transforms} // [];
            Selecto::Error->throw( 'invalid_import_configuration',
                "Transforms for action $action_id input $name must be an array"
            ) unless ref($transforms) eq 'ARRAY';
            my %allowed_transforms =
              map { $_ => 1 } @{ $input_specs{$name}{transforms} // [] };
            for my $transform (@$transforms) {
                Selecto::Error->throw(
                    'import_transform_not_allowed',
"Transform $transform is not allowed for action $action_id input $name",
                    {
                        action    => $action_id,
                        input     => $name,
                        transform => $transform,
                    }
                  )
                  unless defined($transform)
                  && !ref($transform)
                  && $allowed_transforms{$transform};
            }
            my $blank_policy = $mapping->{blank_policy}
              // $input_specs{$name}{blank_policy} // 'omit';
            Selecto::Error->throw( 'invalid_import_configuration',
                "Invalid blank policy for action $action_id input $name" )
              unless $blank_policy =~ /\A(?:omit|empty|null|error)\z/;
            $normalized_inputs{$name} = {
                source       => \%source,
                transforms   => [@$transforms],
                blank_policy => $blank_policy,
            };
        }
        for my $name ( keys %input_specs ) {
            next unless $input_specs{$name}{required};
            Selecto::Error->throw(
                'import_action_input_missing',
                "Action $action_id requires input $name",
                {
                    action => $action_id,
                    input  => $name,
                }
            ) unless exists $normalized_inputs{$name};
        }
        push @normalized_actions,
          { action => $action_id, inputs => \%normalized_inputs };
    }
    my $match = $configuration->{match} // {};
    _object( $match, 'import match' );
    _reject_unknown( $match, [qw(key_set on_match on_missing)],
        'import match' );
    my $key_set_id = _string( $match->{key_set}, 'import key_set' );
    my ($key_set) = grep { $_->{id} eq $key_set_id } @{ $contract->{key_sets} };
    Selecto::Error->throw(
        'import_key_set_not_found',
        "Key set $key_set_id is not published",
        { key_set => $key_set_id }
    ) unless $key_set;
    my $on_match   = $match->{on_match}   // $key_set->{default_on_match};
    my $on_missing = $match->{on_missing} // $key_set->{default_on_missing};
    _choice( $on_match,   $key_set->{allowed_on_match},   'on_match' );
    _choice( $on_missing, $key_set->{allowed_on_missing}, 'on_missing' );
    my $rows = $configuration->{rows} // {};
    _object( $rows, 'import rows' );
    _reject_unknown( $rows, [qw(start end)], 'import rows' );
    my $start =
      exists( $rows->{start} )
      ? _positive_integer( $rows->{start}, 'import rows start' )
      : 1;
    my $end =
      exists( $rows->{end} )
      ? _positive_integer( $rows->{end}, 'import rows end' )
      : undef;
    Selecto::Error->throw(
        'invalid_import_configuration',
        'import row end must not precede start'
    ) if defined($end) && $end < $start;
    _object( $configuration->{parameters}, 'import parameters' )
      if exists $configuration->{parameters};
    _charge_value( $budget, $_ )
      for values %{ $configuration->{parameters} // {} };
    return {
        config_version     => 1,
        domain_fingerprint => $fingerprint,
        (
            defined( $configuration->{upload_id} )
            ? ( upload_id =>
                  _string( $configuration->{upload_id}, 'upload_id' ) )
            : ()
        ),
        mappings => \@normalized,
        actions  => \@normalized_actions,
        match    => {
            key_set    => $key_set_id,
            on_match   => $on_match,
            on_missing => $on_missing
        },
        rows       => { start => $start, defined($end) ? ( end => $end ) : () },
        parameters => _clone( $configuration->{parameters} // {} ),
        idempotency =>
          _normalize_idempotency( $configuration->{idempotency}, $contract ),
        errors => _normalize_errors( $configuration->{errors} ),
    };
}

sub preview_rows ( $self, $inspection, $configuration, %options ) {
    _object( $inspection, 'import inspection' );
    Selecto::Error->throw( 'invalid_import_configuration',
        'inspection rows must be an array' )
      unless ref( $inspection->{rows} // [] ) eq 'ARRAY';
    Selecto::Error->throw( 'import_row_limit_exceeded',
        'Import preview has too many source rows' )
      if @{ $inspection->{rows} // [] } > $self->max_rows;
    Selecto::OperationBudget->new(
        limits => $self->limits,
        code   => 'import_preview_limit_exceeded'
    )->check_tree(
        $inspection,
        label       => 'import inspection',
        bytes_limit => 'max_total_decoded_bytes',
        nodes_limit => 'max_total_cells'
    );
    my $normalized = $self->normalize_configuration( $configuration,
        columns => $inspection->{columns} // [] );
    my $resolver = $options{key_resolver};
    Selecto::Error->throw( 'invalid_import_host',
        'preview requires a key_resolver callback' )
      unless ref($resolver) eq 'CODE';
    my $trusted = $options{trusted_values} // {};
    _object( $trusted, 'trusted values' );
    Selecto::OperationBudget->new(
        limits => $self->limits,
        code   => 'import_preview_limit_exceeded'
    )->check_tree( $trusted, label => 'trusted import values' );
    my $limits = $self->limits->tightened(
        max_import_preview_bytes => $self->limits->get('max_response_bytes') );
    my $output_budget = Selecto::OperationBudget->new(
        limits => $limits,
        code   => 'import_preview_limit_exceeded'
    );
    $output_budget->check_tree(
        $normalized,
        label       => 'preview configuration',
        bytes_limit => 'max_import_preview_bytes'
    );
    my $encoded_bytes = bytes::length( Cpanel::JSON::XS->new->allow_nonref(1)
          ->canonical->utf8->encode($normalized) );
    $limits->check_count(
        'max_import_preview_bytes',      $encoded_bytes,
        'import_preview_limit_exceeded', 'preview bytes'
    );
    my $selected = 0;

    for my $row ( @{ $inspection->{rows} // [] } ) {
        _object( $row, 'inspection row' );
        next if $row->{row_number} < $normalized->{rows}{start};
        next
          if defined( $normalized->{rows}{end} )
          && $row->{row_number} > $normalized->{rows}{end};
        $selected++;
    }

    # Static/parameter/trusted sources are predictable amplification. Reserve
    # their bytes for all selected rows before any clone or resolver callback.
    my @mappings = (
        @{ $normalized->{mappings} },
        map { values %{ $_->{inputs} } } @{ $normalized->{actions} }
    );
    my $constant_bytes = 0;
    for my $mapping (@mappings) {
        next if $mapping->{source}{kind} eq 'column';
        my ( $present, $value ) =
          _resolve_value( $mapping, {}, $normalized->{parameters}, $trusted );
        next unless $present;
        my $value_budget = Selecto::OperationBudget->new(
            limits => $self->limits,
            code   => 'import_preview_limit_exceeded'
        );
        _charge_value( $value_budget, $value );
        my $transformed = _apply_transforms( $value, $mapping->{transforms} );
        _charge_value(
            Selecto::OperationBudget->new(
                limits => $self->limits,
                code   => 'import_preview_limit_exceeded'
            ),
            $transformed
        );
        $constant_bytes += bytes::length(
            Cpanel::JSON::XS->new->allow_nonref->utf8->encode($transformed) );
    }
    $limits->check_count(
        'max_import_preview_bytes',
        $encoded_bytes + $constant_bytes * $selected,
        'import_preview_limit_exceeded',
        'static preview expansion'
    );
    my $contract = $self->_contract;
    my ($key_set) = grep { $_->{id} eq $normalized->{match}{key_set} }
      @{ $contract->{key_sets} };
    my @rows;
    for my $row ( @{ $inspection->{rows} // [] } ) {
        next if $row->{row_number} < $normalized->{rows}{start};
        last
          if defined( $normalized->{rows}{end} )
          && $row->{row_number} > $normalized->{rows}{end};
        my $preview =
          $self->_preview_row( $row, $normalized, $key_set, $trusted,
            $resolver );
        $output_budget->check_tree(
            $preview,
            label       => 'preview rows',
            bytes_limit => 'max_import_preview_bytes'
        );
        $encoded_bytes += bytes::length( Cpanel::JSON::XS->new->allow_nonref(1)
              ->canonical->utf8->encode($preview) );
        $limits->check_count(
            'max_import_preview_bytes',      $encoded_bytes,
            'import_preview_limit_exceeded', 'preview bytes'
        );
        push @rows, $preview;
    }
    my $result = {
        configuration => $normalized,
        rows          => \@rows,
        returned      => scalar(@rows)
    };
    $limits->check_bytes(
        'max_import_preview_bytes',
        Cpanel::JSON::XS->new->allow_nonref(1)
          ->canonical->utf8->encode($result),
        'import_preview_limit_exceeded',
        'encoded preview bytes'
    );
    return $result;
}

sub _preview_row ( $self, $row, $configuration, $key_set, $trusted, $resolver )
{
    my $input_budget = Selecto::OperationBudget->new(
        limits => $self->limits,
        code   => 'import_preview_limit_exceeded'
    );
    my $value_budget = Selecto::OperationBudget->new(
        limits => $self->limits,
        code   => 'import_preview_limit_exceeded'
    );
    $input_budget->check_tree(
        $row->{values},
        label        => 'import row',
        scalar_limit => 'max_value_bytes'
    );
    my %assignments;
    my %assignment_write_on;
    my %match_values;
    my $fields = $self->_contract->{fields};
    my @errors;

    for my $mapping ( @{ $configuration->{mappings} } ) {
        my $field  = $fields->{ $mapping->{target} };
        my $values = $field->{match_only} ? \%match_values : \%assignments;
        my ( $present, $value ) = _resolve_value( $mapping, $row->{values},
            $configuration->{parameters}, $trusted );
        if ($present) {
            _charge_value( $input_budget, $value );
            my $ok = eval {
                $value = _apply_transforms( $value, $mapping->{transforms} );
                1;
            };
            if ( !$ok ) {
                my $error = $@;
                push @errors, _error_hash( $error, $mapping->{target} );
                next;
            }
            $value =
              $self->domain->normalize_field_value( $mapping->{target}, $value,
              );
            _charge_value( $value_budget, $value );
        }
        if ( !$present || _blank($value) ) {
            my $policy = $mapping->{blank_policy};
            if ( $policy eq 'omit' ) { next }
            if ( $policy eq 'empty' || $policy eq 'null' ) {
                $values->{ $mapping->{target} } =
                  $policy eq 'empty' ? '' : undef;
                $assignment_write_on{ $mapping->{target} } = $field->{write_on}
                  unless $field->{match_only};
                next;
            }
            push @errors,
              {
                code    => 'import_required_value_missing',
                field   => $mapping->{target},
                message => 'A value is required'
              };
            next;
        }
        $values->{ $mapping->{target} } = $value;

        # This is derived from the governed write contract, never accepted
        # from the browser. It lets a trusted insert requirement such as a
        # tenant/client field participate in an insert without accidentally
        # attempting to change it on a matched update.
        $assignment_write_on{ $mapping->{target} } = $field->{write_on}
          unless $field->{match_only};
    }
    my @pending_actions;
    for my $configured ( @{ $configuration->{actions} // [] } ) {
        my %inputs;
        for my $name ( keys %{ $configured->{inputs} } ) {
            my $mapping = $configured->{inputs}{$name};
            my $input_spec =
              $self->_contract->{actions}{ $configured->{action} }{inputs}
              {$name};
            my ( $present, $value ) = _resolve_value( $mapping, $row->{values},
                $configuration->{parameters}, $trusted );
            if ($present) {
                _charge_value( $input_budget, $value );
                my $ok = eval {
                    $value =
                      _apply_transforms( $value, $mapping->{transforms} );
                    1;
                };
                if ( !$ok ) {
                    my $error = _error_hash( $@, undef );
                    $error->{action} = $configured->{action};
                    $error->{input}  = $name;
                    push @errors, $error;
                    next;
                }
                _charge_value( $value_budget, $value );
            }
            if ( !$present || _blank($value) ) {
                my $policy = $mapping->{blank_policy};
                if ( $policy eq 'omit' )  { next }
                if ( $policy eq 'empty' ) { $inputs{$name} = ''; next }
                if ( $policy eq 'null' )  { $inputs{$name} = undef; next }
                push @errors,
                  {
                    code    => 'import_required_value_missing',
                    action  => $configured->{action},
                    input   => $name,
                    message => 'An action input value is required',
                  };
                next;
            }
            if ( ( $input_spec->{type} // '' ) eq 'date'
                && !Selecto::DateShortcut->valid_date($value) )
            {
                push @errors,
                  {
                    code    => 'import_invalid_action_input',
                    action  => $configured->{action},
                    input   => $name,
                    message =>
                      'An action date must be an ISO date (YYYY-MM-DD)',
                  };
                next;
            }
            $inputs{$name} = $value;
        }
        push @pending_actions,
          { action => $configured->{action}, inputs => \%inputs };
    }
    my %key_values = map {
        $_ => exists( $assignments{$_} ) ? $assignments{$_} : $match_values{$_}
    } @{ $key_set->{fields} };
    for my $field ( @{ $key_set->{fields} } ) {
        push @errors,
          {
            code    => 'import_key_incomplete',
            field   => $field,
            message => 'A key value is required'
          }
          if !exists( $key_values{$field} ) || _blank( $key_values{$field} );
    }
    my $match_result = { matches => [] };
    if ( !@errors ) {
        my $ok = eval {
            $match_result =
              Selecto::DieScope::host( $resolver, \%key_values, $key_set,
                $row );
            1;
        };
        if    ( !$ok ) { push @errors, _error_hash( $@, undef ); }
        elsif (ref($match_result) ne 'HASH'
            || ref( $match_result->{matches} ) ne 'ARRAY' )
        {
            push @errors,
              {
                code    => 'invalid_import_host',
                message => 'key resolver returned an invalid result'
              };
        }
        else {
            Selecto::OperationBudget->new(
                limits => $self->limits,
                code   => 'import_preview_limit_exceeded'
            )->check_tree(
                $match_result,
                label        => 'import resolver result',
                scalar_limit => 'max_value_bytes'
            );
        }
    }
    my $decision = 'error';
    my $target;
    if ( !@errors ) {
        my $matches = $match_result->{matches};
        if ( @$matches > 1 ) {
            push @errors,
              {
                code    => 'import_key_ambiguous',
                message => 'Key matches more than one record',
                details => { count => scalar(@$matches) }
              };
        }
        elsif ( @$matches == 1 ) {
            $target   = $matches->[0];
            $decision = $configuration->{match}{on_match};
        }
        else {
            $decision = $configuration->{match}{on_missing};
        }
    }

    # Key resolution has already used all mapped values.  Now shape the write
    # from the selected operation, so insert-only values are context for an
    # insert but are not sent as assignments in an update.
    if ( !@errors && ( $decision eq 'insert' || $decision eq 'update' ) ) {
        for my $field ( keys %assignments ) {
            my $write_on = $assignment_write_on{$field} // [];
            delete $assignments{$field}
              unless grep { $_ eq $decision } @$write_on;
        }
    }
    my @actions;
    if ( !@errors && @pending_actions ) {
        if ( $decision eq 'insert' ) {
            push @errors,
              {
                code    => 'import_action_requires_match',
                message =>
'A governed action can only be applied to an existing matched record',
              };
        }
        elsif ( $decision eq 'update' ) {
            my $id =
              ref($target) eq 'HASH'
              ? $target->{ $self->domain->primary_key }
              : undef;
            if ( !defined $id ) {
                push @errors,
                  {
                    code    => 'invalid_import_host',
                    message =>
                      'Matched record has no primary key for action execution'
                  };
            }
            else {
                @actions = map {
                    { %$_, target => { ids => [$id] } }
                } @pending_actions;
            }
        }
    }

    # Requiredness belongs to governed inserts. An update may intentionally
    # contain only its key plus one changed field, so do this only after the
    # match decision is known.
    if ( !@errors && $decision eq 'insert' ) {
        my $writes = $self->domain->writes;
        for my $field ( sort keys %{ $writes->{fields} // {} } ) {
            my $spec = $writes->{fields}{$field};
            next unless ref($spec) eq 'HASH' && $spec->{required};
            next
              if exists $assignments{$field} && !_blank( $assignments{$field} );
            push @errors,
              {
                code    => 'import_required_value_missing',
                field   => $field,
                message => 'Required for insert'
              };
        }
    }
    $decision = 'error' if @errors;
    my $write;
    if ( $decision eq 'insert' || $decision eq 'update' ) {
        $write = {
            operation      => $decision,
            assignments    => \%assignments,
            expected_count => 1,
            returning      => [ $self->domain->primary_key ],
          }
          if keys %assignments;
        if ( $decision eq 'update' ) {
            my $id =
              ref($target) eq 'HASH'
              ? $target->{ $self->domain->primary_key }
              : undef;
            if ( !defined $id ) {
                push @errors,
                  {
                    code    => 'invalid_import_host',
                    message => 'Matched record has no primary key'
                  };
                $decision = 'error';
                undef $write;
            }
            else {
                $write->{filters} = [
                    {
                        field => $self->domain->primary_key,
                        op    => 'eq',
                        value => $id
                    }
                  ]
                  if $write;
            }
        }
    }
    if ( !@errors && $decision eq 'update' && !$write && !@actions ) {
        push @errors,
          {
            code    => 'import_no_operation',
            message =>
              'The matched row has no governed write or action to apply'
          };
        $decision = 'error';
    }
    return {
        row_number    => $row->{row_number},
        physical_line => $row->{physical_line},
        source        => _clone( $row->{values} ),
        assignments   => \%assignments,
        match_values  => \%match_values,
        key           => \%key_values,
        decision      => $decision,
        defined($target) ? ( target => _clone($target) ) : (),
        errors => \@errors,
        defined($write) ? ( write   => $write )    : (),
        @actions        ? ( actions => \@actions ) : (),
    };
}

sub _contract ($self) {
    return $self->{_contract} if $self->{_contract};
    my $extension = $self->domain->imports;
    Selecto::Error->throw( 'import_not_enabled',
        'This domain does not publish an importer contract' )
      unless ref($extension) eq 'HASH' && $extension->{enabled};
    _reject_unknown(
        $extension,
        [
            qw(contract_version enabled field_policy fields actions key_sets idempotency)
        ],
        'importer extension'
    );
    Selecto::Error->throw( 'invalid_import_contract',
        'importer contract_version must be 1' )
      unless exists( $extension->{contract_version} )
      && !ref( $extension->{contract_version} )
      && "$extension->{contract_version}" eq '1';
    Selecto::Error->throw( 'invalid_import_contract',
        'importer enabled must be boolean true' )
      unless JSON::PP::is_bool( $extension->{enabled} )
      || ( !ref( $extension->{enabled} ) && "$extension->{enabled}" eq '1' );
    Selecto::Error->throw( 'invalid_import_contract',
        'importer field_policy must be declared_only' )
      unless defined( $extension->{field_policy} )
      && !ref( $extension->{field_policy} )
      && $extension->{field_policy} eq 'declared_only';
    _object( $extension->{fields}, 'importer fields' );
    my $domain_fields = $self->domain->fields;
    my %fields;

    for my $name ( keys %{ $extension->{fields} } ) {
        Selecto::Error->throw(
            'invalid_import_contract',
            'import fields must be root governed fields',
            { field => $name }
        ) if $name =~ /\./ || !exists( $domain_fields->{$name} );
        my $spec = $extension->{fields}{$name};
        _object( $spec, "importer field $name" );
        _reject_unknown(
            $spec,
            [
                qw(sources header_aliases transforms blank_policy trusted_provider match_only)
            ],
            "importer field $name"
        );
        my $match_only = $spec->{match_only} ? 1 : 0;
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer field $name match_only must be boolean" )
          if exists( $spec->{match_only} )
          && !JSON::PP::is_bool( $spec->{match_only} )
          && ( ref( $spec->{match_only} )
            || $spec->{match_only} !~ /\A(?:0|1)\z/ );
        my $write = $self->domain->writes->{fields}{$name};
        Selecto::Error->throw(
            'invalid_import_contract',
            "Import field $name is not governed-write enabled",
            { field => $name }
          )
          unless $match_only
          || ( ref($write) eq 'HASH'
            && ( $write->{insertable} || $write->{updatable} ) );
        my @write_on = $match_only ? () : grep {
                 ( $_ eq 'insert' && $write->{insertable} )
              || ( $_ eq 'update' && $write->{updatable} )
        } qw(insert update);
        my $sources = $spec->{sources} // [];
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer field $name sources must be an array" )
          unless ref($sources) eq 'ARRAY' && @$sources;
        my %seen;
        for my $source (@$sources) {
            Selecto::Error->throw(
                'invalid_import_contract',
                "Importer field $name has invalid source",
                { field => $name, source => $source }
              )
              unless defined($source)
              && !ref($source)
              && $source =~ /\A(?:column|static|parameter|trusted)\z/
              && !$seen{$source}++;
        }
        if ( grep { $_ eq 'trusted' } @$sources ) {
            Selecto::Error->throw( 'invalid_import_contract',
                "Trusted importer field $name needs trusted_provider" )
              unless defined( $spec->{trusted_provider} )
              && !ref( $spec->{trusted_provider} )
              && length( $spec->{trusted_provider} );
        }
        my $header_aliases = _string_list(
            $spec->{header_aliases} // [],
            "Importer field $name header_aliases"
        );
        my $transforms = $spec->{transforms} // [];
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer field $name transforms must be an array" )
          unless ref($transforms) eq 'ARRAY';
        my %seen_transform;
        for my $transform (@$transforms) {
            Selecto::Error->throw( 'invalid_import_contract',
                "Importer field $name has invalid transform" )
              unless defined($transform)
              && !ref($transform)
              && $transform =~
/\A(?:trim|uppercase|lowercase|normalize_whitespace|empty_to_null)\z/
              && !$seen_transform{$transform}++;
        }
        my $blank_policy = $spec->{blank_policy} // 'omit';
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer field $name has invalid blank_policy" )
          unless $blank_policy =~ /\A(?:omit|empty|null|error)\z/;
        $fields{$name} = {
            sources        => [@$sources],
            header_aliases => $header_aliases,
            transforms     => [@$transforms],
            blank_policy   => $blank_policy,
            ( $match_only  ? ( match_only => JSON::PP::true ) : () ),
            ( !$match_only ? ( write_on   => \@write_on )     : () ),
            (
                defined( $spec->{trusted_provider} )
                ? ( trusted_provider => $spec->{trusted_provider} )
                : ()
            ),
        };
    }
    my $action_extensions = $extension->{actions} // {};
    _object( $action_extensions, 'importer actions' );
    my $domain_actions = $self->domain->actions;
    my %actions;
    for my $action_id ( keys %$action_extensions ) {
        my $extension_action = $action_extensions->{$action_id};
        _object( $extension_action, "importer action $action_id" );
        _reject_unknown( $extension_action, [qw(inputs)],
            "importer action $action_id" );
        my $domain_action = $domain_actions->{$action_id};
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer action $action_id is not a published domain action" )
          unless ref($domain_action) eq 'HASH';
        my $domain_inputs = $domain_action->{inputs} // {};
        _object( $domain_inputs, "domain action $action_id inputs" );
        my %domain_inputs = %$domain_inputs;
        _object( $extension_action->{inputs},
            "importer action $action_id inputs" );
        my %inputs;

        for my $name ( keys %{ $extension_action->{inputs} } ) {
            my $spec = $extension_action->{inputs}{$name};
            _object( $spec, "importer action $action_id input $name" );
            _reject_unknown(
                $spec,
                [
                    qw(sources header_aliases transforms blank_policy trusted_provider)
                ],
                "importer action $action_id input $name"
            );
            Selecto::Error->throw( 'invalid_import_contract',
"Importer action $action_id input $name is not declared by the action"
            ) unless exists $domain_inputs{$name};
            my $sources = $spec->{sources} // [];
            Selecto::Error->throw( 'invalid_import_contract',
"Importer action $action_id input $name sources must be a non-empty array"
            ) unless ref($sources) eq 'ARRAY' && @$sources;
            my %seen;
            for my $source (@$sources) {
                Selecto::Error->throw( 'invalid_import_contract',
                    "Importer action $action_id input $name has invalid source"
                  )
                  unless defined($source)
                  && !ref($source)
                  && $source =~ /\A(?:column|static|parameter|trusted)\z/
                  && !$seen{$source}++;
            }
            if ( grep { $_ eq 'trusted' } @$sources ) {
                Selecto::Error->throw( 'invalid_import_contract',
"Trusted importer action input $action_id.$name needs trusted_provider"
                  )
                  unless defined( $spec->{trusted_provider} )
                  && !ref( $spec->{trusted_provider} )
                  && length( $spec->{trusted_provider} );
            }
            my $header_aliases = _string_list( $spec->{header_aliases} // [],
                "Importer action $action_id input $name header_aliases" );
            my $transforms = $spec->{transforms} // [];
            Selecto::Error->throw( 'invalid_import_contract',
"Importer action $action_id input $name transforms must be an array"
            ) unless ref($transforms) eq 'ARRAY';
            my %seen_transform;
            for my $transform (@$transforms) {
                Selecto::Error->throw( 'invalid_import_contract',
"Importer action $action_id input $name has invalid transform"
                  )
                  unless defined($transform)
                  && !ref($transform)
                  && $transform =~
/\A(?:trim|uppercase|lowercase|normalize_whitespace|empty_to_null)\z/
                  && !$seen_transform{$transform}++;
            }
            my $blank_policy = $spec->{blank_policy} // 'omit';
            Selecto::Error->throw( 'invalid_import_contract',
"Importer action $action_id input $name has invalid blank_policy"
            ) unless $blank_policy =~ /\A(?:omit|empty|null|error)\z/;
            $inputs{$name} = {
                sources        => [@$sources],
                header_aliases => $header_aliases,
                transforms     => [@$transforms],
                blank_policy   => $blank_policy,
                label          => $domain_inputs{$name}{label} // $name,
                type           => $domain_inputs{$name}{type}  // 'string',
                (
                    $domain_inputs{$name}{required}
                    ? ( required => JSON::PP::true )
                    : ()
                ),
                (
                    defined( $spec->{trusted_provider} )
                    ? ( trusted_provider => $spec->{trusted_provider} )
                    : ()
                ),
            };
        }
        for my $name ( keys %domain_inputs ) {
            next unless $domain_inputs{$name}{required};
            Selecto::Error->throw( 'invalid_import_contract',
                "Importer action $action_id must declare required input $name" )
              unless exists $inputs{$name};
        }
        $actions{$action_id} = {
            label  => $domain_action->{label} // $action_id,
            inputs => \%inputs,
        };
    }
    my $key_sets = $extension->{key_sets} // [];
    Selecto::Error->throw( 'invalid_import_contract',
        'importer key_sets must be a non-empty array' )
      unless ref($key_sets) eq 'ARRAY' && @$key_sets;
    my %key_ids;
    my @normalized_keys;
    for my $key (@$key_sets) {
        _object( $key, 'importer key set' );
        _reject_unknown(
            $key,
            [
                qw(id label fields cardinality allowed_on_match allowed_on_missing default_on_match default_on_missing)
            ],
            'importer key set'
        );
        my $id = _string( $key->{id}, 'importer key set id' );
        Selecto::Error->throw( 'invalid_import_contract',
            "Duplicate importer key set $id" )
          if $key_ids{$id}++;
        _string( $key->{label}, "Importer key set $id label" )
          if exists $key->{label};
        my $key_fields = $key->{fields};
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer key set $id fields must be a non-empty array" )
          unless ref($key_fields) eq 'ARRAY' && @$key_fields;
        my %seen_key_field;

        for my $field (@$key_fields) {
            Selecto::Error->throw( 'invalid_import_contract',
                "Importer key set $id uses non-importable field $field" )
              if !defined($field)
              || ref($field)
              || !exists( $fields{$field} )
              || $seen_key_field{$field}++;
        }
        my $cardinality = $key->{cardinality} // 'zero_or_one';
        Selecto::Error->throw( 'invalid_import_contract',
            "Importer key set $id must have zero_or_one cardinality" )
          unless $cardinality eq 'zero_or_one';
        my $on_match   = $key->{allowed_on_match}   // [qw(update skip error)];
        my $on_missing = $key->{allowed_on_missing} // [qw(insert skip error)];
        _allowed_decisions( $on_match, [qw(update skip error)],
            "Importer key set $id allowed_on_match" );
        _allowed_decisions( $on_missing, [qw(insert skip error)],
            "Importer key set $id allowed_on_missing" );
        my $default_match   = $key->{default_on_match}   // $on_match->[0];
        my $default_missing = $key->{default_on_missing} // $on_missing->[0];
        _choice( $default_match, $on_match,
            "Importer key set $id default_on_match" );
        _choice( $default_missing, $on_missing,
            "Importer key set $id default_on_missing" );
        push @normalized_keys,
          {
            id                 => $id,
            label              => $key->{label} // $id,
            fields             => [@$key_fields],
            cardinality        => $cardinality,
            allowed_on_match   => [@$on_match],
            allowed_on_missing => [@$on_missing],
            default_on_match   => $default_match,
            default_on_missing => $default_missing,
          };
    }
    my $idempotency = $extension->{idempotency}
      // { supported => JSON::PP::false };
    _object( $idempotency, 'importer idempotency' );
    _reject_unknown( $idempotency, ['supported'], 'importer idempotency' );
    my $supported = $idempotency->{supported} // JSON::PP::false;
    Selecto::Error->throw( 'invalid_import_contract',
        'importer idempotency supported must be boolean' )
      unless JSON::PP::is_bool($supported)
      || ( !ref($supported) && "$supported" =~ /\A(?:0|1)\z/ );
    $self->{_contract} = {
        contract_version => 1,
        enabled          => JSON::PP::true,
        field_policy     => 'declared_only',
        fields           => \%fields,
        actions          => \%actions,
        key_sets         => \@normalized_keys,
        idempotency      =>
          { supported => $supported ? JSON::PP::true : JSON::PP::false },
    };
    return $self->{_contract};
}

sub _resolve_value ( $mapping, $values, $parameters, $trusted ) {
    my $source = $mapping->{source};
    return ( 1, $values->{ $source->{column_id} } )
      if $source->{kind} eq 'column';

    # Perl scalar assignment is copy-on-write. Only structured values need a
    # bounded deep copy to keep host normalizers from mutating configuration.
    return ( 1,
        ref( $source->{value} )
        ? _clone( $source->{value} )
        : $source->{value} )
      if $source->{kind} eq 'static';
    return ( exists( $parameters->{ $source->{name} } ),
        $parameters->{ $source->{name} } )
      if $source->{kind} eq 'parameter';
    return ( exists( $trusted->{ $source->{name} } ),
        $trusted->{ $source->{name} } )
      if $source->{kind} eq 'trusted';
    return ( 0, undef );
}

sub _charge_value ( $budget, $value ) {
    if ( ref($value) && !JSON::PP::is_bool($value) ) {
        $budget->check_tree( $value, label => 'import value' );
        $budget->consume_value(
            Cpanel::JSON::XS->new->allow_nonref->utf8->encode($value),
            label => 'import value' );
    }
    else {
        $budget->consume_value( $value, label => 'import value' );
    }
}

sub _apply_transforms ( $value, $transforms ) {
    for my $transform (@$transforms) {
        next unless defined $value;
        $value =~ s/\A\s+|\s+\z//g if $transform eq 'trim';
        $value = uc $value if $transform eq 'uppercase';
        $value = lc $value if $transform eq 'lowercase';
        $value =~ s/\s+/ /g if $transform eq 'normalize_whitespace';
        $value = undef      if $transform eq 'empty_to_null' && _blank($value);
    }
    return $value;
}

sub _normalize_idempotency ( $value, $contract ) {
    $value //= {};
    _object( $value, 'import idempotency' );
    _reject_unknown( $value, [qw(mode on_duplicate)], 'import idempotency' );
    my $supported = $contract->{idempotency}{supported} ? 1 : 0;
    my $mode      = $value->{mode} // 'none';
    Selecto::Error->throw( 'invalid_import_configuration',
        'idempotency mode must be none or source_row' )
      unless $mode =~ /\A(?:none|source_row)\z/;
    Selecto::Error->throw( 'import_idempotency_not_supported',
        'This importer does not support source-row idempotency' )
      if $mode eq 'source_row' && !$supported;
    my $on_duplicate = $value->{on_duplicate} // 'skip';
    Selecto::Error->throw( 'invalid_import_configuration',
        'idempotency on_duplicate must be skip or error' )
      unless $on_duplicate =~ /\A(?:skip|error)\z/;
    return { mode => $mode, on_duplicate => $on_duplicate };
}

sub _normalize_errors ($value) {
    $value //= {};
    _object( $value, 'import errors' );
    _reject_unknown( $value, ['mode'], 'import errors' );
    my $mode = $value->{mode} // 'continue';
    Selecto::Error->throw( 'invalid_import_configuration',
        'error mode must be continue or fail_fast' )
      unless $mode =~ /\A(?:continue|fail_fast)\z/;
    return { mode => $mode };
}

sub _allowed_decisions ( $values, $allowed_values, $label ) {
    Selecto::Error->throw( 'invalid_import_contract',
        "$label must be a non-empty array" )
      unless ref($values) eq 'ARRAY' && @$values;
    my %seen;
    my %allowed = map { $_ => 1 } @$allowed_values;
    for my $value (@$values) {
        Selecto::Error->throw( 'invalid_import_contract',
            "$label has invalid value" )
          unless defined($value)
          && !ref($value)
          && $allowed{$value}
          && !$seen{$value}++;
    }
}

sub _choice ( $value, $choices, $label ) {
    Selecto::Error->throw(
        'invalid_import_configuration',
        "$label is not allowed",
        { value => $value }
      )
      unless defined($value) && !ref($value) && grep { $_ eq $value } @$choices;
    return $value;
}

sub _string_list ( $values, $label ) {
    Selecto::Error->throw( 'invalid_import_contract',
        "$label must be an array" )
      unless ref($values) eq 'ARRAY';
    my ( %seen, @result );
    for my $value (@$values) {
        Selecto::Error->throw( 'invalid_import_contract',
            "$label values must be unique non-empty strings" )
          unless defined($value)
          && !ref($value)
          && length($value)
          && !$seen{$value}++;
        push @result, "$value";
    }
    return \@result;
}

sub _blank ($value) {
    return !defined($value) || ( !ref($value) && $value =~ /\A\s*\z/ );
}

sub _positive_integer ( $value, $label ) {
    Selecto::Error->throw( 'invalid_import_configuration',
        "$label must be a positive integer" )
      unless defined($value) && !ref($value) && "$value" =~ /\A[1-9][0-9]*\z/;
    return 0 + $value;
}

sub _string ( $value, $label ) {
    Selecto::Error->throw( 'invalid_import_configuration',
        "$label must be a non-empty string" )
      unless defined($value) && !ref($value) && length($value);
    return "$value";
}

sub _object ( $value, $label ) {
    Selecto::Error->throw( 'invalid_import_configuration',
        "$label must be an object" )
      unless ref($value) eq 'HASH';
}

sub _reject_unknown ( $value, $allowed, $label ) {
    my %allowed = map       { $_ => 1 } @$allowed;
    my @unknown = sort grep { !$allowed{$_} } keys %$value;
    Selecto::Error->throw(
        'invalid_import_configuration',
        "$label has unknown properties",
        { properties => \@unknown }
    ) if @unknown;
}

sub _clone ($value) {
    return Cpanel::JSON::XS->new->allow_nonref(1)
      ->decode(
        Cpanel::JSON::XS->new->allow_nonref(1)->canonical(1)->encode($value) );
}

sub _error_hash ( $error, $field ) {
    return {
        code    => $error->code,
        message => $error->message,
        defined($field) ? ( field => $field ) : (), details => $error->details
      }
      if blessed($error) && $error->isa('Selecto::Error');
    return {
        code    => 'import_transform_failed',
        message => 'Import value processing failed',
        defined($field) ? ( field => $field ) : ()
    };
}

1;

__END__

=head1 NAME

Selecto::Importer - CSV inspection and governed import previews

=head1 SYNOPSIS

  use Selecto::Importer;

  my $importer = Selecto::Importer->new(domain => $domain);   # the domain declares `imports`

  my $inspection = $importer->inspect_csv($uploaded_bytes);
  # {columns => [{id => 'c1', header => 'VIN', label => 'VIN', ...}, ...],
  #  rows => [{row_number => 1, values => {c1 => ...}}, ...], row_count => 2, sha256 => ...}

  my $preview = $importer->preview_rows($inspection, {
      config_version     => 1,
      domain_fingerprint => $importer->domain_fingerprint,
      mappings => [
          {target => 'client_id', source => {kind => 'trusted'}},
          {target => 'vin', source => {kind => 'column', column_id => 'c1'},
           transforms => [qw(trim uppercase)]},
          {target => 'lic_state', source => {kind => 'static', value => 'CO'}},
      ],
      match => {key_set => 'vin', on_match => 'update', on_missing => 'insert'},
  },
      trusted_values => {current_client_id => $session->client_id},
      key_resolver   => sub {
          my ($key_values) = @_;
          return {matches => [find_ids_by_vin($key_values->{vin})]};  # [{id => 19}, ...]
      },
  );

  for my $row (@{$preview->{rows}}) {
      next if $row->{decision} eq 'error';        # see $row->{errors}
      $api_handler->write($engine, $row->{write}) if $row->{write};
  }

=head1 DESCRIPTION

The importer turns an uploaded CSV file into per-row write plans without
writing anything. What may be imported is declared by the domain's
C<imports> contract: which fields can come from a file column, a static
value or a trusted host value, which transforms are allowed, which key sets
identify existing records, and which actions may run per row. A browser can
author the mapping configuration, but the server re-validates it against
that contract and the current domain fingerprint.

Each preview row carries a C<decision> (C<insert>, C<update>, C<skip> or
C<error>), the resolved C<assignments>, C<errors>, and when applicable a
C<write> body in the shape accepted by
L<Selecto::API::EngineHandler/write> and planned C<actions>. Values from
C<trusted_values> (such as the tenant) are supplied by the host, never by
the file or the configuration. The host decides whether and how to execute
the plans, through a governed engine.

=head1 CONSTRUCTOR

=head2 new

  my $importer = Selecto::Importer->new(
      domain          => $domain,
      max_columns     => 200,
      max_rows        => 50_000,
      max_sample_rows => 25,
      max_cell_bytes  => 1_048_576,
  );

Throws C<import_not_enabled> when the domain does not publish an enabled
C<imports> contract, C<invalid_import_contract> when that contract is
malformed (it must declare C<< contract_version => 1 >> and
C<< field_policy => "declared_only" >>), and C<invalid_importer> for invalid
limits.

=head1 METHODS

=head2 inspect_csv

  my $inspection = $importer->inspect_csv($content, delimiter => ',', header => 1);

Parses UTF-8 CSV (bytes or decoded text) and returns its columns, rows,
C<sample_rows>, C<row_count> and a C<sha256> digest. Errors:
C<invalid_import_file>, C<import_parser_error>, C<import_file_empty>,
C<import_column_limit_exceeded>, C<import_row_limit_exceeded>,
C<import_cell_limit_exceeded>.

=head2 normalize_configuration

  my $normalized = $importer->normalize_configuration($configuration, columns => $inspection->{columns});

Validates a mapping configuration against the contract. Throws
C<import_domain_changed> when C<domain_fingerprint> no longer matches, and
C<invalid_import_configuration> for other problems. Transforms are
C<trim>, C<uppercase>, C<lowercase>, C<normalize_whitespace> and
C<empty_to_null>, each only where the contract allows it.

=head2 preview_rows

  my $preview = $importer->preview_rows($inspection, $configuration,
      key_resolver => $callback, trusted_values => \%values);

Returns C<< {configuration => ..., rows => [...], returned => $n} >>. The
C<key_resolver> receives the row's key-set values and returns
C<< {matches => [{id => ...}, ...]} >>; the contract's key-set cardinality
decides how many matches are acceptable.

=head2 contract

A copy of the normalized C<imports> contract.

=head2 domain_fingerprint

The domain's published C<domain_fingerprint> when it has one, otherwise its
computed fingerprint. Request-scoped predicates do not change it.

=head1 SEE ALSO

L<Selecto>, L<Selecto::API::EngineHandler>, L<Selecto::Engine>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
