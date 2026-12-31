use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;
use Selecto::Write ();

# DuckDB never re-reads an updated row, so a bound-scope update (engine
# tenant or host scope predicate) is refused before any DML. A required
# filter alone cannot supply the tenant. A generated scope column
# moved the row out of its scope when only a source column was assigned.
# An update of a field that another required condition reads is refused too, unless
# the row may leave by that field. Other updates keep working.
plan skip_all => 'DBD::DuckDB is not installed' unless eval { require DBD::DuckDB; 1 };
my $dbh = DBI->connect('dbi:DuckDB:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1});
my $adapter = Selecto->adapter(duckdb => (dbh => $dbh));
my $x = 'Selecto::Expression';
my $state = sub { join ' ', map { join ':', map { $_ // 'NULL' } @$_ }
    @{$dbh->selectall_arrayref('SELECT id, org_key, note, gen FROM selecto_duck_rows ORDER BY id')} };
my $reset = sub {
    $dbh->do('DROP TABLE IF EXISTS selecto_duck_rows');
    $dbh->do(q{CREATE TABLE selecto_duck_rows (id INTEGER PRIMARY KEY, org_key VARCHAR, note VARCHAR, status VARCHAR,
        gen VARCHAR GENERATED ALWAYS AS (CASE WHEN note = 'evil' THEN 't2' ELSE org_key END) VIRTUAL)});
    $dbh->do(q{INSERT INTO selecto_duck_rows (id, org_key, note, status) VALUES (1, 't1', 'n', 'open'), (2, 't2', 'n', 'open')});
};
sub document {
    my (%o) = @_;
    return {
        schema_version => 3,
        name => 'DuckScope',
        source => {
            source_table => 'selecto_duck_rows',
            primary_key => 'id',
            field_order => [qw(gen id note org_key status)],
            columns => {
                id => {
                    type => 'integer',
                },
                org_key => {
                    type => 'string',
                },
                note => {
                    type => 'string',
                    write => ['update'],
                },
                status => {
                    type => 'string',
                    write => ['update'],
                },
                gen => {
                    type => 'string',
                },
            },
            rows => ($o{tenant_field} ? { tenant => $o{tenant_field} } : 'shared'),
        },
        writes => {
            update => { returning => ['id'], ($o{may_leave} ? (may_leave => $o{may_leave}) : ()) },
        },
        ($o{required} ? (required_filters => $o{required}) : ()),
    };
}
my %bound = (
    'host scope predicate' => sub { (Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse(document())),
        {scope_predicate => $x->eq('gen', 't1')}) },
    'engine tenant' => sub { (Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse(document(tenant_field => 'gen')),
        scope => {tenant => 't1'}), {}) },
    'tenant with required filter' => sub { (Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse(document(tenant_field => 'gen', required => [['eq', 'gen', 't1']])),
        scope => {tenant => 't1'}), {}) },
    'required tenant pin' => sub { (Selecto::Engine->new(adapter => $adapter,
        domain => Selecto::Domain->parse(document(tenant_field => 'gen', required => [['eq', 'gen', 't1']]))), {}) },
);
my $run = sub {
    my ($engine, $extra, $assignments, %options) = @_;
    return eval { $engine->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'selecto_duck_rows',
        assignments => $assignments, predicate => $x->eq('id', 1), %$extra,
        ($options{returning} ? (metadata => {returning => ['id']}) : ()))); 'applied' } // (blessed($@) ? $@->code : "died: $@");
};
for my $mode (sort keys %bound) {
    for my $returning (0, 1) {
        my $label = "$mode" . ($returning ? ', RETURNING' : '');
        $reset->();
        is($run->($bound{$mode}->(), {note => 'evil'}, returning => $returning),
            $mode eq 'required tenant pin' ? 'missing_tenant_scope' : 'write_capability_missing',
            "$label: a bound-scope update is refused");
        is($state->(), '1:t1:n:t1 2:t2:n:t2', "$label: and the generated scope column did not move");
    }
}
my @open = (required => [['eq', 'status', 'open']]);
for my $case (
    ['no scope', document(), {status => 'closed'}, 'applied', 'closed:n'],
    ['a required filter, another field', document(@open), {note => 'x'}, 'applied', 'open:x'],
    ['a required filter, its field', document(@open), {status => 'closed'}, 'write_capability_missing', 'open:n'],
    ['a required filter, a field it may leave by', document(@open, may_leave => ['status']), {status => 'closed'}, 'applied', 'closed:n'],
  )
{
    my ($name, $document, $assignments, $answer, $stored) = @$case;
    $reset->();
    is($run->(Selecto::Engine->new(adapter => $adapter, domain => Selecto::Domain->parse($document)), {}, $assignments),
        $answer, "$name: $answer");
    is(join(':', $dbh->selectrow_array('SELECT status, note FROM selecto_duck_rows WHERE id = 1')), $stored, "$name: stored");
}
$dbh->do('DROP TABLE IF EXISTS selecto_duck_rows');
done_testing;
