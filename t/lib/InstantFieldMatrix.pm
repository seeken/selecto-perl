package InstantFieldMatrix;
use 5.034;
use strict;
use warnings;
use Selecto;
our @FIELDS = qw(aware epoch naive local_at day_on naive_instant coalesced_instant);
sub domain {
    return Selecto::Domain->parse({schema_version => 1, name => 'instant field pairs',
        source => {source_table => 'instant_field_pairs', primary_key => 'id',
            fields => ['id', @FIELDS, qw(aware_peer epoch_peer naive_peer)], columns => {
                aware_peer => {type => 'utc_datetime'}, epoch_peer => {type => 'epoch_datetime'},
                naive_peer => {type => 'utc_datetime', storage => 'naive_utc'},
                id => {type => 'integer'}, aware => {type => 'utc_datetime'},
                epoch => {type => 'epoch_datetime'}, naive => {type => 'utc_datetime', storage => 'naive_utc'},
                local_at => {type => 'datetime'}, day_on => {type => 'date'},
                naive_instant => {type => 'utc_datetime', computed => {kind => 'expression',
                    expression => ['cast', ['field', 'naive'], 'utc_datetime']}},
                coalesced_instant => {type => 'utc_datetime', computed => {kind => 'expression',
                    expression => ['coalesce', ['field', 'aware'], ['cast', ['field', 'naive'], 'utc_datetime']]}}
            }}});
}
sub setup {
    my ($backend, $dbh) = @_;
    $dbh->do(q{SET TIME ZONE 'America/Chicago'}) if $backend ne 'sqlite';
    my ($aware, $naive, $date) = $backend eq 'sqlite' ? ('TEXT', 'TEXT', 'TEXT') : ('TIMESTAMPTZ', 'TIMESTAMP', 'DATE');
    $dbh->do("CREATE TEMP TABLE instant_field_pairs(id INTEGER, aware $aware, epoch BIGINT, naive $naive, local_at $naive, day_on $date, aware_peer $aware, epoch_peer BIGINT, naive_peer $naive)");
    my $suffix = $backend eq 'sqlite' ? '' : '+00';
    $dbh->do('INSERT INTO instant_field_pairs(id,aware,epoch,naive,local_at,day_on) VALUES(?,?,?,?,?,?)', undef, @$_) for
        [1, "2026-12-01 00:00:00$suffix", 1796083200, '2026-12-01 00:00:00', '2026-12-01 08:00:00', '2026-12-01'],
        [2, "2026-12-01 05:00:00$suffix", 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-01'],
        [3, "2026-12-01 10:00:00$suffix", 1796119200, '2026-12-01 10:00:00', '2026-12-01 08:00:00', '2026-12-01'],
        [4, "2026-12-01 00:00:01$suffix", 1796083201, '2026-12-01 00:00:01', '2026-12-01 08:00:00', '2026-12-01'],
        [5, undef, undef, undef, undef, undef],
        [6, undef, 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-02'];
    $dbh->do(q{UPDATE instant_field_pairs SET aware_peer=aware, epoch_peer=epoch, naive_peer=naive});
    # Equivalent instants can have different accepted SQLite text spellings.
    # Include unequal instants too: raw lexicographic order reverses row 7.
    if ($backend eq 'sqlite') {
        $dbh->do('INSERT INTO instant_field_pairs VALUES(?,?,?,?,?,?,?,?,?)', undef, @$_) for
            [7, '2026-12-01 06:00:00', 1796104800, '2026-12-01 06:00:00', '2026-12-01 08:00:00', '2026-12-01', '2026-12-01T05:00:00+00:00', 1796104800, '2026-12-01 06:00:00'],
            [8, '2026-12-01T05:00:00Z', 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-01', '2026-12-01 05:00:00', 1796101200, '2026-12-01 05:00:00'],
            [9, '2026-12-01 05:00:00', 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-01', '2026-12-01T06:00:00+01:00', 1796101200, '2026-12-01 05:00:00'];
    }
}
sub predicate {
    my ($left, $op, $right, $high) = @_;
    my $x = 'Selecto::Expression';
    return $op eq 'between'
      ? $x->new('between', $x->field($left), $x->field($right), $x->field($high // $right))
      : $x->$op($left, $x->field($right));
}
sub between_cases {
    my $x = 'Selecto::Expression';
    my $literal = $x->literal('2026-11-30T00:00:00Z');
    return (
        ['aware BETWEEN lit AND local_at', $x->field('aware'), $literal, $x->field('local_at')],
        ['lit BETWEEN aware AND epoch', $x->literal('2026-12-01T00:00:00Z'), $x->field('aware'), $x->field('epoch')],
        ['aware BETWEEN lit AND epoch', $x->field('aware'), $literal, $x->field('epoch')],
        ['aware BETWEEN epoch AND lit', $x->field('aware'), $x->field('epoch'), $x->literal('2026-12-02T00:00:00Z')],
        ['aware BETWEEN lit AND aware_peer', $x->field('aware'), $literal, $x->field('aware_peer')],
    );
}
# Frozen selection SQL from main b6f508b. This oracle does not call the
# comparison compiler; it also preserves main's authored computed semantics.
sub rendered_operand {
    my ($backend, $field, $zone, $params) = @_;
    my $quote = $backend =~ /mysql|mariadb/ ? '`' : '';    # the others write plain names bare
    my $column = sub { "$quote" . 's0' . "$quote.$quote$_[0]$quote" };
    my $param = sub { push @$params, $zone; return $backend =~ /postgresql|duckdb/ ? '$' . scalar(@$params) : '?' };
    if (ref($field)) {
        if ($field->kind eq 'literal') {
            push @$params, $field->arguments->[0];
            return $backend =~ /postgresql|duckdb/ ? '$' . scalar(@$params) : '?';
        }
        $field = $field->arguments->[0];
    }
    my $sql = $column->($field);
    $field =~ s/_peer\z//;
    return $sql if $field eq 'local_at' || $field eq 'day_on';
    if ($field eq 'naive_instant') {
        return '(CAST(' . rendered_operand($backend, 'naive', $zone, $params)
          . ' AS ' . ($backend eq 'sqlite' ? 'TEXT' : 'TIMESTAMPTZ') . '))';
    }
    if ($field eq 'coalesced_instant') {
        my $aware = rendered_operand($backend, 'aware', $zone, $params);
        my $naive = rendered_operand($backend, 'naive_instant', $zone, $params);
        return "(COALESCE($aware, " . substr($naive, 1, -1) . '))';
    }
    if ($backend eq 'sqlite') {
        return $field eq 'epoch' ? "DATETIME($sql, 'unixepoch')" : "DATETIME($sql)";
    }
    if ($backend =~ /mysql|mariadb/) {
        return $field eq 'epoch' ? "FROM_UNIXTIME($sql)" : $sql;
    }
    $sql = "TO_TIMESTAMP($sql)" if $field eq 'epoch';
    $sql = "($sql AT TIME ZONE 'UTC')" if $field eq 'naive';
    return "($sql AT TIME ZONE " . $param->() . ')';
}
sub oracle {
    my ($backend, $left, $op, $right, $zone, $high) = @_;
    my @params;
    my $lhs = rendered_operand($backend, $left, $zone, \@params);
    my $rhs = rendered_operand($backend, $right, $zone, \@params);
    my $operator = {eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<='}->{$op};
    my $where = $op eq 'between'
      ? "$lhs BETWEEN $rhs AND " . rendered_operand($backend, $high // $right, $zone, \@params)
      : "$lhs $operator $rhs";
    return ($where, \@params);
}
1;
