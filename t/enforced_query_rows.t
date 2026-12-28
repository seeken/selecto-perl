use 5.034;
use strict;
use warnings;
use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::QueryEnforcement ();
use Selecto::Write            ();
use Selecto::Write::Operation ();

# A write guarded by a query changes exactly the rows that the query returns,
# also on a column whose collation takes 'ACME' for 'acme': the caller's terms
# follow the collation in both. The tenant and a limit of the host stay exact
# in both.

my $E = 'Selecto::Expression';
my $Y = JSON::PP::true;

my @backends;
push @backends,
  [ sqlite => 'NOCASE', 'TEXT COLLATE NOCASE', 'ACME' ],
  [ sqlite => 'RTRIM',  'TEXT COLLATE RTRIM',  'acme  ' ]
  if eval { require DBD::SQLite; 1 };
push @backends, [ duckdb => 'NOCASE', 'VARCHAR COLLATE NOCASE', 'ACME' ]
  if eval { require DBD::DuckDB; 1 };
for my $kind (qw(mysql mariadb)) {
    push @backends, [ $kind => 'default', 'VARCHAR(20)', 'ACME' ]
      if $ENV{ 'SELECTO_PERL_TEST_' . uc($kind) . '_URL' }
      && eval { require DBD::MariaDB; 1 };
}
plan skip_all => 'no SQLite, DuckDB, MySQL or MariaDB driver' unless @backends;

sub connection {
    my ($kind) = @_;
    my %options = ( RaiseError => 1, PrintError => 0 );
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', \%options )
      if $kind eq 'sqlite';
    return DBI->connect( 'dbi:DuckDB:dbname=:memory:', undef, undef, \%options )
      if $kind eq 'duckdb';
    require Selecto::Certification;
    my $dbh = DBI->connect(
        Selecto::Certification::_connection_parts(
            $ENV{ 'SELECTO_PERL_TEST_' . uc($kind) . '_URL' }, $kind
        ),
        { %options, mariadb_client_found_rows => 1 }
    );
    $dbh->do(q{SET time_zone = '+00:00'});
    return $dbh;
}

sub create {
    my ( $dbh, $column ) = @_;
    $dbh->do("DROP TABLE IF EXISTS eqr_$_") for qw(lines items);
    $dbh->do( 'CREATE TABLE eqr_items (id INTEGER PRIMARY KEY,'
          . " tenant_id $column, site $column, note $column, val INTEGER)" );
    $dbh->do('CREATE TABLE eqr_lines (id INTEGER PRIMARY KEY, item_id INTEGER, val INTEGER)');
    return;
}

# 27 items: every mix of the value, its other spelling and another value in
# the three columns. Item n has the line 100 + n.
sub fill {
    my ( $dbh, $other ) = @_;
    $dbh->do("DELETE FROM eqr_$_") for qw(lines items);
    my @values = ( 'acme', $other, 'beta' );
    my ( $id, @items ) = (0);
    for my $tenant (@values) {
        for my $site (@values) {
            push @items, map { [ ++$id, $tenant, $site, $_ ] } @values;
        }
    }
    $dbh->do(
        'INSERT INTO eqr_items VALUES ' . join( ', ', ('(?, ?, ?, ?, 0)') x @items ),
        undef, map { @$_ } @items
    );
    $dbh->do( 'INSERT INTO eqr_lines VALUES '
          . join( ', ', map { '(' . ( 100 + $_->[0] ) . ", $_->[0], 0)" } @items ) );
    return;
}

sub source {
    my ( $table, %columns ) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %columns ],
        columns => {
            map { ( $_ => { type => $columns{$_} } ) } keys %columns,
        },
    };
}

sub writes {
    my (@fields) = @_;
    return (
        operations => {
            insert => { enabled => $Y },
            map {
                ( $_ => { enabled => $Y, bulk => $Y, expected_cardinality => 'many' } )
            } qw(update delete)
        },
        fields => { map { ( $_ => { insertable => $Y, updatable => $Y } ) } @fields },
    );
}

# %options: tenant (the tenant column), declared (tenant column with tenants => 'all'),
# limit (the host's required_filters).
sub document {
    my (%options) = @_;
    my $tenant = $options{tenant};
    my $tenant_col = $tenant // ( $options{declared} ? 'tenant_id' : undef );
    my %item_cols = (
        id        => { type => 'integer', write => ['insert'] },
        val       => { type => 'integer', write => [qw(insert update)] },
        tenant_id => { type => 'string', ( defined($tenant_col) && $tenant_col eq 'tenant_id' ? () : ( write => [qw(insert update)] ) ) },
        site      => { type => 'string', ( defined($tenant_col) && $tenant_col eq 'site'      ? () : ( write => [qw(insert update)] ) ) },
        note      => { type => 'string', write => [qw(insert update)] },
    );
    return {
        schema_version => 3,
        name           => 'Items',
        ( $options{declared} ? ( tenants => 'all' ) : () ),
        source         => {
            source_table => 'eqr_items',
            rows         => defined($tenant_col) ? { tenant => $tenant_col } : 'shared',
            primary_key  => 'id',
            field_order  => [ sort keys %item_cols ],
            columns      => \%item_cols,
            associations => {
                lines => {
                    to          => 'lines',
                    on          => { id => 'item_id' },
                    join        => 'left',
                    cardinality => 'many',
                    owned       => $Y,
                    write       => [qw(insert update delete)],
                    left_out    => 'delete',
                },
            },
        },
        schemas => {
            lines => {
                source_table => 'eqr_lines',
                rows         => defined($tenant_col) ? 'owned' : 'shared',
                primary_key  => 'id',
                field_order  => [qw(id item_id val)],
                columns      => {
                    id      => { type => 'integer', write => ['insert'] },
                    item_id => { type => 'integer' },
                    val     => { type => 'integer', write => [qw(insert update)] },
                },
            },
        },
        writes => {
            insert => {},
            update => { bulk => $Y, expected_cardinality => 'many' },
            delete => { bulk => $Y, expected_cardinality => 'many' },
        },
        $options{limit} ? ( required_filters => [ $options{limit} ] ) : (),
    };
}

# Each context: its name, the document's options (for the other spelling), and
# the engine's.
my @bound    = ( scope => { tenant => 'acme' } );
my @contexts = (
    [ 'no limit',                 sub { () } ],
    [ 'a limit on the site',      sub { ( limit => [ 'eq', 'site', 'acme' ] ) } ],
    [ 'a limit to two spellings', sub { ( limit => [ 'in', 'site', [ 'acme', $_[0] ] ] ) } ],
    [ 'a limit on the note',      sub { ( limit => [ 'ne', 'note', 'beta' ] ) } ],
    [ 'a tenant', sub { ( tenant => 'tenant_id' ) }, @bound ],
    [ 'a tenant and a limit',
        sub { ( tenant => 'tenant_id', limit => [ 'eq', 'site', 'acme' ] ) }, @bound ],
);

# The caller's filters on a column.
sub filters {
    my ($column) = @_;
    return (
        [ 'ne',     $E->ne( $column, 'acme' ) ],
        [ 'not in', $E->not( $E->in( $column, ['acme'] ) ) ],
        [ 'not eq', $E->not( $E->eq( $column, 'acme' ) ) ],
        [ 'eq',     $E->eq( $column, 'acme' ) ],
        [ 'in',     $E->in( $column, [ 'acme', 'none' ] ) ],
    );
}

sub outcome {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    return blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@";
}

for my $backend (@backends) {
    my ( $kind, $label, $column, $other ) = @$backend;
    my $dbh     = connection($kind);
    my $adapter = Selecto->adapter( $kind => ( dbh => $dbh ) );
    create( $dbh, $column );
    my $engine  = sub {
        my ( $name, $options, @engine ) = @{ $_[0] };
        return Selecto::Engine->new(
            adapter => $adapter,
            domain  => Selecto::Domain->parse( document( $options->($other) ) ),
            @engine
        );
    };
    my $read = sub {
        my ( $host, $filter ) = @_;
        return [ map { $_->[0] } @{ $host->all(
            $host->query->select('id')->order_by('id')->where($filter) )->{rows} } ];
    };
    my $returns = sub {
        my ( $host, $filter, $id ) = @_;
        return scalar grep { $_ == $id } @{ $read->( $host, $filter ) };
    };
    my $command = sub {
        my ( $table, $operation, $assignments, $ids ) = @_;
        return Selecto::Write::Command->new(
            relation    => "eqr_$table",
            operation   => $operation,
            assignments => $assignments,
            $ids ? ( predicate => $E->in( 'id', $ids ) ) : (),
            expected_count => $ids && @$ids > 1 ? undef : 1,
        );
    };
    my $guarded = sub {
        my ( $host, $filter, @command ) = @_;
        return $host->enforce_query( $command->(@command), $host->query->where($filter) );
    };
    my $ids = sub {
        return $dbh->selectcol_arrayref("SELECT id FROM eqr_$_[0] ORDER BY id");
    };

    subtest "$kind, $label: one command" => sub {
        fill( $dbh, $other );
        is_deeply $read->( $engine->( $contexts[0] ), $E->eq( 'note', 'acme' ) ),
          [ grep { $_ % 3 } 1 .. 27 ], 'the collation takes both spellings';
        is_deeply $read->( $engine->( $contexts[4] ), $E->eq( 'tenant_id', 'acme' ) ),
          [ 1 .. 9 ], '... but a tenant is one spelling';
        for my $context (@contexts) {
            my $host = $engine->($context);
            for my $field (qw(note site tenant_id)) {
                for my $filter ( filters($field) ) {
                    my ( $shape, $expression ) = @$filter;
                    for my $operation (qw(delete update)) {
                        # DuckDB updates no row under a bound tenant.
                        next if $kind eq 'duckdb' && $operation eq 'update' && @$context > 2;
                        fill( $dbh, $other );
                        my $rows = $read->( $host, $expression );
                        my $code = outcome( sub {
                            $host->execute_write( $guarded->( $host, $expression, 'items',
                                $operation, $operation eq 'update' ? { val => 1 } : {}, [ 1 .. 27 ] ) );
                        } );
                        my %left = map { ( $_->[0] => $_->[1] ) } @{
                            $dbh->selectall_arrayref('SELECT id, val FROM eqr_items') };
                        my $changed = [ grep { !defined $left{$_} || $left{$_} } 1 .. 27 ];
                        is_deeply [ $code, $changed ], [ 'ok', $rows ],
                          "$context->[0]: $operation, $shape on $field";
                    }
                }
            }
        }
    };

    # A guarded insert is admitted when the query would return the new row.
    subtest "$kind, $label: an insert" => sub {
        plan skip_all => 'DuckDB refuses every guarded insert' if $kind eq 'duckdb';
        for my $context (@contexts) {
            my $host = $engine->($context);
            for my $filter ( filters('note') ) {
                my ( $shape, $expression ) = @$filter;
                for my $value ( 'acme', $other, 'beta' ) {
                    fill( $dbh, $other );
                    $dbh->do( 'INSERT INTO eqr_items VALUES (?, ?, ?, ?, ?)',
                        undef, 40, 'acme', 'acme', $value, 0 );
                    my $admitted = $returns->( $host, $expression, 40 );
                    $dbh->do('DELETE FROM eqr_items WHERE id = 40');
                    my %row  = ( id => 40, tenant_id => 'acme', site => 'acme', note => $value );
                    my $code = outcome( sub {
                        $host->execute_write(
                            $guarded->( $host, $expression, 'items', 'insert', \%row ) );
                    } );
                    is_deeply [ $code, scalar grep { $_ == 40 } @{ $ids->('items') } ],
                      $admitted ? [ 'ok', 1 ] : [ 'query_rule_violation', 0 ],
                      "$context->[0]: $shape, '$value'";
                }
            }
        }
    };

    # A declared tenant is one spelling, also where the guarding query names it
    # in an ordinary filter and the host allows both spellings.
    subtest "$kind, $label: the tenant in the query" => sub {
        for my $case (
            [ 'tenant_id', 'rows.tenant on tenant_id', sub { ( tenant => 'tenant_id' ) }, @bound ],
            [ 'site',      'rows.tenant on site',      sub { ( tenant => 'site' ) },      @bound ],
          )
        {
            my ( $column, @context ) = @$case;
            my $both    = [ $column, [ 'acme', $other ] ];
            my $options = $context[1];
            $context[1] = sub { $options->(), limit => [ 'in', @$both ] };
            my $context = \@context;
            my $host    = $engine->($context);
            for my $filter ( filters($column) ) {
                my ( $shape, $expression ) = @$filter;
                for my $value ( 'acme', $other ) {
                    my $right = ( $value eq 'acme' ) && ( $shape =~ /\A(?:eq|in)\z/ );
                    for my $operation ( $kind eq 'duckdb' ? 'delete' : qw(insert update delete) ) {
                        fill( $dbh, $other );
                        my $insert = $operation eq 'insert';
                        my %row    = ( tenant_id => 'acme', site => 'acme', $column => $value );
                        $dbh->do( 'INSERT INTO eqr_items VALUES (40, ?, ?, ?, 0)', undef, @row{qw(tenant_id site)}, 'acme' ) unless $insert;
                        my $write = $command->( 'items', $operation,
                            $insert ? { %row, id => 40, note => 'acme', val => 1 }
                            : $operation eq 'update' ? { val => 1 } : {}, $insert ? () : [40]
                        );
                        my $code = outcome( sub {
                            $host->execute_write( $host->enforce_query( $write, $host->query->where($expression) ) );
                        } );
                        my ($val) = $dbh->selectrow_array('SELECT val FROM eqr_items WHERE id = 40');
                        my $done = $operation eq 'delete' ? !defined $val : $val;
                        my $expected_err = $insert
                            ? ( $value ne 'acme' ? 'tenant_mismatch' : 'query_rule_violation' )
                            : 'cardinality_mismatch';
                        is_deeply [ $code, $done ? 1 : 0 ],
                          $right ? [ 'ok', 1 ] : [ $expected_err, 0 ],
                          "$context->[0]: $operation, $shape, a row of '$value'";
                    }
                }
            }
        }
    };

    # Of two guards with one filter, one may come from an engine that the host
    # limits to it.
    subtest "$kind, $label: two guards" => sub {
        my $equal   = $E->eq( 'note', 'acme' );
        my $host    = $engine->( $contexts[0] );
        my $limited = Selecto::Engine->new( adapter => $adapter, domain => $host->domain->with_required_predicate($equal) );
        my @guards  = map { Selecto::QueryEnforcement->capture( $host->domain, $_ ) }
          $host->query->where( $E->all( $equal, $E->gt( 'id', 0 ) ) ), $limited->query->where( $E->gt( 'id', 0 ) );
        is $guards[0]->predicate_fingerprint, $guards[1]->predicate_fingerprint, 'the filters are one';
        for my $order ( [ 0, 1 ], [ 1, 0 ] ) {
            fill( $dbh, $other );
            my $delete = $command->( 'items', 'delete', {}, [ 1, 2, 3 ] );
            $delete = $delete->with_query_enforcement($_) for @guards[@$order];
            is outcome( sub { $host->execute_write($delete) } ), 'ok', 'the delete runs';
            is_deeply $ids->('items'), [ 2 .. 27 ], '... and keeps the other spelling';
        }
    };

    # The children of a guarded root are reached only with it.
    subtest "$kind, $label: a graph" => sub {
        plan skip_all => 'DuckDB has no graph writes' if $kind eq 'duckdb';
        for my $context (@contexts) {
            my $host = $engine->($context);
            for my $filter ( filters('note') ) {
                my ( $shape, $expression ) = @$filter;
                for my $what ( 'a child', 'a read anchor', $kind eq 'sqlite' ? 'an owned set' : () ) {
                    my $anchor = $what eq 'a read anchor';
                    my $set    = $what eq 'an owned set';
                    for my $id ( 1, 2, 3, 5, 10 ) {
                        fill( $dbh, $other );
                        my $returned = $returns->( $host, $expression, $id );
                        my $root     = {
                            id      => 'item',
                            command => $guarded->( $host, $expression, 'items', 'update',
                                $anchor ? {} : { val => 1 }, [$id] ),
                            $anchor ? ( reference_only => 1 ) : ()
                        };
                        my $line = {
                            id      => 'line',
                            command => $anchor
                            ? $command->( 'lines', 'insert', { id => 200, val => 1 } )
                            : $command->( 'lines', 'update', { val => 1 }, [ 100 + $id ] ),
                            bindings => [ { from => 'item', key => 'id', field => 'item_id' } ]
                        };
                        my $graph = Selecto::Write::Graph->new(
                            nodes => [ $root, $set ? () : $line ],
                            $set
                            ? ( owned_sets => [ { parent => 'item', relationship => 'lines',
                                    nodes => [], delete_missing => 1 } ] )
                            : ()
                        );
                        my $code  = outcome( sub { $host->execute_graph($graph) } );
                        my $lines = $set
                          ? 27 - @{ $ids->('lines') }
                          : $dbh->selectrow_array('SELECT COUNT(*) FROM eqr_lines WHERE val = 1');
                        is_deeply [ $code, $lines ],
                          $returned ? [ 'ok', 1 ] : [ 'cardinality_mismatch', 0 ],
                          "$context->[0]: $what of item $id, $shape";
                    }
                }
            }
        }
    };

    # The portable operation keeps the two parts of its query apart as well.
    subtest "$kind, $label: a portable operation" => sub {
        for my $context ( grep { @$_ == 2 } @contexts ) {
            my $document = document( $context->[1]->($other) );
            $document->{writes}{$_} = {} for qw(update delete);
            my $host = Selecto::Engine->new(
                adapter => $adapter,
                domain  => Selecto::Domain->parse($document),
            );
            for my $filter ( filters('note') ) {
                my ( $shape, $expression ) = @$filter;
                for my $operation (qw(delete update)) {
                    for my $id ( 1 .. 6 ) {
                        fill( $dbh, $other );
                        my $returned = $returns->( $host, $expression, $id );
                        my $write    = Selecto::Write::Operation->new($document);
                        $write = $operation eq 'update'
                          ? $write->update( { val => 1 } )
                          : $write->delete;
                        my $code = outcome( sub {
                            $host->execute_write(
                                $write->filter( [ 'id', $id ] )
                                  ->enforce_query( $host->query->where($expression) )
                                  ->compile( storage_backend => $kind )->{command} );
                        } );
                        my $changed = 27 - $dbh->selectrow_array(
                            'SELECT COUNT(*) FROM eqr_items WHERE val = 0');
                        is_deeply [ $code, $changed ],
                          $returned ? [ 'ok', 1 ] : [ 'cardinality_mismatch', 0 ],
                          "$context->[0]: $operation of item $id, $shape";
                    }
                }
            }
        }
    };
    $dbh->do("DROP TABLE IF EXISTS eqr_$_") for qw(lines items);
    $dbh->disconnect;
}

done_testing;
