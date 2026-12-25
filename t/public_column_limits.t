use lib 't/lib';
use TestSelecto;
use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP qw(decode_json);
use Storable qw(dclone);
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::API::Explorer;
use Selecto::API::NestedDetail;
use Selecto::API::Spa;

# What a column declares about its values, aggregates and comparators holds for
# public requests: the query route, the filters of a public write, the Explorer,
# the nested detail and the single-page API. Host code is not limited.

eval { require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite required';
my ( $T, $F ) = ( JSON::PP::true, JSON::PP::false );

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
$dbh->do($_) for 'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, customer_id INTEGER, name TEXT, amount INTEGER, paid BOOLEAN, placed DATE)',
  q{INSERT INTO orders VALUES (1, 7, 1, 'a', 10, 1, '2026-03-01'), (2, 8, 3, 'b', 20, 0, '2026-03-02'), (3, 7, 2, 'c', 30, 0, '2026-03-03')},
  'CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)',
  q{INSERT INTO customers VALUES (1, 7, 'Ann'), (2, 7, 'Bob'), (3, 8, 'Cid')},
  'CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, qty INTEGER)',
  'INSERT INTO lines VALUES (1, 7, 1, 5), (2, 8, 2, 6)';

my $document = {
    schema_version => 1, domain_version => '1.0.0', domain_fingerprint => 'sha256:column-limits', name => 'orders',
    source => {
        source_table => 'orders', primary_key => 'id', tenant_field => 'tenant_id',
        fields  => [qw(id tenant_id customer_id name amount paid placed)],
        columns => {
            ( map { ( $_ => { type => 'integer', nullable => $F } ) } qw(id tenant_id customer_id amount) ),
            name => { type => 'string' }, paid => { type => 'boolean' }, placed => { type => 'date' },
        },
        associations => {
            customer => { queryable => 'customers', owner_key => 'customer_id', related_key => 'id', cardinality => 'one' },
            lines    => { queryable => 'lines', owner_key => 'id', related_key => 'order_id', cardinality => 'many' },
        },
    },
    schemas => {
        customers => { source_table => 'customers', primary_key => 'id', tenant_field => 'tenant_id', fields => [qw(id tenant_id name)],
            columns => { id => { type => 'integer' }, tenant_id => { type => 'integer' }, name => { type => 'string' } }, associations => {} },
        lines => { source_table => 'lines', primary_key => 'id', tenant_field => 'tenant_id', fields => [qw(id tenant_id order_id qty)],
            columns => { map { ( $_ => { type => 'integer', nullable => $F } ) } qw(id tenant_id order_id qty) }, associations => {} },
    },
    joins => { customer => { type => 'left' }, lines => { type => 'left' } },
    query_library => {
        projections => { sums => { fields => [qw(id amount)] } },
        segments    => { big => { filters => [ [ 'gt', 'amount', 10 ] ] } },
    },
    writes => {
        operations => { update => { enabled => $T } }, fields => { name => { updatable => $T } },
        scope => { tenant => { field => 'tenant_id', required => $T } },
    },
};

sub engine {
    my ( $path, $setting ) = @_;
    my $copy = dclone($document);
    if ($path) {
        my $columns = $path =~ /\A(\w+)\.(\w+)\z/ ? $copy->{schemas}{$1}{columns}{$2} : $copy->{source}{columns}{$path};
        %$columns = ( %$columns, %$setting );
    }
    return Selecto::Engine->new( domain => Selecto::Domain->parse( $copy, strict => 1 ), adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) )
      ->with_scope( tenant => 7 );
}

my @OPERATORS = qw(equals not_equals greater_than less_than between in is_null is_not_null);
my %WAY = (
    query => sub {
        my ( $engine, $body ) = @_;
        return Selecto::API::EngineHandler->new( aggregate_selections => 1, filter_groups => 1 )->query( $engine, { limit => 5, %$body } );
    },
    extended => sub {
        my ( $engine, $body ) = @_;
        return Selecto::API::EngineHandler->new( aggregate_selections => 1, filter_groups => 1, explorer_extensions => 1 )->query( $engine, { limit => 5, %$body } );
    },
    host => sub {
        my ( $engine, $body ) = @_;
        return Selecto::API::EngineHandler->new( aggregate_selections => 1, _host_fields => 1 )->query( $engine, { limit => 5, %$body } );
    },
    write => sub {
        my ( $engine, $filters ) = @_;
        return Selecto::API::EngineHandler->new->write_command( $engine,
            { operation => 'update', assignments => { name => 'X' }, filters => [ { field => 'id', op => 'eq', value => 1 }, @$filters ] } );
    },
    explorer => sub {
        my ( $engine, $body ) = @_;
        my $explorer = Selecto::API::Explorer->new( id => 'orders', publication => 'one', clock => '2026-03-01T12:00:00Z' );
        my $revision = $explorer->features($engine)->{revision};
        my $answer   = $explorer->request( $engine, {
            method => 'POST', path => $explorer->base_path . '/explorer-query', content_type => 'application/json', accept => 'application/json',
            body => { format => 'selecto.explorer-query', format_version => 1, features => { revision => $revision }, query => { limit => 5, %$body } } } );
        my $json = decode_json( $answer->{body} );
        Selecto::Error->throw( $json->{error}{code}, 'refused' ) if $answer->{status} != 200;
        return $json;
    },
    spa => sub {
        my ( $engine, $request ) = @_;
        my $field = sub {
            my ( $id, $type ) = @_;
            return { id => "source.$id", label => $id, type => $type, map( { ( $_ => $T ) } qw(selectable sortable filterable groupable aggregatable) ),
                filterOperators => [@OPERATORS], aggregateFunctions => [qw(count count_distinct sum avg min max)] };
        };
        my $answer = Selecto::API::Spa->new( domains => [ { engine => $engine, descriptor => { schema => 'selecto.spa.domain-descriptor/v1', id => 'orders',
            label => 'Orders', source => 'orders', defaults => {}, fields => [ $field->( id => 'integer' ), $field->( amount => 'integer' ), $field->( name => 'text' ) ] } } ] )
          ->request( { method => 'POST', path => '/api/selecto/query', body => {
            schema => 'selecto.spa.query-request/v1', domainId => 'orders', page => { number => 1, size => 5 }, %$request } } );
        Selecto::Error->throw( $answer->{json}{error}{code}, 'refused' ) if $answer->{status} != 200;
        return $answer;
    },
);

sub answer {
    my ( $way, $engine, $body ) = @_;
    return eval { $WAY{$way}->( $engine, $body ); 1 } ? '' : ref($@) ? $@->code : "$@";
}

sub sum    { return { select => [ { aggregate => $_[0], field => $_[1] // 'amount', alias => 'n' } ] } }
sub filter { my ( $field, $op, @value ) = @_; return { select => ['id'], filters => [ { field => $field, op => $op, @value ? ( value => $value[0] ) : () } ] } }
sub spa_detail { return { view => 'detail', state => { selected => [ map { "source.$_" } @_ ] } } }
sub spa_filter { my ( $op, $value ) = @_; return { %{ spa_detail('id') }, filters => { conjunction => 'and', items => [ { field => 'source.amount', operator => $op, value => $value } ] } } }
sub spa_sum    { return { view => 'aggregate', state => { groupBy => ['source.name'], aggregates => [ { field => 'source.amount', function => $_[0], alias => 'n' } ] } } }

# [the column, its setting, then [way, request, refused with]]
my @refused_values = (
    [ query    => { select => [qw(id amount)] }, 'invalid_field' ],
    [ query    => { projection => 'sums' }, 'invalid_field' ],
    [ query    => { select => ['amount'], group_by => ['amount'] }, 'invalid_field' ],
    [ query    => filter( amount => gt => 10 ), '' ],
    [ query    => sum('sum'), '' ],
    [ extended => { select => [qw(id amount)] }, 'invalid_field' ],
    [ explorer => { select => [qw(id amount)] }, 'invalid_field' ],
    [ explorer => filter( amount => gt => 10 ), '' ],
    [ explorer => sum('sum'), '' ],
    [ spa      => spa_detail(qw(id amount)), 'invalid_query' ],
    [ spa      => spa_filter( equals => 10 ), '' ],
    [ host     => { select => [qw(id amount)] }, '' ],
);
my @no_aggregates = (
    ( map { ( [ query => sum($_), 'invalid_field' ], [ extended => sum($_), 'invalid_field' ], [ explorer => sum($_), 'invalid_field' ], [ spa => spa_sum($_), 'invalid_query' ] ) } qw(count sum min) ),
    [ query    => { select => [ { aggregate => 'count', alias => 'n' } ] }, '' ],
    [ explorer => { select => [ { aggregate => 'count', alias => 'n' } ] }, '' ],
    [ query    => { select => [qw(id amount)] }, '' ],
    [ explorer => { select => [ { aggregate => 'bucket_count', field => 'amount', alias => 'n', buckets => { kind => 'numeric', ranges => [ { min => 1, max => 20, label => 'low' } ] } } ] }, 'invalid_field' ],
    [ host     => sum('sum'), '' ],
);
my @some_aggregates = (
    [ query    => sum('sum'), '' ], [ query => sum('min'), 'invalid_field' ], [ query => sum( 'min', 'id' ), '' ],
    [ explorer => sum('sum'), '' ], [ explorer => sum('min'), 'invalid_field' ],
    [ spa      => spa_sum('sum'), '' ], [ spa => spa_sum('min'), 'invalid_query' ],
    [ explorer => { select => [ { aggregate => 'bucket_count', field => 'amount', alias => 'n', buckets => { kind => 'numeric', ranges => [ { min => 1, max => 20, label => 'low' } ] } } ] }, '' ],
    [ host     => sum('min'), '' ],
);
my @some_comparators = (
    [ query    => filter( amount => eq => 10 ), '' ], [ query => filter( amount => 'is_null' ), '' ],
    [ query    => filter( amount => gt => 10 ), 'invalid_field' ], [ query => filter( amount => in => [10] ), 'invalid_field' ],
    [ query    => { select => ['id'], filters => [ { any => [ { field => 'amount', op => 'eq', value => 10 }, { field => 'amount', op => 'lt', value => 10 } ] } ] }, 'invalid_field' ],
    [ query    => { select => ['id'], filters => [ [ 'or', [ 'eq', 'amount', 10 ], [ 'not', [ 'gt', 'amount', 10 ] ] ] ] }, 'invalid_field' ],
    [ query    => { select => ['id'], filters => [ [ 'or', [ 'eq', 'amount', 10 ], [ 'gt', 'id', 1 ] ] ] }, '' ],
    [ query    => { select => ['id'], filters => [ [ 'gt', 'id', [ 'field', 'amount' ] ] ] }, 'invalid_field' ],
    [ query    => { select => ['id'], segments => ['big'] }, '' ],
    [ extended => filter( amount => gt => 10 ), 'invalid_field' ],
    [ write    => [ { field => 'amount', op => 'eq', value => 10 } ], '' ],
    [ write    => [ { field => 'amount', op => 'in', value => [10] } ], 'invalid_field' ],
    [ write    => [ { field => 'amount', op => 'not_null' } ], 'invalid_field' ],
    [ explorer => filter( amount => ne => 10 ), '' ], [ explorer => filter( amount => gt => 10 ), 'invalid_query' ],
    [ explorer => { select => ['id'], segments => ['big'] }, '' ],
    [ spa      => spa_filter( equals => 10 ), '' ], [ spa => spa_filter( greater_than => 10 ), 'invalid_query' ],
    [ host     => filter( amount => gt => 10 ), '' ],
);
my $day = sub { return ( [ query => filter( placed => on => '2026-03-01' ), $_[0] ], [ query => filter( placed => date_shortcut => 'this_month' ), $_[0] ] ) };
for my $case (
    ( map { [ amount => { $_ => $F }, @refused_values ] } 'detail_selectable', 'detail_selectable?', 'selectable', 'selectable?' ),
    ( map { [ amount => { $_ => $F }, @no_aggregates ] } 'aggregatable', 'aggregatable?' ),
    [ amount => { aggregate_functions => [] }, @no_aggregates ],
    ( map { [ amount => { $_ => [qw(sum count)] }, @some_aggregates ] } qw(aggregate_functions aggregates) ),
    ( map { [ amount => { $_ => [qw(eq neq is_null)] }, @some_comparators ] } qw(comparators operators) ),
    [ 'customers.name' => { detail_selectable => $F },
        [ query => { select => [qw(id customer.name)] }, 'invalid_field' ], [ query => { select => [qw(id customer.id)] }, '' ], [ explorer => { select => [qw(id customer.name)] }, 'invalid_field' ] ],
    [ 'customers.name' => { aggregatable => $F }, [ query => sum( 'min', 'customer.name' ), 'invalid_field' ], [ explorer => sum( 'min', 'customer.name' ), 'invalid_field' ] ],
    [ 'customers.name' => { comparators => ['eq'] },
        [ query => filter( 'customer.name' => eq => 'Ann' ), '' ], [ query => filter( 'customer.name' => gt => 'A' ), 'invalid_field' ], [ explorer => filter( 'customer.name' => gt => 'A' ), 'invalid_query' ] ],
    [ 'customers.name' => { comparators => ['contains'] },
        [ query => filter( 'customer.name' => text_contains => 'n' ), '' ], [ query => filter( 'customer.name' => text_contains_ci => 'n' ), '' ], [ query => filter( 'customer.name' => starts_with => 'A' ), 'invalid_field' ] ],
    [ 'lines.qty' => { comparators => ['eq'] },
        [ query => { select => ['id'], filters => [ [ 'exists', 'lines', [ 'gt', 'qty', 1 ] ] ] }, 'invalid_field' ], [ query => { select => ['id'], filters => [ [ 'exists', 'lines', [ 'eq', 'qty', 5 ] ] ] }, '' ] ],
    [ 'lines.qty' => { detail_selectable => $F },
        [ query => { select => [ 'id', ['lines.qty'] ] }, 'invalid_field' ], [ explorer => { select => [ 'id', ['lines.qty'] ] }, 'invalid_field' ] ],
    [ placed => { comparators => ['gte'] }, $day->('invalid_field') ],
    [ placed => { comparators => [qw(gte lt)] }, $day->('') ],
    [ placed => { comparators => ['between'] }, $day->('') ],
  )
{
    my ( $path, $setting, @steps ) = @$case;
    my ( $free, $limited ) = ( engine(), engine( $path, $setting ) );
    my $name = "$path, " . JSON::PP->new->canonical->encode($setting);
    for my $step (@steps) {
        my ( $way, $body, $code ) = @$step;
        my $told = "$way " . JSON::PP->new->canonical->encode($body);
        is answer( $way, $free, $body ), '', "without a limit: $told";
        is answer( $way, $limited, $body ), $code, "$name: $told";
    }
}

subtest 'the catalogues show what is left' => sub {
    my $limited = engine( amount => { detail_selectable => $F, aggregate_functions => ['sum'], comparators => [qw(eq in)] } );
    my ($field) = grep { $_->{path} eq 'amount' } @{ Selecto::API::Explorer->new( id => 'orders', publication => 'one', clock => '2026-03-01T12:00:00Z' )->features($limited)->{fields} };
    ok !$field->{selectable}, 'the Explorer does not offer the values';
    is_deeply $field->{aggregates}, ['sum'], 'its aggregates';
    is_deeply $field->{operators}, [qw(eq in)], 'its operators';
    my $nested = sub { Selecto::API::NestedDetail->new( id => 'orders', publication => 'one', collection => 'lines', @_ ) };
    my ($root) = grep { $_->{path} eq 'amount' } @{ $nested->()->features( engine( amount => { comparators => ['eq'] } ) )->{root_fields} };
    is_deeply $root->{operators}, ['eq'], 'the nested detail offers the comparators';
    ok !grep( { $_->{path} eq 'amount' } @{ $nested->()->features($limited)->{root_fields} } ), 'and not a field without its values';
};
$dbh->disconnect;
done_testing;
