use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use DBI ();
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;

sub contract {
    return {
        schema_version => 3,
        name => 'Declared_direct_tenant_joins',
        label => 'Declared direct tenant joins',
        source => {
            source_table => 'join_people',
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
            field_order => [qw(id tenant_id account_id)],
            columns => {
                map {($_ => {type => 'integer'})} qw(id tenant_id account_id),
            },
            associations => {
                account => {
                    to => 'account',
                    on => { account_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
            },
        },
        schemas => {
            account => {
                source_table => 'join_accounts',
                primary_key => 'id',
                rows => { tenant => 'organization_id' },
                field_order => [qw(id organization_id name region_id)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    organization_id => {
                        type => 'integer',
                    },
                    name => {
                        type => 'string',
                    },
                    region_id => {
                        type => 'integer',
                    },
                },
                associations => {
                    region => {
                        to => 'region',
                        on => { region_id => 'id' },
                        join => 'left',
                        cardinality => 'one',
                    },
                },
            },
            region => {
                source_table => 'join_regions',
                primary_key => 'id',
                rows => { tenant => 'company_id' },
                field_order => [qw(id company_id name)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    company_id => {
                        type => 'integer',
                    },
                    name => {
                        type => 'string',
                    },
                },
            },
        },
    };
}

sub error_code {my ($call) = @_; return 'ok' if eval {$call->(); 1}; return ref($@) && $@->isa('Selecto::Error') ? $@->code : 'untyped';}

subtest 'canonical direct edges infer complete declared relation tenancy' => sub {
    my $domain = Selecto::Domain->parse(contract(), strict => 1);
    is($domain->associations->{account}->source_scope_key, 'tenant_id', 'root authored tenant field supplies source equality');
    is($domain->associations->{account}->target_scope_key, 'organization_id', 'target authored tenant field can have a different name');
    my $nested = $domain->resolve_association('account.region')->{association};
    is($nested->source_scope_key, 'organization_id', 'nested direct edge uses its immediate source relation');
    is($nested->target_scope_key, 'company_id', 'nested direct edge uses its immediate target relation');

    # Shared source -> tenanted target refuses at Domain v3 load time.
    {
        my $raw = contract();
        $raw->{source}{rows} = 'shared';
        is(error_code(sub {Selecto::Domain->parse($raw, strict => 1)}), 'invalid_domain', 'shared source -> tenanted target refuses');
    }
    # Tenanted source -> shared target -> tenanted target refuses at Domain v3 load time.
    {
        my $raw = contract();
        $raw->{schemas}{account}{rows} = 'shared';
        is(error_code(sub {Selecto::Domain->parse($raw, strict => 1)}), 'invalid_domain', 'shared intermediate -> tenanted target refuses');
    }
    # Invalid tenant column name refuses at Domain v3 load time.
    {
        my $raw = contract();
        $raw->{schemas}{account}{rows} = { tenant => 'missing' };
        is(error_code(sub {Selecto::Domain->parse($raw, strict => 1)}), 'invalid_domain',
            'inferred tenant metadata must identify an actual target relation field');
    }
    my $roundtrip = Selecto::Domain->parse($domain->as_document, strict => 1);
    is_deeply([$roundtrip->associations->{account}->source_scope_key,
        $roundtrip->resolve_association('account.region')->{association}->target_scope_key],
        ['tenant_id','company_id'], 'portable canonical v3 roundtrip retains declared relation guard semantics');
};

subtest 'through bridge with matching tenant scopes pairs all three relations' => sub {
    my $raw = contract();
    delete $raw->{source}{associations}{account}{on};
    $raw->{source}{associations}{account}{through} = {
        schema => 'bridge',
        from   => { id => 'person_id' },
        to     => { account_id => 'id' },
    };
    $raw->{schemas}{bridge} = {
        source_table => 'bridges',
        primary_key => [qw(person_id account_id)],
        rows => { tenant => 'tenant_id' },
        field_order => [qw(person_id account_id tenant_id)],
        columns => {
            map { ($_ => {type => 'integer'}) } qw(person_id account_id tenant_id),
        },
    };
    my $through = Selecto::Domain->parse($raw, strict => 1)->associations->{account}->through;
    is($through->{source_scope_key}, 'tenant_id', 'through pairs source tenant');
    is($through->{through_scope_key}, 'tenant_id', 'through pairs bridge tenant');
    is($through->{target_scope_key}, 'organization_id', 'through pairs target tenant');
};

sub check_live_reads {
    my ($dbh, $backend) = @_;
    my $initial;
    $dbh->do('CREATE TEMP TABLE join_people(id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, account_id INTEGER)');
    $dbh->do('CREATE TEMP TABLE join_accounts(id INTEGER, organization_id INTEGER, name TEXT, region_id INTEGER, UNIQUE(organization_id,id))');
    $dbh->do('CREATE TEMP TABLE join_regions(id INTEGER, company_id INTEGER, name TEXT, UNIQUE(company_id,id))');
    $dbh->do(q{INSERT INTO join_people VALUES(1,7,101),(2,7,201),(3,7,102),(4,7,NULL),(5,7,999),(8,8,201)});
    $dbh->do(q{INSERT INTO join_accounts VALUES(101,7,'Own beta',301),(102,7,'Own alpha',302),(101,8,'Foreign collision',301),(201,8,'Foreign only',303)});
    $dbh->do(q{INSERT INTO join_regions VALUES(301,7,'Own region'),(301,8,'Foreign region collision'),(302,8,'Foreign region only'),(303,8,'Foreign region')});
    my $snapshot = sub {return [map {$dbh->selectall_arrayref('SELECT * FROM '.$_.' ORDER BY 1,2')} qw(join_people join_accounts join_regions)];};
    $initial = $snapshot->();
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(contract(), strict => 1), adapter => Selecto->adapter($backend => (temporary_relations => 1,dbh => $dbh)), scope => {tenant => 7});
    my $rows = $engine->all($engine->query->select('id', 'account.name', 'account.region.name')->order_by('id'))->{rows};
    is_deeply($rows, [[1,'Own beta','Own region'],[2,undef,undef],[3,'Own alpha',undef],[4,undef,undef],[5,undef,undef]], 'both actual direct edges prevent foreign matches without duplicate/drop root rows');
    is_deeply($engine->all($engine->query->select('id')->where(Selecto::Expression->eq('account.name','Foreign only')))->{rows}, [], 'foreign joined values cannot drive root membership');
    is_deeply($engine->all($engine->query->select('id')->where(Selecto::Expression->eq('account.region.name','Foreign region only')))->{rows}, [], 'foreign nested joined values cannot drive root membership');
    my $many = contract();
    $many->{source}{associations}{account}{cardinality} = 'many';
    my $collection = Selecto::Engine->new(domain => Selecto::Domain->parse($many, strict => 1), adapter => $engine->adapter, scope => {tenant => 7});
    is_deeply($collection->all($collection->query->select('id', Selecto::Expression->related_count('account','id')->as('n'))->order_by('id'))->{rows}, [[1,1],[2,0],[3,1],[4,0],[5,0]], 'actual correlated counts use inferred equality');
    my $computed = contract();
    push @{$computed->{source}{field_order}}, 'account_exists';
    $computed->{source}{columns}{account_exists} = {type => 'boolean', computed => {kind => 'predicate', expression => ['exists', 'account']}};
    my $exists = Selecto::Engine->new(domain => Selecto::Domain->parse($computed, strict => 1), adapter => $engine->adapter, scope => {tenant => 7});
    is_deeply([map {[$_->[0], $_->[1] ? 1 : 0]} @{$exists->all($exists->query->select('id','account_exists')->order_by('id'))->{rows}}], [[1,1],[2,0],[3,1],[4,0],[5,0]], 'actual computed EXISTS cannot see foreign-only targets');
    $many->{schemas}{account}{associations}{region}{cardinality} = 'many';
    my $nested_collection = Selecto::Engine->new(domain => Selecto::Domain->parse($many, strict => 1), adapter => $engine->adapter, scope => {tenant => 7});
    my $nested_rows = $nested_collection->all($nested_collection->query->select('id',
        Selecto::Expression->related_collection('account', ['name', {
            key => 'regions', expression => Selecto::Expression->related_collection('account.region', ['name']),
        }])->as('accounts'))->order_by('id'))->{rows};
    is_deeply($nested_rows,
        [[1,[{name => 'Own beta', regions => [{name => 'Own region'}]}]], [2,[]],
            [3,[{name => 'Own alpha', regions => []}]], [4,[]], [5,[]]],
        'actual nested correlated JSON collections scope both immediate relation edges');
    if ($backend eq 'postgresql') {
        my $lateral_raw = contract();
        $lateral_raw->{source}{associations}{account}{join_strategy} = 'lateral_lookup';
        $lateral_raw->{schemas}{account}{associations}{region}{join_strategy} = 'lateral_lookup';
        my $lateral = Selecto::Engine->new(domain => Selecto::Domain->parse($lateral_raw, strict => 1), adapter => $engine->adapter, scope => {tenant => 7});
        is_deeply($lateral->all($lateral->query->select('id','account.name','account.region.name')->order_by('id'))->{rows},
            [[1,'Own beta','Own region'],[2,undef,undef],[3,'Own alpha',undef],[4,undef,undef],[5,undef,undef]],
            'actual PostgreSQL lateral lookups keep inferred tenant equality inside each lookup');
    }
    is_deeply($snapshot->(), $initial, 'all actual joined/correlated reads preserve every tenant row');
}

subtest 'actual SQLite joined and correlated reads preserve root rows and hide foreign collisions' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('PRAGMA temp_store = MEMORY');
    check_live_reads($dbh, 'sqlite');
    $dbh->disconnect;
};

subtest 'actual PostgreSQL joined, correlated and lateral reads' => sub {
    my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL};
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured' unless defined($url) && $url ne '';
    require DBD::Pg;
    require Selecto::Certification;
    my ($dsn, $username, $password) = Selecto::Certification::_connection_parts($url);
    my $dbh = DBI->connect($dsn, $username, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    check_live_reads($dbh, 'postgresql');
    $dbh->disconnect;
};

subtest 'six native dialect compilers retain inferred joins and bound parameters' => sub {
    for my $backend (qw(postgresql sqlite duckdb mysql mariadb)) {
        my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse(contract(), strict => 1),
            adapter => Selecto->adapter($backend => (temporary_relations => 1,dbh => TestSelecto::DBH->new)), scope => {tenant => 7});
        my $statement = $engine->compile($engine->query->select(Selecto::Expression->literal(99)->as('literal'),
            'account.name','account.region.name')->where(Selecto::Expression->eq('id', 1)));
        my $sql = $statement->sql;
        $sql =~ s/[\"`\[\]]//g;
        # DuckDB compares identity pairs by catalog type (exact value or bytes).
        my $pair = sub { $backend eq 'duckdb'
            ? qr/TRY_CAST\($_[0] AS DECIMAL\(38,0\)\) = TRY_CAST\($_[1] AS DECIMAL\(38,0\)\)/ : qr/$_[0] = $_[1]/ };
        like($sql, $pair->('s0\.tenant_id', 'j_account\.organization_id'), "$backend direct join has column equality");
        like($sql, $pair->('j_account\.organization_id', 'j_account__region\.company_id'), "$backend nested join uses immediate parent tenancy");
        is_deeply($statement->params, [99,7,1], "$backend inferred keys add no binds or reorder native binds");
    }
};

done_testing;
