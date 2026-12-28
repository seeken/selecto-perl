use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain ();
use Selecto::Expression ();
use Selecto::Query ();
use TestSelecto;

# A text search that a database does not have is an unsupported feature. One
# that no database takes is an invalid query.
my $E = 'Selecto::Expression';
my $domain = Selecto::Domain->parse( {
    schema_version => 3,
    name => 'Notes',
    source => {
        source_table => 'notes',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id title)],
        columns => {
            id => {
                type => 'integer',
            },
            title => {
                type => 'string',
            },
        },
    },
} );
my %adapters = map { ( $_ => Selecto->adapter( $_ => ( dbh => TestSelecto::DBH->new ) ) ) } qw(duckdb mysql mariadb postgresql);

sub code_of {
    my ( $name, $expression, $selected ) = @_;
    my $query = Selecto::Query->new->select( $selected ? $expression->as('rank') : $E->field('id') );
    $query = $query->where($expression) unless $selected;
    return 'ok' if eval { $adapters{$name}->compile( $domain, $query ); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
}
my $upper = $E->can('upper') ? $E->upper( $E->field('title') ) : $E->coalesce( $E->field('title'), $E->literal('') );

is code_of( duckdb => $E->text_search( ['title'], 'oak' ) ), 'unsupported_feature', 'duckdb: a search';
is code_of( duckdb => $E->text_rank( ['title'], 'oak' ), 1 ), 'unsupported_feature', 'duckdb: a rank';
for my $name (qw(mysql mariadb)) {
    is code_of( $name => $E->text_search( ['title'], 'oak' ) ), 'ok', "$name: a search";
    is code_of( $name => $E->text_search( [$upper], 'oak' ) ), 'unsupported_feature', "$name: over an expression";
    is code_of( $name => $E->text_search( ['title'], 'oak', configuration => 'english' ) ), 'unsupported_feature', "$name: with stemming";
    is code_of( $name => $E->text_search( ['title'], 'oak', configuration => 'klingon' ) ), 'invalid_query', "$name: of no known configuration";
    is code_of( $name => $E->text_search( ['title'], '--' ) ), 'invalid_query', "$name: without a word";
}
is code_of( postgresql => $E->text_search( [$upper], 'oak', configuration => 'english' ) ), 'ok', 'postgresql has them';
is code_of( postgresql => $E->text_search( ['title'], 'oak', configuration => 'klingon' ) ), 'invalid_query', 'postgresql: of no known configuration';

SKIP: {
    skip 'DBD::SQLite is not installed', 2 unless eval { require DBI; require DBD::SQLite; 1 };
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    skip 'SQLite has no FTS5', 2 unless eval { $dbh->do('CREATE VIRTUAL TABLE notes USING fts5(title)'); 1 };
    $adapters{sqlite} = Selecto->adapter( sqlite => ( dbh => $dbh ) );
    $domain = Selecto::Domain->parse( {
        schema_version => 3,
        name => 'Notes',
        source => {
            source_table => 'notes',
            rows => 'shared',
            primary_key => 'rowid',
            field_order => [qw(rowid title)],
            columns => {
                rowid => {
                    type => 'integer',
                },
                title => {
                    type => 'string',
                },
            },
        },
    } );
    my $sqlite = sub { my ($x) = @_; my $q = Selecto::Query->new->select( $E->field('title') )->where($x);
        return 'ok' if eval { $adapters{sqlite}->compile( $domain, $q ); 1 }; return blessed($@) ? $@->code : "died: $@" };
    is $sqlite->( $E->text_search( ['title'], 'oak' ) ), 'ok', 'sqlite: a search';
    is $sqlite->( $E->text_search( ['title'], 'oak', configuration => 'english' ) ), 'unsupported_feature', 'sqlite: with stemming';
}
done_testing;
