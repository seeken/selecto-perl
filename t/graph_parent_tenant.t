use 5.034;
use strict;
use warnings;
use FindBin ();
use lib "$FindBin::Bin/lib";
use Test::More;
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();
use TestDatabases       ();

# The children of a stored order are those of the order's own tenant, also where each
# tenant has its own order 1 and the host limits the write to both tenants, or to none.
# Synthetic data only.

my $E = 'Selecto::Expression';

sub relation {
    my ( $table, $tenants, $associations, @more ) = @_;
    my @fields = ( qw(id qty), @more, @$tenants );
    return { source_table => $table, primary_key => 'id', tenant_field => $tenants->[0], fields => \@fields,
        columns => { map { ( $_ => { type => 'integer' } ) } @fields }, associations => $associations };
}

sub writes {
    my ( $scope, @fields ) = @_;
    return ( operations => { ( map { ( $_ => { enabled => 1 } ) } qw(insert update delete) ),
            upsert => { enabled => 1, conflict_targets => [ ['id'], [qw(tenant_id id)], [qw(tenant_id site_id id)] ] } },
        fields => { map { ( $_ => { insertable => 1, updatable => 1 } ) } @fields },
        ( $scope ? ( scope => { tenant => { field => $scope } } ) : () ) );
}

# Of two tenant columns the lines store the second one without declaring it.
sub domain {
    my ( $sync, $bounded, @tenants ) = @_;
    my @line = ( 'gpt_lines', \@tenants, {}, 'order_id' );
    my %order = writes( $tenants[1], qw(id qty), @tenants );
    delete $order{operations}{upsert};
    my %line = writes( @tenants > 1 ? $tenants[0] : undef, qw(id qty), @tenants );
    return Selecto::Domain->parse( { schema_version => 1, name => 'orders', joins => {}, schemas => { lines => relation(@line) },
        source => relation( 'gpt_orders', \@tenants, { lines => { queryable => 'lines', owner_key => 'id', related_key => 'order_id', cardinality => 'many' } } ),
        writes => { %order, relationships => { lines => {
            writable => 1, ownership => 'owned', cardinality => 'many', table => 'gpt_lines', parent_key => 'id', child_key => 'order_id',
            identity_fields => ['id'], ( $bounded ? ( max_items => 4 ) : () ), allowed_ops => [qw(insert update upsert delete)], ( $sync ? ( strategy => 'sync', delete_missing => 1 ) : () ),
            domain => { schema_version => 1, name => 'lines', joins => {}, schemas => {}, source => relation(@line), writes => \%line } } } } } );
}

# What a database cannot do in a nested write is refused.
my %CANNOT = (
    sqlite  => qr/\Aownership_storage_not_evaluable\z/,     # ids that repeat
    duckdb  => qr/\A(?:write_capability_missing|query_rule_not_evaluable)\z/,    # a full set, a write within limits
    map { ( $_ => qr/\A(?:write_capability_missing|query_rule_not_evaluable|write_returning_missing|required_data_rule_pending)\z/ ) } qw(mysql mariadb),
);

for my $name ( TestDatabases::names() ) {
    my $dbh     = TestDatabases::connect_to($name);
    my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
    for my $tenants ( ['tenant_id'], [qw(tenant_id site_id)] ) {
        my $two    = @$tenants > 1;
        my @mine   = $two ? ( 7, 70 ) : 7;
        my @theirs = $two ? ( 7, 71 ) : 8;
        my $of     = sub { my @values = @_; return ( qty => 9, map { ( $tenants->[$_] => $values[$_] ) } 0 .. $#$tenants ) };
        my $lines  = sub {
            my @tenant = @_;
            return join ' ', map { join ':', @$_ } @{ $dbh->selectall_arrayref( 'SELECT id, qty FROM gpt_lines WHERE '
                  . join( ' AND ', map { "$tenants->[$_] = $tenant[$_]" } 0 .. $#$tenants ) . ' ORDER BY id' ) };
        };
        for my $repeats ( 1, 0 ) {
            my $key = join ', ', $repeats ? @$tenants : (), 'id';
            my $other = $repeats ? 1 : 2;
            my $typed = join ', ', map { "$_ integer NOT NULL" } @$tenants;

            # The table would fill the last tenant column of a line with the other tenant.
            my $filled = "$typed DEFAULT $theirs[-1]";
            my ( $m, $t ) = map { join ', ', @$_ } \@mine, \@theirs;
            my $clear = sub { $dbh->do("DROP TABLE IF EXISTS $_") for qw(gpt_lines gpt_orders) };
            my $fill  = sub {
                $clear->();
                $dbh->do($_) for "CREATE TABLE gpt_orders (id integer NOT NULL, qty integer, $typed, PRIMARY KEY ($key))",
                  "CREATE TABLE gpt_lines (id integer NOT NULL, qty integer, order_id integer, $filled, PRIMARY KEY ($key))",
                  "INSERT INTO gpt_orders VALUES (1, 0, $m), ($other, 0, $t)",
                  "INSERT INTO gpt_lines VALUES (10, 1, 1, $m), (11, 1, 1, $m), (18, 1, 1, $t), (19, 1, $other, $t)",
                  $repeats ? "INSERT INTO gpt_lines VALUES (10, 1, 1, $t)" : ();
            };

            # The lines of tenant 7's order afterwards; undef is a refusal.
            my @cases = (
                [ 'a full set of none',                   'set', '' ],
                [ 'a full set that keeps one',            'set', '10:9', [ update => 10, qty => 9 ] ],
                [ 'a full set of a new one',              'set', '12:9', [ insert => 12, $of->(@mine) ] ],
                [ 'a full set with a line of the other',  'set', undef, [ update => 18, qty => 9 ] ],
                [ 'a change',                             'graph', '10:9 11:1', [ update => 10, qty => 9 ] ],
                [ 'a removal',                            'graph', '11:1', [ delete => 10 ] ],
                [ 'two changes',                          'graph', '10:9 11:9', [ update => 10, qty => 9 ], [ update => 11, qty => 9 ] ],
                [ 'a change of a line of the other',      'graph', undef, [ update => 18, qty => 9 ] ],
                [ 'a change beside one of the other',     'graph', undef, [ update => 10, qty => 9 ], [ update => 18, qty => 9 ] ],
                [ 'a removal of a line of the other',     'graph', undef, [ delete => 18 ] ],
                [ 'a line moved to the other',            'graph', undef, [ update => 10, $of->(@theirs) ] ],
                [ 'a new line of the other',              'graph', undef, [ insert => 12, $of->(@theirs) ] ],
                [ 'a new line',                           'graph', '10:1 11:1 12:9', [ insert => 12, $of->(@mine) ] ],
                [ 'a new line without its tenant',        'graph', undef, [ insert => 12, qty => 9 ] ],
                [ 'a new order',                          'new', '10:1 11:1 12:9', [ insert => 12, $of->(@mine) ] ],
                [ 'a new order with a line of the other', 'new', undef, [ insert => 12, $of->(@mine) ], [ insert => 13, $of->(@theirs) ] ],
                [ 'a new order with a line without its tenant', 'new', undef, [ insert => 12, qty => 9 ] ],
                [ 'a saved line of the other',            'graph', undef, [ upsert => 18, $of->(@theirs) ] ],
                [ 'a saved line with the id of the other', 'graph', $repeats ? '10:1 11:1 18:9' : undef, [ upsert => 18, $of->(@mine) ] ],
            );
            # With max_items the stored lines are read before the write.
            for ( map { my $limit = $_; map { [ $limit, $_ ] } 0, 1 } qw(none both engine) ) {
                my ( $limit, $bounded ) = @$_;
                for my $case (@cases) {
                    my ( $what, $way, $want, @lines ) = @$case;

                    # The engine's tenant is filled in.
                    $want = '10:1 11:1 12:9' if $what =~ /without its tenant/ && $limit eq 'engine' && !$two;
                    my $label  = "$name, @$tenants, repeated ids $repeats, limit $limit, max_items $bounded, $what";
                    my $domain = domain( $way eq 'set', $bounded, @$tenants );
                    $domain = $domain->with_required_predicate(
                        $two ? $E->in( site_id => 70, 71 ) : $E->in( tenant_id => 7, 8 ) )
                      if $limit eq 'both';
                    my $engine = Selecto::Engine->new( domain => $domain, adapter => $adapter,
                        ( $limit eq 'engine' || $two && $limit eq 'both' ? ( scope => { tenant => 7 } ) : () ) );
                    my @nodes = map {
                        my ( $operation, $id, %set ) = @{ $lines[$_] };
                        my $new = $operation eq 'insert' || $operation eq 'upsert';
                        { id => "line_$_", bindings => [ { field => 'order_id', from => 'order', key => 'id' } ],
                            command => Selecto::Write::Command->new( operation => $operation, relation => 'gpt_lines', expected_count => 1,
                                assignments => { ( $new ? ( id => $id ) : () ), %set }, ( $new ? () : ( predicate => $E->eq( id => $id ) ) ),
                                metadata => { returning => ['id'], ( $operation eq 'upsert'
                                    ? ( conflict_target => [ $repeats ? @$tenants : (), 'id' ], upsert_update_fields => ['qty'] ) : () ) } ) };
                    } 0 .. $#lines;
                    $fill->();
                    my $before = [ $lines->(@mine), $lines->(@theirs) ];
                    my $code = eval {
                        my $result = $engine->execute_graph( Selecto::Write::Graph->new(
                            nodes => [ { id => 'order', command => Selecto::Write::Command->new( relation => 'gpt_orders', expected_count => 1,
                                metadata => { returning => ['id'] },
                                $way eq 'new'
                                ? ( operation => 'insert', assignments => { id => 5, $of->(@mine) } )
                                : ( operation => 'update', assignments => { qty => 9 },
                                    predicate => $E->all( $E->eq( id => 1 ), map { $E->eq( $tenants->[$_] => $mine[$_] ) } 0 .. $#mine ) ) ) }, @nodes ],
                            ( $way eq 'set' ? ( owned_sets => [ { parent => 'order', relationship => 'lines',
                                nodes => [ map { $_->{id} } @nodes ], delete_missing => 1 } ] ) : () ) ) );
                        is_deeply $result->nodes->{order}->values, { id => $way eq 'new' ? 5 : 1 }, "$label: the result has what was asked for";
                        'stored';
                    } // ( blessed($@) && $@->isa('Selecto::Error') ? $@->code : "died: $@" );
                    diag "$label: $code " . ( ref $@ ? $@->message : '' ) if $ENV{WHY} && $code ne 'stored';
                    is $lines->(@theirs), $before->[1], "$label: the other tenant keeps its lines ($code)";
                    is $lines->(@mine), $code eq 'stored' ? $want : $before->[0], "$label: $code";
                    unlike $code, qr/\A(?:died|query_error)/, "$label: a documented code";

                    # Without a limit on the site, two columns are not written; an upsert
                    # needs its key in the conflict target, or its owner.
                    next if $two && $limit ne 'both' || $what =~ /saved/;
                    next if $CANNOT{$name} && $code =~ $CANNOT{$name} && ( $name ne 'sqlite' || $repeats );
                    if   ( defined $want ) { is $code, 'stored', "$label: is stored" }
                    else                   { like $code, qr/\A(?:tenant_mismatch|cardinality_mismatch|missing_tenant_scope|ambiguous_candidate_identity)\z/, "$label: is refused" }
                }
            }
            $clear->();
        }
    }
}
done_testing;
