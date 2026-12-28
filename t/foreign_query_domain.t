use 5.034;
use strict;
use warnings;
use lib 't/lib';
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Storable qw(dclone);
use Test::More;
use TestPostgreSQL ();
use Selecto;
use Selecto::BoundedQuery ();
use Selecto::Domain::Registry ();

# A query runs on the domain that it was built for, or it is refused before any
# SQL is made. The same definition is the same domain, whatever object holds it.

my $E = 'Selecto::Expression';

sub document {
    my ( $name, $table, %change ) = @_;
    return {
        schema_version => 3,
        domain_version => '1',
        name => $name,
        source => {
            source_table => $table,
            primary_key => 'id',
            field_order => [qw(id name amount tenant_id)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
                amount => {
                    type => $change{amount} // 'integer',
                },
                tenant_id => {
                    type => 'integer',
                },
            },
            rows => ($change{tenant} ? { tenant => 'tenant_id' } : 'shared'),
        },
        ( $change{limit} ? ( required_filters => [ [ 'eq', 'tenant_id', $change{limit} ] ] ) : () ),
        ( $change{with} ? %{ $change{with} } : () ),
    };
}
sub domain { return Selecto::Domain->parse( document(@_) ) }

sub fails {
    my ( $code, $run, $label ) = @_;
    my $lived = eval { $run->(); 1 };
    my $error = $@;
    is( $lived ? 'ran' : blessed($error) && $error->can('code') ? $error->code : "$error",
        $code, $label );
    return $error;
}

sub drain {
    my ($stream) = @_;
    my @rows;
    while ( my $row = $stream->next ) { push @rows, $row }
    return \@rows;
}

my %connect = (
    sqlite => sub {
        return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    },
    (
        TestPostgreSQL->configured
        ? ( postgresql => sub { return TestPostgreSQL->connect } )
        : ()
    )
);

for my $backend ( sort keys %connect ) {
    subtest $backend => sub {
        plan skip_all => "no driver for $backend"
          unless eval { require DBI; $backend eq 'sqlite' ? require DBD::SQLite : require DBD::Pg; 1 };
        my $open = sub {
            my $dbh = $connect{$backend}->();
            for my $table (qw(xd_premium xd_blocked)) {
                $dbh->do("CREATE TEMPORARY TABLE $table (id integer primary key, name text, amount integer, tenant_id integer)");
            }
            $dbh->do(q{INSERT INTO xd_premium VALUES (1, 'premium', 5, 10), (3, 'premium-20', 6, 20)});
            $dbh->do(q{INSERT INTO xd_blocked VALUES (2, 'blocked', 7, 10), (4, 'blocked-20', 8, 20)});
            return ( $dbh, Selecto->adapter( $backend => ( dbh => $dbh ) ) );
        };
        my ( $dbh, $adapter ) = $open->();
        my ( $other_dbh, $other_adapter ) = $open->();
        my $engine = sub {
            my ( $domain, %options ) = @_;
            return Selecto::Engine->new( domain => $domain, adapter => $adapter, %options );
        };

        # Every statement the driver is asked to prepare or run.
        my $sent = 0;
        $_->{Callbacks} = { ChildCallbacks => { execute => sub { ++$sent; return } }, map { ( $_ => sub { ++$sent; return } ) } qw(prepare do selectall_arrayref) }
          for $dbh;

        my %run = (
            all            => sub { $_[0]->all( $_[1] )->{rows} },
            execute        => sub { $_[0]->execute( $_[1] )->{rows} },
            stream         => sub { drain( $_[0]->stream( $_[1] ) ) },
            count_query    => sub { $_[0]->all( $_[1]->count_query )->{rows} },
            compile        => sub { $_[0]->compile( $_[1] ) },
            validate_query => sub { $_[0]->validate_query( $_[1] ) },
            transaction    => sub { my ( $e, $q ) = @_; $e->transaction( sub { $_[0]->all($q) } )->{rows} },
            'BoundedQuery all'     => sub { Selecto::BoundedQuery->all( $_[0], $_[1]->limit(5) )->{rows} },
            'BoundedQuery prepare' => sub { Selecto::BoundedQuery->prepare( $_[0], $_[1]->limit(5) ) },
            'export scalars'       => sub { $_[0]->all( $_[1], export_scalars => 1 )->{rows} },
            (
                $adapter->supports('projection_sum')
                ? ( projection_sum => sub { $_[0]->projection_sum( $_[1], 'amount' ) } )
                : ()
            ),
        );
        my %shape = (
            plain    => sub { $_[0]->select(qw(id name amount)) },
            filtered => sub { $_[0]->select(qw(id name amount))->where( $E->gt( 'id', 0 ) )->order_by('id')->limit(3) },
            grouped  => sub { $_[0]->select( 'name', $E->sum('amount')->as('amount') )->group_by('name') },
        );
        my $refused = sub {
            my ( $target, $source, $label, $code, @calls ) = @_;
            @calls = sort keys %run unless @calls;
            for my $shape ( sort keys %shape ) {
                for my $call (@calls) {
                    my $query  = $shape{$shape}->( $source->query );
                    my $before = $sent;
                    fails( $code // 'mixed_query_domains', sub { $run{$call}->( $target, $query ) }, "$label: $shape, $call" );

                    # A transaction is opened, rolled back and closed.
                    is( $sent, $before, "$label: $shape, $call sends nothing" ) if $call ne 'transaction';
                }
            }
        };

        my ( $premium, $blocked ) = ( domain( premium => 'xd_premium' ), domain( blocked => 'xd_blocked' ) );
        my ( $p, $b ) = ( $engine->($premium), $engine->($blocked) );
        subtest 'another domain' => sub {
            $refused->( $b, $p, 'another domain' );
            $refused->( $engine->( domain( same => 'xd_blocked' ) ), $engine->( domain( same => 'xd_premium' ) ), 'one name, another table' );
            $refused->( $engine->( domain( premium => 'xd_premium', amount => 'decimal' ) ), $p, 'another column type' );
            $refused->( $engine->( domain( renamed => 'xd_premium' ) ), $p, 'another name' );
            $refused->( $engine->( domain( premium => 'xd_premium', tenant => 1 ) ), $p, 'a tenant field',
                undef, grep { !/Bounded/ } sort keys %run );
            $refused->( map( { $engine->( $_, mode => 'strict' ) } $blocked, $premium ), 'strict engines' );
            $refused->( map( { $engine->( $_, compile_cache => 1 ) } $blocked, $premium ), 'compile cache' );
            $refused->( $b->with_limits( Selecto::Limits->new ), $p, 'a derived engine' );
            $refused->( map( { $engine->( domain( $_ => "xd_$_", limit => 10 ) ) } qw(blocked premium) ), 'the same required filter' );
            $refused->( map( { $engine->( domain( $_ => "xd_$_", tenant => 1 ) )->with_tenant(10) } qw(blocked premium) ), 'the same tenant' );
        };
        subtest 'limits that differ are refused as before' => sub {
            my $limited = $engine->( domain( premium => 'xd_premium', limit => 10 ) );
            $refused->( $p, $limited, 'a required filter lost', 'mixed_tenant_scopes' );
            $refused->( $limited, $p, 'a required filter gained', 'mixed_tenant_scopes' );
        };

        subtest 'the error' => sub {
            my $error = fails( mixed_query_domains => sub { $b->all( $p->query->select('id') ) }, 'another name' );
            like( eval { $error->message } // '', qr/the domain premium.*the domain blocked.*query method/s, 'names both domains and the way out' );
            $error = fails( mixed_query_domains => sub {
                $engine->( domain( same => 'xd_blocked' ) )->all( $engine->( domain( same => 'xd_premium' ) )->query->select('id') );
            }, 'one name' );
            like( eval { $error->message } // '', qr/another definition of the domain same/, 'says that the definitions differ' );
        };

        subtest 'a filled compile cache' => sub {
            my ( $pc, $bc ) = map { $engine->( $_, compile_cache => 1 ) } $premium, $blocked;
            my $query = $pc->query->select( 'id', 'name' )->order_by('id');
            $pc->all($query) for 1 .. 2;
            $bc->all( $bc->query->select( 'id', 'name' )->order_by('id') ) for 1 .. 2;
            fails( mixed_query_domains => sub { $bc->all($query) }, 'does not serve a foreign query' );
            is_deeply( $pc->all($query)->{rows}, [ [ 1, 'premium' ], [ 3, 'premium-20' ] ], 'and still serves its own' );
        };

        subtest 'prepared reads' => sub {
            my $prepared = Selecto::BoundedQuery->prepare( $p, $p->query->select( 'id', 'name' )->order_by('id')->limit(5) );
            fails( mixed_query_domains => sub { Selecto::BoundedQuery->execute( $b, $prepared ) }, 'prepared by an engine of another domain' );
            fails( mixed_query_domains => sub { Selecto::BoundedQuery->execute( $b, {%$prepared} ) }, 'also as a copy' );
            my $ownerless = Selecto::BoundedQuery->prepare( $p, Selecto::Query->new->select('id')->limit(5) );
            fails( mixed_query_domains => sub { Selecto::BoundedQuery->execute( $b, $ownerless ) }, 'also of a query without an engine' );
            my $rows = [ [ 1, 'premium' ], [ 3, 'premium-20' ] ];
            is_deeply( Selecto::BoundedQuery->execute( $_, $prepared )->{rows}, $rows, 'runs on its own domain' )
              for $p, $p->with_limits( Selecto::Limits->new ), $engine->( domain( premium => 'xd_premium' ) );
        };

        subtest 'the adapter alone' => sub {
            my $query = $p->query->select('id')->order_by('id');
            fails( mixed_query_domains => sub { $adapter->compile( $blocked, $query ) }, 'a domain that is not the one of the query' );
            is_deeply( $adapter->execute_query( $adapter->compile( $_, $query ) )->{rows}, [ [1], [3] ], 'its own domain' )
              for $premium, $p->read_domain, domain( premium => 'xd_premium' );
            is_deeply( $adapter->execute_query( $adapter->compile( $blocked, Selecto::Query->new->select('id')->order_by('id') ) )->{rows},
                [ [2], [4] ], 'a query without an engine' );
            my $base   = $engine->( domain( premium => 'xd_premium', tenant => 1 ) );
            my $scoped = $base->with_scope( tenant => 20 );
            is_deeply( $adapter->execute_query( $adapter->compile( $scoped->read_domain, $base->query->select('id') ) )->{rows},
                [ [3] ], 'the read domain of an engine scoped from its own' );
        };

        subtest 'the same definition' => sub {
            my $rows  = [ [ 1, 'premium', 5 ], [ 3, 'premium-20', 6 ] ];
            my $check = sub {
                my ( $target, $source, $want, $label ) = @_;
                my $query = $shape{filtered}->( $source->query );
                is_deeply( $run{$_}->( $target, $query ), $want, "$label: $_" )
                  for grep { !/compile|validate|prepare|count|sum|export/ } sort keys %run;
                is( $target->compile($query)->sql, $target->compile( $shape{filtered}->( $target->query ) )->sql, "$label: compile" );
                is_deeply( $run{count_query}->( $target, $query ), $run{count_query}->( $target, $shape{filtered}->( $target->query ) ), "$label: count_query" );
            };
            my $again = $engine->( domain( premium => 'xd_premium' ) );
            $check->( $again, $p, $rows, 'a document parsed twice' );
            $check->( $p, $again, $rows, 'and the other way round' );
            $check->( Selecto::Engine->new( domain => $premium, adapter => $other_adapter ), $p, $rows, 'another connection' );
            $check->( Selecto::Engine->new( domain => domain( premium => 'xd_premium' ), adapter => $other_adapter ),
                $p, $rows, 'parsed twice, on another connection' );
            $check->( map( { $engine->( $_, mode => 'strict' ) } $premium, domain( premium => 'xd_premium' ) ), $rows, 'strict' );
            $check->( map( { $engine->( $_, compile_cache => 1 ) } $premium, domain( premium => 'xd_premium' ) ), $rows, 'compile cache' );
            my $native = sub {
                return Selecto::Domain->new(
    name => 'native',
    rows => 'shared',
    table => 'xd_premium',
    fields => { id => 'integer', name => 'string', amount => 'integer' },
);
            };
            $check->( map( { $engine->( $native->() ) } 1 .. 2 ), $rows, 'constructed twice' );
            my $text = JSON::PP->new->encode( document( premium => 'xd_premium' ) );
            $check->( map( { $engine->( Selecto::Domain->parse( JSON::PP->new->decode($text) ) ) } 1 .. 2 ), $rows, 'decoded twice' );
            my $registry = Selecto->domain_registry( name => 'Foreign' )->register_provider( premium => sub { Selecto::Domain::Registry->ok( domain( premium => 'xd_premium' ) ) } );
            $check->( map( { Selecto::Engine->from_registry( domain => 'premium', registry => $registry, adapter => $adapter ) } 1 .. 2 ),
                $rows, 'resolved twice from a registry' );
            my @limited = map { $engine->( domain( premium => 'xd_premium', limit => 10 ) ) } 1 .. 2;
            $check->( @limited, [ $rows->[0] ], 'with a required filter' );
            my @tenant = map { $engine->( domain( premium => 'xd_premium', tenant => 1 ) )->with_tenant(20) } 1 .. 2;
            $check->( @tenant, [ $rows->[1] ], 'with a tenant' );
        };

        subtest 'a definition is the same after use' => sub {
            my $source = document( premium => 'xd_premium' );
            $source->{source}{columns}{amount} = { type => 'decimal', precision => 12, scale => 2, label => "Betr\x{e4}ge" };
            my ( $used, $fresh ) = map { Selecto::Domain->parse( dclone($source) ) } 1 .. 2;

            # Perl keeps the text of a number that was printed, and may store
            # the same characters in another way.
            my $column = Selecto::Domain::Loaded::_raw_read_view( $used->{contract} )->{source}{columns}{amount};
            my $text   = "$column->{precision}";
            utf8::upgrade( $column->{label} );
            isnt( map( { Selecto::ConfiguredDomain->digest( $_, {} ) } $used, $fresh ), 'the records differ in what Perl keeps' );
            is_deeply( $engine->($fresh)->all( $engine->($used)->query->select('id')->order_by('id') )->{rows}, [ [1], [3] ],
                'the first of two copies was used' );
        };

        subtest 'annotations that no query reads are not part of the definition' => sub {
            my $variant = sub {
                my ( $label, $version, %tenant ) = @_;
                my $source = document( premium => 'xd_premium' );
                $source->{annotations} = { ui_label => $label, published => $version };
                $source->{schemas}{other} = {
                    source_table => 'xd_blocked',
                    rows => 'shared',
                    primary_key => 'id',
                    field_order => [ 'id', 'label' ],
                    columns => {
                        id => {
                            type => 'integer',
                        },
                        label => {
                            type => 'string',
                            %tenant,
                        },
                    },
                };
                return $engine->( Selecto::Domain->parse($source) );
            };
            my ( $english, $german ) = ( $variant->( 'Name', '1.0.0' ), $variant->( 'Bezeichnung', '1.0.1' ) );
            my $flat = $english->query->select('id')->order_by('id');
            is_deeply( $german->all($flat)->{rows}, [ [1], [3] ], 'different annotations keep the same definition' );
            fails( mixed_query_domains => sub { $variant->( 'Name', '1.0.0', type => 'citext' )->all($flat) },
                'but another type of a column with the name label' );
        };

        subtest 'engines derived from one another' => sub {
            my $base = $engine->( domain( premium => 'xd_premium', tenant => 1 ) );
            my $flat = $base->query->select('id')->order_by('id');
            my ( $ten, $twenty ) = map { $base->with_scope( tenant => $_ ) } 10, 20;
            is_deeply( $ten->all($flat)->{rows},                                  [ [1] ], 'scoped to a tenant' );
            is_deeply( $ten->with_limits( Selecto::Limits->new )->all($flat)->{rows}, [ [1] ], 'then a budget' );
            is_deeply( $twenty->all( $ten->query->select('id') )->{rows},         [ [3] ], 'two tenants of one family' );
            is_deeply( $base->require_tenant_filter( tenant_id => 20 )->all($flat)->{rows}, [ [3] ], 'an added filter' );
            is_deeply( $base->with_tenant( { tenant_id => 10 } )->apply_tenant_scope->all($flat)->{rows}, [ [1] ], 'a read context' );
            fails( mixed_tenant_scopes => sub { $base->all( $ten->query->select('id') ) }, 'but not back to the unlimited engine' );

            my $actions_doc = document( premium => 'xd_premium', with => {
                writes  => { update => { require_filter => JSON::PP::true } },
                actions => { finish => {
                    label => 'Finish', targets => { min => 1, max => 1 },
                    if => [ [ 'lte', 'amount', 5 ] ],
                    update => { name => 'done' },
                } },
            } );
            $actions_doc->{source}{columns}{name}{write} = ['update'];
            my $actions = $engine->( Selecto::Domain->parse($actions_doc) );
            my $hidden = $actions->without_action_prerequisites('finish');
            isnt( $hidden->domain, $actions->domain, 'hidden prerequisites give another domain object' );
            is_deeply( $hidden->all( $actions->query->select('id')->order_by('id') )->{rows}, [ [1], [3] ], 'which runs a query of its base' );
            is_deeply( $actions->all( $hidden->query->select('id')->order_by('id') )->{rows}, [ [1], [3] ], 'and the base one of its own' );
            fails( unknown_field => sub { $hidden->all( $actions->query->select('can_finish') ) }, 'and still hides the column' );
            my $nested = Selecto::Query->new->select('id')->union( $actions->query->select('id') );
            is_deeply( $hidden->all( $hidden->query->select('id')->union( $hidden->domain, $nested )->order_by('id') )->{rows}, [ [1], [3] ],
                'also where the hidden domain is named' );
        };

        subtest 'a query without an engine' => sub {
            is_deeply( $b->all( Selecto::Query->new->select('id')->order_by('id') )->{rows}, [ [2], [4] ], 'reads the domain of the engine' );
            my $mixed = Selecto::Query->new->select('id')->union( $p->query->select('id') );
            fails( mixed_query_domains => sub { $b->all($mixed) }, 'but not with an operand of another domain' );
            is_deeply( $p->all( $mixed->order_by('id') )->{rows}, [ [1], [3] ], 'which runs on the domain of the operand' );

            # The operand of a nested query is compared with the domain that is
            # named for the nested query, not with the one of the engine.
            my $own  = Selecto::Query->new->select('id')->union( $b->query->select('id') );
            my %nest = (
                'an operand'       => sub { $_[0]->query->select('id')->union( $blocked, $_[1] ) },
                'a subquery'       => sub { $_[0]->query->subquery_join( 's', $blocked, $_[1], on => [ { left => 'id', right => 'id' } ] )->select('id') },
                'a CTE'            => sub { $_[0]->query->with_cte( 'c', $blocked, $_[1], join => { owner_key => 'id', related_key => 'id' } )->select('id') },
                'two subqueries'   => sub {
                    my $on = [ { left => 'id', right => 'id' } ];
                    my $inner = Selecto::Query->new->subquery_join( 't', $blocked, $_[1], on => $on )->select('id');
                    return $_[0]->query->subquery_join( 's', $blocked, $inner, on => $on )->select('id');
                },
                'a deeper operand' => sub { $_[0]->query->select('id')->union( $blocked, Selecto::Query->new->select('id')->union( $_[1] ) ) },
            );
            for my $kind ( sort keys %nest ) {
                for my $outer ( $p, $b ) {
                    fails( mixed_query_domains => sub { $outer->all( $nest{$kind}->( $outer, $mixed ) ) }, "nor inside $kind" );
                    ok( scalar @{ $outer->all( $nest{$kind}->( $outer, $own ) )->{rows} }, "$kind of the named domain runs" );
                }
            }
            fails( mixed_query_domains => sub { $p->adapter->compile( $blocked, $mixed ) }, 'nor on an adapter alone' );
            ok( $p->adapter->compile( $blocked, $own ), 'which compiles an operand of the given domain' );
        };

        subtest 'each side reads its own table' => sub {
            my ( $left, $right ) = map { $_->query->select( 'id', 'name' ) } $p, $b;
            fails( mixed_query_domains => sub { $left->$_($right) }, "$_ without a domain" ) for qw(union union_all intersect except);
            my $both = [ [ 1, 'premium' ], [ 2, 'blocked' ], [ 3, 'premium-20' ], [ 4, 'blocked-20' ] ];
            my $named = $left->union( $blocked, $right )->order_by('id');
            is_deeply( $p->all($named)->{rows}, $both, 'union names the domain' );
            is_deeply( $p->all( $left->union( sub { $right } )->order_by('id') )->{rows}, $both, 'union takes it from the callback' );
            is_deeply( $p->all( $left->union( domain( blocked => 'xd_blocked' ), $right )->order_by('id') )->{rows}, $both, 'also as a second copy' );
            is_deeply( $engine->( domain( premium => 'xd_premium' ) )->all($named)->{rows}, $both, 'and runs on a second copy of the outer domain' );
            fails( mixed_query_domains => sub { $b->all($named) }, 'but not on the domain of the operand' );
            fails( mixed_query_domains => sub { $left->union( $premium, $right ) }, 'nor with the wrong domain named' );
            my $twin = $engine->( domain( premium => 'xd_premium' ) )->query->select( 'id', 'name' );
            is_deeply( $p->all( $left->union($twin)->order_by('id') )->{rows}, [ @{$both}[ 0, 2 ] ], 'a second copy needs no name' );
            my $rows = $p->all(
                $p->query->subquery_join( 's', $blocked, $b->query->select(qw(id name tenant_id)), on => [ { left => 'tenant_id', right => 'tenant_id' } ] )
                  ->select( 'id', 's.name' )->order_by('id') )->{rows};
            is_deeply( $rows, [ [ 1, 'blocked' ], [ 3, 'blocked-20' ] ], 'a nested query names the domain' );
            fails( mixed_query_domains => sub { $p->query->with_cte( 'c', $premium, $right, join => { owner_key => 'tenant_id', related_key => 'id' } ) },
                'a CTE with the wrong domain' );
        };
        $_->{Callbacks} = undef for $dbh;
        $_->disconnect for $dbh, $other_dbh;
    };
}
done_testing;
