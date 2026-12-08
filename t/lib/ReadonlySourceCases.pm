package ReadonlySourceCases;

# A domain whose source is read-only (source.readonly is the JSON boolean
# true) refuses insert, update, delete and upsert through the generic API
# write handler and through the core, before any SQL. Used by
# t/api_readonly_source.t (SQLite) and t/api_readonly_source_live.t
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
        primary_key  => 'id',
        fields       => [ sort keys %columns ],
        columns      => { map { ( $_ => { type => $columns{$_} } ) } keys %columns },
        associations => {},
    };
}

my %ENABLED = map { ( $_ => { enabled => $T } ) } qw(insert update delete upsert);

sub books_domain {
    my (%o) = @_;
    my $source = _relation( 'ro_books', id => 'integer', shelf_id => 'integer', title => 'string' );
    $source->{readonly} = $o{readonly} if exists $o{readonly};
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Books',
        domain_fingerprint => 'sha256:readonly-books',
        source => $source, schemas => {}, joins => {},
        writes => {
            operations => { insert => { enabled => $T } },
            fields => { title => { insertable => $T }, shelf_id => { insertable => $T } },
        },
    };
}

sub shelves_domain {
    my (%o) = @_;
    my $source = _relation( 'ro_shelves', id => 'integer', code => 'string', label => 'string' );
    $source->{readonly} = $o{readonly} if exists $o{readonly};
    my %operations = %{ dclone( \%ENABLED ) };
    $operations{upsert}{conflict_targets} = [ ['code'] ];
    $operations{$_}{enabled} = $F for @{ $o{disabled} // [] };
    return {
        schema_version => 1, domain_version => '1.0.0', name => 'Shelves',
        domain_fingerprint => 'sha256:readonly-shelves' . ( $o{readonly} ? '-ro' : '' ),
        source => $source, schemas => {}, joins => {},
        writes => {
            operations => \%operations,
            fields => {
                code  => { insertable => $T, updatable => $T },
                label => { insertable => $T, updatable => $T },
            },
            ( $o{relationships} ? ( relationships => $o{relationships} ) : () ),
        },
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

    my $readonly = $engine_for->( shelves_domain( readonly => $T ) );
    my $writable = $engine_for->( shelves_domain( readonly => $F ) );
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
        my $off = $engine_for->( shelves_domain( readonly => $T, disabled => [qw(insert update delete upsert)] ) );
        for my $operation (qw(insert update delete upsert)) {
            my $error = _error( sub { $handler->write( $off, _body( $operation, $dbh ) ) } );
            is( $error && $error->code, 'write_operation_not_enabled', "$operation: not enabled" );
        }
        is_deeply( $rows->()->{shelves}, [ [ 's1', 'first' ], [ 's2', 'second' ] ], 'nothing written' );
    };

    _case "$kind: readonly as a string or a number is not a read-only source (the domain does not load)" => sub {
        for my $value ( 'true', 1, '1', 0 ) {
            my $error = _error( sub { Selecto::Domain->parse( shelves_domain( readonly => $value ) ) } );
            is( $error && $error->code, 'invalid_domain', "readonly '$value': the domain is refused" );
            is( $error && $error->details->{reason}, 'invalid_readonly', "readonly '$value': invalid_readonly" );
            is( Selecto::Domain::readonly_flag($value), 0, "readonly '$value' is not read-only" );
        }
        is( Selecto::Domain::readonly_flag($T), 1, 'the JSON boolean true is read-only' );
        is( Selecto::Domain::readonly_flag($F), 0, 'the JSON boolean false is not' );
        is( $readonly->domain->source_readonly, 1, 'a domain with readonly true' );
        is( $writable->domain->source_readonly, 0, 'a domain with readonly false' );
        is( $plain->domain->source_readonly,    0, 'a domain without readonly' );
    };

    _case "$kind: a nested insert: a read-only root answers as its scalar insert; a read-only child is not admitted" => sub {
        $reset->();
        my $books = sub {
            {   writable => $T, ownership => 'owned', cardinality => 'many', allowed_ops => ['insert'],
                child_key => 'shelf_id', max_items => 3, domain => books_domain(@_) };
        };
        my $nested = { operation => 'insert', assignments => { code => 'n1', books => [ { title => 't' } ] } };
        my $root = $engine_for->( shelves_domain( readonly => $T, relationships => { books => $books->() } ) );
        my $error = _error( sub { $handler->write( $root, dclone($nested) ) } );
        is( $error && $error->code,    'invalid_api_write',           'a read-only root: the scalar code' );
        is( $error && $error->message, 'Domain source is read-only.', 'a read-only root: the scalar message' );
        my $child = $engine_for->( shelves_domain( relationships => { books => $books->( readonly => $T ) } ) );
        $error = _error( sub { $handler->write( $child, dclone($nested) ) } );
        is( $error && $error->code, 'unknown_field', 'a read-only child: answered as an unknown field' );
        my $json    = JSON::PP->new->canonical;
        my $unknown = _error( sub { $handler->write( $child,
            { operation => 'insert', assignments => { code => 'n1', nosuch => [ { title => 't' } ] } } ) } );
        is( $json->encode( $error ? $error->details : {} ),
            $json->encode( $unknown ? $unknown->details : {} ) =~ s/nosuch/books/gr,
            'a read-only child: the same details as an unknown name' );
        my $open = $engine_for->( shelves_domain( relationships => { books => $books->( readonly => $F ) } ) );
        $error = _error( sub { $handler->write( $open, dclone($nested) ) } );
        ok( !$error, 'a child with readonly false is admitted' ) or diag( $error->code . ': ' . $error->message );
        is_deeply( $rows->()->{books}, [ ['t'] ], 'only the admitted child row was written' );
    };

    _case "$kind: the core refuses a graph child in a read-only source" => sub {
        $reset->();
        my $edge = {
            writable => $T, ownership => 'owned', cardinality => 'many', allowed_ops => ['insert'],
            child_key => 'shelf_id', max_items => 3, domain => books_domain( readonly => $T ),
        };
        my $root = $engine_for->( shelves_domain( relationships => { books => $edge } ) );
        my $graph = Selecto::Write::Graph->new( nodes => [
            { id => 'shelf', command => Selecto::Write::Command->new( operation => 'insert',
                relation => 'ro_shelves', assignments => { code => 'n1' } ) },
            { id => 'book', command => Selecto::Write::Command->new( operation => 'insert',
                relation => 'ro_books', assignments => { title => 't' } ),
              bindings => [ { from => 'shelf', key => 'id', field => 'shelf_id' } ] },
        ] );
        my $before = $rows->();
        my $error = _error( sub { $root->execute_graph($graph) } );
        is( $error && $error->code, 'write_operation_not_enabled', 'refused' );
        is( $error && $error->details->{readonly} && 1, 1, 'details.readonly' );
        is( $error && $error->details->{graph_node}, 'book', 'the child node' );
        is( $error && $error->message, 'Domain source is read-only.', 'the message names no table' );
        is_deeply( $rows->(), $before, 'nothing written' );
    };

    _case "$kind: publication is the same as for a writable source" => sub {
        my %documents;
        for my $variant ( [ readonly => $T ], [ writable => $F ] ) {
            my $domain = Selecto::Domain->parse( shelves_domain( readonly => $variant->[1] ) );
            my $api = Selecto::API->new( domain => $domain, base_path => '/api' );
            $handler->describe_openapi($api);
            $documents{ $variant->[0] } = JSON::PP->new->canonical->allow_blessed->convert_blessed
              ->encode( $api->openapi_document );
        }
        $documents{$_} =~ s/"readonly":(?:true|false)/"readonly":X/g for keys %documents;
        $documents{$_} =~ s/sha256:readonly-shelves(?:-ro)?/F/g for keys %documents;
        is( $documents{readonly}, $documents{writable},
            'the OpenAPI document lists the same write operations and schema' );
    };
}

1;
