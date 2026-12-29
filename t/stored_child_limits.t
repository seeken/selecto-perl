use strict;
use warnings;
use Test::More;
use DBI;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::QueryEnforcement ();
use Selecto::Write      ();

# The checks on a collection (max_items, min_items, unique_by and data rules)
# read the children that the parent has already. They see those which the host
# lets the write reach: order 1 has line 10 of its own tenant, with sku a, and
# lines 11 and 12 of another tenant, with b and c. Line 10 has such parts.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;

sub connect_to {
    my ($kind) = @_;
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } )
      if $kind eq 'sqlite';
    my $postgres = $kind eq 'postgresql';
    my $url = $ENV{ 'SELECTO_PERL_TEST_' . ( $postgres ? 'POSTGRES' : uc $kind ) . '_URL' } or return;
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts( $url, $postgres ? () : $kind ),
        { RaiseError => 1, PrintError => 0, $postgres ? () : ( mariadb_client_found_rows => 1 ) }
    );
    $dbh->do( $postgres ? 'SET client_min_messages TO warning' : q{SET time_zone = '+00:00'} );
    return $dbh;
}

# A table whose tenant column is $tenant, if any.
sub table_spec {
    my ( $table, $tenant, $type, %extra ) = @_;
    my %columns = (
        id => 'integer', sku => 'string', t => $type,
        $table eq 'orders' ? () : ( parent_id => 'integer' )
    );
    my @fields = sort keys %columns;
    return {
        source_table => "scl_$table",
        primary_key => 'id',
        rows => defined($tenant) ? { tenant => $tenant } : 'shared',
        field_order => \@fields,
        columns => {
            map {
                ( $_ => {
                    type => $columns{$_},
                    ( defined($tenant) && $_ eq $tenant || $_ eq 'parent_id' ? () : $_ eq 'id' ? ( write => ['insert'] ) : ( write => [ 'insert', 'update' ] ) ),
                } )
            } @fields,
        },
        %extra,
    };
}

sub edge {
    my ( $child_table, $check ) = @_;
    my %assoc = (
        to          => $child_table,
        on          => { id => 'parent_id' },
        join        => 'left',
        cardinality => 'many',
        owned       => $yes,
        write       => [qw(insert update delete)],
    );
    for my $k (qw(max_items min_items unique_by)) {
        $assoc{$k} = $check->{$k} if exists $check->{$k};
    }
    return \%assoc;
}

sub domain_with {
    my ( $root_table, $rules_on ) = @_;
    if ( $rules_on && ref($rules_on) eq 'HASH' && $rules_on->{rules} ) {
        my ( $path, $rule ) = ( $rules_on->{path}, $rules_on->{rules}[0] );
        my $test = $rule->{count}
          ? { op => 'collection.count', %{ $rule->{count} } }
          : { op => 'collection.unique_by', paths => [ map { [$_] } @{ $rule->{unique_by} } ] };
        $rules_on->{target}{rules} = {
            schema      => 'selecto.data_rules.v1',
            normalizers => {},
            definitions => { check => { version => 1, test => $test } },
            bindings    => { check => { subject => { scope => 'candidate', path => [$path] }, operations => [qw(insert update)], rule => { id => 'check', version => 1 } } },
        };
    }
    return {
        schema_version => 3,
        name           => 'Table_orders',
        source         => $root_table,
        writes         => { insert => {}, update => {}, delete => {} },
    };
}

sub command {
    my ( $table, $operation, $assignments, $id ) = @_;
    return Selecto::Write::Command->new(
        operation => $operation, relation => "scl_$table", assignments => $assignments, expected_count => 1,
        defined $id ? ( predicate => $E->eq( 'id', $id ) ) : ()
    );
}

sub outcome {
    my ($run) = @_;
    return 'done' if eval { $run->(); 1 };
    my $error = $@;
    return "died: $error" unless blessed($error) && $error->isa('Selecto::Error');
    return $error->code;
}

# name => [the relationship's check, the write of a line (or a part), whether it
# passes, as the tenant's own rows count]
my $insert = sub { my ($sku) = @_; return sub { [ 'insert', { id => 20, t => $_[0], sku => $sku } ] } };
my $update = sub { [ 'update', { sku => 'a2' }, 10 ] };
my $delete = sub { [ 'delete', {}, 10 ] };
my @CHECKS = (
    [ 'max_items 2, an insert',     { max_items => 2 }, $insert->('n'), 1 ],
    [ 'max_items 1, an insert',     { max_items => 1 }, $insert->('n'), 0 ],
    [ 'min_items 2, an update',     { min_items => 2 }, $update, 0 ],
    [ 'min_items 1, a delete',      { min_items => 1 }, $delete, 0 ],
    [ 'unique_by, a foreign sku',   { unique_by => [ ['sku'] ] }, $insert->('b'), 1 ],
    [ 'unique_by, an own sku',      { unique_by => [ ['sku'] ] }, $insert->('a'), 0 ],
    [ 'a rule of 2 to 9, an update', { rules => [ { count => { min => 2, max => 9 } } ] }, $update, 0 ],
    [ 'a rule of 1 to 2, an insert', { rules => [ { count => { min => 1, max => 2 } } ] }, $insert->('n'), 1 ],
    [ 'a unique rule, a foreign sku', { rules => [ { unique_by => ['sku'] } ] }, $insert->('b'), 1 ],
);

# name => what the host says, given its own tenant, a third one and the other. required: the
# root domain's required predicate; scope, guard: of the order's command; middle:
# of the line's command, for the parts below it.
my @LIMITS = (
    [ 'the engine',             sub { ( tenant   => $_[0] ) } ],
    [ 'a required predicate',   sub { ( required => $E->eq( 't', $_[0] ) ) } ],
    [ 'the command',            sub { ( scope    => $E->eq( 't', $_[0] ) ) } ],
    [ 'a guard',                sub { ( guard    => $E->eq( 't', $_[0] ), scope => $E->eq( 't', $_[0] ) ) } ],
);

for my $kind (qw(sqlite postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh    = connect_to($kind) or plan skip_all => "no $kind URL";
        my $family = $kind =~ /\A(?:mysql|mariadb)\z/;
        my $drop   = sub { $dbh->do("DROP TABLE IF EXISTS scl_$_") for qw(parts lines orders) };
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );

        # An integer tenant, and on a collation that takes both spellings a text.
        my @types = ( [ 'integer', 'INTEGER', 8, 9, 7 ] );
        push @types, [ 'string', $family ? 'VARCHAR(20)' : 'TEXT COLLATE NOCASE', 'acme', 'zen', 'ACME' ]
          if $kind ne 'postgresql';
        for my $type (@types) {
            my ( $name, $column, $own, $third, $foreign ) = @$type;
            $drop->();
            $dbh->do("CREATE TABLE scl_$_ (id INTEGER PRIMARY KEY, parent_id INTEGER, t $column, sku VARCHAR(20))") for qw(orders lines parts);
            my $fill = sub {
                $dbh->do("DELETE FROM scl_$_") for qw(parts lines orders);
                my $row = sub { my $table = shift; $dbh->do( "INSERT INTO scl_$table VALUES (?, ?, ?, ?)", undef, @_ ) };
                $row->( 'orders', 1, undef, $own, 'o' );
                for my $table (qw(lines parts)) {
                    my $parent = $table eq 'lines' ? 1 : 10;
                    $row->( $table, 10, $parent, $own,     'a' );
                    $row->( $table, 11, $parent, $foreign, 'b' );
                    $row->( $table, 12, $parent, $foreign, 'c' );
                }
            };
            my $check = sub {
                my ( $label, $domains, $limit, $right, $deep ) = @_;
                for my $case (@CHECKS) {
                    my ( $what, $rule, $write, $passes ) = @$case;

                    # These two read their collections only for data rules.
                    next if $family && !$rule->{rules};

                    # A nested domain takes no unique_by on its relationships.
                    next if $deep && $rule->{unique_by};
                    my $domain = Selecto::Domain->parse( $domains->($rule) );
                    my $engine = sub {
                        my ( $required, $tenant ) = @_;
                        return Selecto::Engine->new( adapter => $adapter,
                            domain => $required ? $domain->with_required_predicate($required) : $domain,
                            defined $tenant ? ( scope => { tenant => $tenant } ) : () );
                    };
                    my $host  = $engine->( $limit->{required}, $limit->{tenant} // $own );
                    my $order = command( 'orders', 'update', { sku => 'o2' }, 1 );
                    $order = $order->with_scope_predicate( $limit->{scope} ) if $limit->{scope};
                    $order = $order->with_query_enforcement( Selecto::QueryEnforcement->capture( $domain, $engine->( $limit->{guard} )->query->where( $E->gt( 'id', 0 ) ) ) )
                      if $limit->{guard};
                    my $line = $deep ? command( 'lines', 'update', { sku => 'a' }, 10 ) : undef;
                    $line = $line->with_scope_predicate( $limit->{middle} ) if $line && $limit->{middle};
                    my $last = command( $deep ? 'parts' : 'lines', @{ $write->($own) } );
                    $fill->();
                    my $code = outcome( sub {
                        $host->execute_graph( Selecto::Write::Graph->new( nodes => [
                            { id => 'order', command => $order },
                            $deep ? { id => 'line', command => $line, bindings => [ { from => 'order', key => 'id', field => 'parent_id' } ] } : (),
                            { id => 'last', command => $last, bindings => [ { from => $deep ? 'line' : 'order', key => 'id', field => 'parent_id' } ] },
                        ] ) );
                    } );
                    my $wanted = $right eq 'own' ? ( $passes ? qr/\Adone\z/ : qr/\A(?:invalid_graph|data_rule_failed)\z/ ) : qr/\A$right\z/;
                    like( $code, $wanted, "$name, $label: $what" );
                }
            };
            my $lines = sub {
                my ($tenant) = @_;
                return sub {
                    my ($check) = @_;
                    my $line_tbl = table_spec( 'lines', $tenant, $name );
                    my $root_tbl = table_spec( 'orders', 't', $name, associations => { lines => edge( $line_tbl, $check ) } );
                    return domain_with( $root_tbl, $check->{rules} ? { target => $root_tbl, path => 'lines', rules => $check->{rules} } : undef );
                };
            };
            my $parts = sub {
                my ($root) = @_;
                return sub {
                    my ($check) = @_;
                    my $part_tbl = table_spec( 'parts', 't', $name );
                    my $line_tbl = table_spec( 'lines', 't', $name, associations => { parts => edge( $part_tbl, $check ) } );
                    my $root_tbl = table_spec( 'orders', $root, $name, associations => { lines => edge( $line_tbl, {} ) } );
                    return domain_with( $root_tbl, $check->{rules} ? { target => $line_tbl, path => 'parts', rules => $check->{rules} } : undef );
                };
            };
            for my $limit (@LIMITS) {
                my ( $how, $says ) = @$limit;
                $check->( $how, $lines->('t'), { $says->( $own, $third, $foreign ) }, 'own' );
                $check->( "$how, parts of a line", $parts->('t'), { $says->( $own, $third, $foreign ) }, 'own', 1 );
            }
            $check->( "the line's command, parts of a line", $parts->('t'), { middle => $E->eq( 't', $own ) }, 'own', 1 );

            # Without an engine tenant, a tenant-scoped domain refuses with missing_tenant_scope.
            my $unscoped_domain = Selecto::Domain->parse( $lines->('t')->({ max_items => 2 }) );
            my $unscoped_engine = Selecto::Engine->new( adapter => $adapter, domain => $unscoped_domain );
            $fill->();
            is(
                outcome( sub {
                    $unscoped_engine->execute_graph( Selecto::Write::Graph->new( nodes => [
                        { id => 'order', command => command( 'orders', 'update', { sku => 'o2' }, 1 ) },
                        { id => 'last', command => command( 'lines', @{ $insert->('n')->($own) } ), bindings => [ { from => 'order', key => 'id', field => 'parent_id' } ] },
                    ] ) );
                } ),
                'missing_tenant_scope',
                "$name, unscoped engine: refused with missing_tenant_scope"
            );
        }
        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
