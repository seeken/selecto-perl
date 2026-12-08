use 5.034;
use strict;
use warnings;
use DBI ();
use Scalar::Util qw(weaken);
use Test::More;
use Selecto;
use Selecto::Limits;

# One compilation expands each query's members once. The reads that a member
# builder runs share that memory, and it keeps each query it has expanded, so
# Perl cannot give a dropped query's address to a later one.

my $x  = 'Selecto::Expression';
my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
$db->do('CREATE TABLE pf_members (id INTEGER PRIMARY KEY)');
$db->do("INSERT INTO pf_members VALUES ($_)") for 1 .. 9;

my %built  = (query => {kind => 'declared_callback'}, join => {owner_key => 'id', related_key => 'id', type => 'inner'});
my $domain = Selecto::Domain->parse({schema_version => 1, name => 'Members', schemas => {}, joins => {},
    query_members => {ctes => {map {($_ => {%built})} qw(low high outer tried)}},
    source => {source_table => 'pf_members', primary_key => 'id', fields => ['id'], columns => {id => {type => 'integer'}}, associations => {}}});

my (%wrong, $kept, $built);
my %rows   = (low => '1 2 3', high => '7 8 9');
my $adapter = Selecto->adapter(sqlite => dbh => $db);
my %members = (
    'ctes:low'  => sub {++$built; $_[0]->query->select('id')->where($x->lt('id', 4))},
    'ctes:high' => sub {$_[0]->query->select('id')->where($x->gt('id', 6))});
my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter, member_builders => {%members,
    'ctes:outer' => sub {
        my ($nested) = @_;
        for my $member (qw(low high low high)) {
            my $read = $nested->query->select('id')->with_member($member)->order_by('id');
            my $got  = join ' ', map {$_->[0]} @{$nested->all($read)->{rows}};
            $wrong{"$member: $got"}++ if $got ne $rows{$member};
        }

        # The guard: a read the builder compiled stays allocated while the
        # expansion of its members is remembered.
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
$engine->all($engine->query->select('id')->with_member('outer')) for 1 .. 5;
is_deeply \%wrong, {}, "each read of a builder gets its own member's rows";
ok $kept, 'a query stays allocated as long as its expansion is remembered';

$built = 0;
is scalar(@{$engine->all($engine->query->select('id')->with_member('tried'))->{rows}}), 3, 'a builder may run the read it returns';
is $built, 1, 'and the members of that read are built once';

# A builder that compiles itself is stopped by the limits of the first read,
# wherever its member is used.
{
    local $SIG{__WARN__} = sub {warn @_ unless $_[0] =~ /\ADeep recursion/};
    my %within = (
        'the read'      => sub {$_[0]->query->select('id')->with_member('outer')},
        'a set operand' => sub {$_[0]->query->select('id')->union_all($_[0]->query->select('id')->with_member('outer'))},
        'a subquery'    => sub {$_[0]->query->select('id')->subquery_join('child', $domain,
                $_[0]->query->select('id')->with_member('outer'), on => [{left => 'id', right => 'id'}])},
    );
    for my $place (sort keys %within) {
        for my $zone (undef, 'UTC') {
            my $calls   = 0;
            my $endless = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter(sqlite => dbh => $db),
                limits => Selecto::Limits->new(max_expression_nodes => 150), member_builders => {'ctes:outer' => sub {
                    die "still nesting\n" if ++$calls > 200;
                    $_[0]->compile($within{$place}->($_[0]));
                    return $_[0]->query->select('id');
                }});
            my $read = $within{$place}->($endless);
            $read = $read->use_timezone($zone) if $zone;
            eval {$endless->compile($read)};
            is_deeply [ref($@) ? $@->code : $@, $calls > 1], ['invalid_query', !!1],
              "a builder that compiles itself in $place, " . ($zone // 'no zone') . ': refused';
        }
    }
}
done_testing;
