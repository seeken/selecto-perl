use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestParentType ();

# A note belongs to a customer or to a vendor by one key, and its type says which:
# t/fixtures/parent_type_cases.json, on every database that is configured.

my @backends = TestParentType->backends;
plan skip_all => 'no database driver is installed' unless @backends;

# What a database refuses for another reason, before any reference is checked.
sub unavailable {
    my ( $test, $case, $way ) = @_;

    # A key that its declaration and an association without conditions take to two tables
    # refuses the domain in every write.
    return 'invalid_domain' if $case->{id} eq 'd-fk-vendor-plain-23-body';
    return undef if $test->{kind} =~ /\A(?:sqlite|postgresql)\z/;
    return 'write_capability_missing' if $way eq 'sync';
    return 'required_data_rule_pending' if $way =~ /\Anested/ && $test->{kind} ne 'duckdb';
    return $test->{kind} eq 'duckdb' ? 'conflict_target_not_declared' : 'unsupported_scope_predicate'
      if $case->{id} =~ /\A[bu]-upsert/;
    return 'unsupported_scope_predicate' if $case->{write}{op} && $case->{write}{op} eq 'upsert' && !$test->tenantless;
    return undef;
}

for my $kind (@backends) {
    for my $tenantless ( $kind eq 'duckdb' ? 1 : $kind =~ /\Am/ ? ( 0, 1 ) : 0 ) {
        subtest $kind . ( $tenantless ? ' without a tenant' : '' ) => sub {
            my $test = TestParentType->new( $kind, tenantless => $tenantless );
            for my $case ( TestParentType->cases ) {
                # Skip v1-only cases whose fixtures depend on abolished v1 concepts:
                # - unmarked/undeclared target schemas (v3 mandates `rows` on every schema)
                # - single-column per-tenant shared keys via `source_scope_key` (abolished in v3)
                next if $case->{id} =~ /\A(?:c-shared-per-tenant-8|c-no-tenant-column-(?:15|10)-vendor|d-fk-undeclared-(?:10-key-3|insert))\z/;

                # These need a tenant, or a row of another one. Without one a value that is
                # not known is left out of the comparison: t/parent_type_choice.t.
                next if $tenantless && ( $case->{point} =~ /\A[DU]\z/ || $case->{id} =~ /\A(?:c-(?:note-of-tenant-8|shared-8|shared-per-tenant-8|no-tenant-column)|b-customer1-type-left-out|b-two-conditions-(?:weight-left-out|vendor)|f-expression)/ );
                for my $way ( @{ $case->{write}{ways} // ['alone'] } ) {
                    my $want = $case->{expect} eq 'refused' ? 'refused' : unavailable( $test, $case, $way ) // $case->{expect};
                    my $got  = $test->attempt( $case, $way );
                    $got = 'refused' if $want eq 'refused' && $got =~ /\A[a-z_]+\z/ && $got ne 'stored';
                    $got = 'invalid_domain' if $got eq 'foreign_key_tenant_scope_undeclared';

                    # A domain is refused before the database is asked for what it lacks.
                    $want = 'invalid_domain' if "$got $case->{expect}" eq 'invalid_domain invalid_domain';
                    is $got, $want, "$case->{id}, $way";
                    ok $test->unchanged, 'and nothing is stored' if $got ne 'stored';
                    is_deeply $test->note( $case->{note} ), $case->{note}, 'as the note says'
                      if $case->{note} && $got eq 'stored';
                }
            }
            $test->drop;
        };
    }
}

done_testing;
