use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::SQLite;
use DBI;
my $base = {
    schema_version => 3,
    name => 'Orders',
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
            flagged_carrier => {
                to => 'parties',
                join => 'left',
                cardinality => 'one',
                through => {
                    schema => 'service_flags',
                    from => { id => 'order_id' },
                    to => { flag => 'id' },
                    where => [['eq', 'flag', 'expedite']],
                    target_key_cast => 'string',
                },
            },
        },
    },
    schemas => {
        parties => {
            source_table => 'parties',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id party_name)],
            columns => {
                id => {
                    type => 'integer',
                },
                party_name => {
                    type => 'string',
                },
            },
        },
        service_flags => {
            source_table => 'service_flags',
            rows => 'shared',
            primary_key => 'order_id',
            field_order => [qw(order_id flag)],
            columns => {
                order_id => { type => 'integer' },
                flag => { type => 'string' },
            },
        },
    },
};
ok !eval {
    Selecto::Domain->compose($base, {
        source => {
            associations => {
                flagged_carrier => {
                    through => { target_key_cast => undef },
                },
            },
        },
    });
    1;
}, 'overlay cannot mutate base bridge definition';
is ref($@) ? $@->code : '', 'overlay_changes_base', 'refused with overlay_changes_base';

my $domain = Selecto::Domain->compose($base, {
    schemas => {
        order_party_roles => {
            source_table => 'order_party_roles',
            rows => 'shared',
            primary_key => [qw(order_id party_id)],
            field_order => [qw(order_id party_id role_id)],
            columns => {
                order_id => { type => 'integer' },
                party_id => { type => 'integer' },
                role_id => { type => 'integer' },
            },
        },
    },
    source => {
        associations => {
            carrier => {
                to => 'parties',
                join => 'left',
                cardinality => 'one',
                through => {
                    schema => 'order_party_roles',
                    from => { id => 'order_id' },
                    to => { party_id => 'id' },
                    where => [['eq', 'role_id', 2]],
                },
            },
        },
    },
});
my $bridge = $domain->as_document->{source}{associations}{carrier}{through};
ok !exists $bridge->{target_key_cast}, 'overlay bridge has no cast';
is_deeply $bridge->{where}, [['eq', 'role_id', 2]], 'overlay bridge installs role filter';
ok !exists $base->{source}{associations}{carrier}, 'base is untouched';
my $dbh=DBI->connect('dbi:SQLite:dbname=:memory:','','',{RaiseError=>1});
$dbh->do($_) for ('CREATE TABLE orders(id INTEGER)','CREATE TABLE parties(id INTEGER,party_name TEXT)',
 'CREATE TABLE order_party_roles(order_id INTEGER,party_id INTEGER,role_id INTEGER)',
 'INSERT INTO orders VALUES(1)',q{INSERT INTO parties VALUES(7,'Alpha'),(8,'Beta')},
 'INSERT INTO order_party_roles VALUES(1,7,2),(1,8,1)');
my $engine=Selecto::Engine->new(domain=>$domain,adapter=>Selecto::SQLite->new(dbh=>$dbh));
my $q=$engine->query->select('id','carrier.party_name');
like $engine->compile($q)->sql, qr/ON t_carrier\.party_id = j_carrier\.id\)/, 'integer join has no cast';
is_deeply $engine->all($q)->{rows}, [[1,'Alpha']], 'composed bridge executes integer join';
ok !eval { Selecto::Domain->compose($base,{source=>{source_table=>undef}});1 }, 'required key deletion still fails strict parsing';
done_testing;
