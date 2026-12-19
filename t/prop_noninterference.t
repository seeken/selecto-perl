use 5.034;
use strict;
use warnings;
use utf8;

use Test::More;
use DBI ();
use JSON::PP ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::Domain ();
use Selecto::Engine ();
use Selecto::Expression ();
use Selecto::PostgreSQL ();
use Selecto::Query ();
use Selecto::SQLite ();

plan skip_all => 'DBD::SQLite is not installed' unless eval { require DBD::SQLite; 1 };

my $SEED  = defined( $ENV{SELECTO_PROP_SEED} )  && $ENV{SELECTO_PROP_SEED}  =~ /\A\d+\z/ ? int( $ENV{SELECTO_PROP_SEED} )  : 20261218;
my $CASES = defined( $ENV{SELECTO_PROP_CASES} ) && $ENV{SELECTO_PROP_CASES} =~ /\A\d+\z/ && $ENV{SELECTO_PROP_CASES} > 0
  ? int( $ENV{SELECTO_PROP_CASES} )
  : 200;

# Deterministic xorshift32 PRNG (portable 32-bit, zero external dependencies).
sub make_rng {
    my ($seed) = @_;
    my $state = ( $seed & 0xffffffff ) || 0x9e3779b9;
    return sub {
        my ($n) = @_;
        $state ^= ( $state << 13 ) & 0xffffffff;
        $state ^= ( $state >> 17 ) & 0xffffffff;
        $state ^= ( $state << 5 )  & 0xffffffff;
        $state &= 0xffffffff;
        return defined($n) ? ( $n <= 1 ? 0 : ( $state % $n ) ) : $state;
    };
}

sub pick {
    my ( $rng, $arr ) = @_;
    return $arr->[ $rng->( scalar @$arr ) ];
}

my @EDGE_STRINGS = (
    undef,
    '',
    '007',
    '7',
    '1e3',
    '1000',
    '9007199254740992',
    '9007199254740993',
    'open',
    'closed',
    "O'Reilly",
    'quote"double',
    '50%_off',
    '\\backslash',
    "line1\nline2",
    'Renée 東京',
    "'; DROP TABLE prop_orders; --",
    "admin' OR '1'='1",
    "zero\0byte",
);

my @NON_NULL_STRINGS = grep { defined $_ } @EDGE_STRINGS;

my @EDGE_INTS = (
    undef,
    0,
    -1,
    7,
    1000,
    9007199254740992,
    9007199254740993,
    -9007199254740993,
);

my @NON_NULL_INTS = grep { defined $_ } @EDGE_INTS;

my @HOSTILE_STRINGS = (
    "'; DROP TABLE prop_orders; --",
    "admin' OR '1'='1",
    '/**/UNION SELECT name FROM sqlite_master--',
    "\\\\'; DELETE FROM prop_orders; --",
    "東京' OR ''='",
    "line1\n-- DROP TABLE prop_orders",
    "50%_\"'\\\\",
    "a\0'; DROP TABLE prop_orders; --",
);

my @HOSTILE_SENTINELS = (
    'DROP TABLE',
    'UNION SELECT',
    'sqlite_master',
    'DELETE FROM',
    "admin' OR",
    "'1'='1",
    "OR ''='",
);

my @WITHHELD_FIELDS = qw(hidden_secret internal_secret redacted_secret);
my @PUBLIC_FIELDS   = qw(id tenant_id name tag amount active);
my $JSON            = JSON::PP->new->canonical(1)->allow_nonref(1);

sub build_domain {
    my ( $tenant_type, $include_withheld ) = @_;
    my @fields = @PUBLIC_FIELDS;
    my %columns = (
        id        => { type => 'integer' },
        tenant_id => { type => $tenant_type },
        name      => { type => 'string',  nullable => JSON::PP::true },
        tag       => { type => 'string',  nullable => JSON::PP::true },
        amount    => { type => 'integer', nullable => JSON::PP::true },
        active    => { type => 'boolean', nullable => JSON::PP::true },
    );
    my %source = (
        source_table => 'prop_orders',
        primary_key  => 'id',
        tenant_field => 'tenant_id',
        fields       => \@fields,
        columns      => \%columns,
        associations => {},
    );
    if ($include_withheld) {
        push @fields, @WITHHELD_FIELDS;
        $columns{hidden_secret}   = { type => 'string', hidden   => JSON::PP::true };
        $columns{internal_secret} = { type => 'string', internal => JSON::PP::true };
        $columns{redacted_secret} = { type => 'string' };
        $source{redact_fields}    = ['redacted_secret'];
    }
    return Selecto::Domain->parse(
        {
            schema_version => 1,
            name           => 'PropOrders',
            source         => \%source,
            schemas        => {},
            joins          => {},
        }
    );
}

sub open_db {
    my ($ddl) = @_;
    my $dbh = DBI->connect(
        'dbi:SQLite:dbname=:memory:',
        '',
        '',
        { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 },
    );
    $dbh->do('PRAGMA temp_store=MEMORY');
    $dbh->do($ddl);
    return $dbh;
}

sub gen_rows {
    my ( $rng, $start_id, $count, $tenant_pool ) = @_;
    my @rows;
    for my $i ( 0 .. $count - 1 ) {
        my $id     = $start_id + $i;
        my $roll   = $rng->(3);
        my $active = $roll == 0 ? undef : ( $roll == 2 ? 1 : 0 );
        push @rows, [
            $id,
            pick( $rng, $tenant_pool ),
            pick( $rng, \@EDGE_STRINGS ),
            pick( $rng, \@EDGE_STRINGS ),
            pick( $rng, \@EDGE_INTS ),
            $active,
            "hidden-$id",
            "internal-$id",
            "redacted-$id",
        ];
    }
    return \@rows;
}

sub reset_rows {
    my ( $dbh, $rows ) = @_;
    $dbh->do('DELETE FROM prop_orders');
    my $sth = $dbh->prepare(
        'INSERT INTO prop_orders'
          . '(id, tenant_id, name, tag, amount, active, hidden_secret, internal_secret, redacted_secret)'
          . ' VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)'
    );
    for my $r (@$rows) {
        $sth->execute(@$r);
    }
}

sub gen_leaf_ast {
    my ( $rng, $include_tenant_attack, $tenant_vals ) = @_;
    if ( $include_tenant_attack && @$tenant_vals && $rng->(4) == 0 ) {
        my $v = pick( $rng, $tenant_vals );
        my $k = $rng->(4);
        return [ 'eq',      'tenant_id', $v ] if $k == 0;
        return [ 'ne',      'tenant_id', $v ] if $k == 1;
        return [ 'in',      'tenant_id', [@$tenant_vals] ] if $k == 2;
        return [ 'is_null', 'tenant_id' ];
    }

    my $kind = $rng->(4);
    if ( $kind == 0 ) {
        my $field = $rng->(2) == 0 ? 'name' : 'tag';
        my $s     = pick( $rng, \@NON_NULL_STRINGS );
        my $op    = $rng->(8);
        return [ 'eq',            $field, $s ] if $op == 0;
        return [ 'ne',            $field, $s ] if $op == 1;
        return [ 'in',            $field, [ pick( $rng, \@NON_NULL_STRINGS ), pick( $rng, \@NON_NULL_STRINGS ) ] ] if $op == 2;
        return [ 'text_contains', $field, $s ] if $op == 3;
        return [ 'starts_with',   $field, $s ] if $op == 4;
        return [ 'ends_with',     $field, $s ] if $op == 5;
        return [ 'is_null',       $field ]     if $op == 6;
        return [ 'not_null',      $field ];
    }
    if ( $kind == 1 ) {
        my $n  = pick( $rng, \@NON_NULL_INTS );
        my $op = $rng->(9);
        return [ 'eq',  'amount', $n ] if $op == 0;
        return [ 'ne',  'amount', $n ] if $op == 1;
        return [ 'gt',  'amount', $n ] if $op == 2;
        return [ 'gte', 'amount', $n ] if $op == 3;
        return [ 'lt',  'amount', $n ] if $op == 4;
        return [ 'lte', 'amount', $n ] if $op == 5;
        if ( $op == 6 ) {
            my $lo = pick( $rng, \@NON_NULL_INTS );
            my $hi = pick( $rng, \@NON_NULL_INTS );
            ( $lo, $hi ) = ( $hi, $lo ) if $lo > $hi;
            return [ 'between', 'amount', $lo, $hi ];
        }
        return [ 'in', 'amount', [ pick( $rng, \@NON_NULL_INTS ), pick( $rng, \@NON_NULL_INTS ) ] ] if $op == 7;
        return $rng->(2) == 0 ? [ 'is_null', 'amount' ] : [ 'not_null', 'amount' ];
    }
    if ( $kind == 2 ) {
        my $op = $rng->(4);
        return [ 'eq',       'active', JSON::PP::true ]  if $op == 0;
        return [ 'eq',       'active', JSON::PP::false ] if $op == 1;
        return [ 'is_null',  'active' ]                  if $op == 2;
        return [ 'not_null', 'active' ];
    }
    my $id = 1 + $rng->(20);
    my $op = $rng->(4);
    return [ 'gt',  'id', $id ] if $op == 0;
    return [ 'lte', 'id', $id ] if $op == 1;
    return [ 'ne',  'id', $id ] if $op == 2;
    return [ 'in',  'id', [ 1, $id, $id + 5 ] ];
}

sub gen_filter_ast {
    my ( $rng, $depth, $include_tenant_attack, $tenant_vals ) = @_;
    if ( $depth <= 0 || $rng->(10) < 4 ) {
        return gen_leaf_ast( $rng, $include_tenant_attack, $tenant_vals );
    }
    my $k = $rng->(3);
    if ( $k == 0 || $k == 1 ) {
        my $n    = 2 + $rng->(2);
        my @kids = map { gen_filter_ast( $rng, $depth - 1, $include_tenant_attack, $tenant_vals ) } ( 1 .. $n );
        return [ $k == 0 ? 'and' : 'or', \@kids ];
    }
    return [ 'not', gen_filter_ast( $rng, $depth - 1, $include_tenant_attack, $tenant_vals ) ];
}

sub shrink_filter_ast {
    my ( $ast, $fails ) = @_;
    my $best = $ast;
    while (1) {
        my @cands;
        if ( ref($best) eq 'ARRAY' && @$best >= 2 ) {
            my $op = $best->[0];
            if ( $op eq 'not' ) {
                push @cands, $best->[1];
            }
            elsif ( ( $op eq 'and' || $op eq 'or' ) && ref( $best->[1] ) eq 'ARRAY' ) {
                my @kids = @{ $best->[1] };
                push @cands, @kids;
                if ( @kids > 2 ) {
                    for my $i ( 0 .. $#kids ) {
                        my @smaller = @kids[ grep { $_ != $i } 0 .. $#kids ];
                        push @cands, [ $op, \@smaller ];
                    }
                }
            }
        }
        my $improved = 0;
        for my $cand (@cands) {
            if ( $fails->($cand) ) {
                $best     = $cand;
                $improved = 1;
                last;
            }
        }
        return $best unless $improved;
    }
}

sub canonical_result_sig {
    my ($res) = @_;
    return $JSON->encode( { columns => $res->{columns}, rows => $res->{rows} } );
}

my $CASE_EXPR = Selecto::Expression->value(
    [
        'case',
        [ [ 'eq', 'active', JSON::PP::true ], [ 'literal', 'yes' ] ],
        [ [ 'gt', 'amount', 0 ],              [ 'literal', 'pos' ] ],
        [ 'else', [ 'literal', 'other' ] ],
    ]
)->as('bucket');

# ---------------------------------------------------------------------------
# Property 1: Tenant Non-Interference (SQLite :memory: + compiled invariant)
# ---------------------------------------------------------------------------

subtest 'Property 1: Tenant Non-Interference on in-memory SQLite' => sub {
    my @configs = (
        {
            name         => 'integer_tenant',
            tenant_type  => 'integer',
            ddl          => 'CREATE TABLE prop_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT, tag TEXT, amount INTEGER, active INTEGER, hidden_secret TEXT, internal_secret TEXT, redacted_secret TEXT)',
            tenant_a     => 7,
            tenant_b     => [ 8, 0, -7, 70, 9007199254740992, 9007199254740993 ],
            attack_vals  => [ 7, 8, 0, 9007199254740992 ],
            is_string    => 0,
        },
        {
            name         => 'string_tenant_nocase_collation',
            tenant_type  => 'string',
            ddl          => 'CREATE TABLE prop_orders (id INTEGER PRIMARY KEY, tenant_id TEXT COLLATE NOCASE NOT NULL, name TEXT, tag TEXT, amount INTEGER, active INTEGER, hidden_secret TEXT, internal_secret TEXT, redacted_secret TEXT)',
            tenant_a     => 't1',
            tenant_b     => [ 'T1', 't1 ', "t1\0", '007', '7', '1e3', '1000', "t1' OR '1'='1" ],
            attack_vals  => [ 't1', 'T1', 't1 ', '007', "t1' OR '1'='1" ],
            is_string    => 1,
        },
        {
            name         => 'string_tenant_rtrim_collation',
            tenant_type  => 'string',
            ddl          => 'CREATE TABLE prop_orders (id INTEGER PRIMARY KEY, tenant_id TEXT COLLATE RTRIM NOT NULL, name TEXT, tag TEXT, amount INTEGER, active INTEGER, hidden_secret TEXT, internal_secret TEXT, redacted_secret TEXT)',
            tenant_a     => '007',
            tenant_b     => [ '007 ', '007  ', '7', '0007', "007\0", '1e3', '1000', "007' OR '1'='1" ],
            attack_vals  => [ '007', '007 ', '7', '0007', "007' OR '1'='1" ],
            is_string    => 1,
        },
    );

    for my $cfg_idx ( 0 .. $#configs ) {
        my $cfg    = $configs[$cfg_idx];
        my $rng    = make_rng( $SEED + ( $cfg_idx + 1 ) * 100003 );
        my $domain = build_domain( $cfg->{tenant_type}, 1 );
        my $db_c   = open_db( $cfg->{ddl} );
        my $db_i   = open_db( $cfg->{ddl} );
        my $eng_c  = Selecto::Engine->new(
            domain  => $domain,
            adapter => Selecto::SQLite->new( dbh => $db_c ),
            scope   => { tenant => $cfg->{tenant_a} },
        );
        my $eng_i = Selecto::Engine->new(
            domain  => $domain,
            adapter => Selecto::SQLite->new( dbh => $db_i ),
            scope   => { tenant => $cfg->{tenant_a} },
        );

        my $failed = 0;
        for my $case_idx ( 0 .. $CASES - 1 ) {
            my $rows_a   = gen_rows( $rng, 1,   1 + $rng->(8),  [ $cfg->{tenant_a} ] );
            my $rows_b   = gen_rows( $rng, 100, 1 + $rng->(10), $cfg->{tenant_b} );
            my $combined = [ @$rows_a, @$rows_b ];

            reset_rows( $db_c, $combined );
            reset_rows( $db_i, $rows_a );

            my $ast      = gen_filter_ast( $rng, 3, 1, $cfg->{attack_vals} );
            my $use_case = $rng->(3) == 0;

            my $build_q = sub {
                my ( $e, $filter_ast ) = @_;
                my @sel = ( 'id', 'tenant_id', 'name', 'tag', 'amount', 'active' );
                push @sel, $CASE_EXPR if $use_case;
                return $e->query->select(@sel)
                  ->where( Selecto::Expression->from_filter_ast($filter_ast) )
                  ->order_by( 'id', 'asc' );
            };

            my $compiled = $eng_c->compile( $build_q->( $eng_c, $ast ) );
            if ( $compiled->sql !~ /tenant_id/ ) {
                fail("[$cfg->{name}] seed=$SEED case=$case_idx: compiled SQL missing tenant_id: " . $compiled->sql);
                $failed = 1;
                last;
            }

            my $check = sub {
                my ($cand) = @_;
                my $rc = $eng_c->all( $build_q->( $eng_c, $cand ) );
                my $ri = $eng_i->all( $build_q->( $eng_i, $cand ) );
                return ( 0, "result diverged:\ncombined=" . canonical_result_sig($rc) . "\nisolated=" . canonical_result_sig($ri) )
                  if canonical_result_sig($rc) ne canonical_result_sig($ri);
                for my $row ( @{ $rc->{rows} } ) {
                    my $got = $row->[1];
                    my $eq  = $cfg->{is_string}
                      ? ( defined($got) && $got eq $cfg->{tenant_a} )
                      : ( defined($got) && $got == $cfg->{tenant_a} );
                    return ( 0, "foreign tenant leaked: row=" . $JSON->encode($row) ) unless $eq;
                }
                return ( 1, '' );
            };

            my ( $ok, $msg ) = $check->($ast);
            if ( !$ok ) {
                my $shrunk = shrink_filter_ast(
                    $ast,
                    sub { my ($c) = @_; my ($r) = $check->($c); return !$r }
                );
                fail("[$cfg->{name}] seed=$SEED case=$case_idx: $msg\nshrunk_ast=" . $JSON->encode($shrunk));
                $failed = 1;
                last;
            }
        }
        pass("[$cfg->{name}] passed $CASES tenant non-interference cases (seed=$SEED)") unless $failed;
    }
};

# ---------------------------------------------------------------------------
# Property 2: Zero-Interpolation SQL (Parameterization Invariance)
# ---------------------------------------------------------------------------

subtest 'Property 2: Zero-Interpolation SQL invariance' => sub {
    my $rng    = make_rng( $SEED + 200003 );
    my $domain = build_domain( 'string', 0 );
    my $ddl    = 'CREATE TABLE prop_orders (id INTEGER PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT, tag TEXT, amount INTEGER, active INTEGER, hidden_secret TEXT, internal_secret TEXT, redacted_secret TEXT)';
    my $db     = open_db($ddl);
    reset_rows(
        $db,
        [
            [ 1, 't1', 'benign', 'alpha', 10, 1, 'h1', 'i1', 'r1' ],
            [ 2, 't1', 'other',  'beta',  20, 0, 'h2', 'i2', 'r2' ],
        ]
    );

    my $eng_sqlite = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto::SQLite->new( dbh => $db ),
        scope   => { tenant => 't1' },
    );
    my $eng_pg = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto::PostgreSQL->new( dbh => $db ),
        scope   => { tenant => 't1' },
    );

    my $benign_same_len = sub {
        my ($hostile) = @_;
        my $n   = length($hostile);
        my $out = '';
        for my $i ( 0 .. $n - 1 ) {
            $out .= chr( 97 + ( ( $i + $rng->(26) ) % 26 ) );
        }
        return $out;
    };

    my $gen_pair;
    $gen_pair = sub {
        my ( $depth, $hostile ) = @_;
        my $benign = $benign_same_len->($hostile);
        if ( $depth <= 0 || $rng->(10) < 4 ) {
            my $field = $rng->(2) == 0 ? 'name' : 'tag';
            my $op    = $rng->(6);
            return ( [ 'eq',            $field, $benign ], [ 'eq',            $field, $hostile ] ) if $op == 0;
            return ( [ 'ne',            $field, $benign ], [ 'ne',            $field, $hostile ] ) if $op == 1;
            return ( [ 'in',            $field, [ $benign, "${benign}_2" ] ], [ 'in', $field, [ $hostile, "${hostile}_2" ] ] ) if $op == 2;
            return ( [ 'text_contains', $field, $benign ], [ 'text_contains', $field, $hostile ] ) if $op == 3;
            return ( [ 'starts_with',   $field, $benign ], [ 'starts_with',   $field, $hostile ] ) if $op == 4;
            return ( [ 'ends_with',     $field, $benign ], [ 'ends_with',     $field, $hostile ] );
        }
        my $k = $rng->(3);
        if ( $k == 0 || $k == 1 ) {
            my ( $b1, $h1 ) = $gen_pair->( $depth - 1, $hostile );
            my ( $b2, $h2 ) = $gen_pair->( $depth - 1, $hostile );
            my $op = $k == 0 ? 'and' : 'or';
            return ( [ $op, [ $b1, $b2 ] ], [ $op, [ $h1, $h2 ] ] );
        }
        my ( $b1, $h1 ) = $gen_pair->( $depth - 1, $hostile );
        return ( [ 'not', $b1 ], [ 'not', $h1 ] );
    };

    my $total  = $CASES + 50;
    my $failed = 0;
    for my $i ( 0 .. $total - 1 ) {
        my $hostile = $rng->(2) == 0 ? $HOSTILE_STRINGS[ $i % @HOSTILE_STRINGS ] : pick( $rng, \@HOSTILE_STRINGS );
        my ( $b_ast, $h_ast ) = $gen_pair->( 3, $hostile );
        my $dir    = $rng->(2) == 0 ? 'asc' : 'desc';
        my $limit  = 1 + $rng->(10);
        my $offset = $rng->(3);

        my @sel_b = ( 'id', 'name', 'tag' );
        my @sel_h = ( 'id', 'name', 'tag' );
        if ( $rng->(3) == 0 ) {
            my $b_lit = $benign_same_len->($hostile);
            push @sel_b, Selecto::Expression->value(
                [ 'case', [ [ 'eq', 'name', $b_lit ], [ 'literal', $b_lit ] ], [ 'else', [ 'literal', "${b_lit}_e" ] ] ]
            )->as('cval');
            push @sel_h, Selecto::Expression->value(
                [ 'case', [ [ 'eq', 'name', $hostile ], [ 'literal', $hostile ] ], [ 'else', [ 'literal', "${hostile}_e" ] ] ]
            )->as('cval');
        }

        my $q_b = $eng_sqlite->query->select(@sel_b)
          ->where( Selecto::Expression->from_filter_ast($b_ast) )
          ->order_by( 'id', $dir )->limit($limit)->offset($offset);
        my $q_h = $eng_sqlite->query->select(@sel_h)
          ->where( Selecto::Expression->from_filter_ast($h_ast) )
          ->order_by( 'id', $dir )->limit($limit)->offset($offset);

        my $b_sq = $eng_sqlite->compile($q_b);
        my $h_sq = $eng_sqlite->compile($q_h);
        if ( $h_sq->sql ne $b_sq->sql || scalar( @{ $h_sq->params } ) != scalar( @{ $b_sq->params } ) ) {
            fail("seed=$SEED case=$i: SQLite SQL or param count diverged!\nbenign:  " . $b_sq->sql . "\nhostile: " . $h_sq->sql);
            $failed = 1;
            last;
        }

        my $b_pg = $eng_pg->compile($q_b);
        my $h_pg = $eng_pg->compile($q_h);
        if ( $h_pg->sql ne $b_pg->sql || scalar( @{ $h_pg->params } ) != scalar( @{ $b_pg->params } ) ) {
            fail("seed=$SEED case=$i: PostgreSQL SQL or param count diverged!\nbenign:  " . $b_pg->sql . "\nhostile: " . $h_pg->sql);
            $failed = 1;
            last;
        }

        for my $sql_text ( $h_sq->sql, $h_pg->sql ) {
            for my $sentinel (@HOSTILE_SENTINELS) {
                if ( index( $sql_text, $sentinel ) >= 0 ) {
                    fail("seed=$SEED case=$i: sentinel '$sentinel' interpolated into SQL: $sql_text");
                    $failed = 1;
                    last;
                }
            }
            last if $failed;
        }
        last if $failed;

        ( my $esc_bang  = $hostile ) =~ s/([!%_])/!$1/g;
        ( my $esc_slash = $hostile ) =~ s/([\\%_])/\\$1/g;
        my $found = 0;
        for my $p ( @{ $h_sq->params } ) {
            next if !defined($p) || ref($p);
            if ( $p eq $hostile || index( $p, $hostile ) >= 0 || index( $p, $esc_bang ) >= 0 || index( $p, $esc_slash ) >= 0 ) {
                $found = 1;
                last;
            }
        }
        if ( !$found ) {
            fail("seed=$SEED case=$i: hostile value missing from bound params: " . $JSON->encode( $h_sq->params ));
            $failed = 1;
            last;
        }

        $eng_sqlite->all($q_h);
        my ($cnt) = $db->selectrow_array('SELECT count(*) FROM prop_orders');
        if ( $cnt != 2 ) {
            fail("seed=$SEED case=$i: table integrity compromised (count=$cnt)");
            $failed = 1;
            last;
        }
    }
    pass("passed $total zero-interpolation SQL invariance cases across SQLite and PostgreSQL (seed=$SEED)") unless $failed;
};

# ---------------------------------------------------------------------------
# Property 3: Algebraic Set Laws, Limit Bounds, and Withheld-Field Non-Leakage
# ---------------------------------------------------------------------------

subtest 'Property 3: Algebraic laws, limit bounds, and withheld-field non-leakage' => sub {
    my $ddl    = 'CREATE TABLE prop_orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT, tag TEXT, amount INTEGER, active INTEGER, hidden_secret TEXT, internal_secret TEXT, redacted_secret TEXT)';
    my $db     = open_db($ddl);
    my $domain = build_domain( 'integer', 1 );
    my $eng    = Selecto::Engine->new(
        domain  => $domain,
        adapter => Selecto::SQLite->new( dbh => $db ),
        scope   => { tenant => 7 },
    );

    # 3a. Algebraic filter set laws
    {
        my $rng    = make_rng( $SEED + 300001 );
        my $failed = 0;
        my $ids_of = sub {
            my ($ast) = @_;
            my $res = $eng->all(
                $eng->query->select('id')
                  ->where( Selecto::Expression->from_filter_ast($ast) )
                  ->order_by( 'id', 'asc' )
            );
            return { map { $_->[0] => 1 } @{ $res->{rows} } };
        };

        for my $i ( 0 .. $CASES - 1 ) {
            reset_rows( $db, gen_rows( $rng, 1, 2 + $rng->(12), [7] ) );
            my $ast_a = gen_filter_ast( $rng, 2, 0, [] );
            my $ast_b = gen_filter_ast( $rng, 2, 0, [] );

            my $set_a     = $ids_of->($ast_a);
            my $set_b     = $ids_of->($ast_b);
            my $set_and   = $ids_of->( [ 'and', [ $ast_a, $ast_b ] ] );
            my $set_or    = $ids_of->( [ 'or',  [ $ast_a, $ast_b ] ] );
            my $set_not_a = $ids_of->( [ 'not', $ast_a ] );

            my %inter = map { $_ => 1 } grep { $set_b->{$_} } keys %$set_a;
            my %union = ( %$set_a, %$set_b );

            if ( $JSON->encode($set_and) ne $JSON->encode( \%inter ) ) {
                fail("seed=$SEED case=$i: rows(A AND B) != A ∩ B");
                $failed = 1;
                last;
            }
            if ( $JSON->encode($set_or) ne $JSON->encode( \%union ) ) {
                fail("seed=$SEED case=$i: rows(A OR B) != A ∪ B");
                $failed = 1;
                last;
            }
            for my $id ( keys %$set_a ) {
                if ( $set_not_a->{$id} ) {
                    fail("seed=$SEED case=$i: id $id matched both A and NOT A");
                    $failed = 1;
                    last;
                }
            }
            last if $failed;
        }
        pass("passed $CASES algebraic filter set-law cases (seed=$SEED)") unless $failed;
    }

    # 3b. Limit bounds & exact prefix
    {
        my $rng          = make_rng( $SEED + 300002 );
        my @order_fields = qw(id name amount);
        my $failed       = 0;
        for my $i ( 0 .. $CASES - 1 ) {
            my $rows = gen_rows( $rng, 1, $rng->(15), [7] );
            reset_rows( $db, $rows );

            my $ast       = gen_filter_ast( $rng, 2, 0, [] );
            my $ord_field = pick( $rng, \@order_fields );
            my $ord_dir   = $rng->(2) == 0 ? 'asc' : 'desc';
            my $k         = $rng->( scalar(@$rows) + 5 );

            my $pred   = Selecto::Expression->from_filter_ast($ast);
            my $q_full = $eng->query->select( 'id', 'name', 'amount' )
              ->where($pred)->order_by( $ord_field, $ord_dir )->order_by( 'id', 'asc' );
            my $q_lim = $q_full->limit($k);

            my $full_rows = $eng->all($q_full)->{rows};
            my $lim_rows  = $eng->all($q_lim)->{rows};

            if ( scalar(@$lim_rows) > $k ) {
                fail("seed=$SEED case=$i: len(rows)=" . scalar(@$lim_rows) . " > limit=$k");
                $failed = 1;
                last;
            }
            my $want   = $k < scalar(@$full_rows) ? $k : scalar(@$full_rows);
            my $prefix = [ @$full_rows[ 0 .. $want - 1 ] ];
            if ( $JSON->encode($lim_rows) ne $JSON->encode($prefix) ) {
                fail("seed=$SEED case=$i: limit($k) did not match prefix of unbounded rows");
                $failed = 1;
                last;
            }
        }
        pass("passed $CASES limit bound & prefix cases (seed=$SEED)") unless $failed;
    }

    # 3c. Withheld/excluded fields non-leakage
    {
        my $rng     = make_rng( $SEED + 300003 );
        my $handler = Selecto::API::EngineHandler->new;
        my %is_withheld = map { $_ => 1 } @WITHHELD_FIELDS;
        reset_rows( $db, gen_rows( $rng, 1, 6, [7] ) );

        my $failed = 0;
        for my $i ( 0 .. $CASES - 1 ) {
            my $n_sel = 1 + $rng->( scalar @PUBLIC_FIELDS );
            my ( @sel, %seen );
            while ( @sel < $n_sel ) {
                my $f = pick( $rng, \@PUBLIC_FIELDS );
                next if $seen{$f}++;
                push @sel, $f;
            }

            my $res = $handler->query(
                $eng,
                { select => \@sel, order_by => [ { field => 'id', direction => 'asc' } ] }
            );
            for my $col ( @{ $res->{columns} // [] } ) {
                my $cname = ref($col) eq 'HASH' ? ( $col->{id} // $col->{field} // '' ) : $col;
                if ( $is_withheld{$cname} ) {
                    fail("seed=$SEED case=$i: withheld column '$cname' leaked in handler result");
                    $failed = 1;
                    last;
                }
            }
            last if $failed;

            my $compiled = $eng->compile( $eng->query->select(@sel)->order_by( 'id', 'asc' ) );
            my ($select_part) = split / FROM /i, $compiled->sql, 2;
            for my $w (@WITHHELD_FIELDS) {
                if ( index( $select_part, $w ) >= 0 ) {
                    fail("seed=$SEED case=$i: withheld field '$w' appeared in compiled SELECT: " . $compiled->sql);
                    $failed = 1;
                    last;
                }
            }
            last if $failed;

            my $wf   = pick( $rng, \@WITHHELD_FIELDS );
            my $mode = $rng->(3);
            my $hostile_req =
                $mode == 0 ? { select => [ 'id', $wf ] }
              : $mode == 1 ? { select => ['id'], filters => [ { field => $wf, op => 'eq', value => 'probe' } ] }
              :              { select => ['id'], order_by => [ { field => $wf, direction => 'asc' } ] };

            my $ok = eval { $handler->query( $eng, $hostile_req ); 1 };
            my $err = $@;
            if ( $ok || !blessed($err) || !$err->isa('Selecto::Error') || $err->code ne 'hidden_field' ) {
                fail("seed=$SEED case=$i: expected Selecto::Error hidden_field for " . $JSON->encode($hostile_req) . ", got ok=" . ( $ok // 0 ) . " err=" . ( $err // '' ));
                $failed = 1;
                last;
            }
        }
        pass("passed $CASES withheld-field non-leakage cases (seed=$SEED)") unless $failed;
    }
};

done_testing;
