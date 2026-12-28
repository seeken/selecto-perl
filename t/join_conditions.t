use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Storable qw(dclone);
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::MySQL ();

# Association conditions (v3 `where` with `["this", col]`): each compares an
# owner field with a target field after the key equality. They only narrow a
# join: an effective-dated price matches the order date inside its half-open
# validity, an open bound also matches a NULL end, and the tenant pairing
# still decides scope.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my @EFFECTIVE = (
    [ 'lte', 'valid_from', [ 'this', 'ordered_on' ] ],
    [ 'or', [ [ 'is_null', 'valid_to' ], [ 'gt', 'valid_to', [ 'this', 'ordered_on' ] ] ] ],
);

sub domain {
    my (%options) = @_;
    my %assoc = (
        to          => 'prices',
        on          => { product_id => 'product_id' },
        join        => $options{type} // 'left',
        cardinality => $options{cardinality} // 'many',
        ( exists $options{where}
            ? ( defined $options{where} ? ( where => dclone( $options{where} ) ) : () )
            : ( where => dclone( \@EFFECTIVE ) ) ),
        %{ $options{association} // {} },
    );
    return {
        schema_version => 3,
        name           => 'Orders',
        ( $options{all_tenants} ? ( tenants => 'all' ) : () ),
        source => {
            source_table => 'jc_orders',
            primary_key  => 'id',
            field_order  => [qw(id product_id ordered_on grade tenant_id)],
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id         => { type => 'integer' },
                product_id => { type => 'integer' },
                ordered_on => { type => 'date' },
                grade      => { type => 'string' },
                tenant_id  => { type => 'integer' },
            },
            associations => {
                price => \%assoc,
            },
        },
        schemas => {
            prices => {
                source_table => 'jc_prices',
                primary_key  => 'id',
                field_order  => [qw(id product_id valid_from valid_to amount grade tenant_id)],
                rows         => { tenant => 'tenant_id' },
                columns      => {
                    id         => { type => 'integer' },
                    product_id => { type => 'integer' },
                    valid_from => { type => 'date' },
                    valid_to   => { type => 'date' },
                    amount     => { type => 'integer' },
                    grade      => { type => 'string' },
                    tenant_id  => { type => 'integer' },
                },
            },
        },
    };
}
sub caught { my ($run) = @_; return eval { $run->(); 1 } ? undef : $@ }

my @backends = (['sqlite', sub { DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0}) }]);
my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
my ($user, $host, $port, $db) = defined($url) ? $url =~ m{\Apostgres(?:ql)?://([^:@/]+)\@([^:/]+):(\d+)/([^?]+)} : ();
push @backends, ['postgresql', sub {
    my $dbh = DBI->connect("dbi:Pg:dbname=$db;host=$host;port=$port", $user, '', {RaiseError => 1, PrintError => 0});
    $dbh->do('SET client_min_messages TO warning');
    return $dbh;
}] if $db && eval { require DBD::Pg; 1 };

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    subtest "$name rows" => sub {
        my $dbh = $connect->();
        $dbh->do($_) for 'DROP TABLE IF EXISTS jc_orders', 'DROP TABLE IF EXISTS jc_prices',
            'CREATE TABLE jc_orders (id INTEGER PRIMARY KEY, product_id INTEGER, ordered_on DATE, grade TEXT, tenant_id INTEGER)',
            'CREATE TABLE jc_prices (id INTEGER PRIMARY KEY, product_id INTEGER, valid_from DATE, valid_to DATE,'
                . ' amount INTEGER, grade TEXT, tenant_id INTEGER)',
            q{INSERT INTO jc_orders VALUES (1, 10, '2025-12-15', 'a', 7), (2, 10, '2026-01-15', 'a', 7),}
                . q{ (3, 10, '2026-02-01', 'b', 7), (4, 10, '2026-05-01', 'a', 7), (5, 20, '2026-02-15', 'a', 7),}
                . q{ (6, 10, '2026-01-20', 'a', 8)},
            q{INSERT INTO jc_prices VALUES (1, 10, '2026-01-01', '2026-02-01', 100, 'a', 7),}
                . q{ (2, 10, '2026-02-01', NULL, 120, 'a', 7), (3, 20, '2026-03-01', NULL, 50, 'a', 7),}
                . q{ (4, 10, '2026-01-01', NULL, 999, 'a', 8)};
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        my $rows = sub {
            my ($engine, @fields) = @_;
            @fields = ('id', 'price.amount') unless @fields;
            return [sort { ($a->[0] // -1) <=> ($b->[0] // -1) || ($a->[1] // -1) <=> ($b->[1] // -1) }
                map { [map { defined($_) ? 0 + $_ : undef } @$_] }
                @{$engine->all($engine->query->select(@fields))->{rows}}];
        };
        my $engine = sub {
            my ($tenant, %options) = @_;
            $options{all_tenants} = 1 unless defined $tenant;
            my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(domain(%options)), adapter => $adapter);
            return defined($tenant) ? $engine->with_tenant($tenant) : $engine;
        };
        is_deeply($rows->($engine->(7)), [[1, undef], [2, 100], [3, 120], [4, 120], [5, undef]],
            'effective-dated price: before the first price is NULL, the boundary is half-open, the open row is current');
        is_deeply($rows->($engine->(7, type => 'inner')), [[2, 100], [3, 120], [4, 120]], 'inner drops unmatched orders');
        my $closed = [
            [ 'lte', 'valid_from', [ 'this', 'ordered_on' ] ],
            [ 'gt',  'valid_to',   [ 'this', 'ordered_on' ] ],
        ];
        is_deeply($rows->($engine->(7, where => $closed)), [[1, undef], [2, 100], [3, undef], [4, undef], [5, undef]],
            'without open a NULL end never matches');
        my %untenanted = (
            left  => [[1, undef], [2, 100], [3, 120], [4, 120], [5, undef], [6, 999]],
            inner => [[2, 100], [3, 120], [4, 120], [6, 999]],
            right => [[undef, 50], [2, 100], [3, 120], [4, 120], [6, 999]],
            full  => [[undef, 50], [1, undef], [2, 100], [3, 120], [4, 120], [5, undef], [6, 999]],
        );
        for my $type (qw(left inner right full)) {
            is_deeply($rows->($engine->(undef, type => $type)), $untenanted{$type},
                "$type join without a tenant: rows of two tenants never pair");
        }
        my $where = $engine->(undef, type => 'right', where => [ ['eq', 'grade', 'a'], @{dclone(\@EFFECTIVE)} ]);
        is_deeply($rows->($where), [[undef, 50], [2, 100], [3, 120], [4, 120], [6, 999]],
            'a right join keeps the target predicate in its derived table and the cross-table conditions in ON');
        my $graded = $engine->(7, where => [@{dclone(\@EFFECTIVE)}, ['eq', 'grade', ['this', 'grade']]]);
        is_deeply($rows->($graded), [[1, undef], [2, 100], [3, undef], [4, 120], [5, undef]], 'string eq narrows');
        my $other = $engine->(7, where => [@{dclone(\@EFFECTIVE)}, ['ne', 'grade', ['this', 'grade']]]);
        is_deeply($rows->($other), [[1, undef], [2, undef], [3, 120], [4, undef], [5, undef]], 'string ne narrows');
        my $collection = $engine->(7);
        my $collected = $collection->all($collection->query->select('id',
            Selecto::Expression->related_collection('price', ['amount'])->as('prices'))->order_by('id'))->{rows};
        my %amounts = map {
            my $value = ref($_->[1]) ? $_->[1] : JSON::PP::decode_json($_->[1] // '[]');
            (0 + $_->[0] => [map { 0 + $_->{amount} } @$value]);
        } @$collected;
        is_deeply(\%amounts, {1 => [], 2 => [100], 3 => [120], 4 => [120], 5 => []}, 'related collections apply the conditions');
        my $flagged = domain();
        push @{$flagged->{source}{field_order}}, 'priced';
        $flagged->{source}{columns}{priced} = {type => 'boolean', computed => {kind => 'predicate', expression => ['exists', 'price']}};
        my $exists = Selecto::Engine->new(domain => Selecto::Domain->parse($flagged), adapter => $adapter)->with_tenant(7);
        is_deeply([map { [0 + $_->[0], $_->[1] ? 1 : 0] } @{$exists->all($exists->query->select('id', 'priced')->order_by('id'))->{rows}}],
            [[1, 0], [2, 1], [3, 1], [4, 1], [5, 0]], 'computed exists predicate applies the conditions');
        if ($name eq 'postgresql') {
            my $lateral = $engine->(7, association => {join_strategy => 'lateral_lookup'});
            is_deeply($rows->($lateral), [[1, undef], [2, 100], [3, 120], [4, 120], [5, undef]],
                'a lateral lookup applies the conditions in its WHERE');
            like($lateral->compile($lateral->query->select('id', 'price.amount'))->{sql},
                qr/LATERAL \(SELECT \* FROM jc_prices AS __selecto_lookup_\w+ WHERE /,
                'inside the lateral WHERE');
        }
        $dbh->do($_) for 'DROP TABLE jc_orders', 'DROP TABLE jc_prices';
    };
}

subtest 'SQL follows the key equality' => sub {
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(domain(all_tenants => 1)),
        adapter => Selecto->adapter(sqlite => (dbh => DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1}))));
    my $sql = $engine->compile($engine->query->select('id', 'price.amount'))->{sql};
    like($sql, qr/ON s0\.product_id = j_price\.product_id AND .*j_price\.valid_from.*s0\.ordered_on/s,
        'conditions follow the key equality');
    like($sql, qr/j_price\.valid_to IS NULL\)\s+OR\s+\(j_price\.valid_to.*s0\.ordered_on/s,
        'the open bound is an IS NULL alternative');
    like($sql, qr/s0\.tenant_id = j_price\.tenant_id/, 'tenant pairing follows');
    my $text = Selecto::Engine->new(adapter => Selecto::MySQL->new(dbh => TestSelecto::DBH->new),
        domain => Selecto::Domain->parse(domain(all_tenants => 1, where => [['ne', 'grade', ['this', 'grade']]])));
    like($text->compile($text->query->select('id', 'price.amount'))->{sql},
        qr/`s0`\.`grade`.*`j_price`\.`grade`|`j_price`\.`grade`.*`s0`\.`grade`/,
        'MySQL text ne compares grades');
};

subtest 'domain refusals' => sub {
    my %cases = (
        'unknown left' => [['eq', 'grade', ['this', 'missing']]],
        'unknown right' => [['eq', 'missing', ['this', 'grade']]],
        'op like' => [['like', 'grade', ['this', 'grade']]],
        'mixed types' => [['eq', 'amount', ['this', 'ordered_on']]],
        'not an array' => {grade => 'a'},
    );
    for my $case (sort keys %cases) {
        my $error = caught(sub { Selecto::Domain->parse(domain(where => $cases{$case})) });
        is($error && $error->code, 'invalid_domain', "$case refuses");
    }
    my $computed = domain(where => [['eq', 'label', ['this', 'grade']]]);
    push @{$computed->{schemas}{prices}{field_order}}, 'label';
    $computed->{schemas}{prices}{columns}{label} = {type => 'string',
        computed => {kind => 'expression', expression => ['field', 'grade']}};
    # Domain v3 explicitly accepts computed columns in association `where`
    # (conformance case accepted:association_filter_computed).
    ok(!caught(sub { Selecto::Domain->parse($computed) }), 'Domain v3 accepts a computed column in association where');
};

subtest 'fingerprint, contract and export' => sub {
    my $plain = domain(where => undef);
    my $before = Selecto::Domain->parse($plain);
    my $with = Selecto::Domain->parse(domain());
    isnt($before->fingerprint, $with->fingerprint, 'where conditions change the fingerprint');
    is_deeply($with->associations->{price}->conditions,
        [{left => 'ordered_on', op => 'gte', right => 'valid_from', open => 0},
         {left => 'ordered_on', op => 'lt', right => 'valid_to', open => 1}],
        'conditions are lowered from v3 where');
    is_deeply($with->as_document->{source}{associations}{price}{where}, domain()->{source}{associations}{price}{where},
        'as_document keeps the authored v3 where');
    is_deeply($with->contract_json->{source}{associations}{price}{where}, domain()->{source}{associations}{price}{where},
        'contract_json exports the authored v3 where');
};

# SQLite folds the case of a NOCASE column. The domain's own comparisons (a
# fixed where, also of a through bridge, and eq and ne conditions) do not follow
# it; the filters of a query do.
subtest 'SQLite compares the text of a domain exactly' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $dbh->do($_) for 'CREATE TABLE jobs (id INTEGER PRIMARY KEY, grade TEXT COLLATE NOCASE)',
        'CREATE TABLE parts (id INTEGER PRIMARY KEY, job_id INTEGER, status TEXT COLLATE NOCASE, grade TEXT COLLATE NOCASE, qty INTEGER)',
        'CREATE TABLE links (job_id INTEGER, part_id INTEGER, status TEXT COLLATE NOCASE)',
        q{INSERT INTO jobs VALUES (1, 'a')},
        q{INSERT INTO parts VALUES (1, 1, 'open', 'a', 1), (2, 1, 'OPEN', 'A', 10), (3, 1, 'shut', 'b', 100)},
        q{INSERT INTO links VALUES (1, 1, 'open'), (1, 2, 'OPEN'), (1, 3, 'shut')};
    my $engine = sub {
        my (%opts) = @_;
        my %assoc = (
            to          => 'parts',
            join        => 'left',
            cardinality => 'many',
            ( $opts{through}
                ? ( through => $opts{through} )
                : ( on => { id => 'job_id' } ) ),
            ( $opts{where} ? ( where => $opts{where} ) : () ),
        );
        my %schemas = (
            parts => {
                source_table => 'parts',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id     => { type => 'integer' },
                    job_id => { type => 'integer' },
                    status => { type => 'string' },
                    grade  => { type => 'string' },
                    qty    => { type => 'integer' },
                },
            },
            ( $opts{through} ? (
                links => {
                    source_table => 'links',
                    rows         => 'shared',
                    primary_key  => [qw(job_id part_id)],
                    columns      => {
                        job_id  => { type => 'integer' },
                        part_id => { type => 'integer' },
                        status  => { type => 'string' },
                    },
                },
            ) : () ),
        );
        return Selecto::Engine->new(
            adapter => Selecto->adapter(sqlite => (dbh => $dbh)),
            domain  => Selecto::Domain->parse({
                schema_version => 3,
                name           => 'Jobs',
                source         => {
                    source_table => 'jobs',
                    rows         => 'shared',
                    primary_key  => 'id',
                    columns      => {
                        id    => { type => 'integer' },
                        grade => { type => 'string' },
                    },
                    associations => { parts => \%assoc },
                },
                schemas => \%schemas,
            }),
        );
    };
    my $ids = sub {
        my ($jobs, @where) = @_;
        my $query = $jobs->query->select('parts.id')->order_by('parts.id');
        $query = $query->where(@where) if @where;
        return join ',', map { $_->[0] } @{$jobs->all($query)->{rows}};
    };
    my $open = $engine->(where => [['eq', 'status', 'open']]);
    is($ids->($open), '1', 'a fixed where');
    is_deeply($open->all($open->query->select(Selecto::Expression->related_count('parts', 'id')->as('n'),
        Selecto::Expression->related_sum('parts', 'qty')->as('q')))->{rows}, [[1, 1]], '... also in a count and a sum');
    is($ids->($engine->(through => {
        schema => 'links',
        from   => { id => 'job_id' },
        to     => { part_id => 'id' },
        where  => [['eq', 'status', 'open']],
    })), '1', 'the where of a bridge');
    is($ids->($engine->(where => [['eq', 'grade', ['this', 'grade']]])), '1', 'an eq condition');
    is($ids->($engine->(where => [['ne', 'grade', ['this', 'grade']]])), '2,3', 'a ne condition');
    is($ids->($engine->(), Selecto::Expression->eq('parts.status', 'open')), '1,2', 'a filter follows the collation');
};

done_testing;
