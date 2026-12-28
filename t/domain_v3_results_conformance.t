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
use Selecto::QueryLibrary;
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

# 1. Queries
for my $case ( @{ $doc->{queries} // [] } ) {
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

    my $ask = $case->{query};
    my $res = eval {
        my $q = Selecto::Query->new;
        my $retarget = $ask->{retarget};
        $q = $q->retarget($retarget) if defined $retarget && length $retarget;

        my $strip_retarget = sub {
            my ($f) = @_;
            return $f unless defined $retarget && length $retarget;
            my $pfx = "$retarget.";
            return index( $f, $pfx ) == 0 ? substr( $f, length($pfx) ) : $f;
        };

        my %agg_aliases;
        if ( ref( $ask->{select} ) eq 'ARRAY' ) {
            my @sels;
            for my $entry ( @{ $ask->{select} } ) {
                if ( !ref($entry) ) {
                    push @sels, $strip_retarget->($entry);
                }
                elsif ( ref($entry) eq 'HASH' ) {
                    my $fn    = $entry->{fn} // $entry->{aggregate};
                    my $field = $entry->{field};
                    my $alias = $entry->{alias};
                    my $base_expr =
                        $fn eq 'count' && !defined($field) ? Selecto::Expression->count
                      : $fn eq 'count'                     ? Selecto::Expression->count_field( $strip_retarget->($field) )
                      : $fn eq 'sum'                       ? Selecto::Expression->sum( $strip_retarget->($field) )
                      : die "unsupported aggregate $fn";
                    $agg_aliases{$alias} = $base_expr if defined $alias;
                    my $expr = defined($alias) ? $base_expr->as($alias) : $base_expr;
                    push @sels, $expr;
                }
            }
            $q = $q->select(@sels);
        }

        if ( ref( $ask->{filters} ) eq 'ARRAY' && @{ $ask->{filters} } ) {
            my @preds = map { Selecto::Expression->from_filter_ast($_) } @{ $ask->{filters} };
            $q = $q->where( @preds == 1 ? $preds[0] : Selecto::Expression->all(@preds) );
        }

        if ( ref( $ask->{group_by} ) eq 'ARRAY' && @{ $ask->{group_by} } ) {
            my @grps = map { $strip_retarget->($_) } @{ $ask->{group_by} };
            if ( Selecto::Domain::V3::Decode::is_bool( $ask->{rollup} ) && ${ $ask->{rollup} } ) {
                $q = $q->group_by_rollup(@grps);
            }
            else {
                $q = $q->group_by(@grps);
            }
        }

        # Apply explicit order_by, then named ordering, then view ordering
        if ( ref( $ask->{order_by} ) eq 'ARRAY' ) {
            for my $o ( @{ $ask->{order_by} } ) {
                my $target = $agg_aliases{ $o->{field} } // $strip_retarget->( $o->{field} );
                $q = $q->order_by( $target, $o->{direction} );
            }
        }
        my $lib = $v3_doc->{query_library} // {};
        my @ord_names;
        push @ord_names, $ask->{ordering} if defined $ask->{ordering};
        if ( defined $ask->{view} ) {
            my $vo = ( $lib->{views}{ $ask->{view} } // {} )->{ordering};
            push @ord_names, $vo if defined $vo;
        }
        for my $oname (@ord_names) {
            for my $entry ( @{ ( $lib->{orderings}{$oname} // {} )->{order_by} // [] } ) {
                $q = $q->order_by( $strip_retarget->( $entry->[0] ), $entry->[1] );
            }
        }
        if ( !( ref( $ask->{group_by} ) eq 'ARRAY' && @{ $ask->{group_by} } ) ) {
            $q = $q->order_by( 'id', 'asc' );
        }
        elsif ( Selecto::Domain::V3::Decode::is_bool( $ask->{rollup} ) && ${ $ask->{rollup} } ) {
            # Explorer rollup places subtotals after their rows (NULLS LAST)
            for my $g ( @{ $ask->{group_by} } ) {
                $q = $q->order_by( $strip_retarget->($g), 'asc_nulls_last' );
            }
        }
        else {
            for my $g ( @{ $ask->{group_by} } ) {
                $q = $q->order_by( $strip_retarget->($g), 'asc' );
            }
        }
        $q = $q->limit( $ask->{limit} ) if defined $ask->{limit};
        $engine->all($q);
    };
    my $err = $@;

    if ( defined $case->{refused} ) {
        ok( $err, "query:$id refused ($case->{refused})" )
          or diag("query:$id expected refusal $case->{refused}, got " . $json->encode($res));
    }
    else {
        ok( !$err && ref($res) eq 'HASH', "query:$id succeeds" )
          or do { diag("query:$id failed: $err"); next; };
        is( $json->encode( norm_rows( $res->{rows} ) ), $json->encode( $case->{rows} ), "query:$id rows match" );
    }
}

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
            my $cmd = Selecto::Write::Command->new(
                operation   => 'upsert',
                relation    => $domain->table,
                assignments => $uvals,
                metadata    => {
                    conflict_target => [ 'tenant_id', 'id' ],
                    upsert_update_fields => [
                        grep { $_ ne 'id' && $_ ne 'tenant_id' && $_ ne 'pin' } sort keys %$uvals
                    ],
                    ( defined( $case->{returning} ) ? ( returning => $case->{returning} ) : () ),
                },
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
                my $has_scalar = grep { !exists $assocs->{$_} } keys %$adapted;
                if ( !$has_scalar ) {
                    my ($cur_name) = $dbh->selectrow_array( 'SELECT "name" FROM "people" WHERE "id" = ?', {}, $key->{id} );
                    # Handle cardinality-one delete (e.g. profile: { delete: [{ id: 1 }] })
                    my @one_deletes = grep {
                        exists $assocs->{$_}
                          && ( $assocs->{$_}{cardinality} // '' ) eq 'one'
                          && ref( $uvals->{$_} ) eq 'HASH'
                          && ref( $uvals->{$_}{delete} ) eq 'ARRAY'
                    } keys %$uvals;
                    if (@one_deletes) {
                        my $aname = $one_deletes[0];
                        my $child_tbl = $v3_doc->{schemas}{ $assocs->{$aname}{to} }{source_table};
                        my @nodes = (
                            {
                                id             => 'root',
                                reference_only => 1,
                                command        => Selecto::Write::Command->new(
                                    operation      => 'update',
                                    relation       => $domain->table,
                                    assignments    => {},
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
                        # Handle full-list keeping unchanged existing rows (e.g. notes: { all: [{ id: 13 }] })
                        my $doc_for_op = $v3_doc;
                        for my $k ( keys %$adapted ) {
                            next unless exists $assocs->{$k} && ref( $adapted->{$k} ) eq 'ARRAY';
                            my $to_s = $assocs->{$k}{to};
                            for my $item ( @{ $adapted->{$k} } ) {
                                next unless ref($item) eq 'HASH' && keys(%$item) == 1 && exists( $item->{id} );
                                # Temporarily allow void write if child has no updatable scalar besides id
                                my $scols = $doc_for_op->{schemas}{$to_s}{columns} // {};
                                if ( exists $scols->{void} && !exists $scols->{void}{write} ) {
                                    $doc_for_op = Selecto::Domain::V3::Decode->copy($doc_for_op);
                                    $doc_for_op->{schemas}{$to_s}{columns}{void}{write} = [ 'insert', 'update' ];
                                    $domain = Selecto::Domain->parse($doc_for_op);
                                    $engine = Selecto::Engine->new( %eng_opts, domain => $domain );
                                }
                                $item->{void} = 0;
                            }
                        }
                        my $op = Selecto::Write::Operation->new($doc_for_op)
                          ->update( { %$adapted, name => $cur_name // '' } )
                          ->filter( [ 'id', $key->{id} ] );
                        $op = $op->returning( $case->{returning} ) if defined $case->{returning};
                        my $compiled = $op->compile( context => \%wc );
                        my $nodes    = $compiled->{command}->nodes;
                        $nodes->[0]{reference_only} = 1;
                        $nodes->[0]{command} = $nodes->[0]{command}->_with( assignments => {} );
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
        ok( $err, "write:$id refused ($case->{refused})" )
          or diag("write:$id expected refusal $case->{refused}, but succeeded");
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
