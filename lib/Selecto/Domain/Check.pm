package Selecto::Domain::Check;

use 5.034;
use strict;
use warnings;
use Encode                       qw(encode);
use JSON::PP                     ();
use Scalar::Util                 qw(blessed);
use Selecto::Domain::V3::Decode  ();
use Selecto::Domain::V3::Check   ();
use Selecto::Domain::V3::Compile ();
use Selecto::Error               ();

use constant MAX_BYTES  => Selecto::Domain::V3::Decode::MAX_BYTES;
use constant MAX_DEPTH  => Selecto::Domain::V3::Decode::MAX_DEPTH;
use constant MAX_STRING => Selecto::Domain::V3::Decode::MAX_STRING;

sub _name { defined( $_[0] ) && !ref( $_[0] ) }

sub input {
    my ( $class, $document, %options ) = @_;
    return Selecto::Domain::V3::Decode->decode($document);
}

sub version {
    my ( $class, $document ) = @_;
    return undef unless ref($document) eq 'HASH';
    my $v = $document->{schema_version};
    return 3
      if defined($v)
      && Selecto::Domain::V3::Decode::is_number($v)
      && Selecto::Domain::V3::JSONSchema::_has_type( 'integer', $v )
      && $v == 3;
    return undef;
}

sub _pointer_to_path {
    my ( $pointer, $raw ) = @_;
    return [] if !defined($pointer) || $pointer eq '';
    ( my $rest = $pointer ) =~ s/\A\///;
    return [
        map {
            my $t = $_;
            $t =~ s/~1/\//g;
            $t =~ s/~0/~/g;
            if ( ref($raw) eq 'ARRAY' && $t =~ /\A(?:0|[1-9][0-9]*)\z/ ) {
                $raw = $raw->[$t];
                0 + $t;
            }
            else {
                $raw = ref($raw) eq 'HASH' ? $raw->{$t} : undef;
                "$t";
            }
        } split( m{/}, $rest, -1 )
    ];
}

sub diagnostic {
    my ( $class, $finding, $severity, $raw ) = @_;
    my $code = $finding->{code};
    my $pointer =
      defined( $finding->{pointer} )
      ? $finding->{pointer}
      : join( '',
        map { '/' . Selecto::Domain::V3::Decode::escape_pointer($_) }
          @{ $finding->{path} // [] } );
    my $path = $finding->{path} // _pointer_to_path( $pointer, $raw );
    return {
        code       => $code,
        severity   => $severity,
        path       => $path,
        pointer    => $pointer,
        # The wire format uses fixed text per code. Detailed checker
        # messages may quote submitted data and stay with the native parser.
        message    => $severity eq 'error'
          ? "Domain validation failed: $code."
          : "Domain authoring advice: $code.",
        suggestion => $code eq 'invalid_field_order'
          ? 'List every column exactly once.'
          : 'Correct this declaration using the domain schema and the diagnostic code.',
    };
}

sub _compare {
    my ( $a_path, $b_path ) = map { $_->{path} } @_;
    for my $index ( 0 .. $#$a_path ) {
        return 1 if $index > $#$b_path;
        my ( $x, $y ) = ( $a_path->[$index], $b_path->[$index] );
        my $number = Selecto::Domain::V3::Decode::is_number($x);
        return $number ? -1 : 1 if $number != Selecto::Domain::V3::Decode::is_number($y);
        my $cmp = $number ? $x <=> $y : encode( 'UTF-16BE', $x ) cmp encode( 'UTF-16BE', $y );
        return $cmp if $cmp;
    }
    return @$a_path <=> @$b_path || $_[0]{code} cmp $_[1]{code};
}

sub _diagnostics {
    my ( $class, $raw, $severity, @findings ) = @_;
    my %seen;
    return [
        sort { _compare( $a, $b ) }
        grep { !$seen{ $_->{pointer} }{ $_->{code} }++ }
        map { $class->diagnostic( $_, $severity, $raw ) } @findings
    ];
}

sub adapter_findings {
    my ( $class, $configuration ) = @_;
    eval {
        my $config = $class->input($configuration);
        my $name   = $config->{adapter};
        Selecto::Error->throw( 'invalid_adapter', 'unknown adapter' )
          unless _name($name)
          && $name =~ /\A(?:postgresql|sqlite|mysql|mariadb|duckdb)\z/;
        my %allowed = map { $_ => 1 }
          qw(adapter context db_context allowed_roles allowed_settings tenant_binding);
        Selecto::Error->throw( 'invalid_db_context',
            'unknown adapter configuration member' )
          if grep { !$allowed{$_} } keys %$config;
        my $adapter = bless {%$config}, 'Selecto::Domain::Check::AdapterConfig';
        require Selecto::DBContext;
        Selecto::DBContext->configure($adapter);
        Selecto::DBContext->validate( $adapter, $config->{context} );
        1;
    } or do {
        my $err  = $@;
        my $code = blessed($err)
          && $err->isa('Selecto::Error') ? $err->code : 'invalid_domain';
        my $path = blessed($err)
          && $err->isa('Selecto::Error') ? ( $err->details->{path} // [] ) : [];
        return [
            {
                code    => $code,
                path    => $path,
                message => blessed($err) ? $err->message : "$err"
            }
        ];
    };
    return [];
}

sub check {
    my ( $class, $domain_class, $document, %options ) = @_;
    # Keep decoded metadata even if the declarations fail admission.
    my $raw;
    my $v3 = Selecto::Domain::V3::Check->check( $document, \$raw );

    my @errors   = @{ $v3->{errors}   // [] };
    my @warnings = @{ $v3->{warnings} // [] };
    if ( !@errors ) {
        my $ext_ok =
          eval { Selecto::Domain::V3::Compile->check_extensions($raw); 1 };
        if ( !$ext_ok ) {
            my $err = $@;
            push @errors,
              {
                code => blessed($err)
                  && $err->isa('Selecto::Error') ? $err->code
                : 'unsupported_feature',
                pointer => blessed($err)
                  && $err->isa('Selecto::Error')
                ? ( $err->details->{pointer} // '' )
                : '',
                message => blessed($err)
                  && $err->isa('Selecto::Error') ? $err->message : "$err",
              };
        }
        if ( $options{check_explorer} ) {
            push @errors, @{ Selecto::Domain::V3::Check->check_explorer($raw) };
        }
        if ( exists $options{others} ) {
            my @others =
              ref( $options{others} ) eq 'ARRAY'
              ? @{ $options{others} }
              : ( $options{others} );
            push @warnings,
              @{ Selecto::Domain::V3::Check->beside( $raw, @others ) };
        }
    }

    my @adapter_errors =
      exists $options{adapter_config}
      ? @{ $class->adapter_findings( $options{adapter_config} ) }
      : ();

    my $domain_name = $raw && Selecto::Domain::V3::Decode::is_string( $raw->{name} ) ? "$raw->{name}" : undef;
    my $valid =
      ( @errors || @adapter_errors ) ? JSON::PP::false : JSON::PP::true;
    my $result = {
        valid          => $valid,
        domain         => $domain_name,
        schema_version => $class->version($raw),
        errors   => $class->_diagnostics( $raw, 'error', @errors ),
        warnings => $class->_diagnostics( $raw, 'warning', @warnings ),
    };
    $result->{adapter_errors} =
      $class->_diagnostics( $options{adapter_config}, 'error', @adapter_errors )
      if exists $options{adapter_config};
    $result->{fingerprint} = $v3->{fingerprint}
      if $valid && defined $v3->{fingerprint};
    return $result;
}

package Selecto::Domain::Check::AdapterConfig;
sub name { $_[0]{adapter} }

1;
