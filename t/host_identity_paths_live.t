use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;
use Selecto::CannedPage ();
use Selecto::Write ();

# Host-installed scope reaches tenant or site identity along every path, and
# compares there as PostgreSQL compares it (on MySQL and MariaDB: by utf8mb4
# bytes for text, under default case- and accent-folding, PAD SPACE
# collations). PostgreSQL is the oracle: every backend must return its rows.

my $x = 'Selecto::Expression';
my $json = JSON::PP->new->canonical;
my @backends = (['sqlite', sub {
    DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1})
}]);
if (my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL}) {
    push @backends, ['postgresql', sub {
        require Selecto::Certification;
        my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($url);
        my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1, pg_enable_utf8 => 1});
        $dbh->do('SET client_min_messages TO warning');
        return $dbh;
    }] if eval { require DBD::Pg; 1 };
}
my %my_url;
for my $spec (['mysql', 'SELECTO_PERL_TEST_MYSQL_URL'], ['mariadb', 'SELECTO_PERL_TEST_MARIADB_URL']) {
    my ($kind, $env) = @$spec;
    next unless defined($ENV{$env}) && $ENV{$env} ne '' && eval { require DBD::MariaDB; require Selecto::Certification; 1 };
    $my_url{$kind} = $ENV{$env};
    push @backends, [$kind, sub { my_connect($kind) }];
}
plan skip_all => 'no live PostgreSQL, MySQL or MariaDB is configured' unless @backends > 1;

sub my_connect {
    my ($kind) = @_;
    my ($dsn, $user, $password) = Selecto::Certification::_connection_parts($my_url{$kind}, $kind);
    my $dbh = DBI->connect($dsn, $user, $password, {RaiseError => 1, PrintError => 0, AutoCommit => 1,
        mariadb_client_found_rows => 1});
    $dbh->do(q{SET time_zone = '+00:00'});
    return $dbh;
}

sub outcome {
    my ($code) = @_;
    my $value = eval { $code->() };
    return $value unless $@;
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error')
        ? 'ERR ' . $error->code . (($error->details // {})->{reason} ? '/' . $error->details->{reason} : '') : "DIED $error";
}

sub relation {
    my ($table, %columns) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %columns],
        columns => {
            map { ($_ => ref($columns{$_}) ? $columns{$_} : defined($columns{$_}) ? {type => $columns{$_}} : {type => 'unknown'}) } keys %columns,
        },
        associations => {},
    };
}

sub ids { '[' . join(',', sort { $a <=> $b } map { $_->[0] } @{$_[0]}) . ']' }

for my $backend (@backends) {
    my ($name, $connect) = @$backend;
    my $my = $name eq 'mysql' || $name eq 'mariadb';

    subtest "$name computed fields in host predicates compare as identity" => sub {
        my $dbh = $connect->();
        $dbh->do('DROP TABLE IF EXISTS selecto_hip_items');
        $dbh->do('CREATE TABLE selecto_hip_items (id INT PRIMARY KEY, org_key VARCHAR(16), site_id INT)');
        $dbh->do(q{INSERT INTO selecto_hip_items VALUES (1, 't1', 1), (2, 'T1', 1), (3, 't1 ', 1), (4, 'tı', 1)});
        my $case = sub { ['case', [$_[0], ['literal', 'y']], ['else', ['literal', 'n']]] };
        my $source = relation('selecto_hip_items', id => 'integer', org_key => 'string', site_id => 'integer',
            mine => {type => 'boolean', computed => {kind => 'predicate', expression => ['eq', 'org_key', 't1']}},
            mine_or => {type => 'boolean', computed => {kind => 'predicate', expression => ['or', [['eq', 'org_key', 't1'], ['eq', 'org_key', 'zz']]]}},
            mine_not => {type => 'boolean', computed => {kind => 'predicate', expression => ['not', ['ne', 'org_key', 't1']]}},
            flag => {type => 'string', computed => {kind => 'expression', expression => $case->(['eq', 'org_key', 't1'])}},
            flag_in => {type => 'string', computed => {kind => 'expression', expression => $case->(['in', 'org_key', ['t1']])}},
            flag_nest => {type => 'string', computed => {kind => 'expression', expression => ['field', 'flag']}},
            flag_coal => {type => 'string', computed => {kind => 'expression',
                expression => ['coalesce', ['case', [['eq', 'org_key', 't1'], ['literal', 'y']]], ['literal', 'n']]}},
            flag_txt => {type => 'string', computed => {kind => 'expression',
                expression => ['case', [['gt', 'id', 0], ['field', 'org_key']], ['else', ['literal', 'x']]]}});
        my $domain = Selecto::Domain->parse({schema_version => 3, name => 'HostComputed', source => $source});
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        for my $case (
            ['mine = true', $x->eq('mine', 1)],
            ['bare mine', $x->field('mine')],
            ['NOT (mine = false)', $x->not($x->eq('mine', 0))],
            ['mine IN (true)', $x->in('mine', [1])],
            ['mine_or', $x->eq('mine_or', 1)],
            ['mine_not', $x->eq('mine_not', 1)],
            ['flag = y', $x->eq('flag', 'y')],
            ['flag IN (y)', $x->in('flag', ['y'])],
            ['NOT (flag <> y)', $x->not($x->ne('flag', 'y'))],
            ['flag_in = y', $x->eq('flag_in', 'y')],
            ['nested computed flag', $x->eq('flag_nest', 'y')],
            ['coalesced CASE', $x->eq('flag_coal', 'y')],
            ['CASE yielding the tenant column', $x->eq('flag_txt', 't1')],
        ) {
            my ($label, $predicate) = @$case;
            my $engine = Selecto::Engine->new(adapter => $adapter, domain => $domain->with_required_predicate($predicate));
            my $statement = $engine->compile($engine->query->select('id'));
            my $markers = () = $statement->sql =~ /\?|\$\d+/g;
            is($markers, scalar(@{$statement->params}), "$label: one parameter per placeholder");
            is(outcome(sub { ids($engine->all($engine->query->select('id'))->{rows}) }), '[1]',
                "$label reads only the exact 't1' row");
        }
        my $engine = Selecto::Engine->new(adapter => $adapter, domain => $domain);
        unlike($engine->compile($engine->query->select('id')->where($x->eq('mine', 1)))->sql, qr/AS BINARY/,
            'a caller filter on a computed predicate compiles plainly');
        $dbh->do('DROP TABLE selecto_hip_items');
    };

    subtest "$name a joined relation's computed field compiles over the join" => sub {
        my $dbh = $connect->();
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(selecto_hip_j selecto_hip_ja);
        $dbh->do('CREATE TABLE selecto_hip_j (id INT PRIMARY KEY, acc_id INT)');
        $dbh->do('CREATE TABLE selecto_hip_ja (id INT PRIMARY KEY, site VARCHAR(8))');
        $dbh->do('INSERT INTO selecto_hip_j VALUES (1, 1), (2, 2), (3, 3), (4, 4)');
        $dbh->do(q{INSERT INTO selecto_hip_ja VALUES (1, 's1'), (2, 'S1'), (3, 's1 '), (4, 's2')});
        my $source = relation('selecto_hip_j', id => 'integer', acc_id => 'integer');
        $source->{associations} = {a => {to => 'acc', on => {acc_id => 'id'}, join => 'left', cardinality => 'one'}};
        my $domain = Selecto::Domain->parse({schema_version => 3, name => 'JoinedComputed', source => $source,
            schemas => {acc => relation('selecto_hip_ja', id => 'integer', site => 'string',
                is_s1 => {type => 'boolean', computed => {kind => 'predicate', expression => ['eq', 'site', 's1']}},
                flag => {type => 'string', computed => {kind => 'expression',
                    expression => ['case', [['eq', 'site', 's1'], ['literal', 'y']], ['else', ['literal', 'n']]]}})}});
        my $adapter = Selecto->adapter($name => (dbh => $dbh));
        for my $case (['a.is_s1 = true', $x->eq('a.is_s1', 1)], ['a.flag = y', $x->eq('a.flag', 'y')]) {
            my $engine = Selecto::Engine->new(adapter => $adapter, domain => $domain->with_required_predicate($case->[1]));
            is(outcome(sub { ids($engine->all($engine->query->select('id'))->{rows}) }), '[1]', "$case->[0] reads the exact row");
        }
        $dbh->do("DROP TABLE IF EXISTS $_") for qw(selecto_hip_j selecto_hip_ja);
    };

    next if $name eq 'sqlite';

    subtest "$name canned page dataset predicate and request scope are host scope" => sub {
        my $dbh = $connect->();
        $dbh->do('DROP TABLE IF EXISTS selecto_hip_page');
        $dbh->do('CREATE TABLE selecto_hip_page (id INT PRIMARY KEY, title VARCHAR(40), site VARCHAR(16), brand VARCHAR(16))');
        $dbh->do(q{INSERT INTO selecto_hip_page VALUES (1, 'a', 's1', 'N'), (2, 'b', 'S1', 'N'), (3, 'c', 's1 ', 'N'), (4, 'd', 's2', 'N')});
        my $domain = Selecto::Domain->parse({schema_version => 3, name => 'Items',
            source => relation('selecto_hip_page', id => 'integer', title => 'string', site => 'string', brand => 'string')});
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($name => (dbh => $dbh)));
        for my $case (['dataset predicate', $x->eq('site', 's1'), undef], ['request scope', undef, $x->eq('site', 's1')],
            ['request scope OR', undef, $x->any([$x->eq('site', 's1'), $x->eq('site', 'zz')])]) {
            my ($label, $dataset, $scope) = @$case;
            my $page = Selecto::CannedPage->new(id => 'p', domain => $domain,
                dataset => {query => defined($dataset) ? $engine->query->where($dataset) : $engine->query, entity_key => ['id']},
                views => [{id => 'list', kind => 'detail', query => $engine->query->select('id', 'title')->order_by('id')}],
                controls => [{id => 'brand', kind => 'facet', field => 'brand', values => {source => 'dataset', limit => 30}}],
                initial_state => {view => 'list', filters => {}});
            for my $options (undef, $name eq 'postgresql' ? ({max_rows => 100}) : ()) {
                my $mode = $options ? 'bounded' : 'plain';
                my $result = outcome(sub {
                    my $run = $page->run($engine, {view => 'list', page => 1, limit => 25}, $scope, $options);
                    ids($run->{rows}) . " total=$run->{total} facet=" . join(',', map { $_->{count} } @{$run->{facets}{brand}{options}});
                });
                is($result, '[1] total=1 facet=1', "$label ($mode): rows, total and facet counts are exact");
            }
        }
        $dbh->do('DROP TABLE selecto_hip_page');
    };

    next unless $my;

    subtest "$name an adapter of the other server family is refused" => sub {
        my $other = $name eq 'mysql' ? 'mariadb' : 'mysql';
        plan skip_all => "no $other server is configured" unless $my_url{$other};
        my $dbh = my_connect($other);
        $dbh->do('DROP TABLE IF EXISTS selecto_hip_family');
        $dbh->do('CREATE TABLE selecto_hip_family (id INT PRIMARY KEY, org_key VARCHAR(16))');
        $dbh->do(q{INSERT INTO selecto_hip_family VALUES (1, 't7'), (2, 'T7')});
        my $domain = Selecto::Domain->parse({
            schema_version => 3,
            name => 'Family',
            source => relation('selecto_hip_family', id => 'integer', org_key => {type => 'string', write => ['update']}),
            writes => {update => {bulk => JSON::PP::true, expected_cardinality => 'many'}},
        });
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($name => (dbh => $dbh)));
        is(outcome(sub { $engine->all($engine->query->select('id')); 'ok' }), 'ERR invalid_connection/server_family',
            "a $name adapter on a $other server refuses a read");
        is(outcome(sub { my $stream = $engine->stream($engine->query->select('id')); 1 while $stream->next; 'ok' }),
            'ERR invalid_connection/server_family', 'and a stream');
        is(outcome(sub {
            $engine->execute_write(Selecto::Write::Command->new(operation => 'update', relation => 'selecto_hip_family',
                assignments => {org_key => 'zz'}, predicate => $x->eq('id', 1)));
            'ok';
        }), 'ERR invalid_connection/server_family', 'and a write');
        is($dbh->selectrow_array('SELECT org_key FROM selecto_hip_family WHERE id = 1'), 't7', 'the refused write changed nothing');
        $dbh->do('DROP TABLE selecto_hip_family');
    };
}

done_testing;
