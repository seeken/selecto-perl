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
    return { source_table => $table, primary_key => 'id', fields => [ sort keys %$columns ], associations => {},
        columns => { map { ( $_ => { type => $columns->{$_} } ) } keys %$columns }, %o };
}

sub writes {
    my ( $columns, $may_leave ) = @_;
    return { operations => { map { ( $_ => { enabled => $T, bulk => $T } ) } qw(insert update delete) },
        fields => { map { ( $_ => { insertable => $T, ( $_ eq 'tenant_id' ? () : ( updatable => $T ) ) } ) } keys %$columns },
        ( $may_leave ? ( scope => { may_leave => $may_leave } ) : () ) };
}

# %o: may_leave, required (filters), and the same for the steps of a job.
sub jobs {
    my (%o) = @_;
    my $writes = writes( \%JOB, $o{may_leave} );
    $writes->{transitions}   = { status => { open => [ 'open', 'closed' ] } };
    $writes->{relationships} = { steps => { writable => $T, ownership => 'owned', cardinality => 'many', table => 'us_steps',
        parent_key => 'id', child_key => 'job_id', identity_fields => ['id'], allowed_ops => [qw(insert update delete)],
        domain => { schema_version => 1, name => 'steps', schemas => {}, joins => {}, source => relation( us_steps => \%STEP ),
            writes => writes( \%STEP, $o{step_may_leave} ), ( $o{step_required} ? ( required_filters => $o{step_required} ) : () ) } } };
    return { schema_version => 1, name => 'jobs', schemas => {}, joins => {},
        source => relation( us_jobs => \%JOB, tenant_field => 'tenant_id' ), writes => $writes,
        actions => { close => { type => 'transition', scope => 'row',
            transition => { field => 'status', from => 'open', to => 'closed' },
            execution  => { kind => 'updato', operation => 'update', set => { status => 'closed' } } } },
        ( $o{required} ? ( required_filters => $o{required} ) : () ) };
}

# The same with the tenant column in writes.scope, for an engine with a tenant.
sub scoped {
    my $raw = jobs(@_);
    $raw->{source}{tenant_field} = 'tenant_id';
    $raw->{writes}{scope}{tenant} = { required => $T, field => 'tenant_id', satisfied_by => ['trusted_context'] };
    return $raw;
}

sub code_of {
    my ($work) = @_;
    return 'ok' if eval { $work->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

subtest 'the declaration' => sub {
    my $parse = sub { my ($scope) = @_; my $raw = jobs(); $raw->{writes}{scope} = $scope; return Selecto::Domain->parse($raw) };
    for my $case ( [ 'no list' => 'status' ], [ 'an empty list' => [] ], [ 'null' => undef ], [ 'an unknown field' => ['nope'] ],
        [ 'a field twice' => [qw(status status)] ], [ 'the tenant field' => [qw(status tenant_id)] ], [ 'a value that is no name' => [ {} ] ] )
    {
        is code_of( sub { $parse->( { may_leave => $case->[1] } ) } ), 'invalid_domain', "$case->[0] is refused";
    }
    my $scope = { tenant => { field => 'region' }, may_leave => ['region'] };
    is code_of( sub { my $raw = jobs(); delete $raw->{source}{tenant_field}; $raw->{writes}{scope} = $scope; Selecto::Domain->parse($raw) } ),
      'invalid_tenant_field', 'the tenant field of writes.scope is refused';
    my $domain = $parse->( { may_leave => [qw(status region)] } );
    is_deeply $domain->write_may_leave, [qw(status region)], 'a list without a tenant scope is accepted';
    is_deeply $domain->as_contract->{writes}{scope}, { may_leave => [qw(status region)] }, 'the contract contains it';
    isnt $domain->fingerprint, Selecto::Domain->parse( jobs() )->fingerprint, 'the fingerprint covers it';
    is_deeply( Selecto::Domain->parse( jobs() )->write_may_leave, [], 'without it the list is empty' );
    my $second = Selecto::Domain->parse( Selecto::Domain->parse( jobs( may_leave => ['status'] ) )->schema_diagnostics->[0]{document} );
    is $second->schema_version, 2, 'it has a place in a document of schema 2';
    is_deeply $second->write_may_leave, ['status'], 'and is kept there';
    my $raw = jobs( may_leave => ['region'] );
    delete $raw->{source}{tenant_field};
    is code_of( sub { Selecto::Domain->parse($raw)->with_tenant_field('region') } ), 'invalid_domain', 'nor can it become the tenant field';
};

my @backends = TestSavedViews->backends;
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
            'required_filters'       => sub { ( jobs( required => [ [ 'status', 'open' ] ], @_ ) ) },
            'a required predicate'   => sub { ( jobs(@_), $OPEN ) },
            'filters of the context' => sub { ( jobs(@_), undef, write_context => { required_filters => [ [ 'status', 'open' ] ] } ) },
        );
        for my $way ( sort keys %ways ) {
            for my $source ( sort keys %required ) {
                my @strict = $required{$source}->();
                my @loose  = $required{$source}->( may_leave => ['status'] );
                $refused->( "$way, $source", sub { $ways{$way}->( $engine->(@strict), $strict[0] ) } );
                $accepted->( "$way, $source, and the status may be left", $closed, sub { $ways{$way}->( $engine->(@loose), $loose[0] ) } );
            }
        }

        subtest 'which conditions bind' => sub {
            my $host = $engine->( jobs(), $E->all( $OPEN, $EU ) );
            $accepted->( 'an update that stays', '1:open:eu:x 2:open:eu:b 11:open:a 12:open:b', sub { $host->execute_write( $update->( { title => 'x' } ) ) } );
            $refused->( 'a value that makes the condition unknown', sub { $host->execute_write( $update->( { region => undef } ) ) } );
            $refused->( 'one row of two', sub {
                $engine->( jobs(), $E->any( $OPEN, $E->eq( title => 'b' ) ) )
                  ->execute_write( $update->( $close, predicate => $E->in( id => [ 1, 2 ] ), expected_count => 2 ) ) } );
            my $loose = $engine->( jobs( may_leave => ['status'] ), $E->all( $OPEN, $EU ) );
            $refused->( 'the other condition', sub { $loose->execute_write( $update->( { region => 'us' } ) ) } );
            my $mixed = $E->any( $OPEN, $EU );
            my $both  = { status => 'closed', region => 'us' };
            $refused->( 'a condition that reads another field too', sub {
                $engine->( jobs( may_leave => ['status'] ), $mixed )->execute_write( $update->($both) ) } );
            $accepted->( 'a condition on two fields that may be left', '1:closed:us:a 2:open:eu:b 11:open:a 12:open:b', sub {
                $engine->( jobs( may_leave => [qw(status region)] ), $mixed )->execute_write( $update->($both) ) } );
            $refused->( "a command's own scope, whatever may be left", sub {
                $engine->( jobs( may_leave => ['status'] ) )->execute_write( $update->( $close, scope_predicate => $OPEN ) ) } );
            $refused->( 'a condition of both the command and the domain', sub {
                $loose->execute_write( $update->( $close, scope_predicate => $OPEN ) ) } );
            $refused->( 'an insert, whatever may be left',
                sub { $loose->execute_write( Selecto::Write::Command->new( operation => 'insert', relation => 'us_jobs',
                    assignments => { id => 9, tenant_id => 7, status => 'closed', region => 'eu' } ) ) },
                $kind eq 'duckdb' ? 'query_rule_not_evaluable' : 'query_rule_violation' );
            $accepted->( 'a delete', '2:open:eu:b 11:open:a 12:open:b', sub {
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
            my $loose = scoped( may_leave => ['status'] );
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
            my $loose = jobs( may_leave => ['status'] );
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
            my @required = ( step_required => [ [ 'state', 'open' ] ] );
            $refused->( 'children that leave', $child->( { state => 'done' }, @required ) );
            $accepted->( 'children that may leave', '1:open:eu:x 2:open:eu:b 11:done:a 12:done:b',
                $child->( { state => 'done' }, @required, step_may_leave => ['state'] ) );
            $accepted->( 'children that stay', '1:open:eu:x 2:open:eu:b 11:open:z 12:open:z', $child->( { title => 'z' }, @required ) );
        };

        $db->do("DROP TABLE IF EXISTS $_") for qw(us_steps us_jobs);
        $db->disconnect;
    };
}

done_testing;
