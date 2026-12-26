use 5.034;
use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use JSON::PP ();
use DBI      ();
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();
use Selecto::PostgreSQL ();
use Selecto::Query      ();
use Selecto::SQLite     ();

# A query of the host never compares or joins rows of two tenants.

my $E = 'Selecto::Expression';
open my $handle, '<:raw', "$Bin/fixtures/query_tenant_pair_cases.json" or die $!;
my $contract = JSON::PP->new->utf8->decode( do { local $/; <$handle> } );
close $handle;
my $json = JSON::PP->new->canonical->allow_nonref;

sub limited {
    my ( $world, $name, $host ) = @_;
    my $domain = Selecto::Domain->parse( $world->{domains}{$name} );
    return $domain if $host eq 'none' || !defined $world->{domains}{$name}{source}{tenant_field};
    my @tenants = @{ $world->{tenants} };
    return $domain->with_required_predicate( $E->in( 'tenant_id', $host eq 'two' ? @tenants : $tenants[0] ) );
}

sub child {
    my ( $world, $nested, $host ) = @_;
    $host = $nested->{host} // $host;
    my $domain = limited( $world, $nested->{source}, $host );
    my @total;
    if ( my $total = $nested->{total} ) { my ( $f, $field ) = @$total; @total = ( $E->$f($field)->as($field) ) }
    my $query = Selecto::Query->new->select( @{ $nested->{select} // [] }, @total );
    my $where = $nested->{where} // {};
    $query = $query->where( $E->eq( $_, $where->{$_} ) ) for sort keys %$where;
    $query = nest( $world, $query, $nested->{nested}, $host ) if $nested->{nested};
    $query = $query->group_by( @{ $nested->{group} } ) if $nested->{group};
    return ( $domain, $query );
}

sub nest {
    my ( $world, $query, $nested, $host ) = @_;
    return $query->with_member( $nested->{member} ) if $nested->{member};
    my ( $domain, $child ) = child( $world, $nested, $host );
    my $form    = $nested->{form};
    my %on      = %{ $nested->{on} // {} };
    my @columns = ( columns => [ @{ $nested->{select} // [] }, $nested->{total} ? $nested->{total}[1] : () ] );
    my $type    = $nested->{type} // 'left';
    my $name    = $nested->{as} // 'nested';
    if ( $form eq 'any' || $form eq 'all' ) {
        my $compare = "compare_$form";
        return $query->where( $E->$compare( $nested->{op}, $nested->{field}, $domain, $child ) );
    }
    if ( $form eq 'cte' ) {
        my ($outer) = keys %on;
        return $query->with_cte( $name => $domain, $child, @columns,
            join => { owner_key => $outer, related_key => $on{$outer}, type => $type } );
    }
    if ( $form eq 'recursive' ) {

        # step has the fields of a recursive step with those of the row before it.
        my ($outer) = keys %on;
        my ($own)   = keys %{ $nested->{step} };
        my ( undef, $step ) = child( $world, { map { $_ => $nested->{$_} } qw(source select) }, $host );
        return $query->with_recursive_cte( $name => $domain, $child, $step, @columns, max_depth => 5,
            join           => { owner_key => $outer, related_key => $on{$outer}, type => $type },
            recursive_join => { owner_key => $own, related_key => $nested->{step}{$own}, type => 'inner' } );
    }
    return $query->subquery_join( $name => $domain, $child, @columns, type => $type,
        on => [ map { { left => $_, right => $on{$_} } } sort keys %on ] )
      if $form eq 'subquery';
    return $query->lateral_join( $name => $domain, $child, @columns, type => $type,
        %on ? ( correlations => { reverse %on } ) : () )
      if $form eq 'lateral';
    return $query->$form( $domain, $child );
}

sub plain {
    my ($rows) = @_;
    return [ map { [ map { !defined || /[^0-9.]/ ? $_ : 0 + $_ } @$_ ] } @$rows ];
}

for my $name (qw(numbers text)) {
    my $world = $contract->{worlds}{$name};
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    $dbh->do($_) for @{ $world->{setup} };
    my $index = -1;
    for my $case ( @{ $contract->{cases} } ) {
        $index++;
        my $nested = $case->{nested};

        # A query stands in no other condition here, and names no field of the outer
        # one. A lateral names those of its root only.
        next if $nested->{form} eq 'in' || $nested->{form} eq 'exists' || $nested->{form} eq 'any' && $nested->{on}
          || grep { /\./ } keys %{ $nested->{on} // {} };

        # SQLite has none of these; whether the statement is made says enough.
        my $compile_only;
        for ( my $n = $nested ; $n ; $n = $n->{nested} ) { $compile_only ||= $n->{form} =~ /\A(?:any|all|lateral)\z/ }
        my $rows         = eval {
            my $engine = Selecto::Engine->new(
                domain  => limited( $world, $case->{root}, $case->{host} ),
                adapter => $compile_only ? Selecto::PostgreSQL->new( dbh => $dbh ) : Selecto::SQLite->new( dbh => $dbh ),
                $case->{host} eq 'engine' ? ( scope => { tenant => $world->{tenants}[0] } ) : ()
            );
            my @select = ( @{ $case->{select} },
                $nested->{show} ? $E->field( ( $nested->{member} // 'nested' ) . ".$nested->{show}" )->as('shown') : () );
            my $set   = $nested->{form} =~ /\A(?:union|intersect|except)\z/;
            my $query = $set ? $engine->query->select(@select) : $engine->query;
            $query = nest( $world, $query, $_, $case->{host} ) for $nested, $case->{beside} // ();
            $query = $query->select(@select) if !$set;
            $compile_only ? ( $engine->compile($query) && 1 ) : plain( $engine->all($query)->{rows} );
        };
        my $error   = $@;
        my $refused = ref($error) && $error->can('code') && $error->code eq 'missing_tenant_scope';
        my $label   = "$name, $index $case->{host} $nested->{form}: $case->{note}";
        if ( $case->{code} || grep { $_ eq 'perl' } @{ $case->{refused_in} // [] } ) { ok( $refused, $label ) or diag( $json->encode( ref $rows ? $rows : "$error" ) ) }
        elsif ($compile_only) { ok( $rows, $label ) or diag("$error") }
        else {

            # $0 and $1 are the two tenants.
            my @want = map { [ map { defined && /\A\$([01])\z/ ? $world->{tenants}[$1] : $_ } @$_ ] } @{ $case->{rows} };
            my ( $got, $want ) = map { [ sort map { $json->encode($_) } @{ $_ // [] } ] } $rows, \@want;
            is_deeply( $got, $want, $label ) or diag("$error");
        }
    }
}

# A tenant with tables of its own has them on both sides of a named query.
{
    my $world = $contract->{worlds}{numbers};
    my $dbh   = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 } );
    for my $form (qw(cte subquery)) {
        my $engine = Selecto::Engine->new(
            domain  => limited( $world, 'orders', 'none' ),
            scope   => { tenant => 7 },
            adapter => Selecto::PostgreSQL->new( dbh => $dbh )
        )->with_read_context( { tenant_id => 7, prefix => 'tenant_a' } );
        my $member = "lines_other_$form";
        my $sql = eval { $engine->compile( $engine->query->with_member($member)->select( 'id', "$member.n" ) )->sql } // "$@";
        like( $sql, qr/tenant_a"?\."?lines/, "a schema of the tenant, $form" );
    }
}
done_testing;
