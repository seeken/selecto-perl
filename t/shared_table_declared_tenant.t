use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Domain ();

# In Domain v3, every table declares its `rows` boundary (`shared`, `owned`, or `{ tenant => col }`).
# Two parts of a domain naming the same physical table cannot disagree about `rows` (`rows_disagree`),
# a shared table cannot associate with or refer to a tenant table (`shared_to_tenant`), and ownership
# boundaries cannot contradict each other (`ownership_contradiction`).

my $T = JSON::PP::true;

sub relation {
    my ( $table, %o ) = @_;
    my @columns = qw(id tenant_id parent_id label);
    my $rows = $o{rows} // ( $o{tenant} ? { tenant => 'tenant_id' } : 'shared' );
    return {
        source_table => $table,
        primary_key  => 'id',
        rows         => $rows,
        field_order  => \@columns,
        ( $o{to} ? ( associations => $o{to} ) : () ),
        columns => {
            map {
                ( $_ => {
                    type => $_ eq 'label' ? 'string' : 'integer',
                    ( $_ eq 'label' && $o{writable} ? ( write => ['update'] ) : () ),
                    ( $_ eq 'parent_id' && $o{refers_to} ? ( refers_to => $o{refers_to} ) : () ),
                } )
            } @columns,
        },
    };
}

sub assoc {
    my ( $schema, %o ) = @_;
    return {
        to          => $schema,
        on          => { parent_id => 'id' },
        join        => 'left',
        cardinality => 'one',
        %o,
    };
}

sub domain {
    my (%o) = @_;
    return {
        schema_version => 3,
        name           => 'Rates',
        source         => relation( $o{table} // 'rates', rows => $o{rows}, tenant => $o{tenant}, to => $o{to}, writable => 1, refers_to => $o{refers_to} ),
        ( $o{schemas} ? ( schemas => $o{schemas} ) : () ),
        writes => { update => {} },
    };
}

sub refusal {
    my ($code) = @_;
    return undef if eval { $code->(); 1 };
    my $e = $@;
    die $e unless blessed($e) && $e->isa('Selecto::Error');
    return $e;
}

my %rates_tenant = ( rates => relation( 'rates', tenant => 1 ) );
my %rates_shared = ( rates => relation('rates') );

# 1. Two parts naming the same physical table cannot disagree on `rows`.
my %DISAGREE = (
    'shared source vs tenant schema of same table' => [
        domain( schemas => \%rates_tenant ),
        domain( schemas => \%rates_shared ),
    ],
    'two schemas of same table with different rows' => [
        domain( schemas => { a => relation('rates'), b => relation( 'rates', tenant => 1 ) } ),
        domain( schemas => { a => relation('rates'), b => relation( 'other', tenant => 1 ) } ),
    ],
    'tenant source vs shared schema of same table' => [
        domain( tenant => 1, schemas => \%rates_shared ),
        domain( tenant => 1, schemas => \%rates_tenant ),
    ],
    'case-insensitive table name disagreement' => [
        domain( schemas => { r => relation( 'Rates', tenant => 1 ) } ),
        domain( schemas => { r => relation( 'Other', tenant => 1 ) } ),
    ],
);

for my $name ( sort keys %DISAGREE ) {
    my ( $bad, $good ) = @{ $DISAGREE{$name} };
    my $err = refusal( sub { Selecto::Domain->parse($bad) } );
    is( $err && $err->code, 'invalid_domain', "$name: refused" );
    like( $err && $err->message, qr/\brows_disagree\b/, "$name: reports rows_disagree" );
    is( refusal( sub { Selecto::Domain->parse($good) } ), undef, "$name: loads without contradiction" );
}

# 2. A shared table cannot associate with or refer to a tenant-scoped table.
my %SHARED_TO_TENANT = (
    'shared source associating to tenant schema' => [
        domain( schemas => { regions => relation( 'regions', tenant => 1 ) }, to => { region => assoc('regions') } ),
        domain( schemas => { regions => relation('regions') },               to => { region => assoc('regions') } ),
    ],
    'shared source column refers_to tenant schema' => [
        domain( schemas => { regions => relation( 'regions', tenant => 1 ) }, refers_to => 'regions' ),
        domain( schemas => { regions => relation('regions') },                refers_to => 'regions' ),
    ],
);

for my $name ( sort keys %SHARED_TO_TENANT ) {
    my ( $bad, $good ) = @{ $SHARED_TO_TENANT{$name} };
    my $err = refusal( sub { Selecto::Domain->parse($bad) } );
    is( $err && $err->code, 'invalid_domain', "$name: refused" );
    like( $err && $err->message, qr/\bshared_to_tenant\b/, "$name: reports shared_to_tenant" );
    is( refusal( sub { Selecto::Domain->parse($good) } ), undef, "$name: loads when target is shared" );
}

# 3. Ownership contradictions between shared and tenant/owned rows.
{
    my $shared_owns_owned = domain(
        schemas => { steps => relation( 'steps', rows => 'owned' ) },
        to      => { steps => { to => 'steps', on => { id => 'parent_id' }, join => 'left', cardinality => 'many', owned => $T, write => ['update'] } },
    );
    my $err = refusal( sub { Selecto::Domain->parse($shared_owns_owned) } );
    is( $err && $err->code, 'invalid_domain', 'shared parent cannot own rows => owned child' );
    like( $err && $err->message, qr/\bownership_contradiction\b/, 'reports ownership_contradiction' );

    my $tenant_owns_shared = domain(
        tenant  => 1,
        schemas => { steps => relation( 'steps', rows => 'shared' ) },
        to      => { steps => { to => 'steps', on => { id => 'parent_id' }, join => 'left', cardinality => 'many', owned => $T, write => ['update'] } },
    );
    $err = refusal( sub { Selecto::Domain->parse($tenant_owns_shared) } );
    is( $err && $err->code, 'invalid_domain', 'tenant parent cannot own rows => shared child' );
    like( $err && $err->message, qr/\bownership_contradiction\b/, 'reports ownership_contradiction' );
}

# 4. Bad table identifier is rejected; check() reports structured findings; round-trip preserves shared.
{
    my $bad_id = refusal( sub { Selecto::Domain->parse( domain( table => 'rates; DROP TABLE rates' ) ) } );
    ok( defined $bad_id, 'malformed table name is refused' );

    my $found = Selecto::Domain->check( $DISAGREE{'shared source vs tenant schema of same table'}[0] );
    ok( !$found->{valid}, 'Selecto::Domain->check finds rows_disagree' );
    ok( ( grep { $_->{code} eq 'rows_disagree' } @{ $found->{errors} } ), 'check reports rows_disagree code' );

    my $valid = Selecto::Domain->parse( domain( schemas => \%rates_shared ) );
    is( $valid->write_shared, 1, 'valid shared domain marks write_shared' );
    my $rt = Selecto::Domain->parse( $valid->as_document );
    is( $rt->write_shared, 1, 'round-trip via as_document preserves write_shared' );
    is( $rt->fingerprint, $valid->fingerprint, 'round-trip preserves fingerprint' );
}

done_testing;
