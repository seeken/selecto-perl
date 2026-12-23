package Selecto::ReadScope;

use 5.034;
use strict;
use warnings;
use Selecto::DieScope ();

# An adapter carries the clock and the compiler state of the read it serves,
# and that clock is only a placeholder while the read is being checked. Host
# code called meanwhile (a member builder, a telemetry observer) may run reads
# of its own on the adapter. Each of those starts with none of this state and
# takes its own clock.

# The adapters serving reads on this call stack: [adapter, enclosing frame].
our $READ;

# The source budget is not here: it stops builders that compile themselves. Nor
# are the expanded sources, which depend on no clock: a query that a builder
# compiles and then returns is expanded, and charged, once. Nor are the
# compiling engine and its limits: host code that compiles on the adapter
# directly keeps the outer engine's tenant scope, and a read through an engine
# sets its own.
my @STATE = map { "_selecto_$_" }
  qw(read_clock clock_probe clock_preflight relation_sink recursion_sink
  as_of cache_top enclosing statement_limits beside instant_selection
  admitted_query admitted_size driver_values compile_cache
  compile_cache_size);

# Whatever sets the state of a read makes this frame current first:
#   local $Selecto::ReadScope::READ = Selecto::ReadScope::frame($adapter);
sub frame { return [ $_[0], $READ ] }

# Calls host code outside every read in progress.
sub host {
    return &Selecto::DieScope::host unless $READ;
    my ( $adapter, $outer ) = @$READ;
    local $READ = $outer;

    # Once the read in progress has a clock, reads inside it are checked on its
    # source budget, not on one of their own: builders could nest without end.
    my $clock = $adapter->{_selecto_read_clock} // {};
    local $adapter->{_selecto_nested_budget} =
      $adapter->{_selecto_nested_budget} || defined $clock->{today};
    local @{$adapter}{@STATE};
    return host(@_);
}

1;
