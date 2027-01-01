package Selecto::Write::Session;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(refaddr blessed);
use JSON::PP              ();
use Selecto::Error        ();

fieldhash my %SESSION;

sub run {
    my ( $class, $engine, $work, @extra ) = @_;
    Selecto::Error->throw( 'invalid_transaction',
        'transaction requires one host callback' )
      unless ref($work) eq 'CODE' && !@extra;
    $engine->assert_domain_identity;
    my $tx      = $engine->with_limits( $engine->limits );
    my $session = { active => 0, adapter => $engine->adapter };
    $SESSION{$tx} = $session;
    $session->{adapter}{_selecto_commit_refused} = 0;
    my ( $ran, $finished, $result, $error ) = ( 0, 0 );
    my $ok = eval {
        $result = $engine->_rules_transaction(
            sub {
                Selecto::Error->throw( 'invalid_transaction',
                    'transaction callback cannot be retried' )
                  if $ran++;
                $session->{active} = 1;
                my ( $value, $error );
                my $ok =
                  eval { $value = Selecto::DieScope::host( $work, $tx ); 1 };
                $error = $@ unless $ok;
                if ( $ok && exists( $session->{failure} ) ) {
                    $ok    = 0;
                    $error = $session->{failure};
                }

             # Every stream opened in this callback ends before COMMIT/ROLLBACK.
             # Retain the primary exception if its cleanup also fails.
                $session->{closing} = 1;
                for my $stream (
                    reverse @{ delete( $session->{streams} ) // [] } )
                {
                    my $closed =
                      eval { $stream->close unless $stream->closed; 1 };
                    if ( !$closed && $ok ) { $ok = 0; $error = $@ }
                }
                if ( $ok && exists( $session->{failure} ) ) {
                    $ok    = 0;
                    $error = $session->{failure};
                }
                $session->{active} = 0;
                die $error unless $ok;
                $finished = 1;
                return $value;
            }
        );
        1;
    };
    if ( !$ok ) {
        $error = $@;
        $session->{active} = 0;
        if ( $finished && blessed($error) && $error->isa('Selecto::Error') ) {
            my %details = %{ $error->details };
            $details{commit_state} //=
              exists( $details{committed} )
              && defined( $details{committed} )
              ? ( $details{committed} ? 'committed' : 'rolled_back' )
              : $session->{adapter}{_selecto_commit_refused} ? 'rolled_back'
              :                                                'unknown';
            $details{retryable} //= JSON::PP::false;
            die Selecto::Error->new(
                code    => $error->code,
                message => $error->message,
                details => \%details,
                cause   => $error->cause
            );
        }
        die $error;
    }
    return $result;
}

# A failed database operation invalidates the transaction even if its caller
# catches the exception. Outside a live transaction there is no extra eval.
sub attempt {
    my ( $class, $engine, $work ) = @_;
    my $session = $SESSION{$engine};
    return $work->() unless $session;
    die $session->{failure} if exists $session->{failure};
    Selecto::Error->throw( 'edit_handle_expired',
        'transaction callback is no longer active' )
      unless $session->{active} && !$session->{closing};
    my ( $result, $error );
    my $ok = eval { $result = $work->(); 1 };
    if ( !$ok ) {
        $error = $@;
        $class->poison( $engine, $error );
        die $error;
    }
    return $result;
}

sub own_stream {
    my ( $class, $engine, $stream ) = @_;
    my $session = $SESSION{$engine};
    push @{ $session->{streams} }, $stream if $session && $session->{active};
    return $stream;
}

sub poison {
    my ( $class, $engine, $error ) = @_;
    my $session = $SESSION{$engine};
    $session->{failure} //= $error if $session && $session->{active};
}

sub inherit {
    my ( $class, $from, $to ) = @_;
    $SESSION{$to} = $SESSION{$from} if exists $SESSION{$from};
    return $to;
}

sub require_live {
    my ( $class, $engine ) = @_;
    $engine->assert_domain_identity;
    my $session = $SESSION{$engine};
    Selecto::Error->throw( 'edit_handle_expired',
        'editable rows require a live engine transaction callback' )
      unless $session
      && $session->{active}
      && refaddr( $engine->adapter ) == refaddr( $session->{adapter} );
    die $session->{failure} if exists $session->{failure};

    # Dialect owns connection and actual server transaction identity. Returning
    # a scalar key or merely seeing AutoCommit disabled is not equivalent.
    my $identity = $engine->adapter->edit_transaction_identity;
    if ( defined $session->{identity} ) {
        Selecto::Error->throw( 'edit_handle_expired',
            'transaction or connection lease changed' )
          unless $identity eq $session->{identity};
    }
    else {
        $session->{identity} = $identity;
    }
    return $session;
}

1;
