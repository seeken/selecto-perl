use 5.034;
use strict;
use warnings;
use FindBin;
use File::Spec;
use Test::More;
use DBI        ();
use JSON::PP   ();
use Scalar::Util qw(blessed);
use Selecto::API                ();
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Domain::V3::Decode ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::SQLite             ();

my $FIX_DIR = File::Spec->catdir( $FindBin::Bin, 'fixtures', 'write' );

sub load_fixture {
    my ($name) = @_;
    my $path = File::Spec->catfile( $FIX_DIR, $name );
    open my $fh, '<:raw', $path or die "cannot read $path: $!";
    local $/;
    my $doc = Selecto::Domain::V3::Decode->decode(<$fh>);
    close $fh;
    return $doc;
}

sub setup_db {
    my ($doc) = @_;
    my $v3_doc = $doc->{domain};
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my $adapter = Selecto::SQLite->new( dbh => $dbh );

    my %table_cols;
    my %table_pk;
    my %table_uniq;
    my $collect = sub {
        my ($tbl) = @_;
        return unless ref($tbl) eq 'HASH';
        my $tname = $tbl->{source_table} or return;
        for my $c ( keys %{ $tbl->{columns} // {} } ) {
            next if ref( $tbl->{columns}{$c}{computed} ) eq 'HASH';
            $table_cols{$tname}{$c} //= $tbl->{columns}{$c}{type};
        }
        if ( defined $tbl->{primary_key} && !$table_pk{$tname} ) {
            my $p = $tbl->{primary_key};
            $table_pk{$tname} = ref($p) eq 'ARRAY' ? $p : [$p];
        }
        if ( ref( $tbl->{unique_keys} ) eq 'HASH' ) {
            for my $uname ( sort keys %{ $tbl->{unique_keys} } ) {
                my $ucols = $tbl->{unique_keys}{$uname};
                next unless ref($ucols) eq 'ARRAY' && @$ucols;
                $table_uniq{$tname}{$uname} = $ucols;
            }
        }
    };
    $collect->( $v3_doc->{source} );
    $collect->( $v3_doc->{schemas}{$_} ) for sort keys %{ $v3_doc->{schemas} // {} };
    if (   ref( $v3_doc->{writes} ) eq 'HASH'
        && ref( $v3_doc->{writes}{upsert} ) eq 'HASH'
        && ref( $v3_doc->{writes}{upsert}{conflict_targets} ) eq 'ARRAY' )
    {
        my $tname = $v3_doc->{source}{source_table};
        my $rows  = $v3_doc->{source}{rows};
        my $tcol  = ref($rows) eq 'HASH' && defined( $rows->{tenant} ) && !ref( $rows->{tenant} )
          ? $rows->{tenant}
          : undef;
        my $idx = 0;
        for my $ct ( @{ $v3_doc->{writes}{upsert}{conflict_targets} } ) {
            next unless ref($ct) eq 'ARRAY' && @$ct;
            my @cols = @$ct;
            unshift @cols, $tcol
              if defined($tcol) && !grep { $_ eq $tcol } @cols;
            $table_uniq{$tname}{ 'ct_' . ++$idx } = \@cols;
        }
    }

    for my $tname ( sort keys %table_cols ) {
        my @cols = sort keys %{ $table_cols{$tname} };
        my $pk   = $table_pk{$tname} // [];
        my $single_int_pk =
          @$pk == 1
          && ( $table_cols{$tname}{ $pk->[0] } // '' ) =~ /\A(?:integer|bigint)\z/
          ? $pk->[0]
          : undef;
        my @ddl = map {
            my $t = $table_cols{$tname}{$_} // 'string';
            if ( defined($single_int_pk) && $_ eq $single_int_pk ) {
                "\"$_\" INTEGER PRIMARY KEY";
            }
            else {
                my $sqlt =
                    $t eq 'bigint'                              ? 'BIGINT'
                  : ( $t eq 'integer' || $t eq 'boolean' )      ? 'INTEGER'
                  : $t eq 'decimal'                             ? 'NUMERIC'
                  :                                               'TEXT';
                "\"$_\" $sqlt";
            }
        } @cols;
        push @ddl, 'PRIMARY KEY (' . join( ', ', map { "\"$_\"" } @$pk ) . ')'
          if @$pk && !defined($single_int_pk);
        $dbh->do( "CREATE TABLE \"$tname\" (" . join( ', ', @ddl ) . ')' );
        for my $uname ( sort keys %{ $table_uniq{$tname} // {} } ) {
            my $ucols = join( ', ', map { "\"$_\"" } @{ $table_uniq{$tname}{$uname} } );
            $dbh->do( "CREATE UNIQUE INDEX \"uniq_${tname}_${uname}\" ON \"$tname\" ($ucols)" );
        }
    }

    for my $tname ( sort keys %{ $doc->{rows} // {} } ) {
        next unless exists $table_cols{$tname};
        my @cols = sort keys %{ $table_cols{$tname} };
        for my $r ( @{ $doc->{rows}{$tname} // [] } ) {
            my @vals = map {
                my $v = $r->{$_};
                JSON::PP::is_bool($v) ? ( $$v ? 1 : 0 ) : ref($v) ? JSON::PP->new->canonical->encode($v) : $v;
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

# 1. Verify all three remote_write.v1 protocol fixtures parse cleanly as Domain v3
for my $fn (qw(write.cases.json host.cases.json limits.cases.json)) {
    my $doc = load_fixture($fn);
    my $dom = Selecto::Domain->parse( $doc->{domain} );
    isa_ok( $dom, 'Selecto::Domain', "$fn domain parses cleanly as Domain v3" );
    ok( scalar( @{ $doc->{cases} // [] } ) > 0, "$fn has cases (" . scalar( @{ $doc->{cases} // [] } ) . ')' );
}

# 2. Run core scalar & action cases from limits.cases.json against live SQLite
subtest 'limits.cases.json core write & action limit enforcement' => sub {
    my $doc     = load_fixture('limits.cases.json');
    my $domain  = Selecto::Domain->parse( $doc->{domain} );
    my $handler = Selecto::API::EngineHandler->new;
    my $ran     = 0;

    for my $case ( @{ $doc->{cases} // [] } ) {
        next if $case->{without} || $case->{command};
        my $caller = $doc->{callers}{ $case->{caller} } // {};
        my $to     = $case->{to} // '';
        my $req    = $case->{request} // {};

        # Scalar /write cases (excluding nested child writes & multi-level features)
        if ( $to eq 'write' ) {
            my $assign = $req->{assignments} // {};
            next if grep { ref( $assign->{$_} ) } keys %$assign;
            my ( $dbh, $adapter ) = setup_db($doc);
            my $eng = Selecto::Engine->new(
                domain        => $domain,
                adapter       => $adapter,
                scope         => { tenant => $caller->{tenant} },
                context       => { actor => $caller->{user} },
                write_context => { tenant_id => $caller->{tenant}, actor => $caller->{user} },
            );
            my $res = eval { $handler->write( $eng, Selecto::Domain::V3::Decode->copy($req) ) };
            my $err = $@;
            $ran++;
            if ( $case->{error} ) {
                ok( $err && blessed($err) && $err->isa('Selecto::Error'), "limits:$case->{id} refused ($case->{error})" )
                  or diag("limits:$case->{id} unexpectedly succeeded");
                if ( $case->{error} eq 'cardinality_mismatch' ) {
                    is( $err->code, 'cardinality_mismatch', "limits:$case->{id} returns cardinality_mismatch" );
                }
            }
            else {
                ok( !$err && ref($res) eq 'HASH', "limits:$case->{id} succeeds" )
                  or diag("limits:$case->{id} failed: $err");
            }
        }
        elsif ( $to =~ m{\Aactions/([A-Za-z0-9_]+)\z} ) {
            my $aid = $1;
            my $act = $doc->{domain}{actions}{$aid} or next;
            next if $act->{host} || $act->{events} || $act->{cases} || $req->{groups};
            my $inputs = $req->{inputs} // {};
            next if grep { ref( $inputs->{$_} ) } keys %$inputs;
            my ( $dbh, $adapter ) = setup_db($doc);
            my $eng = Selecto::Engine->new(
                domain        => $domain,
                adapter       => $adapter,
                scope         => { tenant => $caller->{tenant} },
                context       => { actor => $caller->{user} },
                write_context => { tenant_id => $caller->{tenant}, actor => $caller->{user} },
            );
            my $target;
            if ( ref( $req->{targets} ) eq 'ARRAY' && @{ $req->{targets} } == 1 ) {
                $target = $req->{targets}[0]{id};
            }
            elsif ( ref( $req->{targets} ) eq 'ARRAY' && @{ $req->{targets} } > 1 ) {
                $target = { ids => [ map { $_->{id} } @{ $req->{targets} } ] };
            }
            my $res = eval {
                my $plan = $eng->plan_action(
                    {
                        action => $aid,
                        ( defined($target) ? ( target => $target ) : () ),
                        inputs => Selecto::Domain::V3::Decode->copy($inputs),
                    }
                );
                $eng->execute_action($plan);
            };
            my $err = $@;
            $ran++;
            if ( $case->{error} ) {
                ok( $err && blessed($err) && $err->isa('Selecto::Error'), "limits:$case->{id} refused ($case->{error})" )
                  or diag("limits:$case->{id} unexpectedly succeeded");
            }
            else {
                ok( !$err && ref($res) eq 'HASH', "limits:$case->{id} succeeds" )
                  or diag("limits:$case->{id} failed: $err");
            }
        }
    }
    cmp_ok( $ran, '>=', 35, "executed $ran live SQLite cases from limits.cases.json" );
};

# 3. Run core scalar & write-filter cases from write.cases.json against live SQLite
subtest 'write.cases.json core write, filter-group, tenant, fill, transition & returning conformance' => sub {
    my $doc     = load_fixture('write.cases.json');
    my $wdom    = Selecto::Domain::V3::Decode->copy( $doc->{domain} );
    if (   ref( $wdom->{writes} ) eq 'HASH'
        && ref( $wdom->{writes}{update} ) eq 'HASH'
        && $wdom->{writes}{update}{bulk}
        && !exists $wdom->{writes}{update}{expected_cardinality} )
    {
        $wdom->{writes}{update}{expected_cardinality} = [ 'at_most', 100 ];
    }
    my $domain  = Selecto::Domain->parse($wdom);
    my $handler = Selecto::API::EngineHandler->new;
    my $ran     = 0;

    my %SKIP = map { $_ => 1 } qw(
      return_computed return_computed_update
      upsert_new upsert_exists upsert_fill_same upsert_fill_different
      upsert_fill_write_only_same upsert_fill_write_only_different
      upsert_update_only_column upsert_leaves upsert_required_missing
      upsert_conflict_not_declared upsert_tenant_mismatch upsert_reference_missing
      upsert_duplicate_row upsert_same_key_twice
    );

    for my $case ( @{ $doc->{cases} // [] } ) {
        next unless ( $case->{to} // '' ) eq 'write';
        next if $case->{first} || $case->{revision} || $case->{revisions} || $case->{if_match} || $case->{without};
        next if $SKIP{ $case->{id} };
        my $caller = $doc->{callers}{ $case->{caller} } // {};
        next if $caller->{read_only} || $caller->{fields} || $caller->{max_rows} || $caller->{filters} || !defined $caller->{tenant};
        my $req = $case->{request} // {};
        next if exists( $req->{retry_key} ) || ( $req->{operation} // '' ) eq 'upsert';
        my $assign = $req->{assignments} // {};
        next if grep { ref( $assign->{$_} ) && !JSON::PP::is_bool( $assign->{$_} ) } keys %$assign;

        my ( $dbh, $adapter ) = setup_db($doc);
        my $caps = ref( $caller->{capabilities} ) eq 'ARRAY' ? $caller->{capabilities} : [];
        my $dom_for_caller = @$caps ? $domain->with_capabilities($caps) : $domain;
        my $eng = Selecto::Engine->new(
            domain        => $dom_for_caller,
            adapter       => $adapter,
            scope         => { tenant => $caller->{tenant} },
            context       => { actor => $caller->{user} },
            write_context => { tenant_id => $caller->{tenant}, actor => $caller->{user} },
        );
        my $res = eval { $handler->write( $eng, Selecto::Domain::V3::Decode->copy($req) ) };
        my $err = $@;
        $ran++;
        if ( $case->{error} ) {
            ok( $err && blessed($err) && $err->isa('Selecto::Error'), "write:$case->{id} refused ($case->{error})" )
              or diag("write:$case->{id} unexpectedly succeeded");
        }
        else {
            ok( !$err && ref($res) eq 'HASH', "write:$case->{id} succeeds" )
              or diag("write:$case->{id} failed: $err");
            if ( !$err && ref( $case->{data} ) eq 'HASH' && defined $case->{data}{affected_rows} ) {
                is( $res->{affected_rows}, $case->{data}{affected_rows}, "write:$case->{id} affected_rows matches" );
            }
        }
    }
    cmp_ok( $ran, '>=', 40, "executed $ran live SQLite write cases from write.cases.json" );
};

# 4. Run host command, events & refusal cases against host.cases.json domain
subtest 'host.cases.json host command, events & refusal execution' => sub {
    my $doc    = load_fixture('host.cases.json');
    my $domain = Selecto::Domain->parse( $doc->{domain} );

    my ( $dbh, $adapter ) = setup_db($doc);
    my @seen_commands;
    my @seen_events;
    my $eng = Selecto::Engine->new(
        domain        => $domain,
        adapter       => $adapter,
        scope         => { tenant => 1 },
        context       => { actor => 'u1' },
        write_context => { tenant_id => 1, actor => 'u1' },
        command_handler => sub {
            my ( $e, $req ) = @_;
            push @seen_commands, $req;
            my $cmd_name = ( $req->{host} // {} )->{command} // '';
            if ( $cmd_name eq 'orders.print' ) {
                return {
                    operation     => 'command',
                    affected_rows => defined( $req->{target} ) ? 1 : 0,
                };
            }
            if ( $cmd_name eq 'orders.book' ) {
                $dbh->do(
                    'INSERT INTO orders (id, tenant_id, customer_id, number, kind, status, archived) VALUES (99, 1, 1, ?, "sale", "open", 0)',
                    {}, $req->{inputs}{number}
                );
                return {
                    operation     => 'insert',
                    affected_rows => 1,
                    values        => { id => 99, number => $req->{inputs}{number} },
                };
            }
            return { operation => 'command', affected_rows => 0 };
        },
        event_handler => sub {
            my ( $e, $req ) = @_;
            push @seen_events, $req;
            if ( ( $req->{inputs}{sku} // '' ) eq 'OLD-SKU' ) {
                # Mutate inside tx to prove rollback on refusal
                $dbh->do('UPDATE orders SET status = "closed" WHERE id = 12');
                return { refuse => 'not_available' };
            }
            return {
                operation     => 'events',
                affected_rows => 1,
                events        => ['substitution_proposed'],
            };
        },
    );

    my $print_plan = $eng->plan_action(
        { action => 'print', target => 12, inputs => { copies => 2 } }
    );
    my $print_res = $eng->execute_action($print_plan);
    is( $print_res->{result}{outcome}{operation}, 'command', 'host print action runs via command_handler' );
    is( $seen_commands[0]{host}{command}, 'orders.print', 'command_handler received host.command' );
    is( $seen_commands[0]{inputs}{copies}, 2, 'command_handler received action inputs' );

    my $book_plan = $eng->plan_action(
        { action => 'book', inputs => { number => 'BOOK-99' } }
    );
    my $book_res = $eng->execute_action($book_plan);
    is( $book_res->{result}{outcome}{values}{id}, 99, 'targetless host command action inserts in DB transaction' );

    my $ev_ok_plan = $eng->plan_action(
        { action => 'propose', target => 12, inputs => { sku => 'NEW-SKU' } }
    );
    my $ev_ok_res = $eng->execute_action($ev_ok_plan);
    is( $ev_ok_res->{result}{outcome}{operation}, 'events', 'events action runs via event_handler' );

    my $ev_ref_plan = $eng->plan_action(
        { action => 'propose', target => 12, inputs => { sku => 'OLD-SKU' } }
    );
    my $ref_err = do { eval { $eng->execute_action($ev_ref_plan) }; $@ };
    ok( blessed($ref_err) && $ref_err->isa('Selecto::Error'), 'declared refusal throws Selecto::Error' );
    is( $ref_err->code, 'action_refused', 'declared refusal code is action_refused' );
    is( $ref_err->details->{reason}, 'not_available', 'refusal reason preserved' );
    is( $ref_err->message, 'This article is not sold any more.', 'refusal message comes from domain declaration' );
    my ($status_after) = $dbh->selectrow_array('SELECT status FROM orders WHERE id = 12');
    is( $status_after, 'open', 'transaction rolled back on action_refused' );
};

done_testing;
