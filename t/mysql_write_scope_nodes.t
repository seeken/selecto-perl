use 5.034;
use strict;
use warnings;
use Test::More;
use Selecto;

# Write scope on MySQL and MariaDB, compiled only. The handle below answers
# the catalog: code is declared an integer but stored as text.
package TestScopeCatalog {
    use DBI ();
    our @ISA = ('DBI::db');
    my %types = (id => 'int', code => 'varchar', k => 'varchar', note => 'varchar');

    sub new {return bless {Active => 1, AutoCommit => 1}, shift}

    sub selectrow_array {
        my ($self, $sql) = @_;
        return 0 if $sql =~ /lower_case_table_names/;
        return $sql =~ /\ASET STATEMENT / ? '11.4.5-MariaDB' : '8.4.5' if $sql =~ /SELECT VERSION\(\)\z/;
        die "unexpected statement $sql\n";
    }

    sub selectall_arrayref {
        my ($self, $sql) = @_;
        return [] if $sql =~ /information_schema\.VIEWS/ || $sql =~ /NUMERIC_PRECISION/;
        return [map {[$_, $types{$_}, 'scoped']} sort keys %types] if $sql =~ /COLUMN_NAME, DATA_TYPE, TABLE_NAME/;
        die "unexpected statement $sql\n";
    }
    sub DESTROY { }
}

my $x      = 'Selecto::Expression';
my %fields = (id => 'integer', code => 'integer', k => 'string', note => 'string');
my $domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Scoped',
    source => {
        source_table => 'scoped',
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %fields],
        columns => {
            map {
                $_ => {
                    type => $fields{$_},
                    ( $_ eq 'note' ? ( write => ['insert', 'update'] ) : () ),
                }
            } keys %fields,
        },
    },
    writes => {
        update => {
            bulk => JSON::PP::true,
            expected_cardinality => 'many',
        },
    },
});

# The condition a read and a write of the same scope compile to, with its
# values, or the refusal.
sub scopes {
    my ($adapter, $scope) = @_;
    my $engine  = Selecto::Engine->new(adapter => $adapter, domain => $domain->with_required_predicate($scope));
    my $outcome = sub {
        my ($work) = @_;
        my ($sql, $params) = eval {$work->()} or return ref($@) ? $@->code . ': ' . $@->message : "$@";
        $sql =~ s/.* WHERE //s;
        $sql =~ s/`(?:s0|scoped)`\.//g;
        return [$sql, $params];
    };
    my $read  = $outcome->(sub {my $read = $engine->compile($engine->query->select('id')); ($read->sql, $read->params)});
    my $write = $outcome->(sub {
        my $write = $engine->preview_write(Selecto::Write::Command->new(operation => 'update', relation => 'scoped',
            assignments => {note => 'n'}, predicate => $x->eq('id', 9)));
        return ($write->{sql}, $write->{params});
    });
    return ($read, $write);
}

for my $name (qw(mysql mariadb)) {
    my $adapter = Selecto->adapter($name => dbh => TestScopeCatalog->new);
    my $exact   = '(`%1$s` = ? AND CAST(CONVERT(`%1$s` USING utf8mb4) AS BINARY) = CAST(? AS BINARY))';
    my $same    = sub {
        my ($label, $scope, $sql, @values) = @_;
        my ($read, $write) = scopes($adapter, $scope);
        is_deeply $read, [$sql, \@values], "$name, $label: read";
        is_deeply $write, ["(`id` = ?) AND ($sql)", ['n', 9, @values]], "$name, $label: write";
    };
    my $code = sprintf $exact, 'code';
    $same->('equal to an integer stored as text', $x->eq('code', 1), $code, 1, 1);
    $same->('not equal to it',                    $x->ne('code', 1), "NOT ($code)", 1, 1);
    $same->('not equal to another spelling',      $x->ne('code', '01'), "NOT ($code)", 1, 1);
    $same->('not equal, negated',                 $x->not($x->ne('code', 1)), "NOT (NOT ($code))", 1, 1);
    $same->('not equal to a text',                $x->ne('k', 'a'), 'NOT (' . sprintf($exact, 'k') . ')', 'a', 'a');
    for my $value ('1x', undef) {
        my ($read, $write) = scopes($adapter, $x->ne('code', $value));
        like $read, qr/\Aquery_rule_not_evaluable: /, "$name, not equal to " . ($value // 'NULL') . ': a read refuses';
        is $write, $read, 'and so does a write';
    }

    # A scoped <> compiles through a node of its own. Nodes made later in the
    # same write are not taken for it.
    my $scope   = $x->ne('k', 'a');
    my $command = Selecto::Write::Command->new(operation => 'update', relation => 'scoped', assignments => {note => 'n'},
        predicate => $x->eq('id', 9), scope_predicate => $scope);
    local $adapter->{_selecto_write_scope_nodes} = Selecto::SQL::_write_scope_nodes($command);
    local $adapter->{_selecto_identity_columns}  = {k => 1};
    my %compiled;
    for (1 .. 50) {
        $adapter->_compile_write_predicate($scope, []);
        ++$compiled{$adapter->_compile_write_predicate($x->eq('k', 'b'), [])};
    }
    is_deeply \%compiled, {'`k` = ?' => 50}, "$name, a later comparison is not taken for the scope's";
}
done_testing;
