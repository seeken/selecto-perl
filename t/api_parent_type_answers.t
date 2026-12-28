use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use TestParentType ();
use Selecto::API ();
use Selecto::API::EngineHandler ();

# A note names a customer or a vendor by one key, and its type says which. Over HTTP a
# caller may leave the type out, and the database would give it the default of its
# column. Row 6 of either table is of tenant 7, row 5 of the vendors and row 8 of the
# customers is not. With and without a declared foreign key to the customers.

plan skip_all => 'DBD::SQLite is not installed' unless grep { $_ eq 'sqlite' } TestParentType->backends;
my $JSON  = JSON::PP->new->canonical;
my $NOTES = TestParentType::table('notes');

# Over HTTP a domain needs an identity.
sub engine {
    my ( $test, $domain, $change ) = @_;
    return $test->engine( $domain, 'notes', change => sub {
        $_[0]{name} = 'Notes';
        $change->(@_) if $change;
    } );
}

sub post {
    my ( $engine, $body ) = @_;
    my $handler  = Selecto::API::EngineHandler->new;
    my $api      = Selecto::API->new( domain => $engine->domain, base_path => '/api' );
    my $response = $api->request(
        { method => 'POST', path => '/api/write', body => $body },
        { write => sub {
                my ( $sent, $params ) = @_;
                my $data = eval { $handler->write( $engine, $sent, $params ) };
                return [ 'ok', $data ] unless $@;
                my $error = $@;
                die $error unless blessed($error) && $error->isa('Selecto::Error');
                return [ 'error', { code => $error->code, message => $error->message, details => $error->details } ];
            } } );
    return ( $response->{status}, $JSON->decode( $response->{body} ), $response->{body} );
}

sub message_of {
    my ( $engine, $body ) = @_;
    return eval { Selecto::API::EngineHandler->new->write( $engine, $body ); 1 } ? 'stored' : $@->message;
}

for my $domain (qw(choice_fk_customers choice)) {
    for my $default (qw(customer vendor)) {
        subtest "$domain, the column's default is $default" => sub {
            my $test = TestParentType->new('sqlite');
            my $dbh  = $test->dbh;
            $dbh->do("DROP TABLE $NOTES");
            $dbh->do( "CREATE TABLE $NOTES (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER, "
                  . "parent_type TEXT DEFAULT '$default', weight INTEGER, body TEXT)" );
            $test->fill;
            my $before = $test->snapshot;
            my $engine = engine( $test, $domain );
            for my $key ( 5, 6, 8, 999 ) {
                my $body = { operation => 'insert', assignments => { id => 40, parent_id => $key } };
                my ( $status, $answer ) = post( $engine, $body );
                is $status, 422, "parent $key: 422";
                is_deeply [ @{ $answer->{error} }{qw(code details)} ], [ 'invalid_domain', { field => 'parent_type' } ],
                  'and the field alone';
                is message_of( $engine, $body ), 'Field parent_type must be given as a value.', 'the message';
                is_deeply $test->snapshot, $before, 'nothing is stored';
            }
            my $hidden = engine( $test, $domain,
                sub { delete $_[0]{source}{columns}{parent_type}{write}; $_[0]{source}{columns}{parent_type}{hidden} = JSON::PP::true } );
            my $body = { operation => 'insert', assignments => { id => 40, parent_id => 6 } };
            my ( $status, $answer, $bytes ) = post( $hidden, $body );
            is_deeply [ $status, @{ $answer->{error} }{qw(code details)} ], [ 422, 'invalid_domain', {} ],
              'a type that is not public is not named';
            unlike $bytes, qr/parent|note/, 'nor anything else';
            is message_of( $hidden, $body ), 'A field that this write needs has no known value.', 'the message';
        };
    }
}

subtest 'with a type' => sub {
    my $test = TestParentType->new('sqlite');
    for my $case ( [ customer => 5, 200 ], [ vendor => 5, 422 ], [ vendor => 6, 200 ], [ undef, 5, 200 ] ) {
        my ( $type, $key, $want ) = @$case;
        $test->fill;
        my ($status) = post( engine( $test, defined $type ? 'choice_fk_customers' : 'fk_default' ),
            { operation => 'insert', assignments => { id => 40, parent_id => $key, $type ? ( parent_type => $type ) : () } } );
        is $status, $want, ( $type // 'the declared default' ) . " $key";
        is $test->dbh->selectrow_array("SELECT parent_type FROM $NOTES WHERE id = 40"), $type // 'customer', 'is stored'
          if $status == 200;
    }
};

done_testing;
