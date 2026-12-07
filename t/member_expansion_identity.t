use 5.034;
use strict;
use warnings;
use DBI ();
use Scalar::Util qw(weaken);
use Test::More;
use Selecto;

# One compilation expands each query's members once. The reads that a member
# builder runs share that memory, and Perl gives the address of a query they
# have dropped to the next one.

my $x  = 'Selecto::Expression';
my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$db->do('CREATE TABLE pf_members (id INTEGER PRIMARY KEY)');
$db->do("INSERT INTO pf_members VALUES ($_)") for 1 .. 9;

my %built  = (query => {kind => 'declared_callback'}, join => {owner_key => 'id', related_key => 'id', type => 'inner'});
my $domain = Selecto::Domain->parse({schema_version => 1, name => 'Members', schemas => {}, joins => {},
    query_members => {ctes => {map {($_ => {%built})} qw(low high outer tried)}},
    source => {source_table => 'pf_members', primary_key => 'id', fields => ['id'], columns => {id => {type => 'integer'}}, associations => {}}});

my (%wrong, $turn, $kept, $built);
my %rows   = (low => '1 2 3', high => '7 8 9');
my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => dbh => $db), member_builders => {
    'ctes:low'   => sub {++$built; $_[0]->query->select('id')->where($x->lt('id', 4))},
    'ctes:high'  => sub {$_[0]->query->select('id')->where($x->gt('id', 6))},
    'ctes:outer' => sub {
        my ($nested) = @_;
        for (1 .. 8) {
            my $member = ++$turn % 2 ? 'low' : 'high';
            my @spacer = map {{}} 1 .. $turn % 31;
            my $read   = $nested->query->select('id')->with_member($member)->order_by('id');
            undef @spacer;
            my $got = join ' ', map {$_->[0]} @{$nested->all($read)->{rows}};
            $wrong{"$member: $got"}++ if $got ne $rows{$member};
        }
        my $read = $nested->query->select('id')->with_member('low')->use_timezone('UTC');
        $nested->compile($read);
        weaken($read);
        $kept = defined $read;
        return $nested->query->select('id');
    },
    'ctes:tried' => sub {
        my ($nested) = @_;
        my $read = $nested->query->select('id')->with_member('low');
        $nested->all($read);
        return $read;
    }});
$engine->all($engine->query->select('id')->with_member('outer')) for 1 .. 100;
is_deeply \%wrong, {}, "each read of a builder gets its own member's rows";
ok $kept, 'a query stays allocated as long as its expansion is remembered';

$built = 0;
is scalar(@{$engine->all($engine->query->select('id')->with_member('tried'))->{rows}}), 3, 'a builder may run the read it returns';
is $built, 1, 'and the members of that read are built once';
done_testing;
