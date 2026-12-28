package CommitOutcomeCases;

use 5.034;
use strict;
use warnings;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto ();
use Selecto::API ();
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Write ();

our $MESSAGE = 'The connection was lost while the write was being saved. It may have been saved.';
my $JSON = JSON::PP->new->canonical;

# Items of a tenant with their notes. Kinds are shared by all tenants.
sub contract {
    my %relation = map {
        my ($table, @more) = @$_;
        my @fields = (qw(id tenant_id), @more);
        ($table => {
            source_table => $table,
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
            field_order => \@fields,
            columns => {
                map {
                    ($_ => {
                        type => $_ eq 'name' ? 'string' : 'integer',
                        ($_ eq 'tenant_id' || $_ eq 'item_id' ? () : $_ eq 'id' ? (write => ['insert']) : (write => ['insert', 'update'])),
                    })
                } @fields,
            },
        });
    } ['co_items', qw(kind_id code name)], ['co_notes', 'item_id'];
    $relation{co_items}{associations} = {
        notes => {
            to => $relation{co_notes},
            on => { id => 'item_id' },
            join => 'left',
            cardinality => 'many',
            owned => JSON::PP::true,
            write => ['insert', 'update'],
        },
    };
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Items',
        domain_version => '1.0.0',
        source => $relation{co_items},
        writes => {
            insert => {},
            update => {},
        },
        actions => {
            add => {
                label => 'Add',
                insert => {id => 90, kind_id => 1, code => 90, name => 'action'},
            },
        },
    });
}

sub engine {
    my ($adapter) = @_;
    return Selecto::Engine->new(domain => contract(), adapter => $adapter, scope => {tenant => 7});
}

sub insert {
    my (%set) = @_;
    return Selecto::Write::Command->new(operation => 'insert', relation => 'co_items',
        assignments => {id => 90, kind_id => 1, code => $set{id} // 90, name => 'one', %set}, expected_count => 1);
}

# The ways a write goes to the database. Each stores item 90.
sub ways {
    return (
        'a write' => sub { $_[0]->execute_write(insert()) },
        'an action' => sub { $_[0]->execute_action($_[0]->plan_action({action => 'add'}), resolver => sub { 'enabled' }) },
        'a batch' => sub { $_[0]->execute_batch(Selecto::Write::Batch->new(insert(), insert(id => 91))) },
        'a nested write' => sub { $_[0]->execute_graph(Selecto::Write::Graph->new(nodes => [
            {id => 'item', command => insert()},
            {id => 'note', bindings => [{from => 'item', key => 'id', field => 'item_id'}],
                command => Selecto::Write::Command->new(operation => 'insert', relation => 'co_notes',
                    assignments => {id => 5}, expected_count => 1)}])) },
        'a transaction' => sub { $_[0]->transaction(sub { $_[0]->execute_write(insert()) }) },
    );
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}

# The answer over HTTP to a write that raised $error. %host is what a host adds.
sub answer {
    my ($error, %host) = @_;
    my $response = Selecto::API->new(domain => contract(), base_path => '/x', debug_sql => delete($host{debug_sql}) // 0)->request(
        {method => 'POST', path => '/x/write', body => {operation => 'insert', assignments => {id => 90}}},
        {write => sub { ['error', {code => $error->code, message => $error->message, details => $error->details, %host}] }});
    return ($response->{status}, $JSON->decode($response->{body})->{error}, $response->{body});
}

1;
