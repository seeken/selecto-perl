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

done_testing;
