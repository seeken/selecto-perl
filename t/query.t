use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use TestSelecto;
use Selecto::Identifier ();
use Selecto::DuckDB ();
use Selecto::MySQL ();
use Selecto::PostgreSQL ();
use Selecto::SQLite ();
use Selecto::Write ();

my $dbh = TestSelecto::DBH->new;
my $adapter = Selecto::PostgreSQL->new(dbh => $dbh);
my $engine = Selecto::Engine->new(domain => TestSelecto::people_domain(), adapter => $adapter);
ok(!$engine->query->can('from'), 'query API has no root-level from operation');
eval { Selecto::Query->new(from => 'other_people') };
is($@->code, 'invalid_query', 'query constructor rejects a root override');

my $other_domain = Selecto::Domain->new(
    name => 'Archived_people',
    label => 'Archived people',
    table => 'archived_people',
    rows => 'shared',
    fields => { id => 'integer', name => 'string' },
);
my $other_engine = Selecto::Engine->new(domain => $other_domain, adapter => $adapter);
my $rootless_query = Selecto::Query->new->select('id');
like($engine->compile($rootless_query)->sql, qr/FROM people AS s0(?![\w"\$])/,
    'compiler reads the first root from its domain');
like($other_engine->compile($rootless_query)->sql, qr/FROM archived_people AS s0(?![\w"\$])/,
    'the same query intent takes a different root from a different domain');

my $base = $engine->query->select('id', 'name');
my $filtered = $base->where(Selecto::Expression->eq('name', q{O'Brien}));
ok(!defined($base->predicate), 'query builder leaves the original query unchanged');
my $statement = $engine->compile($filtered);
like($statement->sql, qr/(?<![\w"\$.])s0\."name" = \$1/, 'predicate is compiled with a PostgreSQL placeholder');
unlike($statement->sql, qr/O'Brien/, 'value is not interpolated into SQL');
is_deeply($statement->params, [q{O'Brien}], 'value is carried separately');

my $active_domain = Selecto::Domain->new(
    name => 'Active_people',
    label => 'Active people',
    table => 'people',
    rows => 'shared',
    fields => { id => 'integer', status => 'string' },
    required_predicate => Selecto::Expression->eq('status', 'active'),
);
my $active_engine = Selecto::Engine->new(domain => $active_domain, adapter => $adapter);
my $active_statement = $active_engine->compile(
    $active_engine->query->select('id')->where(Selecto::Expression->eq('id', 7)));
like($active_statement->sql, qr/(?<![\w"\$.])s0\.status = \$1/,
    'domain-required predicate constrains the compiled read');
like($active_statement->sql, qr/(?<![\w"\$.])s0\.id = \$2/,
    'caller predicate remains part of the compiled read');
is_deeply($active_statement->params, ['active', 7],
    'required and caller predicates preserve deterministic parameter order');

my $comparisons = $engine->query
    ->select('name')
    ->where(Selecto::Expression->all([
        Selecto::Expression->ne('name', 'Retired'),
        Selecto::Expression->lt('id', 100),
        Selecto::Expression->lte('id', 99),
        Selecto::Expression->between('id', 10, 20),
    ]));
my $comparison_statement = $engine->compile($comparisons);
like($comparison_statement->sql, qr/(?<![\w"\$.])s0\."name" <> \$1/, 'not-equal comparison is governed');
like($comparison_statement->sql, qr/(?<![\w"\$.])s0\.id < \$2/, 'less-than comparison is governed');
like($comparison_statement->sql, qr/(?<![\w"\$.])s0\.id <= \$3/,
    'less-than-or-equal comparison is governed');
like($comparison_statement->sql, qr/(?<![\w"\$.])s0\.id BETWEEN \$4 AND \$5/,
    'between comparison is governed');
is_deeply($comparison_statement->params, ['Retired', 100, 99, 10, 20],
    'all comparison values remain bound separately');

my $join_engine = Selecto::Engine->new(domain => TestSelecto::orders_domain(), adapter => $adapter);
my $grouped = $join_engine->query->select(
    Selecto::Expression->field('person.name')->as('person_name'),
    Selecto::Expression->count->as('order_count'),
)->group_by('person.name')->order_by('person.name');
my $grouped_statement = $join_engine->compile($grouped);
like($grouped_statement->sql, qr/LEFT JOIN people AS j_person(?![\w"\$])/, 'referenced association creates one join');
like($grouped_statement->sql, qr/COUNT\(\*\)/, 'aggregate is compiled');
like($grouped_statement->sql, qr/GROUP BY j_person\."name"/, 'joined group is validated and compiled');
is_deeply($grouped_statement->columns, ['person_name', 'order_count'], 'stable result columns use aliases');

my $joined_field_statement = $join_engine->compile(
    $join_engine->query->select('id', 'person.name'),
);
is_deeply(
    $joined_field_statement->columns,
    ['id', 'person.name'],
    'unaliased joined fields retain their full path in result column names',
);
like(
    $joined_field_statement->sql,
    qr/(?<![\w"\$.])j_person\."name" AS "person\.name"/,
    'exact path-based result names are emitted as quoted SQL aliases',
);

my $values_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Items_with_inline_status_names',
    label => 'Items with inline status names',
    source => {
        source_table => 'items',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id status)],
        columns => {
            id => {
                type => 'integer',
                write => ['insert'],
            },
            status => {
                type => 'string',
                text_case => 'lowercase',
                write => ['insert'],
            },
        },
        associations => {
            status_name => {
                to => 'status_values',
                on => { status => 'id' },
                join => 'left',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        status_values => {
            values => [
                {id => 'at', name => 'Active'},
                {id => q{o'h}, name => q{O'Brien}},
            ],
            primary_key => 'id',
            field_order => [qw(id name)],
            columns => {
                id => {
                    type => 'string',
                },
                name => {
                    type => 'string',
                },
            },
        },
    },
    writes => {
        insert => {},
    },
});
my $values_engine = Selecto::Engine->new(domain => $values_domain, adapter => $adapter);
is_deeply $values_domain->values_foreign_keys->{status}{values},
    ['at', q{o'h}],
    'inline-values foreign keys retain their governed insert values';
my $values_statement = $values_engine->compile(
    $values_engine->query->select('id', 'status_name.name'),
);
like $values_statement->sql,
    qr{WITH status_values AS \(SELECT CAST\(\$1 AS TEXT\) AS id, CAST\(\$2 AS TEXT\) AS "name" UNION ALL SELECT CAST\(\$3 AS TEXT\), CAST\(\$4 AS TEXT\)\).*LEFT JOIN status_values AS j_status_name(?![\w"\$])}s,
    'inline values relations compile as governed joined rows';
like $values_statement->sql,
    qr{LOWER\(s0\.status\) = j_status_name\.id(?![\w"\$])},
    'values joins normalize existing stored keys to their canonical text case';
unlike $values_statement->sql, qr/O'Brien|O''Brien/,
    'inline relation values are not interpolated into SQL';
is_deeply $values_statement->params, ['at', 'Active', q{o'h}, q{O'Brien}],
    'inline relation values remain adapter-bound parameters';

my $invalid_values_write = eval {
    $values_engine->preview_write(Selecto::Write::Command->new(
        operation => 'insert', relation => 'items',
        assignments => {id => 10, status => 'unknown'},
    ));
    undef;
};
is $@->code, 'write_foreign_key_violation',
    'inline-values foreign keys reject an unknown insert value before SQL execution';
my $valid_values_write = $values_engine->preview_write(
    Selecto::Write::Command->new(
        operation => 'insert', relation => 'items',
        assignments => {id => 10, status => 'AT'},
    ),
);
is_deeply $valid_values_write->{params}, [10, 'at'],
    'inline-values foreign keys normalize case before validation and SQL generation';

my $duplicate_result = $join_engine->compile($join_engine->query->select(
    'person.name', 'person.name',
));
is_deeply($duplicate_result->columns, ['person.name', 'person.name'],
    'duplicate unaliased selections preserve result positions');
my $duplicate_result_error = eval {
    $join_engine->compile($join_engine->query->select(
        Selecto::Expression->field('person.name')->as('person.name'), 'person.name',
    ));
    undef;
} // $@;
is($duplicate_result_error->code, 'invalid_query',
    'explicit alias collisions still fail closed');
is_deeply($duplicate_result_error->details, {columns => ['person.name']},
    'duplicate alias errors identify the colliding column');

my $deep_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Deep_orders',
    label => 'Deep orders',
    source => {
        source_table => 'orders',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id person_id)],
        columns => {
            id => {
                type => 'integer',
            },
            person_id => {
                type => 'integer',
            },
        },
        associations => {
            person => {
                to => 'people',
                on => { person_id => 'id' },
                join => 'left',
                cardinality => 'one',
            },
        },
    },
    schemas => {
        people => {
            source_table => 'people',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id region_id name)],
            columns => {
                id => {
                    type => 'integer',
                },
                region_id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
            },
            associations => {
                region => {
                    to => 'regions',
                    on => { region_id => 'id' },
                    join => 'inner',
                    cardinality => 'one',
                },
            },
        },
        regions => {
            source_table => 'regions',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id name)],
            columns => {
                id => {
                    type => 'integer',
                },
                name => {
                    type => 'string',
                },
            },
        },
    },
});
my $deep_engine = Selecto::Engine->new(domain => $deep_domain, adapter => $adapter);
my $deep_statement = $deep_engine->compile(
    $deep_engine->query
        ->select('id', Selecto::Expression->field('person.region.name')->as('region'))
        ->where(Selecto::Expression->eq('person.region.name', 'Mountain'))
        ->order_by('person.region.name')
);
like($deep_statement->sql,
    qr/LEFT JOIN people AS j_person ON s0\.person_id = j_person\.id(?![\w"\$])/,
    'deep paths join their first relationship exactly once');
like($deep_statement->sql,
    qr/INNER JOIN regions AS j_person__region ON j_person\.region_id = j_person__region\.id(?![\w"\$])/,
    'deep paths join each later relationship from its exact parent alias');
like($deep_statement->sql,
    qr/WHERE j_person__region\."name" = \$1 ORDER BY j_person__region\."name" ASC/,
    'deep relationship fields work consistently in predicates and ordering');
is_deeply($deep_statement->params, ['Mountain'],
    'deep relationship predicates remain parameterized');

my $collision_domain = Selecto::Domain->new(
    name => 'Collision-safe_deep_aliases',
    label => 'Collision-safe deep aliases',
    table => 'roots',
    rows => 'shared',
    fields => {id => 'integer', a_id => 'integer', direct_id => 'integer'},
    associations => {
        a => {
            table => 'as',
            fields => {id => 'integer', b_id => 'integer'},
            owner_key => 'a_id',
            related_key => 'id',
            associations => {
                b => {
                    table => 'bs',
                    fields => {id => 'integer', name => 'string'},
                    owner_key => 'b_id',
                    related_key => 'id',
                    rows => 'shared',
                },
            },
            rows => 'shared',
        },
        a__b => {
            table => 'direct_bs',
            fields => {id => 'integer', name => 'string'},
            owner_key => 'direct_id',
            related_key => 'id',
            rows => 'shared',
        },
    },
);
my $collision_engine = Selecto::Engine->new(domain => $collision_domain, adapter => $adapter);
my $collision_sql = $collision_engine->compile(
    $collision_engine->query->select('a.b.name', 'a__b.name')
)->sql;
like($collision_sql, qr/AS j_path_1_a_1_b(?![\w"\$])/, 'deep alias collisions use an injective path encoding');
like($collision_sql, qr/AS j_path_4_a__b(?![\w"\$])/, 'single-hop aliases cannot collide with encoded deep paths');
unlike($collision_sql, qr/AS j_a__b(?![\w"\$])/, 'the ambiguous alias is never emitted');

my $rollup = $join_engine->query->select(
    Selecto::Expression->field('person.name')->as('person_name'),
    Selecto::Expression->field('total')->as('total'),
    Selecto::Expression->count->as('order_count'),
    Selecto::Expression->grouping('person.name', 'total')->as('__selecto_rollup_grouping'),
)->group_by_rollup('person.name', 'total')
    ->order_by('person.name')
    ->order_by('total');
my $joined_rollup_statement = $join_engine->compile($rollup);
like(
    $joined_rollup_statement->sql,
    qr/GROUPING\(j_person\."name", s0\.total\).*GROUP BY ROLLUP \(j_person\."name", s0\.total\)/,
    'governed rollup compiles grouping metadata and hierarchical grouping sets',
);
like(
    $joined_rollup_statement->sql,
    qr/\ASELECT \* FROM \(SELECT .*\) AS rollupfix ORDER BY 1 ASC NULLS FIRST, 2 ASC NULLS FIRST, 4 DESC\z/,
    'PostgreSQL 17-and-older rollups use the positional outer-sort compatibility wrapper',
);
is_deeply(
    $joined_rollup_statement->columns,
    [qw(person_name total order_count __selecto_rollup_grouping)],
    'rollup grouping metadata has a stable result alias',
);
ok($adapter->supports('rollup'), 'PostgreSQL reports its implemented rollup capability');

my $line_domain = Selecto::Domain->new(
    name => 'Invoices',
    rows => 'shared',
    table => 'invoices',
    fields => {id => 'integer', reference => 'string'},
    associations => {
        lines => {
            table => 'invoice_lines',
            fields => {id => 'integer', invoice_id => 'integer', sku => 'string', quantity => 'integer'},
            owner_key => 'id',
            related_key => 'invoice_id',
            cardinality => 'many',
            join_type => 'left',
            rows => 'shared',
        },
    },
);
my $line_engine = Selecto::Engine->new(domain => $line_domain, adapter => $adapter);
my $line_statement = $line_engine->compile(
    $line_engine->query->select(
        'id',
        Selecto::Expression->related_collection('lines', ['sku'])->as('lines'),
    )
);
my $line_total_statement = $line_engine->compile(
    $line_engine->query->select(
        'id',
        Selecto::Expression->related_sum('lines', 'quantity')->as('total_quantity'),
        Selecto::Expression->related_count('lines', 'id')->as('line_count'),
        Selecto::Expression->related_collection('lines', ['sku'])->as('lines'),
    )
);
like $line_total_statement->sql,
    qr{\(SELECT COALESCE\(SUM\(c_lines\.quantity\), 0\) FROM invoice_lines AS c_lines WHERE c_lines\.invoice_id = s0\.id\)},
    'related numeric sum is correlated independently from its collection';
unlike $line_total_statement->sql, qr{JOIN invoice_lines(?![\w"\$])},
    'related sum and collection do not join or multiply outer rows';
like $line_total_statement->sql,
    qr{\(SELECT COUNT\(c_lines\.id\) FROM invoice_lines AS c_lines WHERE c_lines\.invoice_id = s0\.id\)},
    'related count is independently correlated beside sum and collection';
my $invalid_related_sum = eval {
    $line_engine->compile($line_engine->query->select(
        Selecto::Expression->related_sum('lines', 'sku')->as('invalid_total'),
    ));
    1;
};
ok !$invalid_related_sum, 'related sum rejects a nonnumeric field';
is $@->code, 'invalid_query', 'nonnumeric related sum has a governed error';
like $line_statement->sql,
    qr{COALESCE\(\(SELECT JSON_AGG\(JSON_BUILD_OBJECT\('sku', c_lines\.sku\) ORDER BY c_lines\.id\) FROM invoice_lines AS c_lines WHERE c_lines\.invoice_id = s0\.id\), '\[\]'::json\)},
    'a to-many selection compiles as a correlated ordered JSON collection';
unlike $line_statement->sql, qr{JOIN invoice_lines(?![\w"\$])},
    'a related collection does not multiply outer result rows';

my $line_ordered_statement = $line_engine->compile(
    $line_engine->query->select(
        'id',
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['sku', 'desc'], ['id', 'asc']],
        )->as('lines'),
    )
);
like $line_ordered_statement->sql,
    qr{JSON_AGG\(JSON_BUILD_OBJECT\('sku', c_lines\.sku\) ORDER BY c_lines\.sku DESC, c_lines\.id ASC\)},
    'governed related collection ordering reaches the PostgreSQL aggregate';
my $line_limited_statement = $line_engine->compile(
    $line_engine->query->select(
        'id',
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['id', 'asc']], limit => 2,
        )->as('lines'),
    )
);
like $line_limited_statement->sql,
    qr{FROM \(SELECT c_lines\.id, c_lines\.sku FROM invoice_lines AS c_lines WHERE c_lines\.invoice_id = s0\.id ORDER BY c_lines\.id ASC LIMIT 2\) AS c_lines(?![\w"\$])},
    'per-parent limit selects ordered child rows before JSON aggregation';
my $line_tie_statement = $line_engine->compile(
    $line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['sku', 'desc']], limit => 2,
        )->as('lines'),
    )
);
like $line_tie_statement->sql,
    qr{ORDER BY c_lines\.sku DESC, c_lines\.id ASC LIMIT 2},
    'per-parent limit breaks sort ties with the related primary key';
my $line_cursor_statement = $line_engine->compile(
    $line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['sku', 'asc']], limit => 2,
            after => {parent_key => 7, values => ['Apple', 12]},
        )->as('lines'),
    )
);
like $line_cursor_statement->sql,
    qr{(?<![\w"\$.])s0\.id IS DISTINCT FROM \$1},
    'collection cursor only changes the selected parent';
like $line_cursor_statement->sql,
    qr{(?<![\w"\$.])c_lines\.sku > \$2 OR c_lines\.sku IS NULL},
    'ascending cursor handles PostgreSQL null-last ordering';
like $line_cursor_statement->sql,
    qr{(?<![\w"\$.])c_lines\.sku IS NOT DISTINCT FROM \$3 AND \(c_lines\.id > \$4},
    'cursor uses the primary-key tie breaker';
is_deeply $line_cursor_statement->params, [7, 'Apple', 'Apple', 12],
    'cursor parent and ordering values are bound parameters';
my $line_null_cursor_statement = $line_engine->compile(
    $line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['sku', 'desc']], limit => 2,
            after => {parent_key => 7, values => [undef, 12]},
        )->as('lines'),
    )
);
like $line_null_cursor_statement->sql, qr{(?<![\w"\$.])c_lines\.sku IS NOT NULL},
    'descending cursor continues after null';
my $short_collection_cursor = eval {
    $line_engine->compile($line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['sku', 'asc']], limit => 2,
            after => {parent_key => 7, values => ['Apple']},
        )->as('lines'),
    ));
    1;
};
ok !$short_collection_cursor, 'collection cursor rejects a missing tie-breaker';
is $@->code, 'invalid_query', 'invalid cursor has a governed query error';
my $invalid_collection_limit = eval {
    Selecto::Expression->related_collection(
        'lines', ['sku'], order_by => [['id', 'asc']], limit => 0,
    );
    1;
};
my $collection_limit_error = $@;
ok !$invalid_collection_limit, 'related collection rejects a zero per-parent limit';
is $collection_limit_error->code, 'invalid_query',
    'invalid per-parent limit returns a governed query error';
my $unordered_collection_limit = eval {
    Selecto::Expression->related_collection('lines', ['sku'], limit => 2);
    1;
};
my $unordered_limit_error = $@;
ok !$unordered_collection_limit, 'related collection limit requires ordering';
is $unordered_limit_error->code, 'invalid_query',
    'unordered per-parent limit returns a governed query error';
my $invalid_collection_order = eval {
    $line_engine->compile($line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['missing', 'asc']],
        )->as('lines'),
    ));
    1;
};
my $collection_order_error = $@;
ok !$invalid_collection_order, 'related collection ordering rejects an unknown target field';
is $collection_order_error->code, 'invalid_query',
    'unknown collection ordering field has a typed rejection';
my $invalid_collection_direction = eval {
    Selecto::Expression->related_collection(
        'lines', ['sku'], order_by => [['sku', 'sideways']],
    );
    1;
};
my $collection_direction_error = $@;
ok !$invalid_collection_direction, 'related collection ordering rejects an unknown direction';
is $collection_direction_error->code, 'invalid_query',
    'unknown collection ordering direction has a typed rejection';

my $named_line_statement = $line_engine->compile(
    $line_engine->query->select(
        Selecto::Expression->related_collection('lines', [{
            key => 'lines.sku',
            expression => Selecto::Expression->field('lines.sku'),
        }])->as('lines'),
    )
);
like $named_line_statement->sql,
    qr{JSON_BUILD_OBJECT\('lines\.sku', c_lines\.sku\)},
    'related collections accept governed expressions with explicit JSON keys';
unlike $named_line_statement->sql, qr{JOIN invoice_lines(?![\w"\$])},
    'a structured related collection expression remains correlated, not joined';

my $nested_collection_domain = Selecto::Domain->new(
    name => 'Scoped_nested_invoices',
    label => 'Scoped nested invoices',
    table => 'invoices',
    rows => { tenant => 'tenant_id' },
    fields => {id => 'integer', tenant_id => 'integer'},
    associations => {
        lines => {
            table => 'invoice_lines',
            fields => {id => 'integer', invoice_id => 'integer', tenant_id => 'integer', sku => 'string'},
            owner_key => 'id',
            related_key => 'invoice_id',
            cardinality => 'many',
            rows => { tenant => 'tenant_id' },
            associations => {
                allocations => {
                    table => 'line_allocations',
                    fields => {id => 'integer', line_id => 'integer', tenant_id => 'integer', bin => 'string'},
                    owner_key => 'id',
                    related_key => 'line_id',
                    cardinality => 'many',
                    rows => { tenant => 'tenant_id' },
                },
            },
        },
    },
);
my $nested_collection_engine = Selecto::Engine->new(
    domain => $nested_collection_domain,
    adapter => $adapter,
);
my $nested_collection_statement = $nested_collection_engine->compile(
    $nested_collection_engine->query->select(
        'id',
        Selecto::Expression->related_collection('lines', [
            'id', 'sku',
            {
                key => 'allocations',
                expression => Selecto::Expression->related_collection(
                    'lines.allocations', ['id', 'bin'],
                    filters => [['bin', 'A1']],
                ),
            },
        ])->as('lines'),
    )
);
like $nested_collection_statement->sql,
    qr{'allocations', COALESCE\(\(SELECT JSON_AGG\(JSON_BUILD_OBJECT\('id', c_lines_allocations\.id, 'bin', c_lines_allocations\.bin\) ORDER BY c_lines_allocations\.id\) FROM line_allocations AS c_lines_allocations WHERE c_lines_allocations\.line_id = c_lines\.id AND c_lines_allocations\.tenant_id = c_lines\.tenant_id AND c_lines_allocations\.bin = \$1\), '\[\]'::json\)},
    'nested related collections compile recursively inside their parent JSON object';
like $nested_collection_statement->sql,
    qr{(?<![\w"\$.])c_lines\.invoice_id = s0\.id AND c_lines\.tenant_id = s0\.tenant_id(?![\w"\$])},
    'nested related collections retain root and child tenant correlations';
unlike $nested_collection_statement->sql, qr{JOIN invoice_lines(?![\w"\$])},
    'nested related collections do not multiply outer result rows';
is_deeply $nested_collection_statement->params, ['A1'],
    'nested related collection filters remain adapter-bound parameters';

my $flag_domain = Selecto::Domain->parse({
    schema_version => 3,
    domain_version => '1.0.0',
    name => 'Flagged_orders',
    label => 'Flagged orders',
    source => {
        source_table => 'orders',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id has_expedite)],
        columns => {
            id => {
                type => 'integer',
            },
            has_expedite => {
                type => 'boolean',
                computed => {kind => 'predicate', expression => ['exists', 'service_flags']},
            },
        },
        associations => {
            service_flags => {
                to => 'service_flags',
                on => { id => 'order_id' },
                join => 'left',
                cardinality => 'many',
                where => [['eq', 'flag', 'expedite']],
            },
        },
    },
    schemas => {
        service_flags => {
            source_table => 'service_flags',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id order_id flag)],
            columns => {
                id => {
                    type => 'integer',
                },
                order_id => {
                    type => 'integer',
                },
                flag => {
                    type => 'string',
                },
            },
        },
    },
}, strict => 1);
my $flag_engine = Selecto::Engine->new(domain => $flag_domain, adapter => $adapter);
my $flag_statement = $flag_engine->compile(
    $flag_engine->query->select('id', 'has_expedite')->where(
        Selecto::Expression->eq('has_expedite', 1)
    ),
);
like $flag_statement->sql,
    qr{SELECT s0\.id, \(EXISTS \(SELECT 1 FROM .*service_flags.*flag = \$1\)\) AS has_expedite FROM orders AS s0 WHERE \(EXISTS \(SELECT 1 FROM .*service_flags.*flag = \$2\)\) = \$3}s,
    'predicate exists computed fields compile for both display and filtering';
unlike $flag_statement->sql, qr{LEFT JOIN service_flags(?![\w"\$])},
    'predicate exists fields do not denormalize root rows';
is_deeply $flag_statement->params, ['expedite', 'expedite', 1],
    'predicate exists constants and filter values remain bound parameters';

my $eligibility_contract = $flag_domain->as_document;
push @{$eligibility_contract->{source}{field_order}}, 'eligible';
$eligibility_contract->{source}{columns}{eligible} = {
    type => 'boolean',
    computed => {
        kind => 'predicate',
        expression => ['and', [
            ['gt', 'id', 0],
            ['eq', 'has_expedite', JSON::PP::true],
        ]],
    },
};
my $eligibility_domain = Selecto::Domain->parse($eligibility_contract, strict => 1);
my $eligibility_engine = Selecto::Engine->new(
    domain => $eligibility_domain, adapter => $adapter,
);
my $eligibility_statement = $eligibility_engine->compile(
    $eligibility_engine->query->select('id', 'eligible'),
);
like $eligibility_statement->sql,
    qr{SELECT s0\.id, \(\(s0\.id > \$1\) AND \(\(EXISTS \(SELECT 1 FROM .*service_flags.*\)\) = \$3\)\) AS eligible FROM}s,
    'predicate computed fields compile governed boolean logic into the data query';
is_deeply $eligibility_statement->params, [0, 'expedite', 1],
    'predicate computed fields keep nested literals adapter-bound';

my $through_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Tenant_invoice_tags',
    label => 'Tenant invoice tags',
    source => {
        source_table => 'invoices',
        rows => { tenant => 'tenant_id' },
        primary_key => 'id',
        field_order => [qw(id tenant_id reference)],
        columns => {
            id => { type => 'integer' },
            tenant_id => { type => 'integer' },
            reference => { type => 'string' },
        },
        associations => {
            tags => {
                to => 'tags',
                join => 'left',
                cardinality => 'many',
                through => {
                    schema => 'invoice_tags',
                    from => { id => 'invoice_id' },
                    to => { tag_id => 'id' },
                    where => [['eq', 'type', 'E']],
                    target_key_cast => 'string',
                },
            },
            invoice_tags => {
                to => 'invoice_tags',
                on => { id => 'invoice_id' },
                join => 'left',
                cardinality => 'many',
            },
            notes => {
                to => 'invoice_notes',
                on => { id => 'invoice_id' },
                join => 'left',
                cardinality => 'many',
                where => [['eq', 'event_id', 6]],
            },
        },
    },
    schemas => {
        tags => {
            source_table => 'tags',
            rows => { tenant => 'tenant_id' },
            primary_key => 'id',
            field_order => [qw(id tenant_id label)],
            columns => {
                id => { type => 'integer' },
                tenant_id => { type => 'integer' },
                label => { type => 'string' },
            },
        },
        invoice_tags => {
            source_table => 'invoice_tags',
            rows => { tenant => 'tenant_id' },
            primary_key => [qw(invoice_id tag_id)],
            field_order => [qw(invoice_id tag_id tenant_id type)],
            columns => {
                invoice_id => { type => 'integer' },
                tag_id => { type => 'string' },
                tenant_id => { type => 'integer' },
                type => { type => 'string' },
            },
        },
        invoice_notes => {
            source_table => 'invoice_notes',
            rows => { tenant => 'tenant_id' },
            primary_key => 'id',
            field_order => [qw(id invoice_id tenant_id event_id body)],
            columns => {
                id => { type => 'integer' },
                invoice_id => { type => 'integer' },
                tenant_id => { type => 'integer' },
                event_id => { type => 'integer' },
                body => { type => 'string' },
            },
        },
    },
});
my $through_engine = Selecto::Engine->new(domain => $through_domain, adapter => $adapter);
my $through_join = $through_engine->compile(
    $through_engine->query->select('id', 'tags.label')
);
like(
    $through_join->sql,
    qr{LEFT JOIN \(invoice_tags AS t_tags INNER JOIN tags AS j_tags ON t_tags\.tag_id = CAST\(j_tags\.id AS VARCHAR\) AND t_tags\.tenant_id = j_tags\.tenant_id\) ON s0\.id = t_tags\.invoice_id AND t_tags\."type" = \$1 AND s0\.tenant_id = t_tags\.tenant_id},
    'a through association preserves roots while enforcing bridge-to-target scope',
);
is_deeply($through_join->params, ['E'],
    'through association constants remain bound parameters');
my $through_collection = $through_engine->compile(
    $through_engine->query->select(
        'id',
        Selecto::Expression->related_collection('tags', ['label'])->as('tags'),
    )
);
like(
    $through_collection->sql,
    qr{FROM invoice_tags AS ct_tags INNER JOIN tags AS c_tags ON ct_tags\.tag_id = CAST\(c_tags\.id AS VARCHAR\) AND ct_tags\.tenant_id = c_tags\.tenant_id WHERE ct_tags\.invoice_id = s0\.id AND ct_tags\.tenant_id = s0\.tenant_id AND ct_tags\."type" = \$1},
    'a related collection traverses its keyless bridge without multiplying roots',
);
is_deeply($through_collection->params, ['E'],
    'related through collection constants remain bound parameters');
my $filtered_through_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Filtered_invoice_tags',
    label => 'Filtered invoice tags',
    source => {
        source_table => 'invoices',
        rows => 'shared',
        primary_key => 'id',
        field_order => ['id'],
        columns => { id => { type => 'integer' } },
        associations => {
            tags => {
                to => 'tags',
                join => 'left',
                cardinality => 'many',
                where => [['eq', 'active', 2]],
                through => {
                    schema => 'invoice_tags',
                    from => { id => 'invoice_id' },
                    to => { tag_id => 'id' },
                    where => [['eq', 'active', 1]],
                },
            },
        },
    },
    schemas => {
        tags => {
            source_table => 'tags',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id label active)],
            columns => {
                id => { type => 'integer' },
                label => { type => 'string' },
                active => { type => 'integer' },
            },
        },
        invoice_tags => {
            source_table => 'invoice_tags',
            rows => 'shared',
            primary_key => [qw(invoice_id tag_id)],
            field_order => [qw(invoice_id tag_id active)],
            columns => {
                invoice_id => { type => 'integer' },
                tag_id => { type => 'integer' },
                active => { type => 'integer' },
            },
        },
    },
});
for my $dialect (Selecto::PostgreSQL->new(dbh => $dbh), Selecto::SQLite->new(dbh => $dbh)) {
    my $filtered_engine = Selecto::Engine->new(domain => $filtered_through_domain, adapter => $dialect);
    my $compiled = $filtered_engine->compile($filtered_engine->query->select(
        Selecto::Expression->literal('marker')->as('marker'),
        Selecto::Expression->related_collection('tags', ['label'])->as('tags'),
    )->where(Selecto::Expression->eq('id',7)));
    is_deeply $compiled->params, ['marker', 2, 1, 7],
        $dialect->name . ' binds each through collection predicate in SQL order';
    like $compiled->sql, qr/(?<![\w"\$.])c_tags\.active = .* WHERE .*(?<![\w"\$.])ct_tags\.active = /,
        $dialect->name . ' emits target predicates before bridge predicates';
}
my $direct_scoped_join = $through_engine->compile(
    $through_engine->query->select('id', 'notes.body')
);
like(
    $direct_scoped_join->sql,
    qr{LEFT JOIN invoice_notes AS j_notes ON s0\.id = j_notes\.invoice_id AND j_notes\.event_id = \$1 AND s0\.tenant_id = j_notes\.tenant_id},
    'a direct association enforces source-to-target scope in its join',
);
is_deeply($direct_scoped_join->params, [6],
    'direct association constants remain bound parameters');
my $lookup_domain = Selecto::Domain->parse({
    schema_version => 3,
    name => 'Indexed_option_lookup',
    label => 'Indexed option lookup',
    source => {
        source_table => 'quotes',
        rows => { tenant => 'tenant_id' },
        primary_key => 'id',
        field_order => [qw(id client_id tenant_id)],
        columns => {
            id => { type => 'integer' },
            client_id => { type => 'integer' },
            tenant_id => { type => 'integer' },
        },
        associations => {
            option => {
                to => 'client_options',
                on => { client_id => 'client_id' },
                join => 'left',
                cardinality => 'one',
                where => [['eq', 'group_id', 2]],
                join_strategy => 'lateral_lookup',
            },
        },
    },
    schemas => {
        client_options => {
            source_table => 'client_options',
            rows => { tenant => 'tenant_id' },
            primary_key => 'id',
            field_order => [qw(id client_id tenant_id group_id name)],
            columns => {
                id => { type => 'integer' },
                client_id => { type => 'integer' },
                tenant_id => { type => 'integer' },
                group_id => { type => 'integer' },
                name => { type => 'string' },
            },
        },
    },
});
is $lookup_domain->associations->{option}->join_strategy, 'lateral_lookup',
    'an association can opt into an indexed lateral lookup';
my $lookup_engine = Selecto::Engine->new(domain => $lookup_domain, adapter => $adapter);
my $lookup_statement = $lookup_engine->compile(
    $lookup_engine->query->select('id', 'option.name')
);
like $lookup_statement->sql,
    qr{LEFT JOIN LATERAL \(SELECT \* FROM client_options AS __selecto_lookup_j_option WHERE s0\.client_id = __selecto_lookup_j_option\.client_id AND __selecto_lookup_j_option\.group_id = \$1 AND s0\.tenant_id = __selecto_lookup_j_option\.tenant_id OFFSET 0\) AS j_option ON TRUE},
    'indexed lookup keeps owner, constant and tenant predicates inside the lateral query';
is_deeply $lookup_statement->params, [2],
    'indexed lookup still binds constant predicates';
my $without_lookup_strategy = $lookup_domain->as_document;
delete $without_lookup_strategy->{source}{associations}{option}{join_strategy};
isnt $lookup_domain->fingerprint,
    Selecto::Domain->parse($without_lookup_strategy)->fingerprint,
    'join strategy participates in domain identity';
is(
    Selecto::Domain->parse($lookup_domain->as_document)
        ->associations->{option}->join_strategy,
    'lateral_lookup', 'join strategy survives portable domain serialization',
);
my $sqlite_lookup = Selecto::Engine->new(
    domain => $lookup_domain,
    adapter => Selecto::SQLite->new(dbh => $dbh),
);
eval { $sqlite_lookup->compile($sqlite_lookup->query->select('option.name')) };
is $@->code, 'unsupported_feature',
    'dialects without PostgreSQL lookup semantics reject the explicit strategy';
my $direct_scoped_collection = $through_engine->compile(
    $through_engine->query->select(
        'id', Selecto::Expression->related_collection('notes', ['body'])->as('notes'),
    )
);
like(
    $direct_scoped_collection->sql,
    qr{FROM invoice_notes AS c_notes WHERE c_notes\.invoice_id = s0\.id AND c_notes\.tenant_id = s0\.tenant_id AND c_notes\.event_id = \$1},
    'a direct related collection enforces source-to-target scope',
);
is_deeply($direct_scoped_collection->params, [6],
    'direct related collection constants remain bound parameters');

my $dimension_display = Selecto::Expression->dimension_display('person.name', 'person_id');
my $dimension_rollup = $join_engine->query->select(
    $dimension_display->as('person'),
    Selecto::Expression->field('person_id')->as('__person_key'),
    Selecto::Expression->count->as('order_count'),
    Selecto::Expression->grouping('person_id')->as('__selecto_rollup_grouping'),
)->group_by_rollup('person_id')->order_by($dimension_display);
my $dimension_statement = $join_engine->compile($dimension_rollup);
like $dimension_statement->sql,
    qr/CASE WHEN GROUPING\(s0\.person_id\) = 1 THEN NULL ELSE MIN\(j_person\."name"\) END AS person(?![\w"\$])/,
    'a star-dimension label is null only when its key is rolled up';
like $dimension_statement->sql, qr/GROUP BY ROLLUP \(s0\.person_id\)/,
    'a star-dimension query groups by the stable fact key';
like $dimension_statement->sql,
    qr/ORDER BY 4 DESC, 1 ASC NULLS LAST\z/,
    'a one-dimension rollup sorts its total first and names alphabetically';

{
    package TestSelecto::PG18DBH;
    our @ISA = ('TestSelecto::DBH');
    sub selectrow_array { return $_[0]->SUPER::selectrow_array($_[1]) if $_[1] =~ /CURRENT_DATE/; return 180000 }
}
my $pg18_adapter = Selecto::PostgreSQL->new(dbh => TestSelecto::PG18DBH->new);
my $pg18_engine = Selecto::Engine->new(
    domain => TestSelecto::orders_domain(), adapter => $pg18_adapter
);
my $pg18_rollup_statement = $pg18_engine->compile($rollup);
unlike($pg18_rollup_statement->sql, qr/rollupfix/,
    'PostgreSQL 18 disables the compatibility wrapper');
like($pg18_rollup_statement->sql, qr/ORDER BY 1 ASC NULLS FIRST, 2 ASC NULLS FIRST, 4 DESC\z/,
    'PostgreSQL 18 rollups retain positional NULLS FIRST hierarchy ordering');

my $forced_fix_adapter = Selecto::PostgreSQL->new(
    dbh => TestSelecto::PG18DBH->new, rollup_sort_fix => 1
);
my $forced_fix_engine = Selecto::Engine->new(
    domain => TestSelecto::orders_domain(), adapter => $forced_fix_adapter
);
like($forced_fix_engine->compile($rollup)->sql, qr/\) AS rollupfix ORDER BY/,
    'rollup_sort_fix can force the compatibility wrapper on');

my $disabled_fix_adapter = Selecto::PostgreSQL->new(
    dbh => TestSelecto::DBH->new, rollup_sort_fix => 0
);
my $disabled_fix_engine = Selecto::Engine->new(
    domain => TestSelecto::orders_domain(), adapter => $disabled_fix_adapter
);
unlike($disabled_fix_engine->compile($rollup)->sql, qr/rollupfix/,
    'rollup_sort_fix can explicitly disable the compatibility wrapper');

eval { Selecto::Query->new(grouping_mode => 'pivot') };
is($@->code, 'invalid_query', 'unsupported grouping modes fail closed');

my $dated_domain = Selecto::Domain->new(
    name => 'Events',
    rows => 'shared',
    table => 'events',
    fields => { id => 'integer', occurred_on => 'date', name => 'string' },
);
my $dated_engine = Selecto::Engine->new(domain => $dated_domain, adapter => $adapter);
my $month = Selecto::Expression->datetime_format('occurred_on', 'month');
my $dated_statement = $dated_engine->compile(
    $dated_engine->query
        ->select($month->as('month'), Selecto::Expression->count->as('event_count'))
        ->group_by($month, 'name')
        ->order_by($month, 'asc')
        ->order_by('name', 'desc')
);
like($dated_statement->sql, qr/TO_CHAR\(s0\.occurred_on, 'YYYY-MM'\) AS "month"/,
    'governed date format compiles in a selection');
like($dated_statement->sql, qr/GROUP BY TO_CHAR\(s0\.occurred_on, 'YYYY-MM'\)/,
    'the same governed expression compiles for aggregate grouping');
like($dated_statement->sql,
    qr/ORDER BY TO_CHAR\(s0\.occurred_on, 'YYYY-MM'\) ASC, s0\."name" DESC/,
    'ordered query intent retains multiple expressions and directions');

my $time = Selecto::Expression->datetime_format('occurred_on', 'time');
my $time_statement = $dated_engine->compile(
    $dated_engine->query->select($time->as('occurred_time'))
);
like $time_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'HH24:MI:SS'\) AS occurred_time(?![\w"\$])/,
    'governed time format can display the time independently from its date';

my $iso_date_statement = $dated_engine->compile(
    $dated_engine->query->select(
        Selecto::Expression->datetime_format('occurred_on', 'iso8601')->as('occurred_on')
    )
);
like $iso_date_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'YYYY-MM-DD'\) AS occurred_on(?![\w"\$])/,
    'proper DATE fields use the ISO calendar-date representation';

my $weekday_statement = $dated_engine->compile(
    $dated_engine->query->select(
        Selecto::Expression->datetime_format('occurred_on', 'day_of_week')->as('weekday'),
        Selecto::Expression->datetime_format('occurred_on', 'day_of_week_num')->as('weekday_num'),
    )
);
like $weekday_statement->sql, qr/TO_CHAR\(s0\.occurred_on, 'FMDay'\) AS weekday(?![\w"\$])/,
    'day_of_week returns an unpadded day name';
like $weekday_statement->sql, qr/TO_CHAR\(s0\.occurred_on, 'ID'\) AS weekday_num(?![\w"\$])/,
    'day_of_week_num uses ISO Monday-through-Sunday numbering';

my $calendar_formats_statement = $dated_engine->compile(
    $dated_engine->query->select(
        Selecto::Expression->datetime_format('occurred_on', 'week')->as('week'),
        Selecto::Expression->datetime_format('occurred_on', 'iso_week')->as('iso_week'),
        Selecto::Expression->datetime_format('occurred_on', 'iso_week_date')->as('iso_week_date'),
        Selecto::Expression->datetime_format('occurred_on', 'day_of_year')->as('day_of_year'),
    )
);
like $calendar_formats_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'IYYY-"W"IW'\) AS "week"/,
    'the existing week format now uses the proper ISO W designator';
like $calendar_formats_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'IYYY-"W"IW'\) AS iso_week(?![\w"\$])/,
    'iso_week explicitly exposes the ISO week representation';
like $calendar_formats_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'IYYY-"W"IW-ID'\) AS iso_week_date(?![\w"\$])/,
    'iso_week_date includes the ISO weekday number';
like $calendar_formats_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'DDD'\) AS day_of_year(?![\w"\$])/,
    'day_of_year exposes the ordinal calendar day';

my $formatted_filter_statement = $dated_engine->compile(
    $dated_engine->query
        ->select('id')
        ->where(Selecto::Expression->eq($month, '2026-08'))
);
like($formatted_filter_statement->sql,
    qr/TO_CHAR\(s0\.occurred_on, 'YYYY-MM'\) = \$1/,
    'comparison predicates accept governed expressions as their operand');

my $epoch_domain = Selecto::Domain->new(
    name => 'Epoch_events',
    label => 'Epoch events',
    table => 'epoch_events',
    rows => 'shared',
    fields => { id => 'integer', occurred_at => 'epoch_datetime' },
);
my $epoch_engine = Selecto::Engine->new(domain => $epoch_domain, adapter => $adapter);
my $epoch_time = Selecto::Expression->epoch_datetime('occurred_at');
my $epoch_month = Selecto::Expression->datetime_format($epoch_time, 'month');
my $epoch_statement = $epoch_engine->compile(
    $epoch_engine->query
        ->select($epoch_month->as('month'))
        ->where(Selecto::Expression->gte($epoch_time, '2026-08-01T00:00')),
);
like $epoch_statement->sql,
    qr/TO_CHAR\(\(TO_TIMESTAMP\(s0\.occurred_at\) AT TIME ZONE \$1\), 'YYYY-MM'\) AS "month"/,
    'epoch datetime fields format through PostgreSQL timestamps';
like $epoch_statement->sql,
    qr/(?<![\w"\$.])s0\.occurred_at >= CAST\(EXTRACT\(EPOCH FROM \(CAST\(\$2 AS TIMESTAMP\) AT TIME ZONE \$3\)\) AS BIGINT\)/,
    'epoch datetime filters compare raw storage to converted bounds';
is_deeply $epoch_statement->params, ['UTC', '2026-08-01T00:00', 'UTC'],
    'epoch datetime filter values remain bound parameters';

my $epoch_iso_statement = $epoch_engine->compile(
    $epoch_engine->query->select(
        Selecto::Expression->datetime_format($epoch_time, 'iso8601')->as('occurred_at')
    )
);
like $epoch_iso_statement->sql,
    qr/TO_CHAR\(\(TO_TIMESTAMP\(s0\.occurred_at\) AT TIME ZONE 'UTC'\), 'YYYY-MM-DD"T"HH24:MI:SS'\) \|\| 'Z'/,
    'epoch instants use an RFC 3339 UTC representation by default';

my $epoch_iso_local_statement = $epoch_engine->compile(
    $epoch_engine->query
        ->select(Selecto::Expression->datetime_format($epoch_time, 'iso8601')->as('occurred_at'))
        ->use_timezone('Asia/Kolkata')
);
like $epoch_iso_local_statement->sql, qr/FLOOR\(ABS\(.+\) \/ 3600\)/,
    'localized ISO instants compute offset hours without rounding half-hour zones';
like $epoch_iso_local_statement->sql, qr/MOD\(ABS\(.+\), 3600\) \/ 60/,
    'localized ISO instants include offset minutes';
is_deeply $epoch_iso_local_statement->params, ['Asia/Kolkata'],
    'localized ISO timezone remains a bound parameter';

my $epoch_interchange_statement = $epoch_engine->compile(
    $epoch_engine->query->select(
        Selecto::Expression->datetime_format($epoch_time, 'rfc3339_millis')->as('rfc3339_millis'),
        Selecto::Expression->datetime_format($epoch_time, 'epoch_seconds')->as('epoch_seconds'),
        Selecto::Expression->datetime_format($epoch_time, 'epoch_milliseconds')->as('epoch_milliseconds'),
        Selecto::Expression->datetime_format($epoch_time, 'timezone_offset')->as('timezone_offset'),
    )->use_timezone('America/New_York')
);
like $epoch_interchange_statement->sql,
    qr/'YYYY-MM-DD"T"HH24:MI:SS\.MS'\) \|\| CASE WHEN/,
    'RFC 3339 millisecond timestamps include localized milliseconds and an offset';
like $epoch_interchange_statement->sql,
    qr/CAST\(FLOOR\(EXTRACT\(EPOCH FROM TO_TIMESTAMP\(s0\.occurred_at\)\)\) AS BIGINT\) AS epoch_seconds(?![\w"\$])/,
    'epoch_seconds compiles to an integer Unix timestamp';
like $epoch_interchange_statement->sql,
    qr/CAST\(FLOOR\(EXTRACT\(EPOCH FROM TO_TIMESTAMP\(s0\.occurred_at\)\) \* 1000\) AS BIGINT\) AS epoch_milliseconds(?![\w"\$])/,
    'epoch_milliseconds compiles to integer milliseconds';
like $epoch_interchange_statement->sql,
    qr/AS timezone_offset(?![\w"\$])/,
    'timezone_offset compiles as an independent result field';
is_deeply $epoch_interchange_statement->params,
    ['America/New_York', 'America/New_York'],
    'only offset-producing formats bind the requested timezone';

my $numeric_domain = Selecto::Domain->new(
    name => 'Inventory',
    rows => 'shared',
    table => 'inventory',
    fields => { category => 'string', quantity => 'integer', active => 'boolean' },
);
my $numeric_engine = Selecto::Engine->new(domain => $numeric_domain, adapter => $adapter);
my $quantity_bucket = Selecto::Expression->bucket('quantity', {
    kind => 'numeric_ranges',
    ranges => [
        { minimum => 0, maximum => 9, label => '0-9' },
        { minimum => 10, maximum => undef, label => '10+' },
    ],
});
my $bucket_statement = $numeric_engine->compile(
    $numeric_engine->query->select(
        $quantity_bucket->as('quantity_band'),
        Selecto::Expression->avg('quantity')->as('average_quantity'),
        Selecto::Expression->count_distinct('quantity')->as('distinct_quantities'),
        Selecto::Expression->count_bucket('quantity', 0, 9)->as('low_quantity'),
        Selecto::Expression->true_count('active')->as('active_count'),
        Selecto::Expression->true_percentage('active')->as('active_percentage'),
    )->group_by($quantity_bucket)
);
like($bucket_statement->sql, qr/CASE WHEN s0\.quantity >= \$1 AND s0\.quantity <= \$2 THEN \$3/,
    'governed numeric range bucket compiles as a CASE expression');
like($bucket_statement->sql, qr/AVG\(s0\.quantity\)/, 'average aggregate compiles');
like($bucket_statement->sql, qr/COUNT\(DISTINCT s0\.quantity\)/,
    'count-distinct aggregate compiles');
like($bucket_statement->sql, qr/COUNT\(CASE WHEN s0\.quantity >= \$7 AND s0\.quantity <= \$8 THEN 1 END\)/,
    'numeric measure bucket compiles as a governed conditional count');
like($bucket_statement->sql, qr/COUNT\(CASE WHEN s0\.active = TRUE THEN 1 END\)/,
    'boolean true-count aggregate compiles');
like($bucket_statement->sql,
    qr/100\.0 \* COUNT\(CASE WHEN s0\.active = TRUE THEN 1 END\) \/ NULLIF\(COUNT\(s0\.active\), 0\)/,
    'boolean true-percentage aggregate compiles with a zero-safe denominator');
my $parameterized_percentage = $numeric_engine->compile(
    $numeric_engine->query->select(
        Selecto::Expression->true_percentage(
            Selecto::Expression->eq('active', 'true'),
        )->as('active_percentage'),
    ),
);
like($parameterized_percentage->sql,
    qr/CASE WHEN \(s0\.active = \$1\) = TRUE THEN 1 END\) \/ NULLIF\(COUNT\(s0\.active = \$2\), 0\)/,
    'parameterized percentage expressions bind both occurrences independently');
is_deeply($parameterized_percentage->params, ['true', 'true'],
    'parameterized percentage expressions retain both bound values');
is_deeply([@{$bucket_statement->params}[0 .. 5]], [0, 9, '0-9', 10, '10+', 'Other'],
    'bucket boundaries and labels remain bound values');
is scalar(@{$bucket_statement->params}), 8,
    'an identical grouped bucket reuses its compiled selection placeholders';

my $rollup_statement = $numeric_engine->compile(
    $numeric_engine->query->select(
        $quantity_bucket->as('quantity_band'),
        Selecto::Expression->count->as('inventory_count'),
        Selecto::Expression->grouping($quantity_bucket)->as('rollup_grouping'),
    )->group_by_rollup($quantity_bucket)->order_by($quantity_bucket, 'asc')->limit(25)
);
like($rollup_statement->sql,
    qr/\ASELECT \* FROM \(SELECT .* GROUP BY ROLLUP \(CASE .*\)\) AS rollupfix ORDER BY 3 DESC, 1 ASC NULLS LAST LIMIT 25\z/s,
    'one-level rollups order the grand-total marker before values and real NULL buckets');
is scalar(@{$rollup_statement->params}), 6,
    'grouping metadata and positional rollup ordering reuse selected expression parameters';

my $age_bucket = Selecto::Expression->bucket('occurred_on', {
    kind => 'elapsed_days_ranges',
    ranges => [{ minimum => 0, maximum => 30, label => '0-30' }],
});
my $age_statement = $dated_engine->compile(
    $dated_engine->query->select(
        $age_bucket->as('age_band'),
        Selecto::Expression->count_bucket('occurred_on', 0, 30, 'elapsed_days')->as('recent_count'),
    )->group_by($age_bucket)
);
like($age_statement->sql, qr/CAST\(\$1 AS DATE\) - DATE\(s0\.occurred_on\)/,
    'elapsed-day buckets remain a governed temporal expression');

my $prefix_bucket = Selecto::Expression->bucket('category', {
    kind => 'text_prefix', prefix_length => 1, exclude_articles => 1,
});
my $prefix_statement = $numeric_engine->compile(
    $numeric_engine->query->select($prefix_bucket->as('initial'))->group_by($prefix_bucket)
);
like($prefix_statement->sql,
    qr/REGEXP_REPLACE\(BTRIM\(COALESCE\(CAST\(s0\.category AS TEXT\), ''\)\), '\^\(a\|an\|the\)\(\[\[:space:\]\]\+\|\$\)', '', 'i'\)/,
    'leading-article removal anchors the article to whitespace or the end of the value');
unlike($prefix_statement->sql, qr/\|\$\)[^']/,
    'the article pattern is not interpolated by Perl');
like($prefix_statement->sql, qr/UPPER\(LEFT\(LOWER\(REGEXP_REPLACE/,
    'text prefixes compare case-insensitively after removing articles');

my $bad_bucket = eval {
    $numeric_engine->compile($numeric_engine->query->select(
        Selecto::Expression->bucket('quantity', { kind => 'raw_sql', ranges => [] })
    ));
    1;
};
ok(!$bad_bucket, 'arbitrary bucket kinds fail closed');
is($@->code, 'invalid_query', 'rejected bucket kind uses the governed query error');

my $bad_format = eval {
    $dated_engine->compile($dated_engine->query->select(
        Selecto::Expression->datetime_format('occurred_on', q{YYYY'); DROP TABLE events; --})
    ));
    1;
};
ok(!$bad_format, 'arbitrary datetime formats fail closed');
is($@->code, 'invalid_query', 'rejected datetime format uses the governed query error');

my $values = ['open'];
my $membership = Selecto::Expression->in('name', $values);
push @$values, 'closed';
my $arguments = $membership->arguments;
push @{$arguments->[1]}, 'mutated-copy';
my $membership_statement = $engine->compile($engine->query->select('id')->where($membership));
is_deeply($membership_statement->params, ['open'], 'expression values are isolated from caller and accessor mutation');

eval { $engine->query->select('id')->order_by('id', 'sideways') };
is($@->code, 'invalid_query', 'invalid order direction fails closed');

ok(Selecto::Identifier::valid('sku_1'), 'SQL identifiers accept letters, digits, and underscores');
ok(!Selecto::Identifier::valid('odd name'), 'SQL identifiers reject spaces');
eval { Selecto::Identifier::checked(q{id"; DROP TABLE people; --}) };
is($@->code, 'invalid_identifier', 'hostile identifiers fail closed');

my $paged = $engine->query->select('id', 'name')
    ->where(Selecto::Expression->eq('name', 'Ada'))
    ->order_by('id')->limit(25)->offset(50);
my $counted = $paged->count_query;
is_deeply(
    [map { $_->arguments->[0] } @{$counted->selections}],
    [qw(id name)],
    'count_query keeps original selections by default',
);
is($counted->predicate->kind, 'eq', 'count_query keeps the predicate');
is_deeply($counted->orders, [], 'count_query drops ordering');
ok(!defined($counted->limit_value), 'count_query drops limit');
ok(!defined($counted->offset_value), 'count_query drops offset');
is($paged->limit_value, 25, 'count_query does not mutate the source query');
is($paged->count_query('id')->selections->[0]->arguments->[0], 'id',
    'count_query can replace selections');

my $projection_dbh = TestSelecto::DBH->new({rows => [[5]]});
my $projection_engine = Selecto::Engine->new(
    domain => TestSelecto::people_domain(),
    adapter => Selecto::PostgreSQL->new(dbh => $projection_dbh),
);
my $projection_query = $projection_engine->query->select('score')
    ->where(Selecto::Expression->eq('active', 1))->order_by('id')->limit(2);
is($projection_engine->projection_sum($projection_query, 'score'), 5,
    'projection sum returns one database-computed scalar');
my $projection_call = $projection_dbh->prepared->[0];
like($projection_call->sql,
    qr/SELECT COALESCE\(SUM\(selecto_projection_source\.score\), 0\).*FROM \(SELECT /,
    'projection sum folds the governed page query in a derived table');
like($projection_call->sql, qr/LIMIT 2/, 'projection sum retains the requested page limit');
is_deeply($projection_call->params, [1], 'projection sum retains bound predicate values');
my $missing_projection = eval { $projection_engine->projection_sum($projection_query, 'missing'); 1 };
ok(!$missing_projection, 'projection sum rejects an unselected column');
is($@->code, 'invalid_query', 'unselected projection returns a governed query error');
my $unsafe_projection = eval { $projection_engine->projection_sum($projection_query, 'score);DROP'); 1 };
ok(!$unsafe_projection, 'projection sum rejects an unsafe column');
is($@->code, 'invalid_identifier', 'unsafe projection fails identifier validation');

my $applied = {segments => ['live'], views => []};
my $with_library = $engine->query->select('id')->with_applied_query_library($applied);
$applied->{segments}[0] = 'mutated';
is_deeply($with_library->applied_query_library->{segments}, ['live'],
    'applied query library state is isolated from caller mutation');

my $collection_query = $line_engine->query->select(
    'id',
    Selecto::Expression->related_collection('lines', ['sku'])->as('lines'),
);
like(
    Selecto::Engine->new(
        domain => $line_domain,
        adapter => Selecto::SQLite->new(dbh => TestSelecto::DBH->new),
    )->compile($collection_query)->sql,
    qr/JSON_GROUP_ARRAY\(JSON\(__selecto_children\.record\)\).*JSON_OBJECT\('sku', c_lines\.sku\)/,
    'SQLite related collections aggregate JSON records through a stable ordered input',
);
my $sqlite_ordered = eval {
    Selecto::Engine->new(
        domain => $line_domain,
        adapter => Selecto::SQLite->new(dbh => TestSelecto::DBH->new),
    )->compile($line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['sku', 'desc']],
        )->as('lines'),
    ));
    1;
};
my $sqlite_order_error = $@;
ok !$sqlite_ordered, 'uncertified SQLite collection ordering fails closed';
is $sqlite_order_error->code, 'unsupported_feature',
    'uncertified collection ordering reports a capability failure';
my $sqlite_limited = eval {
    Selecto::Engine->new(
        domain => $line_domain,
        adapter => Selecto::SQLite->new(dbh => TestSelecto::DBH->new),
    )->compile($line_engine->query->select(
        Selecto::Expression->related_collection(
            'lines', ['sku'], order_by => [['id', 'asc']], limit => 2,
        )->as('lines'),
    ));
    1;
};
my $sqlite_limit_error = $@;
ok !$sqlite_limited, 'uncertified SQLite per-parent limit fails closed';
is $sqlite_limit_error->code, 'unsupported_feature',
    'uncertified per-parent limit reports a capability failure';
like(
    Selecto::Engine->new(
        domain => $line_domain,
        adapter => Selecto::MySQL->new(dbh => TestSelecto::DBH->new),
    )->compile($collection_query)->sql,
    qr/JSON_ARRAYAGG\(JSON_OBJECT\('sku', `c_lines`\.`sku`\)\)/,
    'MySQL related collections use JSON_ARRAYAGG',
);


my $string_collection_query = $line_engine->query->select(
    'id', Selecto::Expression->related_collection('lines', [{
        key => 'sku', expression => Selecto::Expression->field('lines.sku'),
        stringify => 1,
    }])->as('lines'),
);
for my $case (
    [Selecto::PostgreSQL->new(dbh => TestSelecto::DBH->new), qr/CAST\(c_lines\.sku AS TEXT\)/, 'PostgreSQL'],
    [Selecto::SQLite->new(dbh => TestSelecto::DBH->new), qr/CAST\(c_lines\.sku AS TEXT\)/, 'SQLite'],
    [Selecto::MySQL->new(dbh => TestSelecto::DBH->new), qr/CAST\(`c_lines`\.`sku` AS CHAR\)/, 'MySQL'],
    [Selecto::DuckDB->new(dbh => TestSelecto::DBH->new), qr/CAST\(c_lines\.sku AS VARCHAR\)/, 'DuckDB'],
) {
    my ($compiler, $cast, $dialect) = @$case;
    my $sql = Selecto::Engine->new(
        domain => $line_domain, adapter => $compiler,
    )->compile($string_collection_query)->sql;
    like $sql, $cast, "$dialect preserves selected nested values as JSON strings";
}

done_testing;
