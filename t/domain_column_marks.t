use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);

use Selecto::Domain;

# columns => {'owner.pay' => {hidden => true}} withholds one path.
my $base = {
    schema_version => 1, name => 'Jobs',
    source => {
        source_table => 'jobs', primary_key => 'id', fields => [qw(id cost owner_id)],
        columns => { map { ( $_ => { type => 'integer' } ) } qw(id cost owner_id) },
        associations => { owner => { queryable => 'people', field => 'owner', owner_key => 'owner_id', related_key => 'id', cardinality => 'one' } },
    },
    schemas => { people => {
        source_table => 'people', primary_key => 'id', fields => [qw(id pay boss_id)],
        columns => { map { ( $_ => { type => 'integer', label => "The $_" } ) } qw(id pay boss_id) },
        associations => { boss => { queryable => 'people', field => 'boss', owner_key => 'boss_id', related_key => 'id', cardinality => 'one' } },
    } },
    joins => { owner => { type => 'left', joins => { boss => { type => 'left' } } } },
};
my @paths = qw(cost owner.pay owner.boss.pay);
my $public = sub {
    my ($columns) = @_;
    my $domain = Selecto::Domain->parse( { %{ dclone($base) }, columns => $columns }, strict => 1 );
    return ( $domain, { map { ( $_ => $domain->field_is_public($_) ) } @paths } );
};

for my $path (@paths) {
    for my $mark (qw(hidden internal redacted)) {
        my ( $domain, $seen ) = $public->( { $path => { $mark => JSON::PP::true } } );
        is_deeply( $seen, { ( map { ( $_ => 1 ) } @paths ), $path => 0 }, "$mark on $path" );
        ok( $domain->resolve($path), 'the path still resolves' );
    }
}
my ( $domain, $seen ) = $public->( { 'owner.pay' => { hidden => JSON::PP::false, label => 'Wage' } } );
is_deeply( $seen, { map { ( $_ => 1 ) } @paths }, 'a mark that is off, and other keys' );
is( $domain->field_metadata('owner.pay')->{label}, 'The pay', 'other keys do not change the metadata' );

# A query retargeted to an association reads its fields as those of a root.
require Selecto::Retarget;
for my $case ( [ {}, 1, 1 ], [ { 'owner.pay' => { hidden => 1 } }, 0, 1 ], [ { 'owner.boss.pay' => { hidden => 1 } }, 1, 0 ] ) {
    my ( $columns, $pay, $boss ) = @$case;
    my ($jobs) = $public->($columns);
    my $people = Selecto::Retarget->relation_domain( $jobs,
        { path => 'owner', association => $jobs->resolve_association('owner')->{association}, primary_key => 'id' } );
    is( $people->field_is_public('pay') ? 1 : 0, $pay, 'the target of a retarget: pay with ' . join ' ', keys %$columns );
    is( $people->field_is_public('boss.pay') ? 1 : 0, $boss, 'and boss.pay' );
}

# The rows of a relationship are described by a domain of their own.
require Selecto::API::NestedInsert;
for my $mark ( undef, qw(hidden internal redacted) ) {
    my $task = {
        schema_version => 1, name => 'Tasks',
        source => {
            source_table => 'tasks', primary_key => 'id', fields => [qw(id job_id pay title)],
            columns => { ( map { ( $_ => { type => 'integer' } ) } qw(id job_id pay) ), title => { type => 'string' } },
            associations => {}
        },
        schemas => {}, joins => {},
        writes  => {
            operations => { insert => { enabled => JSON::PP::true } },
            fields     => { map { ( $_ => { insertable => JSON::PP::true } ) } qw(job_id pay title) }
        },
        ( $mark ? ( columns => { pay => { $mark => JSON::PP::true } } ) : () )
    };
    my $jobs = Selecto::Domain->parse( {
        %{ dclone($base) },
        writes => {
            operations    => { insert => { enabled => JSON::PP::true } }, fields => { cost => { insertable => JSON::PP::true } },
            relationships => { tasks => {
                enabled => JSON::PP::true, writable => JSON::PP::true, ownership => 'owned', cardinality => 'many', allowed_ops => ['insert'],
                parent_key => 'id', child_key => 'job_id', identity_fields => ['id'], max_items => 4, domain => $task
            } }
        }
    }, strict => 1 );
    my $admitted = Selecto::API::NestedInsert->admitted($jobs)->{tasks};
    is_deeply( [ sort keys %{ $admitted->{public} } ], [ $mark ? () : 'pay', 'title' ],
        'the public fields of a nested row, pay ' . ( $mark // 'open' ) );
}

# A mark is refused where the same name in redact_fields is.
my $refused = sub {
    my ( $name, $like, %changes ) = @_;
    for my $list ( { redact_fields => [$name] }, { columns => { $name => { hidden => JSON::PP::true } } } ) {
        ok( !eval { Selecto::Domain->parse( { %{ dclone($base) }, %changes, %$list }, strict => 1 ); 1 }, "$name, " . (%$list)[0] );
        like( $@ && $@->message, $like, 'is refused' );
    }
};
$refused->( 'people.pay', qr/names people\.pay, which is not a declared field path/ );
$refused->( 'boss.pay',   qr/names boss\.pay, which is not a declared field path/ );
{
    my $conditions = dclone($base);
    $conditions->{source}{associations}{owner}{conditions} = [ { left => 'cost', op => 'eq', right => 'pay' } ];
    $refused->( $_, qr/is redacted/, source => $conditions->{source} ) for qw(cost owner.pay);
}
$public->( { $_ => { label => 'Pay', hidden => JSON::PP::false } } ) for qw(people.pay boss.pay nobody);
pass('a name without a mark loads');

ok( !eval { $public->( { 'chief.pay' => { hidden => JSON::PP::true } } ); 1 }, 'an unknown first name' );
ok( !eval {
        Selecto::Domain->parse( { %{ dclone($base) }, path_aliases => { chief => 'owner.boss' },
            columns => { 'chief.pay' => { hidden => JSON::PP::true } } }, strict => 1 );
        1;
    }, 'a mark under a path alias' );
like( $@->message, qr/chief\.pay uses a path alias; a domain uses the full path owner\.boss\.pay/, 'names the full path' );

my $short = { name => 'Short', source => { table => 'jobs', fields => { id => 'integer' } } };
ok( Selecto::Domain->parse( { %$short, columns => { id => { label => 'No.' } } } ), 'the short form with a label' );
ok( !eval { Selecto::Domain->parse( { %$short, columns => { id => { hidden => 1 } } } ); 1 }, 'the short form with a mark' );
like( $@->message, qr/columns\.id requires Domain->parse with the canonical/, 'is refused as redact_fields is' );

my $report = Selecto::Domain->check( { %{ dclone($base) },
    columns => { map { ( $_ => { internal => JSON::PP::true } ) } qw(people.pay cost nothing) } } );
is_deeply( [ map { $_->{pointer} } @{ $report->{errors} } ],
    [qw(/columns/nothing /columns/people.pay)], 'check reports every such mark' );

done_testing;
