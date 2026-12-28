use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 't/lib';
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::PostgreSQL;
use TestPostgreSQL;

# Patterns of the public SQL pattern catalog, written with the query builder
# and compared with the catalog's own SQL row for row.

plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not set'
  unless TestPostgreSQL->configured;
plan skip_all => 'DBD::Pg is not installed' unless eval { require DBD::Pg; 1 };

my $E   = 'Selecto::Expression';
my $dbh = TestPostgreSQL->connect;
$dbh->do('SET client_min_messages TO warning');
$dbh->do($_) for grep { /\S/ } split /;\n/, <<'SQL';
SET TIME ZONE 'America/Denver';
CREATE TEMP TABLE customers (id integer, name text, tier text);
INSERT INTO customers VALUES (1, 'Ada', 'gold'), (2, 'Bo', 'silver'), (3, 'Cy', 'gold'),
  (4, 'Di', NULL), (5, 'Ed', 'basic'), (3, 'Cy', 'gold');
CREATE TEMP TABLE vendors (name text, tier text);
INSERT INTO vendors VALUES ('Acme', 'gold'), ('Bo', 'silver'), ('Acme', 'gold');
CREATE TEMP TABLE vendor_contacts (company_name text, segment text);
INSERT INTO vendor_contacts VALUES ('Globex', 'retail'), ('Di', NULL), ('Ed', 'basic');
CREATE TEMP TABLE premium_customers (id integer, name text);
INSERT INTO premium_customers VALUES (1, 'Ada'), (1, 'Ada'), (1, 'Ada'), (3, 'Cy'), (9, 'Zed');
CREATE TEMP TABLE active_customers (id integer, name text);
INSERT INTO active_customers VALUES (1, 'Ada'), (1, 'Ada'), (2, 'Bo'), (3, 'Cy');
CREATE TEMP TABLE blocked_customers (id integer, name text);
INSERT INTO blocked_customers VALUES (3, 'Cy'), (5, 'Ed');
CREATE TEMP TABLE orders (order_number text, customer_id integer, attendee_id integer, product_name text,
  quantity integer, status text, total numeric(12,2), inserted_at timestamptz);
INSERT INTO orders
  SELECT 'O' || lpad(n::text, 3, '0'), n % 4 + 1, n % 3 + 1, 'Product ' || n, n % 5 + 1,
    (ARRAY['delivered', 'returned', 'pending', 'delivered', 'lost'])[n % 5 + 1], n * 7 % 50 + 0.25,
    timestamptz '2026-10-30 22:30:00-06' + n * interval '5 hours 10 minutes'
  FROM generate_series(1, 30) AS n;
DELETE FROM orders WHERE status = 'lost' AND order_number <> 'O004';
INSERT INTO orders VALUES ('O900', 1, 1, 'Last', 1, 'delivered', NULL, '2026-12-31 23:59:59-07');
CREATE TEMP TABLE archived_orders (order_number text, total numeric(12,2), inserted_at timestamptz);
INSERT INTO archived_orders
  SELECT 'A' || lpad(n::text, 3, '0'), n + 0.5, timestamptz '2025-01-01 00:00:00-07' + n * interval '1 day'
  FROM generate_series(1, 25) AS n;
INSERT INTO archived_orders SELECT order_number, total, inserted_at FROM orders WHERE order_number < 'O006';
CREATE TEMP TABLE first_order_cohorts (cohort_start timestamptz);
INSERT INTO first_order_cohorts VALUES ('2026-01-31 23:30:00-07'), ('2026-02-01 00:30:00-07'),
  ('2026-02-27 10:00:00-07'), (NULL);
CREATE TEMP TABLE products (name text, metadata jsonb);
INSERT INTO products VALUES
  ('anvil', '{"warehouse": {"zone": "A1"}, "stock": {"quantity": 12}}'),
  ('bolt', '{"warehouse": {"zone": null}, "stock": {"quantity": null}}'),
  ('crate', '{"warehouse": {}, "stock": {}}'), ('drill', '{"stock": 3}'), ('epoxy', NULL);
CREATE TEMP TABLE attendees (attendee_id integer, name text, email text);
INSERT INTO attendees VALUES (1, 'Ann', 'ann@example.test'), (2, 'Ben', 'ben@example.test'),
  (3, 'Cat', NULL), (4, 'Dov', 'dov@example.test');
SQL

my %fields = (
    customers           => { id => 'integer', name => 'string', tier => 'string' },
    vendors             => { name => 'string', tier => 'string' },
    vendor_contacts     => { company_name => 'string', segment => 'string' },
    premium_customers   => { id => 'integer', name => 'string' },
    active_customers    => { id => 'integer', name => 'string' },
    blocked_customers   => { id => 'integer', name => 'string' },
    first_order_cohorts => { cohort_start => 'utc_datetime' },
    products            => { name => 'string', metadata => 'json' },
    archived_orders     =>
      { order_number => 'string', total => 'decimal', inserted_at => 'utc_datetime' },
    orders => {
        order_number => 'string',  customer_id  => 'integer',
        attendee_id  => 'integer', product_name => 'string',
        quantity     => 'integer', status       => 'string',
        total        => 'decimal', inserted_at  => 'utc_datetime',
    },
    attendees => { attendee_id => 'integer', name => 'string', email => 'string' },
);
my %domain = map {
    $_ => Selecto::Domain->new(
    name => $_,
    rows => 'shared',
    table => $_,
    fields => $fields{$_},
    (
            $_ ne 'attendees' ? () : (
                associations => {
                    orders => {
                        table       => 'orders',
                        rows        => 'shared',
                        fields      => $fields{orders},
                        owner_key   => 'attendee_id',
                        related_key => 'attendee_id',
                        cardinality => 'many',
                    },
                }
            )
        ),
)
} keys %fields;

sub engine {
    my ($name) = @_;
    return Selecto::Engine->new(
        domain  => $domain{$name},
        adapter => Selecto::PostgreSQL->new( dbh => $dbh ),
    );
}
sub from { my ( $name, @select ) = @_; return engine($name)->query->select(@select) }

# A value as text, so that 1 and '1' or 2.50 and 2.5 do not differ by driver.
sub text {
    my ($value) = @_;
    return '<null>' unless defined $value;
    return JSON::PP->new->canonical->allow_nonref->encode($value) if ref $value;
    return $value =~ /\A-?\d+\.\d+\z/ ? $value =~ s/\.?0+\z//r : "$value";
}

# Rows compare in order only when the pattern orders them.
sub same_rows {
    my ( $id, $engine, $query, $sql, %options ) = @_;
    subtest $id => sub {
        my $statement = engine($engine)->compile($query);
        my $columns   = $statement->columns;
        my $found     = [
            map { my %row; @row{@$columns} = @$_; \%row }
              @{ engine($engine)->all($query)->{rows} }
        ];
        my $expected = $dbh->selectall_arrayref( $sql, { Slice => {} } );
        my $rows      = sub {
            my ($list) = @_;
            my @rows = map {
                my $row = $_;
                join ' | ', map { text( $row->{$_} ) } @$columns
            } @$list;
            return $options{ordered} ? \@rows : [ sort @rows ];
        };
        $expected = $options{expect}->($expected) if $options{expect};
        cmp_ok( scalar(@$expected), '>', 0, 'the pattern has rows' );
        is_deeply( $rows->($found), $rows->($expected), 'the rows are the same' )
          or diag $statement->sql;
    };
}

my $totals   = from( orders => qw(order_number total) );
my @archived = ( $domain{archived_orders},
    from( archived_orders => qw(order_number total) ) );
my $premium = from( premium_customers => qw(id name) );
my @active  = ( $domain{active_customers}, from( active_customers => qw(id name) ) );
my $named   = from( customers => qw(id name) );
my @blocked = ( $domain{blocked_customers}, from( blocked_customers => qw(id name) ) );
my $tiers   = from( customers => qw(name tier) );

same_rows( SO001 => customers =>
      $tiers->union( $domain{vendors}, from( vendors => qw(name tier) ) ),
    'SELECT c.name, c.tier FROM customers c UNION SELECT v.name, v.tier FROM vendors v' );

same_rows( SO002 => orders => $totals->union_all(@archived),
    'SELECT order_number, total FROM orders UNION ALL SELECT order_number, total FROM archived_orders' );

same_rows( SO003 => premium_customers => $premium->intersect(@active),
    'SELECT id, name FROM premium_customers INTERSECT SELECT id, name FROM active_customers' );

same_rows( SO004 => customers => $named->except(@blocked),
    'SELECT id, name FROM customers EXCEPT SELECT id, name FROM blocked_customers' );

same_rows( SO005 => premium_customers =>
      $premium->union(@active)->intersect( $domain{customers}, $named ),
    '(SELECT id, name FROM premium_customers UNION SELECT id, name FROM active_customers)
     INTERSECT SELECT id, name FROM customers' );

same_rows( SO006 => premium_customers => $premium->intersect( @active, all => 1 ),
    'SELECT id, name FROM premium_customers INTERSECT ALL SELECT id, name FROM active_customers' );

same_rows( SO007 => customers => $named->except( @blocked, all => 1 ),
    'SELECT id, name FROM customers EXCEPT ALL SELECT id, name FROM blocked_customers' );

same_rows( SO008 => customers => $tiers->union(
        $domain{vendor_contacts}, from( vendor_contacts => qw(company_name segment) ) ),
    'SELECT name, tier FROM customers UNION SELECT company_name, segment FROM vendor_contacts' );

same_rows( P007 => orders =>
      $totals->union_all(@archived)->order_by('order_number')->limit(20)->offset(20),
    '(SELECT order_number, total FROM orders) UNION ALL (SELECT order_number, total FROM archived_orders)
     ORDER BY order_number ASC LIMIT 20 OFFSET 20', ordered => 1 );

# An instant reads as local text in the zone of the read, so the pattern's SQL
# spells the same text.
same_rows( T008 => orders =>
      from( orders => qw(order_number inserted_at total) )->union_all(
        $domain{archived_orders},
        from( archived_orders => qw(order_number inserted_at total) )
      )->order_by( 'inserted_at', 'desc' )->order_by('order_number')->limit(50),
    q{SELECT order_number, inserted_at AT TIME ZONE 'America/Denver' AS inserted_at, total FROM (
        (SELECT order_number, inserted_at, total FROM orders) UNION ALL
        (SELECT order_number, inserted_at, total FROM archived_orders)
        ORDER BY inserted_at DESC, order_number LIMIT 50) AS p
      ORDER BY p.inserted_at DESC, p.order_number}, ordered => 1 );

same_rows( Q008 => orders => $totals->union_all(@archived)->except(@archived),
    '((SELECT order_number, total FROM orders) UNION ALL (SELECT order_number, total FROM archived_orders))
     EXCEPT (SELECT order_number, total FROM archived_orders)' );

my $day = $E->date_trunc( 'day', 'inserted_at' );
same_rows( T003 => orders =>
      from( orders => 'order_number', $day->as('day_bucket'), 'total' )->order_by('inserted_at'),
    q{SELECT order_number, date_trunc('day', inserted_at) AS day_bucket, total
      FROM orders ORDER BY inserted_at ASC}, ordered => 1 );

same_rows( T009 => orders =>
      from( orders => $day->as('day_bucket'), $E->sum('total')->as('daily_total'),
        $E->count->as('order_count') )->group_by($day)->order_by($day),
    q{SELECT date_trunc('day', inserted_at) AS day_bucket, SUM(total) AS daily_total, COUNT(*) AS order_count
      FROM orders GROUP BY date_trunc('day', inserted_at) ORDER BY date_trunc('day', inserted_at) ASC},
    ordered => 1 );

same_rows( T010 => orders =>
      from( orders => $day->as('day_bucket'), 'status', $E->count->as('order_count') )
      ->group_by( $day, 'status' )->order_by($day)->order_by('status'),
    q{SELECT date_trunc('day', inserted_at) AS day_bucket, status, COUNT(*) AS order_count
      FROM orders GROUP BY date_trunc('day', inserted_at), status
      ORDER BY date_trunc('day', inserted_at) ASC, status ASC}, ordered => 1 );

my $month = $E->date_trunc( 'month', 'cohort_start' );
same_rows( CA002 => first_order_cohorts =>
      from( first_order_cohorts => $month->as('cohort_month'), $E->count->as('customer_count') )
      ->group_by($month)->order_by($month),
    q{SELECT date_trunc('month', cohort_start) AS cohort_month, COUNT(*) AS customer_count
      FROM first_order_cohorts GROUP BY date_trunc('month', cohort_start)
      ORDER BY date_trunc('month', cohort_start) ASC}, ordered => 1 );

same_rows( E003 => orders => from( orders => 'status',
        $E->count_distinct('customer_id')->as('distinct_customer_count'),
        $E->stddev('total')->as('stddev_total'), $E->variance('total')->as('variance_total') )
      ->group_by('status')->order_by('status'),
    'SELECT status, COUNT(DISTINCT customer_id) AS distinct_customer_count, STDDEV(total) AS stddev_total,
       VARIANCE(total) AS variance_total FROM orders GROUP BY status ORDER BY status ASC', ordered => 1 );

my $total_where = sub {
    my ($status) = @_;
    return ( $domain{orders}, from( orders => 'total' )->where( $E->eq( 'status', $status ) ) );
};
same_rows( S008 => orders => from( orders => qw(order_number status total) )
      ->where( $E->compare_all( 'gt', 'total', $total_where->('returned') ) )
      ->order_by( 'total', 'desc' )->order_by('order_number'),
    q{SELECT o.order_number, o.status, o.total FROM orders AS o
      WHERE o.total > ALL (SELECT i.total FROM orders AS i WHERE i.status = 'returned')
      ORDER BY o.total DESC, o.order_number}, ordered => 1 );

# The last delivered order has no total: ANY skips it.
same_rows( S009 => orders => from( orders => qw(order_number status total) )
      ->where( $E->compare_any( 'lt', 'total', $total_where->('delivered') ) )
      ->order_by('total')->order_by('order_number'),
    q{SELECT o.order_number, o.status, o.total FROM orders AS o
      WHERE o.total < ANY (SELECT i.total FROM orders AS i WHERE i.status = 'delivered')
      ORDER BY o.total ASC, o.order_number}, ordered => 1 );

same_rows( F007 => products =>
      from( products => 'name', $E->json_text( 'metadata', [qw(warehouse zone)] )->as('warehouse_zone') )
      ->where( $E->json_exists( 'metadata', [qw(warehouse zone)] ) )->order_by('name'),
    q{SELECT p.name, p.metadata #>> '{warehouse,zone}' AS warehouse_zone FROM products AS p
      WHERE p.metadata -> 'warehouse' OPERATOR(pg_catalog.?) 'zone' ORDER BY p.name ASC}
      =~ s/\?/\\?/r, ordered => 1 );

same_rows( JA004 => products =>
      from( products => 'name', $E->json_text( 'metadata', [qw(stock quantity)] )->as('stock_quantity') )
      ->where( $E->json_exists( 'metadata', [qw(stock quantity)] ) )->order_by('name'),
    q{SELECT p.name, p.metadata -> 'stock' ->> 'quantity' AS stock_quantity FROM products AS p
      WHERE JSONB_PATH_EXISTS(p.metadata, '$.stock.quantity') ORDER BY p.name ASC}, ordered => 1 );

same_rows( J007 => products => from( products => 'name',
        $E->field('s.delivered_order_count')->as('delivered_order_count') )->lateral_join( 's',
        $domain{orders},
        from( orders => $E->count->as('delivered_order_count') )->where( $E->eq( 'status', 'delivered' ) ) ),
    q{SELECT p.name, s.delivered_order_count FROM products AS p LEFT JOIN LATERAL (
        SELECT COUNT(*) AS delivered_order_count FROM orders AS o WHERE o.status = 'delivered') AS s ON TRUE} );

# json_agg and array_agg are NULL for an attendee without orders; a related
# collection is an empty list. The order within a list is not the pattern's.
same_rows( Q004 => attendees => from( attendees => 'name', 'email',
        $E->related_collection( 'orders', ['product_name'], order_by => [ [ 'order_number', 'asc' ] ] )->as('products'),
        $E->related_values( 'orders', 'quantity', order_by => [ [ 'order_number', 'asc' ] ] )->as('quantities') )
      ->order_by('name'),
    q{SELECT a.name, a.email,
        (SELECT json_agg(json_build_object('product_name', o.product_name) ORDER BY o.order_number)
         FROM orders AS o WHERE o.attendee_id = a.attendee_id) AS products,
        (SELECT array_agg(o.quantity ORDER BY o.order_number)
         FROM orders AS o WHERE o.attendee_id = a.attendee_id) AS quantities
      FROM attendees AS a ORDER BY a.name ASC}, ordered => 1,
    expect => sub {
        my ($rows) = @_;
        for my $row (@$rows) {
            $row->{products} = JSON::PP::decode_json( $row->{products} // '[]' );
            $row->{quantities} //= [];
        }
        return $rows;
    } );

done_testing;
