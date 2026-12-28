use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use InstantOracle ();
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

# A date-time value that meets a column or an expression: text with a Z or an
# offset names that instant, and other text is read in the zone of the query,
# else in the host's default, else in the session's. The right rows are worked
# out by t/lib/InstantOracle.pm; every query runs cold, again after other
# values have filled the compile cache, and again after a write.
my $E      = 'Selecto::Expression';
my $yes    = JSON::PP::true;
my @AT     = @InstantOracle::AT;
my @VALUES = @InstantOracle::VALUES;
my @IDS    = 1 .. @AT;
my $WALL   = '2026-06-10 12:00:00';
my $WALL_Z = '2026-06-10T12:00:00Z';
my $OTHER  = '2026-06-10T05:30:00-01:00';

# id, the four ways an event stores its time, a time without a zone, its date,
# and text that names it: with a Z, with an offset, and without either.
sub words {
    my ($id) = @_;
    my $at = $AT[ $id - 1 ];
    return InstantOracle::shown( $at, 'UTC' ) =~ s/ /T/r . 'Z' if $id % 3 == 0;
    return InstantOracle::shown( $at, '+05:30' ) . '+05:30'    if $id % 3 == 1;
    return InstantOracle::shown( $at, 'UTC' );
}

my %COMPUTED = (
    picked => [ 'coalesce', [ 'field', 'seen' ], [ 'field', 'seen' ] ],
    fixed  => [ 'case', [ [ 'gt', 'id', 4 ], [ 'field', 'seen' ] ], [ 'else', [ 'literal', $WALL_Z, 'utc_datetime' ] ] ],
    # Neither stored alike nor shown alike.
    mixed => [
        'case',
        [ [ 'in', 'id', [ 1, 5, 9, 13, 17 ] ], [ 'field', 'naive' ] ],
        [ [ 'in', 'id', [ 2, 6, 10, 14, 18 ] ], [ 'cast', [ 'field', 'words' ], 'utc_datetime' ] ],
        [ [ 'in', 'id', [ 3, 7, 11, 15, 19 ] ], [ 'field', 'seen' ] ],
        [ 'else', [ 'cast', [ 'field', 'local_at' ], 'utc_datetime' ] ]
    ],
    early => [ 'case', [ [ 'lt', 'seen', $WALL_Z ], [ 'literal', 1, 'integer' ] ], [ 'else', [ 'literal', 0, 'integer' ] ] ],
);

sub document {

    my @fields = qw(id seen naive epoch local_at on_day words val);
    my %columns = (
        id       => { type => 'integer' },
        seen     => { type => 'utc_datetime' },
        naive    => { type => 'utc_datetime', storage => 'naive_utc' },
        epoch    => { type => 'epoch_datetime' },
        local_at => { type => 'naive_datetime' },
        on_day   => { type => 'date' },
        words    => { type => 'string' },
        val      => { type => 'integer', write => ['update'] },
    );
    my %also = (
        ( map { ( $_ => { type => 'utc_datetime', computed => { kind => 'expression', expression => $COMPUTED{$_} } } ) } qw(picked fixed mixed) ),
        either => { type => 'utc_datetime', computed => { kind => 'expression', expression => [ 'coalesce', [ 'field', 'twin.naive' ], [ 'field', 'seen' ] ] } },
        early  => { type => 'integer', computed => { kind => 'expression', expression => $COMPUTED{early} } },
    );
    my %twin_cols = %columns;
    $twin_cols{val} = { type => 'integer' };
    return {
        schema_version => 3,
        name => 'Events',
        schemas => {
            twins => {
                source_table => 'ivc_events',
                rows => 'shared',
                primary_key => 'id',
                field_order => [ @fields, 'picked' ],
                columns => {
                    %twin_cols,
                    picked => $also{picked},
                },
            },
        },
        source => {
            source_table => 'ivc_events',
            rows => 'shared',
            primary_key => 'id',
            field_order => [ @fields, sort keys %also ],
            columns => {
                %columns,
                %also,
            },
            associations => {
                twin => {
                    to => 'twins',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
                echoes => {
                    to => 'twins',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'many',
                },
            },
        },
        writes => {
            update => { bulk => $yes, expected_cardinality => 'many' },
            delete => { bulk => $yes, expected_cardinality => 'many' },
        },
    };
}
my $DOMAIN = Selecto::Domain->parse( document() );

# What each subject is, and the instant it holds in a row. $read is the zone
# that text without one is read in; $local the instant of local_at in it.
my %SUBJECT = (
    seen   => [ $E->field('seen') ],
    naive  => [ $E->field('naive') ],
    epoch  => [ $E->field('epoch') ],
    'twin.seen' => [ $E->field('twin.seen') ],
    ( map { ( $_ => [ $E->field($_) ] ) } qw(picked either twin.picked) ),
    fixed => [ $E->field('fixed'), sub { $_[0] > 4 ? $_[1] : InstantOracle::instant( $WALL_Z, $_[2] ) } ],
    mixed => [ $E->field('mixed'), sub { my ( $id, $at, $read ) = @_;
        return InstantOracle::instant( words($id), $read ) if $id % 4 == 2;
        return InstantOracle::instant( InstantOracle::shown( $at, 'UTC' ), $read ) if $id % 4 == 0;
        return $at;
    } ],
    'a coalesce'  => [ $E->coalesce( $E->field('seen'), $E->field('naive') ) ],
    'a cast'      => [ $E->cast( $E->field('naive'), 'utc_datetime' ) ],
    'cast text'   => [ $E->cast( $E->field('words'), 'utc_datetime' ), sub { InstantOracle::instant( words( $_[0] ), $_[2] ) } ],
    'cast local'  => [ $E->cast( $E->field('local_at'), 'utc_datetime' ),
        sub { InstantOracle::instant( InstantOracle::shown( $_[1], 'UTC' ), $_[2] ) } ],
    'a case'      => [ $E->value( [ 'case', [ [ 'gt', 'seen', $WALL ], [ 'field', 'seen' ] ], [ 'else', [ 'literal', $OTHER, 'utc_datetime' ] ] ] ),
        sub { $_[1] > InstantOracle::instant( $WALL, $_[2] ) ? $_[1] : InstantOracle::instant( $OTHER, 'UTC' ) } ],
    'typed text'  => [ $E->value( [ 'literal', $WALL, 'utc_datetime' ] ), sub { InstantOracle::instant( $WALL, $_[2] ) } ],
);

my %RIGHT = (
    eq  => sub { $_[0] == $_[1] }, ne  => sub { $_[0] != $_[1] },
    lt  => sub { $_[0] < $_[1] },  gte => sub { $_[0] >= $_[1] },
    in  => sub { $_[0] == $_[1] || $_[0] == $_[2] },
    'not in' => sub { $_[0] != $_[1] && $_[0] != $_[2] },
    between  => sub { $_[0] >= $_[1] && $_[0] <= $_[2] },
);
my $LATER   = '2026-06-10T18:00:00Z';
my %FILTER = (
    ( map { my $kind = $_; ( $kind => sub { $E->$kind(@_) } ) } qw(eq ne lt gte) ),
    in       => sub { $E->in( $_[0], [ $_[1], $LATER ] ) },
    'not in' => sub { $E->not( $E->in( $_[0], [ $_[1], $LATER ] ) ) },
    between  => sub { $E->between( $_[0], $_[1], $LATER ) },
);

# Session, query zone and host's default; a query's zone is read first. The
# last four run a part of the subjects.
my @EVERY = (
    [ 'America/Denver', undef,            undef ],
    [ 'UTC',            'Asia/Kolkata',   undef ],
    [ 'America/Denver', undef,            'Asia/Kolkata' ],
    [ 'Asia/Kolkata',   'America/Denver', 'UTC' ],
    [ 'UTC',            undef,            undef,            1 ],
    [ 'Asia/Kolkata',   undef,            undef,            1 ],
    [ 'America/Denver', 'UTC',            undef,            1 ],
    [ 'UTC',            undef,            'America/Denver', 1 ],
);

sub outcome {
    my ($run) = @_;
    my $result = eval { $run->() };
    return $result if defined $result;
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code . ': ' . $error->message : "died: $error";
}

for my $kind (qw(postgresql duckdb sqlite mysql mariadb)) {
    subtest $kind => sub {
        my $dbh   = InstantOracle::connect_to($kind) or plan skip_all => "no $kind";
        my $zoned = $kind eq 'postgresql' || $kind eq 'duckdb';
        my $session = sub {
            $dbh->do( $kind eq 'duckdb' ? "SET TimeZone = '$_[0]'" : "SET TIME ZONE '$_[0]'" ) if $zoned;
        };
        my ( $aware, $naive, $text ) =
            $zoned            ? ( 'TIMESTAMPTZ', 'TIMESTAMP', 'TEXT' )
          : $kind eq 'sqlite' ? ( 'TEXT', 'TEXT', 'TEXT' )
          :                     ( 'DATETIME', 'DATETIME', 'VARCHAR(40)' );
        my $create = sub {
            $session->('UTC');
            $dbh->do('DROP TABLE IF EXISTS ivc_events');
            my $day = $kind eq 'sqlite' ? 'TEXT' : 'DATE';
            $dbh->do("CREATE TABLE ivc_events (id INTEGER PRIMARY KEY, seen $aware, naive $naive, epoch BIGINT, local_at $naive, on_day $day, words $text, val INTEGER)");
        };
        $create->();
        my $fills = 0;
        my $fill = sub {
            my ($zone) = @_;

            # A DuckDB in memory keeps the space of deleted rows.
            if ( $kind eq 'duckdb' && !( ++$fills % 25 ) ) {
                $dbh->disconnect;
                $dbh = InstantOracle::connect_to($kind);
                $create->();
            }
            $session->('UTC');
            $dbh->do('DELETE FROM ivc_events');
            $dbh->do( 'INSERT INTO ivc_events VALUES ' . join ', ',
                map { my $at = InstantOracle::shown( $AT[ $_ - 1 ], 'UTC' );
                    "($_, '$at', '$at', $AT[$_ - 1], '$at', '" . substr( $at, 0, 10 ) . "', '" . words($_) . "', 0)" } @IDS );
            $session->($zone);
        };

        for my $zones ( $zoned ? @EVERY : ( [ 'UTC', undef, undef ], [ 'UTC', 'UTC', undef ], [ 'UTC', undef, 'UTC' ] ) ) {
            my ( $connection, $asked, $default, $brief ) = @$zones;
            my $read = $asked // $default // $connection;
            my $name = join ' ', $connection, ( $asked ? "query $asked" : () ), ( $default ? "host $default" : () );
            $fill->($connection);
            my $new = sub {
                return Selecto::Engine->new(
                    domain  => $DOMAIN,
                    adapter => Selecto->adapter( $kind => ( dbh => $dbh, $default ? ( default_timezone => $default ) : () ) )
                );
            };
            my $warm    = $new->();
            my $written = $new->();
            $written->execute_write( Selecto::Write::Command->new( operation => 'update', relation => 'ivc_events',
                expected_count => 1, assignments => { val => 0 }, predicate => $E->eq( 'id', 1 ) ) );
            my $query = sub {
                my ($engine) = @_;
                return $asked ? $engine->query->use_timezone($asked) : $engine->query;
            };
            my $rows = sub {
                my ( $engine, $build ) = @_;
                return outcome( sub { join ' ', map { $_->[0] } @{ $engine->all( $build->( $query->($engine) ) )->{rows} } } );
            };
            my $holds = sub {
                my ( $subject, $id ) = @_;
                my $of = $SUBJECT{$subject}[1] // return $AT[ $id - 1 ];
                return $of->( $id, $AT[ $id - 1 ], $read );
            };
            my @wrong;
            my $same = sub {
                my ( $what, $right, $build, @engines ) = @_;
                for my $engine ( @engines ? @engines : ( $new->(), $warm, $written ) ) {
                    my $got = $rows->( $engine, $build );
                    push @wrong, "$what: $got, not $right" if $got ne $right;
                }
            };
            my $check = sub { is( scalar(@wrong), 0, "$name: $_[0]" ) or diag join "\n", @wrong[ 0 .. ( $#wrong > 7 ? 7 : $#wrong ) ]; @wrong = () };

            for my $subject ( $brief ? ( 'seen', 'naive', 'a coalesce', 'mixed' ) : sort keys %SUBJECT ) {
                my $expression = $SUBJECT{$subject}[0];
                my $stored     = $subject =~ /\A(?:seen|naive|epoch|twin[.]seen)\z/;
                for my $value (@VALUES) {
                    my @bounds = map { InstantOracle::instant( $_, $read ) } $value, $LATER;
                    for my $filter ( $value =~ /12:00:00(?:Z|\z)|01:30:00\z/ ? sort keys %FILTER : qw(eq lt) ) {
                        my $right = join ' ', grep { $RIGHT{$filter}->( $holds->( $subject, $_ ), @bounds ) } @IDS;
                        $same->( "$subject $filter $value", $right, sub {
                            $_[0]->select('id')->where( $FILTER{$filter}->( $expression, $value ) )->order_by( 'id', 'asc' ) },
                            $stored || $value eq $WALL ? () : $new->() );
                    }
                }
                my @order = sort { $holds->( $subject, $a ) <=> $holds->( $subject, $b ) || $a <=> $b } @IDS;
                $same->( "order by $subject", "@order", sub { $_[0]->select('id')->order_by( $expression, 'asc' )->order_by( 'id', 'asc' ) } );
                @order = sort { $holds->( $subject, $b ) <=> $holds->( $subject, $a ) || $a <=> $b } @IDS;
                $same->( "order by $subject desc", "@order", sub { $_[0]->select('id')->order_by( $expression, 'desc' )->order_by( 'id', 'asc' ) } );
                $check->($subject);
            }

            # A column beside another column or expression.
            for my $pair ( [qw(seen picked)], [qw(seen naive)], [qw(epoch naive)], [qw(picked epoch)], [qw(either twin.seen)], [qw(seen fixed)], [qw(fixed mixed)] ) {
                my ( $left, $right ) = @$pair;
                for my $filter (qw(eq lt gte)) {
                    $same->( "$left $filter $right", join( ' ', grep { $RIGHT{$filter}->( $holds->( $left, $_ ), $holds->( $right, $_ ) ) } @IDS ),
                        sub { $_[0]->select('id')->where( $FILTER{$filter}->( map { $SUBJECT{$_}[0] } @$pair ) )->order_by( 'id', 'asc' ) } );
                }
            }
            $same->( 'seen beside local_at', join( ' ', grep { $AT[ $_ - 1 ] >= InstantOracle::instant( InstantOracle::shown( $AT[ $_ - 1 ], 'UTC' ), $read ) } @IDS ),
                sub { $_[0]->select('id')->where( $E->gte( 'seen', $E->field('local_at') ) )->order_by( 'id', 'asc' ) } );
            $check->('columns and expressions');

            # The condition of a CASE, and a computed one.
            my $noon = InstantOracle::instant( $WALL, $read );
            my $noon_z = InstantOracle::instant( $WALL_Z, $read );
            $same->( 'a computed CASE', join( ' ', grep { $AT[ $_ - 1 ] < $noon_z } @IDS ),
                sub { $_[0]->select('id')->where( $E->eq( 'early', 1 ) )->order_by( 'id', 'asc' ) } );
            $same->( 'exists', join( ' ', grep { $AT[ $_ - 1 ] < $noon } @IDS ),
                sub { $_[0]->select('id')->where( $E->exists( 'twin', $E->lt( 'picked', $WALL ) ) )->order_by( 'id', 'asc' ) } );
            for my $column (qw(seen naive epoch)) {
                for my $value ( @VALUES[ 1, 3 ] ) {
                    my $got = outcome( sub {
                        my $engine = $new->();
                        my $echoes = $E->related_collection( 'echoes', ['id'], filters => [ [ $column, $value ] ] )->as('echoes');
                        my $rows   = $engine->all( $query->($engine)->select( 'id', $echoes )->order_by( 'id', 'asc' ) )->{rows};
                        join ' ', map { $_->[0] } grep { ( ref( $_->[1] ) ? JSON::PP->new->allow_blessed->encode( $_->[1] ) : $_->[1] ) =~ /[0-9]/ } @$rows;
                    } );
                    my $right = join ' ', grep { $AT[ $_ - 1 ] == InstantOracle::instant( $value, $read ) } @IDS;
                    push @wrong, "related rows of $column $value: $got, not $right" if $got ne $right;
                }
            }
            $check->('conditions');

            # The columns of a joined query hold instants too.
            my @inside = ( 'id', map { $E->field($_)->as("c_$_") } qw(seen naive epoch picked fixed) );
            my @names  = ( 'id', map { "c_$_" } qw(seen naive epoch picked fixed) );
            my %nested = (
                cte => sub { $_[0]->with_cte( 'inner_rows', $DOMAIN, Selecto::Query->new->select(@inside), columns => \@names,
                    join => { owner_key => $_[1], related_key => $_[1] eq 'id' ? 'id' : 'c_seen' } ) },
                subquery => sub { $_[0]->subquery_join( 'inner_rows', $DOMAIN, Selecto::Query->new->select(@inside), columns => \@names, type => 'inner',
                    on => [ { left => $_[1], right => $_[1] eq 'id' ? 'id' : 'c_seen' } ] ) },
                !$new->()->adapter->supports('lateral_join') ? () : ( lateral => sub { $_[0]->lateral_join( 'inner_rows', $DOMAIN, Selecto::Query->new->select(@inside), columns => \@names, type => 'inner',
                    correlations => { $_[1] eq 'id' ? 'id' : 'seen', $_[1] } ) } ),
            );
            for my $way ( sort keys %nested ) {
                for my $column ( $brief ? 'seen' : qw(seen naive epoch picked fixed) ) {
                    my $field = $E->field("inner_rows.c_$column");
                    for my $value ( @VALUES[ 1, 3, 6, 7, 9 ] ) {
                        my $bound = InstantOracle::instant( $value, $read );
                        for my $filter (qw(eq lt gte)) {
                            $same->( "$way $column $filter $value", join( ' ', grep { $RIGHT{$filter}->( $holds->( $column, $_ ), $bound ) } @IDS ),
                                sub { $nested{$way}->( $_[0], 'id' )->select('id')->where( $FILTER{$filter}->( $field, $value ) )->order_by( 'id', 'asc' ) }, $warm );
                        }
                    }
                    my @order = sort { $holds->( $column, $a ) <=> $holds->( $column, $b ) || $a <=> $b } @IDS;
                    $same->( "order by $way $column", "@order", sub { $nested{$way}->( $_[0], 'id' )->select('id')->order_by( $field, 'asc' )->order_by( 'id', 'asc' ) }, $warm );
                }
                for my $key ( 'seen', 'naive', $kind =~ /mysql|mariadb/ && $way eq 'lateral' ? () : 'epoch' ) {
                    $same->( "$way joined by $key", "@IDS", sub { $nested{$way}->( $_[0], $key )->select('id')->order_by( 'id', 'asc' ) }, $warm );
                }
            }
            $check->('joined queries');

            # Shown as before: the wall time in the zone of the read.
            for my $way ( '', sort keys %nested ) {
                my $got = outcome( sub {
                    my $engine = $new->();
                    my $asked  = $query->($engine);
                    $asked = $nested{$way}->( $asked, 'id' ) if $way;
                    my $rows = $engine->all( $asked->select( $way ? ( 'inner_rows.c_seen', 'inner_rows.c_picked' ) : ( 'seen', 'picked' ) )->order_by( 'id', 'asc' ) )->{rows};
                    join ' ', map { join '=', map { s/T/ /r } @$_ } @$rows;
                } );
                is( $got, join( ' ', map { my $at = InstantOracle::shown( $_, $read ); "$at=$at" } @AT ), "$name: shown " . ( $way || 'plainly' ) );
            }

            # Grouped by a time that is shown, a filter still sees the instant.
            $same->( 'grouped', join( ' ', grep { $AT[ $_ - 1 ] >= $noon } @IDS ),
                sub { $_[0]->select( 'id', 'picked' )->where( $E->gte( 'picked', $WALL ) )->group_by( 'id', 'picked' )->order_by( 'id', 'asc' ) } );
            $same->( 'grouped, in order', join( ' ', sort { $AT[ $a - 1 ] <=> $AT[ $b - 1 ] } @IDS ),
                sub { $_[0]->select( 'id', 'picked' )->group_by( 'id', 'picked' )->order_by( 'picked', 'asc' ) } );
            $same->( 'a filter on groups', join( ' ', grep { $AT[ $_ - 1 ] >= $noon } @IDS ), sub {
                $_[0]->with_cte( 'totals', $DOMAIN, Selecto::Query->new->select( 'id', $E->max('picked')->as('last') )->group_by('id'),
                    columns => [qw(id last)], join => { owner_key => 'id', related_key => 'id' } )
                  ->select('id')->where( $E->gte( $E->field('totals.last'), $WALL ) )->order_by( 'id', 'asc' ) } );
            $check->('groups');

            # A calendar period of a computed time.
            for my $day (qw(2026-06-10 2026-11-01 2026-03-08)) {
                my $right = join ' ', grep { InstantOracle::shown( $AT[ $_ - 1 ], $read ) =~ /\A$day/ } @IDS;
                $same->( "$_ on $day", $right, sub { $_[0]->select('id')->where( $E->on( $_, $day ) )->order_by( 'id', 'asc' ) } ) for qw(seen naive epoch picked either);
                $same->( "date of $_ $day", $right, sub { $_[0]->select('id')->where( $E->eq( $E->cast( $E->field($_), 'date' ), $day ) )->order_by( 'id', 'asc' ) } ) for qw(seen picked);
            }
            my $right = join ' ', grep { InstantOracle::shown( $holds->( 'fixed', $_ ), $read ) =~ /\A2026-06-10/ } @IDS;
            $same->( 'date of fixed', $right, sub { $_[0]->select('id')->where( $E->eq( $E->cast( $E->field('fixed'), 'date' ), '2026-06-10' ) )->order_by( 'id', 'asc' ) } );
            my $hours = $E->value( [ 'hours_between', [ 'literal', $WALL, 'utc_datetime' ], [ 'field', 'picked' ] ] );
            $same->( 'hours since', join( ' ', grep { $AT[ $_ - 1 ] - $noon > 3600 } @IDS ), sub { $_[0]->select('id')->where( $E->gt( $hours, 1 ) )->order_by( 'id', 'asc' ) } );
            $check->('days and durations');

            # The filters of updates and deletes.
            $read = $default // $connection;
            for my $column (qw(seen naive epoch)) {
                for my $value ( @VALUES[ $brief ? ( 1, 3 ) : 0 .. $#VALUES ] ) {
                    for my $filter (qw(eq lt not_in)) {
                        my $test   = $filter =~ s/_/ /r;
                        my @bounds = map { InstantOracle::instant( $_, $read ) } $value, $LATER;
                        my $right  = join ' ', grep { $RIGHT{$test}->( $AT[ $_ - 1 ], @bounds ) } @IDS;
                        for my $operation (qw(update delete)) {
                            $fill->($connection);
                            my $got = outcome( sub {
                                $new->()->execute_write( Selecto::Write::Command->new( operation => $operation, relation => 'ivc_events', expected_count => undef,
                                    assignments => $operation eq 'update' ? { val => 1 } : {}, predicate => $E->all( $E->in( 'id', \@IDS ), $FILTER{$test}->( $E->field($column), $value ) ) ) );
                                my %left = map { ( $_ => 1 ) } @{ $dbh->selectcol_arrayref('SELECT id FROM ivc_events WHERE val = 0') };
                                return join ' ', grep { !$left{$_} } @IDS;
                            } );
                            push @wrong, "$operation $column $test $value: $got, not $right" if $got ne $right;
                        }
                    }
                }
            }
            $check->('updates and deletes');
        }
        $session->('UTC');
        $dbh->do('DROP TABLE ivc_events');
        $dbh->disconnect;
    };
}

# A cached statement binds what a compiled one does, for a value of any type
# beside a column of any type.
for my $kind (qw(sqlite postgresql)) {
    subtest "$kind: the compile cache" => sub {
        my $dbh     = InstantOracle::connect_to($kind) or plan skip_all => "no $kind";
        my $contract = document();
        delete $contract->{source}{columns}{$_} for my @computed = grep { $contract->{source}{columns}{$_}{computed} } keys %{ $contract->{source}{columns} };
        my %computed = map { ( $_ => 1 ) } @computed;
        $contract->{source}{field_order} = [ grep { !$computed{$_} } @{ $contract->{source}{field_order} } ];
        $contract->{schemas} = {};
        $contract->{source}{associations} = {};
        $contract->{source}{columns}{$_} = { type => $_ } for my @types = qw(decimal boolean uuid float);
        push @{ $contract->{source}{field_order} }, @types;
        my $domain = Selecto::Domain->parse($contract);
        my @values = ( @VALUES, '2026-06-10T12:00:00.500Z', '2026-06-10 12:00:00+05', 1781092800, '1781092800', '1781092800.25', 1.5, '1.50', 0, '', 'text', undef, $yes, JSON::PP::false, '2026-13-01T00:00:00Z' );
        my ( $cached, $compiled ) = map {
            Selecto::Engine->new( domain => $domain, adapter => Selecto->adapter( $kind => ( dbh => $dbh, compile_cache => $_ ) ) )
        } 1, 0;
        my $statement = sub {
            my ( $engine, $filter ) = @_;
            return outcome( sub {
                my $made = $engine->compile( $engine->query->select('id')->where($filter) );
                return JSON::PP->new->canonical->allow_blessed->convert_blessed->encode( [ $made->sql, map { defined ? "$_" : undef } @{ $made->params } ] );
            } );
        };
        my @wrong;
        for my $column ( @{ $contract->{source}{field_order} } ) {
            for my $filter ( sort keys %FILTER ) {
                $statement->( $cached, $FILTER{$filter}->( $E->field($column), $_ ) ) for @VALUES[ 0, 3 ], 7, 'other';
                for my $value (@values) {
                    my ( $hit, $made ) = map { $statement->( $_, $FILTER{$filter}->( $E->field($column), $value ) ) } $cached, $compiled;
                    push @wrong, "$column $filter " . ( $value // 'NULL' ) . ": $hit, not $made" if $hit ne $made;
                }
            }
        }
        is( scalar(@wrong), 0, 'binds what a compilation binds' ) or diag join "\n", @wrong[ 0 .. ( $#wrong > 9 ? 9 : $#wrong ) ];
        $dbh->disconnect;
    };
}

done_testing;
