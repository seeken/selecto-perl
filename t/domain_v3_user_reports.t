use 5.034;
use strict;
use warnings;
use Test::More;
use DBI      ();
use JSON::PP ();
use Selecto;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::Expression;

my $x = 'Selecto::Expression';

# 1. Two-column `on` and two-column `through` to-many collections in Selecto::SQL
{
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 } );

    $dbh->do('CREATE TABLE clients (account_id INTEGER NOT NULL, client_code TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY (account_id, client_code))');
    $dbh->do('CREATE TABLE orders (id INTEGER PRIMARY KEY, account_id INTEGER NOT NULL, client_code TEXT NOT NULL, ref TEXT NOT NULL)');
    $dbh->do('CREATE TABLE order_notes (id INTEGER PRIMARY KEY, account_id INTEGER NOT NULL, order_ref TEXT NOT NULL, body TEXT NOT NULL)');
    $dbh->do('CREATE TABLE inspection_photos (account_id INTEGER NOT NULL, inspection_id INTEGER NOT NULL, photo_id INTEGER NOT NULL, PRIMARY KEY (account_id, inspection_id, photo_id))');
    $dbh->do('CREATE TABLE photos (account_id INTEGER NOT NULL, photo_id INTEGER NOT NULL, filename TEXT NOT NULL, PRIMARY KEY (account_id, photo_id))');
    $dbh->do('CREATE TABLE inspections (account_id INTEGER NOT NULL, inspection_id INTEGER NOT NULL, title TEXT NOT NULL, PRIMARY KEY (account_id, inspection_id))');

    $dbh->do(q{INSERT INTO clients VALUES (1, 'C1', 'Acme A1'), (2, 'C1', 'Beta A2')});
    $dbh->do(q{INSERT INTO orders VALUES (10, 1, 'C1', 'ORD-1'), (11, 1, 'C1', 'ORD-2'), (20, 2, 'C1', 'ORD-9')});
    $dbh->do(q{INSERT INTO order_notes VALUES (100, 1, 'ORD-1', 'ok-a1'), (200, 2, 'ORD-1', 'wrong-account')});

    $dbh->do(q{INSERT INTO inspections VALUES (1, 50, 'Roof A1'), (2, 50, 'Roof A2')});
    $dbh->do(q{INSERT INTO photos VALUES (1, 7, 'a1_p7.jpg'), (1, 8, 'a1_p8.jpg'), (2, 7, 'a2_p7.jpg')});
    $dbh->do(q{INSERT INTO inspection_photos VALUES (1, 50, 7), (1, 50, 8), (2, 50, 7)});

    my $client_domain = Selecto::Domain->parse( {
        schema_version => 3,
        name           => 'Clients',
        source         => {
            source_table => 'clients',
            rows         => 'shared',
            primary_key  => [ 'account_id', 'client_code' ],
            columns      => {
                account_id  => { type => 'integer' },
                client_code => { type => 'string' },
                name        => { type => 'string' },
            },
            associations => {
                orders => {
                    to          => 'orders',
                    cardinality => 'many',
                    join        => 'left',
                    on          => {
                        account_id  => 'account_id',
                        client_code => 'client_code',
                    },
                },
            },
        },
        schemas => {
            orders => {
                source_table => 'orders',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id          => { type => 'integer' },
                    account_id  => { type => 'integer' },
                    client_code => { type => 'string' },
                    ref         => { type => 'string' },
                },
                associations => {
                    notes => {
                        to          => 'order_notes',
                        cardinality => 'many',
                        join        => 'left',
                        on          => {
                            account_id => 'account_id',
                            ref        => 'order_ref',
                        },
                    },
                },
            },
            order_notes => {
                source_table => 'order_notes',
                rows         => 'shared',
                primary_key  => 'id',
                columns      => {
                    id         => { type => 'integer' },
                    account_id => { type => 'integer' },
                    order_ref  => { type => 'string' },
                    body       => { type => 'string' },
                },
            },
        },
    } );

    my $engine = Selecto::Engine->new(
        domain  => $client_domain,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
    );

    my $q = $engine->query->select(
        'account_id',
        'name',
        $x->related_collection(
            'orders',
            [
                'ref',
                {
                    key        => 'notes',
                    expression => $x->related_collection( 'orders.notes', ['body'] ),
                },
            ],
            order_by => [ [ 'id', 'asc' ] ],
            limit    => 10,
        )->as('orders'),
    )->order_by('account_id');

    my $sql = $engine->compile($q)->{sql};
    unlike( $sql, qr/ARRAY\(0x/, 'two-column on collection SQL never stringifies arrayrefs' );
    like( $sql, qr/c_orders\.account_id\s*=\s*s0\.account_id/, 'two-column on binds account_id' );
    like( $sql, qr/c_orders\.client_code\s*=\s*s0\.client_code/, 'two-column on binds client_code' );
    like( $sql, qr/c_orders_notes\.account_id\s*=\s*c_orders\.account_id/, 'nested two-column on binds account_id' );
    like( $sql, qr/c_orders_notes\.order_ref\s*=\s*c_orders\."ref"/, 'nested two-column on binds order_ref' );

    my $res = $engine->all($q);
    is_deeply(
        $res->{rows},
        [
            [
                1,
                'Acme A1',
                [
                    { ref => 'ORD-1', notes => [ { body => 'ok-a1' } ] },
                    { ref => 'ORD-2', notes => [] },
                ],
            ],
            [
                2,
                'Beta A2',
                [
                    { ref => 'ORD-9', notes => [] },
                ],
            ],
        ],
        'two-column on collection (with bounded nested two-column collection) returns exact isolated rows'
    );

    # Two-column `through` collection
    my $insp_domain = Selecto::Domain->parse( {
        schema_version => 3,
        name           => 'Inspections',
        source         => {
            source_table => 'inspections',
            rows         => 'shared',
            primary_key  => [ 'account_id', 'inspection_id' ],
            columns      => {
                account_id    => { type => 'integer' },
                inspection_id => { type => 'integer' },
                title         => { type => 'string' },
            },
            associations => {
                photos => {
                    to          => 'photos',
                    cardinality => 'many',
                    join        => 'left',
                    through     => {
                        schema => 'inspection_photos',
                        from   => {
                            account_id    => 'account_id',
                            inspection_id => 'inspection_id',
                        },
                        to => {
                            account_id => 'account_id',
                            photo_id   => 'photo_id',
                        },
                    },
                },
            },
        },
        schemas => {
            inspection_photos => {
                source_table => 'inspection_photos',
                rows         => 'shared',
                primary_key  => [ 'account_id', 'inspection_id', 'photo_id' ],
                columns      => {
                    account_id    => { type => 'integer' },
                    inspection_id => { type => 'integer' },
                    photo_id      => { type => 'integer' },
                },
            },
            photos => {
                source_table => 'photos',
                rows         => 'shared',
                primary_key  => [ 'account_id', 'photo_id' ],
                columns      => {
                    account_id => { type => 'integer' },
                    photo_id   => { type => 'integer' },
                    filename   => { type => 'string' },
                },
            },
        },
    } );

    my $insp_engine = Selecto::Engine->new(
        domain  => $insp_domain,
        adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ),
    );

    my $iq = $insp_engine->query->select(
        'account_id',
        'title',
        $x->related_collection(
            'photos',
            [ 'photo_id', 'filename' ],
            order_by => [ [ 'photo_id', 'asc' ] ],
        )->as('photos'),
    )->order_by('account_id');

    my $isql = $insp_engine->compile($iq)->{sql};
    unlike( $isql, qr/ARRAY\(0x/, 'two-column through collection SQL never stringifies arrayrefs' );
    like( $isql, qr/ct_photos\.account_id\s*=\s*c_photos\.account_id/, 'through.to binds account_id' );
    like( $isql, qr/ct_photos\.photo_id\s*=\s*c_photos\.photo_id/, 'through.to binds photo_id' );
    like( $isql, qr/ct_photos\.account_id\s*=\s*s0\.account_id/, 'through.from binds account_id' );
    like( $isql, qr/ct_photos\.inspection_id\s*=\s*s0\.inspection_id/, 'through.from binds inspection_id' );

    my $ires = $insp_engine->all($iq);
    is_deeply(
        $ires->{rows},
        [
            [
                1,
                'Roof A1',
                [
                    { photo_id => 7, filename => 'a1_p7.jpg' },
                    { photo_id => 8, filename => 'a1_p8.jpg' },
                ],
            ],
            [
                2,
                'Roof A2',
                [
                    { photo_id => 7, filename => 'a2_p7.jpg' },
                ],
            ],
        ],
        'two-column through collection returns exact account-isolated photos'
    );
}

# 2. Selecto::Domain::Overlay and Selecto::Domain::Schema load Selecto::Domain::Check
{
    my $overlay_code = q{
        use Selecto::Domain::Overlay;
        eval {
            Selecto::Domain::Overlay->compose(
                {
                    schema_version => 3,
                    name           => 'Orders',
                    source         => {
                        source_table => 'orders',
                        rows         => 'shared',
                        primary_key  => 'id',
                        columns      => { id => { type => 'integer' } },
                    },
                },
                {
                    source => { source_table => 'other_table' },
                }
            );
        };
        my $err = $@;
        die "no error" unless $err;
        die "not Selecto::Error: $err" unless ref($err) && $err->isa('Selecto::Error');
        print $err->code, "|", join('.', @{ $err->details->{path} // [] }), "\n";
    };
    open my $fh, '-|', $^X, '-Ilib', '-e', $overlay_code or die "spawn failed: $!";
    my $out = do { local $/; <$fh> };
    close $fh;
    is( $?, 0, 'Overlay refusal in fresh process does not die with Undefined subroutine' );
    like( $out, qr/\Aoverlay_changes_base\|source\.source_table\n\z/, 'Overlay refusal reports structured code and path' );

    my $schema_code = q{
        use Selecto::Domain::Schema;
        my $errs = Selecto::Domain::Schema->metadata_errors({
            schema_version => 3,
            name           => 'Bad',
            source         => {
                source_table => 't',
                columns      => { id => { type => 'integer' } },
            },
        });
        die "expected errors" unless ref($errs) eq 'ARRAY' && @$errs;
        print $errs->[0]{code}, "|", join('.', @{ $errs->[0]{path} // [] }), "\n";
    };
    open my $sfh, '-|', $^X, '-Ilib', '-e', $schema_code or die "spawn failed: $!";
    my $sout = do { local $/; <$sfh> };
    close $sfh;
    is( $?, 0, 'Schema->metadata_errors in fresh process does not die with Undefined subroutine' );
    like( $sout, qr/\A[a-z_]+\|/, 'Schema->metadata_errors returns structured error with path' );
}

done_testing;
