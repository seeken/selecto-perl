use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use lib 't/lib';
use Selecto;
use Selecto::SQLite ();
use TestSelecto;

# An exception that the library did not raise, such as the one of a host's
# signal handler, can arrive at any moment. It must reach the host as it is,
# also where the library tries a piece of work and has an answer for a failure.
BEGIN { eval { require DBI; require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite is required' }

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef,
    {RaiseError => 1, PrintError => 0, AutoCommit => 1});
$dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, label TEXT)');
$dbh->do(q{INSERT INTO records VALUES (1, 'one')});
$dbh->do('CREATE TABLE seen_records (id INTEGER PRIMARY KEY, seen TEXT)');
$dbh->do(q{INSERT INTO seen_records VALUES (1, '2026-06-10 12:00:00')});
my %seen = (id => {type => 'integer'}, seen => {type => 'utc_datetime'}, picked => {type => 'utc_datetime',
    computed => {kind => 'expression', expression => ['coalesce', ['field', 'seen'], ['field', 'seen']]}});
sub seen_domain {
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Seen',
        source => {
            source_table => 'seen_records',
            rows => 'shared',
            primary_key => 'id',
            field_order => [sort keys %seen],
            columns => \%seen,
        },
    });
}
my $domain = TestSelecto::writable_domain(
    name => 'Records', table => 'records', fields => {id => 'integer', label => 'string'});
sub engine {
    return Selecto::Engine->new(domain => $domain, adapter => Selecto::SQLite->new(dbh => $dbh));
}
my $E = 'Selecto::Expression';

my $id = 100;
my %operation = (
    read => sub {
        my $engine = engine();
        return $engine->all($engine->query->select('id', 'label')->where($E->eq('id', 1)));
    },
    computed => sub {
        my $engine = Selecto::Engine->new(domain => seen_domain(), adapter => Selecto::SQLite->new(dbh => $dbh));
        return $engine->all($engine->query->select('id')->where($E->eq('picked', '2026-06-10T12:00:00Z')));
    },
    joined => sub {
        my $seen   = seen_domain();
        my $engine = Selecto::Engine->new(domain => $seen, adapter => Selecto::SQLite->new(dbh => $dbh));
        my $inner  = Selecto::Query->new->select('id', $E->coalesce($E->field('seen'), $E->field('seen'))->as('t'));
        return $engine->all($engine->query->select('id')->with_cte('o', $seen, $inner, columns => ['id', 't'],
            join => {owner_key => 'id', related_key => 'id'})->where($E->eq('o.t', '2026-06-10T12:00:00Z')));
    },
    write => sub {
        my $values = {id => ++$id, label => 'new'};
        return engine()->transaction(sub { $_[0]->write->insert->assignments($values)->execute });
    },
);
sub stored { return $dbh->selectrow_array('SELECT COUNT(*) FROM records') }

# Runs an operation while the named function, called from $caller, throws.
# Returns the failure, and how often the function threw.
sub failure_of {
    my ($operation, $function, $caller, $exception) = @_;
    no strict 'refs';
    no warnings 'redefine';
    my ($thrown, $original) = (0, \&{$function});
    local *{$function} = sub {
        for (my $level = 1; !$thrown && (my @frame = caller($level)); $level++) {
            next unless $frame[3] eq $caller;
            $thrown++;
            die $exception;
        }
        goto &$original;
    };
    my $failure = eval { $operation{$operation}->(); 1 } ? undef : $@;
    return ($failure, $thrown);
}

for my $place (
    ['is the write nested?', 'write', 'Selecto::Domain::WriteContract::compile', 'Selecto::Write::NestedGraph::nested'],
    ['a statement for the cache', 'read', 'Selecto::SQL::_compile_single', 'Selecto::CompileCache::render'],
    ['the storage behind a write', 'write', 'Selecto::SQLite::Ownership::table', 'Selecto::SQLite::Ownership::plan_storage'],
    ['the type of a field', 'computed', 'Selecto::Domain::resolve', 'Selecto::SQL::_declared_form'],
    ['a computed field', 'computed', 'Selecto::ValueExpression::parse', 'Selecto::SQL::_computed_form'],
    ['the domain of a nested query', 'joined', 'Selecto::SQL::_selection_domain', 'Selecto::SQL::_selected_forms'],
    ['the sources of a nested query', 'joined', 'Selecto::SQL::_query_sources', 'Selecto::SQL::_selected_forms'],
    ['what the adapter can write', 'write', 'Selecto::SQLite::write_capabilities', 'Selecto::Write::Capabilities::preflight'],
) {
    my ($name, $operation, $function, $caller) = @$place;
    subtest $name => sub {
        my $before = stored();
        my $host = bless {}, 'Host::Timeout';
        my ($failure, $thrown) = failure_of($operation, $function, $caller, $host);
        is $thrown, 1, 'the exception is thrown inside the work';
        ok ref($failure) && refaddr($failure) == refaddr($host), 'an object reaches the host as it is'
            or diag explain $failure;

        ($failure, $thrown) = failure_of($operation, $function, $caller, "host timeout\n");
        is $thrown, 1, 'the string is thrown inside the work';
        if ($function =~ /write_capabilities/) {

            # The report is code of the adapter, so its text stays private.
            is ref($failure) && $failure->code, 'invalid_write_capabilities',
                'a string is a failed report of the adapter';
        }
        else {
            is $failure, "host timeout\n", 'a string reaches the host as it is';
        }

        my $refusal = Selecto::Error->new(code => 'invalid_domain', message => 'refused');
        ($failure, $thrown) = failure_of($operation, $function, $caller, $refusal);
        is $thrown, 1, 'the refusal is thrown inside the work';
        ok !ref($failure) || refaddr($failure) != refaddr($refusal), 'a refusal keeps the answer of the library';
        is stored(), $before + ($operation eq 'write' && !defined($failure) ? 1 : 0),
            'no failed write is stored';
    };
}

{
    package Host::Dialect;
    use Mojo::Base 'Selecto::SQLite';
    has 'exception';
    sub _validate_write_intent { die $_[0]->exception }
}

subtest 'what the dialect refuses' => sub {
    my $failure = sub {
        my $engine = Selecto::Engine->new(domain => $domain,
            adapter => Host::Dialect->new(dbh => $dbh, exception => $_[0]));
        return eval { $engine->write->insert->assignments({id => ++$id, label => 'new'})->execute; 1 } ? undef : $@;
    };
    my $before = stored();
    my $host = bless {}, 'Host::Timeout';
    my $refusal = Selecto::Error->new(code => 'invalid_write', message => 'refused');
    for my $case (['an exception', $host], ['a refusal', $refusal]) {
        my ($name, $exception) = @$case;
        my $given = $failure->($exception);
        ok ref($given) && refaddr($given) == refaddr($exception), "$name reaches the host as it is";
    }
    my $given = $failure->("host timeout\n");
    is ref($given) && $given->code, 'invalid_write_capabilities', 'a string is a failure of the adapter';
    is stored(), $before, 'no write is stored';
};

subtest 'an error of the database leaves the storage unproven' => sub {
    no warnings 'redefine';
    my $original = \&Selecto::SQLite::Ownership::table;
    local *Selecto::SQLite::Ownership::table = sub {
        $dbh->selectrow_array('SELECT missing FROM records');
        goto &$original;
    };
    my $failure = eval { $operation{write}->(); 1 } ? undef : $@;
    is ref($failure) && $failure->code, 'required_data_rule_pending', 'the write is refused';
};

is_deeply $operation{$_}->()->{rows}, [[1]], "$_ times are read without an exception" for qw(computed joined);
is_deeply $operation{read}->()->{rows}, [[1, 'one']], 'the read answers without an exception';
ok $operation{write}->(), 'the write runs without an exception';

done_testing;
