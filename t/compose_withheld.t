use 5.034;
use strict;
use warnings;
use FindBin  qw($Bin);
use JSON::PP ();
use Test::More;
use Selecto;
use Selecto::Domain::DSL;

# Composing keeps every name that a layer before withheld. The cases hold for
# every runtime.
open my $file, '<', "$Bin/fixtures/compose_withheld.json" or die $!;
my $CASES = JSON::PP->new->utf8->decode( do { local $/; <$file> } );

sub withheld {
    my ($domain) = @_;
    return [ grep { !$domain->field_is_public($_) } @{ $CASES->{fields} } ];
}

for my $case ( @{ $CASES->{cases} } ) {
    my $domain =
      Selecto::Domain->compose( $CASES->{base}, @{ $case->{overlays} } );
    is_deeply [ sort @{ withheld($domain) } ], [ sort @{ $case->{withheld} } ],
      $case->{name};
    my $schemas = $domain->contract->{schemas};
    is_deeply $schemas->{$_}{redact_fields}, $case->{lists}{$_},
      "$case->{name}: the list of $_"
      for sort keys %{ $case->{lists} // {} };
}

for my $case ( @{ $CASES->{cases} } ) {
    my $schemas = Selecto::Domain->compose_identity( $CASES->{base},
        $case->{overlays} )->{normalized}{domain}{schemas};
    is_deeply $schemas->{$_}{redact_fields}, $case->{lists}{$_},
      "$case->{name}: the list of $_ in the identity"
      for sort keys %{ $case->{lists} // {} };
}

my $overlay = Selecto::Domain::DSL->new->source_redact_fields('note')
  ->source( redact_fields => ['total'] );
is_deeply $overlay->overlay->{source}{redact_fields}, [qw(note total)],
  'source() adds to the names the overlay lists already';
is_deeply withheld(
    scalar Selecto::Domain->compose( $CASES->{base}, $overlay ) ),
  [qw(total cost note owner.phone owner.ssn)],
  'and the domain withholds them all';

done_testing;
