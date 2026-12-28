use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestSelecto;
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::PostgreSQL ();
use Selecto::SQLite ();

my $fixture = {
    rows => [[1, '10.500', 't'], [2, undef, 'f']],
    types => ['int4', 'numeric', 'bool'],
};
my $dbh = TestSelecto::DBH->new(({%$fixture}) x 3);
my $adapter = Selecto::PostgreSQL->new(dbh => $dbh);
my $statement = Selecto::Statement->new(
    sql => 'SELECT id, score, active FROM people',
    params => [],
    columns => ['id', 'score', 'active'],
    adapter_name => 'postgresql',
);
is_deeply($adapter->execute_query($statement), {
    columns => ['id', 'score', 'active'],
    rows => [[1, '10.500', 't'], [2, undef, 'f']],
}, 'by default rows hold the driver values');
is_deeply($adapter->execute_query($statement, canonical_values => 1), {
    columns => ['id', 'score', 'active'],
    rows => [[1, '10.5', 1], [2, undef, 0]],
}, 'canonical_values => 1 normalizes rows by PostgreSQL type');
is_deeply(Selecto::PostgreSQL->new(dbh => TestSelecto::DBH->new({%$fixture}), canonical_values => 1)
    ->execute_query($statement)->{rows}, [[1, '10.5', 1], [2, undef, 0]],
    'the canonical_values attribute makes canonical values the adapter default');
is_deeply(Selecto::PostgreSQL->new(dbh => TestSelecto::DBH->new({%$fixture}), canonical_values => 1)
    ->execute_query($statement, canonical_values => 0)->{rows}, [[1, '10.500', 't'], [2, undef, 'f']],
    'canonical_values => 0 asks for the driver values');
ok($adapter->supports('canonical_values'), 'PostgreSQL chooses between driver and canonical values');
{
    package Local::OverridingAdapter;
    use parent -norequire, 'Selecto::PostgreSQL';
    sub execute_query { return {columns => [], rows => []} }
}
ok(!Local::OverridingAdapter->new(dbh => $dbh)->supports('canonical_values'),
    'a subclass that replaces execute_query is not sent canonical_values');

is($adapter->quote_identifier(q{odd`"name]}), q{"odd`""name]"}, 'identifier quoting doubles embedded quotes');
is($adapter->placeholder(2), '$2', 'PostgreSQL placeholder numbering is explicit');
is($adapter->normalize_type('timestamptz'), 'utc_datetime', 'adapter type normalization is portable');
ok($adapter->supports('transactions'), 'transactions are declared supported');
ok($adapter->supports('cte'), 'implemented CTE capability is declared supported');
ok($adapter->supports('recursive_cte'), 'implemented recursive CTE capability is declared supported');
ok($adapter->supports('window_functions'), 'implemented window capability is declared supported');
ok($adapter->supports('set_operations'), 'implemented set-operation capability is declared supported');
ok($adapter->supports('text_search'), 'implemented full-text capability is declared supported');
ok($adapter->supports('lateral_join'), 'implemented lateral capability is declared supported');
ok($adapter->supports('json_rowset'), 'implemented JSON-rowset capability is declared supported');
ok($adapter->supports('stream'), 'implemented streaming capability is declared supported');
ok($adapter->supports('row_locks'), 'PostgreSQL declares governed row locks');
my $domain = Selecto::Domain->new(
    name => 'People',
    rows => 'shared',
    table => 'people',
    fields => {id => 'integer'},
);
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
my $locked = $engine->query->select('id')
    ->where(Selecto::Expression->eq('id', 1))->limit(1)->for_share;
like($engine->compile($locked)->sql, qr/ LIMIT 1 FOR SHARE OF s0\z/,
    'a governed PostgreSQL membership query locks only its root rows');
unlike($engine->compile($locked->count_query)->sql, qr/FOR SHARE/,
    'a derived count drops the row lock');
{
    # A handle that is not DBD::Pg's gets no transaction of its own for a row
    # lock, so the engine must not wait for one. (Once it asked again without
    # end; the handler turns that into a failure, not a runaway.)
    local $SIG{__WARN__} = sub { die $_[0] if $_[0] =~ /\ADeep recursion/; warn $_[0] };
    my $double = sub {
        return Selecto::Engine->new(domain => $domain,
            adapter => Selecto::PostgreSQL->new(dbh => TestSelecto::DBH->new(@_)));
    };
    my $rows = {rows => [[1]], types => ['int4']};
    my $plain = $double->($rows);
    my $read = eval { $plain->all($locked) };
    is_deeply($read && $read->{rows}, [[1]], 'a row-locked read runs on a handle that is not native')
        or diag $@;
    my $handle = $plain->adapter->dbh;
    is_deeply($handle->events, [], 'with no transaction of its own');
    is_deeply([map { $_->{sql} =~ /( FOR SHARE OF s0)\z/ } @{$handle->prepared}], [' FOR SHARE OF s0'],
        'as one statement that keeps its lock clause');
    my $sum = eval { $double->({rows => [[3]], types => ['int8']})->projection_sum($locked, 'id') };
    is($sum, 3, 'and so does its projection sum') or diag $@;
    my $stream = eval { $double->($rows)->stream($locked) };
    is_deeply($stream && $stream->next, [1], 'and its stream') or diag $@;
}
my $sqlite = Selecto::Engine->new(
    domain => $domain, adapter => Selecto::SQLite->new(dbh => $dbh),
);
my $unsupported = eval { $sqlite->compile($locked); 1 };
ok(!$unsupported && $@->isa('Selecto::Error')
    && $@->code eq 'unsupported_feature',
    'unsupported adapters reject a row lock before execution');
isa_ok($adapter, 'Selecto::Adapter', 'PostgreSQL implements the database-neutral adapter contract');
is($statement->adapter_name, 'postgresql', 'generic statement records its compiling adapter');

done_testing;
