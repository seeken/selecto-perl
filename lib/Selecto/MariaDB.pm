package Selecto::MariaDB;

use Mojo::Base 'Selecto::MySQLFamily';

sub name    { return 'mariadb'; }
sub dialect { return __PACKAGE__; }

# Beside a COUNT(DISTINCT), a function of a window over a MIN of binary or HEX text
# is NULL. This window needs none.
sub _spelling_sql {
    return "CONVERT($_[1] USING utf8mb4) COLLATE utf8mb4_nopad_bin";
}
sub _spelled_sql { return $_[1]; }

sub _exact_collation { return 'utf8mb4_nopad_bin'; }

# MariaDB rounds the statistics of exact numbers to their scale plus four
# digits, so a small variance would read as zero.
sub _statistical_sql {
    my ( $self, $function, $argument ) = @_;
    return $self->SUPER::_statistical_sql( $function,
        "CAST($argument AS DOUBLE)" );
}

1;

__END__

=head1 NAME

Selecto::MariaDB - MariaDB adapter

=head1 SYNOPSIS

  my $dbh = DBI->connect('dbi:MariaDB:database=app;host=db', $user, $password,
      {RaiseError => 1, PrintError => 0, AutoCommit => 1});
  my $adapter = Selecto->adapter(mariadb => (dbh => $dbh));

=head1 DESCRIPTION

Registered as C<mariadb>. It uses L<DBD::MariaDB> 1.24 or newer and has the
same behavior and limits as L<Selecto::MySQL>; the two remain separate
adapters so each server is identified and certified on its own.

=head1 SEE ALSO

L<Selecto>, L<Selecto::MySQL>, L<Selecto::SQL>, L<DBD::MariaDB>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
