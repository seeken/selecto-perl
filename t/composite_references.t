use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 't/lib';
use Selecto;
use Selecto::Domain           ();
use Selecto::Engine           ();
use Selecto::Expression       ();
use Selecto::Write            ();
use Selecto::Write::Operation ();
use TestDatabases             ();

# A place is known by its region and its number. A visit names one with both columns: it
# has to be there, and be the tenant's own or shared. Place n-1 is of tenant 10, s-1 of
# tenant 20, and hall n-1 belongs to all. Synthetic data only.

my $YES  = JSON::PP::true;
my $MISS = 'cardinality_mismatch';
my $E    = 'Selecto::Expression';
my @BOTH = ( write => [ 'insert', 'update' ] );
my @NEW  = ( write => ['insert'] );
my %ONE  = ( join => 'left', cardinality => 'one' );

my @SETUP = (
    'CREATE TABLE cr_places (region VARCHAR(9), num INT, tenant_id INT, PRIMARY KEY (region, num))',
    'CREATE TABLE cr_halls (region VARCHAR(9), num INT, PRIMARY KEY (region, num))',
    'CREATE TABLE cr_visits (id INT PRIMARY KEY, tenant_id INT, region VARCHAR(9), num INT, note VARCHAR(9), UNIQUE (tenant_id, id))',
    'CREATE TABLE cr_marks (id INT PRIMARY KEY, tenant_id INT, visit_id INT, region VARCHAR(9), num INT)',
    'CREATE TABLE cr_stops (id INT PRIMARY KEY, visit_id INT, region VARCHAR(9), num INT)',
    "INSERT INTO cr_places VALUES ('n',1,10),('n',2,20),('n',3,10),('s',1,20),('s',3,10)",
    "INSERT INTO cr_halls VALUES ('n',1)",
    "INSERT INTO cr_visits VALUES (1,10,'n',1,'k'),(2,10,NULL,1,'k'),(3,20,'s',1,'k')",
);
my @TABLES = qw(cr_places cr_halls cr_visits cr_marks cr_stops);

sub column { my ( $type, @more ) = @_; return { type => $type, @more } }

sub place_columns {
    my (@more) = @_;
    return { region => column('string'), num => column('integer'), map { $_ => column('integer') } @more };
}

sub document {
    my (%associations) = @_;
    my $stops = delete $associations{stops};
    return {
        schema_version => 3,
        name           => 'visits',
        source         => {
            source_table => 'cr_visits',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id        => column( 'integer', @NEW ),
                tenant_id => column('integer'),
                region    => column( 'string',  @BOTH ),
                num       => column( 'integer', @BOTH ),
                note      => column( 'string',  @BOTH ),
            },
            associations => {
                %associations,
                $stops
                ? (
                    stops => {
                        to          => 'stops',
                        on          => { id => 'visit_id' },
                        join        => 'left',
                        cardinality => 'many',
                        owned       => $YES,
                        write       => [ 'insert', 'update' ],
                    }
                  )
                : (),
            },
        },
        schemas => {
            places => {
                source_table => 'cr_places',
                primary_key  => [ 'region', 'num' ],
                rows         => { tenant => 'tenant_id' },
                columns      => place_columns('tenant_id'),
            },
            halls => {
                source_table => 'cr_halls',
                primary_key  => [ 'region', 'num' ],
                rows         => 'shared',
                columns      => place_columns(),
            },
            stops => {
                source_table => 'cr_stops',
                primary_key  => 'id',
                rows         => 'owned',
                columns      => {
                    id       => column( 'integer', @NEW ),
                    visit_id => column('integer'),
                    region   => column( 'string',  @BOTH ),
                    num      => column( 'integer', @BOTH ),
                },
                associations => { place => { to => 'places', on => { region => 'region', num => 'num' }, %ONE } },
            },
        },
        writes => { insert => {}, update => {}, upsert => { conflict_targets => [ [ 'tenant_id', 'id' ] ] } },
    };
}

# A mark joins a visit to a place. Only the visit says so, with its association through it.
sub marks {
    my $document = document();
    my $marks    = {
        source_table => 'cr_marks',
        primary_key  => 'id',
        rows         => { tenant => 'tenant_id' },
        columns      => {
            id        => column( 'integer', @NEW ),
            tenant_id => column('integer'),
            visit_id  => column( 'integer', @BOTH ),
            region    => column( 'string',  @BOTH ),
            num       => column( 'integer', @BOTH ),
        },
    };
    my $visits = $document->{source};
    delete $_->{write} for values %{ $visits->{columns} };
    $visits->{associations} = {
        places => {
            to          => 'places',
            join        => 'left',
            cardinality => 'many',
            through     => { schema => 'marks', from => { id => 'visit_id' }, to => { region => 'region', num => 'num' } },
        },
    };
    return {
        %$document,
        name    => 'marks',
        source  => { %$marks, associations => { visit => { to => 'visits', on => { visit_id => 'id' }, %ONE } } },
        schemas => { visits => $visits, places => $document->{schemas}{places}, marks => $marks },
        writes  => { insert => {}, update => {} },
    };
}

my $ON    = { region => 'region', num => 'num' };
my $PLACE = { to => 'places', on => $ON, %ONE };
my $HALL  = { to => 'halls', on => $ON, %ONE };

sub add    { return { operation => 'insert', assignments => {@_} } }
sub change { my ( $id, @set ) = @_; return { operation => 'update', assignments => {@set}, predicate => $E->eq( 'id', $id ) } }

my @CASES = (
    [ 'a new row names a place of its own tenant', { place => $PLACE }, add( id => 9, region => 'n', num => 1 ), 'ok' ],
    [ 'one of another tenant',     { place => $PLACE }, add( id => 9, region => 's', num => 1 ), $MISS ],
    [ 'one that is not there',     { place => $PLACE }, add( id => 9, region => 'x', num => 1 ), $MISS ],
    [ 'nobody: one is empty',      { place => $PLACE }, add( id => 9, region => undef, num => 1 ), 'ok' ],
    [ 'nobody: none is given',     { place => $PLACE }, add( id => 9, note   => 'x' ), 'ok' ],
    [ 'only one column is given',  { place => $PLACE }, add( id => 9, num    => 1 ), 'invalid_write' ],
    [ 'an update of both, own',    { place => $PLACE }, change( 1, region => 's', num => 3 ), 'ok' ],
    [ 'an update of both, other',  { place => $PLACE }, change( 1, region => 's', num => 1 ), $MISS ],
    [ 'an update of one, own',     { place => $PLACE }, change( 1, num    => 3 ), 'ok' ],
    [ 'an update of one, other',   { place => $PLACE }, change( 1, num    => 2 ), $MISS ],
    [ 'the other one, other',      { place => $PLACE }, change( 1, region => 's' ), $MISS ],
    [ 'an update to nobody',       { place => $PLACE }, change( 1, region => undef ), 'ok' ],
    [ 'the stored one is empty',   { place => $PLACE }, change( 2, num    => 2 ), 'ok' ],
    [ 'then it is given',          { place => $PLACE }, change( 2, region => 's' ), $MISS ],
    [ 'an update of another column', { place => $PLACE }, change( 1, note => 'x' ), 'ok' ],
    [ 'two associations, one table', { place => $PLACE, again => { %$PLACE, where => [ [ 'gt', 'num', 0 ] ] } },
        add( id => 9, region => 's', num => 1 ), $MISS ],
    [ 'two tables',                { place => $PLACE, hall => $HALL }, add( id => 9, region => 'n', num => 1 ), 'unsupported_feature' ],
    [ 'a shared one',              { hall  => $HALL }, add( id => 9, region => 'n', num => 1 ), 'ok' ],
    [ 'a shared one, not there',   { hall  => $HALL }, add( id => 9, region => 's', num => 1 ), $MISS ],
    [ 'the tenant is compared too', { place => { %$PLACE, on => { %$ON, tenant_id => 'tenant_id' } } },
        add( id => 9, region => 's', num => 1 ), $MISS ],
    [ 'a hidden association',      { place => { %$PLACE, hidden => $YES } }, add( id => 9, region => 's', num => 1 ), $MISS ],
);

my %UPSERT = ( operation => 'upsert', conflict_target => [ 'tenant_id', 'id' ] );
my @UPSERTS = (
    [ 'an upsert, own',             { region => 'n', num => 3 }, [qw(region num)], 'ok' ],
    [ 'an upsert, other tenant',    { region => 's', num => 1 }, [qw(region num)], $MISS ],
    [ 'an upsert that changes one', { region => 'n', num => 3 }, ['num'],          'invalid_write' ],
);

sub outcome {
    my ($run) = @_;
    return 'ok' if eval { $run->(); 1 };
    return ref($@) ? $@->code : "$@";
}

# DuckDB takes no write from an engine with a tenant.
for my $name ( grep { $_ ne 'duckdb' } TestDatabases::names() ) {
    my $dbh     = TestDatabases::connect_to($name);
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
    my $fresh   = sub { $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES; $dbh->do($_) for @SETUP };
    my $stored  = sub {
        join ';', map { join ',', map { $_ // '-' } @$_ }
          @{ $dbh->selectall_arrayref("SELECT * FROM $_[0] ORDER BY id") };
    };
    my $engine = sub {
        Selecto::Engine->new(
            domain        => Selecto::Domain->parse( $_[0] ),
            adapter       => $adapter,
            scope         => { tenant => 10 },
            write_context => { tenant_id => 10 }
        );
    };
    my $check = sub {
        my ( $label, $table, $want, $run ) = @_;
        $fresh->();
        my $before = $stored->($table);
        is outcome($run), $want, "$name: $label";
        my $after = $stored->($table);
        $want eq 'ok' ? isnt( $after, $before, '  written' ) : is( $after, $before, '  nothing written' );
    };
    for my $case (@CASES) {
        my ( $label, $associations, $command, $want ) = @$case;
        $check->( $label, 'cr_visits', $want, sub {
            $engine->( document(%$associations) )
              ->execute_write( Selecto::Write::Command->new( relation => 'cr_visits', %$command ) );
        } );
    }
    for my $case (
        [ 'a join table, own',          { region => 'n', num => 1 }, 'ok' ],
        [ 'a join table, other tenant', { region => 's', num => 1 }, $MISS ],
      )
    {
        my ( $label, $row, $want ) = @$case;
        $check->( $label, 'cr_marks', $want, sub {
            $engine->( marks() )->execute_write( Selecto::Write::Command->new(
                    relation => 'cr_marks', %{ add( id => 1, visit_id => 1, %$row ) } ) );
        } );
    }
    for my $case (@UPSERTS) {
        my ( $label, $row, $updated, $want ) = @$case;
        $check->( $label, 'cr_visits', $want, sub {
            my $bound = $engine->( document( place => $PLACE ) );
            $bound->write->upsert->assignments( id => 1, tenant_id => 10, %$row )
                  ->conflict_target(qw(tenant_id id))->upsert_update_fields(@$updated)->execute;
        } );
    }
    for my $case (
        [ 'a row below, own',          { region => 'n', num => 1 }, 'ok' ],
        [ 'a row below, other tenant', { region => 's', num => 1 }, $MISS ],
      )
    {
        my ( $label, $row, $want ) = @$case;
        $check->( $label, 'cr_stops', $want, sub {
            my $document = document( stops => 1 );
            my $command  = Selecto::Write::Operation->new($document)
              ->update( { note => 'x', stops => { create => [ { id => 1, %$row } ] } } )->filter( [ 'id', 1 ] )
              ->compile( context => { tenant_id => 10 } )->{command};
            $engine->($document)->execute_graph($command);
        } );
    }
    $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    $dbh->disconnect;
}

done_testing;
