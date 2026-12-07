package TestPostgreSQL;

use 5.034;
use strict;
use warnings;
use DBI;
use Mojo::URL;

# The suite's PostgreSQL server is only ever the explicit, owned
# SELECTO_PERL_TEST_POSTGRES_URL: never a default socket
# or port, whatever other variables (the legacy SELECTO_API_TEST_DATABASE,
# PGHOST, DATABASE_URL) say. Never embed credentials in diagnostics.
sub configured {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    return defined($url) && length($url) ? 1 : 0;
}

# (dsn, user, password) for DBI->connect.
sub connection {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    die "SELECTO_PERL_TEST_POSTGRES_URL is not set\n" unless defined($url) && length($url);
    my $parsed = Mojo::URL->new($url);
    my $database = substr($parsed->path, 1);
    die "Invalid PostgreSQL test URL\n" unless ($parsed->scheme // '') =~ /\Apostgres(?:ql)?\z/
        && $database =~ /\A[A-Za-z0-9_]+\z/ && defined($parsed->host) && length($parsed->host)
        && defined($parsed->port);
    return ('dbi:Pg:dbname=' . $database . ';host=' . $parsed->host . ';port=' . $parsed->port,
        $parsed->username, $parsed->password // '');
}

sub connect {
    my ($class, %attributes) = @_;
    return DBI->connect($class->connection,
        {RaiseError => 1, PrintError => 0, AutoCommit => 1, pg_enable_utf8 => 1, %attributes});
}

# Extensions are database-wide, even when their types live in a private schema.
# Files that install, move or drop them need their own database under prove -j.
my @isolated_databases;
sub isolate_database {
    my ($class) = @_;
    my $owner = $class->connect;
    my $database = 'selecto_test_' . $$ . '_' . int(rand(1_000_000));
    $owner->do(qq{CREATE DATABASE "$database"});
    push @isolated_databases, [$owner, $database];
    my $url = Mojo::URL->new($ENV{SELECTO_PERL_TEST_POSTGRES_URL});
    $url->path("/$database");
    $ENV{SELECTO_PERL_TEST_POSTGRES_URL} = $url->to_unsafe_string;
    return;
}

# PostgreSQL 13 introduced FORCE. Older servers need their sessions ended
# explicitly; do not hide a failed DROP and silently leave a database behind.
sub _drop_isolated_database {
    my ($class, $owner, $database) = @_;
    my $ok = eval {
        if (($owner->{pg_server_version} // 0) < 130000) {
            $owner->do(q{SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                WHERE datname = ? AND pid <> pg_backend_pid()}, undef, $database);
            $owner->do(qq{DROP DATABASE IF EXISTS "$database"});
        } else {
            $owner->do(qq{DROP DATABASE IF EXISTS "$database" WITH (FORCE)});
        }
        1;
    };
    warn "PostgreSQL test cleanup failed for isolated database $database; manual cleanup required\n"
      unless $ok;
    return $ok;
}

# Registered before each caller's cleanup, so this runs after file-local ENDs.
END {
    for my $entry (reverse @isolated_databases) {
        $? = 1 << 8 unless __PACKAGE__->_drop_isolated_database(@$entry);
    }
}

1;
