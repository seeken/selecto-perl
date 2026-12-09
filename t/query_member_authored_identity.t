use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Query ();
use Selecto::QueryMember ();
use Selecto::SQL ();

# A member's filter is authored by the domain, and the compilers that compare
# text exactly for host scope (MySQL, MariaDB, DuckDB) know it by identity:
# the predicate a member's query carries must be the very object its member
# domain lists as authored. Sealing a loaded domain copies what it holds, so
# a list of copies silently turns every authored filter into a caller's
# filter, compared by the column's collation. This needs no database: the
# first half checks the identity itself, the second what MySQL and MariaDB
# compile from it.

sub relation {
    my ($table, %columns) = @_;
    return {source_table => $table, primary_key => 'id', fields => [sort keys %columns],
        columns => {map { ($_ => {type => $columns{$_}}) } keys %columns}, associations => {}};
}

my $filter = ['and', ['eq', 'site', 's1'], ['or', ['between', 'label', 'a', 'm'], ['starts_with', 'label', 'z']]];
my $domain = Selecto::Domain->parse({schema_version => 1, name => 'Members',
    source => relation('ami_root', id => 'integer', site => 'string'),
    schemas => {mem => relation('ami_mem', id => 'integer', parent_id => 'integer', root_id => 'integer', site => 'string', label => 'string')},
    joins => {},
    query_members => {
        ctes => {
            plain => {source => 'mem', query => {select => ['root_id', {as => 'n', aggregate => 'count'}], filter => $filter, group_by => ['root_id']},
                join => {owner_key => 'id', related_key => 'root_id', type => 'left'}},
            tree => {kind => 'recursive', source => 'mem',
                base => {select => ['id', 'root_id'], filter => ['eq', 'site', 's1']},
                step => {select => ['id', 'root_id'], filter => ['ne', 'label', 'skip']},
                step_join => {owner_key => 'parent_id', related_key => 'id'},
                join => {owner_key => 'id', related_key => 'root_id', type => 'left'}},
        },
        laterals => {lat => {source => 'mem', query => {select => ['label'], filter => $filter, order_by => [['id', 'asc']], limit => 5},
            correlations => {root_id => 'id'}, join_type => 'left'}},
        subqueries => {sub => {source => 'mem', query => {select => ['root_id', 'label'], filter => $filter},
            on => [{left => 'id', right => 'root_id'}], type => 'left'}},
    }});

# Every source a query carries, as [member domain, its queries].
sub sources {
    my ($query) = @_;
    return map { [$_->{domain}, grep { defined } @{$_}{qw(query anchor recursive_query)}] }
        grep { ref($_) eq 'HASH' && defined $_->{domain} }
        @{$query->ctes}, @{$query->lateral_joins}, @{$query->subqueries};
}

for my $member (qw(plain tree lat sub)) {
    my $expanded = Selecto::QueryMember->expand($domain, Selecto::Query->new->select('id')->with_member($member));
    my @sources = sources($expanded);
    is(scalar(@sources), 1, "$member expands to one source");
    my ($member_domain, @queries) = @{$sources[0]};
    is(scalar(@queries), $member eq 'tree' ? 2 : 1, "$member carries its queries");
    my %authored = map { (refaddr($_) => 1) }
        Selecto::SQL::_expression_nodes(@{$member_domain->{_selecto_authored_predicates} // []});
    my $index = 0;
    for my $query (@queries) {
        ++$index;
        my @nodes = Selecto::SQL::_expression_nodes($query->predicate);
        ok(scalar(@nodes), "$member query $index has a filter");
        is(scalar(grep { !$authored{refaddr($_)} } @nodes), 0,
            "$member query $index: every node of its filter is one its member domain authored");
    }

    # Deriving the member domain again must keep the same predicates.
    my $again = $member_domain->_derive_metadata(_read_prefix => 'other');
    my %kept = map { (refaddr($_) => 1) }
        Selecto::SQL::_expression_nodes(@{$again->{_selecto_authored_predicates} // []});
    is(scalar(grep { !$kept{refaddr($_)} } map { Selecto::SQL::_expression_nodes($_->predicate) } @queries), 0,
        "$member: a derived member domain still authors the same nodes");
}

# The same members compiled for MySQL and MariaDB against a handle that only
# records: an authored text comparison is exact (compared AS BINARY), and a
# copy made anywhere between expansion and compilation would lose that.
package VersionedDBH {
    our @ISA = ('TestSelecto::DBH');
    sub selectrow_array {
        my ($self, $sql) = @_;
        return $self->{version} if $sql =~ /SELECT VERSION\(\)\z/;
        return $self->SUPER::selectrow_array($sql);
    }
}

for my $case (['mysql', '8.4.11'], ['mariadb', '11.4.13-MariaDB-ubu2404']) {
    my ($name, $version) = @$case;
    for my $member (qw(plain tree lat sub)) {
        my $dbh = bless({%{TestSelecto::DBH->new}, version => $version}, 'VersionedDBH');
        my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto->adapter($name => (dbh => $dbh)));
        my $sql = eval { $engine->compile($engine->query->select('id')->with_member($member))->sql } // "failed: $@";
        my $exact = () = $sql =~ /AS BINARY/g;
        cmp_ok($exact, '>', 0, "$name compiles the $member member's authored text comparisons exactly")
            or diag($sql);
    }
}

done_testing;
