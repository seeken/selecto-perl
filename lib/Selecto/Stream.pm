package Selecto::Stream;

use Selecto::DieScope ();
use 5.034;
use strict;
use warnings;
use Scalar::Util     qw(blessed);
use JSON::PP         ();
use Selecto::Error   ();
use Selecto::Adapter ();

sub new {
    return Selecto::DieScope::selecto( \&new, [], @_ )
      if $SIG{__DIE__};
    my ( $class, %args ) = @_;
    Selecto::Error->throw( 'invalid_stream',
        'stream requires a DBI statement handle' )
      unless blessed( $args{sth} );
    Selecto::Error->throw( 'invalid_stream',
        'stream columns and types must be arrays' )
      unless ref( $args{columns} ) eq 'ARRAY' && ref( $args{types} ) eq 'ARRAY';
    Selecto::Error->throw( 'invalid_stream',
        'stream decoder and error normalizer must be callbacks' )
      unless ref( $args{decode} ) eq 'CODE'
      && ref( $args{normalize_error} ) eq 'CODE';
    my $self = bless {
        sth             => $args{sth},
        dbh             => $args{dbh} // eval { $args{sth}{Database} },
        columns         => [ @{ $args{columns} } ],
        types           => [ @{ $args{types} } ],
        decode          => $args{decode},
        normalize_error => $args{normalize_error},
        closed          => 0,
    }, $class;
    Selecto::QueryBudget->admit_stream($self)
      if $INC{'Selecto/QueryBudget.pm'};
    return $self;
}

sub next {
    return Selecto::DieScope::selecto( \&next, [ $_[0]{dbh}, $_[0]{sth} ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    if ( $self->{_telemetry_parent} ) {
        require Selecto::Telemetry::Stream;
        return $self->_deliver(
            Selecto::Telemetry::Stream->next(
                $self, sub { $self->_next_unobserved }
            )
        );
    }
    return $self->_deliver( $self->_next_unobserved );
}

# An engine stream decodes its related collection cells (see
# Selecto::CollectionValues) as each row is handed out. A cell that does not
# decode fails the stream as a fetch error would.
sub _deliver {
    my ( $self, $row ) = @_;
    my $collections = $self->{_selecto_collections};
    return $row unless defined($row) && $collections;
    my $ok = eval {
        Selecto::CollectionValues->decode_row( $collections->[0], $row,
            $collections->[1] );
        1;
    };
    return $row if $ok;
    my $error = $@;
    Selecto::DieScope::host( $self->{on_failure}, $error )
      if $self->{on_failure};
    eval { $self->close };
    die $error;
}

sub _next_unobserved {
    my ($self) = @_;
    return undef if $self->{closed};
    my ( @row, $available, $decoded );
    my $ok = eval {
        Selecto::Adapter::_assert_handle_usable( $self->{dbh} );
        @row = $self->{sth}->fetchrow_array;
        die 'database stream fetch failed'
          if !@row && eval { $self->{sth}->err };
        $available = @row ? 1 : 0;
        if ($available) {
            my $decode = sub {
                [
                    map {
                        Selecto::DieScope::host( $self->{decode}, $row[$_],
                            $self->{types}[$_] )
                    } 0 .. $#row
                ]
            };
            if ( $self->{_telemetry_parent} ) {
                $decoded = Selecto::Telemetry->current_telemetry->run(
                    transform => {},
                    $decode
                );
            }
            else { $decoded = $decode->(); }
        }
        1;
    };
    if ( !$ok ) {

        # Normalize before close, which clears the handle's SQLSTATE.
        my $error = Selecto::DieScope::host( $self->{normalize_error}, $@ );
        Selecto::DieScope::host( $self->{on_failure}, $error )
          if $self->{on_failure};

        # A primary exception keeps its identity even if finishing also fails.
        # close quarantines the connection before reporting that second error.
        eval { $self->close };
        die $error;
    }
    if ( !$available ) {
        $self->close;
        return undef;
    }
    return $decoded;
}

sub columns { return [ @{ $_[0]->{columns} } ]; }
sub closed  { return $_[0]->{closed} ? 1 : 0; }

sub close {
    return Selecto::DieScope::selecto( \&close, [ $_[0]{dbh}, $_[0]{sth} ], @_ )
      if $SIG{__DIE__};
    my ($self) = @_;
    if ( $self->{_telemetry_parent} ) {
        require Selecto::Telemetry::Stream;
        return Selecto::Telemetry::Stream->close( $self,
            sub { $self->_close_unobserved } );
    }
    return $self->_close_unobserved;
}

sub _close_unobserved {
    my ($self) = @_;
    return $self if $self->{closed};
    my $error = _finish_statement( $self->{sth}, $self->{dbh} );
    delete $self->{sth};
    $self->{closed} = 1;
    if ( defined $error ) {
        Selecto::DieScope::host( $self->{on_failure}, $error )
          if $self->{on_failure};
        die $error;
    }
    return $self;
}

sub _finish_statement {
    my ( $sth, $dbh ) = @_;
    return undef unless $sth && $sth->can('finish');

    # Native DBI statements become inactive on exhaustion or execute failure.
    # There are then no pending rows to finish. Some drivers (DBD::DuckDB
    # 0.16) cannot safely finish a statement whose execute produced no result.
    return undef if eval { $sth->isa('DBI::st') && !$sth->{Active} };
    return undef if eval { $sth->finish or die 'statement finish failed'; 1 };
    my $failure = $@;

    # Never hand a connection with a pending or uncertain result back to its
    # owner as usable. Disconnecting also ends any outstanding transaction.
    $dbh //= eval { $sth->{Database} };
    my $discarded =
      defined( blessed($dbh) ) && $dbh->{private_selecto_quarantined};
    Selecto::Adapter::_quarantine_handle($dbh);
    eval { local $dbh->{PrintError} = 0; $dbh->disconnect }
      if !$discarded && defined( blessed($dbh) ) && $dbh->can('disconnect');
    return $failure if defined( blessed($failure) );
    return Selecto::Error->new(
        code    => 'stream_cleanup_failed',
        message => 'the statement could not be closed; discard its connection',
        details => {
              connection_closed => $dbh && !eval { $dbh->{Active} }
            ? JSON::PP::true
            : JSON::PP::false
        }
    );
}

sub DESTROY {
    my ($self) = @_;
    local $self->{_telemetry_abandoning} = 1;
    return if ${^GLOBAL_PHASE} eq 'DESTRUCT' || $self->{closed};
    local $@;
    return if eval { $self->close; 1 };
    warn "Selecto stream abandoned: statement cleanup failed\n";
}

1;

__END__

=head1 NAME

Selecto::Stream - row-at-a-time query results

=head1 SYNOPSIS

  my $stream = $engine->stream($query, fetch_size => 500);
  my $columns = $stream->columns;
  while (my $row = $stream->next) {
      consume($row);             # an array reference, decoded like Engine::all rows
  }
  $stream->close;                # safe to call more than once

=head1 DESCRIPTION

Returned by L<Selecto::Engine/stream>. The stream fetches and decodes one
row per call, so Selecto itself never accumulates the result. How much the
DBI driver or server buffers is up to the driver; C<fetch_size> is passed as
a C<RowCacheSize> hint and defaults to 500.

The stream closes itself when the rows are exhausted, when a fetch or decode
fails (a driver string is normalized to a L<Selecto::Error>, while a blessed
host exception is preserved), when the C<check> of a L<Selecto::QueryBudget> it
was opened under finds the deadline passed, and when it goes out of scope. Close it explicitly when you stop early.

=head1 METHODS

=head2 next

Returns the next row as an array reference, or C<undef> when there are no
more rows.

=head2 columns

The result column names.

=head2 close, closed

Closes pending statement work and releases the stream's statement reference;
C<closed> reports whether that has happened. Native DBI statements already
marked inactive have no pending work to finish. If finishing fails, the
connection is quarantined before disconnect is attempted. SDK database access
refuses that handle even if disconnect throws or returns false. Blessed
exceptions keep their identity and code;
driver strings and false return values become C<stream_cleanup_failed>.
A primary fetch or decoder exception takes precedence after cleanup.

=head2 new

Called by adapters with C<sth>, C<columns>, C<types>, C<decode> and
C<normalize_error>. C<dbh> may be supplied explicitly; otherwise it is derived
from the statement's C<Database> handle when available.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
