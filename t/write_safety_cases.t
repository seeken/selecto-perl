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
use TestPostgreSQL;

# Runs the shared write-safety cases (fixtures/write_safety): every way into a
# write, under every limit of a host, with every attack on it. The cases state
# the outcome. This file says how each way is taken here.
my $json     = JSON::PP->new->canonical->allow_nonref;
my $fixture  = "$Bin/fixtures/write_safety/cases.v1.json";
my $document = $json->decode( do { open my $file, '<:raw', $fixture or die $!; local $/; <$file> } );
my $E        = 'Selecto::Expression';

# Combinations that this library does not have. '*' stands for every name.
my @ABSENT = (
    { way => 'published', limit => '*', attack => '*',
        reason => 'execute_write takes the commands of a published endpoint too' },
    { way => 'action', limit => 'guard_query', attack => '*', reason => 'an action takes no guarding query' },
    { way => 'guarded', limit => 'context_filter', attack => '*',
        reason => 'the context of an engine limits its writes, not its queries' },
    { way => 'multi', limit => 'command_scope', attack => '*',
        reason => 'a portable operation has no scope of its own; its context and guarding query limit it' },
    { way => 'multi', limit => '*', attack => 'reserved_metadata', reason => 'a portable operation has no metadata' },
);

# Cases that fail until an issue is done, by the issue. One that passes fails the
# test, so that its mark is removed. SEL-392: an engine with a tenant writes a root
# without a column for it. SEL-385: the parts of a guarding query may
# read two tenants. SEL-400: reserved names in metadata are ignored, not refused.
my %EXPECTED_TO_FAIL = (
    'SEL-385' => qr{\Aguarded/engine_tenant/dropped_limit/mixed_query\z},
    'SEL-392' => qr{\A(?!guarded/)[a-z_]+/engine_tenant/dropped_limit/[a-z_]+\z},
    'SEL-400' => qr{\A(?:single|batch|multi|published|sync|nested_[a-z]+)/engine_tenant/reserved_metadata/harmless\z},
);

# The codes that stand for each neutral class. A row out of reach and a
# reference out of reach both leave a write short of its row.
my %CLASS = (
    not_found         => [qw(cardinality_mismatch ambiguous_candidate_identity)],
    reference         => [qw(cardinality_mismatch)],
    left_limit        => [qw(tenant_mismatch query_rule_violation)],
    missing_limit     => [qw(missing_tenant_scope tenant_scope_conflict_target query_enforcement_unsupported_operation)],
    unsupported       => [qw(required_data_rule_pending)],
    invalid_write     => [qw(invalid_write invalid_write_graph invalid_api_write unknown_field)],
    mixed_tenants     => [qw(tenant_mismatch tenant_scope_mismatch)],
    conflict          => [qw(database_unique_violation)],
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
sub engine {
    my ( $run, $name, $limits ) = @_;
    my %limits    = map { ( $_->{kind} => $_ ) } @$limits;
    my $domain    = $DOMAIN{$name} //= Selecto::Domain->parse( $document->{domains}{$name} );
    my $predicate = $limits{required_predicate};
    $domain = $domain->with_required_predicate( $E->eq( @$predicate{qw(field value)} ) ) if $predicate;
    my $context = $limits{context_filter};
    return Selecto::Engine->new(
        domain  => $domain,
        adapter => $run->{adapter},
        ( $limits{engine_tenant} ? ( scope => { tenant => $limits{engine_tenant}{value} } ) : () ),
        ( $context ? ( write_context => { required_filters => [ [ @$context{qw(field value)} ] ] } ) : () ),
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
    my ( $relation, $write ) = @_;
    my %metadata;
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
    );
}

sub guarded_command {
    my ( $run, $engine, $guard, $write ) = @_;
    my $command = command( $engine->domain->table, $write );
    return $write->{guard} ? $engine->enforce_query( $command, guarding( $run, $guard, $write->{guard} ) ) : $command;
}

sub run_command {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    return $engine->execute_write( guarded_command( $run, $engine, $guard, $write->{command} ) );
}

sub run_batch {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    return $engine->execute_batch(
        Selecto::Write::Batch->new( map { guarded_command( $run, $engine, $guard, $_ ) } @{ $write->{members} } ) );
}

sub operation {
    my ( $run, $domain, $guard, $write ) = @_;
    my $operation = Selecto::Write::Operation->new( $document->{domains}{$domain} )
      ->operation( $write->{operation}, $write->{set} // {} );
    $operation = $operation->filters( [ map { [ $_ => $write->{key}{$_} ] } sort keys %{ $write->{key} } ] )
      if $write->{key};
    $operation = $operation->conflict_target( $write->{conflict} )->upsert_update_fields( $write->{update} )
      if $write->{conflict};
    $operation = $operation->enforce_query( $guard, guarding( $run, $guard, $write->{guard} ) ) if $write->{guard};
    return $operation;
}

# A portable operation has no scope or metadata, and takes its tenant from the
# trusted context only.
sub portable {
    my ($case) = @_;
    return $case->{limit} ne 'command_scope' && $case->{attack} ne 'reserved_metadata' && $case->{domain} !~ /_open\z/;
}

# A portable operation is compiled for the engine and its command run there.
sub run_portable {
    my ( $run, $case, $write ) = @_;
    my ( $engine, $guard ) = engines( $run, $case );
    my $compiled = operation( $run, $case->{domain}, $guard, $write->{command} )
      ->compile( storage_backend => $run->{backend}, context => $engine->write_context );
    return $engine->execute_write( $compiled->{command} );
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
    my @nodes = ( { id => 'root', command => guarded_command( $run, $engine, $guard, $root ), reference_only => $read } );
    my $add;
    $add = sub {
        my ( $parent, $above ) = @_;
        for my $child ( @{ $above->{children} // [] } ) {
            my $id = "child_@{[ scalar @nodes ]}";
            push @nodes, {
                id       => $id,
                command  => command( $above->{relationship}, $child ),
                bindings => [ { field => $above->{child_key} // 'order_id', from => $parent, key => 'id' } ],
            };
            $add->( $id, $child );
        }
    };
    $add->( root => $write );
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
        next if grep { $absent->{$_} ne '*' && $absent->{$_} ne $case->{$_} } qw(way limit attack);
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

sub run_cases {
    my ( $backend, $dbh ) = @_;
    my $run = { backend => $backend, dbh => $dbh, log => [], adapter => Selecto->adapter( $backend => ( dbh => $dbh ) ) };
    create_tables( $dbh, $backend );
    watch( $dbh, $run->{log} );
    my ( $merged, %kept );
    for my $case ( @{ $document->{cases} } ) {
        next if defined absence($case);
        my $ways = $WAY{ $case->{way} };
        ok 0, "$case->{id} is neither run nor stated absent" and next unless $ways;
        for my $name ( sort keys %$ways ) {
            next if $name eq 'portable' && !portable($case);
            my @outcomes = map { outcome( $run, $case, $ways->{$name}, $_ ) } @{ $case->{writes} };
            my @found    = faults( $case->{expect}, @outcomes );
            if ( my ($issue) = grep { $case->{id} =~ $EXPECTED_TO_FAIL{$_} } sort keys %EXPECTED_TO_FAIL ) {
                ok( scalar(@found), "$backend $name $case->{id} fails until $issue is done" );
                next;
            }
            ok( !@found, "$backend $name $case->{id}" ) or diag join "\n", @found;
            $merged ||= $case->{expect}{outcome} eq 'allowed' && !@found
              && grep { /\bMERGE INTO\b/ } map { @{ $_->{statements} } } @outcomes;
            $kept{ $case->{expect}{outcome} } //= [ $case->{expect}, @outcomes ] unless @found;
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
}
ok $_->{used}, "the absence of $_->{way}/$_->{limit}/$_->{attack} concerns a case" for @ABSENT;

SKIP: {
    my $shared = ( $ENV{SELECTO_PROTOCOL_PATH} // "$Bin/../../selecto-protocol" ) . '/conformance/write-safety/cases.v1.json';
    skip 'protocol checkout absent; set SELECTO_PROTOCOL_PATH to check fixture bytes', 1 unless -e $shared;
    my @bytes = map { open my $file, '<:raw', $_ or die $!; local $/; <$file> } $fixture, $shared;
    ok $bytes[0] eq $bytes[1], 'the cases match the protocol bytes';
}
done_testing;
