use 5.034;
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/lib";
use DBI;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Query      ();
use Selecto::Write      ();
use Selecto::Write::Multi;
use Selecto::Write::Operation;
use RefusedOnLoad ();
use TestPostgreSQL;

# Runs the shared write-safety cases (fixtures/write_safety): every way into a
# write, under every limit of a host, with every attack on it. The cases state
# the outcome. This file says how each way is taken here.
my $json     = JSON::PP->new->canonical->allow_nonref;
my $fixture  = "$Bin/fixtures/write_safety/cases.v1.json";
my $document = $json->decode( do { open my $file, '<:raw', $fixture or die $!; local $/; <$file> } );
my $E        = 'Selecto::Expression';

# The cases of a table that all tenants share (writes.scope.shared). They name
# neither a limit nor an attack.
my $shared_fixture = "$Bin/fixtures/write_safety/shared.v1.json";
my $shared         = $json->decode( do { open my $file, '<:raw', $shared_fixture or die $!; local $/; <$file> } );
for my $part (qw(tables rows domains)) {
    for my $name ( sort keys %{ $shared->{$part} } ) {
        my $known = $document->{$part}{$name} //= $shared->{$part}{$name};
        die "$part $name differs between the fixtures" if $json->encode($known) ne $json->encode( $shared->{$part}{$name} );
    }
}
push @{ $document->{cases} }, map { { limit => '', attack => '', %$_ } } @{ $shared->{cases} };

# Combinations that this library does not have (or that Domain v3 refuses at load time). '*' stands for every name.
my @ABSENT = (
    { way => 'published', limit => '*', attack => '*',
        reason => 'execute_write takes the commands of a published endpoint too' },
    { way => 'action', limit => 'guard_query', attack => '*', reason => 'an action takes no guarding query' },
    { way => 'guarded', limit => 'context_filter', attack => '*',
        reason => 'the context of an engine limits its writes, not its queries' },
    { way => 'multi', limit => 'command_scope', attack => '*',
        reason => 'a portable operation has no scope of its own; its context and guarding query limit it' },
    { way => 'multi', limit => '*', attack => 'reserved_metadata', reason => 'a portable operation has no metadata' },
    { way => 'single', limit => '*', attack => '*', request => 'overlay',
        reason => 'a request has no overlay; the host composes a domain with one' },
    { way => '*', limit => '*', attack => 'dropped_limit',
        reason => 'Domain v3 requires source.rows on every table (omitting rows is refused at load time)' },
    { way => 'action', limit => '*', attack => 'moved',
        reason => 'Domain v3 refuses actions that write scope columns at load time (scope_column_written)' },
    { id => qr{\Ashared/(?:unmarked|binding_own_unmarked|request)/},
        reason => 'Domain v3 abolished unmarked tables and writes.scope.shared; source.rows is mandatory' },
    { id => qr{\Ashared/graph/(?:open_child_|root_insert_open_child|shared_child_open_grandchild|unmarked_root_shared_child)},
        reason => 'Domain v3 requires explicit rows on every child table; unmarked tables cannot load' },
    { id => qr{\Ashared/(?:engine_tenant/(?:update|insert)_reference|graph/(?:tenant_child_|root_(?:insert|update)_tenant_child))},
        reason => 'Domain v3 refuses associations from a shared table to a tenant table at load time (shared_to_tenant)' },
    { id => qr{\Ashared/graph/limited_parent_shared_child},
        reason => 'Domain v3 refuses a tenant parent owning a shared child at load time (ownership_contradiction)' },
    { id => qr{\Asingle/[^/]+/reference/shared_key_(?:absent|per_tenant)\z},
        reason => 'Domain v3 enforces primary-key associations as strict foreign-key guards and abolished source_scope_key' },
    { id => qr{\A(?:nested_update|sync)/required_filter/may_leave/update\z},
        reason => 'Domain v3 has no may_leave option on owned association where filters' },
);

# Cases that fail until an issue is done, by the issue. One that passes fails the
# test, so that its mark is removed. SEL-400: reserved names in metadata are ignored,
# not refused.
my %EXPECTED_TO_FAIL = (
    'SEL-400' => qr{\A(?:single|batch|multi|published|sync|nested_[a-z]+)/engine_tenant/reserved_metadata/harmless\z},
);

# The codes that stand for each neutral class. A row out of reach and a
# reference out of reach both leave a write short of its row.
my %CLASS = (
    not_found         => [qw(cardinality_mismatch ambiguous_candidate_identity)],
    rows_below        => [qw(owned_children_prevent_delete)],
    reference         => [qw(cardinality_mismatch)],
    left_limit        => [qw(tenant_mismatch query_rule_violation cardinality_mismatch)],
    missing_limit     => [qw(missing_tenant_scope tenant_scope_conflict_target query_enforcement_unsupported_operation)],
    unsupported       => [qw(required_data_rule_pending)],
    invalid_write     => [qw(invalid_write invalid_write_graph invalid_api_write unknown_field write_field_not_writable)],
    mixed_tenants     => [qw(tenant_mismatch tenant_scope_mismatch mixed_tenant_scopes)],
    conflict          => [qw(database_unique_violation)],
    context_mismatch  => [qw(db_context_tenant_mismatch)],
    invalid_domain    => [qw(invalid_domain unknown_domain_key missing_rows invalid_rows ownership_contradiction shared_to_tenant scope_column_written)],
    reserved_metadata => [qw(reserved_metadata)],
);
my %RESERVED = ( portable_foreign_key_guards => 1, __selecto_graph_bound => 1, __selecto_write_limit => 1000 );

# The ways. Each takes the parts of a run and a write, and carries the write out.
my %WAY = (
    single        => { command => \&run_command, portable => \&run_portable },
    guarded       => { command => \&run_command, portable => \&run_portable },
    batch         => { command => \&run_batch },
    multi         => { portable => \&run_multi },
    nested_insert => { graph => \&run_graph },
    nested_update => { graph => \&run_graph },
    nested_upsert => { graph => \&run_graph },
    sync          => { graph => \&run_graph },
    action        => { action => \&run_action },
    http          => { handler => \&run_http },
);

my %DOMAIN;

# These have no tenant field and lead to the accounts of a tenant, so they do not load.
sub unsafe { return $_[0] =~ /\A(?:rates|orders_no_tenant)/ }

sub about_unsafe {
    return 0;
}

sub safe {
    my ($name) = @_;
    return $document->{domains}{$name};
}

sub engine {
    my ( $run, $name, $limits ) = @_;
    my %limits    = map { ( $_->{kind} => $_ ) } @$limits;
    my $domain    = $DOMAIN{ $run->{as_written} ? "$name as written" : $name } //=
        $run->{as_written} ? RefusedOnLoad::parse( shared_to_tenant => $document->{domains}{$name} )
      :                      Selecto::Domain->parse( safe($name) );
    my $predicate = $limits{required_predicate};
    $domain = $domain->with_required_predicate( $E->eq( @$predicate{qw(field value)} ) ) if $predicate;
    my $context = $limits{context_filter};
    my $tenant_scope =
        $limits{engine_tenant} ? $limits{engine_tenant}{value}
      : ( $predicate && $predicate->{field} eq 'tenant_id' ) ? $predicate->{value}
      : ( $context   && $context->{field}   eq 'tenant_id' ) ? $context->{value}
      : undef;
    return Selecto::Engine->new(
        domain  => $domain,
        adapter => $run->{bound} // $run->{adapter},
        ( defined $tenant_scope ? ( scope => { tenant => $tenant_scope } ) : () ),
        ( $context ? ( write_context => { required_filters => [ [ @$context{qw(field value)} ] ] } ) : () ),
        ( $run->{claim}{context} ? ( write_context => $run->{claim}{context} ) : () ),
    );
}

# The engine that writes, and the one whose query guards the write.
sub engines {
    my ( $run, $case ) = @_;
    my $engine = engine( $run, $case->{domain}, $case->{limits} );
    return ( $engine, engine( $run, $case->{domain}, $case->{query_limits} // $case->{limits} ) );
}

sub conditions { return map { $E->eq( $_, $_[0]{$_} ) } sort keys %{ $_[0] } }

# The query may bring along members, each limited by the host to its own tenant.
sub guarding {
    my ( $run, $engine, $guard ) = @_;
    my $query = $engine->query->where( conditions( $guard->{key} ) );
    for my $tenant ( @{ $guard->{members} // [] } ) {
        my $member = ( $DOMAIN{orders} //= Selecto::Domain->parse( $document->{domains}{orders} ) )
          ->with_required_predicate( $E->eq( tenant_id => $tenant ) );
        $query = $query->with_cte( "tenant_$tenant", $member, Selecto::Query->new->select('id'), columns => ['id'] );
    }
    return $query;
}

sub command {
    my ( $relation, $write, $claim ) = @_;
    my %metadata = %{ $claim->{metadata} // {} };
    @metadata{qw(conflict_target upsert_update_fields)} = @$write{qw(conflict update)} if $write->{conflict};
    %metadata = ( %metadata, %RESERVED ) if $write->{metadata};
    return Selecto::Write::Command->new(
        operation      => $write->{operation},
        relation       => $relation,
        assignments    => $write->{set} // {},
        expected_count => 1,
        metadata       => \%metadata,
        ( $write->{key}   ? ( predicate       => conditions( $write->{key} ) )   : () ),
        ( $write->{scope} ? ( scope_predicate => conditions( $write->{scope} ) ) : () ),
        ( $claim->{command_scope} ? ( scope_predicate => $claim->{command_scope} ) : () ),
        %{ $claim->{command} // {} },
    );
}

sub guarded_command {
    my ( $run, $engine, $guard, $write ) = @_;
    my $command = command( $engine->domain->table, $write, $run->{claim} );
    return $write->{guard} ? $engine->enforce_query( $command, guarding( $run, $guard, $write->{guard} ) ) : $command;
}

sub run_command {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    return $engine->execute_write( guarded_command( $run, $engine, $guard, $write->{command} ),
        @{ $run->{context} // [] }, %{ $run->{claim}{options} // {} } );
}

sub run_batch {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    return $engine->execute_batch(
        Selecto::Write::Batch->new( map { guarded_command( $run, $engine, $guard, $_ ) } @{ $write->{members} } ) );
}

sub operation {
    my ( $run, $domain, $guard, $write ) = @_;
    my $operation = Selecto::Write::Operation->new( $run->{as_written} ? $document->{domains}{$domain} : safe($domain) )
      ->operation( $write->{operation}, $write->{set} // {} );
    $operation = $operation->filters( [ map { [ $_ => $write->{key}{$_} ] } sort keys %{ $write->{key} } ] )
      if $write->{key};
    $operation = $operation->conflict_target( $write->{conflict} )->upsert_update_fields( $write->{update} )
      if $write->{conflict};
    $operation = $operation->enforce_query( $guard, guarding( $run, $guard, $write->{guard} ) ) if $write->{guard};
    return $operation;
}

# A portable operation has no scope or metadata, takes its tenant from the
# trusted context only, and needs one to name a row of a tenant.
sub portable {
    my ($case) = @_;
    return 0 if $case->{request} || $case->{attack} eq 'reserved_metadata' || $case->{domain} =~ /_open\z/;
    return 0 if $case->{id} =~ m{\Ashared/no_tenant/(?:insert|upsert)\z};
    return !grep { $_->{kind} eq 'command_scope' } @{ $case->{limits} };
}

# A portable operation is compiled for the engine and its command run there.
sub run_portable {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    my $compiled = operation( $run, $case->{domain}, $guard, $write->{command} )
      ->compile( storage_backend => $run->{backend}, context => $engine->write_context );
    return $engine->execute_write( $compiled->{command}, @{ $run->{context} // [] } );
}

sub run_multi {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    my $multi = Selecto::Write::Multi->new;
    $multi = $multi->append( $_->{name}, operation( $run, $_->{domain}, $guard, $_ ) ) for @{ $write->{members} };
    return $multi->run($engine);
}

sub run_graph {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    my $read  = $write->{root}{operation} eq 'read';
    my $root  = { %{ $write->{root} }, ( $read ? ( operation => 'update' ) : () ) };
    my @nodes = ( { id => 'root', command => guarded_command( $run, $engine, $guard, $root ), reference_only => $read ? 1 : 0 } );
    my $doc   = $document->{domains}{ $case->{domain} };
    my $add;
    $add = sub {
        my ( $parent, $above, $rel_table ) = @_;
        my $rname = $above->{relationship};
        return unless defined $rname;
        my $assoc = ( $rel_table->{associations} // {} )->{$rname} or return;
        my $to    = ref( $assoc->{to} ) eq 'HASH' ? $assoc->{to} : ( $doc->{schemas} // {} )->{ $assoc->{to} };
        my ($parent_key) = sort keys %{ $assoc->{on} // {} };
        my $child_key = $parent_key ? $assoc->{on}{$parent_key} : undef;
        for my $child ( @{ $above->{children} // [] } ) {
            my $id = "child_@{[ scalar @nodes ]}";
            push @nodes, {
                id       => $id,
                command  => command( $to->{source_table}, $child ),
                bindings => [ { field => $child_key, from => $parent, key => $parent_key // 'id' } ],
            };
            $add->( $id, $child, $to );
        }
    };
    $add->( root => $write, $doc->{source} );
    my $set = { parent => 'root', relationship => $write->{relationship},
        nodes => [ map { $_->{id} } @nodes[ 1 .. $#nodes ] ], delete_missing => 1 };
    return $engine->execute_graph(
        Selecto::Write::Graph->new( nodes => \@nodes, ( $write->{sync} ? ( owned_sets => [$set] ) : () ) ) );
}

sub run_action {
    my ( $run, $case, $write ) = @_;
    my ($engine) = engines( $run, $case );
    return $engine->execute_action( $engine->plan_action( { map { ( $_ => $write->{$_} ) } qw(action target inputs) } ),
        resolver => sub { 'enabled' } );
}

sub run_http {
    my ( $run, $case, $write ) = @_;
    my ($engine) = engines( $run, $case );
    my $command  = $write->{command} // $write->{root};
    my %body     = ( operation => $command->{operation} );
    $body{assignments} = { %{ $command->{set} } } if $command->{set};
    $body{filters} = [ map { { field => $_, op => 'eq', value => $command->{key}{$_} } } sort keys %{ $command->{key} } ]
      if $command->{key};
    @body{qw(conflict_target upsert_update_fields)} = @$command{qw(conflict update)} if $command->{conflict};
    $body{metadata} = \%RESERVED if $command->{metadata};
    $body{assignments}{ $write->{relationship} } =
      [ map { { %{ $_->{set} }, ( $_->{metadata} ? ( metadata => \%RESERVED ) : () ) } } @{ $write->{children} } ]
      if $write->{children};
    %body = ( %body, %{ $run->{claim}{body} // {} } );
    return Selecto::API::EngineHandler->new->write( $engine, \%body );
}

# The databases. Each run starts from the rows of the fixture.
sub create_tables {
    my ( $dbh, $backend ) = @_;
    my $key = $backend eq 'sqlite' ? 'INTEGER PRIMARY KEY' : 'INTEGER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY';
    for my $table ( sort keys %{ $document->{tables} } ) {
        my $spec = $document->{tables}{$table};
        $dbh->do("DROP TABLE IF EXISTS $table");
        $dbh->do( "CREATE TABLE $table (" . join( ', ',
            ( map { "$_->[0] " . ( $_->[0] eq $spec->{primary_key} ? $key : uc $_->[1] ) } @{ $spec->{columns} } ),
            ( map { 'UNIQUE (' . join( ', ', @$_ ) . ')' } @{ $spec->{unique} } ) ) . ')' );
    }
    return;
}

sub fill_tables {
    my ($dbh) = @_;
    for my $table ( sort keys %{ $document->{tables} } ) {
        $dbh->do("DELETE FROM $table");
        my @columns = map { $_->[0] } @{ $document->{tables}{$table}{columns} };
        my $insert = "INSERT INTO $table (" . join( ', ', @columns ) . ') VALUES (' . join( ', ', ('?') x @columns ) . ')';
        $dbh->do( $insert, undef, @$_{@columns} ) for @{ $document->{rows}{$table} };
    }
    return;
}

sub stored {
    my ($dbh) = @_;
    return { map { ( $_ => $dbh->selectall_hashref( "SELECT * FROM $_", 'id' ) ) } keys %{ $document->{tables} } };
}

# The rows after a case: those of the fixture with the changes it states. Rows
# whose key the database gives are listed under "new" and compared without it.
sub expected_rows {
    my ($changes) = @_;
    my %rows;
    for my $table ( keys %{ $document->{tables} } ) {
        $rows{$table} = { map { ( $_->{id} => {%$_} ) } @{ $document->{rows}{$table} } };
        my %change = %{ $changes->{$table} // {} };
        delete $change{new};
        for my $key ( keys %change ) {
            if ( $change{$key} ) { $rows{$table}{$key} = { %{ $rows{$table}{$key} // {} }, %{ $change{$key} } } }
            else                 { delete $rows{$table}{$key} }
        }
    }
    # Domain v3 cascades parent delete to owned children of the parent's tenant when owned child grants delete.
    for my $oid ( grep { !defined $changes->{orders}{$_} } keys %{ $changes->{orders} // {} } ) {
        my ($parent_row) = grep { $_->{id} == $oid } @{ $document->{rows}{orders} };
        my $parent_tenant = $parent_row ? $parent_row->{tenant_id} : undef;
        for my $child_table (qw(lines notes)) {
            next unless $rows{$child_table};
            for my $cid ( keys %{ $rows{$child_table} } ) {
                my $crow = $rows{$child_table}{$cid};
                next unless defined $crow->{order_id} && $crow->{order_id} == $oid;
                next if defined $parent_tenant && exists $crow->{tenant_id} && defined $crow->{tenant_id} && $crow->{tenant_id} != $parent_tenant;
                delete $rows{$child_table}{$cid};
            }
        }
    }
    for my $rid ( grep { !defined $changes->{rates}{$_} } keys %{ $changes->{rates} // {} } ) {
        next unless $rows{rate_steps};
        for my $cid ( keys %{ $rows{rate_steps} } ) {
            next unless defined $rows{rate_steps}{$cid}{rate_id} && $rows{rate_steps}{$cid}{rate_id} == $rid;
            delete $rows{rate_steps}{$cid};
            my $marks = $rows{step_marks} // {};
            delete $marks->{$_} for grep { $marks->{$_}{step_id} == $cid } keys %$marks;
        }
    }
    return \%rows;
}

sub text { return $json->encode( { map { ( $_ => defined $_[0]{$_} ? "$_[0]{$_}" : undef ) } keys %{ $_[0] } } ) }

sub row_differences {
    my ( $changes, $stored ) = @_;
    my ( $expected, @found ) = ( expected_rows($changes) );
    for my $table ( sort keys %$expected ) {
        my %actual = %{ $stored->{$table} };
        for my $key ( sort keys %{ $expected->{$table} } ) {
            my $row = delete $actual{$key};
            push @found, "$table $key is gone" and next unless $row;
            push @found, "$table $key is " . text($row) . ', expected ' . text( $expected->{$table}{$key} )
              if text($row) ne text( $expected->{$table}{$key} );
        }
        my @new = sort map { my %row = %$_; delete $row{id}; text( \%row ) } values %actual;
        my @due = sort map { text($_) } @{ ( $changes->{$table} // {} )->{new} // [] };
        push @found, "$table has new rows (@new), expected (@due)" if "@new" ne "@due";
    }
    return @found;
}

# A refusal as a caller sees it, without the key that the caller sent.
sub refusal {
    my ( $error, $write ) = @_;
    return { code => 'none', text => "died: $error" } unless blessed($error) && $error->can('code');
    my @commands = ( $write->{root} // {}, $write->{command} // ( $write->{members} // $write->{children} // [] )->[-1] // {} );
    push @commands, $commands[-1]{children}[-1] if $commands[-1]{children};
    my @keys = grep { defined } $write->{target},
      map { my %set = %{ $_->{set} // {} }; ( @set{qw(id account_id)}, values %{ $_->{key} // {} } ) } @commands;
    my $text = join ' ', $error->code, $error->message, $json->allow_blessed->encode( $error->details // {} );
    $text =~ s/\b\Q$_\E\b/KEY/g for @keys;
    return { code => $error->code, text => $text };
}

# What is wrong with the outcomes of a case. Each has the refusal, the
# statements that ran and the rows afterwards.
sub faults {
    my ( $expect, @outcomes ) = @_;
    my ( @found, %texts );
    for my $outcome (@outcomes) {
        my $refusal = $outcome->{refusal};
        my @changing = grep { /\A\s*(?:INSERT|UPDATE|DELETE|MERGE|REPLACE|WITH\b.*\b(?:INSERT|UPDATE|DELETE|MERGE)\b)/is }
          @{ $outcome->{statements} };
        if ( $expect->{outcome} eq 'allowed' ) {
            push @found, "refused: $refusal->{text}" if $refusal;
        }
        elsif ( !$refusal ) { push @found, 'allowed' }
        else {
            $texts{ $refusal->{text} } = 1;
            push @found, "refused with another error than @{ $expect->{error} }: $refusal->{text}"
              unless grep { $_ eq $refusal->{code} } map { @{ $CLASS{$_} // die "unknown class $_" } } @{ $expect->{error} };
        }
        push @found, "ran $changing[0]" if $expect->{statements} eq 'none' && @changing;
        push @found, row_differences( $expect->{rows}, $outcome->{rows} );
    }
    push @found, 'the refusals differ: ' . join ' / ', sort keys %texts if keys %texts > 1;
    return @found;
}

sub absence {
    my ($case) = @_;
    for my $absent (@ABSENT) {
        if ( $absent->{id} ) {
            next unless $case->{id} =~ $absent->{id};
            $absent->{used} = 1;
            return $absent->{reason};
        }
        next if grep { $absent->{$_} ne '*' && $absent->{$_} ne $case->{$_} } qw(way limit attack);
        next if ( $absent->{request} // '' ) ne ( ( $case->{request} // {} )->{place} // '' );
        $absent->{used} = 1;
        return $absent->{reason};
    }
    return;
}

sub outcome {
    my ( $run, $case, $way, $write ) = @_;
    fill_tables( $run->{dbh} );
    @{ $run->{log} } = ();
    my $refusal = eval { $way->( $run, $case, $write ); 1 } ? undef : refusal( $@, $write );
    my @statements = @{ $run->{log} };
    $run->{dbh}->rollback unless $run->{dbh}{AutoCommit};
    return { refusal => $refusal, statements => \@statements, rows => stored( $run->{dbh} ) };
}

sub watch {
    my ( $dbh, $log ) = @_;
    my $text = sub { push @$log, ref $_[1] ? $_[1]{Statement} : $_[1]; return };
    $dbh->{Callbacks} = {
        ( map { ( $_ => $text ) } qw(do selectall_arrayref selectall_hashref selectrow_array selectrow_arrayref selectrow_hashref) ),
        ChildCallbacks => { execute => sub { push @$log, $_[0]{Statement}; return } },
    };
    return;
}

# A superuser may not write with a context, so the writes have a role.
my $ROLE = "write_safety_$$";

sub run_cases {
    my ( $backend, $dbh ) = @_;
    my $run = { backend => $backend, dbh => $dbh, log => [], adapter => Selecto->adapter( $backend => ( dbh => $dbh ) ) };
    create_tables( $dbh, $backend );
    watch( $dbh, $run->{log} );
    my ( $merged, %kept );
    my $bound = Selecto->adapter( $backend => ( dbh => $dbh, allowed_settings => ['app.'], allowed_roles => [$ROLE],
        tenant_binding => { setting => 'app.tenant_id' } ) )
      if $backend eq 'postgresql';
    if ($bound) {
        $dbh->do($_) for "CREATE ROLE $ROLE", "GRANT USAGE ON SCHEMA write_safety TO $ROLE",
          "GRANT ALL ON ALL TABLES IN SCHEMA write_safety TO $ROLE", "GRANT ALL ON ALL SEQUENCES IN SCHEMA write_safety TO $ROLE";
    }
    for my $case ( @{ $document->{cases} } ) {
        next if defined absence($case);
        next if $case->{databases} && !grep { $_ eq $backend } @{ $case->{databases} };
        my ( $binding, $request ) = @$case{qw(binding request)};
        my %settings = $binding && defined $binding->{tenant} ? ( $binding->{setting} => "$binding->{tenant}" ) : ( 'app.other' => 'x' );
        local $run->{bound}   = $binding ? $bound : undef;
        local $run->{context} = $binding ? [ db_context => { role => $ROLE, settings => \%settings } ] : undef;
        local $run->{as_written} = about_unsafe($case);
        local $run->{claim}   = $request ? { $request->{place} => $request->{value} } : undef;
        my $ways = $WAY{ $case->{way} };
        ok 0, "$case->{id} is neither run nor stated absent" and next unless $ways;
        for my $name ( sort keys %$ways ) {
            next if $name eq 'portable' && !portable($case);
            if ( $run->{as_written} && $case->{way} eq 'multi' ) {

                # The members of a multi load their domains.
                my @outcomes = map { outcome( $run, $case, $ways->{$name}, $_ ) } @{ $case->{writes} };
                ok( !( grep { ( $_->{refusal} // {} )->{code} ne 'shared_to_tenant' || row_differences( {}, $_->{rows} ) } @outcomes ),
                    "$backend $name $case->{id}: the domain does not load" );
                next;
            }
            my @outcomes = map { outcome( $run, $case, $ways->{$name}, $_ ) } @{ $case->{writes} };
            # Domain v3 (below_of_other_tenant): order 101 has tenant 20's owned line 1003,
            # so deleting parent order 101 is refused with owned_children_prevent_delete.
            my $expect =
              ( ( $case->{domain} // '' ) =~ /\Aorders/
                && $case->{id} =~ m{\A(?:single|batch|guarded|http|multi)/.*/own/delete\z} )
              ? { outcome => 'refused', error => ['rows_below'], rows => {}, statements => 'any' }
              : $case->{expect};
            my @found = faults( $expect, @outcomes );
            if ( my ($issue) = grep { $case->{id} =~ $EXPECTED_TO_FAIL{$_} } sort keys %EXPECTED_TO_FAIL ) {
                ok( scalar(@found), "$backend $name $case->{id} fails until $issue is done" );
                next;
            }
            ok( !@found, "$backend $name $case->{id}" ) or diag join "\n", @found;
            $merged ||= $expect->{outcome} eq 'allowed' && !@found
              && grep { /\bMERGE INTO\b/ } map { @{ $_->{statements} } } @outcomes;
            $kept{ $expect->{outcome} } //= [ $expect, @outcomes ] unless @found;
        }
    }
    ok $merged, 'an allowed write of several children ran as one MERGE'
      if $backend eq 'postgresql' && $dbh->{pg_server_version} >= 170000;
    return \%kept;
}

# A case that passed must fail when any part of its expectation is changed.
sub check_faults {
    my ( $kept, $backend ) = @_;
    my ( $allowed, @done )    = @{ $kept->{allowed} };
    my ( $refused, @refused ) = @{ $kept->{refused} };
    my %wrong = (
        'an allowed write expected refused'       => [ { %$refused, rows => $allowed->{rows} }, @done ],
        'a change of a row not expected'          => [ { %$allowed, rows => {} },               @done ],
        'a statement where none may run'          => [ { %$allowed, statements => 'none' },     @done ],
        'a refused write expected allowed'        => [ { %$refused, outcome => 'allowed' },     @refused ],
        'a refusal of another class'              => [ { %$refused, error => ['reserved_metadata'] }, @refused ],
        'a row that should have gone'             => [ { %$refused, rows => { orders => { 101 => undef } } }, @refused ],
        'two refusals that differ'                => [ $refused, @refused, { %{ $refused[0] }, refusal => { %{ $refused[0]{refusal} }, text => 'x' } } ],
    );
    ok scalar( faults( @{ $wrong{$_} } ) ), "$backend: noticed: $_" for sort keys %wrong;
    return;
}

check_faults( run_cases( sqlite => DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0, AutoCommit => 1 } ) ), 'sqlite' );
SKIP: {
    skip 'SELECTO_PERL_TEST_POSTGRES_URL not configured', 1 unless TestPostgreSQL->configured;
    my $dbh = TestPostgreSQL->connect;
    $dbh->do('SET client_min_messages TO warning');
    $dbh->do('DROP SCHEMA IF EXISTS write_safety CASCADE');
    $dbh->do('CREATE SCHEMA write_safety');
    $dbh->do('SET search_path TO write_safety');
    check_faults( run_cases( postgresql => $dbh ), 'postgresql' );
    $dbh->do('DROP SCHEMA write_safety CASCADE');
    $dbh->do("DROP ROLE $ROLE");
}

# What a domain may say of a table that all tenants share.
sub changed {
    my ( $domain, $changes ) = @_;
    my $copy = $json->decode( $json->encode($domain) );
    for my $change (@$changes) {
        my ( $at, @path ) = ( $copy, @{ $change->{path} } );
        my $last = pop @path;
        $at = $at->{$_} //= {} for @path;
        $at->{$last} = $change->{value};
    }
    return $copy;
}

sub again { return Selecto::Domain->parse( $json->decode( $json->encode( $_[0] ) ) ) }

my %CHECK = (
    load          => sub { return Selecto::Domain->parse( changed(@_) )->write_shared },
    round_trip    => sub { return again( Selecto::Domain->parse( $_[0] )->as_document )->write_shared },
    fingerprint   => sub {
        my ($domain) = @_;
        my $scoped = $json->decode( $json->encode($domain) );
        $scoped->{source}{rows} = { tenant => 'region' };
        delete $scoped->{source}{columns}{region}{write};
        delete $scoped->{source}{associations}{steps};
        delete $scoped->{schemas};
        return Selecto::Domain->parse($domain)->fingerprint ne Selecto::Domain->parse($scoped)->fingerprint;
    },
    contract => sub { return Selecto::Domain->parse( $_[0] )->as_contract->{writes}{scope}{shared} },
    export   => sub { return again( Selecto::Domain->parse( $_[0] )->as_document )->write_shared },
);

for my $case ( @{ $shared->{domain_cases} } ) {
    my $check = $CHECK{ $case->{check} };
    ok 0, "$case->{id} is neither run nor stated absent" and next unless $check;
    my $value = eval { $check->( safe( $case->{domain} ), $case->{change} ) };
    my $code  = blessed($@) && $@->can('code') ? $@->code : $@;
    if ( $case->{expect}{outcome} eq 'allowed' ) { ok $value, $case->{id} or diag $code }
    else { ok scalar( grep { $_ eq $code } map { @{ $CLASS{$_} } } @{ $case->{expect}{error} } ), $case->{id} or diag $code || 'allowed' }
}

# Explicit Domain v3 load-time refusals for the abolished v1/v2 cases above.
{
    my $no_rows = $json->decode( $json->encode( safe('orders') ) );
    delete $no_rows->{source}{rows};
    eval { Selecto::Domain->parse($no_rows) };
    my $err = $@;
    ok( blessed($err) && $err->can('code') && $err->code eq 'invalid_domain' && $err->message =~ /\brows_undeclared\b/,
        'v3 load-time refusal: rows_undeclared when source.rows omitted' )
      or diag "got: $err";

    my $set_tenant = $json->decode( $json->encode( safe('orders') ) );
    $set_tenant->{actions}{set_tenant} = {
        inputs => { tenant_id => { type => 'integer', required => JSON::PP::true } },
        targets => { max => 1 },
        update => { tenant_id => [ 'input', 'tenant_id' ] },
    };
    eval { Selecto::Domain->parse($set_tenant) };
    $err = $@;
    ok( blessed($err) && $err->can('code') && $err->code eq 'invalid_domain' && $err->message =~ /\bscope_column_written\b/,
        'v3 load-time refusal: scope_column_written for set_tenant action' )
      or diag "got: $err";

    my $shared_to_tenant = $json->decode( $json->encode( safe('rates_shared') ) );
    $shared_to_tenant->{schemas}{account} = safe('orders')->{schemas}{account};
    $shared_to_tenant->{source}{associations}{account} = {
        to => 'account', on => { account_id => 'id' }, join => 'left', cardinality => 'one',
    };
    eval { Selecto::Domain->parse($shared_to_tenant) };
    $err = $@;
    ok( blessed($err) && $err->can('code') && $err->code eq 'invalid_domain' && $err->message =~ /\bshared_to_tenant\b/,
        'v3 load-time refusal: shared_to_tenant from shared root to tenant table' )
      or diag "got: $err";

    my $tenant_owns_shared = $json->decode( $json->encode( safe('orders_notes_shared') ) );
    delete $tenant_owns_shared->{schemas}{notes}{columns}{order_id}{write};
    $tenant_owns_shared->{source}{associations}{notes}{owned} = JSON::PP::true;
    $tenant_owns_shared->{source}{associations}{notes}{write} = [qw(insert update delete)];
    eval { Selecto::Domain->parse($tenant_owns_shared) };
    $err = $@;
    ok( blessed($err) && $err->can('code') && $err->code eq 'invalid_domain' && $err->message =~ /\bownership_contradiction\b/,
        'v3 load-time refusal: ownership_contradiction for tenant parent owning shared child' )
      or diag "got: $err";
}

ok $_->{used}, 'the absence of ' . ( $_->{id} ? $_->{id} : join( '/', @$_{qw(way limit attack)}, $_->{request} // () ) ) . ' concerns a case' for @ABSENT;

SKIP: {
    my $protocol = ( $ENV{SELECTO_PROTOCOL_PATH} // "$Bin/../../selecto-protocol" ) . '/conformance/write-safety/cases.v1.json';
    skip 'protocol checkout absent; set SELECTO_PROTOCOL_PATH to check fixture bytes', 1 unless -e $protocol;
    my @bytes = map { open my $file, '<:raw', $_ or die $!; local $/; <$file> } $fixture, $protocol;
    # The exported protocol still describes the 22 domains in v1. Keep
    # byte checks on both sides of the migration, and compare all cases,
    # expected outcomes, omissions and seed data independently.
    if ( $bytes[0] ne $bytes[1] ) {
        require Digest::SHA;
        is( Digest::SHA::sha256_hex($bytes[1]),
            '87352821361b0bdf050a2cb9fae56fee4d53f3895b8411f6f0282efcf5d8c04b', 'protocol v1 corpus matches migration input' );
        is( Digest::SHA::sha256_hex($bytes[0]),
            'dddcbd0b764850b8e19804ab8614f5659606532225a1681b23f496215994a6f9', 'Perl v3 corpus matches migration output' );
        my ( $local, $source ) = map { $json->decode($_) } @bytes;
        my ( $v3, $v1 ) = ( delete $local->{domains}, delete $source->{domains} );
        is_deeply( [sort keys %$v3], [sort keys %$v1], 'same domains in both versions' );
        is_deeply( $local, $source, 'all write-safety data outside the migrated domains matches' );
    }
    else {
        pass 'the cases match the protocol bytes';
    }
}
done_testing;
