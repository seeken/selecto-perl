use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use lib 't/lib';
use Selecto::Engine            ();
use Selecto::Expression        ();
use Selecto::Write             ();
use Selecto::Write::Expression ();
use Selecto::Write::Operation  ();
use Selecto::Write::PortableCommand ();
use TestParentType             ();

# A key that conditions take to different tables, beside the shared cases of
# t/parent_type_cases.t: counts, conditions of several kinds, and what is not
# checked. Synthetic data only.

my $E       = 'Selecto::Expression';
my $V       = 'Selecto::Write::Expression';
my $NOTES   = TestParentType::table('notes');
my @backends = TestParentType->backends;
plan skip_all => 'no database driver is installed' unless @backends;

sub code_of {
    my ($code) = @_;
    return 'stored' if eval { $code->(); 1 };
    my $e = $@;
    return blessed($e) && $e->isa('Selecto::Error') ? $e->code : "died: $e";
}

sub update {
    my ( $set, $predicate, %o ) = @_;
    return Selecto::Write::Command->new( operation => 'update', relation => $NOTES, assignments => $set,
        predicate => $predicate, %o );
}

for my $kind (@backends) {
    my $test = TestParentType->new($kind);
    my $dbh  = $test->dbh;
    my $note = sub { join '|', map { $_ // 'NULL' } $dbh->selectrow_array("SELECT parent_id, parent_type, weight FROM $NOTES WHERE id = $_[0]") };
    my $run  = sub {
        my ( $engine, $command ) = @_;
        $test->fill;
        my $before = $test->snapshot;
        my $result;
        my $code = code_of( sub { $result = $engine->execute_write($command) } );
        is_deeply $test->snapshot, $before, '(nothing is stored)' if $code ne 'stored';
        return $code eq 'stored' ? $result->affected_rows : $code;
    };

    subtest "$kind: how many rows" => sub {
        my $engine = $test->engine( 'choice', 'notes',
            change => sub { $_[0]{writes}{update}{expected_cardinality} = 'many' } );
        my $vendor = { parent_type => 'vendor' };
        my $in     = sub { $E->in( id => [@_] ) };
        is $run->( $engine, update( $vendor, $in->( 13, 23 ), expected_count => 2 ) ), 2, 'an exact count of rows that fit';
        is $run->( $engine, update( $vendor, $in->( 10, 13 ), expected_count => 2 ) ), 'cardinality_mismatch', 'and with one that does not';
        is $run->( $engine, update( $vendor, $in->( 10, 13 ), expected_count => 1 ) ),
          $kind eq 'duckdb' ? 'write_capability_missing' : 'cardinality_mismatch', 'a row that does not fit is not left out to reach the count';
        for my $expected ( [ at_least => 1 ], [ at_most => 5 ], [ between => 1, 3 ] ) {
            my @o = ( expected_count => undef, metadata => { expected_cardinality => $expected } );
            is $run->( $engine, update( $vendor, $in->( 13, 23 ), @o ) ), 2, "$expected->[0]: rows that fit";
            is $run->( $engine, update( $vendor, $in->( 10, 13 ), @o ) ), 'cardinality_mismatch', 'and with one that does not';
        }
        is $run->( $engine, update( $vendor, $in->( 10, 13 ), expected_count => undef, metadata => { returning => ['id'] } ) ),
          'cardinality_mismatch', 'as with returned values';
        SKIP: {
            skip 'takes no update of rows that the key does not name', 2 if $kind eq 'duckdb';
            is $run->( $engine, update( $vendor, $E->eq( body => 'n' ), expected_count => undef ) ), 'cardinality_mismatch', 'any note of the tenant';
            is $run->( $engine, update( $vendor, $E->eq( parent_id => 3 ), expected_count => undef ) ), 2, 'those of parent 3';
        }
        $test->fill;
        is code_of( sub { $engine->execute_batch( Selecto::Write::Batch->new( [
            update( { body => 'first' }, $E->eq( id => 13 ), expected_count => 1 ),
            update( $vendor, $E->eq( id => 10 ), expected_count => 1 ) ] ) ) } ), 'cardinality_mismatch', 'a batch';
        is scalar( $dbh->selectrow_array("SELECT count(*) FROM $NOTES WHERE body = 'first'") ), 0, 'is undone';
        my $error = do { local $@; eval { $engine->execute_write( update( $vendor, $E->eq( id => 15 ), expected_count => 1 ) ) }; $@ };
        is_deeply [ keys %{ $error->details } ], ['expected'], 'the refusal names no row and no value';
        return if $test->tenantless;
        my $portable = Selecto::Write::PortableCommand->compile(
            Selecto::Write::Operation->new( $test->contract( 'choice', 'notes' ) )->filters( [ [ 'id', 'eq', 10 ] ] )->update($vendor),
            context => { tenant_id => 7 } )->{command};
        is $run->( $engine, $portable ), 'cardinality_mismatch', 'a portable command';
    };

    subtest "$kind: what is compared" => sub {
        my $engine = $test->engine( 'two_conditions', 'notes' );
        my $id     = sub { ( $E->eq( id => $_[0] ), expected_count => 1 ) };
        my $keep   = $V->coalesce( $V->field('parent_type'), 'customer' );
        is $run->( $engine, update( { parent_type => $keep, weight => 9 }, $id->(10) ) ), $test->tenantless ? 1 : 'invalid_domain',
          'an expression is not known before the write';
        is $run->( $engine, update( { parent_type => $keep, weight => 11 }, $id->(10) ) ), $test->tenantless ? 'cardinality_mismatch' : 'invalid_domain',
          'without a tenant the known value is compared';
        is $run->( $engine, update( { parent_type => $V->literal('vendor') }, $id->(10) ) ), 'cardinality_mismatch', 'a literal is a known value';
        is $run->( $engine, update( { body => 'x' }, $id->(24) ) ), 1, 'a write of another field is not checked';

        my $equals = sub {
            my ($op) = @_;
            return $test->engine( 'choice', 'notes', change => sub {
                $_->{where}[0][0] = $op for values %{ $_[0]{source}{associations} } } );
        };
        is $run->( $equals->('ne'), update( { parent_type => 'other' }, $id->(10) ) ), 1, 'ne: another kind';
        is $run->( $equals->('ne'), update( { parent_type => 'customer' }, $id->(10) ) ), 'cardinality_mismatch', 'ne: the same kind';
        is $run->( $equals->('ne'), update( { parent_type => undef }, $id->(10) ) ), 'cardinality_mismatch', 'ne: NULL fits nothing';

        my $own = sub { my ($contract) = @_;
            $contract->{source}{associations}{vendor} = { to => 'note', on => { parent_id => 'id' }, join => 'left',
                cardinality => 'one', where => [ [ 'eq', 'body', [ 'this', 'parent_type' ] ] ] };
            $contract->{schemas}{note} = JSON::PP->new->decode( JSON::PP->new->encode( $contract->{source} ) );
            $contract->{schemas}{note}{associations} = {};
            delete $_->{write} for values %{ $contract->{schemas}{note}{columns} }; };
        $engine = $test->engine( 'choice', 'notes', change => $own );
        $test->fill;
        $dbh->do("UPDATE $NOTES SET parent_id = 13 WHERE id = 10");
        is code_of( sub { $engine->execute_write( update( { parent_type => 'n' }, $id->(10) ) ) } ), 'stored', 'a parent in the same table';
        is code_of( sub { $engine->execute_write( update( { parent_type => 'm' }, $id->(10) ) ) } ), 'cardinality_mismatch', 'has to fit too';

        my $plain = sub { delete $_[0]{source}{associations}{vendor}{where} };
        is $run->( $test->engine( 'choice', 'notes', change => $plain ), update( { parent_type => 'any' }, $id->($_) ) ),
          $test->tenantless ? $_ == 13 ? 1 : 'cardinality_mismatch' : 'invalid_domain',
          "note $_: beside an association without conditions no type names one table"
          for 13, 10;
        # Exercise a scoped composite key even on the otherwise tenantless DuckDB fixture.
        local $test->{tenantless} = 0;
        is $run->( $test->engine( 'choice', 'notes', change => sub {
            $_[0]{schemas}{vendor}{primary_key} = [qw(tenant_id id)];
        } ), update( { parent_type => 'vendor' }, $id->(10) ) ),
          $kind eq 'duckdb' ? 'write_capability_missing' : 'cardinality_mismatch',
          'the tenant beside the key of a table';
    };

    subtest "$kind: a boolean" => sub {
        my $flag = { postgresql => 'boolean', duckdb => 'boolean' }->{$kind} // 'integer';
        my $engine = $test->engine( 'choice', 'notes', change => sub { my ($contract) = @_;
            for my $relation ( $contract->{source}, @{ $contract->{schemas} }{qw(customer vendor)} ) {
                $relation->{columns}{flag} = { type => 'boolean' };
            }
            $contract->{source}{columns}{flag}{write} = ['update'];
            $_->{where} = [ [ 'eq', 'flag', [ 'this', 'flag' ] ] ] for values %{ $contract->{source}{associations} };
        } );
        my @tables = map { TestParentType::table($_) } qw(notes customers vendors);
        $test->fill;
        $dbh->do("ALTER TABLE $_ ADD COLUMN flag $flag") for @tables;
        $dbh->do("UPDATE $tables[1] SET flag = " . ( $flag eq 'boolean' ? 'true' : 1 ) );
        $dbh->do("UPDATE $tables[2] SET flag = " . ( $flag eq 'boolean' ? 'false' : 0 ) );
        is code_of( sub { $engine->execute_write( update( { flag => JSON::PP::true }, $E->eq( id => 10 ), expected_count => 1 ) ) } ), 'stored', 'true';
        is code_of( sub { $engine->execute_write( update( { flag => JSON::PP::false }, $E->eq( id => 10 ), expected_count => 1 ) ) } ), 'cardinality_mismatch', 'false';
        $test->{upsert} = undef;    # the next subtest makes its tables again
        $test->create(0);
    };

    subtest "$kind: children of one parent" => sub {
        my $unbounded;
        $unbounded = sub { my ($part) = @_;
            if ( ref($part) eq 'HASH' ) { delete $part->{max_items}; $unbounded->($_) for values %$part }
            elsif ( ref($part) eq 'ARRAY' ) { $unbounded->($_) for @$part } };
        my $graph = sub {
            my ( $domain, $children, %o ) = @_;
            my $engine = $test->engine( $domain, 'customers', change => sub { $unbounded->( $_[0] ); $o{change}->( $_[0] ) if $o{change} } );
            $test->fill;
            $o{before}->() if $o{before};
            my $before = $test->snapshot;
            my $root = Selecto::Write::Command->new( operation => 'update', relation => TestParentType::table('customers'),
                assignments => { name => 'changed' }, predicate => $E->eq( id => 1 ), expected_count => 1, metadata => { returning => ['id'] } );
            my $n = 0;
            my @nodes = map { my ( $op, $set, $id ) = @$_;
                { id => 'c' . ++$n, bindings => [ { field => 'parent_id', from => 'p', key => 'id' } ],
                  command => $op eq 'insert'
                  ? Selecto::Write::Command->new( operation => 'insert', relation => $NOTES, expected_count => 1,
                      assignments => { ( $test->tenantless ? ( tenant_id => 7 ) : () ), %$set } )
                  : update( $set, $E->eq( id => $id ), expected_count => 1 ) } } @$children;
            my $result;
            my $code = code_of( sub { $result = $engine->execute_graph( Selecto::Write::Graph->new( nodes => [ { id => 'p', command => $root }, @nodes ] ) ) } );
            is_deeply $test->snapshot, $before, '(nothing is stored)' if $code ne 'stored';
            return $code unless $result;
            return join ' ', 'stored', map { $result->nodes->{$_}->metadata->{strategy} // 'own' } sort grep { $_ ne 'p' } keys %{ $result->nodes };
        };
        my $major  = $kind eq 'postgresql' ? $dbh->{pg_server_version} / 10000 : 0;
        my $merged = sub { join ' ', 'stored', map { $major >= 17 ? 'merge' : 'own' } 1 .. $_[0] };
        my $new    = sub { my ( $id, $type, %set ) = @_; [ insert => { id => $id, parent_type => $type, %set } ] };
        my $second = sub { $dbh->do("UPDATE $NOTES SET parent_id = 1, parent_type = 'customer' WHERE id IN (10, 13)") };

        is $graph->( 'choice', [ map { $new->( $_, 'customer' ) } 100 .. 102 ] ), $merged->(3), 'new notes that fit are written together';
        for my $at ( 0 .. 2 ) {
            is $graph->( 'choice', [ map { $new->( 100 + $_, $_ == $at ? 'vendor' : 'customer' ) } 0 .. 2 ] ), 'cardinality_mismatch', "one that does not, at $at, refuses all";
        }
        is $graph->( 'choice', [ $new->( 100, 'customer' ), $new->( 101, undef ) ] ), 'cardinality_mismatch', 'as one without a type';
        is $graph->( 'choice', [ map { $new->( $_, 'customer' ) } 100, 101 ], change => sub { my ($contract) = @_;
            my ($note) = grep { $_->{source_table} eq $NOTES } values %{ $contract->{schemas} };
            my ($id) = grep { $contract->{schemas}{$_} == $note } keys %{ $contract->{schemas} };
            $note->{associations}{vendor}{to} = $id;
            $note->{associations}{vendor}{where}[0][1] = 'body' } ), $merged->(2), 'only the associations to the table of the parent count';
        SKIP: {
            skip 'takes no update of a child here', 4 if $kind eq 'duckdb';
            like $graph->( 'choice', [ [ update => { parent_type => 'customer' }, 10 ], [ update => { body => 'x' }, 13 ], $new->( 100, 'customer' ) ], before => $second ), qr/\Astored/, 'updates and a new note';
            is $graph->( 'choice', [ [ update => { parent_type => 'vendor' }, 10 ], [ update => { body => 'x' }, 13 ], $new->( 100, 'customer' ) ], before => $second ), 'cardinality_mismatch', 'where one update does not fit';
            is $graph->( 'two_conditions', [ [ update => { weight => 9 }, 10 ], [ update => { parent_type => 'customer' }, 13 ] ], before => $second ), $merged->(2), 'updates of different conditions';
            is $graph->( 'two_conditions', [ [ update => { weight => 11 }, 10 ], [ update => { parent_type => 'customer' }, 13 ] ], before => $second ), 'cardinality_mismatch', 'and one of them does not fit';
        }
    };

    subtest "$kind: statements" => sub {
        my $sql = sub { my ( $domain, $set, %o ) = @_;
            return $test->engine( $domain, 'notes', %o )->preview_write( update( $set, $E->eq( id => 10 ), expected_count => 1 ) )->{sql} };
        like $sql->( 'choice', { parent_type => 'vendor' } ), qr/EXISTS/, 'a preview shows the check';
        for my $case ( [ 'choice', { body => 'x' } ], [ 'single', { parent_type => 'x' } ], [ 'lookups', { parent_type => 'x' } ] ) {
            unlike $sql->(@$case), qr/EXISTS|customers|vendors/, "none for $case->[0], " . join ',', keys %{ $case->[1] };
        }
        unlike $sql->( 'choice', { parent_type => 'x' }, change => sub {
            for my $association ( values %{ $_[0]{source}{associations} } ) {
                $association->{where} = [ [ 'eq', 'kind', 'customer' ] ];
            } } ), qr/EXISTS/, 'nor for associations that only have a constant where';
    };
    $test->drop;
}

subtest 'a parent in the written table' => sub {
    {
        package TestParentType::Server;
        our @ISA = ('Selecto::PostgreSQL');
        sub new { return bless { pg_server_major => 18, dbh => undef }, shift }
    }
    require Selecto::PostgreSQL;
    require Selecto::PostgreSQL::Merge;
    my $row = sub {
        my ( $id, $relation ) = @_;
        return { id => $id, field_types => { id => 'integer', parent_id => 'integer' },
            command => Selecto::Write::Command->new( operation => 'insert', relation => $NOTES, expected_count => 1,
                assignments => { id => $id, parent_id => 1 }, foreign_key_guards => [ { field => 'parent_id',
                    parents => [ { relation => $relation, key => 'id', tenants => [], conditions => [] } ] } ] ) };
    };
    my $facts = { plain => 1, stamp => 's', columns => { id => 1, parent_id => 1 }, blank => {}, unique => [], nulls => [], own => [] };
    no warnings 'redefine';
    local *Selecto::PostgreSQL::Merge::_table_facts = sub { return $facts };
    my $run = sub { Selecto::PostgreSQL::Merge->compile_run( TestParentType::Server->new, [ $row->( 1, $_[0] ), $row->( 2, $_[0] ) ] ) };
    like $run->('others')->{sql}, qr/'insert' AND \(source\.\S+ IS NULL OR EXISTS/, 'the check is part of the MERGE';
    is $run->($NOTES), undef, 'not where a parent may be a row of the same run';
};

subtest 'an adapter that does not know the check' => sub {
    {
        package TestParentType::Other;
        our @ISA = ('Selecto::Adapter');
        sub new { return bless {}, shift }
        sub name { return 'other' }
        sub dialect { return 'other' }
        sub write_capabilities { return { insert => 1, update => 1 } }
        sub preview_write { return { sql => 'UPDATE' } }
        no strict 'refs';
        *$_ = sub { die "not used\n" } for qw(compile execute_query execute_write execute_batch);
    }
    require Selecto::Adapter;
    my $test   = TestParentType->new( $backends[0] );
    my $engine = Selecto::Engine->new( domain => Selecto::Domain->parse( $test->contract( 'choice', 'notes' ) ),
        adapter => TestParentType::Other->new, scope => { tenant => 7 } );
    my $code = sub { my ($set) = @_; code_of( sub { $engine->preview_write( update( $set, $E->eq( id => 10 ), expected_count => 1 ) ) } ) };
    is $code->( { parent_type => 'vendor' } ), 'write_capability_missing', 'refuses the write';
    isnt $code->( { body => 'x' } ), 'write_capability_missing', 'and no other';
    $test->drop;
};

done_testing;
