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

# A graph has an engine of tenant 8, and its tables have a tenant t and a site s.
# The engine's tenant belongs to the column that the root binds. A child, or a
# grandchild below a table that declares nothing, that declares t, s or both is
# held to it there, to what the host requires of the other column, and to the values
# in the row of its parent. Where neither can be told the write is refused, and never
# reaches other rows.
my $E   = 'Selecto::Expression';
my $yes = JSON::PP::true;

# id => [t, s]
my %ROWS = ( 10 => [ 8, 5 ], 11 => [ 8, 6 ], 12 => [ 9, 5 ], 14 => [ 8, 8 ], 15 => [ 9, 8 ] );
my @IDS  = sort keys %ROWS;

# The tenant_field and the writes.scope.tenant field of each side.
my %ROOTS = ( nothing => [], t => ['t'], s => ['s'], 't, s' => [qw(t s)], 's, t' => [qw(s t)] );
my %CHILDREN = ( t => ['t'], s => ['s'], 'scope t' => [ undef, 't' ], 'scope s' => [ undef, 's' ], 't, s' => [qw(t s)], 's, t' => [qw(s t)] );
my %LIMITS = (
    none          => undef,
    's = 5'       => [ s => 5 ],
    's in (5, 6)' => [ s => 5, 6 ],
    't = 8'       => [ t => 8 ],
);

# The rows a write may reach, as sets for t and s, or undef where it is refused.
sub allowed {
    my ( $root, $child, $limit ) = @_;
    my $engine   = $root->[0];
    my %declared = map { ( $_ => 1 ) } grep { defined } @$child;
    my %root     = map { ( $_ => 1 ) } @$root;
    my ( $limited, @values ) = @{ $limit // [] };
    my %sets;
    $sets{$limited} = \@values if $limited && $declared{$limited};

    # An engine's tenant that the host's limit on the column excludes.
    return undef if $limited && defined($engine) && $limited eq $engine && !grep { $_ == 8 } @values;
    if ( defined($engine) && $declared{$engine} ) {
        $sets{$engine} = [8];
        return ( grep { !$sets{$_} } keys %declared ) ? undef : \%sets;
    }
    if ( keys %declared == 2 ) {
        my $own = defined $engine ? '' : $child->[0];
        return undef if grep { $_ ne $own && !$sets{$_} } keys %declared;
        return undef if $own && $sets{$own} && !grep { $_ == 8 } @{ $sets{$own} };
        $sets{$own} = [8] if $own;
        return \%sets;
    }
    my ($only) = keys %declared;

    # The child has the root's column, but declares the other: it is held on both.
    if ( defined($engine) && !defined $child->[1] ) {
        return { %sets, $engine => [8] } if $root{$only};
        return undef if $sets{$only} && !grep { $_ == 8 } @{ $sets{$only} };
        return { %sets, $engine => [8], $only => [8] };
    }
    return $sets{$only} ? \%sets : undef if $root{$only};
    return undef if $sets{$only} && !grep { $_ == 8 } @{ $sets{$only} };
    return { $only => [8] };
}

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

sub source {
    my ( $table, $tenants, @fields ) = @_;
    return (
        source => {
            source_table => "gctt_$table",
            primary_key  => 'id',
            fields       => \@fields,
            columns      => { map { ( $_ => { type => 'integer' } ) } @fields },
            associations => {},
            defined( $tenants->[0] // $tenants->[1] ) ? ( tenant_field => $tenants->[0] // $tenants->[1] ) : (),
        }
    );
}

sub domain {
    my ( $table, $tenants, $key, $children, @fields ) = @_;
    unshift @fields, 'id', $key // ();
    return {
        schema_version => 1, name => "Table $table", schemas => {}, joins => {},
        source( $table, $tenants, @fields ),
        writes => {
            operations => { map { ( $_ => { enabled => $yes } ) } qw(insert update delete) },
            fields     => { map { ( $_ => { insertable => $yes, updatable => $yes } ) } @fields },
            defined $tenants->[1] ? ( scope => { tenant => { field => $tenants->[1] } } ) : (),
            relationships => $children,
        },
    };
}

sub owned {
    my ( $key, $domain, $sync ) = @_;
    return {
        parent_key => 'id', child_key => $key, cardinality => 'many', identity_fields => ['id'],
        writable => $yes, allowed_ops => [qw(insert update delete)], domain => $domain,
        $sync ? ( ownership => 'owned', strategy => 'sync', delete_missing => $yes ) : (),
    };
}

sub command {
    my ( $table, $operation, $assignments, $id, $scope ) = @_;
    return Selecto::Write::Command->new(
        operation => $operation, relation => "gctt_$table", assignments => $assignments,
        $id ? ( predicate => $E->eq( 'id', $id ) ) : (), expected_count => 1, scope_predicate => $scope
    );
}

sub code_of {
    my ($run) = @_;
    return 'done' if eval { $run->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

for my $kind (qw(sqlite postgresql mysql mariadb)) {
    subtest $kind => sub {
        my $dbh  = connect_to($kind) or plan skip_all => "no $kind URL";
        my $sync = $kind eq 'sqlite' || $kind eq 'postgresql';
        my $drop = sub { $dbh->do("DROP TABLE IF EXISTS gctt_$_") for qw(roots middles lines) };
        $drop->();
        $dbh->do("CREATE TABLE gctt_$_ (id INTEGER PRIMARY KEY, parent_id INTEGER, t INTEGER, s INTEGER, val INTEGER)") for qw(roots middles lines);
        my $fill = sub {

            $dbh->do("DELETE FROM gctt_$_") for qw(roots middles lines);
            $dbh->do('INSERT INTO gctt_roots VALUES (1, NULL, 8, ?, 0)', undef, $_[1]);
            $dbh->do('INSERT INTO gctt_middles VALUES (1, 1, 8, 5, 0)');
            $dbh->do( 'INSERT INTO gctt_lines VALUES (?, 1, ?, ?, 0)', undef, $_, @{ $ROWS{$_} } ) for @IDS;
        };
        my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
        for my $root_name ( sort keys %ROOTS ) {
            for my $child_name ( sort keys %CHILDREN ) {
                my ( $root, $child ) = ( $ROOTS{$root_name}, $CHILDREN{$child_name} );
                for my $deep ( $kind eq 'sqlite' ? ( 0, 1 ) : 0 ) {
                    my $lines   = owned( 'parent_id', domain( 'lines', $child, 'parent_id', {}, qw(t s val) ), $sync );
                    my $middles = owned( 'parent_id', domain( 'middles', [], 'parent_id', { lines => $lines }, 'val' ) );
                    my $domain  = Selecto::Domain->parse(
                        domain( 'roots', $root, undef, $deep ? { middles => $middles } : { lines => $lines }, qw(t s val) ) );
                    for my $limit_name ( sort keys %LIMITS ) {
                        next if $kind ne 'sqlite' && $limit_name =~ /in/;
                        my $limit    = $LIMITS{$limit_name};
                        my ( $column, @values ) = @{ $limit // [] };
                        my $predicate = $limit && ( @values == 1 ? $E->eq( $column, @values ) : $E->in( $column, \@values ) );
                        my $sets      = allowed( $root, $child, $limit );

                        # As before: a child that stores the root's writes.scope.tenant
                        # and declares none is refused; an owned set is limited on it.
                        # A root without a tenant column takes no write of an engine with a tenant.
                        $sets = undef unless @$root;
                        # So is a root with both that is given no value for the second.
                        $sets = undef if @$root == 2 && ( $column // '' ) ne $root->[1];
                        my $refused = !$sets || @$root == 2 && @$child == 1;
                        $sets = { %$sets, $column => \@values } if $refused && $sets && $limit;

                        # A child has the tenant and the site of its parent's row, by
                        # name, also where it declares only one of them.
                        if ( $sets && !$deep ) {
                            my %row = ( t => 8, s => $root_name =~ /\As/ ? 8 : 5 );
                            my %own = map { ( $_ => 1 ) } grep { defined } @$child;
                            $sets = { %$sets, map { ( $_ => [ $row{$_} ] ) } grep { @$root == 2 || $own{$_} || @$child == 1 || !defined $child->[0] } @$root };
                        }
                        my %held;
                        for my $id (@IDS) {
                            my %row = ( t => $ROWS{$id}[0], s => $ROWS{$id}[1] );
                            $held{$id} = !grep { my $of = $_; !grep { $_ == $row{$of} } @{ $sets->{$of} } } keys %{ $sets // {} };
                        }
                        for my $way ( $limit ? qw(required command) : 'no limit' ) {
                            my $engine = Selecto::Engine->new(
                                adapter => $adapter,
                                domain  => $way eq 'required' ? $domain->with_required_predicate($predicate) : $domain,
                                scope   => { tenant => 8 }
                            );
                            my $run = sub {
                                my ( $line, $owned ) = @_;
                                # The root is of the engine's tenant on its own column.
                                $fill->( undef, $root_name =~ /\As/ ? 8 : 5 );
                                return code_of( sub {
                                    my @nodes = { id => 'root', command => command( 'roots', 'update', { val => 1 }, 1, $way eq 'command' ? $predicate : undef ) };
                                    push @nodes, { id => 'middle', command => command( 'middles', 'update', { val => 1 }, 1 ),
                                        bindings => [ { from => 'root', key => 'id', field => 'parent_id' } ] } if $deep;
                                    my $parent = $nodes[-1]{id};
                                    push @nodes, { id => 'line', command => $line, bindings => [ { from => $parent, key => 'id', field => 'parent_id' } ] } if $line;
                                    $engine->execute_graph( Selecto::Write::Graph->new( nodes => \@nodes,
                                        $owned ? ( owned_sets => [ { parent => $parent, relationship => 'lines', nodes => [], delete_missing => 1 } ] ) : () ) );
                                } );
                            };
                            my $left = sub { return join ' ', @{ $dbh->selectcol_arrayref('SELECT id FROM gctt_lines WHERE val = 0 ORDER BY id') } };
                            my $of   = $deep ? 'grandchild' : 'child';
                            my $name = "root $root_name, $of $child_name, $limit_name ($way)";
                            my @wrong;

                            # A root outside the limit refuses the graph on its own.
                            next if $limit && !grep { $_ == ( $column eq 't' ? 8 : $root_name =~ /\As/ ? 8 : 5 ) } @values;
                            for my $operation (qw(update delete)) {
                                for my $id ( $operation eq 'delete' ? ( 10, 12 ) : @IDS ) {
                                    my $code  = $run->( command( 'lines', $operation, $operation eq 'update' ? { val => 1 } : {}, $id ) );
                                    my $right = $refused ? 'missing_tenant_scope' : $held{$id} ? 'done' : 'cardinality_mismatch';
                                    my $rows  = join ' ', grep { $right ne 'done' || $_ ne $id } @IDS;
                                    push @wrong, "$operation $id: $code, right: $right" if $code ne $right || $left->() ne $rows;
                                }
                            }
                            if ($sync) {
                                my $code  = $run->( undef, 1 );
                                my $right = $sets ? 'done' : 'missing_tenant_scope';
                                my $rows  = join ' ', grep { !$sets || !$held{$_} } @IDS;
                                push @wrong, "sync: $code leaves " . $left->() . ", right: $right leaves $rows" if $code ne $right || $left->() ne $rows;
                            }

                            # What is stored lies within the same sets.
                            for my $values ( {}, { t => 8 }, { t => 9 }, { t => 8, s => 5 }, { t => 9, s => 5 }, { s => 9 }, { t => 8, s => 9 } ) {
                                my $code = $run->( command( 'lines', 'insert', { id => 20, val => 0, %$values } ) );
                                my ($row) = @{ $dbh->selectall_arrayref( 'SELECT t, s FROM gctt_lines WHERE id = 20', { Slice => {} } ) };
                                my $ok = !$row || $sets && !grep { my $of = $_; !grep { $_ == ( $row->{$of} // 0 ) } @{ $sets->{$of} } } keys %$sets;
                                push @wrong, "insert of " . join( ', ', map { "$_ $values->{$_}" } sort keys %$values ) . ": $code" if !$ok;
                            }
                            ok( !@wrong, $name ) or diag join "\n", @wrong;
                        }
                    }
                }
            }
        }

        # What the host says in the command of a node between them, in its scope or
        # through a guard, holds for the lines below it.
        my $domains = sub {
            my ($root) = @_;
            my $middle = domain( 'middles', ['t'], 'parent_id',
                { lines => owned( 'parent_id', domain( 'lines', ['t'], 'parent_id', {}, qw(t s val) ), $sync ) }, qw(t s val) );
            return ( $middle, domain( 'roots', $root, undef, { middles => owned( 'parent_id', $middle ) }, qw(t s val) ) );
        };
        my $tenant = $E->eq( 't', 8 );
        for my $root ( [], ['t'] ) {
            my ( $middle, $document ) = $domains->($root);
            my $engine = Selecto::Engine->new( adapter => $adapter, domain => Selecto::Domain->parse($document) );
            my $limited = Selecto::Domain->parse($middle);
            my $guards  = Selecto::Engine->new( adapter => $adapter, domain => $limited->with_required_predicate($tenant) );
            my %middles = (
                scope => command( 'middles', 'update', { val => 1 }, 1, $tenant ),
                guard => command( 'middles', 'update', { val => 1 }, 1 )->with_query_enforcement(
                    Selecto::QueryEnforcement->capture( $limited, $guards->query->where( $E->gt( 'id', 0 ) ) ) ),
            );
            for my $way ( sort keys %middles ) {
                my $run = sub {
                    my ($line) = @_;
                    $fill->( undef, 5 );
                    return code_of( sub {
                        $engine->execute_graph( Selecto::Write::Graph->new(
                            nodes => [
                                { id => 'root', command => command( 'roots', 'update', { val => 1 }, 1 ) },
                                { id => 'middle', command => $middles{$way}, bindings => [ { from => 'root', key => 'id', field => 'parent_id' } ] },
                                $line ? { id => 'line', command => $line, bindings => [ { from => 'middle', key => 'id', field => 'parent_id' } ] } : (),
                            ],
                            $line ? () : ( owned_sets => [ { parent => 'middle', relationship => 'lines', nodes => [], delete_missing => 1 } ] )
                        ) );
                    } );
                };
                my $name  = ( @$root ? 'below a root with t' : 'below a root with nothing' ) . ", the middle's $way";
                my $right = sub { return @$root ? $_[0] : 'missing_tenant_scope' };
                is( $run->( command( 'lines', 'update', { val => 1 }, 10 ) ), $right->('done'), "$name: an update" );
                is( $run->( command( 'lines', 'update', { val => 1 }, 12 ) ), $right->('cardinality_mismatch'), "$name: an update of another tenant" );
                is( $run->( command( 'lines', 'delete', {}, 12 ) ), $right->('cardinality_mismatch'), "$name: a delete of another tenant" );
                is( $run->( command( 'lines', 'insert', { id => 20, t => 9 } ) ), $right->('tenant_mismatch'), "$name: an insert for another tenant" );
                next unless $sync;
                is( $run->(), $right->('done'), "$name: an empty owned set" );
                is( join( ' ', @{ $dbh->selectcol_arrayref('SELECT id FROM gctt_lines ORDER BY id') } ),
                    @$root ? join( ' ', grep { $ROWS{$_}[0] == 9 } @IDS ) : join( ' ', @IDS ), "$name: leaves the other rows" );
            }
        }

        # Lines with a site only: the limit of their own domain says which.
        for my $filters ( $sync ? ( [ [ 'eq', 's', 5 ] ], [ [ 'in', 's', [ 5, 6 ] ] ], undef ) : () ) {
            my $lines = domain( 'lines', ['s'], 'parent_id', {}, qw(s val) );
            $lines->{required_filters} = $filters if $filters;
            my $engine = Selecto::Engine->new(
                adapter => $adapter, scope => { tenant => 8 },
                domain  => Selecto::Domain->parse( domain( 'roots', [qw(t s)], undef, { lines => owned( 'parent_id', $lines, 1 ) }, qw(t s val) ) )
            );
            $fill->( undef, 5 );
            my $code = code_of( sub {
                $engine->execute_graph( Selecto::Write::Graph->new(
                    nodes      => [ { id => 'root', command => command( 'roots', 'update', { val => 1 }, 1,
                        $filters ? $E->in( 's', [ 5, 6 ] ) : undef ) } ],
                    owned_sets => [ { parent => 'root', relationship => 'lines', nodes => [], delete_missing => 1 } ]
                ) );
            } );
            my @sites = $filters ? map { ref($_) ? @$_ : $_ } $filters->[0][2] : ();

            # The root's row has site 5, so its lines are of that site.
            my $name  = 'an empty owned set of lines with ' . ( @sites ? 'site ' . join( ' or ', @sites ) : 'any site' );
            is( $code, $filters ? 'done' : 'missing_tenant_scope', $name );
            is( join( ' ', @{ $dbh->selectcol_arrayref('SELECT id FROM gctt_lines ORDER BY id') } ),
                join( ' ', grep { my $row = $ROWS{$_}; !grep { $_ == 5 && $_ == $row->[1] } @sites } @IDS ), "$name: the rows that are left" );
        }
        $drop->();
        $dbh->disconnect;
    };
}

done_testing;
