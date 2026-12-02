use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use DBI      ();
use Selecto;
use Selecto::API;
use Selecto::API::EngineHandler;
use Selecto::Domain;
use Selecto::Domain::Projection;
use Selecto::Domain::WriteContract;
use Selecto::Engine;
use Selecto::SQLite;
use Selecto::Write;
use Selecto::Write::Operation;
use Selecto::Write::NestedGraph;

sub caught {
    my ($code) = @_;
    eval { $code->(); 1 };
    return $@;
}

sub item_domain_spec {
    return {
        name   => 'box_items',
        source => {
            source_table => 'box_items',
            primary_key  => 'id',
            fields       => [qw(id box_id sku)],
            columns      => {
                id     => { type => 'integer' },
                box_id => { type => 'integer' },
                sku    => { type => 'string' },
            },
        },
        writes => {
            operations => {
                insert => { enabled => JSON::PP::true, returning => [qw(id box_id sku)] },
                update => { enabled => JSON::PP::true, returning => [qw(id box_id sku)] },
                delete => { enabled => JSON::PP::true, returning => [qw(id)] },
            },
            fields => {
                id     => { insertable => JSON::PP::true },
                box_id => { insertable => JSON::PP::true },
                sku    => { insertable => JSON::PP::true, updatable => JSON::PP::true },
            },
        },
    };
}

sub boxes_domain_spec {
    my (%opts) = @_;
    my $native = $opts{native} ? 1 : 0;
    my $label_rules = $opts{input_nonblank}
      ? [
          { id => 'label.input_nonblank', nonblank => JSON::PP::true, stage => 'input', message => 'Box label cannot be blank.' },
          { nonblank => JSON::PP::true, message => 'Box label cannot be blank.' },
        ]
      : [
          { nonblank => JSON::PP::true, message => 'Box label cannot be blank.' },
        ];
    if ( $opts{extra_rules} ) {
        push @$label_rules, @{ $opts{extra_rules} };
    }
    my $rel_spec = $native
      ? {
          writable        => JSON::PP::true,
          cardinality     => 'many',
          ownership       => 'composition',
          parent_key      => 'id',
          child_key       => 'box_id',
          identity_fields => ['id'],
          allowed_ops     => [qw(insert update delete)],
          strategy        => 'sync',
          delete_missing  => JSON::PP::true,
          domain          => item_domain_spec(),
          rules           => [
              { count => { min => 1, max => 3 }, message => 'A box must contain 1 to 3 items.' },
              { unique_by => ['sku'], message => 'Item SKUs in a box must be unique.' },
          ],
        }
      : {
          host_persisted => JSON::PP::true,
          domain         => item_domain_spec(),
          rules          => [
              { count => { min => 1, max => 3 }, message => 'A box must contain 1 to 3 items.' },
              { unique_by => ['sku'], message => 'Item SKUs in a box must be unique.' },
          ],
        };

    return {
        schema_version => 1,
        name           => 'boxes',
        domain_version => '1.0.0',
        schemas        => {},
        source         => {
            source_table => 'boxes',
            primary_key  => 'id',
            fields       => [qw(id label)],
            columns      => {
                id    => { type => 'integer' },
                label => { type => 'string' },
            },
        },
        writes => {
            operations => {
                insert => { enabled => JSON::PP::true, returning => [qw(id label)] },
                update => { enabled => JSON::PP::true, returning => [qw(id label)] },
                delete => { enabled => JSON::PP::true, returning => [qw(id)] },
            },
            fields => {
                id    => { insertable => JSON::PP::true },
                label => {
                    insertable => JSON::PP::true,
                    updatable  => JSON::PP::true,
                    normalize  => ['trim'],
                    rules      => $label_rules,
                },
            },
            relationships => {
                items => $rel_spec,
            },
        },
    };
}

sub memory_sqlite {
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', {
        RaiseError => 1,
        PrintError => 0,
        AutoCommit => 1,
    } );
    $dbh->do('CREATE TABLE boxes (id INTEGER PRIMARY KEY, label TEXT NOT NULL)');
    $dbh->do('CREATE TABLE box_items (id INTEGER PRIMARY KEY, box_id INTEGER NOT NULL, sku TEXT NOT NULL)');
    return ( $dbh, Selecto::SQLite->new( dbh => $dbh ) );
}

# 1. Step 1: write_command never skips rules silently (Engine + EngineHandler)
{
    my ( undef, $adapter ) = memory_sqlite();
    my $input_domain = Selecto::Domain->parse( boxes_domain_spec( input_nonblank => 1 ) );
    my $input_engine = Selecto::Engine->new( domain => $input_domain, adapter => $adapter );
    my $handler      = Selecto::API::EngineHandler->new;

    my $err = caught( sub {
        $input_engine->write_command( operation => 'insert', assignments => { label => '' } );
    } );
    isa_ok( $err, 'Selecto::Error', 'Engine->write_command refuses blank input-stage label' );
    is( $err->code, 'data_rule_failed', 'Engine->write_command throws data_rule_failed' );
    is( $err->details->{rule_code}, 'blank', 'Engine->write_command reports blank' );

    my $api_err = caught( sub {
        $handler->write_command( $input_engine, { operation => 'insert', assignments => { label => '   ' } } );
    } );
    isa_ok( $api_err, 'Selecto::Error', 'EngineHandler->write_command refuses blank input-stage label' );
    is( $api_err->code, 'data_rule_failed', 'EngineHandler->write_command throws data_rule_failed' );
    is( $api_err->details->{rule_code}, 'blank', 'EngineHandler->write_command reports blank' );

    # Candidate-stage rules stay pending on the returned command (never a plain command)
    my $cand_domain = Selecto::Domain->parse( boxes_domain_spec() );
    my $cand_engine = Selecto::Engine->new( domain => $cand_domain, adapter => $adapter );

    my $cmd = $cand_engine->write_command( operation => 'insert', assignments => { label => '' } );
    ok( $cmd->has_pending_rules, 'Engine->write_command marks pending stored rules on command' );
    is_deeply( $cmd->pending_rule_stages, ['candidate'], 'pending_rule_stages reports candidate' );

    my $api_cmd = $handler->write_command( $cand_engine, { operation => 'insert', assignments => { label => '' } } );
    ok( $api_cmd->has_pending_rules, 'EngineHandler->write_command marks pending stored rules on command' );
    is_deeply( $api_cmd->pending_rule_stages, ['candidate'], 'EngineHandler pending_rule_stages reports candidate' );

    # Evaluating the blank label candidate throws data_rule_failed
    my $blank_err = caught( sub {
        $cand_engine->evaluate_host_candidate(
            command   => $cmd,
            candidate => { %{ $cmd->assignments }, items => [ { sku => 'SKU-1' } ] },
        );
    } );
    isa_ok( $blank_err, 'Selecto::Error', 'blank label fails during host-candidate evaluation' );
    is( $blank_err->code, 'data_rule_failed', 'blank label throws data_rule_failed' );
    is( $blank_err->details->{rule_code}, 'blank', 'blank label rule_code is blank' );
}

# 2. Host-candidate evaluation: count, unique_by, deltas, label normalization
{
    my ( undef, $adapter ) = memory_sqlite();
    my $domain  = Selecto::Domain->parse( boxes_domain_spec() );
    my $engine  = Selecto::Engine->new( domain => $domain, adapter => $adapter );
    my $handler = Selecto::API::EngineHandler->new;

    # Insert with 0 items fails invalid_collection_count
    my $ins_cmd = $engine->write_command(
        operation   => 'insert',
        assignments => { label => '  Crate Alpha  ' },
    );
    my $zero_err = caught( sub {
        $engine->evaluate_host_candidate(
            command   => $ins_cmd,
            candidate => { %{ $ins_cmd->assignments }, items => [] },
        );
    } );
    isa_ok( $zero_err, 'Selecto::Error', 'insert with 0 items refused' );
    is( $zero_err->code, 'data_rule_failed', '0 items throws data_rule_failed' );
    is( $zero_err->details->{rule_code}, 'invalid_collection_count', '0 items fails invalid_collection_count' );
    my ($zero_outcome) = grep { $_->{disposition} eq 'failed' } @{ $zero_err->details->{outcomes} };
    is( $zero_outcome->{message}, 'A box must contain 1 to 3 items.', '0 items preserves authored message' );

    # Insert with 1 item passes and normalizes label (trim)
    my $one_res = $engine->evaluate_host_candidate(
        command   => $ins_cmd,
        candidate => { %{ $ins_cmd->assignments }, items => [ { sku => 'SKU-1' } ] },
    );
    is( $one_res->{schema}, 'selecto.rule_evaluation_result.v1', 'result uses selecto.rule_evaluation_result.v1' );
    is( $one_res->{disposition}, 'passed', 'insert with 1 item passes' );
    is( $one_res->{values}{label}, 'Crate Alpha', 'passing evaluation trims label like native execution' );

    # Insert with 4 items fails invalid_collection_count
    my $four_err = caught( sub {
        $engine->evaluate_host_candidate(
            command   => $ins_cmd,
            candidate => {
                %{ $ins_cmd->assignments },
                items => [
                    { sku => 'SKU-1' }, { sku => 'SKU-2' },
                    { sku => 'SKU-3' }, { sku => 'SKU-4' },
                ],
            },
        );
    } );
    isa_ok( $four_err, 'Selecto::Error', 'insert with 4 items refused' );
    is( $four_err->code, 'data_rule_failed', '4 items throws data_rule_failed' );
    is( $four_err->details->{rule_code}, 'invalid_collection_count', '4 items fails invalid_collection_count' );

    # Duplicate SKU fails unique_by
    my $dup_err = caught( sub {
        $engine->evaluate_host_candidate(
            command   => $ins_cmd,
            candidate => {
                %{ $ins_cmd->assignments },
                items => [ { sku => 'SKU-1' }, { sku => 'SKU-1' } ],
            },
        );
    } );
    isa_ok( $dup_err, 'Selecto::Error', 'duplicate SKU refused' );
    is( $dup_err->code, 'data_rule_failed', 'duplicate SKU throws data_rule_failed' );
    is( $dup_err->details->{rule_code}, 'duplicate_collection_value', 'duplicate SKU fails unique_by' );
    my ($dup_outcome) = grep { $_->{disposition} eq 'failed' } @{ $dup_err->details->{outcomes} };
    is( $dup_outcome->{message}, 'Item SKUs in a box must be unique.', 'duplicate SKU preserves authored message' );

    # Update whose delta removes the last stored item fails
    my %stored_box   = ( id => 10, label => 'Crate Alpha' );
    my @stored_items = ( { id => 100, box_id => 10, sku => 'SKU-1' } );
    my $upd_cmd      = $handler->write_command(
        $engine,
        {
            operation   => 'update',
            assignments => { label => '  Crate Beta  ' },
            filters     => [ { field => 'id', op => 'eq', value => 10 } ],
        },
    );
    my $remove_last_err = caught( sub {
        $engine->evaluate_host_candidate(
            command   => $upd_cmd,
            candidate => { %stored_box, %{ $upd_cmd->assignments }, items => [] },
        );
    } );
    isa_ok( $remove_last_err, 'Selecto::Error', 'update removing last item refused' );
    is( $remove_last_err->code, 'data_rule_failed', 'removing last item throws data_rule_failed' );
    is( $remove_last_err->details->{rule_code}, 'invalid_collection_count', 'removing last item fails invalid_collection_count' );

    # Removing all items and adding one in the same write passes
    my $replace_res = $engine->evaluate_host_candidate(
        command   => $upd_cmd,
        candidate => {
            %stored_box,
            %{ $upd_cmd->assignments },
            items => [ { id => 101, box_id => 10, sku => 'SKU-2' } ],
        },
    );
    is( $replace_res->{disposition}, 'passed', 'removing all items and adding one passes' );
    is( $replace_res->{values}{label}, 'Crate Beta', 'update evaluation trims label' );
}

# 3. Parity with native execute_graph (same outcomes, rule_codes, messages, normalization)
{
    my ( $dbh, $adapter ) = memory_sqlite();
    my $native_domain = Selecto::Domain->parse( boxes_domain_spec( native => 1 ) );
    my $native_engine = Selecto::Engine->new( domain => $native_domain, adapter => $adapter );

    my $host_domain = Selecto::Domain->parse( boxes_domain_spec( native => 0 ) );
    my $host_engine = Selecto::Engine->new( domain => $host_domain, adapter => $adapter );

    my $graph_insert = sub {
        my ( $box_id, $label, $skus ) = @_;
        my @nodes = (
            {
                id      => 'box',
                command => Selecto::Write::Command->new(
                    operation   => 'insert',
                    relation    => 'boxes',
                    assignments => { id => $box_id, label => $label },
                    metadata    => { returning => [qw(id label)] },
                ),
            },
        );
        for my $i ( 0 .. $#$skus ) {
            push @nodes, {
                id       => "item_$i",
                command  => Selecto::Write::Command->new(
                    operation   => 'insert',
                    relation    => 'box_items',
                    assignments => { sku => $skus->[$i] },
                ),
                bindings => [ { from => 'box', key => 'id', field => 'box_id' } ],
            };
        }
        return Selecto::Write::Graph->new( nodes => \@nodes );
    };

    # Compare 0 items
    my $n_zero = caught( sub { $native_engine->execute_graph( $graph_insert->( 1, 'Box 1', [] ) ) } );
    my $h_cmd  = $host_engine->write_command( operation => 'insert', assignments => { id => 1, label => 'Box 1' } );
    my $h_zero = caught( sub {
        $host_engine->evaluate_host_candidate( command => $h_cmd, candidate => { id => 1, label => 'Box 1', items => [] } );
    } );
    is( $h_zero->code, $n_zero->code, '0 items error code matches execute_graph' );
    is( $h_zero->details->{rule_code}, $n_zero->details->{rule_code}, '0 items rule_code matches execute_graph' );
    is(
        ( grep { $_->{disposition} eq 'failed' } @{ $h_zero->details->{outcomes} } )[0]{message},
        ( grep { $_->{disposition} eq 'failed' } @{ $n_zero->details->{outcomes} } )[0]{message},
        '0 items failure message matches execute_graph'
    );

    # Compare 4 items
    my $n_four = caught( sub { $native_engine->execute_graph( $graph_insert->( 1, 'Box 1', [qw(A B C D)] ) ) } );
    my $h_four = caught( sub {
        $host_engine->evaluate_host_candidate(
            command   => $h_cmd,
            candidate => { id => 1, label => 'Box 1', items => [ map { { sku => $_ } } qw(A B C D) ] },
        );
    } );
    is( $h_four->details->{rule_code}, $n_four->details->{rule_code}, '4 items rule_code matches execute_graph' );
    is(
        ( grep { $_->{disposition} eq 'failed' } @{ $h_four->details->{outcomes} } )[0]{message},
        ( grep { $_->{disposition} eq 'failed' } @{ $n_four->details->{outcomes} } )[0]{message},
        '4 items failure message matches execute_graph'
    );

    # Compare duplicate SKU
    my $n_dup = caught( sub { $native_engine->execute_graph( $graph_insert->( 1, 'Box 1', [qw(DUP DUP)] ) ) } );
    my $h_dup = caught( sub {
        $host_engine->evaluate_host_candidate(
            command   => $h_cmd,
            candidate => { id => 1, label => 'Box 1', items => [ { sku => 'DUP' }, { sku => 'DUP' } ] },
        );
    } );
    is( $h_dup->details->{rule_code}, $n_dup->details->{rule_code}, 'duplicate SKU rule_code matches execute_graph' );
    is(
        ( grep { $_->{disposition} eq 'failed' } @{ $h_dup->details->{outcomes} } )[0]{message},
        ( grep { $_->{disposition} eq 'failed' } @{ $n_dup->details->{outcomes} } )[0]{message},
        'duplicate SKU failure message matches execute_graph'
    );

    # Compare blank label
    my $n_blank = caught( sub { $native_engine->execute_graph( $graph_insert->( 1, '   ', ['OK'] ) ) } );
    my $h_blank_cmd = $host_engine->write_command( operation => 'insert', assignments => { id => 1, label => '   ' } );
    my $h_blank = caught( sub {
        $host_engine->evaluate_host_candidate(
            command   => $h_blank_cmd,
            candidate => { id => 1, label => '   ', items => [ { sku => 'OK' } ] },
        );
    } );
    is( $h_blank->details->{rule_code}, $n_blank->details->{rule_code}, 'blank label rule_code matches execute_graph' );
    is(
        ( grep { $_->{disposition} eq 'failed' } @{ $h_blank->details->{outcomes} } )[0]{message},
        ( grep { $_->{disposition} eq 'failed' } @{ $n_blank->details->{outcomes} } )[0]{message},
        'blank label failure message matches execute_graph'
    );

    # Compare valid insert + label normalization
    $native_engine->execute_graph( $graph_insert->( 1, '  Trimmed Box  ', ['SKU-1'] ) );
    my ($stored_label) = $dbh->selectrow_array('SELECT label FROM boxes WHERE id = 1');
    my $h_ok_cmd = $host_engine->write_command( operation => 'insert', assignments => { id => 1, label => '  Trimmed Box  ' } );
    my $h_ok = $host_engine->evaluate_host_candidate(
        command   => $h_ok_cmd,
        candidate => { id => 1, label => '  Trimmed Box  ', items => [ { sku => 'SKU-1' } ] },
    );
    is( $h_ok->{values}{label}, $stored_label, 'normalized label matches native execute_graph stored value' );

    # Compare update removing last item vs replacing all items with one
    my ($item_id) = $dbh->selectrow_array('SELECT id FROM box_items WHERE box_id = 1');
    my $n_rem_last = caught( sub {
        $native_engine->execute_graph( Selecto::Write::Graph->new(
            nodes => [
                {
                    id      => 'box',
                    command => Selecto::Write::Command->new(
                        operation   => 'update',
                        relation    => 'boxes',
                        assignments => { label => 'Box 1' },
                        predicate   => Selecto::Expression->eq( 'id', 1 ),
                    ),
                },
                {
                    id       => 'del_item',
                    command  => Selecto::Write::Command->new(
                        operation => 'delete',
                        relation  => 'box_items',
                        predicate => Selecto::Expression->eq( 'id', $item_id ),
                    ),
                    bindings => [ { from => 'box', key => 'id', field => 'box_id' } ],
                },
            ],
        ) );
    } );
    is( $n_rem_last->details->{rule_code}, 'invalid_collection_count', 'native execute_graph rejects removing last item' );

    my $n_replace_err = caught( sub {
        $native_engine->execute_graph( Selecto::Write::Graph->new(
            nodes => [
                {
                    id      => 'box',
                    command => Selecto::Write::Command->new(
                        operation   => 'update',
                        relation    => 'boxes',
                        assignments => { label => '  Box Replaced  ' },
                        predicate   => Selecto::Expression->eq( 'id', 1 ),
                    ),
                },
                {
                    id       => 'del_item',
                    command  => Selecto::Write::Command->new(
                        operation => 'delete',
                        relation  => 'box_items',
                        predicate => Selecto::Expression->eq( 'id', $item_id ),
                    ),
                    bindings => [ { from => 'box', key => 'id', field => 'box_id' } ],
                },
                {
                    id       => 'add_item',
                    command  => Selecto::Write::Command->new(
                        operation   => 'insert',
                        relation    => 'box_items',
                        assignments => { sku => 'SKU-NEW' },
                    ),
                    bindings => [ { from => 'box', key => 'id', field => 'box_id' } ],
                },
            ],
        ) );
    } );
    ok( !$n_replace_err, 'native execute_graph allows removing all items and adding one' );
    my ($replaced_label) = $dbh->selectrow_array('SELECT label FROM boxes WHERE id = 1');
    is( $replaced_label, 'Box Replaced', 'native execute_graph stored trimmed label on update' );
}

# 4. Security & refusal boundaries: forged/mutated/cross-domain commands, transaction/evidence stages, native execute_write refusal
{
    my ( undef, $adapter ) = memory_sqlite();
    my $domain = Selecto::Domain->parse( boxes_domain_spec() );
    my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );

    # Forged command refused
    my $forged = Selecto::Write::Command->new(
        operation   => 'insert',
        relation    => 'boxes',
        assignments => { label => 'Box' },
    );
    my $forged_err = caught( sub {
        $engine->evaluate_host_candidate( command => $forged, candidate => { label => 'Box', items => [ { sku => 'A' } ] } );
    } );
    is( $forged_err->code, 'invalid_write', 'forged command refused by evaluate_host_candidate' );

    # Mutated command refused
    my $cmd = $engine->write_command( operation => 'insert', assignments => { label => 'Box' } );
    $cmd->{assignments}{label} = 'Mutated';
    my $mut_err = caught( sub {
        $engine->evaluate_host_candidate( command => $cmd, candidate => { label => 'Mutated', items => [ { sku => 'A' } ] } );
    } );
    is( $mut_err->code, 'invalid_write', 'mutated command refused by evaluate_host_candidate' );

    # Cross-domain command refused
    my $other_domain = Selecto::Domain->parse( item_domain_spec() );
    my $other_engine = Selecto::Engine->new( domain => $other_domain, adapter => $adapter );
    my $other_cmd    = $other_engine->write_command( operation => 'insert', assignments => { box_id => 1, sku => 'A' } );
    my $cross_err    = caught( sub {
        $engine->evaluate_host_candidate( command => $other_cmd, candidate => { label => 'Box', items => [ { sku => 'A' } ] } );
    } );
    is( $cross_err->code, 'invalid_write', 'command from another domain refused by evaluate_host_candidate' );

    # Missing items collection in candidate refused as pending
    my $valid_cmd   = $engine->write_command( operation => 'insert', assignments => { label => 'Box' } );
    my $missing_err = caught( sub {
        $engine->evaluate_host_candidate( command => $valid_cmd, candidate => { label => 'Box' } );
    } );
    is( $missing_err->code, 'required_data_rule_pending', 'missing host-persisted collection fails closed as pending' );

    # Native execute_write on a domain with host-persisted relationship rules refuses as pending
    my $exec_err = caught( sub { $engine->execute_write($valid_cmd) } );
    is( $exec_err->code, 'required_data_rule_pending', 'native execute_write refuses host-persisted relationship rules' );

    # Transaction and evidence stages
    my $tx_domain = Selecto::Domain->parse( boxes_domain_spec(
        extra_rules => [
            { id => 'label.tx_check', stage => 'transaction', prefix => 'BOX-' },
        ],
    ) );
    my $tx_engine = Selecto::Engine->new( domain => $tx_domain, adapter => $adapter );
    my $tx_cmd    = $tx_engine->write_command( operation => 'insert', assignments => { label => 'BOX-1' } );
    is_deeply( $tx_cmd->pending_rule_stages, [qw(candidate transaction)], 'pending_rule_stages lists candidate and transaction' );

    my $tx_no_opt = caught( sub {
        $tx_engine->evaluate_host_candidate( command => $tx_cmd, candidate => { label => 'BOX-1', items => [ { sku => 'A' } ] } );
    } );
    is( $tx_no_opt->code, 'required_data_rule_pending', 'transaction rule stays pending without in_transaction => 1' );

    my $tx_ok = $tx_engine->evaluate_host_candidate(
        command        => $tx_cmd,
        candidate      => { label => 'BOX-1', items => [ { sku => 'A' } ] },
        in_transaction => 1,
    );
    is( $tx_ok->{disposition}, 'passed', 'transaction rule passes with in_transaction => 1' );

    my $ev_domain = Selecto::Domain->parse( boxes_domain_spec(
        extra_rules => [
            { id => 'label.ev_req', stage => 'evidence', nonblank => JSON::PP::true },
        ],
    ) );
    my $ev_engine = Selecto::Engine->new( domain => $ev_domain, adapter => $adapter );
    my $ev_cmd    = $ev_engine->write_command( operation => 'insert', assignments => { label => 'Box 1' } );
    my $ev_err    = caught( sub {
        $ev_engine->evaluate_host_candidate(
            command        => $ev_cmd,
            candidate      => { label => 'Box 1', items => [ { sku => 'A' } ] },
            in_transaction => 1,
        );
    } );
    is( $ev_err->code, 'required_data_rule_pending', 'required evidence rule stays pending' );

    my $ev_adv_domain = Selecto::Domain->parse( boxes_domain_spec(
        extra_rules => [
            { id => 'label.ev_adv', stage => 'evidence', enforcement => 'advisory', nonblank => JSON::PP::true },
        ],
    ) );
    my $ev_adv_engine = Selecto::Engine->new( domain => $ev_adv_domain, adapter => $adapter );
    my $ev_adv_cmd    = $ev_adv_engine->write_command( operation => 'insert', assignments => { label => 'Box 1' } );
    my $ev_adv_res    = $ev_adv_engine->evaluate_host_candidate(
        command        => $ev_adv_cmd,
        candidate      => { label => 'Box 1', items => [ { sku => 'A' } ] },
        in_transaction => 1,
    );
    is( $ev_adv_res->{disposition}, 'passed', 'advisory evidence obligation does not block' );
    is( scalar @{ $ev_adv_res->{obligations} }, 1, 'advisory evidence obligation is returned in obligations' );
    is( $ev_adv_res->{obligations}[0]{stage}, 'evidence', 'obligation stage is evidence' );
}

# 5. Host-persisted relationship is not offered as a nested write & explain marks it host_evaluated
{
    my $raw    = boxes_domain_spec();
    my $domain = Selecto::Domain->parse($raw);

    # Contradictory host_persisted + writable refuses at WriteContract validation and Domain->parse
    my $bad = boxes_domain_spec();
    $bad->{writes}{relationships}{items}{writable} = JSON::PP::true;
    my $val = Selecto::Domain::WriteContract->validate($bad);
    ok( @{ $val->{errors} } > 0, 'host_persisted + writable is refused by WriteContract' );
    ok(
        ( grep { $_->{code} eq 'invalid_write_relationship_option' } @{ $val->{errors} } ),
        'contradictory host_persisted fails with invalid_write_relationship_option'
    );
    my $parse_err = caught( sub { Selecto::Domain->parse($bad) } );
    is( $parse_err->code, 'invalid_write_relationship_option', 'Domain->parse refuses host_persisted + writable' );

    # Projection omits host_persisted relationships from api and write projections
    my $api_proj   = Selecto::Domain::Projection->project( $raw, 'api' );
    my $write_proj = Selecto::Domain::Projection->project( $raw, 'write' );
    ok( !exists $api_proj->{writes}{relationships}{items}, 'api projection omits host_persisted relationship' );
    ok( !exists $write_proj->{writes}{relationships}{items}, 'write projection omits host_persisted relationship' );

    # OpenAPI / API handler does not expose host_persisted relationship as a nested write
    my $api_domain = Selecto::Domain->parse( { %$raw, domain_fingerprint => $domain->fingerprint } );
    my $api     = Selecto::API->new( domain => $api_domain, base_path => '/boxes' );
    my $handler = Selecto::API::EngineHandler->new;
    $handler->describe_openapi($api);
    my $write_props = $api->openapi_document->{components}{schemas}{SelectoWrite}{properties};
    ok( !exists $write_props->{items}, 'OpenAPI SelectoWrite does not expose host_persisted items' );
    ok( !exists $write_props->{relationships}, 'OpenAPI SelectoWrite does not expose nested relationships' );

    # NestedGraph does not treat host_persisted relationship as a nested write
    my $op = Selecto::Write::Operation->new($raw)->insert( { label => 'Box 1', items => [ { sku => 'A' } ] } );
    ok( !Selecto::Write::NestedGraph->nested($op), 'NestedGraph does not recognize host_persisted relationship as nested write' );

    # explain marks host-persisted relationship rules as host_evaluated
    my $explained = $domain->rules->explain;
    my %by_id     = map { $_->{id} => $_ } @$explained;
    ok( $by_id{'items.count'}{host_evaluated}, 'explain marks items.count as host_evaluated' );
    ok( $by_id{'items.unique_by'}{host_evaluated}, 'explain marks items.unique_by as host_evaluated' );
    ok(
        ( grep { $_ eq 'host_evaluated' } @{ $by_id{'items.count'}{host_requirements} } ),
        'items.count host_requirements includes host_evaluated'
    );
    ok(
        ( grep { $_ eq 'complete_candidate' } @{ $by_id{'items.count'}{host_requirements} } ),
        'items.count host_requirements retains complete_candidate'
    );
    ok( !$by_id{'label.nonblank'}{host_evaluated}, 'scalar label rule is not marked host_evaluated' );
    ok(
        !( grep { $_ eq 'host_evaluated' } @{ $by_id{'label.nonblank'}{host_requirements} } ),
        'scalar label host_requirements does not include host_evaluated'
    );
}

subtest 'host candidate rechecks rules after later stage normalization' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN peer TEXT');
    my $raw = boxes_domain_spec();
    delete $raw->{writes}{relationships};
    push @{$raw->{source}{fields}}, 'peer';
    $raw->{source}{columns}{peer} = {type => 'string'};
    $raw->{writes}{fields}{peer} = {insertable => JSON::PP::true};
    $raw->{rules} = {
        schema => 'selecto.data_rules.v1',
        definitions => {
            same => {version => 1, test => {op => 'value.compare_path', path => ['peer'], comparison => 'eq'},
                     message => {default => 'Box labels must match.'}},
            present => {version => 1, test => {op => 'text.nonblank'}},
        },
        normalizers => {lower => {version => 1, steps => [{op => 'text.lowercase', profile => 'ascii_v1'}]}},
        bindings => {
            same => {subject => {scope => 'candidate', path => ['label']}, operations => ['insert'], rule => {id => 'same', version => 1}},
            lower_peer => {subject => {scope => 'transaction', path => ['peer']}, operations => ['insert'],
                rule => {id => 'present', version => 1}, normalizer => {id => 'lower', version => 1}},
        },
    };
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $command = $engine->write_command(operation => 'insert', assignments => {label => 'ABC', peer => 'ABC'});
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    is(ref($native) ? $native->code : "$native", 'data_rule_failed', 'native graph rejects comparison invalidated by transaction normalization');
    my $host = caught(sub { $engine->evaluate_host_candidate(command => $command,
        candidate => {label => 'ABC', peer => 'ABC'}, in_transaction => 1) });
    is(ref($host) ? $host->code : "$host", 'data_rule_failed', 'host rejects the same final candidate');
    is_deeply(ref($host) ? $host->details : {}, ref($native) ? $native->details : {}, 'host preserves native final failure outcomes and message');
};

subtest 'host candidate decimal rules match native stored scalar evaluation' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN amount NUMERIC');
    my $raw = boxes_domain_spec();
    delete $raw->{writes}{relationships};
    push @{$raw->{source}{fields}}, 'amount';
    $raw->{source}{columns}{amount} = {type => 'decimal'};
    $raw->{writes}{fields}{amount} = {insertable => JSON::PP::true, rules => [{gte => '0.1'}]};
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $command = $engine->write_command(operation => 'insert', assignments => {label => 'Box', amount => '0.25'});
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    ok(!$native, 'native graph admits the decimal');
    my $host;
    my $error = caught(sub { $host = $engine->evaluate_host_candidate(command => $command, candidate => {label => 'Box', amount => '0.25'}) });
    ok(!$error, 'host admits the same decimal') or diag "$error";
    is($host ? $host->{disposition} : undef, 'passed', 'decimal host result passes');
};

subtest 'host normalization cannot widen write field grants' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN peer TEXT');
    $dbh->do("INSERT INTO boxes (id, label, peer) VALUES (1, '  Stored Box  ', 'old')");
    my $raw = boxes_domain_spec();
    delete $raw->{writes}{relationships};
    delete $raw->{writes}{fields}{label}{updatable};
    push @{$raw->{source}{fields}}, 'peer';
    $raw->{source}{columns}{peer} = {type => 'string'};
    $raw->{writes}{fields}{peer} = {updatable => JSON::PP::true};
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $command = $engine->write_command(operation => 'update', assignments => {peer => 'new'},
        filter => ['eq', 'id', 1], expected_count => 1);
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    is(ref($native) ? $native->code : "$native", 'write_field_not_writable', 'native graph refuses normalization of an ungranted field');
    my $host = caught(sub { $engine->evaluate_host_candidate(command => $command,
        candidate => {id => 1, label => '  Stored Box  ', peer => 'new'}) });
    is(ref($host) ? $host->code : "$host", 'write_field_not_writable', 'host normalization preserves the field grant');
};

subtest 'host normalization cannot rewrite the trusted scope' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN owner_id TEXT');
    my $raw = boxes_domain_spec();
    delete $raw->{writes}{relationships};
    push @{$raw->{source}{fields}}, 'owner_id';
    $raw->{source}{columns}{owner_id} = {type => 'string'};
    $raw->{source}{tenant_field} = 'owner_id';
    $raw->{writes}{fields}{owner_id} = {insertable => JSON::PP::true,
        normalize => ['lowercase'], rules => [{nonblank => JSON::PP::true}]};
    $raw->{writes}{scope}{tenant} = {field => 'owner_id', satisfied_by => ['trusted_context']};
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter, scope => {tenant => 'ABC'});
    my $command = $engine->write_command(operation => 'insert', assignments => {label => 'Box'});
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    is(ref($native) ? $native->code : "$native", 'tenant_mismatch', 'native graph refuses normalized scope widening');
    my $host = caught(sub { $engine->evaluate_host_candidate(command => $command,
        candidate => {label => 'Box', owner_id => 'ABC'}) });
    is(ref($host) ? $host->code : "$host", 'tenant_mismatch', 'host refuses the same normalized scope change');
    ok($command->has_pending_rules, 'evaluation does not turn the command into execution authority');
};

subtest 'INPUT normalizers conditions and messages match native writes in both forms' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    my $raw = boxes_domain_spec();
    delete $raw->{writes}{relationships};
    delete $raw->{writes}{fields}{label}{normalize};
    delete $raw->{writes}{fields}{label}{rules};
    $raw->{rules} = {
        schema => 'selecto.data_rules.v1',
        definitions => {
            nonblank => {version => 1, test => {op => 'text.nonblank'}, message => {default => 'Label is required.'}},
            conditional => {version => 1, test => {op => 'value.eq', value => 'GOOD'}, message => {default => 'Conditional label refusal.'}},
        },
        normalizers => {trim => {version => 1, steps => [{op => 'text.trim', profile => 'ascii_v1'}]}},
        bindings => {
            nonblank => {subject => {scope => 'input', path => ['label']}, operations => ['insert'], rule => {id => 'nonblank', version => 1}, normalizer => {id => 'trim', version => 1}},
            conditional => {subject => {scope => 'input', path => ['label']}, operations => ['insert'], rule => {id => 'conditional', version => 1}, condition => {op => 'value.eq', value => 'BAD'}},
        },
    };
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $handler = Selecto::API::EngineHandler->new;
    for my $label (' BAD ', '   ', ' GOOD ') {
        my $native_command = Selecto::Write::Command->new(operation => 'insert', relation => 'boxes', assignments => {label => $label});
        my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $native_command}])) });
        for my $form ('engine', 'handler') {
            my $command;
            my $error = caught(sub {
                $command = $form eq 'engine'
                    ? $engine->write_command(operation => 'insert', assignments => {label => $label})
                    : $handler->write_command($engine, {operation => 'insert', assignments => {label => $label}});
            });
            if ($native) {
                is(ref($error) ? $error->code : "$error", $native->code, "$form preserves native INPUT refusal");
                is_deeply(ref($error) ? $error->details : {}, $native->details, "$form preserves native INPUT conditions, codes and authored messages");
            } else {
                ok(!$error, "$form admits normalized INPUT");
                is($command->assignments->{label}, 'GOOD', "$form retains INPUT normalization");
                ok(!$command->has_pending_rules, "$form has no stored obligations for INPUT-only rules");
            }
        }
    }
};

subtest 'relationship sums read the complete named collection with native graph parity' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE box_items ADD COLUMN quantity INTEGER');
    my @engines;
    for my $native (0, 1) {
        my $raw = boxes_domain_spec(native => $native);
        my $edge = $raw->{writes}{relationships}{items};
        push @{$edge->{domain}{source}{fields}}, 'quantity';
        $edge->{domain}{source}{columns}{quantity} = {type => 'integer'};
        $edge->{domain}{writes}{fields}{quantity} = {insertable => JSON::PP::true};
        push @{$edge->{rules}}, {sum => {field => 'quantity', min => '2', max => '6'}, message => 'Box quantity is outside its bounds.'};
        push @engines, Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    }
    my ($host, $native) = @engines;
    for my $quantity (1, 2, 7) {
        my $command = $host->write_command(operation => 'insert', assignments => {id => 10 + $quantity, label => 'Box'});
        my $result;
        my $h_error = caught(sub {$result = $host->evaluate_host_candidate(command => $command,
            candidate => {id => 10 + $quantity, label => 'Box', items => [{sku => 'A', quantity => $quantity}]})});
        my $n_error = caught(sub {$native->execute_graph(Selecto::Write::Graph->new(nodes => [
            {id => 'root', command => Selecto::Write::Command->new(operation => 'insert', relation => 'boxes', assignments => {id => 10 + $quantity, label => 'Box'})},
            {id => 'item', command => Selecto::Write::Command->new(operation => 'insert', relation => 'box_items', assignments => {sku => 'A', quantity => $quantity}), bindings => [{from => 'root', key => 'id', field => 'box_id'}]},
        ]))});
        if ($quantity == 2) {
            ok(!$h_error && !$n_error, 'host and native accept the bounded sum');
            is($result->{disposition}, 'passed', 'host sum result passes');
        } else {
            is(ref($h_error) ? $h_error->code : "$h_error", 'data_rule_failed', 'host refuses the unbounded sum');
            is_deeply(ref($h_error) ? $h_error->details : {}, ref($n_error) ? $n_error->details : {}, 'host sum failure code and message match native graph');
        }
    }
};

subtest 'host relationships cannot be dispatched through client or graph routes' => sub {
    require Selecto::API::RemoteQuery;
    require Selecto::API::Explorer;
    require Selecto::API::Spa;
    my ($dbh, $adapter) = memory_sqlite();
    my $raw = boxes_domain_spec();
    my $parsed = Selecto::Domain->parse($raw);
    $raw->{domain_fingerprint} = $parsed->fingerprint;
    my $domain = Selecto::Domain->parse($raw);
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    my $payload = {operation => 'insert', assignments => {label => 'Box', items => [{sku => 'A'}]}};
    my $api = Selecto::API->new(domain => $domain, base_path => '/boxes');
    my $handler = Selecto::API::EngineHandler->new;
    my $api_error = caught(sub { $handler->write_command($engine, $payload) });
    ok($api_error, 'API command refuses a relationship inside root assignments');
    my $portable = caught(sub {Selecto::Write::Operation->new($raw)->insert($payload->{assignments})->compile});
    ok($portable, 'portable nested write compiler refuses the host collection');
    my $graph_error = caught(sub {$engine->execute_graph(Selecto::Write::Graph->new(nodes => [
        {id => 'root', command => Selecto::Write::Command->new(operation => 'insert', relation => 'boxes', assignments => {id => 1, label => 'Box'})},
        {id => 'item', command => Selecto::Write::Command->new(operation => 'insert', relation => 'box_items', assignments => {sku => 'A'}), bindings => [{from => 'root', key => 'id', field => 'box_id'}]},
    ]))});
    ok($graph_error, 'manually constructed native graph refuses the host edge');
    for my $host (
        Selecto::API::RemoteQuery->new(base_path => '/boxes'),
        Selecto::API::Explorer->new(base_path => '/boxes', id => 'boxes', publication => 'box-rules-v1', clock => '2026-12-02T00:00:00Z'),
    ) {
        my $manifest = JSON::PP::decode_json($host->request($engine, {method => 'GET', path => '/boxes'})->{body});
        ok(!(grep {$_->{path} =~ /write/} @{$manifest->{routes}}), ref($host) . ' manifest offers no write route');
        my $response = $host->request($engine, {method => 'POST', path => '/boxes/write', body => $payload});
        isnt($response->{status}, 200, ref($host) . ' refuses a nested write');
    }
    ok(!(grep {exists $_->{relationships}} @{$api->manifest->{routes}}), 'canonical manifest has no nested relationship grant');
    my $spa = Selecto::API::Spa->new(domains => [{engine => $engine, descriptor => {
        schema => 'selecto.spa.domain-descriptor/v1', id => 'boxes', fields => [{id => 'source.label', type => 'string', label => 'Label'}],
    }}]);
    is($spa->request({method => 'POST', path => '/api/selecto/write', body => $payload})->{status}, 404, 'SPA exposes no native nested write route');
    is($dbh->selectrow_array('SELECT count(*) FROM box_items'), 0, 'all attempted routes persisted no children');
};

subtest 'named remote reads do not publish or admit host relationships' => sub {
    require Selecto::API::RemoteQuery;
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do("INSERT INTO boxes VALUES (1, 'Box')");
    my $raw = boxes_domain_spec();
    $raw->{query_library} = {
        projections => {identity => {fields => ['id', 'label']}},
        segments => {named_box => {filters => [['eq', 'label', 'Box']]}},
        orderings => {by_id => {order_by => [['id', 'asc']]}},
        views => {directory => {projection => 'identity', segments => ['named_box'], ordering => 'by_id'}},
    };
    $raw->{domain_fingerprint} = Selecto::Domain->parse($raw)->fingerprint;
    my $domain = Selecto::Domain->parse($raw);
    my $engine = Selecto::Engine->new(domain => $domain, adapter => $adapter);
    my $remote = Selecto::API::RemoteQuery->new(base_path => '/boxes', publish_domain => 1);
    for my $path ('/boxes', '/boxes/domain', '/boxes/openapi.json') {
        my $response = $remote->request($engine, {method => 'GET', path => $path});
        is($response->{status}, 200, "$path discovery succeeds");
        unlike($response->{body}, qr/host_persisted|box_items/, "$path omits the host relationship declaration and child domain");
    }
    my $query = sub {
        return $remote->request($engine, {method => 'POST', path => '/boxes/query', content_type => 'application/json',
            body => {format => 'selecto.remote-query', format_version => 1, query => $_[0]}});
    };
    for my $intent ({projection => 'identity', segments => ['named_box'], ordering => 'by_id'}, {view => 'directory'}) {
        my $response = $query->($intent);
        is($response->{status}, 200, 'named root read remains admitted');
        is_deeply(JSON::PP::decode_json($response->{body})->{data}{rows}, [[1, 'Box']], 'named root read returns governed rows');
    }
    for my $intent (
        {projection => 'items'}, {view => 'items'},
        {projection => 'identity', segments => ['items']},
        {projection => 'identity', ordering => 'items'},
        {projection => 'identity', group_by => ['items.sku']},
        {projection => 'identity', filters => [{field => 'items.sku', op => 'eq', value => 'A'}]},
        {projection => 'identity', order_by => [{field => 'items.sku'}]},
        {projection => 'identity', relationships => {items => [{sku => 'A'}]}},
    ) {
        my $response = $query->($intent);
        ok($response->{status} >= 400, 'named read refuses host relationship intent');
        unlike($response->{body}, qr/SELECT |box_items/, 'refusal reveals no SQL or child domain');
    }
    for my $registry (
        ['projections', {fields => ['items.sku']}],
        ['projections', {fields => ['id'], associations => [{name => 'items', fields => ['sku']}]}],
        ['segments', {filters => [['eq', 'items.sku', 'A']]}],
        ['orderings', {order_by => [['items.sku', 'asc']]}],
    ) {
        my $bad = boxes_domain_spec();
        $bad->{query_library}{$registry->[0]}{host_items} = $registry->[1];
        my $error = caught(sub {Selecto::Domain->parse($bad)});
        isa_ok($error, 'Selecto::Error', 'query-library declaration refuses host-only paths');
    }
    ok(exists $domain->contract->{writes}{relationships}{items}, 'publication leaves the trusted domain unchanged');
    is($dbh->selectrow_array('SELECT count(*) FROM box_items'), 0, 'remote reads persist no children');
};

done_testing;
