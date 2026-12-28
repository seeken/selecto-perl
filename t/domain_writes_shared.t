use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(refaddr);
use Selecto;

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

# writes() is a defensive copy; _writes_view() is the sealed contract itself, for the hot
# write path. Governed writes must treat it as read-only.
my $E = 'Selecto::Expression';
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, AutoCommit => 1});
$dbh->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, notes TEXT)');
my $raw = {
    schema_version => 3,
    name => 'Items',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id name notes)],
        columns => {
            id => {
                type => 'integer',
            },
            name => {
                type => 'string',
                write => ['insert', 'update'],
            },
            notes => {
                type => 'string',
                write => ['insert', 'update'],
            },
        },
    },
    writes => {
        update => {},
        insert => {},
    },
};
my $domain = Selecto::Domain->parse($raw);

is(refaddr($domain->_writes_view), refaddr($domain->_writes_view), '_writes_view is the same structure on every call');
isnt(refaddr($domain->writes), refaddr($domain->_writes_view), 'writes is a separate copy');
is_deeply($domain->writes, $domain->_writes_view, 'the copy equals the shared contract');

my $copy = $domain->writes;
$copy->{operations}{update}{enabled} = 0;
ok($domain->_writes_view->{operations}{update}{enabled}, 'changing a writes() copy leaves the shared contract alone');
ok($domain->writes->{operations}{update}{enabled}, '...and later copies');

sub flat {
    my ($v) = @_;
    return 'undef' unless defined $v;
    return ref($v) eq 'HASH' ? '{' . join(',', map { "$_=" . flat($v->{$_}) } sort keys %$v) . '}'
        : ref($v) eq 'ARRAY' ? '[' . join(',', map { flat($_) } @$v) . ']' : "S:$v";
}
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => (dbh => $dbh)));
my $before = flat($domain->_writes_view);
$engine->governed_write(Selecto::Write::Command->new(relation => 'items', operation => 'update',
    assignments => {name => 'a', notes => 'b'}, predicate => $E->eq('id', 1)));
$engine->governed_write(Selecto::Write::Command->new(relation => 'items', operation => 'insert',
    assignments => {name => 'c', notes => 'd'}));
is(flat($domain->_writes_view), $before, 'governed writes leave the shared contract unchanged');

done_testing;
