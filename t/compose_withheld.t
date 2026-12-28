use 5.034;
use strict;
use warnings;
use FindBin  qw($Bin);
use JSON::PP ();
use Test::More;
use Selecto;
use Selecto::Domain::DSL;

# Composing keeps every field that a layer before withheld via hidden or hidden_paths,
# and refuses any overlay that tries to unhide a field.
open my $file, '<', "$Bin/fixtures/compose_withheld.json" or die $!;
my $CASES = JSON::PP->new->utf8->decode( do { local $/; <$file> } );

sub withheld {
    my ($domain) = @_;
    return [ sort grep { !$domain->field_is_public($_) } @{ $CASES->{fields} } ];
}

for my $case ( @{ $CASES->{cases} } ) {
    my $domain = Selecto::Domain->compose( $CASES->{base}, @{ $case->{overlays} } );
    is_deeply withheld($domain), [ sort @{ $case->{withheld} } ], $case->{name};
}

# An overlay cannot unhide a hidden column or remove a hidden_path
ok !eval {
    Selecto::Domain->compose( $CASES->{base}, { source => { columns => { cost => { hidden => undef } } } } );
    1;
}, 'overlay cannot remove hidden from a source column';

my $added_only = Selecto::Domain->compose( $CASES->{base}, { hidden_paths => ['owner.team.title'] } );
ok( !$added_only->field_is_public('owner.phone') && !$added_only->field_is_public('owner.team.title'),
    'overlay hidden_paths unions with base without dropping existing hidden paths' );

my $overlay = Selecto::Domain::DSL->new
  ->source_column( note => { hidden => JSON::PP::true } )
  ->hidden_paths( 'owner.phone', 'owner.team.title' );
is_deeply withheld( scalar Selecto::Domain->compose( $CASES->{base}, $overlay ) ),
  [ sort qw(cost note owner.phone owner.ssn owner.team.title) ],
  'DSL overlay combines column hidden and hidden_paths with base';

done_testing;
