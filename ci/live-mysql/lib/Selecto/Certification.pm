package Selecto::Certification;

use 5.034;
use strict;
use warnings;

# Not the certification runner. The live tests ask Selecto::Certification
# only for _connection_parts, to turn a database URL into DBI connect
# arguments; the runner is a separate checkout this job does not have. This
# file gives them that one function and nothing else.

sub _unescape {
    my ($value) = @_;
    return undef unless defined $value;
    $value =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return $value;
}

sub _connection_parts {
    my ($value, $backend) = @_;
    $backend //= 'postgresql';
    return ($value, undef, undef) if $value =~ /\Adbi:/i;
    my $scheme = $backend eq 'mysql' || $backend eq 'mariadb' ? qr/mysql|mariadb/i : qr/postgres(?:ql)?/i;
    $value =~ m{\A$scheme://(?:([^/?#@]*)@)?([^/:?#;\s]+)(?::(\d+))?/([A-Za-z0-9_\$-]+)\z}
        or die "unsupported $backend connection URL\n";
    my ($userinfo, $host, $port, $database) = ($1, $2, $3, $4);
    my ($username, $password) = split /:/, ($userinfo // ''), 2;
    my $driver = $backend eq 'mysql' || $backend eq 'mariadb' ? 'MariaDB' : 'Pg';
    my $name   = $driver eq 'Pg' ? 'dbname' : 'database';
    my @parts  = ("$name=$database", "host=$host");
    push @parts, 'port=' . int($port) if defined $port;
    return ("dbi:$driver:" . join(';', @parts), length($username // '') ? _unescape($username) : undef, _unescape($password));
}

1;
