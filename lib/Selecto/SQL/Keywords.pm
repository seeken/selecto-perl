package Selecto::SQL::Keywords;

use 5.034;
use strict;
use warnings;

# Every keyword, reserved or not, of PostgreSQL 18, DuckDB 2.0.1 and SQLite
# 3.54, lowercase. A plain name in this list is quoted on all three.
our %WORDS = map { ( $_ => 1 ) } qw(
  abort absent absolute access action add admin after aggregate all also
  alter always analyse analyze and anti any approx array as asc asensitive
  asof assertion assignment asymmetric at atomic attach attribute
  authorization autoincrement backward before begin between bigint binary
  bit boolean both breadth by cache call called cascade cascaded case cast
  catalog centuries century chain char character characteristics check
  checkpoint class close cluster coalesce collate collation column columns
  comment comments commit committed compression concurrently conditional
  configuration conflict connect connection constraint constraints content
  continue conversion copy cost create cross csv cube current
  current_catalog current_date current_role current_schema current_time
  current_timestamp current_user cursor cycle data database day days
  deallocate dec decade decades decimal declare default defaults
  deferrable deferred definer delete delimiter delimiters depends depth
  desc describe destroy detach dictionary disable discard disconnect
  distance distinct do document domain double drop each else empty enable
  encoding encrypted end enforced enum error escape event exact except
  exclude excluding exclusive execute exists explain export export_state
  expression extension extensions external extract fail false family fetch
  filter finalize first float following for force foreign format forward
  freeze from full function functions generated glob global grant granted
  greatest group grouping grouping_id groups handler having header hold
  hour hours identity if ignore ilike immediate immutable implicit import
  in include including increment indent index indexed indexes inherit
  inherits initially inline inner inout input insensitive insert install
  instead int integer intersect interval into invoker is isnull isolation
  join json json_array json_arrayagg json_exists json_object
  json_objectagg json_query json_scalar json_serialize json_table
  json_value keep key keys label lambda language large last lateral
  leading leakproof least left level like limit listen load local
  localtime localtimestamp location lock locked logged macro map mapping
  match matched materialized maxvalue merge merge_action method
  microsecond microseconds millennia millennium millisecond milliseconds
  minute minutes minvalue mode month months move name names national
  natural nchar nearest nested new next nfc nfd nfkc nfkd no none
  normalize normalized not nothing notify notnull nowait null nullif nulls
  numeric object objects of off offset oids old omit on only operator
  option options or order ordinality others out outer over overlaps
  overlay overriding owned owner parallel parameter parser partial
  partition partitioned passing password path percent period persistent
  pivot pivot_longer pivot_wider placing plan plans policy position
  positional pragma preceding precision prepare prepared preserve primary
  prior privileges procedural procedure procedures program publication
  qualify quarter quarters query quote quotes raise range read real
  reassign recheck recursive ref references referencing refresh regexp
  register reindex relative release rename repeatable replace replica
  reset resource resources respect restart restrict return returning
  returns revoke right role rollback rollup routine routines row rows rule
  sample savepoint scalar schema schemas scope scroll search second
  seconds secret secure security select semi sequence sequences
  serializable server session session_user set setof sets share show
  similar similarity simple skip smallint snapshot some sorted source sql
  stable standalone start statement statistics stdin stdout storage stored
  strict string strip struct subscription substring summarize support
  symmetric sysid system system_user table tables tablesample tablespace
  target temp template temporary text then ties time timestamp to trailing
  transaction transform treat trigger trim true truncate trusted try_cast
  tuple type types uescape unbounded uncommitted unconditional unencrypted
  union unique unknown unlisten unlogged unpack unpivot until update use
  user using vacuum valid validate validator value values varchar variable
  variadic varying verbose version view views virtual volatile week weeks
  when where whitespace window with within without work wrapper write xml
  xmlattributes xmlconcat xmlelement xmlexists xmlforest xmlnamespaces
  xmlparse xmlpi xmlroot xmlserialize xmltable year years yes zone
);

1;

__END__

=head1 NAME

Selecto::SQL::Keywords - SQL keywords that a bare name must not be

=head1 DESCRIPTION

C<%Selecto::SQL::Keywords::WORDS> holds the keywords of PostgreSQL, DuckDB and
SQLite. The bundled dialects for those databases write a lowercase ASCII name
bare only when it is not one of them.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto::SQL>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
