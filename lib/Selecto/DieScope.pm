package Selecto::DieScope;

use 5.034;
use strict;
use warnings;
use Scalar::Util qw(refaddr);
my %HANDLES;

# Dynamic state belongs to this call stack, never to a connection or engine.
# host() leaves ACTIVE set: reentry must remember the original host hook.
our ( $ACTIVE, $HOST_HOOK );

# Counts calls to host code, which may change what was checked before them.
our $HOST_CALLS = 0;

# Entry methods call this only when a hook is installed. The second call to
# the real method sees no hook, so nested library calls do just their check.
sub selecto {
    my ( $work, $handles ) = ( shift, shift );
    local $HOST_HOOK = $ACTIVE ? $HOST_HOOK : $SIG{__DIE__};
    local $ACTIVE    = 1;
    local $SIG{__DIE__};
    my @paused = grep { $_->{paused} } values %HANDLES;
    _install($_) for @paused;
    my @scopes;
    my %seen;

    for my $dbh (@$handles) {
        next unless $dbh;
        my $key = refaddr($dbh);
        next if $seen{$key}++ || $HANDLES{$key};
        my $scope = { dbh => $dbh };
        push @scopes, $scope if _install($scope);
    }
    return $work->(@_) unless @scopes || @paused;
    local @HANDLES{ map { refaddr( $_->{dbh} ) } @scopes } = @scopes;
    return _finally(
        $work,
        sub {
            _restore($_) for @scopes, @paused;
            $_->{paused} = 1 for @paused;
        },
        @_
    );
}

sub host {
    my $work = shift;
    ++$HOST_CALLS;
    local $SIG{__DIE__} = $ACTIVE ? $HOST_HOOK : $SIG{__DIE__};
    my @handles = grep { !$_->{paused} } values %HANDLES;
    return $work->(@_) unless @handles;
    _restore($_) for @handles;
    $_->{paused} = 1 for @handles;
    return _finally( $work, sub { _install($_) for @handles }, @_ );
}

# Library work handed to a host reenters Selecto when the host invokes it.
sub library_callback {
    my ($work) = @_;
    return sub {
        return selecto( $work, [], @_ ) if $SIG{__DIE__};
        return $work->(@_);
    };
}

# No eval: preserve caller context and the host's die-hook behavior. Finish
# cleanup explicitly on normal return so an interrupt there propagates normally;
# the guard is only the exception-unwinding fallback.
sub _finally {
    my $work    = shift;
    my $cleanup = shift;
    my $guard   = bless { work => $cleanup }, 'Selecto::DieScope::Cleanup';
    if ( !defined wantarray ) { $work->(@_); $guard->finish; return }
    if (wantarray) { my @value = $work->(@_); $guard->finish; return @value }
    my $value = $work->(@_);
    $guard->finish;
    return $value;
}

sub _install {
    my ($scope) = @_;
    local $SIG{__DIE__};
    my $dbh       = $scope->{dbh};
    my $installed = 0;
    for my $attribute (qw(Callbacks HandleError HandleSetErr)) {
        my $original = $scope->{original}{$attribute} = $dbh->{$attribute};
        next unless ref($original);
        next if ref($original) eq 'HASH' && !keys %$original;
        my $wrapped =
            ref($original) eq 'HASH' ? _callbacks($original)
          : ref($original) eq 'CODE' ? sub { host( $original, @_ ) }
          :                            $original;
        $scope->{wrapped}{$attribute} = $wrapped;
        $dbh->{$attribute}            = $wrapped;
        $installed                    = 1;
    }
    $scope->{paused} = 0;
    return $installed;
}

sub _restore {
    my ($scope) = @_;
    local $SIG{__DIE__};
    my $dbh = $scope->{dbh};
    for my $attribute (qw(Callbacks HandleError HandleSetErr)) {
        my $wrapped = $scope->{wrapped}{$attribute};
        next unless ref($wrapped);
        $dbh->{$attribute} = $scope->{original}{$attribute}
          if ref( $dbh->{$attribute} )
          && refaddr( $dbh->{$attribute} ) == refaddr($wrapped);
    }
}

sub _callbacks {
    my ($callbacks) = @_;
    return {
        map {
            my $value = $callbacks->{$_};
            $_ => ref($value) eq 'CODE' ? sub { host( $value, @_ ) }
              : ref($value) eq 'HASH' ? _callbacks($value)
              : $value
        } keys %$callbacks
    };
}

package Selecto::DieScope::Cleanup;
sub finish  { my $work = delete $_[0]{work}; $work->() if $work }
sub DESTROY { local $@;                      $_[0]->finish }

1;

__END__

=head1 NAME

Selecto::DieScope - internal boundary between library work and host callbacks

=head1 DESCRIPTION

C<selecto($work, \@handles, @args)> saves the original host C<__DIE__> hook and suspends
it for library work. C<host($callback, @args)> restores that original hook
for a host callback, retaining it across nested Selecto calls. Both preserve
caller context and propagate exceptions without catching or converting them.
C<library_callback($work)> supplies Selecto work to a host transaction handler
or another callback API; invoking it enters the library scope again.

Database-facing entry methods check C<$SIG{__DIE__}> before calling this
helper with their own coderef, handles and arguments. Without a hook, including
nested library calls, they perform only that check. There is no method
replacement or symbol-table rewriting. Internal orchestration stays inside the
entry scope; explicit host callback sites use C<host>.

Only hooked entries inspect DBI C<Callbacks> (including C<ChildCallbacks>),
C<HandleError> and C<HandleSetErr>. Only populated attributes are wrapped.
This preserves the host hook for driver-invoked callbacks as well as explicit
Selecto callbacks. Original attribute identities are restored for host work
and on exit; callback edits and replacements persist. Callback-free handles
need no cleanup guard. When callbacks exist, cleanup runs explicitly on normal
return, with an exception-unwinding guard as fallback. No exception classes
are recognized and no signal handlers are installed.

=cut
