use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use InstantOracle ();
use JSON::PP      ();
use Scalar::Util      qw(blessed);
use Selecto;
use Selecto::Engine     ();
use Selecto::Expression ();
use TwoWorlds           ();

# One random request runs on databases that differ only in what the caller may
# not see: rows of other tenants, rows that a condition of the host leaves out, or
# the values of withheld fields. The whole answer has to be the same in all of
# them, also a refusal. No SQL is looked at, so a clause that nobody thought of
# is tested like the others.
#
# SELECTO_TWO_WORLDS_CASES runs more requests in each scenario, _SEED others, and
# _SCENARIO those whose name matches. A failure prints the smallest request found.
# Some roots here are shared and lead to a tenant's rows. Such a domain does not load;
# its limits are tested all the same.
# SQLite always runs, the other databases where their variables are set.

my $E     = 'Selecto::Expression';
my $cases = $ENV{SELECTO_TWO_WORLDS_CASES};
my $seed  = $ENV{SELECTO_TWO_WORLDS_SEED}  // 20261223;
my $only  = $ENV{SELECTO_TWO_WORLDS_SCENARIO};
my $told  = $ENV{SELECTO_TWO_WORLDS_REPORT};

my $engine_of = sub { my %o = @_; return sub { return Selecto::Engine->new( adapter => $_[0], domain => $_[1], %o ) } };
my $seven     = $engine_of->( scope => { tenant => 7 } );
my $limited   = sub { my ($domain) = @_; return $domain->with_required_predicate( $E->eq( 'tenant_id', 7 ) ) };
my %others    = ( own => 7, others => [ 8, 8, 78, undef ] );

# name, root, options of the contract, and: engine; own, others (tenants); public
# (no tenant is given); native (0: only public ways in); differ (what the worlds
# differ in, if not in the rows of other tenants); paths (each association path is
# asked for, which a run with SELECTO_TWO_WORLDS_CASES does in every scenario).
my @SCENARIOS = (
    { name => 'a root with a tenant', root => 'products', engine => $seven, paths => 1 },
    { name => 'orders', root => 'orders', engine => $seven, paths => 1 },
    { name => 'a shared root, tenant 7',  root => 'brands', engine => $seven },
    { name => 'shared buyers, tenant 7',  root => 'buyers', engine => $seven },
    { name => 'a shared root, no tenant', root => 'brands', engine => $engine_of->(), public => 1 },
    { name => 'shared buyers, no tenant', root => 'buyers', engine => $engine_of->(), public => 1, paths => 1 },
    { name => 'a required predicate',     root => 'products', domain_of => $limited, engine => $engine_of->() },
    { name => 'a trusted filter',         root => 'products', engine => sub { $engine_of->()->(@_)->require_tenant_filter( tenant_id => 7 ) } },
    { name => 'a read context',           root => 'products',
        engine => sub { $engine_of->()->(@_)->with_read_context( { tenant_id => 7 } )->apply_tenant_scope } },
    { name => 'tenants that are text', root => 'products', contract => { text => 1 }, own => 'a7', others => [ 'A7', 'a7 ', 'a07', '', undef ],
        engine => $engine_of->( scope => { tenant => 'a7' } ) },
    { name => 'text that reads as a number', root => 'orders', contract => { text => 1 }, own => '7', others => [ '07', '7.0', ' 7', '78', undef ],
        engine => $engine_of->( scope => { tenant => '7' } ) },
    { name => 'a tenant and a site', root => 'products', contract => { two => 1, without => { orders => ['product'], products => [qw(parent parts)] } },
        engine => $engine_of->( scope => { tenant => 7, site => 5 } ), differ => 'site', apart => ['products'] },
    { name => 'a condition of the host', root => 'brands', contract => { required_filters => [ [ 'eq', 'kind', 'open' ] ] }, engine => $seven, differ => 'closed brands', apart => ['brands'] },
    { name => 'conditions of associations', root => 'products', engine => $seven, differ => 'orders of a kind', apart => ['orders'],
        contract => { without => { products => [qw(orders main_order buyers parent parts)], brands => ['fans'] } }, paths => 1 },
    ( map { { name => "a field marked $_", root => 'products', contract => { withheld => $_ }, engine => $seven, native => 0, differ => 'secrets' } } qw(hidden by_path) ),
    { name => 'a withheld field of a shared root', root => 'brands', contract => { withheld => 'hidden' }, engine => $engine_of->(), public => 1, native => 0, differ => 'secrets' },
);

# Domain v3 refuses associations from shared tables back to tenant tables at load time.
subtest 'Domain v3 refuses shared_to_tenant back-links at load time' => sub {
    for my $root (qw(brands buyers products)) {
        eval { Selecto::Domain->parse( TwoWorlds::contract( $root, back => 1 ) ) };
        my $err = $@;
        ok( blessed($err) && $err->isa('Selecto::Error') && $err->code eq 'invalid_domain', "$root with back => 1 refused at load" );
        like( $err && $err->message, qr/\bshared_to_tenant\b/, "$root reports shared_to_tenant" );
    }
};

# The rows of a world, for what the worlds of a scenario differ in. The first world
# has none of the hidden rows.
sub world {
    my ( $scenario, $n ) = @_;
    my $rows   = TwoWorlds::common_rows( $scenario->{own} );
    my $differ = $scenario->{differ} // '';
    my $tenant = $scenario->{own};
    return $rows if !$n && $differ ne 'secrets';
    if ( $differ eq 'secrets' ) {
        for my $table ( values %$rows ) { $_->{secret} = "s$n" . TwoWorlds::below(5) for grep { $_->{secret} } @$table }
        return $rows;
    }
    my $some = sub { return map { 50 + $_ } grep { TwoWorlds::chance(70) } 1 .. $_[0] };
    my $any  = sub { return 1 + TwoWorlds::below( $_[0] ) };
    return TwoWorlds::merged( $rows, { products => [ map { { id => $_, tenant_id => $tenant, site_id => 6, name => 'secret', status => 'open', brand_id => $any->(3), main_order_id => 11, price => $any->(900) } } $some->(5) ] } )
      if $differ eq 'site';
    return TwoWorlds::merged( $rows, { brands => [ map { { id => $_, name => 'secret', kind => TwoWorlds::pick( 'closed', 'OPEN' ) } } $some->(5) ] } ) if $differ eq 'closed brands';
    return TwoWorlds::merged( $rows, { orders => [ map { { id => $_, tenant_id => $tenant, product_id => $any->(5), buyer_id => $any->(4), total => $any->(9999), kind => TwoWorlds::pick(qw(shop Web)), placed_on => '2026-02-10' } } $some->(6) ] } )
      if $differ eq 'orders of a kind';
    return TwoWorlds::merged( $rows, { orders => [ map { { id => $_, tenant_id => $tenant, product_id => $_ % 5 + 1, buyer_id => $any->(4), total => $_ % 6, kind => 'web', placed_on => '2026-02-10' } } $some->(6) ] } )
      if $differ eq 'cheap orders';
    return TwoWorlds::merged( $rows, TwoWorlds::hidden_rows( @{ $scenario->{others} } ) );
}

sub smaller {
    my ($q) = @_;
    my @smaller;
    for my $key ( grep { !/\A(?:way|many|id)\z/ } sort keys %$q ) {
        my %rest = %$q;
        delete $rest{$key};
        push @smaller, \%rest unless $key eq 'select' || $key eq 'measures';
        next unless ref $q->{$key} eq 'ARRAY' && @{ $q->{$key} } > 1;
        for my $i ( 0 .. $#{ $q->{$key} } ) { my @items = @{ $q->{$key} }; splice @items, $i, 1; push @smaller, { %$q, $key => \@items } }
    }
    for my $i ( 0 .. $#{ $q->{where} // [] } ) {
        my $filter = $q->{where}[$i];
        my ( $kind, @inner ) = ref($filter) eq 'ARRAY' ? @$filter : $filter->{field} ? '' : ( 'and', $filter->{any} // $filter->{all} );
        my @less = $kind eq 'not' ? $inner[0] : $kind =~ /\A(?:and|or)\z/ ? @{ $inner[0] } : ();
        for my $less (@less) { my @where = @{ $q->{where} }; $where[$i] = $less; push @smaller, { %$q, where => \@where } }
    }
    return @smaller;
}

# --- A run: requests of one scenario on worlds that are filled already.

# Makes the smallest request that still differs of one that does.
sub smallest {
    my ( $words, $answers, $q, @found ) = @_;
    my $tries = 0;
  SMALLER: while ( $tries < 80 ) {
        for my $less ( map { TwoWorlds::mark( $words, {%$_} ) } smaller($q) ) {
            last SMALLER if ++$tries > 80;
            my @less = $answers->($less);
            if ( differ(@less) ) { ( $q, @found ) = ( $less, @less ); next SMALLER }
        }
        last;
    }
    return ( $q, @found );
}

sub differ { my ( $first, @rest ) = @_; return scalar grep { $_ ne $first } @rest }

# The code of an answer that refuses, or undef.
sub refusal {
    my ($answer) = @_;
    return $1 if $answer =~ /\Arefused \["([^"]*)/;
    return $answer =~ /"refused":1/ && $answer =~ /"code":"(\w+)"/ ? $1 : undef;
}

# Every way that a host's own query takes rows from another table, on a table with
# a tenant, with each way that the other query is limited or not.
sub sources {
    my %from = ( table => 'orders', key => 'product_id', value => 'total' );
    return map { my $as = $_; map { { way => 'public', many => 1, select => ['id'], source => { %from, as => $as, limited => $_ } } } qw(engine predicate open) }
      qw(cte subquery lateral recursive union except any all);
}

# Every association path once: as a join, and below "exists" and in a list.
sub each_path {
    my ($words) = @_;
    return map {
        my $path = $_->{path};
        (   { way => 'all', many => 1, select => [ 'id', "$path.id" ] },
            { way => 'all', many => 1, select => ['id'], where => [ [ 'exists', $path ] ] },
            $_->{direct} && $path !~ /\./ ? { way => 'all', many => 1, select => [ 'id', [ 'related_values', $path, 'id' ] ] } : () );
    } grep { !$words->{public} || $_->{shared} } @{ $words->{paths} };
}

# The withheld field of the root and of a joined relation, in each clause of the
# routes that take fields from a caller.
sub withheld {
    my ($near) = @_;
    return map {
        my $field = $_;
        my $wire  = { field => $field, op => 'eq', value => 'x' };
        (   ( map { { way => $_, many => 1, select => [ 'id', $field ] } } qw(query objects bounded_query remote explorer) ),
            ( map { { way => $_, many => 1, select => ['id'], order => [ [ $field, 'asc' ] ] } } qw(query remote explorer) ),
            { way => 'query', many => 1, select => ['id'], where => [ [ 'gt', $field, 's' ] ] },
            ( map { { way => $_, many => 1, select => ['id'], where => [$wire] } } qw(remote explorer) ),
            { way => 'grouped', many => 1, group    => [$field], measures => [ [ 'count', 'id' ] ] },
            { way => 'summary', many => 1, measures => [ [ 'max', $field ] ] },
            { way => 'resource', many => 0, id => 1, select => [ 'id', $field ] },
        );
    } 'secret', defined $near ? "$near.secret" : ();
}

# Whether a request aggregates the withheld field.
sub measured { return scalar grep { $_->[1] =~ /secret\z/ } @{ $_[0]{measures} // [] } }

sub run {
    my ( $scenario, $answers, $requests ) = @_;
    my ( %run, %leaks );
    for my $q (@$requests) {
        my @answers = $answers->($q);
        my $code    = refusal( $answers[0] );
        $run{ defined $code ? 'refused' : 'answered' }++;
        if ( defined $code ) { my $kept = $run{why}{"$q->{way}: $code " . substr $answers[0], 0, 260} //= [ 0, $q ]; $kept->[0]++ }
        next unless differ(@answers);
        ( my $small, @answers ) = smallest( $scenario->{words}, $answers, $q, @answers );
        my $leak = $leaks{ join ' ', $small->{way}, sort grep { !/\A(?:way|many)\z/ } keys %$small } //= [ 0, $small, @answers ];
        $leak->[0]++;
    }
    return { %run, leaks => [ map { $leaks{$_} } sort keys %leaks ] };
}

# Requests are refused for want of a tenant only where there is none, or where a
# query in the request has none.
sub without_reason {
    my ( $scenario, $run ) = @_;
    return if $scenario->{public};
    return grep { my ( undef, $q ) = @{ $run->{why}{$_} }; /missing_tenant_scope|mixed_tenant_scopes|operation_forbidden/ && ( $q->{source}{limited} // '' ) ne 'open' } sort keys %{ $run->{why} };
}

sub show {
    my (@leaks) = @_;
    for my $leak (@leaks) {
        my ( $times, $q, @answers ) = @$leak;
        diag "$times times: " . TwoWorlds::text_of($q), map { "\n    " . substr( $_, 0, 300 ) } @answers;
    }
    return;
}

# A report over all tenants. The rows of a plain list are then those that
# tenant 7 reads and those that tenant 8 reads, also where references are wrong.
sub each_tenant {
    my ( $kind, $dbh ) = @_;
    TwoWorlds::seed($seed);
    my $adapter = Selecto->adapter( $kind => ( dbh => $dbh->[0], temporary_relations => $kind eq 'sqlite' ? 0 : 1 ) );
    my ( %wrong, %seen );
    my %domain = map { ( $_ => Selecto::Domain->parse( TwoWorlds::contract($_) ) ) } qw(orders products);
    my %report = map { ( $_ => Selecto::Domain->parse( { %{ TwoWorlds::contract($_) }, tenants => 'all' } ) ) } qw(orders products);
    my %words  = map { ( $_ => TwoWorlds::vocabulary( $_, {} ) ) } sort keys %domain;
    for my $references (qw(right wrong) x 3) {
        my $rows = TwoWorlds::merged( TwoWorlds::common_rows(7), TwoWorlds::hidden_rows( 8, 8 ) );
        TwoWorlds::fill( $dbh->[0], $kind, $references eq 'right' ? TwoWorlds::with_right_references($rows) : $rows );
        for my $n ( 1 .. $cases ) {
            my $root = $n % 2 ? 'orders' : 'products';
            for my $bridge ( 0, 1 ) {
                my %q = ( way => 'all', many => 1, select => [ 'id', TwoWorlds::field( $words{$root}, $bridge ) ], TwoWorlds::chance(40) ? ( where => [ TwoWorlds::condition( $words{$root} ) ] ) : () );
                my @answers = map { my @scope = $_ ? ( scope => { tenant => $_ } ) : (); TwoWorlds::answer( { domain => ( $_ ? \%domain : \%report )->{$root}, engine => $engine_of->(@scope) }, $adapter, \%q ) } undef, 7, 8;
                next if grep { defined refusal($_) } @answers;
                $seen{$references}++;
                my ( $both, @parts ) = map { JSON::PP->new->utf8->decode($_)->{rows} } @answers;
                next if TwoWorlds::text_of($both) eq TwoWorlds::text_of( [ sort map { @$_ } @parts ] );
                $wrong{$references}{ "$root to " . $q{select}[1] =~ s/\.[^.]+\z//r } //= TwoWorlds::text_of( \%q );
            }
        }
    }
    for my $references (qw(right wrong)) {
        ok $seen{$references} && !$wrong{$references}, "$kind, a report over all tenants, $references references: the rows of each tenant and no others"
          or diag join "\n", map { "$_: $wrong{$references}{$_}" } sort keys %{ $wrong{$references} };
    }
    return;
}

# A table with a tenant column that the domain says nothing about: reads of it are
# not limited. This counts them.
sub undeclared {
    my ( $kind, $dbh ) = @_;
    TwoWorlds::seed($seed);
    my %o        = ( undeclared => 1 );
    my $words    = TwoWorlds::vocabulary( 'products', \%o );
    my %scenario = ( %others, words => $words, engine => $seven, domain => RefusedOnLoad::any( TwoWorlds::contract( 'products', %o ) ) );
    my @adapters = map { Selecto->adapter( $kind => ( dbh => $_, temporary_relations => $kind eq 'sqlite' ? 0 : 1 ) ) } @$dbh;
    TwoWorlds::fill( $dbh->[$_], $kind, world( \%scenario, $_ ) ) for 0 .. $#$dbh;
    my ( $asked, $leaked ) = ( 0, 0 );
    while ( $asked < 2 * $cases ) {
        my $q = TwoWorlds::mark( $words, TwoWorlds::native_request( $words, 'all' ) );
        next if $q->{source} || $q->{member} || TwoWorlds::text_of($q) !~ /tags|own_links/ || TwoWorlds::width( $words, $q ) > 3;
        $asked++;
        $leaked++ if differ( map { TwoWorlds::answer( \%scenario, $_, $q ) } @adapters );
    }
  TODO: {
        local $TODO = 'a table that declares neither a tenant nor that all share it is read without a limit';
        is $leaked, 0, "$kind, undeclared tables: $leaked of $asked requests show rows of another tenant";
    }
    return;
}

my @NATIVE = qw(all all all public public stream bounded twice export);
my %roster = ( 0 => [ \@TwoWorlds::ROUTES ], 1 => [ [ (@NATIVE) x 2 ], \@TwoWorlds::ROUTES ] );
my %size;
$size{ $_->{native} // 1 }++ for @SCENARIOS;
for my $kind ( split ' ', $ENV{SELECTO_TWO_WORLDS_BACKENDS} // 'sqlite postgresql duckdb mysql mariadb' ) {
    my $one = $kind =~ /\A(?:mysql|mariadb)\z/;    # its tables are not temporary
    # Two draws repeat the same unsupported bounded and remote routes for
    # most DuckDB scenarios. Use the larger local sample with the same seed.
    $cases  = $ENV{SELECTO_TWO_WORLDS_CASES} // ( $kind eq 'sqlite' || $kind eq 'duckdb' ? 7 : 2 );
    my @dbh = $one ? InstantOracle::connect_to($kind) // () : map { InstantOracle::connect_to($kind) // () } 1 .. 3;
    next unless @dbh;
    # MySQL and MariaDB also repeat the same unsupported routes. Keep the
    # two original draws and their worlds, then cover the complete weighted
    # route list once per reference side in each group of eligible scenarios.
    my $census = $one && !defined $ENV{SELECTO_TWO_WORLDS_CASES};
    my ( %next, %covered );
    my ( $answered, $all, $part ) = ( 0, 0, 0 );
    for my $listed (@SCENARIOS) {
        my $native = $listed->{native} // 1;
        my $slot   = $next{$native}++;    # stable even with a scenario filter
        next if defined $only && $listed->{name} !~ /$only/;
        TwoWorlds::seed($seed);
        my $scenario = { %others, %$listed };
        my %o        = ( search => $kind, %{ $scenario->{contract} // {} } );
        my $words    = $scenario->{words} = TwoWorlds::vocabulary( $scenario->{root}, \%o );
        $words->{apart}  = $scenario->{apart};
        $words->{public} = $scenario->{public};
        $scenario->{domain} = Selecto::Domain->parse( TwoWorlds::contract( $scenario->{root}, %o ) );
        $scenario->{domain} = $scenario->{domain_of}->( $scenario->{domain} ) if $scenario->{domain_of};
        $scenario->{children} = { map { ( $_ => Selecto::Domain->parse( TwoWorlds::contract( $_, %o, required_filters => undef, two => 0, search => undef ) ) ) } qw(orders products brands deals) };
        my @ways = map { @$_ } @{ $roster{$native} };
        my $draw = sub {
            my ($way) = @_;
            my $new = grep( { $_ eq $way } @TwoWorlds::ROUTES ) ? \&TwoWorlds::routed_request : \&TwoWorlds::native_request;
            my $q   = $new->( $words, $way );
            $q = $new->( $words, $way ) while TwoWorlds::width( $words, $q ) > 3 || ( $o{withheld} // '' ) eq 'closed' && measured($q);
            TwoWorlds::mark( $words, $q );
        };
        my @given = map { $draw->( TwoWorlds::pick(@ways) ) } 1 .. $cases;

        # A world as a real database has it, with references inside a tenant, and one
        # with wrong references as well: each has half of the requests.
        my @worlds = map { world( $scenario, $_ ) } 0 .. 2;
        my $slots = 0;
        my %extra;
        if ($census) {
            my $original = TwoWorlds::text_of( [ \@given, \@worlds ] );
            # Deal each list in its declared order. In particular nested
            # lands on a root with a collection, so it stays a nested draw.
            for my $routes ( @{ $roster{$native} } ) {
                for ( my $i = $slot; $i < @$routes; $i += $size{$native} ) {
                    my $way = $routes->[$i];
                    $slots++;
                    for my $side (qw(right wrong)) {
                        my $q = $draw->($way);
                        # Duplicate group fields turn a pivot into a grouped
                        # query. Keep it too, and still exercise the pivot.
                        while ( $way eq 'pivot' && $q->{way} eq 'grouped' ) {
                            die "could not generate a pivot for $scenario->{name}" if @{ $extra{$side} // [] } >= 32;
                            push @{ $extra{$side} }, $q;
                            $q = $draw->($way);
                        }
                        push @given, $q;
                    }
                }
            }
            is TwoWorlds::text_of( [ [ @given[ 0, 1 ] ], \@worlds ] ), $original,
              "$kind, $scenario->{name}: keeps both original requests and all three worlds";
        }
        my $start  = time;
        for my $references (qw(right wrong)) {
            my @rows = $references eq 'right' ? map { TwoWorlds::with_right_references($_) } @worlds : @worlds;
            my %fill = ( text => $o{text}, search => ( grep { $_ eq $scenario->{root} } qw(products brands buyers) ) ? $scenario->{root} : undef );
            my @adapters = map { Selecto->adapter( $kind => ( dbh => $_, temporary_relations => $one || $kind eq 'sqlite' ? 0 : 1 ) ) } @dbh;
            my @requests = grep { defined } map { $given[ 2 * $_ + ( $references eq 'right' ? 0 : 1 ) ] } 0 .. $#given / 2;
            my @extra = @{ $extra{$references} // [] };
            push @requests, @extra;
            my $answers;
            if ($one) {

                # One database holds one world at a time.
                $answers = sub {
                    my ($q) = @_;
                    return map { TwoWorlds::fill( $dbh[0], $kind, $rows[$_], %fill ); TwoWorlds::answer( $scenario, $adapters[0], $q ) } 0 .. 2;
                };
            }
            else {
                TwoWorlds::fill( $dbh[$_], $kind, $rows[$_], %fill ) for 0 .. 2;
                $answers = sub { my ($q) = @_; return map { TwoWorlds::answer( $scenario, $_, $q ) } @adapters };
            }
            my $name = "$kind, $scenario->{name}, $references references";
            if ( $scenario->{public} && ( $scenario->{native} // 1 ) && ( $scenario->{paths} && $references eq 'right' || $ENV{SELECTO_TWO_WORLDS_CASES} ) ) {
                my $run = run( $scenario, $answers, [ sources() ] );
                ok !@{ $run->{leaks} }, "$name: a source of the host's query on a table with a tenant" or show( @{ $run->{leaks} } );
            }
            if ( $o{withheld} && $references eq 'right' ) {
                my @asked = withheld( $words->{near}[0] );

                # The ways to withhold a field share the clauses: each has a third of them.
                @asked = @asked[ grep { ( $_ + $part ) % 3 == 0 } 0 .. $#asked ] unless $ENV{SELECTO_TWO_WORLDS_CASES};
                $part++;
                my @shown = grep { !defined refusal( TwoWorlds::answer( $scenario, $adapters[0], $_ ) ) } @asked;
                my @closed = $o{withheld} eq 'closed' ? grep { measured($_) } @shown : ();
                @shown = grep { !measured($_) } @shown if @closed;
                ok !@shown, "$name: a withheld field is refused in each clause of each route" or diag join "\n", map { TwoWorlds::text_of($_) } @shown;
                ok !@closed, "$name: nor is it aggregated" if $o{withheld} eq 'closed';
            }
            if ( $references eq 'wrong' && ( $scenario->{native} // 1 ) && ( $scenario->{paths} || $ENV{SELECTO_TWO_WORLDS_CASES} ) ) {
                my $run = run( $scenario, $answers, [ each_path($words) ] );
                ok !@{ $run->{leaks} } && !$run->{refused}, "$name: each association path" or show( @{ $run->{leaks} } ), diag join "\n", sort keys %{ $run->{why} // {} };
            }
            my $run = run( $scenario, $answers, \@requests );
            ok !@{ $run->{leaks} }, "$name: every world gives the same answer (seed $seed)" or show( @{ $run->{leaks} } );
            my @unfounded = without_reason( $scenario, $run );
            ok !@unfounded, "$name: no request is refused for want of a tenant that is given" or diag join "\n", map { "$_   " . TwoWorlds::text_of( $run->{why}{$_}[1] ) } @unfounded;
            my ( $yes, $no ) = map { $_ // 0 } @{$run}{qw(answered refused)};
            if ($census) {
                my $first = $references eq 'right' ? 0 : 1;
                ok $requests[0] == $given[$first] && $yes + $no == 1 + $slots + @extra,
                  "$name: counts the original request and every additional draw";
                push @{ $covered{$native}{$references} }, map { $_->{way} } @requests[ 1 .. $slots ];
            }
            $answered += $yes;
            $all      += $yes + $no;
            cmp_ok $yes, '>=', $no, "$name: most requests are answered" if $yes + $no >= 60;
            next unless $told;
            diag sprintf '%s: %d of %d answered, %d s', $name, $yes, $yes + $no, time - $start;
            diag sprintf( '  %5d %s   %s', $run->{why}{$_}[0], $_, substr TwoWorlds::text_of( $run->{why}{$_}[1] ), 0, 240 ) for sort { $run->{why}{$b}[0] <=> $run->{why}{$a}[0] } keys %{ $run->{why} };
        }
    }
    if ( $census && !defined $only ) {
        for my $native ( 0, 1 ) {
            my $group = $native ? 'native and routed' : 'routed only';
            for my $side (qw(right wrong)) {
                is_deeply [ sort @{ $covered{$native}{$side} } ], [ sort map { @$_ } @{ $roster{$native} } ],
                  "$kind, $group, $side references: every weighted route slot exactly once";
            }
        }
    }
    each_tenant( $kind, \@dbh ) if !$one && ( !defined $only || 'a report over all tenants' =~ /$only/ );
    cmp_ok $answered, ">", $all / 2, "$kind: most requests are answered" if $all;
    diag "$kind: $answered of $all answered" if $told;
    $_->disconnect for @dbh;
}

done_testing;
