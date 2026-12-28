package TestReadClock;
use 5.034;
use strict;
use warnings;
use DBI ();
use Selecto;

# Queries for the read clock tests, on one synthetic table that has every
# temporal type and joins itself as "peer".
sub connect {
    my ($backend) = @_;
    if ($backend eq 'postgresql') {
        require TestPostgreSQL;
        return TestPostgreSQL->connect;
    }
    return DBI->connect('dbi:DuckDB:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
}

sub setup {
    my ($db) = @_;
    $db->do('CREATE TEMP TABLE pf_clock (id INTEGER PRIMARY KEY, tenant_id INTEGER, peer_id INTEGER, day DATE, naive TIMESTAMP, instant TIMESTAMPTZ, epoch DECIMAL(24,6), doc JSON)');
    $db->do(q{INSERT INTO pf_clock VALUES
      (1,7,2,'2026-03-14','2026-03-14 23:30:00','2026-03-15 05:30:00+00',1773552600,'[{"at":"2026-03-15 05:30:00","n":1}]'),
      (2,7,1,'2026-11-01','2026-11-01 01:30:00','2026-11-01 07:30:00+00',1793518200,'[]'),
      (3,8,1,NULL,NULL,NULL,NULL,NULL)});
    $db->do(q{INSERT INTO pf_clock VALUES (4,7,4,CURRENT_DATE,CURRENT_DATE,CURRENT_DATE,1,NULL)});
    return;
}

# Fields by whether selecting one needs the zone or today.
our %FIELDS = (id => 0, day => 0, naive => 0, code => 0,
    instant => 1, epoch => 1, in_march => 1, age => 1, hours => 0, day_hours => 1, local_day => 1);

sub domain {
    my (%options) = @_;
    my %columns = (id => {type => 'integer'},
        tenant_id => {type => 'integer'}, peer_id => {type => 'integer'},
        day => {type => 'date'}, naive => {type => 'naive_datetime'},
        instant => {type => 'utc_datetime'}, epoch => {type => 'epoch_datetime'},
        code => {type => 'integer', computed => {kind => 'expression', expression => ['coalesce', ['field', 'peer.id'], ['field', 'id']]}},
        doc => {type => 'json'},
        in_march => {type => 'boolean', computed => {kind => 'predicate', expression => ['on', 'instant', '2026-03']}},
        age => {type => 'integer', computed => {kind => 'temporal_delta', from => 'day', to => 'now', unit => 'day'}},
        hours => {type => 'decimal', computed => {kind => 'temporal_delta', from => 'instant', to => 'now', unit => 'hour'}},
        day_hours => {type => 'decimal', computed => {kind => 'temporal_delta', from => 'day', to => 'now', unit => 'hour'}},
        local_day => {type => 'integer', computed => {kind => 'temporal_delta', from => 'naive', to => 'instant', unit => 'day'}});
    my $relation = {
        source_table => 'pf_clock',
        rows => 'shared',
        primary_key => 'id',
        field_order => [sort keys %columns],
        columns => \%columns,
    };
    my @peer = qw(id tenant_id peer_id day naive instant);
    my $rows = $options{tenant} ? { tenant => 'tenant_id' } : 'shared';
    return Selecto::Domain->parse({
        schema_version => 3,
        name => 'Clock_proof',
        label => 'Clock proof',
        source => {
            %$relation,
            rows => $rows,
            associations => {
                peer => {
                    to => 'peer',
                    on => { peer_id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
                followers => {
                    to => 'peer',
                    on => { id => 'peer_id' },
                    join => 'left',
                    cardinality => 'many',
                },
                label => {
                    to => 'label',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
                stored => {
                    to => 'stored',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                },
                pinned => {
                    to => 'peer',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                    where => [ [ 'eq', 'instant', '2026-03-15T05:30:00Z' ] ],
                },
                undated => {
                    to => 'peer',
                    on => { id => 'id' },
                    join => 'left',
                    cardinality => 'one',
                    where => [ [ 'is_null', 'instant' ] ],
                },
            },
        },
        schemas => {
            peer => {
                %$relation,
                rows => $rows,
                field_order => \@peer,
                columns => {
                    map {$_ => $columns{$_}} @peer,
                },
            },
            label => {
                values => [{id => 1, name => 'one', since => '2026-03-15T05:30:00Z'}],
                primary_key => 'id',
                field_order => [qw(id name since)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    name => {
                        type => 'string',
                    },
                    since => {
                        type => 'utc_datetime',
                    },
                },
            },
            stored => {
                %$relation,
                rows => $rows,
                field_order => [qw(id tenant_id instant)],
                columns => {
                    id => {
                        type => 'integer',
                    },
                    tenant_id => {
                        type => 'integer',
                    },
                    instant => {
                        type => 'utc_datetime',
                    },
                },
            },
        },
    });
}

sub engine {
    my ($backend, $db, %options) = @_;
    my $d = delete($options{domain}) // domain();
    return Selecto::Engine->new(domain => $d,
        adapter => Selecto->adapter($backend => dbh => $db, temporary_relations => 1), %options);
}

# [label, query, whether the read must take the clock]
sub cases {
    my ($e) = @_;
    my $x = 'Selecto::Expression';
    my $q = sub {$e->query->select(@_)};
    my $today = $x->date_shortcut('day', 'today');
    my $month = $x->datetime_format('instant', 'month');
    my @child = (on => [{left => 'id', right => 'id'}]);
    my @cases = (
        ['primary key', $q->('id')->where($x->eq('id', 1)), 0],
        ['date and naive time', $q->('id', 'day', 'naive')->order_by('id'), 0],
        ['count', $q->($x->count->as('n')), 0],
        ['period over a date', $q->('id')->where($x->on('day', '2026-03')), 0],
        ['period over a naive time', $q->('id')->where($x->on('naive', '2026-03-14T23')), 0],
        ['period over an instant', $q->('id')->where($x->on('instant', '2026-03')), 1],
        ['period over an epoch', $q->('id')->where($x->on('epoch', '2026-03')), 1],
        ['in list', $q->('id')->where($x->in('id', [1, 2, 3])), 0],
        ['filter only', $q->('id')->where($today), 1],
        ['filter negated in a tree', $q->('id')->where($x->any($x->eq('id', 1), $x->all($x->eq('id', 2), $x->not($today)))), 1],
        ['dated as_of', $q->('id')->as_of('2026-03-15'), 1],
        ['symbolic as_of', $q->('id')->as_of('yesterday'), 1],

        ['join', $q->('id', 'peer.id')->order_by('id'), 0],
        ['joined instant', $q->('id', 'peer.instant')->order_by('id'), 1],
        ['joined filter', $q->('id')->where($x->date_shortcut('peer.day', 'today')), 1],
        ['exists', $q->('id')->where($x->exists('followers', $x->eq('id', 1))), 0],
        ['exists with a clock', $q->('id')->where($x->exists('followers', $today)), 1],
        ['related count', $q->('id', $x->related_count('followers', 'id')->as('n'))->order_by('id'), 0],
        ['related rows with an instant', $q->('id', $x->related_collection('followers', ['id', 'instant'])->as('r'))->order_by('id'), 0],

        # A time without a zone is an instant only in the zone of the read.
        ['related rows filtered by an instant', $q->('id', $x->related_collection('followers', ['id'], filters => [['instant', '2026-03-15 05:30:00']])->as('r'))->order_by('id'), 1],
        ['inline values with an instant', $q->('id', 'label.name')->order_by('id'), 0],

        # In Domain v3, utc_datetime is formatted in the read timezone; explicit Z pins need no clock.
        ['instant under its database type', $q->('id', 'stored.instant')->order_by('id'), 1],
        ['join pinned to an instant', $q->('id', 'pinned.id')->order_by('id'), 0],
        ['join pinned to no instant', $q->('id', 'undated.id')->order_by('id'), 1],
        ['date cast to an instant', $q->($x->value(['cast', ['field', 'day'], 'utc_datetime'])->as('v'))->order_by('id'), 1],

        ['computed value', $q->('id', 'code')->order_by('id'), 0],
        ['computed age', $q->('id', 'age')->order_by('id'), 1],
        ['computed elapsed hours', $q->('id', 'hours')->order_by('id')->as_of('2026-03-15T03:30:00Z'), 1],
        ['computed days between', $q->('id', 'local_day')->order_by('id'), 1],
        ['host expression', $q->($x->value(['add', ['field', 'id'], ['literal', 1]])->as('v'))->order_by('id'), 0],
        ['days between dates', $q->($x->value(['days_between', ['field', 'day'], ['field', 'naive']])->as('v'))->order_by('id'), 0],
        ['host expression with now', $q->($x->value(['days_between', ['field', 'day'], ['current_timestamp']])->as('v'))->order_by('id'), 1],

        ['order expression', $q->('id')->order_by($x->datetime_format('instant', 'day')), 1],
        ['order by a computed age', $q->('id')->order_by('age'), 1],
        ['window order', $q->('id', $x->row_number(order_by => ['id'])->as('n')), 0],
        ['window order with a clock', $q->('id', $x->row_number(order_by => ['age'])->as('n')), 1],
        ['group by an integer', $q->('tenant_id', $x->count->as('n'))->group_by('tenant_id')->order_by('tenant_id'), 0],
        ['group expression', $q->($month->as('m'), $x->count->as('n'))->group_by($month), 1],
        ['group expression not selected', $q->($x->count->as('n'))->group_by($month), 1],
        ['format under its own zone', $q->($x->datetime_format('instant', 'day', timezone => 'Asia/Tokyo')->as('d'))->order_by('id'), 1],
        ['grouping sets', $q->('tenant_id', $x->count->as('n'))->group_by_grouping_sets(['tenant_id'], []), 0],
        ['grouping sets with a clock', $q->($month->as('m'), $x->count->as('n'))->group_by_grouping_sets([$month], []), 1],

        ['set operands', $q->('id')->union_all($q->('id')), 0],
        ['clock in a set operand', $q->('id')->union_all($q->('id')->where($today)), 1],
        ['clock in the last set operand', $q->('id')->union($q->('id'))->except($q->('id')->where($today)), 1],
        ['subquery', $q->('id')->subquery_join('child', $e->domain, $q->('id'), @child), 0],
        ['clock in a subquery', $q->('id')->subquery_join('child', $e->domain, $q->('id')->where($today), @child), 1],
        ['CTE', $q->('id')->with_cte('child', $e->domain, $q->('id'), join => {owner_key => 'id', related_key => 'id'}), 0],
        ['clock in a CTE', $q->('id')->with_cte('child', $e->domain, $q->('id')->where($today), join => {owner_key => 'id', related_key => 'id'}), 1],
        ['retarget', $e->query->where($x->eq('id', 1))->retarget('peer')->select('id'), 0],
        ['clock in a retargeted filter', $e->query->where($today)->retarget('peer')->select('id'), 1],

        ['epoch compared with a number', $q->('id')->where($x->eq('epoch', 1773552600)), 1],
        ['instant compared with an offset time', $q->('id')->where($x->eq('instant', '2026-03-15T05:30:00Z')), 1],
        ['epoch compared with itself', $q->('id')->where($x->eq('epoch', $x->field('epoch'))), 1],
        ['instants compared', $q->('id')->where($x->eq('instant', $x->field('peer.instant'))), 1],
        ['epoch as an instant', $q->($x->epoch_datetime('epoch')->as('v'))->order_by('id'), 1],
        ['filter on an instant', $q->('id')->where($x->date_shortcut('instant', 'today')), 1],
        ['instant compared with a local time', $q->('id')->where($x->gt('instant', '2026-03-14T23:30:00')), 1],
    );
    # DuckDB has neither these nor buckets.
    push @cases,
      ['related rows after an instant', $q->('id', $x->related_collection('followers', ['id'], order_by => [['instant', 'asc']], limit => 5,
            after => {parent_key => 1, values => ['2026-03-15 05:30:00', 1]})->as('r'))->order_by('id'), 0],
      ['JSON rows', $q->('id', 'item.n')->json_rowset('doc', 'item', {n => 'integer'})->order_by('id'), 0],
      ['JSON rows with an instant', $q->('id', 'item.n')->json_rowset('doc', 'item', {n => 'integer', at => 'utc_datetime'})->order_by('id'), 0]
      if $e->adapter->name eq 'postgresql';
    for my $kind ($e->adapter->name eq 'postgresql' ? qw(elapsed_days_ranges date_relative_ranges month_ranges) : ()) {
        my ($min, $max) = $kind eq 'date_relative_ranges' ? ('today', 'today') : (0, 2);
        push @cases, ["bucket $kind", $q->($x->bucket('day', {kind => $kind,
            ranges => [{minimum => $min, maximum => $max, label => 'match'}]})->as('band'))->order_by('id'), 1];
    }
    # Every field under every kind of filter and as_of.
    for my $field (sort keys %FIELDS) {
        for my $filter ([0, 'eq', 'id', 1], [0, 'on', 'day', '2026-03'], [1, 'on', 'instant', '2026-03-14'],
            [1, 'date_shortcut', 'day', 'today'], [1, 'date_shortcut', 'instant', 'this_month'],
            [1, 'eq', 'instant', '2026-03-14T23:30:00'], [1, 'eq', 'instant', '2026-03-15T05:30:00Z']) {
            for my $as_of (undef, '2026-03-15', '2026-03-15T03:30:00Z', 'yesterday', 'end_of_last_month') {
                my ($clock, $op, @args) = @$filter;
                my $query = $q->($field)->where($x->$op(@args))->order_by('id');
                $query = $query->as_of($as_of) if defined $as_of;
                push @cases, [join(' ', $field, $op, @args, $as_of // ()), $query,
                    $FIELDS{$field} || $clock || defined($as_of) ? 1 : 0];
            }
        }
    }
    for my $field (qw(day naive instant epoch)) {
        for my $format (qw(day month year iso8601 rfc3339_millis epoch_seconds timezone_offset)) {
            push @cases, ["format $field $format", $q->($x->datetime_format($field, $format)->as('f'))->order_by('id'), 1];
        }
    }
    return \@cases;
}
1;
