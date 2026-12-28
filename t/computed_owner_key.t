use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Storable qw(dclone);
use lib 't/lib';
use TestSelecto;
use TestPostgreSQL;
use TestComputedOwnerKey qw(contract setup);
use Selecto;
use Selecto::Domain::WriteContract ();

{
    package ComputedKeyDBH;
    our @ISA = ('TestSelecto::DBH');
    sub selectrow_array {
        my ($self, $sql) = @_;
        return ($sql =~ /SET STATEMENT/ ? '11.4.5-MariaDB' : '8.4.5') if $sql =~ /SELECT VERSION\(\)/;
        return $self->SUPER::selectrow_array($sql);
    }
}
my $domain = Selecto::Domain->parse(contract(), strict => 1);
sub caught { return eval { $_[0]->(); 1 } ? undef : $@ }

subtest 'legacy association SQL and fingerprint captured at eded9da' => sub {
    open my $fh, '<', 't/fixtures/computed_owner_key_legacy.json' or die $!;
    my $before = JSON::PP->new->decode(do { local $/; <$fh> });
    my $legacy = TestSelecto::orders_domain();
    like $legacy->fingerprint, qr/\A[0-9a-f]{64}\z/, 'v3 fingerprint is 64-hex RFC 8785';
    for my $name (@{Selecto->available_adapters}) {
        my $engine = Selecto::Engine->new(domain => $legacy,
            adapter => Selecto->adapter($name, dbh => ComputedKeyDBH->new));
        my $s = $engine->compile($engine->query->select(qw(id person.name))
            ->where(Selecto::Expression->eq('person.name', 'Ada'))->order_by('id'));
        is $s->sql, $before->{$name}{sql}, "$name existing SQL is byte-identical";
        is_deeply $s->params, $before->{$name}{params}, "$name existing parameters unchanged";
    }
};

subtest 'all adapter SQL shapes' => sub {
    # A qualified column, quoted (MySQL and MariaDB, their backticks made double
    # quotes below) or bare, with no other name character on either side.
    my $column = sub {
        my ($alias, $field) = map {quotemeta} @_;
        return qr/(?:"$alias"\."$field"|(?<![\w"\$.])$alias\.$field)(?![\w"\$])/;
    };
    my ($destination, $origin, $location, $synthetic) = map {$column->(@$_)}
        [qw(s0 destination_party_id)], [qw(s0 origin_party_id)], [qw(j_inventory_location id)], [qw(s0 inventory_location_id)];
    for my $name (@{Selecto->available_adapters}) {
        my $engine = Selecto::Engine->new(domain => $domain,
            adapter => Selecto->adapter($name, dbh => ComputedKeyDBH->new));
        my $s = $engine->compile($engine->query->select('inventory_location.party_name')
            ->where(Selecto::Expression->eq('inventory_location_id', 2)));
        (my $sql = $s->sql) =~ tr/`/"/;
        like $sql, qr/ON (?:CAST\()?\(CASE WHEN .*THEN $destination WHEN .*THEN $origin END\)(?: AS INTEGER\))? = $location/,
            "$name joins on the computed key";
        like $sql, qr/WHERE (?:CAST\()?\(CASE WHEN .* END\)(?: AS INTEGER\))? = (?:CAST\()?(?:\?|\$\d+)/, "$name filters the same expression";
        is_deeply $s->params, [qw(H DL H PL DL CX H DL H PL DL CX), 2], "$name branch constants and filter stay bound in SQL order";
        unlike $sql, $synthetic, "$name never reads a synthetic physical column";
    }
    my $changed = contract();
    $changed->{source}{columns}{inventory_location_id}{computed}{expression}[1][0][1][1][2] = 'TR';
    isnt(Selecto::Domain->parse($changed)->fingerprint, $domain->fingerprint, 'CASE conditions change the fingerprint');
};

subtest 'reject invalid computed owner keys' => sub {
    for my $case (
        ['unknown field', sub { $_[0]{source}{columns}{inventory_location_id}{computed}{expression}[1][1] = ['field', 'no_such'] }],
        ['joined dependency', sub { $_[0]{source}{columns}{inventory_location_id}{computed}{expression}[1][0] = ['eq', 'inventory_location.city', 'Arc'] }],
        ['computed dependency cycle', sub { $_[0]{source}{columns}{origin_party_id}{computed} = {kind => 'expression', expression => ['field', 'inventory_location_id']} }],
        ['wrong type', sub { $_[0]{source}{columns}{inventory_location_id}{type} = 'string' }],
        ['raw SQL', sub { $_[0]{source}{columns}{inventory_location_id}{computed}{expression} = ['unsafe_sql', 'destination_party_id'] }],
    ) {
        my $raw = contract(); $case->[1]->($raw);
        my $error = caught(sub { Selecto::Domain->parse($raw, strict => 1) });
        ok $error && $error->code eq 'invalid_domain', "$case->[0] refuses at domain boundary";
    }
};

subtest 'governed writes refuse computed keys and relationships' => sub {
    my $raw = contract();
    $raw->{source}{columns}{state_code}{write} = ['update'];
    $raw->{writes} = { update => {} };
    ok(Selecto::Domain::WriteContract->validate($raw)->{valid}, 'ordinary root writes remain valid');

    my $bad_owned = dclone($raw);
    $bad_owned->{source}{associations}{inventory_location}{owned} = JSON::PP::true;
    $bad_owned->{source}{associations}{inventory_location}{write} = ['update'];
    ok caught(sub { Selecto::Domain->parse($bad_owned) }), 'owned write on computed owner key refuses';

    my $bad = dclone($raw);
    $bad->{source}{columns}{inventory_location_id}{write} = ['update'];
    ok(!Selecto::Domain::WriteContract->validate($bad)->{valid}, 'direct write contract rejects computed field');
    ok caught(sub { Selecto::Domain->parse($bad) }), 'domain rejects computed field write policy';
};

for my $name (qw(sqlite postgresql)) {
    subtest "$name live" => sub {
        plan skip_all => 'PostgreSQL test URL not set' if $name eq 'postgresql' && !TestPostgreSQL->configured;
        my $dbh = $name eq 'sqlite'
            ? DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0})
            : TestPostgreSQL->connect;
        setup($dbh);
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($name, dbh => $dbh));
        my $rows = sub { $engine->all($_[0])->{rows} };
        is_deeply $rows->($engine->query->select(qw(id inventory_location_id inventory_location.party_name inventory_location.city inventory_location.region))->order_by('id')),
            [[1,2,'Beta','Bay','UT'], [2,1,'Alpha','Arc','CO'], [3,2,'Beta','Bay','UT'],
             (map { [$_,undef,undef,undef,undef] } 4..10), [11,3,'Alpha','Cove','AZ']],
            'conditional destination/origin, exclusions and SQL NULL semantics';
        my $grouped = $rows->($engine->query->select('inventory_location_id',
            Selecto::Expression->min('inventory_location.party_name')->as('label'), Selecto::Expression->count->as('n'))
            ->group_by('inventory_location_id')->order_by('inventory_location_id'));
        is_deeply [sort { ($a->[0] // 0) <=> ($b->[0] // 0) } @$grouped],
            [[undef,undef,7], [1,'Alpha',1], [2,'Beta',2], [3,'Alpha',1]], 'stable key groups, duplicate labels and missing NULL group';
        is_deeply $rows->($engine->query->select('id')->where(Selecto::Expression->eq('inventory_location_id', '2'))->order_by('id')),
            [[1],[3]], 'dimension key filter/drilldown uses CASE, not origin';
        is_deeply $rows->($engine->query->select('id')->where(Selecto::Expression->is_null('inventory_location_id'))->order_by('id')),
            [map { [$_] } 4..10], 'missing key drilldown';
        is_deeply $rows->($engine->query->select('id')->where(Selecto::Expression->eq('inventory_location.city', 'Cove'))),
            [[11]], 'association fields filter normally';
        # Association-exists and related_rows use correlated owner-key compilation too.
        my $exists = contract();
        push @{$exists->{source}{field_order}}, 'has_location';
        $exists->{source}{columns}{has_location} = {type => 'boolean', computed => {kind => 'predicate', expression => ['exists', 'inventory_location']}};
        my $ed = Selecto::Domain->parse($exists);
        my $ee = Selecto::Engine->new(domain => $ed, adapter => Selecto->adapter($name, dbh => $dbh));
        is_deeply $ee->all($ee->query->select('id')->where(Selecto::Expression->eq('has_location', 1))->order_by('id'))->{rows},
            [[1],[2],[3],[11]], 'correlated existence uses computed owner key';
        my $collections = $rows->($engine->query->select('id',
            Selecto::Expression->related_rows('inventory_location', [qw(id party_name)], order_by => [['id','asc']], limit => 2)->as('location'))
            ->where(Selecto::Expression->in('id', [1,4]))->order_by('id'));
        my $decode = sub { ref($_[0]) ? $_[0] : JSON::PP->new->decode($_[0]) };
        is_deeply $decode->($collections->[0][1]), [{id => 2, party_name => 'Beta'}], 'bounded related rows use computed key';
        is_deeply $decode->($collections->[1][1]), [], 'missing key has no related rows';

        # Alias the owner relation itself, then join the computed dimension
        # underneath it. CASE conditions/results must use that parent alias.
        my $nested = {
            schema_version => 3,
            name => 'Nested_orders',
            label => 'Nested orders',
            source => {
                source_table => 'orders',
                rows => 'shared',
                primary_key => 'id',
                field_order => ['id'],
                columns => {
                    id => {
                        type => 'integer',
                    },
                },
                associations => {
                    order => {
                        to => 'orders',
                        on => { id => 'id' },
                        join => 'left',
                        cardinality => 'one',
                    },
                },
            },
            schemas => {
                orders => contract()->{source},
                parties => contract()->{schemas}{parties},
            },
        };
        my $ne = Selecto::Engine->new(domain => Selecto::Domain->parse($nested, strict => 1), adapter => Selecto->adapter($name, dbh => $dbh));
        is_deeply $ne->all($ne->query->select('id', 'order.inventory_location.party_name')
            ->where(Selecto::Expression->eq('order.inventory_location_id', '2'))->order_by('id'))->{rows},
            [[1,'Beta'],[3,'Beta']], 'nested dimension conditions and results use owner alias with text ID';

        my $nr = $ne->all($ne->query->select(Selecto::Expression->related_rows('order', [
            'id', {key => 'location', expression => Selecto::Expression->related_rows('order.inventory_location', ['id'],
                order_by => [['id','asc']], limit => 2)}], order_by => [['id','asc']], limit => 2)->as('nested'))
            ->where(Selecto::Expression->eq('id',1)))->{rows};
        is_deeply $decode->($nr->[0][0]), [{id => 1, location => [{id => 2}]}],
            'bounded nested collection projects physical CASE dependencies and correlates the parent alias';

        # A tenant collision in the target cannot become a matching dimension.
        $dbh->do('ALTER TABLE orders ADD COLUMN account_id integer');
        $dbh->do('ALTER TABLE parties ADD COLUMN account_id integer');
        $dbh->do('UPDATE orders SET account_id = 1001');
        $dbh->do('UPDATE parties SET account_id = 1001');
        $dbh->do("INSERT INTO parties VALUES (99,'Foreign','Secret','ZZ',1002)");
        $dbh->do("INSERT INTO orders VALUES (12,'DL','H',1,99,1001)");
        my $tenant = contract();
        for my $relation ($tenant->{source}, $tenant->{schemas}{parties}) {
            push @{$relation->{field_order}}, 'account_id';
            $relation->{columns}{account_id} = {type => 'integer'};
            $relation->{rows} = { tenant => 'account_id' };
        }
        my $te = Selecto::Engine->new(domain => Selecto::Domain->parse($tenant),
            adapter => Selecto->adapter($name, dbh => $dbh), scope => { tenant => 1001 });
        is_deeply $te->all($te->query->select('id','inventory_location.party_name')->where(Selecto::Expression->eq('id',12)))->{rows},
            [[12,undef]], 'computed key retains inferred tenant pairing';
        $dbh->do('CREATE TEMPORARY TABLE ck_bridge (party_id integer, target_id integer, info varchar(1))');
        $dbh->do("INSERT INTO ck_bridge VALUES (1,1,'Y'), (2,2,'Y'), (3,3,'N')");
        my $through = contract();
        $through->{schemas}{ck_bridge} = {
            source_table => 'ck_bridge', rows => 'shared', primary_key => ['party_id', 'target_id'],
            columns => { party_id => {type=>'integer'}, target_id => {type=>'integer'}, info => {type=>'string'} },
        };
        delete $through->{source}{associations}{inventory_location}{on};
        $through->{source}{associations}{inventory_location}{through} = {
            schema => 'ck_bridge', from => { inventory_location_id => 'party_id' }, to => { target_id => 'id' },
            where => [ ['eq', 'info', 'Y'] ],
        };
        $through->{source}{associations}{inventory_location}{where} = [ ['eq', 'party_name', 'Beta'] ];
        ok caught(sub { Selecto::Domain->parse($through) }), 'Domain v3 refuses computed key in through.from';

        for my $join_type (qw(right full)) {
            next unless $engine->adapter->supports("${join_type}_join");
            my $preserved = contract();
            $preserved->{source}{associations}{inventory_location}{join} = $join_type;
            $preserved->{source}{associations}{inventory_location}{where} = [ ['eq', 'party_name', 'Beta'] ];
            my $pe = Selecto::Engine->new(domain => Selecto::Domain->parse($preserved), adapter => Selecto->adapter($name, dbh => $dbh));
            is_deeply $pe->all($pe->query->select('id')->where(Selecto::Expression->not_null('inventory_location.party_name'))->order_by('id'))->{rows},
                [[1],[3]], "$join_type joins bind target restriction before computed ON key";
        }
        my $wd = contract();
        $wd->{source}{columns}{state_code}{write} = ['update'];
        $wd->{writes} = { update => {} };
        my $we = Selecto::Engine->new(domain => Selecto::Domain->parse($wd), adapter => Selecto->adapter($name, dbh => $dbh));
        my $before_write = $dbh->selectall_arrayref('SELECT * FROM orders ORDER BY id');
        my $error = caught(sub { $we->execute_write($we->write_command(operation => 'update',
            assignments => {inventory_location_id => 1}, filter => ['eq','id',1])) });
        isa_ok $error, 'Selecto::Error', 'native engine refuses synthetic owner key';
        is $error->code, 'write_field_not_writable', 'native write refusal identifies non-writable field';
        my $portable_error = caught(sub { $we->write->update->assignments(inventory_location_id => 1)
            ->filter(['id',1])->execute });
        isa_ok $portable_error, 'Selecto::Error', 'portable native builder refuses synthetic owner key';
        is $portable_error->code, 'write_field_not_writable', 'portable refusal names missing write grant';
        is_deeply $dbh->selectall_arrayref('SELECT * FROM orders ORDER BY id'), $before_write, 'write refusals preserve storage';
        $dbh->disconnect;
    };
}
done_testing;
