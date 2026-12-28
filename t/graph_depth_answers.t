use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::RowRevision        ();
use Selecto::Write              ();
use TestSavedViews              ();

# A row of another tenant and a row that is not there get one answer at every
# depth of a write graph, whatever the rows below them declare: a rule on the
# stored row, a revision or a count. Synthetic data only.

my $T = JSON::PP::true;
my $E = 'Selecto::Expression';
my @LEVELS = qw(boards cards pins tags);

# %$has: the depth (1 to 3) of a rule, a revision or a count.
sub level_table {
    my ( $depth, $has ) = @_;
    my %columns = (
        id    => { type => 'integer', write => ['insert'] },
        label => { type => 'string',  write => [ 'insert', 'update' ] },
        ( $depth ? ( parent_id => { type => 'integer' } ) : ( tenant_id => { type => 'integer' } ) ),
    );
    my %table = (
        source_table => "gd_$LEVELS[$depth]",
        primary_key  => 'id',
        rows         => $depth ? 'owned' : { tenant => 'tenant_id' },
        field_order  => [ sort keys %columns ],
        columns      => \%columns,
        ( ( $has->{revision} // -1 ) == $depth ? ( row_revision => { columns => ['label'] } ) : () ),
    );
    $table{rules} = {
        schema      => 'selecto.data_rules.v1',
        normalizers => {},
        definitions => { short => { version => 1, test => { op => 'text.length', unit => 'unicode_scalar', max => 6 } } },
        bindings    => { short => { subject => { scope => 'candidate', path => ['label'] }, rule => { id => 'short', version => 1 }, operations => [qw(insert update delete)] } },
    } if ( $has->{rule} // -1 ) == $depth;
    $table{associations} = {
        $LEVELS[ $depth + 1 ] => {
            to          => level_table( $depth + 1, $has ),
            on          => { id => 'parent_id' },
            join        => 'left',
            cardinality => 'many',
            owned       => $T,
            write       => [qw(insert update delete)],
            ( ( $has->{count} // -1 ) == $depth + 1 ? ( min_items => 1, max_items => 9 ) : $has->{depth} ? ( max_items => 9 ) : () ),
        },
    } if $depth < ( $has->{depth} // 3 );
    return \%table;
}

sub level {
    my ( $depth, $has ) = @_;
    return {
        schema_version => 3,
        name           => $LEVELS[$depth],
        source         => level_table( $depth, $has ),
        writes         => {
            insert => { returning => 'all' },
            update => { returning => 'all' },
            delete => { returning => 'all' },
            upsert => { returning => 'all', conflict_targets => [ [ 'tenant_id', 'id' ] ] },
        },
    };
}

sub answer {
    my ($work) = @_;
    return 'done' if eval { $work->(); 1 };
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return { code => $e->code, message => $e->message, details => $e->details };
}

sub node {
    my ( $depth, $operation, $id, @revision ) = @_;
    return { id => $LEVELS[$depth], ( $depth ? ( bindings => [ { field => 'parent_id', from => $LEVELS[ $depth - 1 ], key => 'id' } ] ) : () ),
        command => Selecto::Write::Command->new( operation => $operation, relation => "gd_$LEVELS[$depth]", expected_count => 1,
            assignments => $operation eq 'delete' ? {} : { label => 'ours', ( $operation =~ /sert/ ? ( id => $id ) : () ) },
            ( $operation =~ /sert/ ? () : ( predicate => $E->eq( id => $id ) ) ), metadata => { ( $depth ? () : ( returning => ['id'] ) ),
                ( $operation eq 'upsert' ? ( conflict_target => ['id'], upsert_update_fields => ['label'] ) : () ), ( @revision && $operation ne 'insert' ? ( row_revision => $revision[0] ) : () ) } ) };
}

# The others refuse a collection with a count, and DuckDB an update under a tenant.
my @backends = grep { $_->[0] =~ /\A(?:sqlite|postgresql)\z/ } TestSavedViews->backends;

for my $backend (@backends) {
    my ( $kind, $connect ) = @$backend;
    subtest $kind => sub {
        my $db    = $connect->();
        $db->do('SET client_min_messages TO warning') if $kind eq 'postgresql';
        my $clear = sub { $db->do("DROP TABLE IF EXISTS gd_$_") for reverse @LEVELS };
        $clear->();

        # Rows 1 are tenant 7's, one below the other. Rows 2 are tenant 8's; their
        # labels break the rule, those of rows 3 do not.
        for my $depth ( 0 .. 3 ) {
            my $owner = $depth ? 'parent_id' : 'tenant_id';
            $db->do("CREATE TABLE gd_$LEVELS[$depth] (id integer NOT NULL PRIMARY KEY, $owner integer, label varchar(40))");
            $db->do( "INSERT INTO gd_$LEVELS[$depth] VALUES (?, ?, ?)", undef, @$_ )
              for $depth ? ( [ 1, 1, 'ours' ], [ 2, 2, 'too long for it' ], [ 3, 3, 'fits' ] )
              : ( [ 1, 7, 'ours' ], [ 2, 8, 'too long for it' ], [ 3, 8, 'fits' ] );
        }
        my $stored = sub { return join ' ', map { join ':', @$_ } map { @{ $db->selectall_arrayref("SELECT * FROM gd_$_ ORDER BY id") } } @LEVELS };
        my $before = $stored->();
        my $adapter = Selecto->adapter( $kind => ( dbh => $db ) );
        for my $what ( 'nothing', qw(rule revision count) ) {
            for my $at ( $what eq 'nothing' ? 0 : 1 .. 3 ) {
                # The revision that is sent: our own row's, or the current one of row 3.
                my $token = 'ours';
                my $sent  = sub { $what eq 'revision' && $_[0] == $at ? ( Selecto::RowRevision->token( { columns => ['label'] }, [$token], ['string'] ) ) : () };
                my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( level( 0, { $what => $at } ) ), adapter => $adapter, scope => { tenant => 7 } );
                my $has = $what eq 'nothing' ? $what : "a $what at depth $at";

                is answer( sub { $engine->execute_graph( Selecto::Write::Graph->new( nodes => [ map { node( $_, 'update', 1, $sent->($_) ) } 0 .. 3 ] ) ) } ),
                  'done', "$has: our own rows are written at every depth";

                # The rows above are our own down to the depth of the foreign row;
                # what is below it may be there or not.
                for my $foreign ( 1 .. 3 ) {
                    for my $last ( $foreign .. 3 ) {

                        # What is declared above the foreign row, or far below the last one, is not
                        # asked. A server takes the longest graphs only.
                        next if $at && ( $at < $foreign || $at > $last + 1 );
                        next if $kind ne 'sqlite' && ( $last < 3 || $foreign > 2 );
                        for my $operation ( $last == $foreign ? qw(update delete) : qw(update delete insert) ) {
                            for my $current ( $what eq 'revision' ? qw(ours fits) : 'ours' ) {
                                my %answers;
                                $token = $current;
                                for my $row ( 2, 3, 99 ) {
                                    for my $below ( $last == $foreign ? $row : ( $row == 99 ? 2 : $row, 98 ) ) {
                                        my $answer = answer( sub {
                                            $engine->execute_graph( Selecto::Write::Graph->new( nodes => [
                                                map { node( $_, ( $_ == $last ? $operation : 'update' ),
                                                    $_ < $foreign ? 1 : $_ == $foreign ? $row : $operation eq 'insert' && $_ == $last ? 50 : $below, $sent->($_) ) } 0 .. $last ] ) );
                                        } );
                                        push @{ $answers{ JSON::PP->new->canonical->encode( [$answer] ) } }, "$row/$below";
                                    }
                                }
                                my $name = "$has: $operation at depth $last below the rows of another tenant from depth $foreign"
                                  . ( $what eq 'revision' ? ", revision of '$token'" : '' );
                                is keys(%answers), 1, "$name: one answer" or diag explain \%answers;
                                ok !$answers{'["done"]'}, "$name: it is refused";
                            }
                        }
                    }
                }
            }
        }

        # A row that is added with the key of another tenant's row: nothing below it is
        # looked for, or the answer would tell what that row has.
        for my $has ( {}, { rule => 3 }, { count => 2 }, { count => 3 } ) {
            my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( level( 0, $has ) ), adapter => $adapter, scope => { tenant => 7 } );
            for my $add (qw(insert upsert)) {
                for my $change (qw(update delete upsert)) {
                    for my $by ( $change eq 'upsert' ? 'id' : qw(id label) ) {
                        my %labels = ( 2 => 'too long for it', 3 => 'fits', 99 => 'none' );
                        my @answers = map {
                            my ( $card, $pin ) = @$_;
                            my @nodes = ( node( 0, 'update', 1 ), node( 1, $add, $card ), node( 2, $change, $pin ) );
                            $nodes[0]{reference_only} = 1;
                            $nodes[0]{command}        = $nodes[0]{command}->with_assignments( {} );
                            $nodes[2]{command} = $nodes[2]{command}->_with( predicate => $E->eq( label => $labels{$pin} ) ) if $by eq 'label';
                            answer( sub { $engine->execute_graph( Selecto::Write::Graph->new( nodes => \@nodes ) ) } );
                        } [ 2, 2 ], [ 2, 99 ], [ 3, 3 ], [ 3, 99 ];
                        my $name = join ' ', $add, 'with a reused key,', $change, 'below it by', $by, %$has;
                        is ref $answers[0], 'HASH', "$name: refused";
                        is_deeply $answers[$_], $answers[0], "$name: with one answer" for 1 .. 3;
                    }
                }
            }
        }

        # The handler says the same, and so does its answer.
        for my $what (qw(nothing count rule)) {
            my $has = { depth => 1, $what => 1 };
            my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( level( 0, $has ) ), adapter => $adapter, scope => { tenant => 7 } );
            my $write  = sub {
                my ($change) = @_;
                return answer( sub { Selecto::API::EngineHandler->new->write( $engine,
                    { operation => 'update', filters => [ { field => 'id', op => 'eq', value => 1 } ], assignments => { cards => $change } } ) } );
            };
            my $name = 'the handler, ' . $what;
            is $write->( { update => [ { id => 1, label => 'ours' } ] } ), 'done', "$name: an own row is written" or diag explain $write->( { update => [ { id => 1, label => 'ours' } ] } );
            for my $change ( [ 'an update', sub { { update => [ { id => $_[0], label => 'ours' } ] } } ], [ 'a delete', sub { { delete => [ { id => $_[0] } ] } } ] ) {
                my @answers = map { $write->( $change->[1]->($_) ) } 2, 3, 99;
                is ref $answers[0], 'HASH', "$name: $change->[0] of another tenant's row is refused";
                is_deeply $answers[$_], $answers[2], "$name: $change->[0] is answered as for a missing row" for 0, 1;
            }
        }
        is $stored->(), $before, 'nothing is written';
        $clear->();
        $db->disconnect;
    };
}

done_testing;
