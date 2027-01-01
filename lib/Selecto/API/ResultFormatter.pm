package Selecto::API::ResultFormatter;

use 5.034;
use utf8;

use Encode           qw(encode);
use File::Temp       qw(tempfile);
use File::Find       ();
use JSON::PP         ();
use Cpanel::JSON::XS ();
use Mojo::Base -base, -signatures;
use Scalar::Util             qw(blessed looks_like_number);
use Selecto::Error           ();
use Selecto::Limits          ();
use Selecto::OperationBudget ();
use Selecto::XS              ();

# A delimited cell is quoted (after doubling its quotes) when it contains the
# separator, a quote, a tab, CR, LF or any non-ASCII character. A space alone
# never quotes a cell, and a comma does not quote a TSV cell.
my $QUOTE_CSV = qr/[,"\t\r\n]|[^\x00-\x7f]/;
my $QUOTE_TSV = qr/["\t\r\n]|[^\x00-\x7f]/;

# A cell that starts with a tab, CR or LF, or whose text after any leading
# Unicode White_Space starts with =, +, - or @, gets a leading "'" (before
# the whitespace). Negative numbers and headers are neutralized too.
# Canonical JSON text of a nested cell (sorted keys, characters unescaped).
my $CELL_JSON = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1)->utf8(0);
my $FORMULA_LEAD = qr/\A(?:[\t\r\n]|\p{White_Space}*[=+\-@])/;

my %FORMAT = (
    json => {
        content_type => 'application/json; charset=utf-8',
        media_type   => 'application/json',
        extension    => 'json',
    },
    csv => {
        content_type => 'text/csv; charset=utf-8',
        media_type   => 'text/csv',
        extension    => 'csv',
    },
    tsv => {
        content_type => 'text/tab-separated-values; charset=utf-8',
        media_type   => 'text/tab-separated-values',
        extension    => 'tsv',
    },
    xlsx => {
        content_type =>
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        media_type =>
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        extension => 'xlsx',
    },
);

sub capabilities ($class) {
    my $xlsx = eval {
        require Excel::Writer::XLSX;
        Excel::Writer::XLSX->VERSION('1.10');
        1;
    };
    return {
        json => JSON::PP::true,
        csv  => JSON::PP::true,
        tsv  => JSON::PP::true,
        xlsx => $xlsx ? JSON::PP::true : JSON::PP::false
    };
}

sub _require_xlsx () {
    return if __PACKAGE__->capabilities->{xlsx};
    Selecto::Error->throw(
        'missing_optional_feature',
'XLSX export requires Excel::Writer::XLSX 1.10 or later; install the xlsx feature',
        {
            feature         => 'xlsx',
            module          => 'Excel::Writer::XLSX',
            minimum_version => '1.10'
        }
    );
}

sub formats ($class) {
    my $capabilities = $class->capabilities;
    return [
        map {
            {
                id           => $_,
                content_type => $FORMAT{$_}{content_type},
                media_type   => $FORMAT{$_}{media_type},
                extension    => $FORMAT{$_}{extension},
            }
        } grep { $capabilities->{$_} } qw(json csv tsv xlsx)
    ];
}

sub openapi_parameters ($class) {
    my $formats    = $class->formats;
    my @extensions = map { $_->{extension} }
      grep { $_->{id} ne 'json' } @{$formats};
    my $format_names = join ', ', map { uc($_) } @extensions;
    $format_names =~ s/, ([^,]+)\z/(@extensions > 2 ? ', or ' : ' or ') . $1/e;
    my $filename_pattern = '^[A-Za-z0-9][A-Za-z0-9._ ()-]*\\.('
      . join( '|', map { quotemeta($_) } @extensions ) . ')$';
    return [
        {
            in          => 'query',
            name        => 'format',
            required    => JSON::PP::false,
            description =>
              'Response representation. The Accept header may be used instead.',
            schema => {
                type    => 'string',
                enum    => [ map { $_->{id} } @{$formats} ],
                default => 'json'
            },
        },
        {
            in          => 'query',
            name        => 'filename',
            required    => JSON::PP::false,
            description => 'Safe download filename for '
              . $format_names
              . '; the matching extension is required.',
            schema => {
                type      => 'string',
                maxLength => 160,
                pattern   => $filename_pattern
            },
        },
    ];
}

sub openapi_content ($class) {
    my $content = {
        'application/json'          => {},
        'text/csv'                  => { schema => { type => 'string' } },
        'text/tab-separated-values' => { schema => { type => 'string' } },
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' => {
            schema => { type => 'string', format => 'binary' },
        },
    };
    delete $content->{
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}
      unless $class->capabilities->{xlsx};
    return $content;
}

sub normalize ( $class, $value ) {
    return undef unless defined $value;
    return '' if ref($value);
    my $format = lc "$value";
    $format =~ s/\A\s+|\s+\z//g;
    $format = 'xlsx' if $format eq 'excel';
    return exists( $FORMAT{$format} ) ? $format : '';
}

sub negotiate ( $class, $explicit = undef, $accept = undef ) {
    if ( defined($explicit) && ref($explicit) ) {
        Selecto::Error->throw( 'invalid_response_format',
            'response format must be json, csv, tsv, or xlsx',
        );
    }
    if ( defined($explicit) && "$explicit" ne '' ) {
        my $format = $class->normalize($explicit);
        Selecto::Error->throw(
            'invalid_response_format',
            'response format must be json, csv, tsv, or xlsx',
            { format => ref($explicit) ? undef : "$explicit" },
        ) unless defined($format) && length($format);
        _require_xlsx() if $format eq 'xlsx';
        return $format;
    }
    return 'json' unless defined($accept) && !ref($accept) && "$accept" ne '';

    my @ranges;
    my $position = 0;
    for my $entry ( split /,/, lc "$accept" ) {
        my ( $media_type, @parameters ) = split /;/, $entry;
        $media_type =~ s/\A\s+|\s+\z//g;
        my $quality = 1;
        for my $parameter (@parameters) {
            next unless $parameter =~ /\A\s*q\s*=/;
            $quality =
              $parameter =~ /\A\s*q\s*=\s*(0(?:\.\d+)?|1(?:\.0+)?)\s*\z/
              ? 0 + $1
              : 0;
        }
        push @ranges,
          {
            media_type => $media_type,
            quality    => $quality,
            position   => $position++
          }
          if length($media_type);
    }
    my @candidates;
    my $preference = 0;
    for my $format ( map { $_->{id} } @{ $class->formats } ) {
        my @matches = grep {
            _media_range_specificity( $_->{media_type},
                $FORMAT{$format}{media_type} ) >= 0
        } @ranges;
        my ($range) = sort {
            _media_range_specificity( $b->{media_type},
                $FORMAT{$format}{media_type} )
              <=> _media_range_specificity( $a->{media_type},
                $FORMAT{$format}{media_type} )
              || $a->{position} <=> $b->{position}
        } @matches;
        push @candidates,
          {
            format     => $format,
            quality    => $range->{quality},
            preference => $preference,
          }
          if $range && $range->{quality} > 0;
        $preference++;
    }
    my ($selected) = sort {
        $b->{quality} <=> $a->{quality} || $a->{preference} <=> $b->{preference}
    } @candidates;
    return $selected->{format} if $selected;
    Selecto::Error->throw(
        'response_format_not_acceptable',
'Accept must allow application/json, text/csv, text/tab-separated-values, or XLSX',
        { accept => "$accept" },
    );
}

sub _media_range_specificity ( $range, $media_type ) {
    return 2 if $range eq $media_type;
    my ( $range_type, $range_subtype ) = split m{/}, $range, 2;
    my ($type) = split m{/}, $media_type, 2;
    return 0
      if defined($range_subtype) && $range_type eq '*' && $range_subtype eq '*';
    return 1
      if defined($range_subtype)
      && $range_type eq $type
      && $range_subtype eq '*';
    return -1;
}

sub specification ( $class, $format ) {
    $format = $class->normalize($format);
    Selecto::Error->throw( 'invalid_response_format',
        'unknown API response format',
    ) unless defined($format) && length($format);
    return { %{ $FORMAT{$format} } };
}

sub encode_result ( $class, $format, $result, %options ) {
    my $limits     = $options{limits} // Selecto::Limits->new;
    my $normalized = $class->normalize($format);
    if (   defined($normalized)
        && ( $normalized eq 'csv' || $normalized eq 'tsv' )
        && Selecto::XS->available
        && blessed($limits)
        && $limits->isa('Selecto::Limits') )
    {
        my $fast = Selecto::XS::encode_delimited_fast(
            $result,
            $normalized eq 'csv' ? ',' : "\t",
            $limits->get('max_response_nodes'),
            $limits->get('max_response_depth'),
            $limits->get('max_response_bytes'),
        );
        return $fast if defined $fast;
    }
    Selecto::OperationBudget->new(
        limits => $limits,
        code   => 'api_result_limit_exceeded'
    )->check_tree(
        $result,
        label       => 'tabular result',
        bytes_limit => 'max_response_bytes'
    );
    $format = $normalized;
    Selecto::Error->throw( 'invalid_response_format',
        'unknown API response format',
    ) unless defined($format) && length($format) && $format ne 'json';
    my ( $columns, $rows ) = _tabular_result($result);
    return _delimited( $columns, $rows, $format eq 'csv' ? ',' : "\t", $limits )
      if $format eq 'csv' || $format eq 'tsv';
    return _xlsx( $columns, $rows, $limits );
}

sub _tabular_result ($result) {
    Selecto::Error->throw( 'invalid_api_result',
        'tabular API response requires columns and rows',
      )
      unless ref($result) eq 'HASH'
      && ref( $result->{columns} ) eq 'ARRAY'
      && ref( $result->{rows} ) eq 'ARRAY';
    my @columns = map {
        Selecto::Error->throw( 'invalid_api_result',
            'tabular API column names must be scalars',
        ) if !defined($_) || ref($_);
        "$_";
    } @{ $result->{columns} };
    my @rows;
    for my $row ( @{ $result->{rows} } ) {
        my @values;
        if ( ref($row) eq 'ARRAY' ) {
            Selecto::Error->throw( 'invalid_api_result',
                'tabular API row width does not match columns',
            ) unless @$row == @columns;
            @values = @$row;
        }
        elsif ( ref($row) eq 'HASH' ) {
            @values = map { $row->{$_} } @columns;
        }
        else {
            Selecto::Error->throw( 'invalid_api_result',
                'tabular API rows must be arrays or objects',
            );
        }
        push @rows, \@values;
    }
    return ( \@columns, \@rows );
}

# One CRLF-terminated line per row, the header row first. Each cell is the
# canonical cell text (_flat_value), neutralized by $FORMULA_LEAD and quoted by
# the separator's quote rule: the rules of the cross-runtime reference encoder
# certified by api_export_rules.
sub _delimited ( $columns, $rows, $separator, $limits ) {
    my $quote  = $separator eq ',' ? $QUOTE_CSV : $QUOTE_TSV;
    my $output = '';
    for my $cells ( $columns, @$rows ) {
        my $line = _delimited_line( $cells, $separator, $quote );
        $limits->check_count(
            'max_response_bytes',        length($output) + length($line),
            'api_result_limit_exceeded', 'encoded response bytes'
        );
        $output .= $line;
    }
    return $output;
}

# 1-byte formula-guard fast path: >95% of cells begin with normal ASCII
# characters (letters, digits, punctuation other than =+-@) and can skip
# the Unicode \p{White_Space} regex entirely.
sub _needs_formula_guard ($text) {
    return 0 unless length($text);
    my $b0 = ord($text);
    return 1
      if $b0 == 61
      || $b0 == 43
      || $b0 == 45
      || $b0 == 64
      || $b0 == 9
      || $b0 == 10
      || $b0 == 13;
    return 0 if $b0 > 0x20 && $b0 < 0x80;
    return $text =~ $FORMULA_LEAD ? 1 : 0;
}

# Direct single-pass CSV-quoted JSON cell encoder for pure-Perl paths:
# serializes canonical sorted-key JSON directly with inline `""` doubling,
# avoiding a separate JSON-encode + `s/"/""/g` double pass.
sub _json_str_csv ($str) {
    if ( $str !~ /[\x00-\x1f"\\]/ ) {
        return '""' . $str . '""';
    }
    my $out = $str;
    $out =~ s/\\/\\\\/g;
    $out =~ s/"/\\""/g;
    $out =~ s/\x08/\\b/g;
    $out =~ s/\x0c/\\f/g;
    $out =~ s/\n/\\n/g;
    $out =~ s/\r/\\r/g;
    $out =~ s/\t/\\t/g;
    $out =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord($1))/ge;
    return '""' . $out . '""';
}

sub _json_node_csv ($val) {
    return 'null' unless defined $val;
    my $r = ref($val);
    if ( !$r ) {
        my $enc = $CELL_JSON->encode($val);
        return $enc if substr( $enc, 0, 1 ) ne '"';
        return _json_str_csv("$val");
    }
    if ( blessed($val) ) {
        return $val ? 'true' : 'false' if JSON::PP::is_bool($val);
        return;
    }
    if ( $r eq 'ARRAY' ) {
        return '[]' unless @$val;
        my @parts;
        for my $el (@$val) {
            my $p = _json_node_csv($el);
            return unless defined $p;
            push @parts, $p;
        }
        return '[' . join( ',', @parts ) . ']';
    }
    if ( $r eq 'HASH' ) {
        my @keys = sort keys %$val;
        return '{}' unless @keys;
        my @parts;
        for my $k (@keys) {
            my $p = _json_node_csv( $val->{$k} );
            return unless defined $p;
            push @parts, _json_str_csv($k) . ':' . $p;
        }
        return '{' . join( ',', @parts ) . '}';
    }
    return;
}

# The per-cell hot path: plain scalars skip _flat_value. Every '"' quotes its
# cell, so quotes are doubled only in quoted cells. The streaming writer
# encodes its pure-Perl lines here too, so both bodies share every byte rule.
sub _delimited_line ( $cells, $separator, $quote ) {
    my $is_csv = $separator eq ',';
    return encode(
        'UTF-8',
        join(
            $separator,
            map {
                if ( !defined($_) ) {
                    '';
                }
                elsif ( my $r = ref($_) ) {
                    if ( blessed($_) && JSON::PP::is_bool($_) ) {
                        $_ ? 'true' : 'false';
                    }
                    elsif ( $r eq 'HASH' ) {
                        if ( !%$_ ) {
                            '{}';
                        }
                        else {
                            my $direct = _json_node_csv($_);
                            if ( defined $direct ) {
                                '"' . $direct . '"';
                            }
                            else {
                                my $text = $CELL_JSON->encode($_);
                                $text =~ s/"/""/g;
                                '"' . $text . '"';
                            }
                        }
                    }
                    elsif ( $r eq 'ARRAY' && !@$_ ) {
                        '[]';
                    }
                    elsif ( $r eq 'ARRAY' && $is_csv && @$_ > 1 ) {
                        my $direct = _json_node_csv($_);
                        if ( defined $direct ) {
                            '"' . $direct . '"';
                        }
                        else {
                            my $text = $CELL_JSON->encode($_);
                            $text =~ s/"/""/g;
                            '"' . $text . '"';
                        }
                    }
                    else {
                        my $text = _flat_value($_);
                        $text = "'$text" if _needs_formula_guard($text);
                        $text =~ $quote
                          ? '"' . ( $text =~ s/"/""/gr ) . '"'
                          : $text;
                    }
                }
                else {
                    my $text = "$_";
                    $text = "'$text" if _needs_formula_guard($text);
                    $text =~ $quote
                      ? '"' . ( $text =~ s/"/""/gr ) . '"'
                      : $text;
                }
            } @$cells
          )
          . "\r\n"
    );
}

# Validated column names, as _tabular_result reads them.
sub _column_names ($columns) {
    Selecto::Error->throw( 'invalid_api_result',
        'tabular API response requires columns and rows',
    ) unless ref($columns) eq 'ARRAY';
    return [
        map {
            Selecto::Error->throw( 'invalid_api_result',
                'tabular API column names must be scalars',
            ) if !defined($_) || ref($_);
            "$_";
        } @$columns
    ];
}

# One row's values in column order, as _tabular_result reads them.
sub _row_values ( $row, $columns ) {
    if ( ref($row) eq 'ARRAY' ) {
        Selecto::Error->throw( 'invalid_api_result',
            'tabular API row width does not match columns',
        ) unless @$row == @$columns;
        return $row;
    }
    return [ map { $row->{$_} } @$columns ] if ref($row) eq 'HASH';
    Selecto::Error->throw( 'invalid_api_result',
        'tabular API rows must be arrays or objects',
    );
}

sub delimited_writer ( $class, $format, $columns, %options ) {
    return Selecto::API::ResultFormatter::DelimitedWriter->new(
        format  => $format,
        columns => $columns,
        %options
    );
}

# Streams a {columns, rows} result to a sink: the header line and the first
# row in one write, then whole rows in chunks of about chunk_bytes. `rows` may
# be an array reference or a streaming batch-producer CODE reference returning
# an array reference of rows per call (or undef / empty array at EOF). The
# bytes are encode_result's bytes for the same result.
sub stream_delimited ( $class, $format, $result, %options ) {
    my $sink        = _sink( delete $options{sink} );
    my $chunk_bytes = delete( $options{chunk_bytes} ) // 65_536;
    Selecto::Error->throw( 'invalid_stream',
        'chunk_bytes must be a positive integer' )
      unless defined($chunk_bytes)
      && !ref($chunk_bytes)
      && "$chunk_bytes" =~ /\A[1-9][0-9]{0,15}\z/;
    Selecto::Error->throw( 'invalid_api_result',
        'tabular API response requires columns and rows',
      )
      unless ref($result) eq 'HASH'
      && ref( $result->{columns} ) eq 'ARRAY'
      && ( ref( $result->{rows} ) eq 'ARRAY'
        || ref( $result->{rows} ) eq 'CODE' );
    my $writer = Selecto::API::ResultFormatter::DelimitedWriter->new(
        format    => $format,
        columns   => $result->{columns},
        limits    => $options{limits},
        _envelope => $result,
    );
    my $rows   = $result->{rows};
    my $target = 0 + $chunk_bytes;
    if ( ref($rows) eq 'CODE' ) {
        my $first      = $writer->header;
        my $written    = 0;
        my $sent_first = 0;
        while (1) {
            my $batch = $rows->();
            last unless defined $batch;
            Selecto::Error->throw( 'invalid_api_result',
                'tabular API response requires columns and rows' )
              unless ref($batch) eq 'ARRAY';
            last unless @$batch;
            my $next = 0;
            if ( !$sent_first ) {
                ( my $bytes, $next ) = $writer->_chunk( $batch, 0, 1 );
                $first .= $bytes;
                $sink->($first);
                $written += length $first;
                $sent_first = 1;
            }
            while ( $next < @$batch ) {
                ( my $bytes, $next ) =
                  $writer->_chunk( $batch, $next, $target );
                $sink->($bytes);
                $written += length $bytes;
            }
        }
        if ( !$sent_first ) {
            $sink->($first);
            $written += length $first;
        }
        return $written;
    }
    my $first = $writer->header;
    my $next  = 0;
    if (@$rows) {
        ( my $bytes, $next ) = $writer->_chunk( $rows, 0, 1 );
        $first .= $bytes;
    }
    $sink->($first);
    my $written = length $first;
    while ( $next < @$rows ) {
        ( my $bytes, $next ) = $writer->_chunk( $rows, $next, $target );
        $sink->($bytes);
        $written += length $bytes;
    }
    return $written;
}

# A code reference receives each chunk; a scalar reference has each chunk
# appended; a filehandle (glob or IO object) has each chunk printed.
sub _sink ($sink) {
    my $type = ref($sink);
    return $sink if $type eq 'CODE';
    return sub { ${$sink} .= $_[0]; return }
      if $type eq 'SCALAR' && !blessed($sink);
    if ( $type eq 'GLOB' || ( blessed($sink) && $sink->can('print') ) ) {
        return sub {
            print {$sink} $_[0]
              or Selecto::Error->throw( 'response_encoding_failed',
                'could not write the delimited response' );
            return;
        };
    }
    Selecto::Error->throw( 'invalid_stream',
'stream sink must be a code reference, a scalar reference or a filehandle'
    );
}

sub _xlsx ( $columns, $rows, $limits ) {
    _require_xlsx();

    # Reserve conservatively for XML escaping, worksheet/package copies and
    # ZIP overhead before creating any spool files. The tree was admitted
    # before flattening nested cells. Actual spool and output bytes are checked
    # again before the finished workbook is read into memory.
    my $reserved = 262_144;
    my $reserve  = sub {
        my ($value) = @_;
        $reserved +=
          4 * ( 1024 + 6 * length( encode( 'UTF-8', _flat_value($value) ) ) );
        $limits->check_count(
            'max_response_temp_bytes',   $reserved,
            'api_result_limit_exceeded', 'XLSX temporary bytes'
        );
    };
    $limits->check_count(
        'max_response_temp_bytes',   $reserved,
        'api_result_limit_exceeded', 'XLSX temporary bytes'
    );
    $reserve->($_) for @$columns;
    for my $row (@$rows) { $reserve->($_) for @$row }
    my $directory = File::Temp->newdir(
        'selecto-api-xlsx-XXXXXX',
        TMPDIR  => 1,
        CLEANUP => 1
    );

    # A File::Temp object unlinks at scope exit. tempfile(UNLINK => 1) only
    # schedules end-of-process cleanup, leaking failed responses in workers.
    my $handle =
      File::Temp->new( DIR => "$directory", SUFFIX => '.xlsx', UNLINK => 1 );
    binmode $handle;
    my $workbook = Excel::Writer::XLSX->new($handle)
      or Selecto::Error->throw( 'response_encoding_failed',
        'could not create the XLSX response' );
    $workbook->set_tempdir("$directory");
    my $worksheet = $workbook->add_worksheet('Query Results');
    my $header    = $workbook->add_format(
        bold     => 1,
        bg_color => '#DCE6F1',
        bottom   => 1,
    );
    my @widths;

    for my $column_index ( 0 .. $#$columns ) {
        my $label = "$columns->[$column_index]";
        $worksheet->write_string( 0, $column_index, $label, $header );
        $widths[$column_index] = length($label);
    }
    my $row_index = 1;
    for my $row (@$rows) {
        for my $column_index ( 0 .. $#$columns ) {
            my $value = $row->[$column_index];
            if ( !defined $value ) {
                $worksheet->write_blank( $row_index, $column_index, undef );
                next;
            }
            if ( _safe_xlsx_number($value) ) {
                $worksheet->write_number( $row_index, $column_index,
                    0 + $value );
            }
            else {
                my $text = _flat_value($value);
                $worksheet->write_string( $row_index, $column_index, $text );
                $widths[$column_index] = length($text)
                  if length($text) > ( $widths[$column_index] // 0 );
            }
        }
        $row_index++;
    }
    if (@$columns) {
        $worksheet->freeze_panes( 1, 0 );
        $worksheet->autofilter( 0, 0, $row_index - 1, $#$columns );
        for my $column_index ( 0 .. $#$columns ) {
            my $width = ( $widths[$column_index] // 0 ) + 2;
            $width = 10 if $width < 10;
            $width = 60 if $width > 60;
            $worksheet->set_column( $column_index, $column_index, $width );
        }
    }
    $workbook->close
      or Selecto::Error->throw( 'response_encoding_failed',
        'could not finish the XLSX response' );
    my $output_bytes    = -s $handle;
    my $temporary_bytes = 0;
    File::Find::find(
        {
            no_chdir => 1,
            wanted   => sub {
                $temporary_bytes += -s $_ if -f $_;
            }
        },
        "$directory"
    );
    $limits->check_count(
        'max_response_temp_bytes',   $temporary_bytes,
        'api_result_limit_exceeded', 'XLSX temporary bytes'
    );
    $limits->check_count( 'max_response_bytes', $output_bytes,
        'api_result_limit_exceeded', 'encoded response bytes' );
    seek $handle, 0,
      0
      or Selecto::Error->throw( 'response_encoding_failed',
        'could not rewind the XLSX response' );
    local $/;
    my $output = <$handle>;
    close $handle;
    return $output;
}

sub _flat_value ($value) {
    return '' unless defined $value;
    return $value ? 'true' : 'false'
      if blessed($value) && JSON::PP::is_bool($value);
    return $CELL_JSON->encode($value) if ref($value);
    return "$value";
}

sub _native_number ($value) {
    return 0 if ref($value) || !looks_like_number($value);
    my $encoded = $CELL_JSON->encode($value);
    return $encoded !~ /\A"/ ? 1 : 0;
}

sub _safe_xlsx_number ($value) {
    return 0 unless _native_number($value);
    my $encoded = $CELL_JSON->encode($value);
    if ( $encoded =~ /\A-?(?:0|[1-9][0-9]*)\z/ ) {
        my $digits = $encoded =~ s/\A-//r;
        my $limit  = '9007199254740991';
        return 0
          if length($digits) > length($limit)
          || ( length($digits) == length($limit) && $digits gt $limit );
    }
    return 1;
}

package Selecto::API::ResultFormatter::DelimitedWriter;

use 5.034;
use Mojo::Base -base, -signatures;
use Scalar::Util             qw(blessed);
use Selecto::Error           ();
use Selecto::Limits          ();
use Selecto::OperationBudget ();
use Selecto::XS              ();

# An incremental CSV or TSV encoder with encode_result's bytes and budgets.
# Every line it returns counts toward max_response_bytes; every row it encodes
# is admitted against the response node/depth/byte budgets as encode_result
# admits the whole {columns, rows} tree (the envelope is admitted when the
# writer is made, each batch of rows before it is encoded).
sub new ( $class, %args ) {
    my $format = $args{format};
    $format = Selecto::API::ResultFormatter->normalize($format)
      unless defined($format)
      && !ref($format)
      && ( $format eq 'csv' || $format eq 'tsv' );
    Selecto::Error->throw( 'invalid_response_format',
        'delimited writers encode csv or tsv' )
      unless defined($format) && ( $format eq 'csv' || $format eq 'tsv' );
    my $limits = $args{limits} // Selecto::Limits->new;
    my $columns =
      Selecto::API::ResultFormatter::_column_names( $args{columns} );
    my $budget = Selecto::OperationBudget->new(
        limits => $limits,
        code   => 'api_result_limit_exceeded'
    );
    my $envelope = $args{_envelope};
    $budget->check_tree(
        ref($envelope) eq 'HASH'
        ? { %$envelope, rows => [] }
        : { columns => [@$columns], rows => [] },
        label       => 'tabular result',
        bytes_limit => 'max_response_bytes'
    );
    my $separator = $format eq 'csv' ? ',' : "\t";
    return bless {
        format    => $format,
        separator => $separator,
        quote     => $format eq 'csv' ? $QUOTE_CSV : $QUOTE_TSV,
        columns   => $columns,
        limits    => $limits,
        budget    => $budget,
        bytes     => 0,
        lines     => 0,
        xs        => Selecto::XS->available ? 1 : 0,
    }, $class;
}

sub format  ($self) { return $self->{format} }
sub columns ($self) { return [ @{ $self->{columns} } ] }

# Bytes returned so far.
sub bytes ($self) { return $self->{bytes} }

sub header ($self) {

    # The columns were admitted with the envelope; the XS kernel only encodes
    # the header line here (it charges nothing), with encode_result's bytes.
    my $line =
      $self->{xs}
      ? Selecto::XS::encode_delimited_fast(
        { columns => $self->{columns}, rows => [] },
        $self->{separator}, ~0, ~0, ~0 )
      : undef;
    $line //= Selecto::API::ResultFormatter::_delimited_line( $self->{columns},
        $self->{separator}, $self->{quote} );
    $self->_count_output( length $line );
    return $line;
}

sub row ( $self, $row ) {
    my ($bytes) = $self->_chunk( [$row], 0, 1 );
    return $bytes;
}

sub rows ( $self, $rows ) {
    Selecto::Error->throw( 'invalid_api_result',
        'tabular API response requires columns and rows',
    ) unless ref($rows) eq 'ARRAY';
    my ( $output, $next ) = ( '', 0 );
    while ( $next < @$rows ) {
        ( my $bytes, $next ) = $self->_chunk( $rows, $next, 16_777_216 );
        $output .= $bytes;
    }
    return $output;
}

sub _count_output ( $self, $length ) {
    $self->{limits}->check_count(
        'max_response_bytes',        $self->{bytes} + $length,
        'api_result_limit_exceeded', 'encoded response bytes'
    );
    $self->{bytes} += $length;
    return;
}

# Encodes rows [start, next) of $rows: at least one row, then whole rows until
# about $target bytes. Returns (bytes, next). The XS kernel admits and encodes
# in one walk; any row it declines is decided by check_tree and the pure-Perl
# line encoder instead, so refusals and bytes stay encode_result's.
sub _chunk ( $self, $rows, $start, $target ) {
    my $budget = $self->{budget};
    my $limits = $self->{limits};
    if ( $self->{xs} ) {
        my ( $nodes, $tree_bytes ) =
          $budget->tree_remaining( bytes_limit => 'max_response_bytes' );
        my $out = $limits->get('max_response_bytes') - $self->{bytes};
        if ( $nodes >= 0 && $tree_bytes >= 0 && $out >= 0 ) {
            my $res = Selecto::XS::encode_delimited_rows(
                $rows,                              $start,
                scalar @{ $self->{columns} },       $self->{separator},
                $target,                            $nodes,
                $limits->get('max_response_depth'), $tree_bytes,
                $out,
            );
            if ($res) {
                $budget->charge_tree(
                    $res->[2], $res->[3],
                    label       => 'tabular result',
                    bytes_limit => 'max_response_bytes'
                );
                $self->{bytes} += length $res->[0];
                $self->{lines} += $res->[1] - $start;
                return ( $res->[0], $res->[1] );
            }
        }
    }

    # Rows for about $target bytes at the average line length so far.
    my $count = 1;
    if ( $self->{lines} && $target > 1 ) {
        my $average = $self->{bytes} / ( $self->{lines} + 1 );
        $count = int( $target / ( $average || 1 ) ) || 1;
    }
    my $end = $start + $count;
    $end = @$rows if $end > @$rows;

    my ( $columns, $separator, $quote ) = @{$self}{qw(columns separator quote)};
    my $ncols = scalar @$columns;

    # --- Fused fast path: inline check_tree + encoding in one pass ---
    # For rows of plain scalars (the common case), this avoids per-row
    # subroutine calls to check_tree, _row_values, _delimited_line, and
    # _flat_value. On any exotic cell (ref/blessed), limit breach, or
    # shape mismatch, we return whatever rows were already encoded and let
    # the caller invoke _chunk again — which will fall to the slow path
    # for the exotic row. This keeps error codes/messages 100% identical.
    my $counts     = $budget->{counts};
    my $node_key   = 'max_response_nodes';
    my $byte_key   = 'max_response_bytes';
    my $tb_key     = "tree_bytes:$byte_key";
    my $max_nodes  = $limits->get($node_key);
    my $max_tbytes = $limits->get($byte_key);
    my $max_out    = $limits->get($byte_key);
    my $cur_nodes  = $counts->{$node_key} // 0;
    my $cur_tbytes = $counts->{$tb_key}   // 0;
    my $cur_out    = $self->{bytes};

    if ( $limits->get('max_response_depth') >= 2 ) {
        my $output = '';
        my $r      = $start;
      FAST_ROW: while ( $r < $end ) {
            my $row = $rows->[$r];
            my $cells;
            if ( ref($row) eq 'ARRAY' ) {
                last FAST_ROW unless @$row == $ncols;
                $cells = $row;
            }
            elsif ( ref($row) eq 'HASH' ) {
                $cells = [ @{$row}{@$columns} ];
            }
            else {
                last FAST_ROW;
            }

            my $pend_nodes = $cur_nodes + 1 + $ncols;
            last FAST_ROW if $pend_nodes > $max_nodes;

            my $pend_tbytes = $cur_tbytes;
            my $line        = '';
            for my $ci ( 0 .. $#$cells ) {
                $line .= $separator if $ci > 0;
                my $v = $cells->[$ci];
                if ( !defined $v ) {
                    next;
                }
                last FAST_ROW if ref($v);

                my $text = "$v";
                $pend_tbytes += do { use bytes; length($text) };
                last FAST_ROW if $pend_tbytes > $max_tbytes;

                $text = "'$text"
                  if Selecto::API::ResultFormatter::_needs_formula_guard($text);
                if ( $text =~ $quote ) {
                    $text =~ s/"/""/g;
                    $text = "\"$text\"";
                }
                $line .= $text;
            }
            $line .= "\r\n";
            $line = Encode::encode( 'UTF-8', $line );

            my $projected = $cur_out + length($output) + length($line);
            last FAST_ROW if $projected > $max_out;

            $cur_nodes  = $pend_nodes;
            $cur_tbytes = $pend_tbytes;
            $output .= $line;
            $r++;
        }

        if ( $r > $start ) {
            $counts->{$node_key} = $cur_nodes;
            $counts->{$tb_key}   = $cur_tbytes;
            $self->{bytes} += length $output;
            $self->{lines} += $r - $start;
            return ( $output, $r >= $end ? $end : $r );
        }
    }

    # --- Slow path: exact original logic (ref cells, exotic shapes) ---
    my @slice = @{$rows}[ $start .. $end - 1 ];
    $budget->check_tree(
        \@slice,
        label        => 'tabular result',
        bytes_limit  => 'max_response_bytes',
        depth        => 1,
        root_charged => 1
    );
    my $output = '';
    for my $row (@slice) {
        my $line = Selecto::API::ResultFormatter::_delimited_line(
            Selecto::API::ResultFormatter::_row_values( $row, $columns ),
            $separator, $quote );
        $limits->check_count( 'max_response_bytes',
            $self->{bytes} + length($output) + length($line),
            'api_result_limit_exceeded', 'encoded response bytes' );
        $output .= $line;
    }
    $self->{bytes} += length $output;
    $self->{lines} += @slice;
    return ( $output, $end );
}

1;

__END__

=head1 NAME

Selecto::API::ResultFormatter - encode canonical API query results as JSON, CSV, TSV or XLSX

=head1 DESCRIPTION

Negotiates the response representation for L<Selecto::API> query routes and
encodes query results as CSV, TSV or XLSX, guarding formula-leading
spreadsheet values.

=head1 CAPABILITIES

  my $available = Selecto::API::ResultFormatter->capabilities;
  if ($available->{xlsx}) { ... }

C<capabilities> returns a detached hash of booleans for C<json>, C<csv>, C<tsv>
and C<xlsx>. C<formats> returns descriptors for the available formats. The API's
OpenAPI document advertises the same availability. JSON, CSV and TSV need only
the core distribution. XLSX requires the optional C<xlsx> feature:

  cpanm --with-feature=xlsx .

Or install C<Excel::Writer::XLSX> version 1.10 or later. Explicit XLSX use without
it throws a L<Selecto::Error> with code C<missing_optional_feature> and details
naming the feature, module and minimum version. Existing installations with the
module retain their XLSX representation and canonical response bytes.

Encoding internals remain part of the L<Selecto> distribution; the capability
methods above are supported application entry points.

=head1 STREAMING CSV AND TSV

  open my $out, '>:raw', $path or die $!;
  my $bytes = Selecto::API::ResultFormatter->stream_delimited(
      'csv', { columns => \@columns, rows => \@rows },
      limits      => $limits,
      sink        => $out,      # or sub { $response->write($_[0]) }, or \my $body
      chunk_bytes => 65_536,    # the default
  );

C<stream_delimited> writes the same bytes as C<encode_result> for the same
C<csv> or C<tsv> result (RFC 4180 quoting, canonical sorted-key JSON cells,
formula-leading values neutralized after ASCII and Unicode White_Space,
decimal text as given). Its first write holds the header line and the first
row, so the first byte leaves before the rest is encoded; later writes hold
whole rows, about C<chunk_bytes> at a time. It returns the number of bytes
written. The sink is a code reference called with each chunk, a scalar
reference each chunk is appended to, or a filehandle (a glob or an object with
C<print>) each chunk is printed to.

  my $writer = Selecto::API::ResultFormatter->delimited_writer('csv', \@columns,
      limits => $limits);
  $response->write($writer->header);
  while (my $row = $stream->next) { $response->write($writer->row($row)) }

C<delimited_writer> returns an incremental encoder: C<header> returns the
header line, C<row($row)> one row's line (an array in column order or a hash
read by column name), C<rows(\@rows)> the lines of several rows, and C<bytes>
the bytes returned so far. Concatenated, they are C<encode_result>'s body.

Both apply C<encode_result>'s response budgets at its thresholds:
C<max_response_nodes>, C<max_response_depth> and C<max_response_bytes> over the
C<{columns, rows}> tree (the envelope when the writer is made, each batch of
rows before it is encoded), and C<max_response_bytes> over the encoded bytes.
A refusal raises the same L<Selecto::Error> as C<encode_result>, but chunks
already written stay written: a host that streams must treat a raised error as
an aborted response. When L<Selecto::XS> is loaded, rows are admitted and
encoded in one compiled pass; rows the kernel declines (and every row under
C<SELECTO_PERL_NO_XS=1>) are encoded in pure Perl with the same bytes.

=head1 SEE ALSO

L<Selecto>, L<Selecto::API>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
