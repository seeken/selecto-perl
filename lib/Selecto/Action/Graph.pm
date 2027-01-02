package Selecto::Action::Graph;
use 5.034;
use strict;
use warnings;
use Storable                     qw(dclone);
use Scalar::Util                 qw(blessed);
use Selecto::Domain              ();
use Selecto::Expression          ();
use Selecto::InsertAdmission     ();
use Selecto::Error               ();
use Selecto::SQL                 ();
use Selecto::Write               ();
use Selecto::Write::NestedGraph  ();
use Selecto::Write::ParentTenant ();

sub build {
    my ( $class, $engine, $plan, %options ) = @_;
    my $base =
      Selecto::Action::Plan->new( %$plan, collection_patches => {} );
    my $command = $engine->action_command( $base, %options );
    Selecto::Error->throw( 'unsupported_action_collection_patch',
        'collection actions require one inserted or updated root' )
      unless ( $command->operation eq 'insert'
        || $command->operation eq 'update' )
      && ( $command->expected_count // 0 ) == 1;
    my @nodes = (
        {
            id             => 'root',
            command        => $command,
            reference_only => $command->operation eq 'update'
              && !keys( %{ $command->assignments } ) ? 1 : 0
        }
    );
    my ( @sets, @clients, %seen, %lists );
    my $relationships = $engine->domain->writes->{relationships} // {};
    for my $patch_id ( sort keys %{ $plan->collection_patches } ) {
        my $patch  = $plan->collection_patches->{$patch_id};
        my $target = $patch->{target};
        my $name =
          ref($target) eq 'ARRAY'
          && @$target == 2 && ( $target->[0] // '' ) eq 'relationship'
          ? $target->[1]
          : (    defined($target)
              && !ref($target)
              && length($target) ? "$target" : undef );
        Selecto::Error->throw( 'unsupported_action_collection_patch',
            'collection action requires a declared relationship target' )
          unless defined $name;
        my $edge = $relationships->{$name};
        Selecto::Error->throw( 'invalid_action_collection_patch',
            'relationship must be declared once with an authored child domain' )
          unless ref($edge) eq 'HASH'
          && ref( $edge->{domain} ) eq 'HASH'
          && !$seen{$name}++;
        Selecto::Error->throw( 'invalid_action_collection_patch',
            'collection action requires declared owned composition' )
          unless ( $edge->{ownership} // '' ) =~ /\A(?:owned|composition)\z/;
        Selecto::Error->throw(
            'invalid_action_collection_patch',
            'relationship strategy is unsupported'
          )
          if defined( $edge->{strategy} )
          && $edge->{strategy} !~ /\A(?:ordered|delta|patch|sync)\z/;
        if ( $patch->{full_list} ) {
            $lists{$name} = $patch->{entries};
            next;
        }

        # Explicit changes leave out nothing, so they cannot stand for the list
        # that the association asks for.
        Selecto::Error->throw(
            'invalid_action_collection_patch',
            'the association takes the list of all rows below',
            { relationship => $name }
        ) if $command->operation eq 'update' && ( $edge->{left_out} // 'keep' ) ne 'keep';
        my $child = $engine->domain->isa('Selecto::Domain::Publication')
          ? Selecto::Engine::_native_relationship_domain( $edge->{domain}, $engine->domain )
          : Selecto::Domain->_parse_part( $edge->{domain} );
        my $identity = $edge->{identity_fields} // [ $child->primary_key ];
        my $primary  = $patch->{identity} || $child->primary_key;
        Selecto::Error->throw( 'invalid_action_collection_patch',
            'patch identity must be an exact declared stored identity' )
          unless ref($identity) eq 'ARRAY'
          && @$identity
          && grep { $_ eq $primary } @$identity;
        my $strategy = $patch->{strategy} || 'ordered';
        Selecto::Error->throw(
            'invalid_action_collection_patch',
            'patch strategy is unsupported'
        ) unless $strategy =~ /\A(?:patch|delta|ordered|sync)\z/;
        my ( @members, %clients );

        for my $entry ( @{ $patch->{entries} } ) {
            my $op = {
                add     => 'insert',
                update  => 'update',
                remove  => 'delete',
                reorder => 'update'
            }->{ $entry->{op} };
            Selecto::Error->throw(
                'invalid_action_collection_patch',
                'patch operation is unsupported'
            ) unless defined $op;
            my $predicate;
            if ( $op ne 'insert' ) {
                Selecto::Error->throw(
                    'invalid_action_collection_patch',
                    'child identity must be complete'
                  )
                  if grep {
                         !exists( $entry->{$_} )
                      || !defined( $entry->{$_} )
                      || ref( $entry->{$_} )
                  } @$identity;
                $predicate = Selecto::Expression->all(
                    map {
                        Selecto::Expression->eq(
                            $_,
                            Selecto::InsertAdmission::_value(
                                $child->fields->{$_},
                                $entry->{$_}, $_
                            )
                        )
                    } @$identity
                );
            }
            my %keys        = map { ( $_ => 1 ) } @$identity;
            my $assignments = $op eq 'delete' ? {} : {
                map { ( $_ => $entry->{$_} ) }
                grep {
                         $_ ne 'op'
                      && $_ ne 'client_id'
                      && ( $op eq 'insert' || !$keys{$_} )
                } keys %$entry
            };
            if ( $entry->{op} eq 'reorder' ) {
                my $order = $patch->{order_field};
                Selecto::Error->throw(
                    'invalid_action_collection_patch',
                    'reorder requires the declared order value'
                  )
                  unless $order
                  && exists( $entry->{$order} )
                  && exists( $child->fields->{$order} );
                $assignments = { $order => $entry->{$order} };
            }
            my $id       = 'patch_' . scalar(@nodes);
            my $metadata = {};
            if ( exists( $entry->{client_id} ) ) {
                my $client = $entry->{client_id};
                Selecto::Error->throw( 'invalid_action_collection_patch',
                    'client identities must be nonblank and unique' )
                  unless defined($client)
                  && !ref($client)
                  && "$client" =~ /\S/
                  && !$clients{$client}++;
                if ( $op eq 'insert' ) {
                    $metadata->{returning} = [@$identity];
                    push @clients,
                      {
                        node            => $id,
                        client_identity => "$client",
                        fields          => [@$identity]
                      };
                }
            }
            push @nodes,
              {
                id      => $id,
                command => Selecto::Write::Command->new(
                    operation   => $op,
                    relation    => $child->table,
                    assignments => $assignments,
                    ( defined($predicate) ? ( predicate => $predicate ) : () ),
                    metadata => $metadata
                ),
                bindings => [
                    {
                        from => 'root',
                        key  => $edge->{parent_key}
                          // $engine->domain->primary_key,
                        field => $edge->{child_key} // $edge->{foreign_key}
                    }
                ]
              };
            push @members, $id;
        }
        push @sets,
          {
            parent         => 'root',
            relationship   => $name,
            nodes          => \@members,
            delete_missing => 1
          }
          if $strategy eq 'sync';
    }
    if (%lists) {
        my $below = Selecto::Write::NestedGraph->compile_lists(
            $engine->domain->as_contract, $command, \%lists,
            context         => $engine->_nested_write_context,
            storage_backend => $engine->adapter->name
        )->{command};
        my ( undef, @below ) = @{ $below->nodes };
        push @nodes, @below;
        push @sets,  @{ $below->owned_sets };
    }
    return (
        Selecto::Write::Graph->new( nodes => \@nodes, owned_sets => \@sets ),
        \@clients );
}

sub preview {
    my ( $class, $engine, $graph ) = @_;
    my ( $prepared, $contexts ) = $engine->_prepared_graph($graph);
    if ( $prepared->{_requires_rules} ) {
        my $authority = grep {
            my $rules = $contexts->{ $_->{id} }{domain}->rules;
            $_->{command}->operation ne 'insert'
              || $rules
              && grep { @{ $rules->applicable_paths( $_, 'insert' ) } }
              qw(transaction evidence)
        } @{ $prepared->nodes };
        Selecto::Error->throw( 'required_data_rule_pending',
            'graph preview cannot establish protected stored rule authority' )
          if $authority;
        $prepared =
          Selecto::WriteRules->admit_graph( $engine, $prepared, $contexts );
    }
    $engine->adapter->_admit_plan_storage(
        [
            map  { $_->{command} }
            grep { !$_->{reference_only} } @{ $prepared->nodes }
        ],
        [ map { $_->{cleanup} } @{ $prepared->{_governed_owned_sets} // [] } ]
    ) if $engine->adapter->can('_admit_plan_storage');
    my ( @statements, @bindings, %owners );
    for my $node ( @{ $prepared->nodes } ) {
        my $command = $node->{command};
        for my $binding ( @{ $node->{bindings} } ) {
            my $owner = $owners{ $binding->{from} }{ $binding->{key} };
            if ( defined($owner) ) {
                $command = $command->with_scope_predicate(
                    Selecto::QueryEnforcement::combine(
                        $command->scope_predicate,
                        Selecto::SQL::_key_comparison(
                            $binding->{field}, $owner
                        )
                    )
                );
            }
            else { push @bindings, { node => $node->{id}, %$binding } }
            $command = $command->with_assignments(
                { %{ $command->assignments }, $binding->{field} => $owner } )
              if $command->operation eq 'insert';
        }
        my $stored = $command->operation =~ /\A(?:update|delete)\z/;
        $command = $command->with_scope_predicate(
            Selecto::QueryEnforcement::combine(
                $command->scope_predicate, Selecto::SQL::_fixed_limits($node)
            )
        ) if $stored && Selecto::SQL::_fixed_limits($node);
        for my $comparison ( $stored ? @{ $node->{comparisons} // [] } : () ) {
            my $owner = $owners{ $comparison->{from} };
            if ( exists $owner->{ $comparison->{key} } ) {
                $command = $command->with_scope_predicate(
                    Selecto::QueryEnforcement::combine(
                        $command->scope_predicate,
                        Selecto::SQL::_graph_comparison(
                            $comparison, $owner->{ $comparison->{key} }
                        )
                    )
                );
            }
            else { push @bindings, { node => $node->{id}, %$comparison } }
        }
        for my $tenant ( Selecto::Write::ParentTenant->of($command) ) {
            my $owner = $owners{ $tenant->{from} };
            if ( defined $owner->{ $tenant->{key} } ) {
                Selecto::Write::ParentTenant->check( $command, [$tenant],
                    $owner );
                $command = $command->with_scope_predicate(
                    Selecto::QueryEnforcement::combine(
                        $command->scope_predicate,
                        Selecto::Write::ParentTenant->scope(
                            [$tenant], $owner
                        )
                    )
                ) if $stored;
            }
            else {
                push @bindings,
                  {
                    node => $node->{id},
                    map { ( $_ => $tenant->{$_} ) } qw(from key field)
                  };
            }
        }
        my $child =
          $engine->_derive_engine( $contexts->{ $node->{id} }{domain} );
        $owners{ $node->{id} } =
          Selecto::WriteRules->candidate( $child, $command );
        if ( $node->{reference_only} ) {
            my $query = Selecto::Query->new->select(
                @{
                    $command->metadata->{returning}
                      // [ $child->domain->primary_key ]
                }
            )->where( Selecto::WriteRules::_predicate($command) )->limit(2);

            # The host's scope of the command compiles as host identity.
            local $engine->adapter->{_selecto_trusted_predicates} =
              [ Selecto::SQL::_host_scope($command) ];
            my $statement = $engine->adapter->_compile_read_anchor( $query,
                sub { $child->compile( $_[0] ) } );
            push @statements,
              {
                sql            => $statement->sql,
                params         => $statement->params,
                reference_only => 1
              };
        }
        else {
            push @statements,
              {
                _node_id     => $node->{id},
                _command     => $command,
                _field_types => {
                    map { $_ => $child->domain->fields->{$_} }
                      keys %{ $child->domain->fields }
                },
                _preview => $engine->adapter->preview_write(
                    Selecto::SQL::_with_bound_guards( $command, preview => 1 )
                ),
              };
        }
    }
    my @final_statements;
    my $pg_merge_major = 0;
    if ( $engine->adapter->name eq 'postgresql' ) {
        require Selecto::PostgreSQL::Merge;
        $pg_merge_major =
          Selecto::PostgreSQL::Merge->server_major( $engine->adapter );
    }
    my $si = 0;
    while ( $si <= $#statements ) {
        my $item = $statements[$si];
        if ( !exists $item->{_command} ) {
            push @final_statements, $item;
            $si++;
            next;
        }
        if ( $pg_merge_major >= 17 && $si > 0 ) {
            my $rel = $item->{_command}->relation;
            my $end = $si;
            while ( $end + 1 <= $#statements
                && exists $statements[ $end + 1 ]{_command}
                && $statements[ $end + 1 ]{_command}->relation eq $rel )
            {
                $end++;
            }
            if ( $end > $si ) {
                my @batch = map {
                    {
                        id             => $statements[$_]{_node_id},
                        command        => $statements[$_]{_command},
                        field_types    => $statements[$_]{_field_types},
                        reference_only => 0,
                    }
                } ( $si .. $end );
                my $first =
                  Selecto::PostgreSQL::Merge->new_rows_first( $engine->adapter,
                    \@batch );
                if (
                    my $merged = Selecto::PostgreSQL::Merge->compile_run(
                        $engine->adapter, $first // \@batch
                    )
                  )
                {
                    push @final_statements,
                      {
                        sql      => $merged->{sql},
                        params   => $merged->{params},
                        strategy => 'merge',
                      };
                    if ($first) {
                        my %sent = map { ( $_->{id} => 1 ) } @$first;
                        splice @statements, $si, $end - $si + 1,
                          grep { !$sent{ $_->{_node_id} } }
                          @statements[ $si .. $end ];
                        next;
                    }
                    $si = $end + 1;
                    next;
                }
            }
        }
        push @final_statements, $item->{_preview};
        $si++;
    }
    return {
        statements         => \@final_statements,
        generated_bindings => \@bindings
    };
}

sub result {
    my ( $class, $result, $clients ) = @_;
    my @mapping;
    for my $client (@$clients) {
        my $values = $result->nodes->{ $client->{node} }->values;
        Selecto::Error->throw( 'generated_value_missing',
            'actual generated client identity is incomplete' )
          if grep {
                 !exists( $values->{$_} )
              || !defined( $values->{$_} )
              || ref( $values->{$_} )
          } @{ $client->{fields} };
        push @mapping,
          {
            client_identity => $client->{client_identity},
            identity        =>
              { map { ( $_ => $values->{$_} ) } @{ $client->{fields} } }
          };
    }
    $result->{metadata}{identity_mapping} = \@mapping;
    return $result;
}
1;
