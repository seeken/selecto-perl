use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use DBI      ();
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::SQLite;
use Selecto::Write;

# Host-candidate rule evaluation (`write_command` + `evaluate_host_candidate`)
# with native Domain v3 column rules, normalizers, and `source.rules` data rules.

sub caught {
    my ($code) = @_;
    eval { $code->(); 1 };
    return $@;
}

sub item_domain_spec {
    return {
        schema_version => 3,
        name           => 'box_items',
        source         => {
            source_table => 'box_items',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id box_id sku)],
            columns      => {
                id     => { type => 'integer', write => ['insert'] },
                box_id => { type => 'integer', write => ['insert'] },
                sku    => { type => 'string',  write => [qw(insert update)] },
            },
        },
        writes => {
            insert => { returning => [qw(id box_id sku)] },
            update => { returning => [qw(id box_id sku)] },
            delete => { returning => [qw(id)] },
        },
    };
}

sub boxes_domain_spec {
    my (%opts) = @_;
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
    my $item_rules = $opts{no_items_rules} ? undef : {
        schema      => 'selecto.data_rules.v1',
        definitions => {
            items_count => {
                version => 1,
                test    => { op => 'collection.count', min => 1, max => 3 },
                message => { default => 'A box must contain 1 to 3 items.' },
            },
            items_unique => {
                version => 1,
                test    => { op => 'collection.unique_by', paths => [ ['sku'] ] },
                message => { default => 'Item SKUs in a box must be unique.' },
            },
        },
        normalizers => {},
        bindings    => {
            'items.count' => {
                subject    => { scope => 'candidate', path => ['items'] },
                operations => [qw(insert update)],
                rule       => { id => 'items_count', version => 1 },
            },
            'items.unique_by' => {
                subject    => { scope => 'candidate', path => ['items'] },
                operations => [qw(insert update)],
                rule       => { id => 'items_unique', version => 1 },
            },
        },
    };

    return {
        schema_version => 3,
        name           => 'boxes',
        domain_version => '1.0.0',
        source         => {
            source_table => 'boxes',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id label)],
            columns      => {
                id    => { type => 'integer', write => ['insert'] },
                label => {
                    type      => 'string',
                    write     => [qw(insert update)],
                    normalize => ['trim'],
                    rules     => $label_rules,
                },
            },
            ( defined($item_rules) ? (
                associations => {
                    items => {
                        to          => 'items',
                        on          => { id => 'box_id' },
                        join        => 'left',
                        cardinality => 'many',
                    },
                },
                rules => $item_rules,
            ) : () ),
        },
        ( defined($item_rules) ? ( schemas => { items => item_domain_spec()->{source} } ) : () ),
        writes => {
            insert => { returning => [qw(id label)] },
            update => { returning => [qw(id label)] },
            delete => { returning => [qw(id)] },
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

# 1. write_command never skips rules silently (Engine + EngineHandler)
subtest 'write_command enforces input rules and marks pending candidate rules' => sub {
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

    my $cand_domain = Selecto::Domain->parse( boxes_domain_spec() );
    my $cand_engine = Selecto::Engine->new( domain => $cand_domain, adapter => $adapter );

    my $cmd = $cand_engine->write_command( operation => 'insert', assignments => { label => '' } );
    ok( $cmd->has_pending_rules, 'Engine->write_command marks pending stored rules on command' );
    is_deeply( $cmd->pending_rule_stages, ['candidate'], 'pending_rule_stages reports candidate' );

    my $api_cmd = $handler->write_command( $cand_engine, { operation => 'insert', assignments => { label => '' } } );
    ok( $api_cmd->has_pending_rules, 'EngineHandler->write_command marks pending stored rules on command' );
    is_deeply( $api_cmd->pending_rule_stages, ['candidate'], 'EngineHandler pending_rule_stages reports candidate' );

    my $blank_err = caught( sub {
        $cand_engine->evaluate_host_candidate(
            command   => $cmd,
            candidate => { %{ $cmd->assignments }, items => [ { sku => 'SKU-1' } ] },
        );
    } );
    isa_ok( $blank_err, 'Selecto::Error', 'blank label fails during host-candidate evaluation' );
    is( $blank_err->code, 'data_rule_failed', 'blank label throws data_rule_failed' );
    is( $blank_err->details->{rule_code}, 'blank', 'blank label rule_code is blank' );
};

# 2. Host-candidate evaluation: count, unique_by, deltas, label normalization
subtest 'host-candidate evaluation enforces count, unique_by, and normalization' => sub {
    my ( undef, $adapter ) = memory_sqlite();
    my $domain  = Selecto::Domain->parse( boxes_domain_spec() );
    my $engine  = Selecto::Engine->new( domain => $domain, adapter => $adapter );
    my $handler = Selecto::API::EngineHandler->new;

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

    my $one_res = $engine->evaluate_host_candidate(
        command   => $ins_cmd,
        candidate => { %{ $ins_cmd->assignments }, items => [ { sku => 'SKU-1' } ] },
    );
    is( $one_res->{schema}, 'selecto.rule_evaluation_result.v1', 'result uses selecto.rule_evaluation_result.v1' );
    is( $one_res->{disposition}, 'passed', 'insert with 1 item passes' );
    is( $one_res->{values}{label}, 'Crate Alpha', 'passing evaluation trims label like native execution' );

    my $four_err = caught( sub {
        $engine->evaluate_host_candidate(
            command   => $ins_cmd,
            candidate => {
                %{ $ins_cmd->assignments },
                items => [ { sku => 'SKU-1' }, { sku => 'SKU-2' }, { sku => 'SKU-3' }, { sku => 'SKU-4' } ],
            },
        );
    } );
    is( $four_err->details->{rule_code}, 'invalid_collection_count', '4 items fails invalid_collection_count' );

    my $dup_err = caught( sub {
        $engine->evaluate_host_candidate(
            command   => $ins_cmd,
            candidate => { %{ $ins_cmd->assignments }, items => [ { sku => 'SKU-1' }, { sku => 'SKU-1' } ] },
        );
    } );
    is( $dup_err->details->{rule_code}, 'duplicate_collection_value', 'duplicate SKU fails unique_by' );

    my %stored_box = ( id => 10, label => 'Crate Alpha' );
    my $upd_cmd    = $handler->write_command(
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
    is( $remove_last_err->details->{rule_code}, 'invalid_collection_count', 'removing last item fails invalid_collection_count' );

    my $replace_res = $engine->evaluate_host_candidate(
        command   => $upd_cmd,
        candidate => { %stored_box, %{ $upd_cmd->assignments }, items => [ { id => 101, box_id => 10, sku => 'SKU-2' } ] },
    );
    is( $replace_res->{disposition}, 'passed', 'removing all items and adding one passes' );
    is( $replace_res->{values}{label}, 'Crate Beta', 'update evaluation trims label' );
};

# 3. Security & refusal boundaries: forged/mutated/cross-domain commands, transaction/evidence stages
subtest 'security and stage boundaries' => sub {
    my ( undef, $adapter ) = memory_sqlite();
    my $domain = Selecto::Domain->parse( boxes_domain_spec() );
    my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter );

    my $forged = Selecto::Write::Command->new(
        operation   => 'insert',
        relation    => 'boxes',
        assignments => { label => 'Box' },
    );
    is( caught( sub {
        $engine->evaluate_host_candidate( command => $forged, candidate => { label => 'Box', items => [ { sku => 'A' } ] } );
    } )->code, 'invalid_write', 'forged command refused' );

    my $cmd = $engine->write_command( operation => 'insert', assignments => { label => 'Box' } );
    $cmd->{assignments}{label} = 'Mutated';
    is( caught( sub {
        $engine->evaluate_host_candidate( command => $cmd, candidate => { label => 'Mutated', items => [ { sku => 'A' } ] } );
    } )->code, 'invalid_write', 'mutated command refused' );

    my $other_domain = Selecto::Domain->parse( item_domain_spec() );
    my $other_engine = Selecto::Engine->new( domain => $other_domain, adapter => $adapter );
    my $other_cmd    = $other_engine->write_command( operation => 'insert', assignments => { box_id => 1, sku => 'A' } );
    is( caught( sub {
        $engine->evaluate_host_candidate( command => $other_cmd, candidate => { label => 'Box', items => [ { sku => 'A' } ] } );
    } )->code, 'invalid_write', 'command from another domain refused' );

    my $tx_domain = Selecto::Domain->parse( boxes_domain_spec(
        extra_rules => [ { id => 'label.tx_check', stage => 'transaction', prefix => 'BOX-' } ],
    ) );
    my $tx_engine = Selecto::Engine->new( domain => $tx_domain, adapter => $adapter );
    my $tx_cmd    = $tx_engine->write_command( operation => 'insert', assignments => { label => 'BOX-1' } );
    is_deeply( $tx_cmd->pending_rule_stages, [qw(candidate transaction)], 'pending_rule_stages lists candidate and transaction' );
    is( caught( sub {
        $tx_engine->evaluate_host_candidate( command => $tx_cmd, candidate => { label => 'BOX-1', items => [ { sku => 'A' } ] } );
    } )->code, 'required_data_rule_pending', 'transaction rule stays pending without in_transaction => 1' );
    is( $tx_engine->evaluate_host_candidate(
        command        => $tx_cmd,
        candidate      => { label => 'BOX-1', items => [ { sku => 'A' } ] },
        in_transaction => 1,
    )->{disposition}, 'passed', 'transaction rule passes with in_transaction => 1' );

    my $ev_domain = Selecto::Domain->parse( boxes_domain_spec(
        extra_rules => [ { id => 'label.ev_req', stage => 'evidence', nonblank => JSON::PP::true } ],
    ) );
    my $ev_engine = Selecto::Engine->new( domain => $ev_domain, adapter => $adapter );
    my $ev_cmd    = $ev_engine->write_command( operation => 'insert', assignments => { label => 'Box 1' } );
    is( caught( sub {
        $ev_engine->evaluate_host_candidate(
            command        => $ev_cmd,
            candidate      => { label => 'Box 1', items => [ { sku => 'A' } ] },
            in_transaction => 1,
        );
    } )->code, 'required_data_rule_pending', 'required evidence rule stays pending' );

    my $ev_adv_domain = Selecto::Domain->parse( boxes_domain_spec(
        extra_rules => [ { id => 'label.ev_adv', stage => 'evidence', enforcement => 'advisory', nonblank => JSON::PP::true } ],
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
};

subtest 'host candidate rechecks rules after later stage normalization' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN peer TEXT');
    my $raw = boxes_domain_spec(no_items_rules => 1);
    push @{$raw->{source}{field_order}}, 'peer';
    $raw->{source}{columns}{peer} = {type => 'string', write => ['insert']};
    $raw->{source}{rules} = {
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
    my $raw = boxes_domain_spec(no_items_rules => 1);
    push @{$raw->{source}{field_order}}, 'amount';
    $raw->{source}{columns}{amount} = {type => 'decimal', write => ['insert'], rules => [{gte => '0.1'}]};
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $command = $engine->write_command(operation => 'insert', assignments => {label => 'Box', amount => '0.25'});
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    ok(!$native, 'native graph admits the decimal');
    my $host;
    my $error = caught(sub { $host = $engine->evaluate_host_candidate(command => $command, candidate => {label => 'Box', amount => '0.25'}) });
    ok(!$error, 'host admits the same decimal') or diag "$error";
    is($host ? $host->{disposition} : undef, 'passed', 'decimal host result passes');
};

subtest 'untouched ungranted column is not normalized on unrelated update' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN peer TEXT');
    $dbh->do("INSERT INTO boxes (id, label, peer) VALUES (1, '  Stored Box  ', 'old')");
    my $raw = boxes_domain_spec(no_items_rules => 1);
    $raw->{source}{columns}{label}{write} = ['insert'];
    push @{$raw->{source}{field_order}}, 'peer';
    $raw->{source}{columns}{peer} = {type => 'string', write => ['update']};
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $command = $engine->write_command(operation => 'update', assignments => {peer => 'new'},
        filter => ['eq', 'id', 1], expected_count => 1);
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    ok(!$native, 'native graph leaves untouched ungranted column alone');
    is($dbh->selectrow_array('SELECT label FROM boxes WHERE id = 1'), '  Stored Box  ', 'untouched stored label is not normalized');
    my $res;
    my $host = caught(sub { $res = $engine->evaluate_host_candidate(command => $command,
        candidate => {id => 1, label => '  Stored Box  ', peer => 'new'}) });
    ok(!$host, 'host evaluation also leaves untouched ungranted column alone');
    is($res->{values}{label}, '  Stored Box  ', 'host candidate keeps untouched stored label unchanged');
};

subtest 'host normalization cannot rewrite the trusted scope' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    $dbh->do('ALTER TABLE boxes ADD COLUMN owner_id TEXT');
    my $raw = boxes_domain_spec(no_items_rules => 1);
    push @{$raw->{source}{field_order}}, 'owner_id';
    $raw->{source}{columns}{owner_id} = {type => 'string', normalize => ['lowercase'], rules => [{nonblank => JSON::PP::true}]};
    $raw->{source}{rows} = {tenant => 'owner_id'};
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter, scope => {tenant => 'ABC'});
    my $command = $engine->write_command(operation => 'insert', assignments => {label => 'Box'});
    my $native = caught(sub { $engine->execute_graph(Selecto::Write::Graph->new(nodes => [{id => 'root', command => $command}])) });
    is(ref($native) ? $native->code : "$native", 'tenant_mismatch', 'native graph refuses normalized scope widening');
    my $host = caught(sub { $engine->evaluate_host_candidate(command => $command,
        candidate => {label => 'Box', owner_id => 'ABC'}) });
    is(ref($host) ? $host->code : "$host", 'tenant_mismatch', 'host refuses the same normalized scope change');
    ok($command->has_pending_rules, 'evaluation does not turn the command into execution authority');
};

subtest 'INPUT conditions and messages match native writes in both forms' => sub {
    my ($dbh, $adapter) = memory_sqlite();
    my $raw = boxes_domain_spec(no_items_rules => 1);
    delete $raw->{source}{columns}{label}{normalize};
    delete $raw->{source}{columns}{label}{rules};
    $raw->{source}{rules} = {
        schema => 'selecto.data_rules.v1',
        definitions => {
            nonblank => {version => 1, test => {op => 'text.nonblank'}, message => {default => 'Label is required.'}},
            conditional => {version => 1, test => {op => 'value.eq', value => 'GOOD'}, message => {default => 'Conditional label refusal.'}},
        },
        normalizers => {},
        bindings => {
            nonblank => {subject => {scope => 'input', path => ['label']}, operations => ['insert'], rule => {id => 'nonblank', version => 1}},
            conditional => {subject => {scope => 'input', path => ['label']}, operations => ['insert'], rule => {id => 'conditional', version => 1}, condition => {op => 'value.eq', value => 'BAD'}},
        },
    };
    my $engine = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => $adapter);
    my $handler = Selecto::API::EngineHandler->new;
    for my $label ('BAD', '   ', 'GOOD') {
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
                ok(!$error, "$form admits INPUT");
                is($command->assignments->{label}, 'GOOD', "$form retains INPUT value");
                ok(!$command->has_pending_rules, "$form has no stored obligations for INPUT-only rules");
            }
        }
    }
};

done_testing;
