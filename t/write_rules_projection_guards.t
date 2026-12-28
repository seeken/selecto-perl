use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Write ();
use Selecto::WriteRules ();
use Selecto::PostgreSQL::RuleCandidates ();

# Two small guards of the stored-rule path, without a database server.

sub code_of {
    my ($run) = @_;
    return 'ok' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

# _changed compares two values as JSON. A lone surrogate cannot be encoded
# by Cpanel::JSON::XS; the comparison must still be right.
my $changed = \&Selecto::WriteRules::_changed;
for my $case (
    [ 'the same string with a lone surrogate', "a\x{D800}", "a\x{D800}", 0 ],
    [ 'the same non-ASCII string with a lone surrogate', "\x{E9}\x{D800}", "\x{E9}\x{D800}", 0 ],
    [ 'two strings with lone surrogates that differ', "a\x{D800}", "b\x{D800}", 1 ],
    [ 'a surrogate string and a plain one', "a\x{D800}", 'a', 1 ],
    [ 'the same plain string', 'a', 'a', 0 ],
  )
{
    my ( $label, $left, $right, $want ) = @$case;
    is( $changed->( $left, $right ) ? 1 : 0, $want, "_changed: $label" );
}

# A projection needs the types the row's own storage check took: without
# them it is refused, never made with no types.
my $no_types = 'rule projection requires the row\'s checked storage types';
my $command = Selecto::Write::Command->new( operation => 'insert', relation => 'pg_rows', assignments => { n => 1 } );
for my $types ( undef, [], 'x' ) {
    my $error = eval { Selecto::PostgreSQL::RuleCandidates->project( bless( {}, 'NoAdapter' ), $command, { n => 1 }, $types ); 1 } ? undef : $@;
    is( blessed($error) && $error->code, 'required_data_rule_pending',
        'PostgreSQL projection without checked types: refused (' . ( ref($types) || ( $types // 'undef' ) ) . ')' )
      or diag "$error";
    like( blessed($error) && $error->message, qr/\Q$no_types\E/, '... before it touches the database' );
}

my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do('CREATE TABLE g_rows (id INTEGER PRIMARY KEY, n INTEGER)');
my $T = JSON::PP::true;
my $engine = Selecto::Engine->new(
    adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
    domain  => Selecto::Domain->parse( {
        schema_version => 3,
        domain_version => '1.0.0',
        name => 'Rows',
        source => {
            source_table => 'g_rows',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id n)],
            columns => {
                id => {
                    type => 'integer',
                },
                n => {
                    type => 'integer',
                    write => ['insert'],
                },
            },
        },
        writes => {
            insert => {},
        },
    } ),
);
my $row = Selecto::Write::Command->new( operation => 'insert', relation => 'g_rows', assignments => { n => 1 } );
for my $types ( undef, [] ) {
    is( code_of( sub { Selecto::WriteRules->_stored_values( $engine, $row, { n => 1 }, native_projection => 1,
        ( defined $types ? ( types => $types ) : () ) ) } ),
        'required_data_rule_pending', 'native projection without checked types: refused (' . ( ref($types) || 'none' ) . ')' );
}
is( code_of( sub { Selecto::WriteRules->_stored_values( $engine, $row, { n => 1 }, native_projection => 1, types => { n => 'integer' } ) } ),
    'ok', 'with the checked types it projects' );
is( code_of( sub { Selecto::WriteRules->_stored_values( $engine, $row, { n => 1 } ) } ),
    'ok', 'a host candidate (no native projection) needs no types' );
done_testing;
