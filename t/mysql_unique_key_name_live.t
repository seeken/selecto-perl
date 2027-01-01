use 5.034;
use strict;
use warnings;
use utf8;
use feature qw(signatures);
no warnings qw(experimental::signatures);

use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto ();
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Write ();

my @backends;
for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    push @backends, [$spec->[0], $ENV{$spec->[1]}]
        if $ENV{$spec->[1]} && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
}
plan skip_all => 'no MySQL or MariaDB test database' unless @backends;

# Which unique key a duplicate-key error names. The server prints the
# duplicate value, unquoted, before the key's name ("Duplicate entry 'VALUE'
# for key 'NAME'"), so a written value can hold text shaped like the end of
# that message. Only the name that ends the server's message is the key's.
# Run with client-side and server-side prepared statements.

my $T = JSON::PP::true;
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Loaves',
    source => {
        source_table => 'uk_loaves',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name kind batch serial tag)],
        unique_keys => {loaf_identity => [qw(kind batch)]},
        columns => {
            id => {
                type => 'integer',
                write => ['insert'],
            },
            serial => {
                type => 'integer',
                write => ['insert'],
            },
            map { ($_ => {type => 'string', write => ['insert']}) } qw(name kind batch tag),
        },
    },
    writes => {
        insert => {},
    },
});
my $handler = Selecto::API::EngineHandler->new;
my ($long, $wide) = ('L' x 150, "\x{20AC}" x 150);

for my $backend (@backends) {
    my ($name, $url) = @$backend;
    my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($url, $name);
    for my $prepare (0, 1) {
        my $on  = "$name, " . ($prepare ? 'server-side' : 'client-side') . ' prepare';
        my $dbh = DBI->connect($dsn, $user, $password,
            {RaiseError => 1, PrintError => 0, AutoCommit => 1, mariadb_server_prepare => $prepare});
        $dbh->do('DROP TABLE IF EXISTS uk_loaves');
        $dbh->do(q{CREATE TABLE uk_loaves (id INT PRIMARY KEY, name VARCHAR(190), kind VARCHAR(80), batch VARCHAR(80), serial INT,
            tag VARCHAR(20), UNIQUE KEY by_name (name), UNIQUE KEY by_serial (serial), UNIQUE KEY loaf_identity (kind, batch),
            UNIQUE KEY `odd-key` (tag)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4});
        # MySQL 8 names the key table.key; MariaDB names the key alone.
        my @planted = map { "x' for key '$_" } 'uk_loaves.by_serial', 'by_serial', 'uk_loaves.loaf_identity', 'loaf_identity';
        my $row = 0;
        $dbh->do('INSERT INTO uk_loaves (id, name, kind, batch, serial, tag) VALUES (?, ?, ?, ?, ?, ?)', undef, @$_)
            for [++$row, 'Rye', 'bread', 'b1', 1, 'first'], [++$row, $long, 'a-b', 'c-d', 2, undef], [++$row, $wide, 'wide', 'w', 3, undef],
            map { [++$row, $_, 'planted', "p$row", 10 + $row, undef] } @planted;
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $engine  = Selecto::Engine->new(domain => $domain, adapter => $adapter);

        # [code, details] of a refused insert from the API handler, and from the core.
        my $answer = sub (%values) {
            my $error = eval { $handler->write($engine, {operation => 'insert', assignments => {%values}}); undef } // $@;
            return blessed($error) ? [$error->code, $error->details] : ["not refused: $error"];
        };
        my $core = sub (%values) {
            my $error = eval { $engine->execute_write(
                Selecto::Write::Command->new(operation => 'insert', relation => 'uk_loaves', assignments => {%values})); undef } // $@;
            return blessed($error) ? [$error->code, $error->details] : ["not refused: $error"];
        };
        my $unique = sub (@fields) { ['database_unique_violation', {constraint => 'unique', (@fields ? (fields => [@fields]) : ())}] };

        my %fresh = (id => 99, name => 'Bagel', kind => 'bun', batch => 'b9', serial => 99);
        is_deeply $answer->(%fresh, id => 1), $unique->('id'), "$on: the primary key names its field";
        is_deeply $answer->(%fresh, name => 'Rye'), $unique->('name'), "$on: a unique key names its field";
        is_deeply $core->(%fresh, kind => 'bread', batch => 'b1'),
            ['database_unique_violation', {constraint => 'unique', fields => [qw(kind batch)], key => 'loaf_identity'}],
            "$on: a declared key of two columns names both and itself in the core's error";
        is_deeply $answer->(%fresh, kind => 'a-b', batch => 'c-d'), $unique->(qw(kind batch)),
            "$on: a key whose values are joined with a hyphen names its fields";
        is_deeply $answer->(%fresh, name => $long), $unique->('name'), "$on: a value the server cuts short still names its key";
        is_deeply $answer->(%fresh, name => $wide), $unique->('name'), "$on: a wide value the server cuts short still names its key";
        is_deeply $answer->(%fresh, tag => 'first'), $unique->(), "$on: a key whose name is no plain name names nothing";
        for my $value (@planted) {
            (my $shown = $value) =~ s/\Ax' for key '//;
            is_deeply $answer->(%fresh, name => $value), $unique->('name'),
                "$on: a value ending in the key name $shown names the key that was broken";
            is_deeply $core->(%fresh, name => $value),
                ['database_unique_violation', {constraint => 'unique', fields => ['name']}],
                "$on: and the core's error names neither another key's fields nor a declared key ($shown)";
        }

        # The same reading for an error the host's own statement raised, on
        # the database handle and on a statement handle.
        local $adapter->{_selecto_write_relation} = 'uk_loaves';
        my $insert = 'INSERT INTO uk_loaves (id, name, serial) VALUES (?, ?, ?)';
        my @row    = (99, $planted[0], 99);
        my $from_do = eval { $dbh->do($insert, undef, @row); undef } // $@;
        like $dbh->errstr, qr/ for key ['`](?:uk_loaves\.)?by_name['`]\z/, "$on: the server's message ends at the key's name";
        is_deeply $adapter->normalize_error($from_do)->details, {constraint => 'unique', fields => ['name']},
            "$on: an error raised on the database handle names the key that was broken";
        my $sth = $dbh->prepare($insert);
        my $from_sth = eval { $sth->execute(@row); undef } // $@;
        like $dbh->errstr, qr/ for key ['`](?:uk_loaves\.)?by_name['`]\z/, "$on: and so it does after a statement handle's failure";
        is_deeply $adapter->normalize_error($from_sth)->details, {constraint => 'unique', fields => ['name']},
            "$on: an error raised on a statement handle names the key that was broken";

        is_deeply $dbh->selectall_arrayref('SELECT COUNT(*) FROM uk_loaves'), [[$row]], "$on: no refused write left a row";
        $dbh->do('DROP TABLE uk_loaves');
        $dbh->disconnect;
    }
}
done_testing;
