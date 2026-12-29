package NestedRulesFuzz;

# Random write graphs checked against the rows they store. Each trial builds
# a chain of 1 to 4 domains over two tables (rows of one graph often share a
# table), random rules at each level (on the row's own fields, comparing two
# fields, conditions, and rules over the child collection), random edge
# flags (unique_by), random operations and values that NUMERIC(10,2) rounds.
# When the graph is accepted, an oracle written here (not Selecto code)
# re-reads the rows and evaluates every applicable rule on the STORED values:
#   own      a rule on a row's own fields is broken by the stored row
#   coll     a rule of a parent over its collection is broken by stored rows
#   flag     the edge's unique_by or max_items is broken by stored rows
#   untyped  the write died with something other than Selecto::Error
# Seeded, so a run is repeatable. Synthetic data only. Used by
# t/api_nested_fuzz_live.t.

use 5.034;
use strict;
use warnings;
use Test::More;
use DBI          ();
use JSON::PP     ();
use Math::BigRat ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::Write      ();

my $T = JSON::PP::true;
my $JSON = JSON::PP->new->canonical->allow_nonref;
my @TABLES = qw(f4_a f4_b);
my %COLS = ( id => 'integer', parent_id => 'integer', title => 'string', amount => 'decimal', cap => 'decimal', n => 'integer', d => 'date', due => 'utc_datetime', ratio => 'float' );
my %VAL;

# Its own generator (a 32-bit xorshift), so a seed names the same trials
# whatever else in the process calls rand (savepoint names do).
my $STATE = 1;
sub _rand { $STATE ^= ( $STATE << 13 ) & 0xFFFFFFFF; $STATE ^= $STATE >> 17; $STATE ^= ( $STATE << 5 ) & 0xFFFFFFFF; return $STATE / 4294967296 }
sub pick { $_[ int( _rand() * @_ ) ] }
sub chance { _rand() < $_[0] }

sub _relation {
    my ( $table, %columns ) = @_;
    return {
        source_table => $table,
        rows => 'shared',
        primary_key => 'id',
        field_order => [ sort keys %columns ],
        columns => {
            map { ( $_ => { type => $columns{$_} } ) } keys %columns,
        },
    };
}

sub _domain_doc {
    my ( $name, $source, $writes ) = @_;
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name => $name,
        source => $source,
        writes => $writes,
    };
}

my $R = sub { defined $_[0] ? Math::BigRat->new( $_[0] ) : undef };
sub own_rules { (
    [ 'amount_lt_10', ['amount'], { op => 'number.lt', bound => '10' }, undef, sub { my $v = $R->( $_[0]{amount} ); !defined $v || $v < 10 } ],
    [ 'cap_lt_10', ['cap'], { op => 'number.lt', bound => '10' }, undef, sub { my $v = $R->( $_[0]{cap} ); !defined $v || $v < 10 } ],
    [ 'amount_lte_cap', ['amount'], { op => 'value.compare_path', comparison => 'lte', path => ['cap'] }, undef, sub { my ( $a, $c ) = map { $R->( $_[0]{$_} ) } qw(amount cap); !defined $a || !defined $c || $a <= $c } ],
    [ 'n_gt_1_if_amount_gte_10', ['n'], { op => 'number.gt', bound => '1' }, { op => 'path.test', path => ['amount'], test => { op => 'number.gte', bound => '10' } }, sub { my ( $a, $n ) = map { $R->( $_[0]{$_} ) } qw(amount n); !defined $a || $a < 10 || !defined $n || $n > 1 } ],
) }
sub coll_rules { (
    [ 'sum_amount_max', ['kids'], { op => 'collection.sum', path => ['amount'], max => '9.998' }, undef, sub { my $s = Math::BigRat->new(0); $s += $R->( $_->{amount} // 0 ) for @{ $_[1] }; $s <= Math::BigRat->new('9.998') } ],
    [ 'unique_amount', ['kids'], { op => 'collection.unique_by', paths => [ ['amount'] ] }, undef, sub { my %s; !grep { defined $_->{amount} && $s{ $R->( $_->{amount} )->bstr }++ } @{ $_[1] } } ],
    [ 'unique_n', ['kids'], { op => 'collection.unique_by', paths => [ ['n'] ] }, undef, sub { my %s; !grep { defined $_->{n} && $s{ $_->{n} }++ } @{ $_[1] } } ],
    [ 'unique_d', ['kids'], { op => 'collection.unique_by', paths => [ ['d'] ] }, undef, sub { my %s; !grep { defined $_->{d} && $s{ $_->{d} }++ } @{ $_[1] } } ],
    [ 'title_if_sum', ['title'], { op => 'path.test', path => ['kids'], test => { op => 'collection.sum', path => ['amount'], max => '9.998' } }, undef, sub { my $s = Math::BigRat->new(0); $s += $R->( $_->{amount} // 0 ) for @{ $_[1] }; $s <= Math::BigRat->new('9.998') } ],
) }
sub _level_relation {
    my ( $L, $l, $has_child ) = @_;
    my %writable = map { ( $_ => 1 ) } qw(title amount cap n d due ratio);
    my %columns;
    for my $col ( sort keys %COLS ) {
        my %c = ( type => $COLS{$col} );
        $c{write} = [ 'insert', 'update' ] if $writable{$col};
        $columns{$col} = \%c;
    }
    my $rel = {
        source_table => $L->{table},
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %COLS ],
        columns      => \%columns,
    };
    if ($has_child) {
        $rel->{associations} = {
            kids => {
                to          => 'l' . ( $l + 1 ),
                on          => { id => 'parent_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => $T,
                write       => [qw(insert update delete)],
                max_items   => 4,
                %{ $L->{flags} },
            },
        };
    }
    if ( @{ $L->{rules} } || $L->{empty_rules} ) {
        my $r = $rel->{rules} = { schema => 'selecto.data_rules.v1', normalizers => {}, definitions => {}, bindings => {} };
        for my $x ( @{ $L->{rules} } ) {
            my ( $name, $path, $test, $cond ) = @{ $x->{t} };
            my $is_coll = ( $path->[0] // '' ) eq 'kids'
              || ( ref($test) eq 'HASH' && ( $test->{op} // '' ) eq 'path.test' && ( $test->{path}[0] // '' ) eq 'kids' );
            my $ops = $x->{ops} // ( $is_coll ? [qw(insert update)] : undef );
            $r->{definitions}{$name} = { version => 1, test => $test };
            $r->{bindings}{$name} = {
                subject => { scope => $x->{stage}, path => $path },
                rule    => { id => $name, version => 1 },
                ( $cond ? ( condition => $cond ) : () ),
                ( $ops ? ( operations => $ops ) : () ),
            };
        }
    }
    return $rel;
}

sub build {
    my ($levels) = @_;
    my %schemas;
    for my $l ( 1 .. $#$levels ) {
        $schemas{"l$l"} = _level_relation( $levels->[$l], $l, $l < $#$levels );
    }
    return {
        schema_version => 3,
        domain_version => '1.0.0',
        name           => 'L0',
        source         => _level_relation( $levels->[0], 0, @$levels > 1 ),
        ( keys %schemas ? ( schemas => \%schemas ) : () ),
        writes => { insert => { returning => ['id'] }, update => { returning => ['id'] }, delete => { returning => ['id'] } },
    };
}
sub run {
    my ( $class, %args ) = @_;
    my ( $kind, $dbh, $adapter, $trials, $seed ) = @args{qw(kind dbh adapter trials seed)};
    my %only = map { ( $_ => 1 ) } @{ $args{only} // [] };    # run just these trials
    $STATE = ( $seed * 2654435761 ) % 4294967296 || 1;
    my $pg = $kind eq 'postgresql';
    my $id = $pg ? 'SERIAL PRIMARY KEY' : 'INTEGER PRIMARY KEY AUTOINCREMENT';
    my $temp = $pg ? 'TEMP ' : '';
    $dbh->do("DROP TABLE IF EXISTS $_") for @TABLES;
    $dbh->do("CREATE ${temp}TABLE $_ (id $id, parent_id INTEGER, title TEXT, amount NUMERIC(10,2), cap NUMERIC(10,1), n INTEGER, d DATE, due " . ( $pg ? 'TIMESTAMPTZ' : 'TEXT' ) . ', ratio ' . ( $pg ? 'DOUBLE PRECISION' : 'REAL' ) . ')' ) for @TABLES;
    # Separate id ranges: the oracle finds children by parent_id, so two
    # parents in different tables must never share an id.
    if ($pg) { $dbh->do(q{SELECT setval(pg_get_serial_sequence('f4_b', 'id'), 1000000)}); $dbh->do(q{SELECT setval(pg_get_serial_sequence('f4_a', 'id'), 10000)}) }
    else { $dbh->do(q{INSERT INTO sqlite_sequence (name, seq) VALUES ('f4_a', 10000), ('f4_b', 1000000)}) }
    %VAL = ( amount => [qw(9.996 9.99 9.994 1.001 1.002 1 1.004 0.004 10 12.5 5.005)], cap => [qw(9.96 9.94 1.04 1.06 1 10 0.04 5)], n => [ 1, 1, 2, 2, 3, 7, 7, '7', 5, 4, 0, 1, 2, ( _rand() < 0.3 ? ' 7 ' : 6 ) ], d => [qw(2026-01-02 20260102 2026-01-03)], due => ['2026-01-02T03:04:05Z'], ratio => [ 1.5, '2' ], title => [qw(x y)] );
    my ( %tally, %viol, %shown ); my $accepted = 0; my $loadfail = 0; my $ran = 0;
    for my $trial ( 1 .. $trials ) {
        $dbh->do("DELETE FROM $_") for @TABLES;
        my $depth = pick( 1, 2, 2, 2, 3, 3, 4 ); my $single = chance(0.6) ? pick(@TABLES) : undef;
        my @levels = map { my $l = $_; my @rules;
            for my $t ( own_rules(), ( $l < $depth - 1 ? coll_rules() : () ) ) { next unless chance(0.14); push @rules, { t => $t, stage => ( chance(0.8) ? 'candidate' : 'transaction' ), ops => pick( undef, undef, ['insert'], ['update'], [ 'insert', 'update' ] ) } }
            +{ table => $single // pick(@TABLES), rules => \@rules, flags => ( chance(0.2) ? { unique_by => [ [ pick(qw(amount n d)) ] ] } : {} ) } } 0 .. $depth - 1;
        my $engine = eval { Selecto::Engine->new( domain => Selecto::Domain->parse( build( \@levels, 0 ) ), adapter => $adapter ) }; if ( !$engine ) { $loadfail++; $tally{ 'domain refused: ' . ( blessed($@) ? $@->code . ' ' . $@->message : 'DIED' ) }++; next }
        my %base = ( title => 'r', amount => '1', cap => '2', n => 5, d => '2026-01-01' );
        my $values = sub { my ($full) = @_; my %a = ( ( $full ? %base : () ), map { ( $_ => pick( @{ $VAL{$_} } ) ) } grep { chance( $full ? 0.35 : 0.45 ) } qw(amount cap n d) ); $a{due} = $VAL{due}[0] if chance(0.03); $a{ratio} = pick( @{ $VAL{ratio} } ) if chance(0.02); $a{title} //= 'u'; delete $a{ pick(qw(amount cap n d)) } if $full && chance(0.15); \%a };
        my ( @nodes, @done, $u ); my $update_root = chance(0.35);
        my $ins = sub { my ( $l, $from, $nid ) = @_; +{ id => $nid, command => Selecto::Write::Command->new( operation => 'insert', relation => $levels[$l]{table}, assignments => $values->(1), metadata => { returning => ['id'] } ), ( defined $from ? ( bindings => [ { field => 'parent_id', from => $from, key => 'id' } ] ) : () ) } };
        my $upd = sub { my ( $l, $from, $nid, $row, $op ) = @_; +{ id => $nid, command => Selecto::Write::Command->new( operation => $op // 'update', relation => $levels[$l]{table}, assignments => ( ( $op // '' ) eq 'delete' ? {} : $values->(0) ), predicate => Selecto::Expression->eq( 'id', $row ), expected_count => 1, metadata => { returning => ['id'] } ), ( defined $from ? ( bindings => [ { field => 'parent_id', from => $from, key => 'id' } ] ) : () ) } };
        if ($update_root) { $dbh->do("INSERT INTO $levels[0]{table} (id, title, amount, cap, n, d) VALUES (900, 'seed', 1, 2, 5, '2026-01-01')"); $dbh->do("INSERT INTO $levels[1]{table} (id, parent_id, title, amount, cap, n, d) VALUES (901, 900, 'seedkid', 3, 4, 6, '2026-01-05')") if $depth > 1;
            push @nodes, $upd->( 0, undef, 'n0', 900 ); push @done, [ 0, 'n0', 'update' ] } else { push @nodes, $ins->( 0, undef, 'n0' ); push @done, [ 0, 'n0', 'insert' ] }
        my @parents = ('n0');
        for my $l ( 1 .. $depth - 1 ) { my @next; for my $p (@parents) { for my $k ( 1 .. pick( 1, 1, 2, 2, 3 ) ) { my $nid = "n$l" . 'x' . ++$u; push @nodes, $ins->( $l, $p, $nid ); push @done, [ $l, $nid, 'insert' ]; push @next, $nid } }
            if ( $l == 1 && $update_root && chance(0.5) ) { my $op = pick(qw(update update delete)); push @nodes, $upd->( 1, 'n0', 'nseed', 901, $op ); push @done, [ 1, 'nseed', $op ] if $op eq 'update' }
            @parents = @next }
        next if %only && !$only{$trial};
        $ran++;
        my %sent = map { ( $_->{id} => $_->{command}->operation . ' ' . $_->{command}->relation . ' ' . $JSON->encode( $_->{command}->assignments ) ) } @nodes;
        my $res; my $ok = eval { $res = $engine->execute_graph( Selecto::Write::Graph->new( nodes => \@nodes ) ); 1 }; my $e = $@;
        if ( !$ok ) { my $c = blessed($e) && $e->isa('Selecto::Error') ? $e->code : 'DIED'; $tally{ $c =~ /pending/ ? "$c " . $e->message : $c }++; if ( $c eq 'DIED' ) { $viol{untyped}++; diag "untyped trial $trial: " . substr( "$e" =~ s/\s+/ /gr, 0, 200 ) if $shown{untyped}++ < 3 } next }
        $accepted++; my $results = $res->nodes;
        my %rowid; for my $x (@done) { my $r = $results->{ $x->[1] }; $rowid{ $x->[1] } = $r->values->{id} }
        my $sel = 'id, parent_id, title, CAST(amount AS TEXT) AS amount, CAST(cap AS TEXT) AS cap, n, CAST(d AS TEXT) AS d';
        my $report = sub { my ( $class, $what ) = @_; $viol{$class}++; return if $shown{$class}++ >= 3; diag "$class trial $trial: $what"; diag "     $_ (id " . ( $rowid{$_} // '-' ) . "): $sent{$_}" for map { $_->{id} } @nodes; for my $l ( 0 .. $#levels ) { diag "     level $l table $levels[$l]{table} flags " . $JSON->encode( $levels[$l]{flags} ) . ' rules ' . join( ', ', map { "$_->{t}[0]/$_->{stage}/" . join( '+', @{ $_->{ops} // ['all'] } ) } @{ $levels[$l]{rules} } ) } };
        for my $x (@done) { my ( $l, $nid, $op ) = @$x; my $L = $levels[$l]; my $row = $dbh->selectrow_hashref( "SELECT $sel FROM $L->{table} WHERE id=?", undef, $rowid{$nid} ) or next;
            my $kids = $l < $#levels ? $dbh->selectall_arrayref( "SELECT $sel FROM $levels[$l+1]{table} WHERE parent_id=?", { Slice => {} }, $rowid{$nid} ) : [];
            for my $r ( @{ $L->{rules} } ) { next if $r->{ops} && !grep { $_ eq $op } @{ $r->{ops} }; my $coll = $r->{t}[0] =~ /sum|unique/; next if $r->{t}[4]->( $row, $kids ); $report->( $coll ? ( $levels[ $l + 1 ]{rules}[0] ? 'coll (child domain has rules)' : 'coll (child domain has no rules)' ) : 'own', "$r->{t}[0] on $nid broken by stored " . $JSON->encode( [ $row, @$kids ] ) ) }
            if ( my $g = $L->{flags}{unique_by} ) { my %s; $report->( $levels[ $l + 1 ]{rules}[0] ? 'flag (child domain has rules)' : 'flag (child domain has no rules)', "unique_by $g->[0][0] under $nid broken by stored " . $JSON->encode($kids) ) if grep { defined $_->{ $g->[0][0] } && $s{ $_->{ $g->[0][0] } }++ } @$kids }
            $report->( 'flag max_items', $nid ) if @$kids > 4; }
    }
    $trials = $ran if %only;
    note "$trials trials on $kind seed $seed: accepted $accepted, domains refused $loadfail, refusals " . $JSON->encode( \%tally );
    if (%only) { is( $ran, scalar keys %only, "$kind seed $seed: the chosen trials ran" ) }
    else { ok( $accepted > $trials / 4, "$kind seed $seed: enough graphs are accepted to test ($accepted)" ) }
    is_deeply( \%viol, {}, "$kind seed $seed: no stored row breaks a rule, no untyped death" );
}

1;
