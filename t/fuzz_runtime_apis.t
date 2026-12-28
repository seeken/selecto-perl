use 5.034;
use strict;
use warnings;
use utf8;

use Test::More;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Tie::Array ();
use Tie::Hash ();
use Tie::Scalar ();
use lib 't/lib';
use TestSelecto;
use Selecto;
use Selecto::DataRules ();
use Selecto::Domain ();
use Selecto::Expression ();
use Selecto::Limits ();
use Selecto::PostgreSQL ();
use Selecto::Query ();
use Selecto::SQLite ();
use Selecto::XS ();
use Selecto::API::ResponsePolicy ();
use Selecto::API::ResultFormatter ();
use Selecto::Analytics::Pipeline ();
use Selecto::OperationBudget ();

my $SEED  = $ENV{SELECTO_FUZZ_SEED}  // 20261218;
my $ITERS = $ENV{SELECTO_FUZZ_ITERS} // 300;

# Deterministic LCG PRNG (no external deps)
my $rng_state = $SEED & 0x7fffffff;
sub rng_u32 {
    $rng_state = ( ( $rng_state * 1103515245 ) + 12345 ) & 0x7fffffff;
    return $rng_state;
}
sub rng_int {
    my ($n) = @_;
    return $n <= 1 ? 0 : ( rng_u32() % $n );
}
sub pick {
    my ($arr) = @_;
    return $arr->[ rng_int( scalar @$arr ) ];
}

my $UV_MAX = ~0;
my $IV_MIN = -( ~0 >> 1 ) - 1;
my $IV_MAX = ( ~0 >> 1 );

# Hostile scalar & reference corpus
sub make_tied_array {
    tie my @a, 'Tie::StdArray';
    @a = ( 1, 2, 3 );
    return \@a;
}

sub make_tied_hash {
    tie my %h, 'Tie::StdHash';
    %h = ( a => 1, b => 'x' );
    return \%h;
}

sub make_tied_scalar {
    tie my $s, 'Tie::StdScalar';
    $s = '42';
    return \$s;
}

sub make_cycle_hash {
    my %h = ( k => 1 );
    $h{self} = \%h;
    return \%h;
}

sub make_cycle_array {
    my @a = (1);
    push @a, \@a;
    return \@a;
}

sub make_deep_array {
    my ($depth) = @_;
    my $cur = ['leaf'];
    for ( 1 .. $depth ) {
        $cur = [$cur];
    }
    return $cur;
}

sub make_deep_hash {
    my ($depth) = @_;
    my $cur = { leaf => 'v' };
    for ( 1 .. $depth ) {
        $cur = { n => $cur };
    }
    return $cur;
}

{
    package SelectoFuzz::HostileObj;
    use overload
      '""'   => sub { die "stringify_boom" },
      '0+'   => sub { die "numify_boom" },
      'bool' => sub { die "bool_boom" },
      fallback => 1;
    sub new { return bless { bad => 1 }, shift; }
}

my @FAKE_BOOLS = (
    bless( {}, 'JSON::PP::Boolean' ),
    bless( [], 'JSON::PP::Boolean' ),
    bless( do { my $x = 2; \$x }, 'JSON::PP::Boolean' ),
    bless( do { my $x = "notbool"; \$x }, 'JSON::PP::Boolean' ),
    bless( make_tied_scalar(), 'JSON::PP::Boolean' ),
);

my @HOSTILE_STRINGS = (
    '',
    "\0",
    "abc\0def",
    "\0\0\0\0",
    "=",
    "=cmd|' /C calc'!A0",
    "\t+1+1",
    "\r\n-2+3",
    "\x{a0}\x{200b}=HYPERLINK()",
    "'; DROP TABLE people; --",
    '" OR 1=1 --',
    "1; SELECT pg_sleep(10);--",
    "a" x 5000,
    "9" x 80,
    "-0",
    "00",
    "1e309",
    "NaN",
    "Inf",
    "-Inf",
    "caf\xe9",
    "東京\x{1f600}",
    "foo.bar.baz",
    "__proto__",
    "constructor",
    "prototype",
    '{"a":1',
    '[' x 200 . '1' . ']' x 200,
    '{' x 200 . '"a":1' . '}' x 200,
);

sub make_hostile_value {
    my ($max_depth) = @_;
    $max_depth //= 3;
    my $kind = rng_int( $max_depth > 0 ? 18 : 11 );
    return undef                              if $kind == 0;
    return 0                                  if $kind == 1;
    return -1                                 if $kind == 2;
    return $IV_MAX                            if $kind == 3;
    return $IV_MIN                            if $kind == 4;
    return $UV_MAX                            if $kind == 5;
    return 1.5                                if $kind == 6;
    return 9**9**9                            if $kind == 7;    # Inf
    return sin( 9**9**9 )                     if $kind == 8;    # NaN
    return pick( \@HOSTILE_STRINGS )          if $kind == 9;
    return pick( \@FAKE_BOOLS )               if $kind == 10;
    return SelectoFuzz::HostileObj->new       if $kind == 11;
    return sub { 1 }                          if $kind == 12;
    return qr/abc/                            if $kind == 13;
    return make_tied_array()                  if $kind == 14;
    return make_tied_hash()                   if $kind == 15;
    if ( $kind == 16 ) {
        my $n = rng_int(5);
        return [ map { make_hostile_value( $max_depth - 1 ) } 1 .. $n ];
    }
    my $n = rng_int(5);
    my %h;
    for ( 1 .. $n ) {
        $h{ pick( \@HOSTILE_STRINGS ) } = make_hostile_value( $max_depth - 1 );
    }
    return \%h;
}

my $total_execs = 0;

# =========================================================================
# 1. Selecto::XS C boundary fuzzing (all 12 XS entrypoints)
# =========================================================================
subtest 'XS C boundary targeted regressions & mutation fuzz' => sub {
    if ( !Selecto::XS->available ) {
        plan skip_all => 'Selecto::XS not loaded';
    }

    # --- 1a. Targeted regressions for every C bug found in Selecto.xs & xs_data_rules.h ---

    # Tied arrays passed to analytics_series / analytics_column (previously NULL AvARRAY deref!)
    my $tied_a = make_tied_array();
    is( Selecto::XS::analytics_series( $tied_a, [ [ 1, 0 ] ] ), undef, 'analytics_series rejects tied values array' );
    is( Selecto::XS::analytics_series( [ 1, 2, 3 ], $tied_a ), undef, 'analytics_series rejects tied ops array' );
    is( Selecto::XS::analytics_column( [$tied_a], 0, [ [ 1, 0 ] ] ), undef, 'analytics_column rejects tied row array' );
    is( Selecto::XS::analytics_column( $tied_a, 0, [ [ 1, 0 ] ] ), undef, 'analytics_column rejects tied rows array' );

    # Non-finite / overflow params to OP_MOVING_AVERAGE (6) and OP_EXPONENTIAL_MOVING_AVERAGE (7)
    my $inf = 9**9**9;
    my $nan = sin($inf);
    for my $bad_param ( $nan, $inf, -$inf, -5, 0, 1, 1e30, 1e308 ) {
        is( Selecto::XS::analytics_series( [ 1, 2, 3 ], [ [ 6, $bad_param ] ] ), undef,
            "moving_average rejects hostile param ($bad_param)" );
    }
    for my $bad_alpha ( $nan, $inf, -$inf ) {
        is( Selecto::XS::analytics_series( [ 1, 2, 3 ], [ [ 7, $bad_alpha ] ] ), undef,
            "EMA rejects non-finite alpha ($bad_alpha)" );
    }
    is( Selecto::XS::analytics_series( [ 1, 2, 3 ], [ [ SelectoFuzz::HostileObj->new, 0 ] ] ), undef,
        'analytics_series rejects blessed op code without invoking overload' );
    is( Selecto::XS::analytics_series( [ 1, 2, 3 ], [ [ 6, SelectoFuzz::HostileObj->new ] ] ), undef,
        'analytics_series rejects blessed op param without invoking overload' );

    # Tied containers & hostile separators & UV_MAX limits in encode_delimited_fast / encode_delimited_rows
    is( Selecto::XS::encode_delimited_fast( make_tied_hash(), ',', 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects tied root hash' );
    is( Selecto::XS::encode_delimited_fast( { columns => make_tied_array(), rows => [] }, ',', 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects tied columns array' );
    is( Selecto::XS::encode_delimited_fast( { columns => ['a'], rows => make_tied_array() }, ',', 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects tied rows array' );
    is( Selecto::XS::encode_delimited_fast( { columns => ['a'], rows => [ [ make_tied_array() ] ] }, ',', 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects tied nested cell array (serialize_json_node)' );
    is( Selecto::XS::encode_delimited_fast( { columns => ['a'], rows => [ [ make_tied_hash() ] ] }, ',', 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects tied nested cell hash (serialize_json_node)' );
    is( Selecto::XS::encode_delimited_fast( { columns => ['a'], rows => [ [1] ] }, undef, 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects undef separator' );
    is( Selecto::XS::encode_delimited_fast( { columns => ['a'], rows => [ [1] ] }, SelectoFuzz::HostileObj->new, 1000, 32, 10000 ), undef,
        'encode_delimited_fast rejects blessed separator' );
    ok( defined Selecto::XS::encode_delimited_fast( { columns => ['a'], rows => [ [1] ] }, ',', $UV_MAX, 32, $UV_MAX ),
        'encode_delimited_fast handles UV_MAX budgets without integer wrap or OOM' );
    ok( defined Selecto::XS::encode_delimited_rows( [ [1] ], 0, 1, ',', $UV_MAX, $UV_MAX, 32, $UV_MAX, $UV_MAX ),
        'encode_delimited_rows handles UV_MAX target_bytes/budgets without wrap or OOM' );
    is( Selecto::XS::encode_delimited_rows( [ [] ], 0, $UV_MAX, ',', 1024, $UV_MAX, 32, $UV_MAX, $UV_MAX ), undef,
        'encode_delimited_rows rejects UV_MAX ncols without wraparound' );

    # admit_scalar_rows: col_count = UV_MAX overflow & aliased duplicate rows!
    is( Selecto::XS::admit_scalar_rows( [ [] ], $UV_MAX, 10, $UV_MAX, 100, $UV_MAX, 10, $UV_MAX ), undef,
        'admit_scalar_rows rejects UV_MAX col_count without wraparound hang' );
    my $shared_row = [ 'v1', 0 ];
    my $aliased_rows = [ $shared_row, $shared_row ];
    is( Selecto::XS::admit_scalar_rows( $aliased_rows, 1, 10, 100, 100, 100, 10, 10000 ), undef,
        'admit_scalar_rows rejects aliased duplicate row refs' );
    is( scalar @$shared_row, 2, 'aliased row was not mutated/double-popped on rejection' );
    is( Selecto::XS::admit_scalar_rows( [ [ 'v1', SelectoFuzz::HostileObj->new ] ], 1, 10, 100, 100, 100, 10, 10000 ), undef,
        'admit_scalar_rows rejects blessed overflow flag without invoking overload' );

    # normalize_remote_rows: aliased rows, fake JSON::PP::Boolean, hostile col descriptors
    my $norm_row = [ '1' ];
    is( Selecto::XS::normalize_remote_rows( [ $norm_row, $norm_row ], [ { type => 'integer', nullable => 0 } ], JSON::PP::true, JSON::PP::false ), undef,
        'normalize_remote_rows rejects aliased duplicate row refs' );
    for my $fb (@FAKE_BOOLS) {
        is( Selecto::XS::normalize_remote_rows( [ [$fb] ], [ { type => 'boolean', nullable => 0 } ], JSON::PP::true, JSON::PP::false ), undef,
            'normalize_remote_rows rejects malformed JSON::PP::Boolean' );
    }

    # validate_canonical_value & check_json_within & check_tree_fast on fake bools & tied containers
    for my $fb (@FAKE_BOOLS) {
        is( Selecto::XS::validate_canonical_value($fb), 0, 'validate_canonical_value falls back on fake JSON::PP::Boolean' );
        is( Selecto::XS::check_json_within( { b => $fb }, 100, 16, 1000 ), undef, 'check_json_within rejects fake JSON::PP::Boolean' );
    }
    is( Selecto::XS::validate_canonical_value( make_tied_hash() ), 0, 'validate_canonical_value falls back on tied hash' );
    is( Selecto::XS::validate_canonical_value( make_tied_array() ), 0, 'validate_canonical_value falls back on tied array' );
    is( Selecto::XS::check_tree_fast( { a => 1 }, 100, 16, 1000, 100, make_tied_hash() ), undef,
        'check_tree_fast rejects tied allowed_classes hash' );

    # compile_data_rules: cyclic AST & deep AST & deep regex parens (previously SIGSEGV stack overflow!)
    {
        my $cyc_node = { op => 'not' };
        $cyc_node->{rule} = $cyc_node;
        my $pack = {
            sorted_binding_ids => ['b1'],
            bindings => {
                b1 => {
                    subject     => { scope => 'candidate', path => ['x'] },
                    subject_key => 'candidate:x',
                    rule        => { id => 'r1', version => 1 },
                },
            },
            definitions => { r1 => { test => $cyc_node } },
            normalizers => {},
        };
        is( Selecto::XS::compile_data_rules($pack), 0, 'compile_data_rules rejects cyclic AST without stack overflow' );

        my $deep_node = { op => 'presence.required' };
        for ( 1 .. 200 ) {
            $deep_node = { op => 'not', rule => $deep_node };
        }
        $pack->{definitions}{r1}{test} = $deep_node;
        is( Selecto::XS::compile_data_rules($pack), 0, 'compile_data_rules rejects 200-deep AST without stack overflow' );

        my $deep_regex = ( '(' x 200 ) . 'a' . ( ')' x 200 );
        $pack->{definitions}{r1}{test} = { op => 'text.pattern', pattern => $deep_regex, match => 'full' };
        is( Selecto::XS::compile_data_rules($pack), 1, 'compile_data_rules safely falls back on 200-deep regex parens' );
        my $ev = Selecto::XS::eval_data_rules( $pack, 'candidate', 'insert', undef, undef, { x => 'a' }, 0, 1000, 32, 65536, 34, 100000 );
        is( $ev, undef, 'eval_data_rules falls back to Perl for DR_OP_FALLBACK deep regex' );

        # Non-ASCII char class in regex
        $pack->{definitions}{r1}{test} = { op => 'text.pattern', pattern => "[\x80-\xff]", match => 'full' };
        is( Selecto::XS::compile_data_rules($pack), 1, 'compile_data_rules handles non-ASCII regex class cleanly' );
        my $ev2 = Selecto::XS::eval_data_rules( $pack, 'candidate', 'insert', undef, undef, { x => "\xe9" }, 0, 1000, 32, 65536, 34, 100000 );
        is( $ev2, undef, 'eval_data_rules falls back on non-ASCII char class' );
    }

    # eval_data_rules: >64 bindings + max_digits = UV_MAX + copy_plain_fast edge cases (previously double-free risk!)
    {
        my @ids;
        my %bindings;
        my %defs = ( r1 => { test => { op => 'number.gt', bound => '0' } } );
        for my $i ( 1 .. 80 ) {
            my $id = "b$i";
            push @ids, $id;
            $bindings{$id} = {
                subject     => { scope => 'candidate', path => ["f$i"] },
                subject_key => "candidate:f$i",
                rule        => { id => 'r1', version => 1 },
            };
        }
        my $big_pack = {
            sorted_binding_ids => \@ids,
            bindings           => \%bindings,
            definitions        => \%defs,
            normalizers        => {},
        };
        is( Selecto::XS::compile_data_rules($big_pack), 1, 'compile_data_rules compiles 80-binding pack' );
        my %subj = map { ( "f$_" => $_ ) } 1 .. 80;
        my $res = Selecto::XS::eval_data_rules(
            $big_pack, 'candidate', 'insert', undef, undef, \%subj, 0,
            $UV_MAX, 32, $UV_MAX, $UV_MAX, $UV_MAX
        );
        is( ref($res), 'HASH', 'eval_data_rules succeeds with 80 bindings and UV_MAX limits' );
        is( $res->{disposition}, 'passed', '80-binding pack passes with UV_MAX max_digits' );
    }

    # --- 1b. Randomized mutation fuzzing across all 12 XS functions ---
    for my $i ( 1 .. $ITERS ) {
        my $v1 = make_hostile_value(3);
        my $v2 = make_hostile_value(3);
        my $v3 = make_hostile_value(2);
        my $lim_n = pick( [ 0, 1, 5, 64, 1000, $UV_MAX ] );
        my $lim_d = pick( [ 0, 1, 3, 16, 64, 200, $UV_MAX ] );
        my $lim_b = pick( [ 0, 1, 16, 1024, $UV_MAX ] );

        eval { Selecto::XS::analytics_series( $v1, $v2 ) };
        eval { Selecto::XS::analytics_column( $v1, rng_int(10) - 2, $v2 ) };
        eval { Selecto::XS::encode_delimited_fast( $v1, pick( [ ',', "\t", '', ',,', undef, $v3 ] ), $lim_n, $lim_d, $lim_b ) };
        eval { Selecto::XS::encode_delimited_rows( $v1, rng_int(5) - 1, pick( [ 0, 1, 3, $UV_MAX ] ), pick( [ ',', undef, $v3 ] ), $lim_b, $lim_n, $lim_d, $lim_b, $lim_b ) };
        eval { Selecto::XS::check_json_within( $v1, $lim_n, $lim_d, $lim_b ) };
        eval { Selecto::XS::check_tree_fast( $v1, $lim_n, $lim_d, $lim_b, pick( [ -1, 0, 8, 1024 ] ), $v2 ) };
        eval { Selecto::XS::admit_scalar_rows( $v1, pick( [ 0, 1, 3, $UV_MAX ] ), $lim_n, $lim_n, $lim_b, $lim_n, $lim_d, $lim_b ) };
        eval { Selecto::XS::normalize_remote_rows( $v1, $v2, JSON::PP::true, JSON::PP::false ) };
        eval { Selecto::XS::copy_plain_fast( $v1, $lim_n, $lim_d, $lim_b ) };
        eval { Selecto::XS::validate_canonical_value($v1) };
        eval { Selecto::XS::compile_data_rules($v1) };
        eval {
            Selecto::XS::eval_data_rules(
                $v1,
                pick( [ 'input', 'candidate', 'action_input', 'transaction', 'evidence', undef, '', $v3 ] ),
                pick( [ 'insert', 'update', 'delete', 'upsert', undef, 'bogus', $v3 ] ),
                pick( [ 'act', undef, '', $v3 ] ),
                pick( [ 'transaction', undef, $v3 ] ),
                $v2,
                rng_int(2),
                $lim_n, $lim_d, $lim_b, pick( [ 0, 10, 34, $UV_MAX ] ), pick( [ 0, 1000, 60000, $UV_MAX ] ),
            );
        };
        $total_execs += 12;
    }

    # Deep nesting & cycle stress on XS walkers
    for my $deep ( make_deep_array(120), make_deep_hash(120), make_cycle_array(), make_cycle_hash() ) {
        is( Selecto::XS::check_json_within( $deep, 10000, 200, 100000 ), undef, 'check_json_within bounds deep/cyclic input' );
        is( Selecto::XS::check_tree_fast( $deep, 10000, 200, 100000, 1000, undef ), undef, 'check_tree_fast bounds deep/cyclic input' );
        is( Selecto::XS::copy_plain_fast( $deep, 10000, 200, 100000 ), undef, 'copy_plain_fast bounds deep/cyclic input' );
        is( Selecto::XS::validate_canonical_value($deep), 0, 'validate_canonical_value bounds deep/cyclic input' );
        $total_execs += 4;
    }

    pass("Completed $total_execs XS boundary fuzz executions without crash/segfault");
};

# =========================================================================
# 2. Perl Domain Parsing & Schema Validation Fuzzing
# =========================================================================
subtest 'Selecto::Domain->parse hostile & mutated inputs' => sub {
    my $domain_execs = 0;

    # Hostile JSON strings & raw structures
    for my $raw ( @HOSTILE_STRINGS, undef, 0, 42, [], sub { 1 }, SelectoFuzz::HostileObj->new, make_cycle_hash(), make_deep_hash(80) ) {
        my $ok = eval { Selecto::Domain->parse($raw); 1 };
        my $err = $@;
        if ( !$ok ) {
            ok( defined($err) && ( ref($err) || length("$err") > 0 ), 'domain parse error is well-formed' )
              if $domain_execs < 5;
        }
        $domain_execs++;
    }

    # Mutated domain hashes with hostile field/table/join/filter names
    for my $i ( 1 .. $ITERS ) {
        my $tbl  = pick( \@HOSTILE_STRINGS );
        my $col  = pick( \@HOSTILE_STRINGS );
        my $type = pick( [ 'integer', 'string', 'decimal', 'boolean', 'date', 'bogus', '', undef, [], {} ] );
        my $spec = {
            name   => pick( [ 'Fuzz', '', undef, $tbl ] ),
            source => pick( [
                {
                    source_table => $tbl,
                    rows => 'shared',
                    primary_key => $col,
                },
                { table => $tbl, fields => { $col => $type } },
                make_hostile_value(2),
            ] ),
            ( rng_int(2) ? ( joins => make_hostile_value(2) ) : () ),
            ( rng_int(2) ? ( required_filters => make_hostile_value(2) ) : () ),
            ( rng_int(2) ? ( rules => make_hostile_value(2) ) : () ),
        };
        eval { Selecto::Domain->parse($spec) };
        $domain_execs++;
    }

    $total_execs += $domain_execs;
    pass("Completed $domain_execs Selecto::Domain->parse fuzz executions");
};

# =========================================================================
# 3. Query Building & SQL Compilation Fuzzing (PG & SQLite adapters, no DB!)
# =========================================================================
subtest 'Selecto::Query + Selecto::Engine->compile hostile & SQLi fuzz' => sub {
    my $dbh     = TestSelecto::DBH->new;
    my $pg      = Selecto::PostgreSQL->new( dbh => $dbh );
    my $sqlite  = Selecto::SQLite->new( dbh => $dbh );
    my $domain  = TestSelecto::orders_domain();
    my @engines = (
        Selecto::Engine->new( domain => $domain, adapter => $pg ),
        Selecto::Engine->new( domain => $domain, adapter => $sqlite ),
    );

    my @ops = qw(eq ne lt lte gt gte like ilike in not_in between is_null is_not_null contains starts_with ends_with bogus);
    my @fields = ( 'id', 'person_id', 'total', 'person.name', 'person.id', @HOSTILE_STRINGS );
    my $sqli_canary = "SELECTO_SQLI_CANARY_999'; DROP TABLE orders; --";
    my $query_execs = 0;

    # Verify SQLi payloads in values are ALWAYS parameterized, never interpolated into SQL!
    for my $eng (@engines) {
        my $q = $eng->query->select( 'id', 'person.name' )->where( Selecto::Expression->eq( 'person.name', $sqli_canary ) );
        my $stmt = $eng->compile($q);
        unlike( $stmt->sql, qr/SELECTO_SQLI_CANARY_999|DROP TABLE/i, 'SQLi canary value never appears in compiled SQL' );
        is_deeply( $stmt->params, [$sqli_canary], 'SQLi canary is safely bound as parameter' );
        $query_execs++;
    }

    # Deep nested boolean predicate stress (must be rejected cleanly by depth limit)
    for my $eng (@engines) {
        my $ok = eval {
            my $pred = Selecto::Expression->eq( 'id', 1 );
            for ( 1 .. 80 ) {
                $pred = Selecto::Expression->not($pred);
            }
            $eng->compile( $eng->query->select('id')->where($pred) );
            1;
        };
        ok( !$ok, 'deeply nested expression is cleanly bounded by resource limit' );
        $query_execs++;
    }

    # Randomized hostile query/filter/order/limit/offset mutations
    for my $i ( 1 .. $ITERS ) {
        my $eng = $engines[ $i % @engines ];
        my $f   = pick( \@fields );
        my $op  = pick( \@ops );
        my $val = ( $i % 5 == 0 ) ? $sqli_canary : make_hostile_value(2);

        my $stmt = eval {
            my $q = $eng->query->select( pick( [ 'id', $f, make_hostile_value(1) ] ) );
            if ( rng_int(2) ) {
                my $expr = ( $op eq 'between' )
                  ? Selecto::Expression->between( $f, $val, make_hostile_value(1) )
                  : ( $op eq 'is_null' || $op eq 'is_not_null' )
                  ? Selecto::Expression->$op($f)
                  : ( Selecto::Expression->can($op) ? Selecto::Expression->$op( $f, $val ) : [ $op, $f, $val ] );
                $q = $q->where($expr);
            }
            if ( rng_int(3) == 0 ) {
                $q = $q->order_by( pick( [ 'id', $f, [ $f, pick( [ 'asc', 'desc', 'bogus; DROP TABLE x' ] ) ] ] ) );
            }
            if ( rng_int(3) == 0 ) {
                $q = $q->limit( pick( [ -1, 0, 10, 999999999, '10; DROP TABLE x', undef, [] ] ) );
            }
            if ( rng_int(3) == 0 ) {
                $q = $q->offset( pick( [ -5, 0, 5, '0 UNION SELECT 1', undef ] ) );
            }
            $eng->compile($q);
        };
        if ($stmt) {
            unlike( $stmt->sql, qr/SELECTO_SQLI_CANARY_999|DROP TABLE/i,
                'compiled SQL never leaks hostile canary or DROP TABLE' );
        }
        $query_execs++;
    }

    $total_execs += $query_execs;
    pass("Completed $query_execs Selecto::Query/SQL compilation fuzz executions");
};

# =========================================================================
# 4. DataRules & ResultFormatter end-to-end fuzzing
# =========================================================================
subtest 'Selecto::DataRules & ResultFormatter hostile fuzz' => sub {
    my $dr_execs = 0;

    my $valid_pack = Selecto::DataRules->parse( {
        schema      => 'selecto.data_rules.v1',
        definitions => {
            nonblank => { version => 1, test => { op => 'text.nonblank' } },
            pat      => { version => 1, test => { op => 'text.pattern', pattern => '[A-Z]{2,8}-[0-9]+', match => 'full', profile => 'ascii_v1', flags => [] } },
            pos      => { version => 1, test => { op => 'number.gt', bound => '0' } },
            uniq     => { version => 1, test => { op => 'collection.unique_by', paths => [ ['k'] ] } },
            sumchk   => { version => 1, test => { op => 'collection.sum', path => ['amt'], min => '0', max => '1000' } },
        },
        normalizers => {
            clean => {
                version => 1,
                steps   => [
                    { op => 'text.trim', profile => 'ascii_whitespace_v1' },
                    { op => 'text.nfc', profile => 'unicode_nfc_v1' },
                    { op => 'text.uppercase', profile => 'ascii_v1' },
                ],
            },
        },
        bindings => {
            b_name => {
                subject    => { scope => 'candidate', path => ['name'] },
                rule       => { id => 'nonblank', version => 1 },
                normalizer => { id => 'clean', version => 1 },
            },
            b_code => {
                subject => { scope => 'candidate', path => ['code'] },
                rule    => { id => 'pat', version => 1 },
            },
            b_qty => {
                subject => { scope => 'candidate', path => ['qty'] },
                rule    => { id => 'pos', version => 1 },
            },
            b_items_u => {
                subject => { scope => 'candidate', path => ['items'] },
                rule    => { id => 'uniq', version => 1 },
            },
            b_items_s => {
                subject => { scope => 'candidate', path => ['items'] },
                rule    => { id => 'sumchk', version => 1 },
            },
        },
    } );

    for my $i ( 1 .. $ITERS ) {
        my $subject = {
            name  => make_hostile_value(2),
            code  => make_hostile_value(2),
            qty   => make_hostile_value(2),
            items => make_hostile_value(3),
        };
        eval {
            $valid_pack->evaluate(
                stage     => pick( [ 'candidate', 'input', 'transaction', 'bogus', undef ] ),
                operation => pick( [ 'insert', 'update', 'delete', undef ] ),
                subject   => ( $i % 10 == 0 ) ? make_hostile_value(2) : $subject,
            );
        };
        eval { Selecto::DataRules->parse( make_hostile_value(3) ) };
        eval {
            Selecto::API::ResultFormatter->encode_result(
                pick( [ 'csv', 'tsv', 'json' ] ),
                {
                    columns => [ 'a', 'b' ],
                    rows    => [ [ make_hostile_value(2), make_hostile_value(2) ] ],
                },
            );
        };
        $dr_execs += 3;
    }

    $total_execs += $dr_execs;
    pass("Completed $dr_execs DataRules & ResultFormatter fuzz executions (grand total: $total_execs)");
};

done_testing;
