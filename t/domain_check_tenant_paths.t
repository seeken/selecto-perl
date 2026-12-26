use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use Digest::SHA      qw(sha256_hex);
use File::Temp       qw(tempdir);
use Selecto::Domain;

my $json = Cpanel::JSON::XS->new->canonical;

# What the domain check says about tables, tenants and unknown keys. What is unsafe is
# an error, and loading refuses it by the same code.

sub slurp {
    open my $in, '<:raw', $_[0] or die "$_[0]: $!";
    local $/;
    return scalar <$in>;
}

sub signature { return [ map { +{ code => $_->{code}, path => $_->{path} } } @{ $_[0] } ] }

sub columns {
    return { map { ( $_ => { type => 'integer', description => $_ } ) } @_ };
}

sub said { return [ map { "$_->{code} $_->{pointer}" } @{ $_[0] } ] }
sub warned { return said( Selecto::Domain->check( $_[0] )->{warnings} ) }

# The errors of the check. Loading refuses the domain if there are any.
sub refused {
    my ($document) = @_;
    my $errors = said( Selecto::Domain->check($document)->{errors} );
    my $loaded = eval { Selecto::Domain->parse($document); 1 };
    is $loaded ? 1 : 0, @$errors ? 0 : 1, 'loading agrees with the check' or diag $@;
    return $errors;
}

# Orders own lines, and a line leads to an item of the same tenant.
sub orders {
    return {
        schema_version => 2,
        name           => 'Orders',
        tenant         => { field => 'org_id' },
        source         => {
            source_table => 'orders',
            primary_key  => 'id',
            columns      => columns(qw(id org_id)),
            associations => {
                lines => { queryable => 'line', owner_key => 'id', related_key => 'order_id',
                    cardinality => 'many', ownership => 'owned' }
            },
        },
        schemas => {
            line => {
                source_table => 'order_lines',
                primary_key  => 'id',
                columns      => columns(qw(id order_id item_id)),
                associations =>
                  { item => { queryable => 'item', owner_key => 'item_id', related_key => 'id' } },
            },
            item => {
                source_table => 'items',
                primary_key  => 'id',
                tenant_field => 'org_id',
                columns      => columns(qw(id org_id)),
            },
        },
    };
}

subtest 'possible tenant columns' => sub {
    my $fixture = $json->decode( slurp('t/fixtures/tenant-advice.json') );
    for my $case ( @{ $fixture->{cases} } ) {
        subtest $case->{id} => sub {
            my $text = $json->encode( $case->{document} );
            my $result = Selecto::Domain->check($text);
            is_deeply $result, Selecto::Domain->check( $case->{document} ), 'same from an object';
            my $loaded = eval { Selecto::Domain->parse($text) };
            is $loaded ? 1 : 0, $result->{valid} ? 1 : 0, 'loading agrees';
            is $result->{valid} ? 1 : 0, $case->{valid} ? 1 : 0, 'admission';
            my @warnings = grep { $_->{code} eq $fixture->{code} } @{ $result->{warnings} };
            is_deeply [ map { $_->{pointer} } @warnings ], $case->{pointers}, 'columns';
            for my $warning (@warnings) {
                my $pointer = $warning->{pointer};
                is $warning->{severity}, 'warning', 'severity';
                is_deeply $warning->{path}, [ split m{/}, substr( $pointer, 1 ) ], 'path';
                is $warning->{message}, qq{At "$pointer", $fixture->{reason}}, 'message';
                is $warning->{suggestion}, $fixture->{suggestion}, 'suggestion';
            }
        };
    }
};

subtest 'a join scope need not be a tenant' => sub {
    my $fixture = $json->decode( slurp('t/fixtures/tenant-advice.json') );
    my ($case) = grep { $_->{id} eq 'declared on join table' } @{ $fixture->{cases} };
    my $doc = $case->{document};
    delete $doc->{schemas}{links}{tenant_field};
    delete $doc->{schemas}{tags}{tenant_field};
    my $columns = sub { [ grep { /^possible_tenant_field / } @{ warned($doc) } ] };
    is_deeply $columns->(), [
        'possible_tenant_field /schemas/links/columns/place',
        'possible_tenant_field /schemas/other/columns/place',
        'possible_tenant_field /schemas/tags/columns/site'
    ], 'the source tenant is paired with place';
    $doc->{source}{associations}{tags}{through}{source_scope_key} = 'id';
    is_deeply $columns->(), ['possible_tenant_field /schemas/tags/columns/site'], 'unrelated scope';
};

subtest 'shared cases' => sub {
    my $bytes = slurp('t/fixtures/domain_check_tenant_paths_v1.json');
    is sha256_hex($bytes), '345b2cb3e83fd7f120e5e206aa2ba5ad39bdd91e3cf67a5476d990de7c9ec951',
      'the shared file, unchanged';
    my $cases = Cpanel::JSON::XS->new->utf8->decode($bytes)->{cases};
    is @$cases, 69, 'all cases';

    # Where Perl loads more or less than the cases expect, warnings or not: it loads
    # a primary key of several columns and refuses an owned child that does not match
    # all of it. It refuses a join table that is
    # the table of the root when no schema describes it.
    my @unmatched = ( 'invalid_domain ', 'invalid_domain /source/associations/lines/ownership' );
    my %errors    = (
        'composite-tenant-pair'        => [],
        'composite-scope-pair'         => [],
        'composite-second-tenant-pair' => [],
        'composite-unmatched-column'   => \@unmatched,
        'composite-missing-pair'       => \@unmatched,
        'root-as-tenant-join-table'    => ['invalid_tenant_field /writes/scope/tenant/field'],

        # The cases expect only what follows from it.
        'writable-child-undeclared' => ['invalid_relationship_ownership /writes/relationships/lines'],
    );

    # The cases are the same for every runtime and call each finding a warning. What is
    # unsafe is an error here. Without a tenant a join table hides nothing.
    my %stays = ( 'undefined-join-table' => 1 );
    my %refused;
    for my $case (@$cases) {
        my $id       = $case->{id};
        my $document = $case->{document};
        my $before   = $json->encode($document);
        my $result   = Selecto::Domain->check($document);
        # This corpus predates the separate tenant column cases.
        my ( @errors, @warnings );
        my $pointer = sub { join '', map { "/$_" } @{ $_[0]{path} } };
        for my $finding ( @{ $case->{expected_warnings} } ) {
            my $unsafe = $id =~ /\Aunknown-write/ && $finding->{code} eq 'unknown_domain_key' || !$stays{$id} && $finding->{code} =~
              /\A(?:shared_to_tenant|invalid_relationship_ownership|invalid_tenant_field|foreign_key_tenant_scope_undeclared)\z/;
            push @{ $unsafe ? \@errors : \@warnings }, "$finding->{code} " . $pointer->($finding);
        }
        @errors = () if $id eq 'owned-join-table-to-tenant';    # allowed since
        $refused{$_}++ for do { my %of = map { ( /\A(\S+)/ => 1 ) } @errors; keys %of };
        push @errors, @{ $errors{$id} // [ map { "$_->{code} " . $pointer->($_) } @{ $case->{expected_errors} } ] };
        is_deeply [ sort @{ said( $result->{errors} ) } ], [ sort @errors ], "$id: errors";
        is_deeply [ grep { !/^(?:possible_tenant_field|tenant_undeclared) / } @{ said( $result->{warnings} ) } ], \@warnings, "$id: warnings";
        ok !( grep { $_->{severity} ne 'warning' } @{ $result->{warnings} } ), "$id: severity";
        is $result->{domain},         $case->{expected_domain},         "$id: name";
        is $result->{schema_version}, $case->{expected_schema_version}, "$id: version";
        is $result->{fingerprint}, @errors ? undef : $case->{expected_fingerprint}, "$id: fingerprint"
          unless $errors{$id};
        is_deeply( Selecto::Domain->check($before), $result, "$id: the same from text" );
        is $json->encode($document), $before, "$id: the document is untouched";
        my $loaded = eval { Selecto::Domain->parse($document) };
        is $loaded ? 1 : 0, @errors ? 0 : 1, "$id: loading agrees with the check";
        is $loaded->fingerprint, $result->{fingerprint}, "$id: fingerprint as loaded"
          if $loaded && $result->{fingerprint};
    }
    note join ', ', map { "$_: $refused{$_}" } sort keys %refused;
};

subtest 'messages' => sub {
    my $document = orders();
    delete $document->{source}{associations}{lines}{ownership};
    my ( $finding, @more ) = @{ Selecto::Domain->check($document)->{errors} };
    is @more, 0, 'one error';
    is $finding->{message},
      'At "/schemas/line/associations/item", path "lines.item" leads from shared table order_lines'
      . ' to tenant table items. Start from items, declare the tenant column of order_lines, or'
      . ' declare it owned if it belongs to its parent.', 'the path, both tables and the ways out';
    like $finding->{suggestion}, qr/"ownership": "owned"/, 'and what to write';

    $document = orders();
    $document->{source}{columns}{id}{'miss~/key'} = 'private value';
    ($finding) = @{ Selecto::Domain->check($document)->{warnings} };
    is $finding->{pointer}, '/source/columns/id/miss~0~1key', 'an escaped pointer';
    unlike $json->encode($finding), qr/private value/, 'without the value';
};

subtest 'associations in a circle' => sub {
    my $document = orders();
    $document->{schemas}{item}{associations}{lines} =
      { queryable => 'line', owner_key => 'id', related_key => 'item_id', cardinality => 'many', ownership => 'owned' };
    is_deeply refused($document), [], 'a line belongs to both';
    delete $document->{schemas}{item}{associations}{lines}{ownership};
    is_deeply refused($document),
      [
        'invalid_relationship_ownership /schemas/item/associations/lines',
        'shared_to_tenant /schemas/line/associations/item'
      ],
      'owned on one path only';
};

subtest 'domains in write relationships' => sub {
    my $line = {
        schema_version => 2,
        name           => 'Lines',
        source         => { %{ orders()->{schemas}{line} } },
        schemas        => { item => orders()->{schemas}{item} },
    };
    my $document = orders();
    $document->{writes}{relationships}{lines} =
      { ownership => 'owned', cardinality => 'many', domain => $line };
    is_deeply refused($document), [], 'the domain of an owned child is that child, not a shared table';

    delete $document->{source}{associations}{lines}{ownership};
    is_deeply refused($document), [], 'the write relationship alone declares it';

    delete $document->{writes}{relationships}{lines}{ownership};
    is_deeply refused($document),
      [
        'shared_to_tenant /schemas/line/associations/item',
        'invalid_relationship_ownership /writes/relationships/lines',
        'shared_to_tenant /writes/relationships/lines/domain/source/associations/item'
      ],
      'a write relationship that says nothing is no declaration';

    # A write relationship without an association beside it.
    $document = orders();
    delete $document->{source}{associations};
    $document->{schemas} = {};
    $document->{writes}{relationships}{lines} =
      { ownership => 'owned', cardinality => 'many', parent_key => 'id', child_key => 'order_id', domain => $line };
    is_deeply refused($document), [], 'needs no association';
    my $leads = ['shared_to_tenant /writes/relationships/lines/domain/source/associations/item'];
    for my $change ( [ parent_key => 'org_id' ], [ ownership => 'shared_association' ] ) {
        my ( $key, $value ) = @$change;
        local $document->{writes}{relationships}{lines}{$key} = $value;
        is_deeply refused($document), $leads, "but a child: $key";
    }

    # The parts of a line, declared where the domain of the lines writes them.
    $document = orders();
    my $parts = { queryable => 'part', owner_key => 'id', related_key => 'line_id', cardinality => 'many' };
    my $part  = {
        source_table => 'parts',
        primary_key  => 'id',
        columns      => columns(qw(id line_id item_id)),
        associations => { item => { queryable => 'item', owner_key => 'item_id', related_key => 'id' } },
    };
    $document->{schemas}{line}{associations} = { parts => $parts };
    $document->{schemas}{part}               = $part;
    $line->{source}{associations} = { parts => {%$parts} };
    $line->{schemas}{part}        = $part;
    $line->{writes}{relationships}{parts} = { ownership => 'owned', cardinality => 'many' };
    $document->{writes}{relationships}{lines} =
      { ownership => 'owned', cardinality => 'many', domain => $line };
    is_deeply refused($document), [], 'also for the child of a child';
    delete $line->{writes};
    is_deeply refused($document),
      [
        'shared_to_tenant /schemas/part/associations/item',
        'shared_to_tenant /writes/relationships/lines/domain/schemas/part/associations/item'
      ],
      'and not without that declaration';
};

subtest 'query members' => sub {
    my $query   = { select => ['id'] };
    my %members = (
        ctes       => { stock  => { source => 'item', query => $query, join => { owner_key => 'id', related_key => 'id' } } },
        laterals   => { latest => { source => 'item', query => $query, correlations => { id => 'id' } } },
        subqueries => { some   => { source => 'item', query => $query, on => [ { left => 'id', right => 'id' } ] } },
    );
    my $document = orders();
    $document->{query_members} = \%members;
    is_deeply refused($document), [], 'a tenant root may read a table of the tenant';

    delete $document->{tenant};
    $document->{source}{source_table} = 'products';
    delete $document->{source}{associations};
    delete $document->{schemas}{line};
    my @leads = map { "shared_to_tenant /query_members/$_/source" } qw(ctes/stock laterals/latest subqueries/some);
    is_deeply refused($document), \@leads, 'a shared root may not';
    my $result = Selecto::Domain->check($document);
    like $result->{errors}[0]{message}, qr/"stock" leads from shared table products to tenant table items/, 'with both tables';
    delete $document->{schemas}{item}{tenant_field};
    is_deeply refused($document), [], 'a shared table may read a shared table';

    # In the domain of an owned child, and of one that is not declared as owned.
    my $line = {
        schema_version => 2,
        name           => 'Lines',
        source         => { %{ orders()->{schemas}{line} }, associations => {} },
        schemas        => { item => orders()->{schemas}{item} },
        query_members  => { ctes => $members{ctes} },
    };
    $document = orders();
    $document->{writes}{relationships}{lines} = { ownership => 'owned', cardinality => 'many', domain => $line };
    is_deeply refused($document), [], 'an owned child may read a table of the tenant';
    delete $document->{source}{associations}{lines}{ownership};
    delete $document->{writes}{relationships}{lines}{ownership};
    is_deeply refused($document),
      [
        'shared_to_tenant /schemas/line/associations/item',
        'invalid_relationship_ownership /writes/relationships/lines',
        'shared_to_tenant /writes/relationships/lines/domain/query_members/ctes/stock/source'
      ],
      'a shared one may not';

    for my $odd ( undef, 1, 'x', [], {}, { stock => undef }, { stock => { source => [] } }, { stock => { source => 'none' } } ) {
        $document = orders();
        delete $document->{tenant};
        $document->{query_members} = { ctes => $odd };
        ok eval { Selecto::Domain->check($document) }, 'a malformed member does not stop the check';
    }
};

subtest 'keys of several columns' => sub {
    my $document = orders();
    delete $document->{source}{primary_key};
    is_deeply warned($document), [], 'the default key is id';

    # A root with two tenant columns pairs each with the column of its name.
    $document = orders();
    $document->{tenant}              = { field => 'org_id', write_field => 'site_id' };
    $document->{source}{columns}     = columns(qw(id org_id site_id));
    $document->{source}{primary_key} = [qw(site_id id)];
    $document->{schemas}{line}{columns}      = columns(qw(id order_id item_id site_id));
    $document->{schemas}{line}{tenant_field} = 'site_id';
    my $result = Selecto::Domain->check($document);
    is_deeply [ $result->{errors}, $result->{warnings} ], [ [], [] ], 'the site is a part of the key';
};

subtest 'known keys' => sub {
    my $document = orders();
    $document->{source}{columns}{id}{$_} = 'x' for qw(name default_grouping sortable? precision);
    $document->{source}{columns}{id}{link} = { url_template => '/orders/{{id}}' };
    $document->{writes} = {
        operations    => { update => { enabled => JSON::PP::true(), feilds => [] } },
        relationships => { lines => { ownership => 'owned', cardinality => 'many', host_persisted => JSON::PP::true(), writeable => 1 } },
    };
    is_deeply said( Selecto::Domain->check($document)->{errors} ),
      [
        'unknown_domain_key /writes/operations/update/feilds',
        'unknown_domain_key /writes/relationships/lines/writeable'
      ],
      'only the misspelt ones';
};

subtest 'work and output stay small' => sub {
    my $document = orders();
    my $schemas  = $document->{schemas};
    my $long     = 'item_' . 'x' x 4_000;
    delete $document->{source}{associations}{lines}{ownership};
    $schemas->{item}{source_table} = $long;
    $schemas->{line}{associations}{"item$_"} = $schemas->{line}{associations}{item} for 1 .. 300;
    $schemas->{"other$_"} = $schemas->{item} for 1 .. 3000;
    my ($start) = times;
    my $result = Selecto::Domain->check($document);
    my ($end) = times;
    is scalar( grep { $_->{code} eq 'shared_to_tenant' } @{ $result->{errors} } ), 301, 'each step is reported';
    ok !( grep { length $_->{message} > 3000 } @{ $result->{errors} } ), 'with a short name';
    cmp_ok $end - $start, '<', 20, 'many schemas of one table are not compared with each other';
};

subtest 'command line' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $bad = orders();
    delete $bad->{source}{associations}{lines}{ownership};
    delete $bad->{source}{columns}{id}{description};
    my %file = ( good => orders(), bad => $bad );
    delete $file{good}{source}{columns}{id}{description};
    for my $name ( keys %file ) {
        open my $out, '>:raw', "$dir/$name.json" or die $!;
        print $out Cpanel::JSON::XS->new->utf8->encode( $file{$name} );
        close $out;
    }
    my $text = `$^X -Ilib bin/selecto-domain check --tenant-paths $dir/bad.json $dir/good.json`;
    is $? >> 8, 1, 'an unsafe domain is an error';
    is_deeply [ $text =~ /^(?:WARNING|ERROR) \S+ \[(\w+)\]/mg ], [qw(shared_to_tenant tenant_undeclared)], 'without the other advice';
    like $text, qr{^\Q$dir\E/bad\.json: invalid\nERROR /schemas/line/associations/item \[shared_to_tenant\]},
      'by file';
    like $text, qr{^\Q$dir\E/good\.json: valid\n\z}m, 'every file is named';
    system "$^X -Ilib bin/selecto-domain check --strict --tenant-paths $dir/good.json > $dir/out";
    is $? >> 8, 0, 'strict looks at these findings only';
};

done_testing;
