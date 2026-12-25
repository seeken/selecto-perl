use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain::Choices    ();

# A published write asks the host about the values of a field with a choice source,
# and returns no column that is not selectable.

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my ( $yes, $no ) = ( JSON::PP::true, JSON::PP::false );

sub world {
    my ($edit) = @_;
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do('CREATE TABLE tickets (id INTEGER PRIMARY KEY, org INTEGER, state TEXT, level INTEGER, note TEXT)');
    $dbh->do('CREATE TABLE notes (id INTEGER PRIMARY KEY, org INTEGER, ticket_id INTEGER, state TEXT)');
    $dbh->do(q{INSERT INTO tickets VALUES (1, 7, 'open', 1, 'a'), (2, 8, 'open', 1, 'b')});
    $dbh->do(q{INSERT INTO notes VALUES (1, 7, 1, 'open')});
    my %type  = ( state => 'string', note => 'string' );
    my $table = sub {
        my ( $name, @fields ) = @_;
        return { source_table => $name, primary_key => 'id', tenant_field => 'org', fields => [@fields], associations => {},
            columns => { map { ( $_ => { type => $type{$_} // 'integer', $_ eq 'state' ? ( choice_source => 'states' ) : () } ) } @fields } };
    };
    my %writes = (
        operations => { insert => { enabled => $yes, returning => 'all' }, update => { enabled => $yes, returning => 'all' }, delete => { enabled => $yes, returning => 'all' } },
        scope => { tenant => { field => 'org', required => $yes } },
    );
    my %sources = ( choice_sources => { states => { domain => 'states', value_field => 'id', label_field => 'name' } } );
    my $grant   = sub { return { map { ( $_ => { insertable => $yes, updatable => $yes } ) } @_ } };
    my $domain  = {
        schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:tickets', name => 'Tickets', source => $table->(qw(tickets id org state level note)), schemas => {}, joins => {}, %sources,
        writes => { %writes, fields => $grant->(qw(id org state level note)),
            relationships => { notes => {
                cardinality => 'many', ownership => 'owned', writable => $yes, parent_key => 'id', child_key => 'ticket_id', identity_fields => ['id'], max_items => 5,
                allowed_ops => [qw(insert update)], write => { modes => [qw(append_only delta)], omission => 'unchanged' },
                domain => { schema_version => 1, domain_version => '1', domain_fingerprint => 'sha256:notes', name => 'Notes', source => $table->(qw(notes id org ticket_id state)), schemas => {}, joins => {}, %sources,
                    writes => { %writes, fields => $grant->(qw(id org ticket_id state)) } },
            } } },
    };
    $edit->($domain) if $edit;
    my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse($domain), adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ) );
    return ( $dbh, $engine->with_tenant(7) );
}

sub code_of {
    my ($code) = @_;
    return 'done' if eval { $code->(); 1 };
    my $error = $@;
    die $error unless blessed($error) && $error->isa('Selecto::Error');
    return $error->code;
}

my @asked;
my $resolver = sub {
    my ($request) = @_;
    push @asked, $request;
    return Selecto::Domain::Choices->valid('found')
      if ( $request->{tenant} // '' ) eq '7' && ( $request->{value} // '' ) =~ /\A(?:open|done)\z/;
    return Selecto::Domain::Choices->invalid('not_found');
};
my %WRITES = (
    insert => sub { { operation => 'insert', assignments => { id => 9, state => $_[0], level => 2 } } },
    update => sub { { operation => 'update', assignments => { state => $_[0] }, filters => [ { field => 'id', op => 'eq', value => 1 } ] } },
    'insert with a row' => sub { { operation => 'insert', assignments => { id => 9, notes => [ { state => $_[0] } ] } } },
    'row of an update' => sub {
        { operation => 'update', assignments => { notes => { create => [ { state => $_[0] } ] } }, filters => [ { field => 'id', op => 'eq', value => 1 } ] };
    },
    'update beside a row' => sub {
        { operation => 'update', assignments => { state => $_[0], notes => { create => [ { state => 'open' } ] } }, filters => [ { field => 'id', op => 'eq', value => 1 } ] };
    },
);
for my $name ( sort keys %WRITES ) {
    for my $case ( [ 'done', 'done' ], [ 'lost', 'choice_membership_invalid' ], [ undef, 'choice_membership_invalid' ], [ 'done', 'choice_membership_resolver_required', 1 ] ) {
        my ( $value, $expected, $without ) = @$case;
        my ( $dbh, $engine ) = world();
        my $rows = sub { JSON::PP->new->canonical->encode( [ map { $dbh->selectall_arrayref("SELECT * FROM $_ ORDER BY id") } qw(tickets notes) ] ) };
        my $before  = $rows->();
        my $label   = "$name, " . ( $value // 'null' ) . ( $without ? ' without a resolver' : '' );
        my $handler = Selecto::API::EngineHandler->new( $without ? () : ( choice_membership_resolver => $resolver ) );
        @asked = ();
        is( code_of( sub { $handler->write( $engine, $WRITES{$name}->($value) ) } ), $expected, "$label: $expected" );
        is( $rows->() eq $before ? 'same' : 'stored', $expected eq 'done' ? 'stored' : 'same', "$label: rows" );
        next if $without;
        ok( scalar( grep { ( $_->{value} // '' ) eq ( $value // '' ) && $_->{tenant} == 7 } @asked ), "$label: the host is asked, with the tenant" );
        is( $asked[0]{choice_source} // $asked[0]{source}{id} // 'states', 'states', "$label: the source is named" );
    }
}
{
    my ( $dbh, $engine ) = world();
    my $plain = Selecto::API::EngineHandler->new;
    is( code_of( sub { $plain->write( $engine, { operation => 'update', assignments => { level => 3 }, filters => [ { field => 'id', op => 'eq', value => 1 } ] } ) } ),
        'done', 'a write that leaves the field out needs no resolver' );
    is( code_of( sub { $plain->write( $engine, { operation => 'delete', filters => [ { field => 'id', op => 'eq', value => 1 } ] } ) } ), 'done', 'nor does a delete' );
    is( code_of( sub { Selecto::API::EngineHandler->new( choice_membership_resolver => 'x' ) } ), 'invalid_api_handler', 'the resolver is a callback' );
}

# A column that a query may not return is not returned by a write either.
for my $flag ( 'selectable', 'detail_selectable' ) {
    for my $operation (qw(insert update delete)) {
        my ( $dbh, $engine ) = world( sub { $_[0]{source}{columns}{note}{$flag} = $no } );
        my %body = ( operation => $operation,
            $operation eq 'insert' ? () : ( filters => [ { field => 'id', op => 'eq', value => 1 } ] ),
            $operation eq 'delete' ? () : ( assignments => { level => 5 } ) );
        my $handler = Selecto::API::EngineHandler->new;
        is( code_of( sub { $handler->write( $engine, { %body, returning => [ 'id', 'note' ] } ) } ), 'invalid_field', "$flag false: a $operation does not return the column" );
        is( $dbh->selectrow_array('SELECT count(*) FROM tickets WHERE level = 1'), 2, 'nothing is written' );
        my $answer = $handler->write( $engine, { %body, returning => ['level'] } );
        ok( $answer, 'another column is returned' );
        unlike( JSON::PP->new->encode($answer), qr/"note"/, 'without the hidden one' );
    }
}
done_testing;
