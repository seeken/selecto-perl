use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto;
use Selecto::OperationBudget;
use Selecto::Telemetry;
use lib 't/lib';
use TestPostgreSQL;
use TestReadClock;

# A read without a zone is checked against its limits once. The compiler's own
# copies with the zone set need no second walk, but stay within the same limits
# as if they had one. Any other query is walked.

my $x = 'Selecto::Expression';
{
    package TestReadClock::Wider;
    our @ISA = ('Selecto::Query');
    sub use_timezone {return $_[0]->SUPER::use_timezone($_[1])->select(('day') x 40)}
}

for my $backend (qw(postgresql duckdb)) {
    subtest $backend => sub {
        plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured'
          if $backend eq 'postgresql' && !TestPostgreSQL->configured;
        plan skip_all => 'DBD::DuckDB unavailable'
          if $backend eq 'duckdb' && !eval {require DBD::DuckDB; 1};
        my $db = TestReadClock::connect($backend);
        TestReadClock::setup($db);
        $db->do("SET TIME ZONE 'Asia/Tokyo'");
        my $e      = TestReadClock::engine($backend, $db);
        my $engine = sub {
            my ($limits, %options) = @_;
            return Selecto::Engine->new(domain => $e->domain, adapter => $e->adapter,
                limits => Selecto::Limits->new(%$limits), %options);
        };

        my ($samples, $walks) = (0, 0);
        my $class  = ref $e->adapter;
        my $sample = $class->can('_sample_read_clock');
        my $walk   = Selecto::OperationBudget->can('check_tree');
        no strict 'refs';
        no warnings 'redefine';
        local *{"${class}::_sample_read_clock"} = sub {++$samples; goto &$sample};
        local *Selecto::OperationBudget::check_tree = sub {
            my (undef, undef, %options) = @_;
            ++$walks if ($options{label} // '') eq 'query';
            goto &$walk;
        };
        use strict 'refs';
        my $run = sub {
            my ($with, $query) = @_;
            ($samples, $walks) = (0, 0);
            return eval {$with->compile($query); 1} ? 'ok' : $@->code . ': ' . $@->message;
        };

        my $query = $e->query->select('id')->where($x->all($x->date_shortcut('day', 'today'), $x->in('id', [1, 2, 3])));
        is $run->($e, $query), 'ok', 'a dated read';
        is "$samples $walks", '1 1', 'takes one sample and one walk';
        is $run->($e, $query->as_of('yesterday')), 'ok', 'a symbolic as_of';
        cmp_ok $walks, '>', 1, 'is walked again once it is resolved';

        # Exactly at each limit and one past it.
        my $budget = Selecto::OperationBudget->new;
        my $bytes  = $budget->check_tree($query, allowed_base_classes => ['Selecto::Query'],
            allowed_classes => [qw(Selecto::Expression Selecto::Domain Selecto::Domain::Association)]);
        my $nodes = $budget->{counts}{max_expression_nodes};
        my ($depth) = grep {$run->($engine->({max_expression_depth => $_}), $query) eq 'ok'} 1 .. 40;
        my $zone  = length 'Asia/Tokyo';
        for my $case (
            ['the bytes of the query and its zone', {max_state_bytes => $bytes + $zone}, 'ok', 1],
            ['one byte less',                       {max_state_bytes => $bytes + $zone - 1}, 'query bytes', 1],
            ['room for UTC only',                   {max_state_bytes => $bytes + 3}, 'query bytes', 1],
            ['no room for UTC',                     {max_state_bytes => $bytes + 2}, 'query bytes', 0],
            ['no room for the query',               {max_state_bytes => $bytes - 1}, 'query bytes', 0],
            ['the nodes of the query',              {max_expression_nodes => $nodes}, 'ok', 1],
            ['one node less',                       {max_expression_nodes => $nodes - 1}, 'query nodes', 0],
            ['the depth of the query',              {max_expression_depth => $depth}, 'ok', 1],
            ['one level less',                      {max_expression_depth => $depth - 1}, 'query depth', 0],
            ['one parameter too many',              {max_generated_parameters => 3}, 'generated parameters', 0],
        ) {
            my ($label, $limits, $expected, $count) = @$case;
            like $run->($engine->($limits), $query), qr/\A(?:invalid_query: )?\Q$expected\E/, $label;
            is $samples, $count, "$label: samples";
        }

        my $contract = TestReadClock::domain()->contract;
        $contract->{query_members} = {ctes => {peers => {source => 'peer', query => {select => ['id']},
            join => {owner_key => 'id', related_key => 'id', type => 'inner'}}}};
        my $declared = TestReadClock::engine($backend, $db, domain => Selecto::Domain->parse($contract));
        is $run->($declared, $declared->query->select('id')->where($query->predicate)->with_member('peers')), 'ok', 'a declared member';
        is $walks, 5, 'makes a larger query, which both compilations walk, and its own';

        # Queries that host code supplied or changed.
        my %narrow = (max_expression_nodes => $nodes + 20);
        is $run->($engine->(\%narrow), $query), 'ok', 'a limit with a little room';
        my $wider = bless {%$query}, 'TestReadClock::Wider';
        like $run->($engine->(\%narrow), $wider), qr/\Ainvalid_query: query nodes/, 'a copy made by a query subclass is walked';
        {
            my $resolve = $class->can('resolve_read_query');
            no strict 'refs';
            local *{"${class}::resolve_read_query"} = sub {$resolve->(@_)->select(('day') x 40)};
            like $run->($engine->(\%narrow), $query), qr/\Ainvalid_query: query nodes/, 'so is a query an adapter replaced';
        }
        my $changed = $e->query->select('id')->where($query->predicate);
        my $observed = $engine->(\%narrow, telemetry => Selecto::Telemetry->new(observer => sub {
            $changed->{selections} = [($changed->{selections}[0]) x 40] if $walks == 1;
        }));
        like $run->($observed, $changed), qr/\Ainvalid_query: query nodes/, 'and a query an observer changed after the first walk';
    };
}
done_testing;
