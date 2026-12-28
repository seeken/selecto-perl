use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;
use Selecto::Query;

# A condition on a JSON or array field selects the same rows in a nested query
# as in a plain one. MySQL 8.4 takes a count over JSON_TABLE for a constant when
# the query around it is nested, unless the count names its document outside
# JSON_TABLE.

my $E = 'Selecto::Expression';
my $Q = 'Selecto::Query';
my @backends;
push @backends, [ sqlite => 'dbi:SQLite:dbname=:memory:', '', '' ] if eval { require DBD::SQLite; 1 };
for my $server ( [ mysql => 'MYSQL' ], [ mariadb => 'MARIADB' ] ) {
    my ( $kind, $name ) = @$server;
    my $url = $ENV{"SELECTO_PERL_TEST_${name}_URL"} or next;
    push @backends, [ $kind => Selecto::Certification::_connection_parts( $url, $kind ) ]
      if eval { require DBD::MariaDB; require Selecto::Certification; 1 };
}
plan skip_all => 'no database driver is installed' unless @backends;

# The tags and the document of each id. The parent 8 has no document.
my %docs = (
    1 => [ '["a","b"]',  '{"k":[1,2],"o":{"x":[{"y":1}]}}' ],
    2 => [ '["b"]',      '{"k":[2]}' ],
    3 => [ '[]',         '[1,"a"]' ],
    4 => [ undef,        undef ],
    5 => [ '["d"]',      '"a"' ],
    6 => [ '["c",null]', '{"k":5}' ],
    7 => [ '["a"]',      '["a",[1]]' ],
);

# [predicate, the ids it matches, the ids its negation matches]. MySQL and
# MariaDB match the NULL of 4 with the negation of a containment, also in a plain
# query.
my %cases = (
    array_contains       => [ $E->array_contains( 'tags', 'a' ), '1 7', '2 3 5 6' ],
    'array_contains two' => [ $E->array_contains( 'tags', 'a', 'b' ), '1', '2 3 5 6 7' ],
    array_overlap        => [ $E->array_overlap( 'tags', 'b', 'c' ), '1 2 6', '3 5 7' ],
    array_contained      => [ $E->array_contained( 'tags', 'a', 'b' ), '1 2 3 7', '5 6' ],
    'json_contains, an object' => [ $E->json_contains( 'doc', { k => [2] } ), '1 2', '3 5 6 7' ],
    'json_contains, nested'    => [ $E->json_contains( 'doc', { o => { x => [ { y => 1 } ] } } ), '1', '2 3 5 6 7' ],
    'json_contains, an array'  => [ $E->json_contains( 'doc', [ [1] ] ), '7', '1 2 3 5 6' ],
    'json_contains, a text'    => [ $E->json_contains( 'doc', 'a' ), '3 5 7', '1 2 6' ],
    json_exists                => [ $E->json_exists( 'doc', [ 'k', 0 ] ), '1 2', '3 4 5 6 7' ],
    json_text                  => [ $E->eq( $E->json_text( 'doc', [ 'k', 0 ] ), '2' ), '2', '1' ],
);

my %fields = (
    parents => { id => { type => 'integer' } },
    docs    => { id => { type => 'integer' }, tags => { type => 'array', items => 'string' }, doc => { type => 'json' } },
);

sub relation {
    my ( $name, %associations ) = @_;
    return {
        source_table => "jnp_$name",
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %{ $fields{$name} } ],
        columns => $fields{$name},
        associations => \%associations,
    };
}
my $parents = Selecto::Domain->parse( {
    schema_version => 3,
    name => 'parents',
    schemas => {
        docs => relation('docs'),
    },
    source => relation( parents => docs => { to => 'docs', on => { id => 'id' }, join => 'left', cardinality => 'one' } ),
} );
my $docs = Selecto::Domain->parse( {
    schema_version => 3,
    name => 'docs',
    source => relation('docs'),
} );

# Each shape gives the ids of the documents a predicate matches, or with
# "others" the parents that have none. A join gives "parent,document".
my $key     = [ $E->field('id')->as('k') ];
my $on      = { owner_key => 'id', related_key => 'k' };
my $pairs   = [ 'id', 't.k' ];
my %shapes  = (
    'a plain query' => [ 'ids', sub { $docs, $Q->new->select('id')->where( $_[0] ) } ],
    'a limited domain in a CTE' => [ 'pairs', sub { my ($p) = @_;
        $parents, $Q->new->with_cte( 't', $docs->with_required_predicate($p), $Q->new->select(@$key), columns => ['k'], join => { %$on, type => 'left' } )->select(@$pairs) } ],
    'a CTE in a CTE' => [ 'pairs', sub { my ($p) = @_;
        $parents, $Q->new->with_cte( 't', $parents, $Q->new->with_cte( 'u', $docs, $Q->new->select(@$key)->where($p), columns => ['k'], join => { %$on, type => 'inner' } )->select('u.k'),
            columns => ['k'], join => { %$on, type => 'left' } )->select(@$pairs) } ],
    'a set operand' => [ 'ids', sub { my ($p) = @_; $docs, $Q->new->select('id')->where($p)->union( $Q->new->select('id')->where($p) ) } ],
    'an IN query'   => [ 'ids', sub { my ($p) = @_; $parents, $Q->new->select('id')->where( $E->compare_any( 'eq', 'id', $docs, $Q->new->select('id')->where($p) ) ) } ],
    'a NOT IN query' => [ 'others', sub { my ($p) = @_; $parents, $Q->new->select('id')->where( $E->compare_all( 'ne', 'id', $docs, $Q->new->select('id')->where($p) ) ) } ],
);
for my $type (qw(inner left)) {
    my $rows = $type eq 'left' ? 'pairs' : 'matches';
    $shapes{"a CTE, $type join"} = [ $rows, sub { my ($p) = @_;
        $parents, $Q->new->with_cte( 't', $docs, $Q->new->select(@$key)->where($p), columns => ['k'], join => { %$on, type => $type } )->select(@$pairs) } ];
    $shapes{"a derived table, $type join"} = [ $rows, sub { my ($p) = @_;
        $parents, $Q->new->subquery_join( 't', $docs, $Q->new->select(@$key)->where($p), columns => ['k'], on => [ { left => 'id', right => 'k' } ], type => $type )->select(@$pairs) } ];
}
my %related = (
    'EXISTS'     => [ 'ids', sub { $parents, $Q->new->select('id')->where( $E->exists( 'docs', $_[0] ) ) } ],
    'NOT EXISTS' => [ 'others', sub { $parents, $Q->new->select('id')->where( $E->not( $E->exists( 'docs', $_[0] ) ) ) } ],
);
my %lateral = (
    'a lateral join' => [ 'pairs', sub { my ($p) = @_;
        $parents, $Q->new->lateral_join( 't', $docs, $Q->new->select(@$key)->where($p), columns => ['k'], correlations => { id => 'id' }, type => 'left' )->select(@$pairs) } ],
);

sub expected {
    my ( $rows, $ids ) = @_;
    my %match = map { ( $_ => 1 ) } split / /, $ids;
    return join ' ', map { "$_,$_" } sort keys %match if $rows eq 'matches';
    return join ' ', map { "$_," . ( $match{$_} ? $_ : 'NULL' ) } 1 .. 8 if $rows eq 'pairs';
    return join ' ', grep { $rows eq 'others' ? !$match{$_} : $match{$_} } 1 .. 8;
}

for my $backend (@backends) {
    my ( $kind, @source ) = @$backend;
    subtest $kind => sub {
        my $dbh  = DBI->connect( @source, { RaiseError => 1, PrintError => 0, PrintWarn => 0 } );
        my $json = $kind eq 'sqlite' ? 'TEXT' : 'JSON';
        $dbh->do("DROP TABLE IF EXISTS jnp_$_") for qw(docs parents);
        $dbh->do('CREATE TABLE jnp_parents (id INTEGER PRIMARY KEY)');
        $dbh->do("CREATE TABLE jnp_docs (id INTEGER PRIMARY KEY, tags $json, doc $json)");
        $dbh->do( 'INSERT INTO jnp_parents VALUES (?)', undef, $_ ) for 1 .. 8;
        $dbh->do( 'INSERT INTO jnp_docs VALUES (?, ?, ?)', undef, $_, @{ $docs{$_} } ) for sort keys %docs;
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        my $quantified = $adapter->supports('quantified_comparison');
        my $read       = sub {
            my ( $domain, $query ) = @_;
            my $rows = eval { Selecto::Engine->new( domain => $domain, adapter => $adapter )->all($query)->{rows} };
            return blessed($@) ? $@->code : $@ unless $rows;
            return join ' ', sort map { join ',', map { $_ // 'NULL' } @$_ } @$rows;
        };
        my %all = ( %shapes, %related, $adapter->supports('lateral_join') ? %lateral : () );
        for my $name ( sort keys %cases ) {
            my ( $predicate, $matched, $others ) = @{ $cases{$name} };
            $others = join ' ', sort split( / /, $others ), 4
              if $kind ne 'sqlite' && $name =~ /contains|overlap/;
            for my $shape ( sort keys %all ) {
                my ( $rows, $build ) = @{ $all{$shape} };
                next if $shape =~ / IN / && !$quantified;
                next if $shape =~ /EXISTS/ && $name eq 'json_text';    # no value expressions there
                is( $read->( $build->($predicate) ), expected( $rows, $matched ), "$name: $shape" );
                is( $read->( $build->( $E->not($predicate) ) ), expected( $rows, $others ), "NOT $name: $shape" );
            }
        }

        # The rows of an array or a document come from JSON_TABLE in FROM.
        my $tags  = $Q->new->array_rowset( 'tags', 'tag' )->select( $E->field('id')->as('k'), $E->field('tag.value')->as('v') );
        my %rows  = ( tags => [ $tags, '1 1 2 5 6 6 7' ], $kind eq 'sqlite' ? () : ( path => [ $Q->new->json_rowset( 'doc', 'item', { y => 'integer' }, type => 'inner', path => '$.o.x[*]' )->select( $E->field('id')->as('k') ), '1' ] ) );
        for my $name ( sort keys %rows ) {
            my ( $query, $ids ) = @{ $rows{$name} };
            my @columns = $name eq 'tags' ? qw(k v) : 'k';
            my $seen    = join ' ', map { "$_,$_" } split / /, $ids;
            my %once    = map { ( $_ => 1 ) } split / /, $ids;
            my $only    = $Q->new->select('id');
            is( $read->( $parents, $Q->new->with_cte( 't', $docs, $query, columns => \@columns, join => { %$on, type => 'inner' } )->select(@$pairs) ), $seen, "rows of $name in a CTE" );
            is( $read->( $parents, $Q->new->subquery_join( 't', $docs, $query, columns => \@columns, on => [ { left => 'id', right => 'k' } ], type => 'inner' )->select(@$pairs) ),
                $seen, "rows of $name in a derived table" );
            next unless $quantified;
            my $keys = $query->clear_selections->select('id');
            is( $read->( $parents, $only->where( $E->compare_any( 'eq', 'id', $docs, $keys ) ) ), join( ' ', sort keys %once ), "rows of $name in an IN query" );
            is( $read->( $parents, $only->where( $E->compare_all( 'ne', 'id', $docs, $keys ) ) ), join( ' ', grep { !$once{$_} } 1 .. 8 ), "rows of $name in a NOT IN query" );
        }
        $dbh->do("DROP TABLE jnp_$_") for qw(docs parents);
    };
}

done_testing;
