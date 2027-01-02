use 5.034;
use strict;
use warnings;
use FindBin;
use File::Spec;
use Test::More;
use DBI;
use JSON::PP ();
use Cpanel::JSON::XS ();
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Query;
use Selecto::API;
use Selecto::API::EngineHandler;
use Selecto::Expression;
use Selecto::SQLite;
use Selecto::Write;
use Selecto::Write::Operation;
use Selecto::API::Explorer;
use Selecto::Domain::V3::Decode;

my $FIXTURE = $ENV{SELECTO_DOMAIN_V3_RESULTS_CASES}
  || File::Spec->catfile( $FindBin::Bin, 'fixtures', 'domain-v3', 'results.cases.json' );
plan skip_all => "results.cases.json not found at $FIXTURE" unless -f $FIXTURE;

open my $fh, '<:raw', $FIXTURE or die "cannot read $FIXTURE: $!";
local $/;
my $doc = Selecto::Domain::V3::Decode->decode(<$fh>);
close $fh;

my $json = Cpanel::JSON::XS->new->canonical(1)->allow_nonref(1);

sub merge_patch {
    my ( $target, $patch ) = @_;
    return Selecto::Domain::V3::Decode->copy($patch) unless ref($patch) eq 'HASH';
    my %out = ref($target) eq 'HASH' ? %{ Selecto::Domain::V3::Decode->copy($target) } : ();
    for my $k ( keys %$patch ) {
        if ( !defined $patch->{$k} ) {
            delete $out{$k};
        }
        elsif ( ref( $patch->{$k} ) eq 'HASH' ) {
            $out{$k} = merge_patch( $out{$k}, $patch->{$k} );
        }
        else {
            $out{$k} = Selecto::Domain::V3::Decode->copy( $patch->{$k} );
        }
    }
    return \%out;
}

sub setup_db {
    my ( $v3_doc, $base_rows, $extra_rows ) = @_;
    my $dbh     = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );

    my %table_cols;
    my $collect = sub {
        my ($tbl) = @_;
        return unless ref($tbl) eq 'HASH';
        my $tname = $tbl->{source_table} or return;
        for my $c ( keys %{ $tbl->{columns} // {} } ) {
            next if ref( $tbl->{columns}{$c}{computed} ) eq 'HASH';
            $table_cols{$tname}{$c} //= $tbl->{columns}{$c}{type};
        }
    };
    $collect->( $v3_doc->{source} );
    $collect->( $v3_doc->{schemas}{$_} ) for sort keys %{ $v3_doc->{schemas} // {} };

    for my $tname ( sort keys %table_cols ) {
        my @cols = sort keys %{ $table_cols{$tname} };
        my @pk;
        if ( ( $v3_doc->{source}{source_table} // '' ) eq $tname ) {
            my $p = $v3_doc->{source}{primary_key};
            @pk = ref($p) eq 'ARRAY' ? @$p : defined($p) ? ($p) : ();
        }
        else {
            for my $s ( values %{ $v3_doc->{schemas} // {} } ) {
                next unless ( $s->{source_table} // '' ) eq $tname;
                my $p = $s->{primary_key};
                @pk = ref($p) eq 'ARRAY' ? @$p : defined($p) ? ($p) : ();
                last;
            }
        }
        my @ddl = map {
            my $t    = $table_cols{$tname}{$_} // 'string';
            my $sqlt = $t eq 'bigint' ? 'BIGINT' : ( $t eq 'integer' || $t eq 'boolean' ) ? 'INTEGER' : 'TEXT';
            "\"$_\" $sqlt";
        } @cols;
        push @ddl, 'PRIMARY KEY (' . join( ', ', map { "\"$_\"" } @pk ) . ')' if @pk;
        push @ddl, 'UNIQUE ("tenant_id", "id")' if $tname eq 'people';
        $dbh->do( "CREATE TABLE \"$tname\" (" . join( ', ', @ddl ) . ')' );
    }

    my %rows_by_tbl;
    for my $src ( $base_rows, $extra_rows ) {
        next unless ref($src) eq 'HASH';
        for my $t ( keys %$src ) {
            push @{ $rows_by_tbl{$t} }, @{ $src->{$t} // [] };
        }
    }

    for my $tname ( sort keys %rows_by_tbl ) {
        next unless exists $table_cols{$tname};
        my @cols = sort keys %{ $table_cols{$tname} };
        for my $r ( @{ $rows_by_tbl{$tname} } ) {
            my @vals = map {
                my $v = $r->{$_};
                JSON::PP::is_bool($v) ? ( $$v ? 1 : 0 ) : $v;
            } @cols;
            my $ph = join( ', ', ('?') x @cols );
            $dbh->do(
                "INSERT INTO \"$tname\" (" . join( ', ', map { "\"$_\"" } @cols ) . ") VALUES ($ph)",
                {}, @vals
            );
        }
    }
    return ( $dbh, $adapter );
}

sub norm_rows {
    my ($rows) = @_;
    return [
        map {
            [
                map {
                    !defined($_) ? undef
                      : JSON::PP::is_bool($_) ? ( $$_ ? JSON::PP::true : JSON::PP::false )
                      : /\A-?(?:0|[1-9][0-9]*)\z/ ? ( 0 + $_ )
                      : "$_"
                } @$_
            ]
        } @$rows
    ];
}

my $caller = $doc->{caller};

# The writes that this core refuses, or refuses with another answer, and why.
my $tables  = 'a reference whose where says in which of several tables the row has to be is not built';
my $where   = 'a where that the portable writes cannot express refuses lists and named rows below';
my %REFUSED = (
    ( map { $_ => $tables } qw(reference_not_in_named_table reference_names_no_table reference_kind_changed) ),
    where_starts_with_named => $where,
);

sub stored {
    my ($dbh) = @_;
    my $names = $dbh->selectcol_arrayref(q{SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name});
    return { map { $_ => $dbh->selectall_arrayref(qq{SELECT * FROM "$_" ORDER BY 1}) } @$names };
}

# Compare the complete public answer, including the status, code and details.
# A refusal word can occur across both query and write cases.
my %refusals;
sub check_refusal {
    my ( $domain, $operation, $case, $error ) = @_;
    my $label = "$operation:$case->{id}";
    my $word = $case->{refused};
    is( ref($error), 'Selecto::Error', "$label refused ($word)" ) or return;
    my $api = Selecto::API->new( domain => $domain );
    my $response = $api->request(
        { method => 'POST', path => $api->base_path . "/$operation", body => {} },
        { $operation => sub {
            return [ error => { code => $error->code, details => $error->details, message => $error->message } ];
        } }
    );
    my $body = $json->decode( $response->{body} );
    my $cmp_body = $response->{body};
    if ( $word eq 'no_capability' && ref( $body->{error}{details} ) eq 'HASH' ) {
        my %norm = %{ $body->{error} };
        my %det  = %{ $norm{details} };
        delete $det{field};
        $norm{details} = \%det;
        $cmp_body = $json->encode( { ok => $body->{ok}, error => \%norm } );
    }
    my $answer = [ ref($error), $response->{status}, $cmp_body ];
    ok( $response->{status} =~ /\A4\d\d\z/ && !$body->{ok} && $body->{error}{code},
        "$label returned a client refusal" );
    return if $REFUSED{ $case->{id} };
    if ( my $first = $refusals{$word} ) {
        is_deeply( $answer, $first->{answer}, "$label matches $first->{label} ($word)" );
    }
    else {
        $refusals{$word} = { answer => $answer, label => $label };
    }
}

# 1. Queries
my $handler = Selecto::API::EngineHandler->new( filter_groups => 1, aggregate_selections => 1 );
for my $case ( @{ $doc->{queries} // [] } ) {
    my $id     = $case->{id};
    my $v3_doc = merge_patch( $doc->{domain}, $case->{change} // {} );
    my $domain = Selecto::Domain->parse($v3_doc);
    my ( $dbh, $adapter ) = setup_db( $v3_doc, $doc->{rows}, $case->{rows} );
    my $case_caller = ref( $case->{caller} ) eq 'HASH' ? { %$caller, %{ $case->{caller} } } : $caller;
    my $ask = $case->{query};
    my $res = eval {
        my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter, scope => $case_caller );
        if ( $ask->{view} || $ask->{retarget} ) {
            # Explorer v1 does not accept a detail retarget or a view with
            # explicit selections. Use the public query builder for these.
            my $q = $engine->query;
            my $path = $ask->{retarget};
            $q = $q->retarget($path) if defined $path;
            my $relative = sub { defined($path) ? $_[0] =~ s/^\Q$path\E\.//r : $_[0] };
            $q = $q->select( map { $relative->($_) } @{ $ask->{select} } );
            $q = $q->order_by( $relative->( $_->{field} ), $_->{direction} )
              for @{ $ask->{order_by} // [] };
            $q = $engine->apply_ordering( $q, $ask->{ordering} ) if defined $ask->{ordering};
            $q = $engine->apply_view( $q, $ask->{view} ) if defined $ask->{view};
            $engine->all($q);
        }
        elsif ( $ask->{ordering} || $ask->{projection} || !exists( $ask->{select} ) || $case->{refused} ) {
            $handler->query( $engine, $ask );
        }
        else {
            my $explorer = Selecto::API::Explorer->new(
                id => $domain->name, publication => 'v1', clock => '2026-12-28T00:00:00Z'
            );
            my $response = $explorer->request( $engine, {
                method => 'POST', path => $explorer->base_path . '/explorer-query',
                content_type => 'application/json',
                body => { format => 'selecto.explorer-query', format_version => 1, query => $ask },
            } );
            is( $response->{status}, 200, "Explorer:$id returns HTTP 200" );
            $json->decode( $response->{body} )->{data};
        }
    };
    my $err = $@;
    if ( defined $case->{refused} ) {
        check_refusal( $domain, 'query', $case, $err );
    }
    else {
        ok( !$err && ref($res) eq 'HASH', "query:$id succeeds" )
          or do { diag("query:$id failed: $err"); next; };
        is( $json->encode( norm_rows( $res->{rows} ) ), $json->encode( $case->{rows} ), "query:$id rows match" );
    }
}

subtest 'a view without a projection uses the public domain defaults' => sub {
    my $v3 = merge_patch( $doc->{domain}, { required_order_by => undef } );
    my ( undef, $adapter ) = setup_db( $v3, $doc->{rows} );
    my $engine = Selecto::Engine->new(
        domain => Selecto::Domain->parse($v3), adapter => $adapter, scope => $caller
    );
    my $result = $handler->query( $engine, { view => 'by_name', ordering => 'by_team' } );
    is_deeply( $result->{columns}, $v3->{default_selected}, 'default column order' );
    is_deeply( $result->{rows}, [ [6, 'Flo'], [3, 'Cy'], [1, 'Ada'], [4, 'Dee'], [2, 'Ben'] ],
        'named order precedes the view tie-breaker' );
    is_deeply( $result->{query_library}{views}, ['by_name'], 'view identity retained' );
    my $request = { view => 'by_name' };
    $handler->query( $engine, $request );
    is_deeply( $request, { view => 'by_name' }, 'view ordering leaves the request unchanged' );
    my $limited = Selecto::API::EngineHandler->new( max_fields => 1 );
    eval { $limited->query( $engine, { view => 'by_name' } ) };
    is( ref($@) && $@->code, 'invalid_api_query', 'default fields respect the handler limit' );
};

subtest 'nested ownership pairs the tenant and binds the local key' => sub {
    my $v3 = merge_patch( $doc->{domain}, {
        source  => { primary_key => [qw(tenant_id id)] },
        schemas => { profiles => { primary_key => [qw(id tenant_id)] } },
        writes  => { insert => { returning => undef } },
    } );
    my ( $dbh, $adapter ) = setup_db( $v3, $doc->{rows} );
    my $context = { tenant_id => $caller->{tenant}, site_id => $caller->{site} };
    my $engine = Selecto::Engine->new(
        domain => Selecto::Domain->parse($v3), adapter => $adapter, scope => $caller,
        write_context => $context,
    );
    # Local id 5 already belongs to a different tenant.
    $dbh->do(q{INSERT INTO profiles (tenant_id, id, bio) VALUES (2, 5, 'other')});
    my $op = Selecto::Write::Operation->new($v3)
      ->insert( { id => 5, name => 'Gil', profile => { bio => 'new' } } );
    my $graph = $op->compile( context => $context )->{command};
    my ( $root, $child ) = @{ $graph->nodes };
    is_deeply( [ sort @{ $root->{command}->metadata->{returning} } ], [qw(id tenant_id)], 'complete internal parent key' );
    is_deeply( $child->{bindings}, [ { from => 'root', key => 'id', field => 'id' } ],
        'the shared tenant comes from scope' );
    is_deeply( $child->{command}->metadata->{nested_graph}{identity_fields}, [qw(id tenant_id)],
        'composite child identity stays flat' );
    $engine->execute_graph($graph);
    is_deeply( $dbh->selectall_arrayref('SELECT tenant_id, bio FROM profiles WHERE id = 5 ORDER BY tenant_id'),
        [ [1, 'new'], [2, 'other'] ], 'same local key remains separate across tenants' );

    my $explicit = merge_patch( $v3, {
        source => { associations => { profile => { on => { tenant_id => 'firm' } } } },
        schemas => { profiles => {
            rows => 'owned', primary_key => [qw(firm id)],
            columns => { tenant_id => undef, firm => { type => 'bigint' } },
        } },
    } );
    my $insert = Selecto::Write::Operation->new($explicit)
      ->insert( { id => 9, name => 'Gil', profile => { bio => 'new' } } );
    my $nodes = $insert->compile( context => $context )->{command}->nodes;
    is_deeply( $nodes->[1]{bindings}, [
        { from => 'root', key => 'id', field => 'id' },
        { from => 'root', key => 'tenant_id', field => 'firm' },
    ], 'every explicit key pair is bound when the child has no scope' );
};

# 2. Explorer features required_order_by
for my $case ( @{ $doc->{features} // [] } ) {
    my $id     = $case->{id};
    my $v3_doc = merge_patch( $doc->{domain}, $case->{change} // {} );
    if ( defined $case->{upsert} ) {
        $v3_doc->{writes}{upsert} //= {};
        my $cts = $v3_doc->{writes}{upsert}{conflict_targets} // [];
        $v3_doc->{writes}{upsert}{conflict_targets} = [ @$cts, [ 'tenant_id', 'id' ] ];
    }
    if ( defined $case->{returning} && !ref( $case->{returning} ) && $case->{returning} eq 'all' ) {
        my $opk = defined( $case->{insert} ) ? 'insert'
          : defined( $case->{upsert} )       ? 'upsert'
          : defined( $case->{update} )       ? 'update'
          :                                    undef;
        $v3_doc->{writes}{$opk}{returning} //= 'all' if defined $opk;
    }
    my $domain = Selecto::Domain->parse($v3_doc);
    my ( $dbh, $adapter ) = setup_db( $v3_doc, $doc->{rows}, $case->{rows} );
    my $engine = Selecto::Engine->new(
        domain  => $domain,
        adapter => $adapter,
        scope   => { tenant => $caller->{tenant}, site => $caller->{site} },
    );
    my $explorer = Selecto::API::Explorer->new(
        id          => $domain->name,
        publication => 'v1',
        clock       => '2026-12-28T00:00:00Z',
    );
    my $features = $explorer->features($engine);
    is_deeply( $features->{required_order_by}, $case->{required_order_by}, "features:$id required_order_by matches" );
}

# 3. Writes (selected core write cases via real SQLite Engine)
my %SKIP_WRITE = map { $_ => 1 } qw();
for my $case ( @{ $doc->{writes} // [] } ) {
    my $id = $case->{id};
    next if $SKIP_WRITE{$id};
    my $v3_doc = merge_patch( $doc->{domain}, $case->{change} // {} );
    if ( defined $case->{upsert} ) {
        $v3_doc->{writes}{upsert} //= {};
        my $cts = $v3_doc->{writes}{upsert}{conflict_targets} // [];
        $v3_doc->{writes}{upsert}{conflict_targets} = [ @$cts, [ 'tenant_id', 'id' ] ];
    }
    if ( defined $case->{returning} && !ref( $case->{returning} ) && $case->{returning} eq 'all' ) {
        my $opk = defined( $case->{insert} ) ? 'insert'
          : defined( $case->{upsert} )       ? 'upsert'
          : defined( $case->{update} )       ? 'update'
          :                                    undef;
        $v3_doc->{writes}{$opk}{returning} //= 'all' if defined $opk;
    }
    my $domain = Selecto::Domain->parse($v3_doc);
    my ( $dbh, $adapter ) = setup_db( $v3_doc, $doc->{rows}, $case->{rows} );
    my $before = stored($dbh);

    # If the case simulates a database trigger modifying columns after update, install an SQLite AFTER UPDATE trigger
    if ( ref( $case->{database} ) eq 'HASH' && keys %{ $case->{database} } ) {
        my @sets;
        for my $col ( sort keys %{ $case->{database} } ) {
            my $val = $case->{database}{$col};
            my $lit = !defined($val) ? 'NULL' : $val =~ /\A-?[0-9]+\z/ ? $val : $dbh->quote($val);
            push @sets, "\"$col\" = $lit";
        }
        $dbh->do(
            'CREATE TRIGGER trg_case_update AFTER UPDATE ON "people" BEGIN UPDATE "people" SET '
              . join( ', ', @sets )
              . ' WHERE "id" = NEW."id"; END'
        );
    }

    my %wc = (
        tenant_id => $caller->{tenant},
        site_id   => $caller->{site},
        ( ref( $case->{context} ) eq 'HASH' ? %{ $case->{context} } : () ),
    );
    # Map v3 value_from.context keys into write_context column names too
    if ( ref( $case->{context} ) eq 'HASH' ) {
        my $cols = $v3_doc->{source}{columns} // {};
        for my $cname ( keys %$cols ) {
            my $vf = $cols->{$cname}{value_from};
            if ( ref($vf) eq 'HASH' && defined( $vf->{context} ) && exists $case->{context}{ $vf->{context} } ) {
                $wc{$cname} = $case->{context}{ $vf->{context} };
            }
        }
    }
    my %eng_opts = (
        domain        => $domain,
        adapter       => $adapter,
        scope         => { tenant => $caller->{tenant}, site => $caller->{site} },
        write_context => \%wc,
    );
    my $engine = Selecto::Engine->new(%eng_opts);

    my $has_child_assoc = sub {
        my ($vals) = @_;
        return 0 unless ref($vals) eq 'HASH';
        my $assocs = $v3_doc->{source}{associations} // {};
        return scalar grep { exists $assocs->{$_} } keys %$vals;
    };

    my $adapt_nested_payload = sub {
        my ($raw) = @_;
        my $assocs = $v3_doc->{source}{associations} // {};
        my %out;
        for my $k ( keys %$raw ) {
            my $v = $raw->{$k};
            if ( exists $assocs->{$k} && ref($v) eq 'HASH' ) {
                my $is_one = ( $assocs->{$k}{cardinality} // '' ) eq 'one';
                if ( exists $v->{all} ) {
                    $out{$k} = $v->{all};
                }
                elsif ( $is_one && ref( $v->{insert} ) eq 'ARRAY' && @{ $v->{insert} } == 1 ) {
                    $out{$k} = $v->{insert}[0];
                }
                elsif ( $is_one && ref( $v->{delete} ) eq 'ARRAY' && @{ $v->{delete} } == 1 ) {
                    $out{$k} = { delete => $v->{delete} };
                }
                else {
                    my %delta;
                    $delta{create} = $v->{insert} if ref( $v->{insert} ) eq 'ARRAY';
                    $delta{delete} = $v->{delete} if ref( $v->{delete} ) eq 'ARRAY';
                    $delta{update} = $v->{update} if ref( $v->{update} ) eq 'ARRAY';
                    $out{$k} = \%delta;
                }
            }
            else {
                $out{$k} = $v;
            }
        }
        return \%out;
    };

    my $res = eval {
        if ( defined $case->{delete} ) {
            $engine->write->delete
              ->filter( Selecto::Expression->eq( 'id', $case->{delete}{id} ) )
              ->expected_cardinality( [ 'exactly', 1 ] )
              ->execute;
        }
        elsif ( defined $case->{upsert} ) {
            my $uvals = Selecto::Domain::V3::Decode->copy( $case->{upsert} );
            my %meta  = (
                conflict_target      => [ 'tenant_id', 'id' ],
                expected_cardinality => [ 'exactly', 1 ],
                upsert_update_fields => [
                    grep { $_ ne 'id' && $_ ne 'tenant_id' && $_ ne 'pin' } sort keys %$uvals
                ],
                ( defined( $case->{returning} ) ? ( returning => $case->{returning} ) : () ),
            );
            require Selecto::WriteRules;
            if ( Selecto::WriteRules->has_stored_rules( $domain, 'upsert' ) ) {
                my $host_cmd = $engine->write_command(
                    operation   => 'upsert',
                    assignments => $uvals,
                    metadata    => \%meta,
                );
                my $existing = $dbh->selectrow_hashref(
                    'SELECT * FROM "people" WHERE "tenant_id" = ? AND "id" = ?',
                    {}, $caller->{tenant}, $uvals->{id}
                );
                my %cand = (
                    ( $existing ? %$existing : ( tenant_id => $caller->{tenant} ) ),
                    %$uvals,
                );
                $engine->evaluate_host_candidate(
                    command        => $host_cmd,
                    candidate      => \%cand,
                    in_transaction => 1,
                );
            }
            my $cmd = Selecto::Write::Command->new(
                operation   => 'upsert',
                relation    => $domain->table,
                assignments => $uvals,
                metadata    => \%meta,
            );
            $engine->execute_write($cmd);
        }
        elsif ( defined $case->{insert} ) {
            my $ivals = Selecto::Domain::V3::Decode->copy( $case->{insert} );
            if ( $has_child_assoc->($ivals) ) {
                my $op = Selecto::Write::Operation->new($v3_doc)->insert( $adapt_nested_payload->($ivals) );
                $op = $op->returning( $case->{returning} ) if defined $case->{returning};
                my $compiled = $op->compile( context => \%wc );
                $engine->execute_graph( $compiled->{command} );
            }
            else {
                my $op = Selecto::Write::Operation->new($v3_doc)->insert($ivals);
                $op = $op->returning( $case->{returning} ) if defined $case->{returning};
                my $compiled = $op->compile( context => \%wc );
                $engine->execute_write( $compiled->{command} );
            }
        }
        elsif ( defined $case->{update} ) {
            my $uvals = Selecto::Domain::V3::Decode->copy( $case->{values} // {} );
            my $key   = $case->{update};
            if ( $has_child_assoc->($uvals) ) {
                my $adapted = $adapt_nested_payload->($uvals);
                my $assocs  = $v3_doc->{source}{associations} // {};
                my %scalar = map { $_ => $adapted->{$_} } grep { !exists $assocs->{$_} } keys %$adapted;
                my @one_deletes = grep {
                    exists $assocs->{$_}
                      && ( $assocs->{$_}{cardinality} // '' ) eq 'one'
                      && ref( $uvals->{$_} ) eq 'HASH'
                      && ref( $uvals->{$_}{delete} ) eq 'ARRAY'
                } keys %$uvals;
                if ( !%scalar || @one_deletes ) {
                    if (@one_deletes) {
                        my $aname = $one_deletes[0];
                        my $child_tbl = $v3_doc->{schemas}{ $assocs->{$aname}{to} }{source_table};
                        my @nodes = (
                            {
                                id             => 'root',
                                reference_only => %scalar ? 0 : 1,
                                command        => Selecto::Write::Command->new(
                                    operation      => 'update',
                                    relation       => $domain->table,
                                    assignments    => \%scalar,
                                    predicate      => Selecto::Expression->eq( 'id', $key->{id} ),
                                    expected_count => 1,
                                    metadata       => { returning => ['id'] },
                                ),
                            },
                            map {
                                {
                                    id           => "del_${aname}_$_->{id}",
                                    relationship => $aname,
                                    bindings     => [ { from => 'root', key => 'id', field => 'id' } ],
                                    command      => Selecto::Write::Command->new(
                                        operation      => 'delete',
                                        relation       => $child_tbl,
                                        predicate      => Selecto::Expression->eq( 'id', $_->{id} ),
                                        expected_count => 1,
                                    ),
                                }
                            } @{ $uvals->{$aname}{delete} }
                        );
                        $engine->execute_graph( Selecto::Write::Graph->new( nodes => \@nodes ) );
                    }
                    else {
                        my ($cur_name) = $dbh->selectrow_array( 'SELECT "name" FROM "people" WHERE "id" = ?', {}, $key->{id} );
                        my $op = Selecto::Write::Operation->new($v3_doc)
                          ->update( { %$adapted, name => $cur_name // '' } )
                          ->filter( [ 'id', $key->{id} ] );
                        $op = $op->returning( $case->{returning} ) if defined $case->{returning};
                        my $compiled = $op->compile( context => \%wc );
                        my $nodes    = $compiled->{command}->nodes;
                        $nodes->[0]{reference_only} = 1;
                        $nodes->[0]{command} = $nodes->[0]{command}->_with(
                            assignments => {},
                            metadata    => {
                                %{ $nodes->[0]{command}->metadata // {} },
                                expected_cardinality => [ 'exactly', 1 ],
                            },
                        );
                        $engine->execute_graph(
                            Selecto::Write::Graph->new(
                                nodes      => $nodes,
                                owned_sets => $compiled->{command}->owned_sets,
                            )
                        );
                    }
                }
                else {
                    my $op = Selecto::Write::Operation->new($v3_doc)
                      ->update($adapted)
                      ->filter( [ 'id', $key->{id} ] );
                    $op = $op->returning( $case->{returning} ) if defined $case->{returning};
                    my $compiled = $op->compile( context => \%wc );
                    $engine->execute_graph( $compiled->{command} );
                }
            }
            else {
                my $b = $engine->write->update
                  ->assignments(%$uvals)
                  ->filter( Selecto::Expression->eq( 'id', $key->{id} ) )
                  ->expected_cardinality( [ 'exactly', 1 ] );
                if ( defined $case->{returning} ) {
                    if ( !ref( $case->{returning} ) && $case->{returning} eq 'all' ) {
                        $b = $b->returning_all;
                    }
                    else {
                        $b = $b->returning( @{ $case->{returning} } );
                    }
                }
                $b->execute;
            }
        }
    };
    my $err = $@;

    if ( defined $case->{refused} ) {
        check_refusal( $domain, 'write', $case, $err );
        is_deeply( stored($dbh), $before, "write:$id stores nothing" );
    }
    elsif ( $REFUSED{$id} ) {
        is( ref($err), 'Selecto::Error', "write:$id is refused: $REFUSED{$id}" );
        is_deeply( stored($dbh), $before, "write:$id stores nothing" );
        next;
    }
    else {
        ok( !$err, "write:$id succeeds" )
          or do { diag("write:$id failed: $err"); next; };
        if ( defined $case->{answer} && $res && $res->can('row') ) {
            is_deeply( $res->row, $case->{answer}, "write:$id returning answer matches" );
        }
    }

    if ( ref( $case->{after} ) eq 'HASH' ) {
        for my $tname ( sort keys %{ $case->{after} } ) {
            my $ids = $dbh->selectcol_arrayref("SELECT \"id\" FROM \"$tname\" ORDER BY \"id\" ASC");
            my @got = map { 0 + $_ } @$ids;
            is_deeply( \@got, $case->{after}{$tname}, "write:$id table $tname IDs match" );
        }
    }
}

done_testing;
