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

# An updated row must still meet every condition that the host requires, on
# every way to the database. writes.scope.may_leave names the fields that a row
# may leave a condition by. The caller's own filters choose rows only.
# Synthetic data only.

my $T    = JSON::PP::true;
my $E    = 'Selecto::Expression';
my $OPEN = $E->eq( status => 'open' );
my $EU   = $E->eq( region => 'eu' );

my %JOB  = ( id => 'integer', tenant_id => 'integer', status => 'string', region => 'string', title => 'string' );
my %STEP = ( id => 'integer', job_id    => 'integer', state  => 'string', title  => 'string' );

sub relation {
    my ( $table, $columns, %o ) = @_;
    my $rows = delete $o{rows} // 'shared';
    my $tenant_col = ref($rows) eq 'HASH' ? $rows->{tenant} : undef;
    my $owner_col  = delete $o{owner_col};
    my %cols;
    for my $c ( sort keys %$columns ) {
        my %col = ( type => $columns->{$c} );
        if ( $c eq 'id' ) {
            $col{write} = ['insert'];
        }
        elsif ( ( !defined($tenant_col) || $c ne $tenant_col ) && ( !defined($owner_col) || $c ne $owner_col ) ) {
            $col{write} = [ 'insert', 'update' ];
        }
        $cols{$c} = \%col;
    }
    return {
        source_table => $table,
        rows         => $rows,
        primary_key  => 'id',
        field_order  => [ sort keys %$columns ],
        columns      => \%cols,
        %o,
    };
}

# %o: may_leave, required (filters), scoped, and step_required.
sub jobs {
    my (%o) = @_;
    my $scoped = $o{scoped} ? 1 : 0;
    my $source = relation(
        us_jobs => \%JOB,
        rows    => ( $scoped ? { tenant => 'tenant_id' } : 'shared' ),
        associations => {
            steps => {
                to          => 'steps',
                on          => { id => 'job_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => [qw(insert update delete)],
                ( $o{step_required} ? ( where => $o{step_required} ) : () ),
            },
        },
    );
    $source->{columns}{status}{transitions} = { open => [ 'open', 'closed' ] };
    my $has_status_req = $o{required}
      && grep { ref($_) eq 'ARRAY' && ( $_->[1] // '' ) eq 'status' } @{ $o{required} };
    my $close_may_leave = $o{may_leave} && grep { $_ eq 'status' } @{ $o{may_leave} };
    return {
        schema_version => 3,
        name           => 'jobs',
        source         => $source,
        schemas        => {
            steps => relation(
                us_steps  => \%STEP,
                rows      => ( $scoped ? 'owned' : 'shared' ),
                owner_col => 'job_id',
            ),
        },
        writes => {
            insert => { bulk => $T },
            update => {
                bulk      => $T,
                returning => ['id'],
                ( $o{may_leave} ? ( may_leave => $o{may_leave} ) : () ),
            },
            delete => { bulk => $T },
        },
        ( !$has_status_req || $close_may_leave || $o{force_action} ? (
            actions => {
                close => {
                    targets => { min => 1, max => 1 },
                    update  => { status => 'closed' },
                    if      => [ [ 'eq', 'status', 'open' ] ],
                    ( $close_may_leave ? ( may_leave => ['status'] ) : () ),
                },
            },
        ) : () ),
        ( $o{required} ? ( required_filters => $o{required} ) : () ),
    };
}

# The same with tenant rows, for an engine with a tenant.
sub scoped {
    return jobs( @_, scoped => 1 );
}

sub code_of {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

subtest 'the declaration' => sub {
    my $parse = sub {
        my ($may_leave, %extra) = @_;
        my $raw = jobs( required => [ [ 'eq', 'status', 'open' ], [ 'eq', 'region', 'eu' ] ], %extra );
        $raw->{writes}{update}{may_leave} = $may_leave;
        return Selecto::Domain->parse($raw);
    };
    for my $case (
        [ 'no list' => 'status' ],
        [ 'an empty list' => [] ],
        [ 'null' => undef ],
        [ 'an unknown field' => ['nope'] ],
        [ 'a field not in required_filters' => ['title'] ],
        [ 'a field twice' => [qw(status status)] ],
        [ 'a value that is no name' => [ {} ] ],
    )
    {
        is code_of( sub { $parse->( $case->[1] ) } ), 'invalid_domain', "$case->[0] is refused";
    }
    my $domain = $parse->( [qw(status region)] );
    is_deeply $domain->write_may_leave, [qw(status region)], 'a list naming required fields is accepted';
    is_deeply $domain->as_contract->{writes}{scope}, { shared => $T, may_leave => [qw(status region)] }, 'the contract contains it';
    isnt $domain->fingerprint, Selecto::Domain->parse( jobs( required => [ [ 'eq', 'status', 'open' ], [ 'eq', 'region', 'eu' ] ] ) )->fingerprint, 'the fingerprint covers it';
    is_deeply( Selecto::Domain->parse( jobs() )->write_may_leave, [], 'without it the list is empty' );
};

my @backends = grep { $_->[0] ne 'sqlite' || eval { require DBD::SQLite; 1 } } TestSavedViews->backends;
push @backends, [ duckdb => sub {
    return DBI->connect( 'dbi:DuckDB:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
} ] if eval { require DBD::DuckDB; 1 };

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $db      = $connect->();
        my $reset   = sub {
            $db->do("DROP TABLE IF EXISTS $_") for qw(us_steps us_jobs);
            $db->do($_) for
              'CREATE TABLE us_jobs (id integer NOT NULL PRIMARY KEY, tenant_id integer NOT NULL, status varchar(20), region varchar(20), title varchar(20))',
              'CREATE TABLE us_steps (id integer NOT NULL PRIMARY KEY, job_id integer NOT NULL, state varchar(20), title varchar(20))',
              q{INSERT INTO us_jobs VALUES (1, 7, 'open', 'eu', 'a'), (2, 7, 'open', 'eu', 'b')},
              q{INSERT INTO us_steps VALUES (11, 1, 'open', 'a'), (12, 1, 'open', 'b')};
        };
        my $stored = sub {
            return join ' ', map { join ':', map { $_ // '-' } @$_ }
              @{ $db->selectall_arrayref('SELECT id, status, region, title FROM us_jobs ORDER BY id') },
              @{ $db->selectall_arrayref('SELECT id, state, title FROM us_steps ORDER BY id') };
        };
        my $before = '1:open:eu:a 2:open:eu:b 11:open:a 12:open:b';

        # DuckDB cannot check a stored row, and says so before it writes.
        my $broken  = $kind eq 'duckdb' ? 'write_capability_missing' : 'query_rule_violation';
        my $refused = sub {
            my ( $name, $work, $code ) = @_;
            $reset->();
            is code_of($work), $code // $broken, "$name: refused";
            is $stored->(), $before, "$name: nothing is written";
        };
        my $accepted = sub {
            my ( $name, $after, $work ) = @_;
            $reset->();
            is code_of($work), 'ok', "$name: accepted";
            is $stored->(), $after, "$name: written";
        };
        my $adapter = Selecto->adapter( $kind => ( dbh => $db ) );
        my $engine  = sub {
            my ( $raw, $predicate, %o ) = @_;
            my $domain = Selecto::Domain->parse($raw);
            $domain = $domain->with_required_predicate($predicate) if $predicate;
            return Selecto::Engine->new( domain => $domain, adapter => $adapter, %o );
        };
        my $update = sub {
            my ( $assignments, %o ) = @_;
            return Selecto::Write::Command->new( operation => 'update', relation => 'us_jobs', assignments => $assignments,
                predicate => $E->eq( id => 1 ), %o );
        };
        my $step = sub {
            my ( $id, $assignments ) = @_;
            return { id => "step$id", bindings => [ { field => 'job_id', from => 'job', key => 'id' } ],
                command => Selecto::Write::Command->new( operation => 'update', relation => 'us_steps', assignments => $assignments,
                    predicate => $E->eq( id => $id ), expected_count => 1, metadata => { returning => ['id'] } ) };
        };
        my $graph = sub { return Selecto::Write::Graph->new( nodes => [ { id => 'job', command => $_[0] }, @_[ 1 .. $#_ ] ] ) };
        my %compile = ( storage_backend => $kind );
        my $closed  = '1:closed:eu:a 2:open:eu:b 11:open:a 12:open:b';
        my $close   = { status => 'closed' };

        my %ways = (
            'one command' => sub { $_[0]->execute_write( $update->($close) ) },
            'a batch'     => sub { $_[0]->execute_batch( Selecto::Write::Batch->new( $update->($close) ) ) },
            'a graph'     => sub { $_[0]->execute_graph( $graph->( $update->( $close, metadata => { returning => ['id'] }, expected_count => 1 ) ) ) },
            'an action'   => sub {
                $_[0]->execute_action( $_[0]->plan_action( { action => 'close', target => 1 } ), resolver => sub { 'enabled' } ) },
            'a portable operation' => sub {
                my $c = Selecto::Write::Operation->new( $_[1] )->update($close)->filter( [ 'id', 1 ] )->compile(%compile);
                $_[0]->execute_write( $c->{command} ) },
            'a batch of operations' => sub {
                Selecto::Write::Multi->new->append( one => Selecto::Write::Operation->new( $_[1] )->update($close)->filter( [ 'id', 1 ] ) )
                  ->run( $_[0], %compile ) },
        );
        my %required = (
            'required_filters'       => sub { ( jobs( required => [ [ 'eq', 'status', 'open' ] ], @_ ) ) },
            'a required predicate'   => sub { my (%o) = @_; ( jobs( ( $o{may_leave} ? ( required => [ [ 'eq', 'status', 'open' ] ] ) : () ), %o ), $OPEN ) },
            'filters of the context' => sub { my (%o) = @_; ( jobs( ( $o{may_leave} ? ( required => [ [ 'eq', 'status', 'open' ] ] ) : () ), %o ), undef, write_context => { required_filters => [ [ 'status', 'open' ] ] } ) },
        );
        for my $way ( sort keys %ways ) {
            for my $source ( sort keys %required ) {
                my @strict = $required{$source}->();
                my @loose  = $required{$source}->( may_leave => ['status'] );
                $refused->( "$way, $source", sub { $ways{$way}->( $engine->(@strict), $strict[0] ) } )
                  unless $way eq 'an action' && $source eq 'required_filters';    # v3 rejects action_leaves_filter at parse time
                $accepted->( "$way, $source, and the status may be left", $closed, sub { $ways{$way}->( $engine->(@loose), $loose[0] ) } );
            }
        }
        is code_of( sub { Selecto::Domain->parse( jobs( required => [ [ 'eq', 'status', 'open' ] ], force_action => 1 ) ) } ),
          'invalid_domain', 'action that statically leaves required_filters without may_leave is refused on load';

        subtest 'which conditions bind' => sub {
            my $host = $engine->( jobs(), $E->all( $OPEN, $EU ) );
            $accepted->( 'an update that stays', '1:open:eu:x 2:open:eu:b 11:open:a 12:open:b', sub { $host->execute_write( $update->( { title => 'x' } ) ) } );
            $refused->( 'a value that makes the condition unknown', sub { $host->execute_write( $update->( { region => undef } ) ) } );
            $refused->( 'one row of two', sub {
                $engine->( jobs(), $E->any( $OPEN, $E->eq( title => 'b' ) ) )
                  ->execute_write( $update->( $close, predicate => $E->in( id => [ 1, 2 ] ), expected_count => 2 ) ) } );
            my $loose = $engine->( jobs( required => [ [ 'eq', 'status', 'open' ] ], may_leave => ['status'] ), $E->all( $OPEN, $EU ) );
            $refused->( 'the other condition', sub { $loose->execute_write( $update->( { region => 'us' } ) ) } );
            my $mixed = $E->any( $OPEN, $EU );
            my $both  = { status => 'closed', region => 'us' };
            $refused->( 'a condition that reads another field too', sub {
                $engine->( jobs( required => [ [ 'eq', 'status', 'open' ] ], may_leave => ['status'] ), $mixed )->execute_write( $update->($both) ) } );
            $accepted->( 'a condition on two fields that may be left', '1:closed:us:a 2:open:eu:b 11:open:a 12:open:b', sub {
                $engine->( jobs( required => [ [ 'or', [ [ 'eq', 'status', 'open' ], [ 'eq', 'region', 'eu' ] ] ] ], may_leave => [qw(status region)] ) )->execute_write( $update->($both) ) } );
            $refused->( "a command's own scope, whatever may be left", sub {
                $engine->( jobs( required => [ [ 'eq', 'status', 'open' ] ], may_leave => ['status'] ) )->execute_write( $update->( $close, scope_predicate => $OPEN ) ) } );
            $refused->( 'a condition of both the command and the domain', sub {
                $loose->execute_write( $update->( $close, scope_predicate => $OPEN ) ) } );
            $refused->( 'an insert, whatever may be left',
                sub { $loose->execute_write( Selecto::Write::Command->new( operation => 'insert', relation => 'us_jobs',
                    assignments => { id => 9, tenant_id => 7, status => 'closed', region => 'eu' } ) ) },
                $kind eq 'duckdb' ? 'query_rule_not_evaluable' : 'query_rule_violation' );
            $accepted->( 'a delete', '2:open:eu:b', sub {
                $host->execute_write( Selecto::Write::Command->new( operation => 'delete', relation => 'us_jobs', predicate => $E->eq( id => 1 ) ) ) } );
        };

        subtest 'a guarding query' => sub {
            plan skip_all => 'DuckDB takes no update from an engine with a tenant' if $kind eq 'duckdb';
            my @seven = ( scope => { tenant => 7 } );
            my $plain = $engine->( scoped(), undef, @seven );
            my $host  = $engine->( scoped(), $OPEN, @seven );
            my $guard = sub { my ( $on, $by, $where ) = @_; $on->execute_write( $on->enforce_query( $update->($close), $by->query->where($where) ) ) };
            $accepted->( "the caller's filter", $closed, sub { $guard->( $plain, $plain, $OPEN ) } );
            $refused->( 'what the engine of the query requires', sub { $guard->( $plain, $host, $E->eq( id => 1 ) ) } );
            my $loose = scoped( required => [ [ 'eq', 'status', 'open' ] ], may_leave => ['status'] );
            $accepted->( 'and what may be left', $closed, sub { $guard->( $engine->( $loose, undef, @seven ), $engine->( $loose, $OPEN, @seven ), $E->eq( id => 1 ) ) } );
            my $portable = Selecto::Write::Operation->new( scoped() )->with_tenant(7)->update($close)->filter( [ 'id', 1 ] );
            $refused->( 'a portable operation', sub {
                $plain->execute_write( $portable->enforce_query( $host->query->where( $E->eq( id => 1 ) ) )->compile(%compile)->{command} ) } );
            $refused->( 'the context of a portable operation', sub {
                $plain->execute_write( $portable->compile( %compile, context => { required_filters => [ [ 'status', 'open' ] ] } )->{command} ) } );
            $accepted->( 'the same, when the status may be left', $closed, sub {
                $engine->( $loose, undef, @seven )->execute_write( Selecto::Write::Operation->new($loose)->with_tenant(7)->update($close)->filter( [ 'id', 1 ] )
                      ->compile( %compile, context => { required_filters => [ [ 'status', 'open' ] ] } )->{command} ) } );
        };

        subtest 'a batch whose operations bring a domain' => sub {
            my $run = sub {
                my ( $host, $raw ) = @_;
                return sub { Selecto::Write::Multi->new->append( one => Selecto::Write::Operation->new($raw)->update($close)->filter( [ 'id', 1 ] ) )
                      ->run( $host, %compile ) };
            };
            my $loose = jobs( required => [ [ 'eq', 'status', 'open' ] ], may_leave => ['status'] );
            $refused->( 'only the operation may leave', $run->( $engine->( jobs(), $OPEN ), $loose ) );
            $refused->( 'only the engine may leave', $run->( $engine->( $loose, $OPEN ), jobs() ) );
            $accepted->( 'both may leave', $closed, $run->( $engine->( $loose, $OPEN ), $loose ) );
        };

        subtest 'the rows of a graph' => sub {
            my $touch = sub { return $update->( { title => 'x' }, metadata => { returning => ['id'] }, expected_count => 1 ) };
            my $child = sub {
                my ( $assignments, %o ) = @_;
                return sub { $engine->( jobs(%o) )->execute_graph( $graph->( $touch->(), $step->( 11, $assignments ), $step->( 12, $assignments ) ) ) };
            };
            my @required = ( step_required => [ [ 'eq', 'state', 'open' ] ] );
            $refused->( 'children that leave', $child->( { state => 'done' }, @required ),
                'cardinality_mismatch' );
            $accepted->( 'children that stay', '1:open:eu:x 2:open:eu:b 11:open:z 12:open:z', $child->( { title => 'z' }, @required ) );
        };

        $db->do("DROP TABLE IF EXISTS $_") for qw(us_steps us_jobs);
        $db->disconnect;
    };
}

done_testing;
