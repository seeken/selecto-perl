use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP;
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;

# The serials of the lines of an order: what the domain closes stays closed in
# a collection inside a collection.
my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0 } );
$dbh->do($_)
  for 'CREATE TABLE orders(id INTEGER PRIMARY KEY, tenant_id INTEGER)',
  'CREATE TABLE lines(id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER)',
'CREATE TABLE serials(id INTEGER PRIMARY KEY, tenant_id INTEGER, line_id INTEGER, code TEXT)',
  'INSERT INTO orders VALUES (1, 1), (2, 2)',
  'INSERT INTO lines VALUES (11, 1, 1), (12, 2, 1)',
  "INSERT INTO serials VALUES (111, 1, 11, 'mine'), (112, 2, 11, 'theirs')";

my $E = 'Selecto::Expression';

sub domain {
    my (%more) = @_;
    my $integer = { type => 'integer' };
    my $rows    = { tenant => 'tenant_id' };
    my $many    = sub {
        my ( $to, $key ) = @_;
        return { to => $to, on => { id => $key }, cardinality => 'many', join => 'left' };
    };
    return Selecto::Domain->parse(
        {
            schema_version => 3,
            name           => 'orders',
            source         => {
                source_table => 'orders',
                primary_key  => 'id',
                rows         => $rows,
                columns      => { id => $integer, tenant_id => $integer },
                associations => { lines => $many->( 'lines', 'order_id' ) },
            },
            schemas => {
                lines => {
                    source_table => 'lines',
                    primary_key  => 'id',
                    rows         => $rows,
                    columns => { map { ( $_ => $integer ) } qw(id tenant_id order_id) },
                    associations => {
                        serials => {
                            %{ $many->( 'serials', 'line_id' ) },
                            %{ $more{association} // {} }
                        }
                    },
                },
                serials => {
                    source_table => 'serials',
                    primary_key  => 'id',
                    rows         => $rows,
                    columns      => {
                        ( map { ( $_ => $integer ) } qw(id tenant_id line_id) ),
                        code => { type => 'string', %{ $more{code} // {} } },
                    },
                },
            },
            capabilities => { 'serials.code' => { operations => ['select'] } },
        }
    );
}

sub answer {
    my ( $domain, $collection, @capabilities ) = @_;
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto->adapter( sqlite => dbh => $dbh ),
        scope   => { tenant => 1 },
        ( @capabilities ? ( capabilities => \@capabilities ) : () ),
    );
    my $query = $engine->query->select(
        'id',
        $E->related_collection( 'lines',
            [ 'id', { key => 'serials', expression => $collection } ] )->as('lines')
    );
    my $answer = eval { $engine->all($query) };
    return ref($@) ? $@->code : "$@" if $@;
    return $answer->{rows};
}

my $codes = $E->related_collection( 'lines.serials', ['code'] );
is_deeply answer( domain(), $codes ),
  [ [ 1, [ { id => 11, serials => [ { code => 'mine' } ] } ] ] ],
  'an open column is shown, of the own tenant alone';

my $yes = JSON::PP::true;
for my $case (
    [ 'a hidden column', { code => { hidden => $yes } }, 'hidden_field' ],
    [
        'a write_only column',
        { code => { write_only => $yes, write => ['insert'] } },
        'hidden_field'
    ],
    [
        'a column whose capability the caller lacks',
        { code => { capability => 'serials.code' } },
        'hidden_field'
    ],
    [
        'a column that cannot be selected',
        { code => { selectable => JSON::PP::false } },
        'invalid_query'
    ],
    [ 'a hidden association', { association => { hidden => $yes } },
        'hidden_association' ],
  )
{
    my ( $name, $more, $code ) = @$case;
    is answer( domain(%$more), $codes ), $code, $name;
}

my $hidden = domain( code => { hidden => $yes } );
for my $case (
    [ 'a filter', { filters => [ [ 'code', 'mine' ] ] } ],
    [ 'an order', { order_by => [ [ 'code', 'asc' ] ] } ],
  )
{
    my ( $name, $options ) = @$case;
    is answer( $hidden,
        $E->related_collection( 'lines.serials', ['id'], %$options ) ),
      'hidden_field', "$name on a hidden column";
}

done_testing;
