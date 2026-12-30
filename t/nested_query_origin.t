use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();

# A nested query that was built for another domain, tenant or policy is refused
# wherever it stands, also in an outer query that has no engine yet, and nothing
# is sent. The code tells which check came first. And what a domain remembers of
# its fields has an end.
my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';

sub relation {
    my ( $table, %options ) = @_;
    my %columns = ( id => 'integer', tenant_id => 'integer', parent_id => 'integer', name => 'string', seen_at => 'utc_datetime' );
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %columns ],
        columns => {
            map { ( $_ => { type => $columns{$_} } ) } keys %columns,
        },
        %options,
    };
}
sub domain {
    my ( $name, $table, %options ) = @_;
    my $all = delete $options{all};
    return Selecto::Domain->parse( {
        schema_version => 3,
        name => $name,
        ( $all ? ( tenants => 'all' ) : () ),
        source => relation( $table, rows => { tenant => 'tenant_id' }, %options ),
    } );
}
my ( $premium, $blocked ) = ( domain( premium => 'nqo_premium' ), domain( blocked => 'nqo_blocked' ) );
my $join = { owner_key => 'id', related_key => 'id', type => 'left' };

# Each place takes the outer query, a name, the domain named for it and the query.
my %place = (
    with_cte      => sub { my ( $outer, $name, @body ) = @_; $outer->with_cte( $name, @body, join => $join ) },
    subquery_join => sub { my ( $outer, $name, @body ) = @_; $outer->subquery_join( $name, @body, on => [ { left => 'id', right => 'id' } ], type => 'left' ) },
    lateral_join  => sub { my ( $outer, $name, @body ) = @_; $outer->lateral_join( $name, @body, correlations => { id => 'id' }, type => 'left' ) },
    'recursive anchor' => sub { my ( $outer, $name, $domain, $body ) = @_;
        $outer->with_recursive_cte( $name, $domain, $body, $Q->new->select('id'), columns => ['id'], join => $join, recursive_join => { owner_key => 'parent_id', related_key => 'id', type => 'inner' } ) },
    'recursive step' => sub { my ( $outer, $name, $domain, $body ) = @_;
        $outer->with_recursive_cte( $name, $domain, $Q->new->select('id'), $body, columns => ['id'], join => $join, recursive_join => { owner_key => 'parent_id', related_key => 'id', type => 'inner' } ) },
    compare_any => sub { my ( $outer, $name, @body ) = @_; $outer->where( $E->compare_any( 'eq', 'id', @body ) ) },
    compare_all => sub { my ( $outer, $name, @body ) = @_; $outer->where( $E->compare_all( 'eq', 'id', @body ) ) },
    union       => sub { my ( $outer, $name, @body ) = @_; $outer->union(@body) },
);
my %needs = ( lateral_join => 'lateral_join', compare_any => 'quantified_comparison', compare_all => 'quantified_comparison' );

for my $kind (qw(sqlite postgresql duckdb mysql mariadb)) {
    subtest $kind => sub {
        my $dbh = InstantOracle::connect_to($kind) or plan skip_all => "no $kind";
        for my $table (qw(nqo_premium nqo_blocked)) {
            $dbh->do("DROP TABLE IF EXISTS $table");
            $dbh->do("CREATE TABLE $table (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER, name VARCHAR(20), seen_at VARCHAR(30))");
            $dbh->do("INSERT INTO $table (id, tenant_id) VALUES (1, 7), (2, 8)");
        }
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $engine  = sub { my ( $domain, %options ) = @_; return Selecto::Engine->new( domain => $domain, adapter => $adapter, %options ) };
        my ( $every, $body ) = ( domain( premium => 'nqo_premium', all => 1 ), domain( blocked => 'nqo_blocked', all => 1 ) );
        my ( $p, $b ) = ( $engine->($every), $engine->($blocked) );
        my ( $main, $inside ) = ( $p, $body );
        my $sent = 0;

        # Reading the version of a server is no query of the caller's.
        eval { $p->all( $p->query->select('id') ) } or die $@;
        $dbh->{Callbacks} = { ChildCallbacks => { execute => sub { ++$sent; return } }, map { ( $_ => sub { ++$sent; return } ) } qw(prepare do selectall_arrayref selectrow_array) };

        my %foreign = (
            'built for another domain than the named one' => [ [qw(mixed_query_domains)], $body, $p->query->select('id') ],
            'of an engine with a tenant'  => [ [qw(mixed_tenant_scopes missing_tenant_scope)], $blocked, $b->with_scope( tenant => 7 )->query->select('id') ],
            'of an engine with a filter'  => [ [qw(mixed_tenant_scopes mixed_query_domains)], $blocked, $engine->( $blocked->with_required_predicate( $E->eq( 'name', 'x' ) ), scope => { tenant => 7 } )->query->select('id') ],
            'of a strict engine'          => [ [qw(mixed_query_policies ad_hoc_source_forbidden)], $body, $engine->( $body, mode => 'strict' )->query->select('id') ],
            'with an operand of another domain' => [ [qw(mixed_query_domains)], $body, $Q->new->select('id')->union( $p->query->select('id') ) ],
        );
        for my $place ( grep { !$needs{$_} || $adapter->supports( $needs{$_} ) } sort keys %place ) {
            for my $outer ( [ 'an engine' => sub { $main->query->select('id') } ], [ 'no engine' => sub { $Q->new->select('id') } ] ) {
                my $deep = sub {    # below a query that is itself nested
                    my ( $query, $name, @body ) = @_;
                    return $place{with_cte}->( $query, 'around', $inside, $place{$place}->( $Q->new->select('id'), $name, @body ) );
                };
                for my $nest ( [ $place => $place{$place} ], [ "$place in a CTE" => $deep ] ) {
                    my $run = sub {
                        my @body = @_;
                        my $rows = eval { $main->all( $nest->[1]->( $outer->[1]->(), 'x', @body ) )->{rows} };
                        return $rows ? 'ran' : blessed($@) && $@->can('code') ? $@->code : "died: $@";
                    };
                    for my $case ( sort keys %foreign ) {
                        my ( $codes, @body ) = @{ $foreign{$case} };
                        next if $place =~ /recursive|compare/ && $case =~ /operand/;
                        next if $nest->[0] =~ /in a CTE/ && $case =~ /strict/;
                        $sent = 0;
                        my $got = $run->(@body);
                        ok( ( grep { $_ eq $got } @$codes ), "$nest->[0], outer query of $outer->[0]: $case" ) or diag $got;
                        is $sent, 0, '... and nothing is sent';
                    }
                    next if $place eq 'recursive step';

                    # The rows of one tenant may stand beside each other.
                    ( $main, $inside ) = ( $engine->( $premium->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) ), $blocked->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) );
                    is $run->( $inside, $engine->($inside)->query->select('id') ), 'ran', "$nest->[0], outer query of $outer->[0]: its own domain and policy"
                      or diag $@;
                    ( $main, $inside ) = ( $p, $body );
                }
            }
        }
        $dbh->{Callbacks} = undef;
        $dbh->do("DROP TABLE $_") for qw(nqo_premium nqo_blocked);
        $dbh->disconnect;
    };
}

subtest 'what a domain remembers of its fields' => sub {
    my $link   = { parent => { to => 'node', on => { parent_id => 'id' }, join => 'left', cardinality => 'one' } };
    my $nodes  = Selecto::Domain->parse( {
        schema_version => 3,
        name => 'nodes',
        source => relation( 'nqo_nodes', associations => $link ),
        schemas => {
            node => relation( 'nqo_nodes', associations => $link ),
        },
    } );
    my %kept;
    no warnings 'redefine';
    my $derived = \&Selecto::Domain::_derived;
    local *Selecto::Domain::_derived = sub {
        my $value = $derived->(@_);
        $kept{ $_[1] } = 1;    # not reached for a name that is no field
        return $value;
    };
    require DBI;
    my $adapter = Selecto->adapter( sqlite => ( dbh => DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } ) ) );
    my $engine  = Selecto::Engine->new( domain => $nodes, adapter => $adapter );
    my $filter  = sub { my ($path) = @_; return eval { $engine->compile( $engine->query->select('id')->where( $E->eq( $path, 'x' ) ) ); 1 } ? 'ok' : 'refused' };
    is $filter->('name'), 'ok', 'a column';
    my $long = 0;
    for my $depth ( 1 .. 12 ) {
        $long++ if $nodes->resolve( ( 'parent.' x $depth ) . 'seen_at' );
        $filter->( ( 'parent.' x $depth ) . $_ ) for qw(name seen_at);
    }
    is $long, 12, 'a path through a relation to itself has no end';
    is $filter->("unknown_$_"), 'refused', 'a name that is no field' for 1 .. 5;
    my %fields = map { ( "temporal_form:$_" => 1 ) } @{ $nodes->contract->{source}{fields} };
    my @kept   = sort grep { /\Atemporal_form:/ } keys %kept;
    ok scalar(@kept), 'forms are kept';
    is_deeply [ grep { !$fields{$_} } @kept ], [], 'and only of declared columns of the root';
};

done_testing;
