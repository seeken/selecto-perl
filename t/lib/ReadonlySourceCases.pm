package ReadonlySourceCases;

# A domain whose source is read-only (source.source_kind is 'view' or
# 'materialized_view' in Domain v3) refuses insert, update, delete and upsert
# through the generic API write handler and through the core, before any SQL.
# Used by t/api_readonly_source.t (SQLite) and t/api_readonly_source_live.t
# (PostgreSQL). Synthetic data only.

use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::API                ();
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Write              ();

my $T = JSON::PP::true;
my $F = JSON::PP::false;

sub _ddl {
    my ($kind) = @_;
    my $id   = $kind eq 'postgresql' ? 'SERIAL PRIMARY KEY' : 'INTEGER PRIMARY KEY';
    my $temp = $kind eq 'postgresql' ? 'TEMP '              : '';
    return (
        "CREATE ${temp}TABLE ro_shelves (id $id, code TEXT NOT NULL UNIQUE, label TEXT)",
        "CREATE ${temp}TABLE ro_books (id $id, shelf_id INTEGER NOT NULL REFERENCES ro_shelves(id), title TEXT)",
    );
}

sub _relation {
    my ( $table, %columns ) = @_;
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %columns ],
        columns      => {
            map {
                ( $_ => ref( $columns{$_} ) eq 'HASH' ? $columns{$_} : { type => $columns{$_} } )
            } keys %columns,
        },
    };
}

sub shelves_domain {
    my (%o) = @_;
    my $source = _relation(
        'ro_shelves',
        id    => { type => 'integer', write => ['insert'] },
        code  => { type => 'string',  write => [ 'insert', 'update' ] },
        label => { type => 'string',  write => [ 'insert', 'update' ] },
    );
    $source->{source_kind} = $o{source_kind} if exists $o{source_kind};

    my %disabled = map { ( $_ => 1 ) } @{ $o{disabled} // [] };
    my %writes;
    for my $op (qw(insert update delete upsert)) {
        next if $disabled{$op};
        $writes{$op} = $op eq 'upsert' ? { conflict_targets => [ ['code'] ] } : {};
    }

    my %schemas;
    if ( $o{books_child} ) {
        my $books = _relation(
            'ro_books',
            id       => { type => 'integer', write => ['insert'] },
            shelf_id => { type => 'integer' },
            title    => { type => 'string',  write => ['insert'] },
        );
        $books->{source_kind} = $o{books_source_kind} if exists $o{books_source_kind};
        $schemas{books} = $books;
        $source->{associations} = {
            books => {
                to          => 'books',
                on          => { id => 'shelf_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => ['insert'],
                max_items   => 3,
            },
        };
    }

    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'Shelves',
        source         => $source,
        ( keys %schemas ? ( schemas => \%schemas ) : () ),
        ( keys %writes  ? ( writes  => \%writes )  : () ),
    };
}

sub _error {
    my ($run) = @_;
    my $ok = eval { $run->(); 1 };
    return undef if $ok;
    my $error = $@;
    return $error if blessed($error) && $error->isa('Selecto::Error');
    return Selecto::Error->new( code => 'untyped', message => "$error" );
}

sub _case {
    my ( $name, $code ) = @_;
    subtest $name => sub {
        my $ok = eval { $code->(); 1 };
        fail( 'the case died: ' . ( $@ // '' ) ) unless $ok;
    };
}

# The write bodies; update and delete target the row with code s1.
sub _body {
    my ( $operation, $dbh ) = @_;
    my ($s1) = $dbh->selectrow_array(q{SELECT id FROM ro_shelves WHERE code = 's1'});
    return {
        insert => { operation => 'insert', assignments => { code => 'n1', label => 'new' } },
        update => { operation => 'update', assignments => { label => 'changed' },
            filters => [ { field => 'id', op => 'eq', value => $s1 } ], expected_count => 1 },
        delete => { operation => 'delete',
            filters => [ { field => 'id', op => 'eq', value => $s1 } ], expected_count => 1 },
        upsert => { operation => 'upsert', assignments => { code => 's1', label => 'merged' },
            conflict_target => ['code'], upsert_update_fields => ['label'] },
    }->{$operation};
}

sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter ) = @args{qw(kind dbh adapter)};
    $dbh->do($_) for _ddl($kind);
    my $reset = sub {
        $dbh->do('DELETE FROM ro_books');
        $dbh->do('DELETE FROM ro_shelves');
        $dbh->do(q{INSERT INTO ro_shelves (code, label) VALUES ('s1', 'first'), ('s2', 'second')});
    };
    my $rows = sub {
        return {
            shelves => $dbh->selectall_arrayref('SELECT code, label FROM ro_shelves ORDER BY code'),
            books   => $dbh->selectall_arrayref('SELECT title FROM ro_books ORDER BY title'),
        };
    };
    my $engine_for = sub { Selecto::Engine->new( domain => Selecto::Domain->parse( $_[0] ), adapter => $adapter ) };
    my $handler = Selecto::API::EngineHandler->new;

    # Counts every statement the database is sent while a code block runs.
    my $statements = sub {
        my ($code) = @_;
        my $count = 0;
        no warnings 'redefine';
        my %original = map { ( $_ => DBI::db->can($_) ) } qw(prepare prepare_cached do);
        local *DBI::db::prepare = sub { $count++; $original{prepare}->(@_) };
        local *DBI::db::prepare_cached = sub { $count++; $original{prepare_cached}->(@_) };
        local *DBI::db::do = sub { $count++; $original{do}->(@_) };
        my $error = _error($code);
        return ( $error, $count );
    };

    my $readonly = $engine_for->( shelves_domain( source_kind => 'view' ) );
    my $matview  = $engine_for->( shelves_domain( source_kind => 'materialized_view' ) );
    my $writable = $engine_for->( shelves_domain( source_kind => 'table' ) );
    my $plain    = $engine_for->( shelves_domain() );

    for my $operation (qw(insert update delete upsert)) {
        _case "$kind: a read-only source refuses $operation through the handler, before any SQL" => sub {
            $reset->();
            my $before = $rows->();
            my $body = _body( $operation, $dbh );
            my ( $error, $sent ) = $statements->( sub { $handler->write( $readonly, $body ) } );
            ok( $error, 'refused' );
            is( $error && $error->code,    'invalid_api_write',           'the invalid-write code' );
            is( $error && $error->message, 'Domain source is read-only.', 'the message' );
            is_deeply( $error && $error->details, {}, 'no details' );
            is( Selecto::API::error_status( $error && $error->code ), 422, 'status 422' );
            is( $sent, 0, 'no statement was sent' );
            is_deeply( $rows->(), $before, 'nothing written' );
        };
        _case "$kind: the same $operation is accepted when the source is not read-only" => sub {
            for my $engine ( $writable, $plain ) {
                $reset->();
                my $error = _error( sub { $handler->write( $engine, _body( $operation, $dbh ) ) } );
                ok( !$error, 'accepted' ) or diag( $error->code . ': ' . $error->message );
            }
        };
        _case "$kind: the core refuses a native $operation into a read-only source" => sub {
            $reset->();
            my $before  = $rows->();
            my $native = $handler->write_command( $writable, _body( $operation, $dbh ) );
            for my $entry (
                [ execute_write => sub { $readonly->execute_write($native) } ],
                [ preview_write => sub { $readonly->preview_write($native) } ],
                [ execute_batch => sub { $readonly->execute_batch( Selecto::Write::Batch->new($native) ) } ],
              )
            {
                my ( $error, $sent ) = $statements->( $entry->[1] );
                is( $error && $error->code, 'write_operation_not_enabled', "$entry->[0]: refused" );
                is( $error && $error->details->{readonly} && 1, 1, "$entry->[0]: details.readonly" );
                is( $error && $error->message, 'Domain source is read-only.', "$entry->[0]: the message names no table" );
                is( $sent, 0, "$entry->[0]: no statement was sent" );
            }
            is_deeply( $rows->(), $before, 'nothing written' );
        };
    }

    _case "$kind: an operation that is not enabled still answers first" => sub {
        $reset->();
        my $off = $engine_for->( shelves_domain( source_kind => 'view', disabled => [qw(insert update delete upsert)] ) );
        for my $operation (qw(insert update delete upsert)) {
            my $error = _error( sub { $handler->write( $off, _body( $operation, $dbh ) ) } );
            is( $error && $error->code, 'write_operation_not_enabled', "$operation: not enabled" );
        }
        is_deeply( $rows->()->{shelves}, [ [ 's1', 'first' ], [ 's2', 'second' ] ], 'nothing written' );
    };

    _case "$kind: source_kind determines source_readonly and invalid values fail at load time" => sub {
        for my $value ( 'readonly', 1, $T ) {
            my $error = _error( sub { Selecto::Domain->parse( shelves_domain( source_kind => $value ) ) } );
            is( $error && $error->code, 'invalid_domain', "source_kind '$value': the domain is refused" );
        }
        is( $readonly->domain->source_readonly, 1, 'a domain with source_kind view is read-only' );
        is( $matview->domain->source_readonly,  1, 'a domain with source_kind materialized_view is read-only' );
        is( $writable->domain->source_readonly, 0, 'a domain with source_kind table is not read-only' );
        is( $plain->domain->source_readonly,    0, 'a domain without source_kind is not read-only' );
    };

    _case "$kind: a nested insert: a read-only root answers as its scalar insert; a writable child is admitted" => sub {
        $reset->();
        my $nested = { operation => 'insert', assignments => { code => 'n1', books => [ { title => 't' } ] } };
        my $root = $engine_for->( shelves_domain( source_kind => 'view', books_child => 1 ) );
        my $error = _error( sub { $handler->write( $root, dclone($nested) ) } );
        is( $error && $error->code,    'invalid_api_write',           'a read-only root: the scalar code' );
        is( $error && $error->message, 'Domain source is read-only.', 'a read-only root: the scalar message' );

        my $open = $engine_for->( shelves_domain( books_child => 1, books_source_kind => 'table' ) );
        $error = _error( sub { $handler->write( $open, dclone($nested) ) } );
        ok( !$error, 'a child with source_kind table is admitted' ) or diag( $error->code . ': ' . $error->message );
        is_deeply( $rows->()->{books}, [ ['t'] ], 'the admitted child row was written' );
    };

    _case "$kind: a nested insert with a view child is refused" => sub {
        $reset->();
        my $nested = { operation => 'insert', assignments => { code => 'n1', books => [ { title => 't' } ] } };
        my $child = $engine_for->( shelves_domain( books_child => 1, books_source_kind => 'view' ) );
        my $error = _error( sub { $handler->write( $child, dclone($nested) ) } );
        ok( $error, 'a child with source_kind view is refused' );
        is_deeply( $rows->()->{books}, [], 'no child row was written' );
    };

    _case "$kind: publication is the same as for a writable source" => sub {
        my %documents;
        for my $variant ( [ readonly => 'view' ], [ writable => 'table' ] ) {
            my $domain = Selecto::Domain->parse( shelves_domain( source_kind => $variant->[1] ) );
            my $api = Selecto::API->new( domain => $domain, base_path => '/api' );
            $handler->describe_openapi($api);
            my $doc = JSON::PP->new->canonical->allow_blessed->convert_blessed->encode( $api->openapi_document );
            my $fp  = $domain->fingerprint;
            $doc =~ s/\Q$fp\E/F/g;
            $documents{ $variant->[0] } = $doc;
        }
        is( $documents{readonly}, $documents{writable},
            'the OpenAPI document lists the same write operations and schema' );
    };
}

1;
