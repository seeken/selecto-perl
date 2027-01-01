use 5.034;
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use Selecto::Domain ();
use Selecto::Domain::Publication ();

my $archived = {
    schema_version => 1, name => 'People', schemas => {}, joins => {},
    source => {
        source_table => 'people', primary_key => 'id', fields => [qw(id name)],
        columns => { id => {type => 'integer'}, name => {type => 'string'} },
        associations => {},
    }
};
my $live = dclone($archived);
$live->{schema_version} = 3;
delete $live->{source}{fields};
delete $live->{joins};
$live->{source}{rows} = 'shared';

my $reader = 'Selecto::Domain::Publication';
my $copy = dclone($archived);
my $loaded = $reader->parse($archived, strict => 1);
isa_ok($loaded, $reader);
is($loaded->table, 'people', 'native source');
is_deeply($archived, $copy, 'reader does not mutate the publication');
ok($reader->check($archived)->{valid}, 'offline check agrees');
ok(!eval { Selecto::Domain->parse($archived); 1 }, 'default v3 API rejects the archived document');
ok(Selecto::Domain->parse($live)->schema_version == 3, 'current reader stays usable');
ok(!eval { $reader->parse($live); 1 }, 'publication parser cannot admit v3');
ok(!$reader->check($live)->{valid}, 'archived checker does not retry v3');
for my $version (0, 3, 4, 'future') {
    my $bad = dclone($archived);
    $bad->{schema_version} = $version;
    ok(!eval { $reader->parse($bad); 1 }, "mislabelled publication $version is refused");
}
my $bad = dclone($archived);
$bad->{source}{not_a_domain_key} = 1;
ok(!eval { $reader->parse($bad, strict => 1); 1 }, 'closed source keys');
$bad = dclone($archived);
$bad->{writes} = { scope => { shraed => 1 } };
ok(!eval { $reader->parse($bad); 1 }, 'unknown scope key fails closed');
ok(!$reader->check($bad)->{valid}, 'scope failure also reported offline');

my $two = dclone($archived);
$two->{schema_version} = 2;
$two->{source}{field_order} = delete $two->{source}{fields};
my $checked = $reader->check($two);
ok($checked->{valid}, 'format 2 accepted') or diag explain $checked;
is($reader->parse($two)->fingerprint, $checked->{fingerprint}, 'load and check compute the same identity');
$two->{domain_fingerprint} = '0' x 64;
ok(!eval { $reader->parse($two); 1 }, 'mismatched identity is refused');
done_testing();
