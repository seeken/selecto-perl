package Selecto::DieScope;

use 5.034;
use strict;
use warnings;
use Sub::Util qw(set_subname);
use Scalar::Util qw(refaddr);
my %HANDLES;

# Dynamic state belongs to this call stack, never to a connection or engine.
# host() leaves ACTIVE set: reentry must remember the original host hook.
our ($ACTIVE, $HOST_HOOK);

sub selecto {
    my $work = shift;
    local $HOST_HOOK = $ACTIVE ? $HOST_HOOK : $SIG{__DIE__};
    local $ACTIVE = 1;
    local $SIG{__DIE__};
    my @paused = grep { $_->{paused} } values %HANDLES;
    return $work->(@_) unless @paused;
    _install($_) for @paused;
    return _finally($work, sub {
        _restore($_) for @paused;
        $_->{paused} = 1 for @paused;
    }, @_);
}

sub host {
    my $work = shift;
    local $SIG{__DIE__} = $ACTIVE ? $HOST_HOOK : $SIG{__DIE__};
    my @handles = grep { !$_->{paused} } values %HANDLES;
    _restore($_) for @handles;
    $_->{paused} = 1 for @handles;
    return _finally($work, sub { _install($_) for @handles }, @_);
}

# Library work handed to a host reenters Selecto when the host invokes it.
sub library_callback {
    my ($work) = @_;
    return sub { selecto($work, @_) };
}

# Explicit lists after method definitions include dialect overrides. No eval:
# preserve context, argument aliases, exception identity and signal unwinding.
sub wrap_methods {
    my ($package, $handle, @methods) = @_;
    no strict 'refs';
    no warnings 'redefine';
    for my $method (@methods) {
        my $name = "${package}::$method";
        my $work = *{$name}{CODE} or die "missing Selecto boundary $name";
        my $invoke = sub {
            my %seen;
            my @handles = grep {
                $_ && !$seen{refaddr($_)}++
                    && (!$HANDLES{refaddr($_)} || $HANDLES{refaddr($_)}{paused})
            } $handle ? $handle->(@_) : ();
            return $work->(@_) unless @handles;
            my @scopes = map { {dbh => $_} } @handles;
            _install($_) for @scopes;
            local @HANDLES{map { refaddr($_) } @handles} = @scopes;
            return _finally($work, sub { _restore($_) for @scopes }, @_);
        };
        *{$name} = set_subname($name, sub { selecto($invoke, @_) });
    }
    return;
}

# No eval: preserve caller context and the host's die-hook behavior. Finish
# cleanup explicitly on normal return so an interrupt there propagates normally;
# the guard is only the exception-unwinding fallback.
sub _finally {
    my $work = shift;
    my $cleanup = shift;
    my $guard = bless {work => $cleanup}, 'Selecto::DieScope::Cleanup';
    if (!defined wantarray) { $work->(@_); $guard->finish; return }
    if (wantarray) { my @value = $work->(@_); $guard->finish; return @value }
    my $value = $work->(@_);
    $guard->finish;
    return $value;
}

sub _install {
    my ($scope) = @_;
    local $SIG{__DIE__};
    my $dbh = $scope->{dbh};
    for my $attribute (qw(Callbacks HandleError HandleSetErr)) {
        my $original = $scope->{original}{$attribute} = $dbh->{$attribute};
        my $wrapped = ref($original) eq 'HASH' ? _callbacks($original)
            : ref($original) eq 'CODE' ? sub { host($original, @_) } : $original;
        $scope->{wrapped}{$attribute} = $wrapped;
        $dbh->{$attribute} = $wrapped if ref($wrapped);
    }
    $scope->{paused} = 0;
}

sub _restore {
    my ($scope) = @_;
    local $SIG{__DIE__};
    my $dbh = $scope->{dbh};
    for my $attribute (qw(Callbacks HandleError HandleSetErr)) {
        my $wrapped = $scope->{wrapped}{$attribute};
        next unless ref($wrapped);
        $dbh->{$attribute} = $scope->{original}{$attribute}
            if ref($dbh->{$attribute}) && refaddr($dbh->{$attribute}) == refaddr($wrapped);
    }
}

sub _callbacks {
    my ($callbacks) = @_;
    return { map {
        my $value = $callbacks->{$_};
        $_ => ref($value) eq 'CODE' ? sub { host($value, @_) }
          : ref($value) eq 'HASH' ? _callbacks($value) : $value
    } keys %$callbacks };
}

package Selecto::DieScope::Cleanup;
sub finish { my $work = delete $_[0]{work}; $work->() if $work }
sub DESTROY { local $@; $_[0]->finish }

1;

__END__

=head1 NAME

Selecto::DieScope - internal boundary between library work and host callbacks

=head1 DESCRIPTION

C<selecto($work, @args)> saves the original host C<__DIE__> hook and suspends
it for library work. C<host($callback, @args)> restores that original hook
for a host callback, retaining it across nested Selecto calls. Both preserve
caller context and propagate exceptions without catching or converting them.
C<library_callback($work)> supplies Selecto work to a host transaction handler
or another callback API; invoking it enters the library scope again.

Database-facing modules declare explicit C<wrap_methods> lists after their
method definitions. Each wrapper enters the Selecto scope before preflight,
including dialect overrides, budgets and subsequent stream operations.
Internal orchestration closures stay in the library scope; explicit host
callback sites use C<host>. This module recognizes no exception classes and
does not install signal handlers. The handle resolver scopes DBI C<Callbacks>
(including C<ChildCallbacks>), C<HandleError> and C<HandleSetErr> so driver-invoked
host hooks follow the same rule. Original attribute identities are restored for
host work and on exit; callback edits and replacements persist. Cleanup runs
explicitly on normal return, with an exception-unwinding guard as fallback.

=cut
