use 5.034;
use strict;
use warnings;
use DBI;
use JSON::PP ();
use Test::More;
use Selecto::API::EngineHandler;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::RowRevision;
use Selecto::SQLite;

# Code of the host runs inside the limits of a domain: the targets of a command or
# of events are looked up as those of any action, and what the code leaves behind is
# checked. And a request with a key is done once. Tenants 1 and 2 both have orders of
# the shared product 7.

my $T = JSON::PP::true;
my $J = JSON::PP->new->canonical->allow_nonref->allow_blessed->convert_blessed;

sub sqlite {
    return DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
}

sub database {
    my ( $dbh, $key ) = @_;
    $dbh->do($_)
      for (
        'CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)',
        'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, region TEXT, state TEXT,'
          . ' product_id INTEGER, note TEXT, paid BOOLEAN, seen_at TIMESTAMP)',
        'CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, sku TEXT)',
        'CREATE TABLE retry_keys (scope_key TEXT, retry_key TEXT, request_hash TEXT,'
          . ' response_json TEXT, PRIMARY KEY (scope_key, retry_key))',
        q{INSERT INTO products VALUES (7, 'Brass tank'), (8, 'Valve')},
        q{INSERT INTO orders VALUES (1, 1, 'north', 'new', 7, 'a', NULL, '2027-01-02 03:04:05'),}
          . q{ (2, 1, 'south', 'sent', 7, 'b', NULL, NULL), (3, 2, 'north', 'new', 7, 'c', NULL, NULL)},
        q{INSERT INTO lines VALUES (11, 1, 1, 'x'), (31, 2, 3, 'y')},
      );
    return $dbh;
}

sub rows {
    my ( $dbh, @tables ) = @_;
    @tables = qw(orders lines retry_keys) unless @tables;
    return $J->encode(
        { map { $_ => $dbh->selectall_arrayref("SELECT * FROM $_ ORDER BY 1") } @tables } );
}

sub document {
    my (%part) = @_;
    my $any = [qw(insert update)];
    return {
        schema_version => 3,
        name           => 'orders',
        source         => {
            source_table => 'orders',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id', %{ $part{rows} // {} } },
            ( $part{revision} ? ( row_revision => { columns => ['note'], required => $T } ) : () ),
            columns => {
                id         => { type => 'integer', write => ['insert'] },
                tenant_id  => { type => 'integer' },
                region     => { type => 'string', ( $part{rows} ? () : ( write => $any ) ) },
                state      => { type => 'string', write => $any },
                product_id => { type => 'integer', write => $any },
                note       => { type => 'string', write => $any, rules => [ { length => { max => 9 }, when => { not_null => $T } } ] },
                paid       => { type => 'boolean' },
                seen_at    => { type => 'naive_datetime' },
                %{ $part{columns} // {} },
            },
            associations => {
                product => { to => 'products', on => { product_id => 'id' }, cardinality => 'one', join => 'left' },
                lines   => { to => 'lines', on => { id => 'order_id' }, cardinality => 'many', join => 'left',
                    owned => $T, write => ['delete'], left_out => 'keep' },
            },
        },
        schemas => {
            products => { source_table => 'products', primary_key => 'id', rows => 'shared',
                columns => { id => { type => 'integer' }, name => { type => 'string' } } },
            lines => { source_table => 'lines', primary_key => 'id', rows => { tenant => 'tenant_id' },
                columns => { id => { type => 'integer' }, tenant_id => { type => 'integer' },
                    order_id => { type => 'integer' }, sku => { type => 'string' } } },
        },
        events => { shipped => { schema_version => 1, data => { by => { type => 'string', required => $T } } } },
        writes => { insert => { returning => ['id', 'note'] }, update => { returning => ['id', 'note'] }, delete => {} },
        actions => $part{actions} // {},
    };
}

sub engine {
    my ( $dbh, $doc, %options ) = @_;
    my $class = $dbh->{Driver}{Name} eq 'Pg' ? 'Selecto::PostgreSQL' : 'Selecto::SQLite';
    eval "require $class; 1" or die $@;
    return Selecto::Engine->new(
        domain  => Selecto::Domain->parse($doc),
        adapter => $class->new( dbh => $dbh ),
        scope   => { tenant => 1 },
        %options,
    );
}

sub code {
    my ($run) = @_;
    return 'OK' if eval { $run->(); 1 };
    my $error = $@;
    return ref($error) && $error->can('code') ? $error->code : "untyped: $error";
}

sub refused {
    my ( $dbh, $code, $run, $label ) = @_;
    my $before = rows($dbh);
    is( code($run), $code, $label );
    is( rows($dbh), $before, "$label: nothing is stored" );
    return;
}

my %open = ( SQLite => \&sqlite );
if ( my $url = $ENV{SELECTO_PERL_TEST_POSTGRES_URL} ) {
    my $there = eval { require DBD::Pg; require Mojo::URL; Mojo::URL->new($url) };
    $open{PostgreSQL} = sub {
        my $dbh = DBI->connect(
            'dbi:Pg:host=' . $there->host . ';port=' . $there->port . ';dbname=' . substr( $there->path, 1 ),
            $there->username, $there->password, { RaiseError => 1, PrintError => 0 } );
        $dbh->do('SET search_path = pg_temp');
        return $dbh;
    } if $there;
}

for my $name ( sort keys %open ) {
    my $fresh = sub { database( $open{$name}->() ) };
    my $ship  = { host => { command => 'ship', counts_as => 'update' }, targets => { max => 1 } };

    # An engine with one command, whose code runs these statements.
    my $host = sub {
        my ( $action, $sql, %more ) = @_;
        my $part = delete $more{part};
        my $dbh  = $fresh->();
        my $asks = [];
        my $e    = engine(
            $dbh,
            document( %{ $part // {} }, actions => { ship => $action } ),
            command_handler => sub {
                my ( $tx, $ask ) = @_;
                push @$asks, $ask;
                $dbh->do($_) for ref($sql) ? @$sql : $sql;
                return $more{answer};
            },
            %{ $more{engine} // {} },
        );
        my $run = sub {
            my %request = @_;
            my $confirmed = delete $request{confirmed};
            return $e->execute_action( $e->plan_action( { action => 'ship', %request } ),
                ( $confirmed ? ( confirmed => $confirmed ) : () ) );
        };
        return ( $dbh, $run, $asks, $e );
    };

    subtest "$name: the targets of a command" => sub {
        my $sql = q{UPDATE orders SET paid = true, seen_at = '2027-01-02 10:00:00' WHERE id = 1};
        my ( $dbh, $run, $asks ) = $host->( $ship, $sql );
        is( $run->( target => 1 )->{result}{affected_rows}, 1, 'one row' );
        is_deeply( [ $asks->[0]{targets}, $asks->[0]{scope} ], [ [ { id => 1 } ], { tenant => 1 } ], 'the code has the keys and the scopes' );
        like( $dbh->selectrow_array('SELECT seen_at FROM orders WHERE id = 1'), qr/\A2027-01-02 10:00:00/, 'its values stay' );
        ( $dbh, $run, $asks ) = $host->( $ship, $sql );
        refused( $dbh, 'cardinality_mismatch', sub { $run->( target => 3 ) }, 'a row of another tenant' );
        refused( $dbh, 'cardinality_mismatch', sub { $run->( target => 99 ) }, 'no row' );
        is( @$asks, 0, 'the code has not run' );

        my %regions = ( part => { rows => { region => 'region' } }, engine => { scope => { tenant => 1, region => 'north' } } );
        ( $dbh, $run, $asks ) = $host->( $ship, $sql, %regions );
        is( code( sub { $run->( target => 1 ) } ), 'OK', 'a row of this region' );
        refused( $dbh, 'cardinality_mismatch', sub { $run->( target => 2 ) }, 'a row of another region' );
        ( $dbh, $run, $asks ) = $host->( $ship, $sql, part => $regions{part} );
        refused( $dbh, 'missing_tenant_scope', sub { $run->( target => 1 ) }, 'a region that the host has not given' );

        ( $dbh, $run, $asks ) = $host->( { %$ship, if => [ [ 'eq', 'state', 'sent' ] ] }, $sql );
        refused( $dbh, 'cardinality_mismatch', sub { $run->( target => 1 ) }, 'a row that the if withholds' );
        is( @$asks, 0, 'the code has not run' );
    };

    subtest "$name: what a command leaves behind" => sub {
        my %wrong = (
            'another tenant'       => [ internal_failure => 'UPDATE orders SET tenant_id = 2 WHERE id = 1' ],
            'another key'          => [ internal_failure => 'UPDATE orders SET id = 50 WHERE id = 1' ],
            'no row'               => [ internal_failure => 'DELETE FROM orders WHERE id = 1' ],
            'a text over the rule' => [ data_rule_failed => q{UPDATE orders SET note = '0123456789' WHERE id = 1} ],
        );
        for my $what ( sort keys %wrong ) {
            my ( $dbh, $run ) = $host->( $ship, $wrong{$what}[1] );
            refused( $dbh, $wrong{$what}[0], sub { $run->( target => 1 ) }, $what );
        }
        my ( $dbh, $run ) = $host->( $ship, q{UPDATE orders SET note = 'z' WHERE id = 1}, answer => { refuse => 'late' } );
        refused( $dbh, 'internal_failure', sub { $run->( target => 1 ) }, 'a reason that the domain does not list' );
        my $listed = { %$ship, host => { %{ $ship->{host} }, refusals => { late => 'Too late.' } } };
        ( $dbh, $run ) = $host->( $listed, q{UPDATE orders SET note = 'z' WHERE id = 1}, answer => { refuse => 'late' } );
        refused( $dbh, 'action_refused', sub { $run->( target => 1 ) }, 'one that it lists' );
    };

    subtest "$name: a command that counts as a delete" => sub {
        my $drop = { host => { command => 'drop', counts_as => 'delete' }, targets => { max => 1 } };
        my ( $dbh, $run ) = $host->( $drop, [ 'DELETE FROM lines WHERE order_id = 1', 'DELETE FROM orders WHERE id = 1' ] );
        is( $run->( target => 1 )->{result}{affected_rows}, 1, 'the row and what stands below it' );
        my %wrong = (
            'rows below are left' => 'DELETE FROM orders WHERE id = 1',
            'it is still there'   => 'DELETE FROM lines WHERE order_id = 1',
            'another tenant'      => 'UPDATE orders SET tenant_id = 2 WHERE id = 1',
        );
        for my $what ( sort keys %wrong ) {
            ( $dbh, $run ) = $host->( $drop, $wrong{$what} );
            refused( $dbh, 'internal_failure', sub { $run->( target => 1 ) }, $what );
        }
    };

    subtest "$name: a command that makes a row" => sub {
        my $make = { host => { command => 'make', counts_as => 'insert' } };
        my $sql  = sub { "INSERT INTO orders (id, tenant_id, region, state, product_id, note) VALUES (40, $_[0], 'north', 'new', $_[1], '$_[2]')" };
        my @made = ( answer => { rows => [ { id => 40 } ] } );
        my ( $dbh, $run ) = $host->( $make, $sql->( 1, 7, 'd' ), @made );
        is( $run->()->{result}{affected_rows}, 1, 'a row of this tenant' );
        for my $wrong (
            [ 'of another tenant',    'internal_failure',     [ 2, 7, 'd' ],          @made ],
            [ 'that breaks a rule',   'data_rule_failed',     [ 1, 7, '0123456789' ], @made ],
            [ 'that is not named',    'internal_failure',     [ 1, 7, 'd' ] ],
            [ 'named with its table', 'internal_failure',     [ 1, 7, 'd' ], answer => { rows => [ { id => 40, tenant_id => 1 } ] } ],
          )
        {
            my ( $what, $code, $values, @answer ) = @$wrong;
            ( $dbh, $run ) = $host->( $make, $sql->(@$values), @answer );
            refused( $dbh, $code, sub { $run->() }, "a row $what" );
        }
    };

    subtest "$name: the revision and the yes of a command" => sub {
        my $sql = q{UPDATE orders SET paid = true WHERE id = 1};
        my ( $dbh, $run ) = $host->( $ship, $sql, part => { revision => 1 } );
        my $token = sub { Selecto::RowRevision->token( { columns => ['note'] }, [ $_[0] ], ['string'] ) };
        refused( $dbh, 'stale_revision', sub { $run->( target => 1, row_revision => $token->('old') ) }, 'a row that has changed' );
        refused( $dbh, 'row_revision_required', sub { $run->( target => 1 ) }, 'without a revision' );
        is( code( sub { $run->( target => 1, row_revision => $token->('a') ) } ), 'OK', 'the row as it was seen' );

        my $asks_first = { %$ship, confirmation => { required => $T, show => ['note'] } };
        ( $dbh, $run, undef, my $e ) = $host->( $asks_first, $sql );
        refused( $dbh, 'action_needs_confirmation', sub { $run->( target => 1 ) }, 'without a yes' );
        my $plan = $e->plan_action( { action => 'ship', target => 1 } );
        my $yes  = { by => 'ann', token => $e->preview_action($plan)->{review}{token} };
        $dbh->do(q{UPDATE orders SET note = 'n' WHERE id = 1});
        refused( $dbh, 'action_confirmation_outdated', sub { $run->( target => 1, confirmed => $yes ) }, 'a yes to other values' );
        $dbh->do(q{UPDATE orders SET note = 'a' WHERE id = 1});
        is( $run->( target => 1, confirmed => $yes )->{confirmed_by}, 'ann', 'a yes to these' );
    };

    subtest "$name: events" => sub {
        my $events = { events => { aggregate => 'order', stream_id => [ 'target', 'id' ], consistency => 'expected_version', possible_events => ['shipped'] },
            targets => { max => 1 } };
        my $dbh = $fresh->();
        my ( @asks, $written );
        my $e = engine( $dbh, document( actions => { ship => $events } ),
            event_handler => sub {
                push @asks, $_[1];
                $dbh->do(q{UPDATE orders SET note = 'z' WHERE id = 1});
                return { events => $written };
            } );
        my $run = sub { $e->execute_action( $e->plan_action( { action => 'ship', @_ } ) ) };
        refused( $dbh, 'expected_version_required', sub { $run->( target => 1 ) }, 'without a version' );
        refused( $dbh, 'cardinality_mismatch', sub { $run->( target => 3, expected_version => 4 ) }, 'the stream of a row of another tenant' );
        is( @asks, 0, 'the code has not run' );
        for my $wrong ( [ other => { by => 'x' } ], [ shipped => {} ], [ shipped => { by => 'x', why => 'y' } ], [ shipped => { by => 7 } ] ) {
            $written = [ { event => $wrong->[0], data => $wrong->[1] } ];
            refused( $dbh, 'internal_failure', sub { $run->( target => 1, expected_version => 4 ) }, 'the event ' . $J->encode($wrong) );
        }
        $written = [ { event => 'shipped', data => { by => 'ann' } } ];
        my $result = $run->( target => 1, expected_version => 4 )->{result};
        is_deeply( $result->{stream}, { aggregate => 'order', id => 1 }, 'the stream' );
        is( $asks[-1]{expected_version}, 4, 'the code has the version' );
    };

    subtest "$name: a request with a key is done once" => sub {
        my $dbh     = $fresh->();
        my $handler = Selecto::API::EngineHandler->new( retry_key_table => 'retry_keys' );
        my $ann     = { context => { user => 'ann' } };
        my $ask     = sub {
            my ( $note, $options, %more ) = @_;
            my $e = engine( $dbh, document( columns => delete( $more{columns} ) // {} ), %$options );
            return $handler->write( $e, { operation => 'update', assignments => { note => $note }, returning => [ 'id', 'note' ],
                filters => [ { field => 'id', op => 'eq', value => 1 } ], retry_key => 'key-4567-0123456789', %more } );
        };
        refused( $dbh, 'data_rule_failed', sub { $ask->( '0123456789', $ann ) }, 'a write that a rule refuses' );
        is( $ask->( 'p', $ann )->{repeated}, undef, 'its key is free, and the write is done' );
        unlike( rows( $dbh, 'retry_keys' ), qr/"p|\\"p/, 'the table of the keys has no value of a row' );
        $dbh->do(q{UPDATE orders SET note = 'q' WHERE id = 1});
        my $again = $ask->( 'p', $ann );
        is_deeply( [ $again->{repeated}, $again->{values} ], [ $T, { id => 1, note => 'q' } ], 'again: the row as it is now' );
        is( $dbh->selectrow_array('SELECT note FROM orders WHERE id = 1'), 'q', 'and nothing is written' );
        refused( $dbh, 'retry_key_reused', sub { $ask->( 'r', $ann ) }, 'the key with another request' );
        is( code( sub { $ask->( 's', { context => { user => 'ben' } } ) } ), 'OK', 'the same key of another person' );
        is( $dbh->selectrow_array('SELECT note FROM orders WHERE id = 1'), 's', 'is a request of its own' );
        $dbh->do('UPDATE orders SET tenant_id = 2 WHERE id = 1');
        is( $ask->( 'p', $ann )->{values}, undef, 'a row that is no longer theirs is not shown' );
        refused( $dbh, 'invalid_api_write', sub { $ask->( 'p', $ann, retry_key => $_ ) }, 'the key ' . $J->encode($_) )
          for 'short', 'key with spaces 0123', 'k' x 129, [ 'key-4567-0123456789' ];
    };

    subtest "$name: case-only citext change is detected by host command update" => sub {
        my $citext_part = {
            columns => {
                note => {
                    type  => 'citext',
                    write => [qw(insert update)],
                    rules => [ { pattern => '[A-Z]+', stage => 'input', when => { not_null => $T } } ],
                },
            },
        };
        my ( $dbh, $run ) = $host->( $ship, [q{UPDATE orders SET note = 'ab' WHERE id = 1}], part => $citext_part );
        $dbh->do(q{UPDATE orders SET note = 'AB' WHERE id = 1});
        refused( $dbh, 'data_rule_failed', sub { $run->( target => 1 ) }, 'AB -> ab on citext runs input pattern rule and rolls back' );

        # Unchanged identical case succeeds even with uppercase pattern rule
        ( $dbh, $run ) = $host->( $ship, [q{UPDATE orders SET note = 'AB' WHERE id = 1}], part => $citext_part );
        $dbh->do(q{UPDATE orders SET note = 'AB' WHERE id = 1});
        is( code( sub { $run->( target => 1 ) } ), 'OK', 'AB -> AB unchanged on citext succeeds' );

        # Candidate-stage rule on citext is also not silently bypassed on AB -> ab
        my $cand_part = {
            columns => {
                note => {
                    type      => 'citext',
                    write     => [qw(insert update)],
                    normalize => ['uppercase'],
                },
            },
        };
        ( $dbh, $run ) = $host->( $ship, [q{UPDATE orders SET note = 'ab' WHERE id = 1}], part => $cand_part );
        $dbh->do(q{UPDATE orders SET note = 'AB' WHERE id = 1});
        refused( $dbh, 'required_data_rule_pending', sub { $run->( target => 1 ) }, 'AB -> ab on normalized citext is not skipped as unchanged' );
    };
}

done_testing;
