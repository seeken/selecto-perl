package InstantFieldMatrix;
use 5.034;
use strict;
use warnings;
use Selecto;
use InstantOracle ();
our @FIELDS = qw(aware epoch naive local_at day_on naive_instant coalesced_instant);
sub domain {
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'instant_field_pairs',
        label => 'instant field pairs',
        source => {
            source_table => 'instant_field_pairs',
            rows => 'shared',
            primary_key => 'id',
            field_order => ['id', @FIELDS, qw(aware_peer epoch_peer naive_peer)],
            columns => {
                aware_peer => {
                    type => 'utc_datetime',
                },
                epoch_peer => {
                    type => 'epoch_datetime',
                },
                naive_peer => {
                    type => 'utc_datetime',
                    storage => 'naive_utc',
                },
                id => {
                    type => 'integer',
                },
                aware => {
                    type => 'utc_datetime',
                },
                epoch => {
                    type => 'epoch_datetime',
                },
                naive => {
                    type => 'utc_datetime',
                    storage => 'naive_utc',
                },
                local_at => {
                    type => 'naive_datetime',
                },
                day_on => {
                    type => 'date',
                },
                naive_instant => {
                    type => 'utc_datetime',
                    computed => {kind => 'expression',
                    expression => ['cast', ['field', 'naive'], 'utc_datetime']},
                },
                coalesced_instant => {
                    type => 'utc_datetime',
                    computed => {kind => 'expression',
                    expression => ['coalesce', ['field', 'aware'], ['cast', ['field', 'naive'], 'utc_datetime']]},
                },
            },
        },
    });
}
sub setup {
    my ($backend, $dbh) = @_;
    $dbh->do(q{SET TIME ZONE 'America/Chicago'}) if $backend ne 'sqlite';
    my ($aware, $naive, $date) = $backend eq 'sqlite' ? ('TEXT', 'TEXT', 'TEXT') : ('TIMESTAMPTZ', 'TIMESTAMP', 'DATE');
    $dbh->do("CREATE TEMP TABLE instant_field_pairs(id INTEGER, aware $aware, epoch BIGINT, naive $naive, local_at $naive, day_on $date, aware_peer $aware, epoch_peer BIGINT, naive_peer $naive)");
    $dbh->do('INSERT INTO instant_field_pairs VALUES(?,?,?,?,?,?,?,?,?)', undef, @$_) for rows($backend);
}

sub rows {
    my ($backend) = @_;
    my $suffix = $backend eq 'sqlite' ? '' : '+00';
    my @rows = map { [@$_, @$_[1 .. 3]] } (
        [1, "2026-12-01 00:00:00$suffix", 1796083200, '2026-12-01 00:00:00', '2026-12-01 08:00:00', '2026-12-01'],
        [2, "2026-12-01 05:00:00$suffix", 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-01'],
        [3, "2026-12-01 10:00:00$suffix", 1796119200, '2026-12-01 10:00:00', '2026-12-01 08:00:00', '2026-12-01'],
        [4, "2026-12-01 00:00:01$suffix", 1796083201, '2026-12-01 00:00:01', '2026-12-01 08:00:00', '2026-12-01'],
        [5, undef, undef, undef, undef, undef],
        [6, undef, 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-02'],
    );
    # Equivalent instants can have different accepted SQLite text spellings.
    # Include unequal instants too: raw lexicographic order reverses row 7.
    push @rows,
        [7, '2026-12-01 06:00:00', 1796104800, '2026-12-01 06:00:00', '2026-12-01 08:00:00', '2026-12-01', '2026-12-01T05:00:00+00:00', 1796104800, '2026-12-01 06:00:00'],
        [8, '2026-12-01T05:00:00Z', 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-01', '2026-12-01 05:00:00', 1796101200, '2026-12-01 05:00:00'],
        [9, '2026-12-01 05:00:00', 1796101200, '2026-12-01 05:00:00', '2026-12-01 08:00:00', '2026-12-01', '2026-12-01T06:00:00+01:00', 1796101200, '2026-12-01 05:00:00']
        if $backend eq 'sqlite';
    return @rows;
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
# Where one side is an instant, each side is one: a time or a date without a
# zone is read in $zone. This SQL is written out here, and does not call the
# comparison compiler.
my %WALL = map { $_ => 1 } qw(local_at day_on);

sub is_instant { return grep { ref($_) ? !$WALL{ $_->arguments->[0] } && $_->kind ne 'literal' : !$WALL{$_} } @_; }

sub rendered_operand {
    my ($backend, $field, $zone, $params, $instant) = @_;
    my $quote = $backend =~ /mysql|mariadb/ ? '`' : '';    # the others write plain names bare
    my $numbered = $backend =~ /postgresql|duckdb/;
    if (ref($field)) {
        if ($field->kind eq 'literal') {
            my $text = $field->arguments->[0];
            push @$params, $text =~ s/T/ /r =~ s/Z\z/$numbered ? '+00:00' : ''/er;
            return $numbered ? 'CAST($' . scalar(@$params) . ' AS TIMESTAMPTZ)'
              : $backend eq 'sqlite' ? 'CAST(? AS TEXT)' : 'CAST(? AS DATETIME(6))';
        }
        $field = $field->arguments->[0];
    }
    my $sql = "$quote" . 's0' . "$quote.$quote$field$quote";
    $field =~ s/_peer\z//;
    if ($WALL{$field}) {
        return $sql unless $instant;
        return sqlite_text($sql) if $backend eq 'sqlite';
        return "CAST($sql AS DATETIME(6))" unless $numbered;
        push @$params, $zone;
        my $in_zone = 'AT TIME ZONE $' . scalar(@$params);
        my $local   = "CAST($sql AS TIMESTAMP)";
        return "($local $in_zone)" unless $field eq 'day_on';

        # A date is the first of two midnights.
        return "LEAST(($local $in_zone), ((CAST($local - INTERVAL '1 microsecond' AS TIMESTAMP) $in_zone)"
          . " + INTERVAL '1 microsecond'))";
    }
    # The cast is the author's.
    my $cast = 'CAST(' . stored($backend, 'naive') . ' AS ' . ($backend eq 'sqlite' ? 'TEXT' : 'TIMESTAMPTZ') . ')';
    return "($cast)" if $field eq 'naive_instant';
    return '(COALESCE(' . stored($backend, 'aware') . ", $cast))" if $field eq 'coalesced_instant';
    return stored($backend, $field, $sql);
}

# SQLite: UTC text with the fraction of a second, if there is one.
sub sqlite_text {
    my ($sql) = @_;
    my $zone = "LTRIM(SUBSTR($sql, 20), '.0123456789')";
    return "CASE WHEN SUBSTR($sql, 20, 1) = '.' THEN DATETIME(SUBSTR($sql, 1, 19) || $zone)"
      . " || RTRIM(SUBSTR($sql, 20, LENGTH($sql) - 19 - LENGTH($zone)), '.0') ELSE DATETIME($sql) END";
}

sub sqlite_epoch_text {
    my ($sql) = @_;
    my $whole = "(CAST($sql AS INTEGER) - ($sql < CAST($sql AS INTEGER)))";
    return "CASE WHEN TYPEOF($sql) = 'real' THEN DATETIME($whole, 'unixepoch')"
      . " || RTRIM(SUBSTR(PRINTF('%.6f', $sql - $whole), 2), '.0') ELSE DATETIME($sql, 'unixepoch') END";
}

sub stored {
    my ($backend, $field, $sql) = @_;
    $sql //= $backend =~ /mysql|mariadb/ ? "`s0`.`$field`" : "s0.$field";
    return $field eq 'epoch' ? sqlite_epoch_text($sql) : sqlite_text($sql) if $backend eq 'sqlite';
    return $field eq 'epoch' ? "FROM_UNIXTIME($sql)" : $sql if $backend =~ /mysql|mariadb/;
    return "TO_TIMESTAMP($sql)" if $field eq 'epoch';
    return $field eq 'naive' ? "($sql AT TIME ZONE 'UTC')" : $sql;
}

sub oracle {
    my ($backend, $left, $op, $right, $zone, $high) = @_;
    my @operands = ($left, $right, $op eq 'between' ? $high // $right : ());
    my $instant = is_instant(@operands);
    my @params;
    my ($lhs, @rhs) = map { rendered_operand($backend, $_, $zone, \@params, $instant) } @operands;
    # A value beside columns that are stored alike is bound bare.
    if ($backend =~ /mysql|mariadb/ && !grep { ref && $_->kind ne 'literal' && $_->arguments->[0] !~ /\Aaware/ } @operands) {
        s/\ACAST\(\? AS DATETIME\(6\)\)\z/?/ for $lhs, @rhs;
    }
    my $operator = {eq => '=', ne => '<>', gt => '>', gte => '>=', lt => '<', lte => '<='}->{$op};
    return ($op eq 'between' ? "$lhs BETWEEN $rhs[0] AND $rhs[1]" : "$lhs $operator $rhs[0]", \@params);
}

# The rows that match, worked out from their instants without a database.
sub matching {
    my ($backend, $left, $op, $right, $zone, $high) = @_;
    my @operands = ($left, $right, $op eq 'between' ? $high // $right : ());
    my $read = is_instant(@operands) ? $zone : 'UTC';
    my @columns = qw(id aware epoch naive local_at day_on aware_peer epoch_peer naive_peer);
    my @ids;
    for my $row (rows($backend)) {
        my %row; @row{@columns} = @$row;
        my ($value, @bounds) = map {
            my $name = ref($_) ? $_->arguments->[0] : $_;
            my $held = ref($_) && $_->kind eq 'literal' ? $name
              : $name eq 'naive_instant' ? $row{naive}
              : $name eq 'coalesced_instant' ? $row{aware} // $row{naive} : $row{$name};
            !defined($held) || $held =~ /\A[0-9]+\z/ ? $held
              : InstantOracle::instant($held =~ s/[+]00\z/Z/r, $WALL{$name} ? $read : 'UTC');
        } @operands;
        next if grep { !defined } $value, @bounds;
        push @ids, [$row{id}] if $op eq 'eq' ? $value == $bounds[0] : $op eq 'ne' ? $value != $bounds[0]
          : $op eq 'gt' ? $value > $bounds[0] : $op eq 'gte' ? $value >= $bounds[0]
          : $op eq 'lt' ? $value < $bounds[0] : $op eq 'lte' ? $value <= $bounds[0]
          : $value >= $bounds[0] && $value <= $bounds[1];
    }
    return \@ids;
}
1;
