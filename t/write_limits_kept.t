use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Write            ();
use Selecto::Write::Multi     ();
use Selecto::Write::Operation ();
use TestSavedViews;

# A limit that the host puts on a write holds on every way to the database: a
# batch whose operations bring their own domains, a guarding query, a compiled
# portable command, command metadata, and a row that shares its key with a row
# of another relation. Synthetic data only.

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';

my %TICKET = (
    id => 'integer', tenant_id => 'integer', user_id => 'integer', status => 'string', region => 'string' );
my %NOTE    = ( id => 'integer', org_id    => 'integer', body => 'string' );
my %PROFILE = ( id => 'integer', tenant_id => 'integer', bio  => 'string' );

sub relation {
    my ( $table, $columns, %o ) = @_;
    return { source_table => "wl_$table", primary_key => 'id', fields => [ sort keys %$columns ], associations => {},
        columns => { map { ( $_ => { type => $columns->{$_} } ) } keys %$columns }, %o };
}

sub writes {
    my ( $columns, %o ) = @_;
    return {
        operations => {
            insert => { enabled => $T }, update => { enabled => $T, bulk => $T }, delete => { enabled => $T, bulk => $T },
            upsert => { enabled => $T, conflict_targets => [ ['id'], [ 'tenant_id', 'id' ] ] },
        },
        fields => { map { ( $_ => { insertable => $T, updatable => $T } ) } keys %$columns }, %o };
}

sub tickets {
    my (%o) = @_;
    my $field  = exists $o{tenant_field} ? delete $o{tenant_field} : 'tenant_id';
    my $writes = delete $o{writes} // {};
    return { schema_version => 1, name => 'tickets', schemas => {}, joins => {},
        source => relation( tickets => \%TICKET, ( defined $field ? ( tenant_field => $field ) : () ) ),
        writes => writes( \%TICKET, %$writes ), %o };
}

sub notes {
    my (%o) = @_;
    my $writes = writes( \%NOTE );
    delete $writes->{operations}{upsert};
    return { schema_version => 1, name => 'notes', schemas => {}, joins => {},
        source => relation( notes => \%NOTE, %o ), writes => $writes };
}

sub profiles {
    my (%o) = @_;
    my $writes = writes( \%PROFILE );
    $writes->{operations}{upsert}{conflict_targets} = [ [ 'tenant_id', 'id' ] ];
    return { schema_version => 1, name => 'profiles', joins => {},
        source => relation( profiles => \%PROFILE, tenant_field => 'tenant_id',
            associations => { ticket => { queryable => 'ticket', owner_key => 'id', related_key => 'id', cardinality => 'one', %{ $o{pair} // {} } } } ),
        schemas => { ticket => relation( tickets => \%TICKET, ( $o{shared} ? () : ( tenant_field => 'tenant_id' ) ) ) },
        writes => $writes };
}

sub domain    { return Selecto::Domain->parse(@_) }
sub operation { return Selecto::Write::Operation->new(@_) }

sub command {
    my ( $operation, $table, $assignments, $predicate, %o ) = @_;
    return Selecto::Write::Command->new( operation => $operation, relation => "wl_$table", assignments => $assignments // {},
        ( defined $predicate ? ( predicate => $predicate ) : () ), %o );
}

sub code_of {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

my $EU = $E->eq( region    => 'eu' );
my $T7 = $E->eq( tenant_id => 7 );

# DuckDB takes no update under a tenant (write_capability_missing).
my @backends = TestSavedViews->backends;

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $db     = $connect->();
        my @tables = qw(wl_profiles wl_notes wl_tickets);

        # MySQL and MariaDB take no upsert under a tenant, and check a written row by a key of its own.
        my $family = $kind =~ /\A(?:mysql|mariadb)\z/;
        my $keys   = $family ? 'PRIMARY KEY (id)' : 'PRIMARY KEY (tenant_id, id)';
        my $reset  = sub {
            $db->do("DROP TABLE IF EXISTS $_") for @tables;
            $db->do($_) for
              'CREATE TABLE wl_tickets (id integer NOT NULL, tenant_id integer NOT NULL, user_id integer, status varchar(40), region varchar(40), PRIMARY KEY (id))',
              'CREATE TABLE wl_notes (id integer NOT NULL, org_id integer NOT NULL, body varchar(40), PRIMARY KEY (id))',
              "CREATE TABLE wl_profiles (id integer NOT NULL, tenant_id integer NOT NULL, bio varchar(40), $keys)",
              q{INSERT INTO wl_tickets VALUES (1, 7, 1, 'open', 'eu'), (2, 8, 2, 'open', 'us'), (3, 7, 3, 'open', 'us')},
              q{INSERT INTO wl_notes VALUES (1, 7, 'ours'), (2, 8, 'theirs')},
              q{INSERT INTO wl_profiles VALUES (3, 7, 'ours')};
        };
        my $adapter = Selecto->adapter( $kind => ( dbh => $db ) );
        my $engine  = sub { my ( $domain, %o ) = @_; return Selecto::Engine->new( domain => $domain, adapter => $adapter, %o ) };
        my $stored  = sub {
            return join ' ', map { join ':', map { $_ // '-' } @$_ }
              @{ $db->selectall_arrayref('SELECT id, tenant_id, status, region FROM wl_tickets ORDER BY id') };
        };
        my $before  = '1:7:open:eu 2:8:open:us 3:7:open:us';
        my $refused = sub {
            my ( $name, $code, $work ) = @_;
            $reset->();
            is code_of($work), $code, "$name: $code";
            is $stored->(), $before, "$name: nothing is written";
        };
        my $accepted = sub {
            my ( $name, $after, $work ) = @_;
            $reset->();
            is code_of($work), 'ok', "$name: accepted";
            is $stored->(), $after, "$name: written";
        };
        my %compile = ( storage_backend => $kind );
        my $multi   = sub {
            my ( $host, @operations ) = @_;
            my ( $multi, $n ) = ( Selecto::Write::Multi->new, 0 );
            $multi = $multi->append( 'op' . ++$n, $_ ) for @operations;
            return sub { $multi->run( $host, %compile ) };
        };

        subtest 'a batch of operations keeps the limits of its engine' => sub {
            my $plain = tickets();
            my $host  = $engine->( domain($plain)->with_required_predicate($T7) );
            $refused->( "another tenant's row", 'cardinality_mismatch', $multi->( $host,
                operation($plain)->delete->filter( [ 'id', 2 ] ) ) );
            $refused->( 'a row moved to another tenant', 'tenant_mismatch', $multi->( $host,
                operation($plain)->update( { tenant_id => 8 } )->filter( [ 'id', 1 ] ) ) );
            $refused->( 'a row inserted for another tenant', 'query_rule_violation', $multi->( $host,
                operation($plain)->insert( { id => 9, tenant_id => 8 } ) ) );
            $refused->( 'an upsert, as on the engine itself', 'query_enforcement_unsupported_operation', $multi->( $host,
                operation($plain)->upsert( { id => 1, tenant_id => 7, status => 'x' } )->conflict_target( ['id'] ) ) );
            $accepted->( 'a row of the tenant', '1:7:done:eu 2:8:open:us 3:7:open:us', $multi->( $host,
                operation($plain)->update( { status => 'done' } )->filter( [ 'id', 1 ] ) ) );

            my $eu = $engine->( domain($plain)->with_required_predicate($EU) );
            $refused->( 'a row outside another required condition', 'cardinality_mismatch', $multi->( $eu,
                operation($plain)->update( { status => 'x' } )->filter( [ 'id', 3 ] ) ) );
            $refused->( 'the second operation too', 'cardinality_mismatch', $multi->( $eu,
                operation($plain)->update( { status => 'x' } )->filter( [ 'id', 1 ] ),
                operation($plain)->delete->filter( [ 'id', 3 ] ) ) );

            my $loose = tickets( tenant_field => undef );
            my $bound = $engine->( domain($plain), scope => { tenant => 7 } );
            $refused->( 'a domain that leaves out the tenant column', 'missing_tenant_scope', $multi->( $bound,
                operation($loose)->delete->filter( [ 'id', 2 ] ) ) );
            $refused->( 'the same under a required tenant', 'missing_tenant_scope', $multi->( $host,
                operation($loose)->update( { tenant_id => 8 } )->filter( [ 'id', 1 ] ) ) );
            my $readonly = tickets();
            $readonly->{source}{readonly} = $T;
            $refused->( 'a read-only engine', 'write_operation_not_enabled', $multi->( $engine->( domain($readonly) ),
                operation($plain)->delete->filter( [ 'id', 1 ] ) ) );
            $refused->( 'an engine whose domain needs a tenant', 'missing_tenant_scope', $multi->(
                $engine->( domain( tickets( tenant_required => $T ) ) ),
                operation($plain)->delete->filter( [ 'id', 1 ] ) ) );
        };

        subtest 'a batch member on another relation' => sub {
            my $host = $engine->( domain( tickets() )->with_required_predicate($T7) );
            my $body = sub { return join ' ', map { "@$_" } @{ $db->selectall_arrayref('SELECT id, org_id, body FROM wl_notes ORDER BY id') } };
            my $op   = operation( notes( tenant_field => 'org_id' ) );
            $refused->( "another tenant's row", 'cardinality_mismatch', $multi->( $host,
                $op->update( { body => 'x' } )->filter( [ 'id', 2 ] ) ) );
            is $body->(), '1 7 ours 2 8 theirs', 'the other relation is unchanged';
            $refused->( 'a row moved to another tenant', 'tenant_mismatch', $multi->( $host,
                $op->update( { org_id => 8 } )->filter( [ 'id', 1 ] ) ) );
            $accepted->( 'a row of the tenant', $before, $multi->( $host, $op->update( { body => 'x' } )->filter( [ 'id', 1 ] ) ) );
            is $body->(), '1 7 x 2 8 theirs', 'only its row is changed';
            $refused->( 'a relation without a tenant column', 'query_rule_unsupported_field', $multi->( $host,
                operation( notes() )->delete->filter( [ 'id', 2 ] ) ) );
            $refused->( 'a condition that the relation does not have', 'query_rule_unsupported_field', $multi->(
                $engine->( domain( tickets() )->with_required_predicate($EU) ), $op->delete->filter( [ 'id', 2 ] ) ) );
            my $bound = $engine->( domain( tickets() ), scope => { tenant => 7 } );
            $refused->( 'the tenant of the engine', 'cardinality_mismatch', $multi->( $bound,
                $op->delete->filter( [ 'id', 2 ] ) ) );
        };

        subtest 'an owner that the host binds' => sub {
            my $owned = tickets( writes => { host_bound_fields => { user_id => { mode => 'owner', source => [ 'context', 'user_id' ] } } } );
            my $host = $engine->( domain($owned), write_context => { user_id => 1 } );
            $refused->( 'a domain that leaves out the owner', 'host_bound_field', $multi->( $host,
                operation( tickets() )->delete->filter( [ 'id', 2 ] ) ) );
            $accepted->( 'the same owner', '1:7:done:eu 2:8:open:us 3:7:open:us', $multi->( $host,
                operation($owned)->update( { status => 'done' } )->filter( [ 'id', 1 ] ) ) );
        };

        subtest 'a guarding query from an engine with a tenant' => sub {
            my $loose  = domain( tickets( tenant_field => undef ) );
            my $seven  = $engine->( $loose, scope => { tenant => 7 } );
            my $eight  = $engine->( $loose, scope => { tenant => 8 } );
            my $plain  = $engine->($loose);
            my $update = command( update => 'tickets', { status => 'x' }, $E->eq( id => 2 ) );
            my $query  = sub { return $_[0]->query->where( $E->eq( id => 2 ) ) };
            $refused->( 'a root without the tenant column', 'missing_tenant_scope',
                sub { $plain->execute_write( $plain->enforce_query( $update, $query->($seven) ) ) } );
            $refused->( 'the same in a batch', 'missing_tenant_scope',
                sub { $plain->execute_batch( Selecto::Write::Batch->new( $plain->enforce_query( $update, $query->($seven) ) ) ) } );
            $refused->( 'an engine of another tenant', 'missing_tenant_scope',
                sub { $eight->execute_write( $eight->enforce_query( $update, $query->($seven) ) ) } );
            $refused->( 'two tenants', 'tenant_mismatch',
                sub { $seven->enforce_query( $seven->enforce_query( $update, $query->($seven) ), $query->($eight) ) } );
            my $portable = operation( tickets( tenant_field => undef ) )->update( { status => 'x' } )->filter( [ 'id', 2 ] );
            $refused->( 'a portable operation', 'missing_tenant_scope',
                sub { $plain->execute_write( $portable->enforce_query( $query->($seven) )->compile(%compile)->{command} ) } );
            $refused->( 'two tenants of a portable operation', 'tenant_mismatch',
                sub { $portable->enforce_query( $query->($seven) )->enforce_query( $query->($eight) ) } );
        };

        subtest 'a compiled command says its tenant' => sub {
            for my $contract ( tickets(), tickets( tenant_field => undef ) ) {
                my $domain = domain($contract);
                my $name   = defined $domain->tenant_field ? 'with a tenant column' : 'without one';
                my $delete = sub { return operation($contract)->with_tenant(7)->delete->filter( [ 'id', $_[0] ] )->compile(%compile) };
                $refused->( "an engine without a tenant, $name", 'missing_tenant_scope',
                    sub { $engine->($domain)->execute_write( $delete->(2)->{command} ) } );
                $refused->( "a copy of the command, $name", 'missing_tenant_scope',
                    sub { my $c = $delete->(2)->{command}; $engine->($domain)->execute_write( $c->with_metadata( $c->metadata ) ) } );
                $refused->( "in a batch, $name", 'missing_tenant_scope',
                    sub { $engine->($domain)->execute_batch( Selecto::Write::Batch->new( $delete->(2)->{command} ) ) } );
                $refused->( "in a graph, $name", 'missing_tenant_scope', sub {
                    $engine->($domain)->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'a', command => $delete->(2)->{command} } ] ) ) } );
                $refused->( "an engine of another tenant, $name", 'tenant_mismatch',
                    sub { $engine->( $domain, scope => { tenant => 8 } )->execute_write( $delete->(2)->{command} ) } );
                my $own = sub {
                    my $c = $delete->(1);
                    $engine->($domain)->with_write_context( $c->{context} )->execute_write( $c->{command} );
                };
                if ( defined $domain->tenant_field ) {
                    $accepted->( 'the context that compile returned', '2:8:open:us 3:7:open:us', $own );
                }
                else { $refused->( 'a context for a domain without a tenant column', 'missing_tenant_scope', $own ) }
            }
            $accepted->( 'a host that requires exactly this tenant', '2:8:open:us 3:7:open:us', sub {
                $engine->( domain( tickets() )->with_required_predicate($T7) )->execute_write(
                    operation( tickets() )->with_tenant(7)->delete->filter( [ 'id', 1 ] )->compile(%compile)->{command} ) } );
        };

        subtest 'a tenant condition of a portable operation binds the new row' => sub {
            my $domain = domain( tickets() );
            my $move   = operation( tickets() )->update( { tenant_id => 8 } )->filter( [ 'id', 1 ] );
            my $seven  = $engine->( $domain, scope => { tenant => 7 } );
            my %case   = (
                'required filters' => sub { $move->compile( %compile, context => { required_filters => [ [ 'tenant_id', 7 ] ] } ) },
                "a query of the tenant's engine" =>
                  sub { $move->enforce_query( $seven->query->where( $E->eq( id => 1 ) ) )->compile(%compile) },
            );
            for my $name ( sort keys %case ) {
                $refused->( "$name, on a plain engine", 'query_rule_violation',
                    sub { $engine->($domain)->execute_write( $case{$name}->()->{command} ) } );
                $refused->( "$name, on the tenant's engine", 'tenant_mismatch',
                    sub { $seven->execute_write( $case{$name}->()->{command} ) } );
            }
        };

        subtest 'metadata of a caller governs nothing' => sub {
            my $host = $engine->( domain( tickets() ), scope => { tenant => 7 } );
            my @keys = ( portable_foreign_key_guards => 1, __selecto_post_image_scope => $E->eq( id => 1 ),
                __selecto_tenant_fields => [], __selecto_graph_bound => 0, __selecto_primary_key => 'region',
                __selecto_insert_types  => {}, __selecto_write_limit => 1_000_000, __selecto_unique_keys => {} );
            while ( my ( $key, $value ) = splice @keys, 0, 2 ) {
                $refused->( "$key: a row that leaves the scope of its command", 'query_rule_violation', sub {
                    $host->execute_write( command( update => 'tickets', { region => 'us' }, $E->eq( id => 1 ),
                        scope_predicate => $EU, metadata => { $key => $value } ) ) } );
            }
            my $bare = $engine->( domain( tickets( tenant_field => undef ) ) );
            my $governed = $bare->governed_write( command( update => 'tickets', { status => 'x' }, $E->eq( id => 1 ),
                metadata => { __selecto_post_image_scope => $EU, __selecto_graph_bound => 1, __selecto_tenant_fields => ['region'],
                    __selecto_row_revision => { columns => ['id'] } } ) );
            my $own = $bare->governed_write( command( update => 'tickets', { status => 'x' }, $E->eq( id => 1 ) ) );
            is_deeply [ sort keys %{ $governed->metadata } ], [ sort keys %{ $own->metadata } ], 'a key that only the engine sets is dropped';
        };

        subtest 'a key shared with a row of another relation' => sub {
            my $host   = $engine->( domain( profiles() ), scope => { tenant => 7 } );
            my $bios   = sub { return join ' ', map { "@$_" } @{ $db->selectall_arrayref('SELECT id, tenant_id, bio FROM wl_profiles ORDER BY id') } };
            my $insert = sub { return command( insert => 'profiles', { id => $_[0], bio => 'new' } ) };
            my $upsert = sub {
                return command( upsert => 'profiles', { id => $_[0], bio => 'new' }, undef,
                    metadata => { conflict_target => [ 'tenant_id', 'id' ], upsert_update_fields => ['bio'] } );
            };
            for my $case (
                [ 'an insert', sub { $host->execute_write( $insert->(2) ) } ],
                ( $family ? () : [ 'an upsert', sub { $host->execute_write( $upsert->(2) ) } ] ),
                [ 'a batch',   sub { $host->execute_batch( Selecto::Write::Batch->new( $insert->(1), $insert->(2) ) ) } ],
                [ 'a required tenant', sub {
                    $engine->( domain( profiles() )->with_required_predicate($T7) )
                      ->execute_write( command( insert => 'profiles', { id => 2, tenant_id => 7, bio => 'new' } ) ) } ],
              )
            {
                $refused->( "$case->[0] with the key of another tenant's row", 'cardinality_mismatch', $case->[1] );
                is $bios->(), '3 7 ours', "$case->[0]: no row is stored";
            }

            # MySQL and MariaDB refuse every update of the key under a tenant.
            $refused->( "an update to the key of another tenant's row",
                $family ? 'query_rule_not_evaluable' : 'cardinality_mismatch',
                sub { $host->execute_write( command( update => 'profiles', { id => 2 }, $E->eq( id => 3 ) ) ) } );
            is $bios->(), '3 7 ours', 'the key is unchanged';
            $accepted->( 'the key of an own row', $before, sub { $host->execute_write( $insert->(1) ) } );
            is $bios->(), '1 7 new 3 7 ours', 'the row is stored';
            $accepted->( 'a key that no row has', $before, sub { $host->execute_write( $insert->(50) ) } );
            unless ($family) {
                $accepted->( 'an upsert of an own row', $before, sub { $host->execute_write( $upsert->(3) ) } );
                is $bios->(), '3 7 new', 'the row is changed';
            }

            # Keys that count within a tenant: the association says so with its scope keys.
            my $paired = sub {
                my ( $source, $target ) = @_;
                return $engine->( domain( profiles( pair => { source_scope_key => $source, target_scope_key => $target } ) ), scope => { tenant => 7 } );
            };
            my $per_tenant = $paired->( 'tenant_id', 'tenant_id' );
            $accepted->( 'an insert, keyed per tenant', $before, sub { $per_tenant->execute_write( $insert->(2) ) } );
            is $bios->(), '2 7 new 3 7 ours', 'the row is stored beside the one of the other tenant';
            $accepted->( 'an upsert, keyed per tenant', $before, sub { $per_tenant->execute_write( $upsert->(2) ) } ) unless $family;
            $refused->( 'scope keys on another column', 'cardinality_mismatch', sub { $paired->( 'bio', 'status' )->execute_write( $insert->(2) ) } );

            my $silent = sub { $engine->( domain( profiles( shared => 1, pair => {@_} ) ), scope => { tenant => 7 } )->execute_write( $insert->(2) ) };
            $refused->( 'a relation that declares no tenant', 'invalid_domain', $silent );
            $accepted->( 'the same, its rows owned', $before, sub { $silent->( ownership => 'owned' ) } );
            my $any = sub { $engine->( domain( profiles() ) )->execute_write( command( insert => 'profiles', { id => $_[0], tenant_id => 7, bio => 'new' } ) ) };
            $refused->( 'an engine without a tenant', 'cardinality_mismatch', sub { $any->(2) } );
            $accepted->( 'the same, the key of an own row', $before, sub { $any->(1) } );
        };
        $db->do("DROP TABLE IF EXISTS $_") for @tables;
        $db->disconnect;
    };
}

done_testing;
