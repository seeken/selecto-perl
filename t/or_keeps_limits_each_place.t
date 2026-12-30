use 5.034;
use strict;
use warnings;
use Test::More;
use DBI;
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();

# Each place that takes a condition gets one with OR on top whose second branch
# also fits rows of another tenant or of another order. t/or_keeps_limits.t has
# the totals of associations and the guard of a reference.
plan skip_all => 'DBD::SQLite is required' unless eval { require DBD::SQLite; 1 };

my $E      = 'Selecto::Expression';
my $either = [ 'or', [ [ 'eq', 'kind', 'a' ], [ 'eq', 'kind', 'b' ] ] ];
my $dbh    = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );

# Line 4 belongs to tenant 8 and names order 1; line 5 is of another kind.
sub fill {
    $dbh->do($_) for 'DROP TABLE IF EXISTS orders', 'DROP TABLE IF EXISTS lines',
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, kind TEXT, qty INTEGER)',
      'CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INTEGER, tenant_id INTEGER, qty INTEGER, kind TEXT)',
      "INSERT INTO orders VALUES (1, 7, 'a', 5), (2, 7, 'b', 5), (3, 8, 'b', 5), (4, 7, 'c', 5)",
      "INSERT INTO lines VALUES (1, 1, 7, 1, 'a'), (2, 2, 7, NULL, 'b'), (3, 3, 8, NULL, 'b'), (4, 1, 8, NULL, 'b'), (5, 1, 7, 9, 'c')";
    return;
}
fill();

sub relation {
    my ( $table, $rows, @fields ) = @_;
    return (
        source_table => $table,
        primary_key => 'id',
        rows => $rows,
        field_order => \@fields,
        columns => {
            map {
                ( $_ => {
                    type => $_ eq 'kind' ? 'string' : 'integer',
                    ( $table eq 'orders' && $_ eq 'qty' ? ( write => ['update'] ) : () ),
                } )
            } @fields
        },
    );
}

sub domain {
    my (%more) = @_;
    my $free = delete $more{free};
    my $rows = $free ? 'shared' : { tenant => 'tenant_id' };
    my %lines = ( to => 'line', on => { id => 'order_id' }, join => 'left', cardinality => 'many' );
    return Selecto::Domain->parse( {
        schema_version => 3,
        name => 'Orders',
        source => {
            relation( 'orders', $rows, qw(id tenant_id kind qty) ),
            associations => {
                lines => \%lines,
                small => {
                    %lines,
                    where => [ [ 'or', [ [ 'is_null', 'qty' ], [ 'lte', 'qty', [ 'this', 'qty' ] ] ] ] ],
                },
            },
        },
        schemas => {
            line => {
                relation( 'lines', $rows, qw(id order_id tenant_id qty kind) ),
            },
        },
        query_library => { segments => { either => { filters => [$either] } } },
        $more{tenants} ? () : ( writes => {
            update => { bulk => JSON::PP::true, expected_cardinality => 'many' },
            delete => { bulk => JSON::PP::true, expected_cardinality => 'many' },
        } ),
        %more,
    } );
}
my $adapter = Selecto->adapter( sqlite => ( dbh => $dbh ) );
my $engine  = sub { my ( $domain, $tenant ) = @_; return Selecto::Engine->new( domain => $domain, adapter => $adapter, defined $tenant ? ( scope => { tenant => $tenant } ) : () ) };
my $domain  = domain();
my $limited = [ required_filters => [$either] ];
my $host    = $E->from_filter_ast($either);

sub rows {
    my ( $from, $tenant, $build ) = @_;
    my $on = $engine->( $from, $tenant );
    return join ' ', sort map { join ':', map { ref $_ ? '[' . join( ',', sort @$_ ) . ']' : $_ // '-' } @$_ } @{ $on->all( $build->( $on->query, $on ) )->{rows} };
}

my $filter = $E->from_filter_ast($either);
my $deep   = $E->from_filter_ast( [ 'or', [ [ 'eq', 'lines.kind', 'a' ], [ 'eq', 'lines.kind', 'b' ] ] ] );
for (
    # what, options of the domain, query, rows of tenant 7, rows of a report over all tenants
    [ 'a filter', $domain, sub { $_[0]->select('id')->where($filter) }, '1 2', '1 2 3' ],
    [ 'two filters', $domain, sub { $_[0]->select('id')->where($filter)->where( $E->any( $E->eq( 'id', 1 ), $E->eq( 'id', 3 ) ) ) }, '1', '1 3' ],
    [ 'a filter on a joined field', $domain, sub { $_[0]->select( 'id', 'lines.id' )->where($deep) }, '1:1 2:2', '1:1 2:2 3:3' ],
    [ 'a segment', $domain, sub { $_[1]->apply_segments( $_[0]->select('id'), ['either'] ) }, '1 2', '1 2 3' ],
    [ 'the required filters of the domain', $limited, sub { $_[0]->select('id') }, '1 2', '1 2 3' ],
    [ 'required filters beside a filter', $limited, sub { $_[0]->select('id')->where( $E->any( $E->eq( 'id', 1 ), $E->eq( 'id', 4 ) ) ) }, '1', '1' ],
    [ 'the required predicate of the host', $host, sub { $_[0]->select('id') }, '1 2', '1 2 3' ],
    [ 'an open condition between two rows', $domain, sub { $_[0]->select( 'id', 'small.id' ) }, '1:1 2:2 4:-', '1:1 2:2 3:3 4:-' ],
    [ 'the filter of "exists"', $domain, sub { $_[0]->select('id')->where( $E->exists( lines => $filter ) ) }, '1 2', '1 2 3' ],
    [ 'the filter of "not exists"', $domain, sub { $_[0]->select('id')->where( $E->not( $E->exists( lines => $filter ) ) ) }, '4', '4' ],
    [ 'a related list over an open condition', $domain, sub { $_[0]->select( 'id', $E->related_values( 'small', 'id' ) ) }, '1:[1] 2:[2] 4:[]', '1:[1] 2:[2] 3:[3] 4:[]' ],
    [ 'a related count over an open condition', $domain, sub { $_[0]->select( 'id', $E->related_count( 'small', 'id' ) ) }, '1:1 2:1 4:0', '1:1 2:1 3:1 4:0' ],
    [ 'a filter of a retargeted query', $domain, sub { $_[0]->where($filter)->retarget('lines')->select('id') }, '1 2 5', '1 2 3 5' ],
  )
{
    my ( $what, $from, $build, $seven, $all ) = @$_;
    my $made = sub {
        my $made = domain( ref($from) eq 'ARRAY' ? @$from : (), @_ );
        return $from == $host ? $made->with_required_predicate($host) : $made;
    };
    is eval { rows( $made->(), 7, $build ) } // "died: $@", $seven, "$what: tenant 7";
    is eval { rows( $made->( tenants => 'all' ), undef, $build ) } // "died: $@", $all, "$what: a report over all tenants";
    is eval { rows( $made->(), undef, $build ) } // ( ref($@) ? $@->code : $@ ), 'missing_tenant_scope', "$what: no tenant";
}

my $handler = Selecto::API::EngineHandler->new;
is_deeply [ sort map { $_->[0] } @{ $handler->query( $engine->( $domain, 7 ), { select => ['id'], filters => [ [ 'exists', 'lines', $either ] ] } )->{rows} } ], [ 1, 2 ],
  'the filter of "exists" on the query route';

# Writes: the rows that are changed or gone. Host code writes without a tenant where
# the write settings do not ask for one.
for my $tenant ( 7, undef ) {
    my $who = defined $tenant ? "tenant $tenant" : 'host code without a tenant';
    my $all = defined $tenant ? '1 2' : '1 2 3';
    my $written = defined $tenant ? $domain : domain( free => 1 );
    for (
        [ 'the predicate', $written, $filter ],
        [ 'the required predicate of the host', $written->with_required_predicate($filter), $E->gt( 'id', 0 ) ],
        defined $tenant ? [ 'a guarding query', $written, $E->gt( 'id', 0 ), $filter ] : (),
      )
    {
        my ( $what, $from, $predicate, $query ) = @$_;
        for my $operation (qw(update delete)) {
            fill();
            my $on      = $engine->( $from, $tenant );
            my $command = Selecto::Write::Command->new( operation => $operation, relation => 'orders', predicate => $predicate, expected_count => undef, $operation eq 'update' ? ( assignments => { qty => 6 } ) : () );
            my $done = eval { $on->execute_write( $query ? $on->enforce_query( $command, $on->query->where($query) ) : $command ); 1 } ? '' : "died: $@";
            my %left = map { ( $_->[0] => $_->[1] ) } @{ $dbh->selectall_arrayref('SELECT id, qty FROM orders') };
            is $done . join( ' ', grep { ( $left{$_} // 6 ) == 6 } 1 .. 4 ), $all, "$what of a $operation: $who";
        }
    }
}
done_testing;
