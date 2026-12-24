use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP    ();
use Selecto::Domain;
use Selecto::Domain::WriteContract;

# Of this process, so that a busy machine does not count.
sub cpu_time { my ( $user, $system ) = times; return $user + $system }

sub base_domain {
    my ( $name, $table, $with_desc ) = @_;
    $name      //= 'Items';
    $table     //= 'items';
    $with_desc //= 1;
    my $col = sub {
        $with_desc
          ? { type => $_[0], description => $_[1] }
          : { type => $_[0] };
    };
    return {
        schema_version => 2,
        name           => $name,
        source         => {
            source_table => $table,
            primary_key  => 'id',
            columns      => {
                id => $col->( 'integer', 'Identifier' ),
            }
        },
        schemas => {},
        joins   => {}
    };
}

sub nested_doc {
    my ($mutate) = @_;
    my $parent   = base_domain( 'Parents',  'parents' );
    my $child    = base_domain( 'Children', 'children' );
    $parent->{writes}{relationships}{child} = { domain => $child };
    $mutate->( $child, $parent ) if $mutate;
    return $parent;
}

sub has_finding {
    my ( $list, $code, $path, $pointer ) = @_;
    for my $f (@$list) {
        next unless $f->{code} eq $code;
        next if defined($pointer) && $f->{pointer} ne $pointer;
        next
          if defined($path)
          && join( "\0", @{ $f->{path} } ) ne join( "\0", @$path );
        return 1;
    }
    return 0;
}

# 1. Invalid tenant requirement (tenant: 5 and tenant_required: 5)
{
    my $doc = nested_doc( sub { $_[0]->{tenant} = 5 } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested tenant: 5 is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_tenant',
            [qw(writes relationships child domain tenant)],
            '/writes/relationships/child/domain/tenant'
        ),
        'nested tenant: 5 reports invalid_tenant at D/tenant'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested tenant: 5' );
}

{
    my $doc = nested_doc( sub { $_[0]->{tenant_required} = 5 } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested tenant_required: 5 is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_tenant_context',
            [qw(writes relationships child domain)],
            '/writes/relationships/child/domain'
        ),
        'nested tenant_required: 5 reports invalid_tenant_context at D'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested tenant_required: 5' );
}

# 2. rules: 5
{
    my $doc = nested_doc( sub { $_[0]->{rules} = 5 } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested rules: 5 is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_data_rules_contract',
            [qw(writes relationships child domain rules)],
            '/writes/relationships/child/domain/rules'
        ),
        'nested rules: 5 reports invalid_data_rules_contract at D/rules'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested rules: 5' );
}

# 3. Unresolved rule binding
{
    my $doc = nested_doc(
        sub {
            $_[0]->{rules} = {
                schema      => 'selecto.data_rules.v1',
                definitions => {},
                normalizers => {},
                bindings    => {
                    missing_check => {
                        operations => ['insert'],
                        rule       => { id => 'no_such_rule', version => 1 },
                        subject    => { scope => 'candidate', path => ['id'] },
                    }
                }
            };
        }
    );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested unresolved rule binding is invalid' );
    ok(
        has_finding(
            $res->{errors},
            'unresolved_rule_reference',
            [qw(writes relationships child domain rules bindings missing_check)],
            '/writes/relationships/child/domain/rules/bindings/missing_check'
        ),
        'nested unresolved rule binding reports unresolved_rule_reference at D/rules/bindings/N'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested unresolved rule binding' );
}

# 4. Unknown top-level key
{
    my $doc = nested_doc( sub { $_[0]->{unexpected_key} = 1 } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested unknown top-level key is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'unknown_domain_key',
            [qw(writes relationships child domain unexpected_key)],
            '/writes/relationships/child/domain/unexpected_key'
        ),
        'nested unknown top-level key reports unknown_domain_key at D/K'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested unknown top-level key' );
}

# 5. Missing source
{
    my $doc = nested_doc( sub { delete $_[0]->{source} } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested missing source is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_domain',
            [qw(writes relationships child domain)],
            '/writes/relationships/child/domain'
        ),
        'nested missing source reports invalid_domain at D'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested missing source' );
}

# 6. schema_version: 7
{
    my $doc = nested_doc(
        sub {
            $_[0]->{schema_version} = 7;
            $_[0]->{source}{fields} = ['id'];
        }
    );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested schema_version: 7 is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_schema_version',
            [qw(writes relationships child domain schema_version)],
            '/writes/relationships/child/domain/schema_version'
        ),
        'nested schema_version: 7 reports invalid_schema_version at D/schema_version'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested schema_version: 7' );
}

# 7. Scalar nested domain (domain: 5 and domain: null)
for my $bad_domain ( 5, undef ) {
    my $label = defined($bad_domain) ? $bad_domain : 'null';
    my $doc =
      nested_doc( sub { $_[1]->{writes}{relationships}{child}{domain} = $bad_domain } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, "scalar/null nested domain ($label) is invalid" );
    ok(
        has_finding(
            $res->{errors}, 'invalid_domain',
            [qw(writes relationships child domain)],
            '/writes/relationships/child/domain'
        ),
        "nested domain ($label) reports invalid_domain at D"
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        "load refuses nested domain ($label)" );
}

# 8. Null column type
{
    my $doc =
      nested_doc( sub { $_[0]->{source}{columns}{id}{type} = undef } );
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'nested null column type is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_domain',
            [qw(writes relationships child domain source columns id)],
            '/writes/relationships/child/domain/source/columns/id'
        ),
        'nested null column type reports invalid_domain at D/source/columns/F'
    );
    ok( !eval { Selecto::Domain->parse($doc); 1 },
        'load refuses nested null column type' );
}

# Association write shorthand (source.associations.N.write) reports at authored location
{
    my $doc = base_domain( 'Parents', 'parents' );
    $doc->{schemas}{children} = {
        source_table => 'children',
        primary_key  => 'id',
        columns      => {
            id        => { type => 'integer', description => 'ID' },
            parent_id => { type => 'integer', description => 'Parent' },
        },
    };
    my $child = base_domain( 'Children', 'children' );
    $child->{tenant} = 5;
    $doc->{source}{associations}{children} = {
        queryable   => 'children',
        owner_key   => 'id',
        related_key => 'parent_id',
        write       => {
            writable => JSON::PP::true,
            domain   => $child,
        },
    };
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'association write shorthand nested error is invalid' );
    ok(
        has_finding(
            $res->{errors}, 'invalid_tenant',
            [qw(source associations children write domain tenant)],
            '/source/associations/children/write/domain/tenant'
        ),
        'Domain->check reports association write shorthand nested error at authored path'
    );
    my $wc = Selecto::Domain::WriteContract->validate($doc);
    ok( !$wc->{valid}, 'WriteContract refuses association write shorthand nested error' );
    ok(
        has_finding(
            $wc->{errors}, 'invalid_tenant',
            [qw(source associations children write domain tenant)]
        ),
        'WriteContract reports association write shorthand nested error at authored path'
    );
}

# Independent collection: root v2 error + nested error both reported
{
    my $doc = nested_doc( sub { $_[0]->{rules} = 5 } );
    $doc->{tenant} = 5;
    my $res = Selecto::Domain->check($doc);
    ok( !$res->{valid}, 'root and nested errors both invalid' );
    ok(
        has_finding( $res->{errors}, 'invalid_tenant', ['tenant'], '/tenant' ),
        'root error preserved'
    );
    ok(
        has_finding(
            $res->{errors}, 'invalid_data_rules_contract',
            [qw(writes relationships child domain rules)],
            '/writes/relationships/child/domain/rules'
        ),
        'nested error collected even when root fails v2 admission'
    );
}

# Nested warnings: all 4 warning codes apply inside D
{
    my $doc = nested_doc(
        sub {
            my ($c) = @_;
            $c->{schema_version} = 1;
            $c->{source}{fields} = ['id'];
            delete $c->{source}{columns}{id}{description};
            $c->{schemas}{orphan} = {
                source_table => 'orphans',
                primary_key  => 'id',
                fields       => ['id'],
                columns      => {
                    id => { type => 'integer', description => 'Orphan ID' }
                }
            };
            $c->{joins}{unused_j} = { type => 'left' };
        }
    );
    my $res = Selecto::Domain->check($doc);
    ok( $res->{valid}, 'warnings inside nested domain do not invalidate' );
    ok(
        has_finding(
            $res->{warnings}, 'domain_schema_deprecated',
            [qw(writes relationships child domain schema_version)],
            '/writes/relationships/child/domain/schema_version'
        ),
        'nested domain_schema_deprecated warning at D/schema_version'
    );
    ok(
        has_finding(
            $res->{warnings},
            'missing_field_description',
            [qw(writes relationships child domain source columns id description)],
            '/writes/relationships/child/domain/source/columns/id/description'
        ),
        'nested missing_field_description warning at D/source/columns/F/description'
    );
    ok(
        has_finding(
            $res->{warnings}, 'unused_schema',
            [qw(writes relationships child domain schemas orphan)],
            '/writes/relationships/child/domain/schemas/orphan'
        ),
        'nested unused_schema warning at D/schemas/S'
    );
    ok(
        has_finding(
            $res->{warnings}, 'unused_join',
            [qw(writes relationships child domain joins unused_j)],
            '/writes/relationships/child/domain/joins/unused_j'
        ),
        'nested unused_join warning at D/joins/J'
    );
}

# 15-level chain: linear time + 48 warnings (16 levels * 3 columns) + deep error
{
    my $make_level = sub {
        my ( $name, $with_desc ) = @_;
        my $col = sub {
            $with_desc
              ? { type => $_[0], description => 'col' }
              : { type => $_[0] };
        };
        return {
            schema_version => 2,
            name           => $name,
            source         => {
                source_table => lc($name),
                primary_key  => 'id',
                columns      => {
                    id        => $col->('integer'),
                    parent_id => $col->('integer'),
                    label     => $col->('string'),
                }
            },
            schemas => {},
            joins   => {},
        };
    };

    my $root = $make_level->( 'Level0', 0 );
    my $cur  = $root;
    for my $depth ( 1 .. 15 ) {
        my $next = $make_level->( "Level$depth", 0 );
        $cur->{writes}{relationships}{child} = { domain => $next };
        $cur = $next;
    }

    my $t0  = cpu_time();
    my $res = Selecto::Domain->check($root);
    my $dt  = cpu_time() - $t0;
    ok( $res->{valid}, '15-level valid chain passes check' );
    is( scalar @{ $res->{warnings} },
        48, '15-level chain reports all 48 nested missing_field_description warnings' );
    cmp_ok( $dt, '<', 5,
        sprintf( '15-level chain completes linearly (%.3fs < 5s)', $dt ) );

    # Now inject an error at level 15
    $cur->{unexpected_deep_key} = 1;
    my @expected_path = ( ( qw(writes relationships child domain) ) x 15, 'unexpected_deep_key' );
    my $expected_ptr  = '/' . join( '/', @expected_path );
    my $t1            = cpu_time();
    my $bad_res       = Selecto::Domain->check($root);
    my $dt1           = cpu_time() - $t1;
    ok( !$bad_res->{valid}, '15-level chain with deep error is invalid' );
    ok(
        has_finding(
            $bad_res->{errors}, 'unknown_domain_key',
            \@expected_path,    $expected_ptr
        ),
        '15-level deep error retains full nested path'
    );
    ok( !eval { Selecto::Domain->parse($root); 1 },
        'load refuses 15-level deep error' );
    cmp_ok( $dt1, '<', 5,
        sprintf( '15-level error check completes linearly (%.3fs < 5s)', $dt1 ) );
}

# Branching tree: depth 4, branching factor 3 (121 domains total)
{
    my $build_tree;
    $build_tree = sub {
        my ( $depth, $id ) = @_;
        my $d = base_domain( "Node_$id", "node_$id", 1 );
        return $d if $depth == 0;
        for my $branch ( 1 .. 3 ) {
            $d->{writes}{relationships}{"b$branch"} = {
                domain => $build_tree->( $depth - 1, "${id}_${branch}" )
            };
        }
        return $d;
    };

    my $tree = $build_tree->( 4, 'r' );
    my $t0   = cpu_time();
    my $res  = Selecto::Domain->check($tree);
    my $dt   = cpu_time() - $t0;
    ok( $res->{valid}, 'branching tree (121 domains) passes check' );
    is_deeply( $res->{warnings}, [], 'branching tree has no warnings' );
    cmp_ok( $dt, '<', 5,
        sprintf( 'branching tree completes linearly (%.3fs < 5s)', $dt ) );

    # Inject a leaf error in one branch
    my $leaf =
      $tree->{writes}{relationships}{b2}{domain}{writes}{relationships}{b3}
      {domain}{writes}{relationships}{b1}{domain}{writes}{relationships}{b2}
      {domain};
    $leaf->{source}{columns}{id}{type} = undef;
    my $bad_res = Selecto::Domain->check($tree);
    ok( !$bad_res->{valid}, 'branching tree with leaf null column type is invalid' );
    ok(
        has_finding(
            $bad_res->{errors},
            'invalid_domain',
            [
                qw(
                  writes relationships b2 domain
                  writes relationships b3 domain
                  writes relationships b1 domain
                  writes relationships b2 domain
                  source columns id
                )
            ],
            '/writes/relationships/b2/domain/writes/relationships/b3/domain/writes/relationships/b1/domain/writes/relationships/b2/domain/source/columns/id'
        ),
        'branching tree leaf error retains exact nested path'
    );
    ok( !eval { Selecto::Domain->parse($tree); 1 },
        'load refuses branching tree leaf error' );
}

# Review regressions: full admission includes shapes that do not participate in
# query construction, explicit nulls, and schema-1 required root declarations.
sub signatures {
    return [ map { +{ code => $_->{code}, path => $_->{path} } }
          @{ $_[0]{errors} } ];
}

for my $version (1, 2) {
    for my $registry (qw(schemas joins writes actions)) {
        my $doc = nested_doc(sub {
            $_[0]{schema_version} = $version;
            $_[0]{source}{fields} = ['id'] if $version == 1;
            $_[0]{$registry} = undef;
        });
        is_deeply(signatures(Selecto::Domain->check($doc)),
            [{code => 'invalid_domain', path => [qw(writes relationships child domain)]}],
            "schema $version explicitly null $registry registry refuses at D");
        ok(!eval { Selecto::Domain->parse($doc); 1 },
            "load refuses schema $version explicitly null $registry registry");
    }
    for my $case (
        [ missing_name => sub { delete $_[0]{name} }, 'invalid_domain', [] ],
        [ null_rules => sub { $_[0]{rules} = undef },
            'invalid_data_rules_contract', ['rules'] ],
        [ unused_scalar_schema => sub { $_[0]{schemas}{unused} = 5 },
            'invalid_domain', [] ],
        [ unused_null_type => sub {
            $_[0]{schemas}{'a~/b'} = {
                source_table => 'unused', fields => ['id'],
                columns => { id => { type => undef, description => 'ID' } }
            };
            delete $_[0]{schemas}{'a~/b'}{fields} if $version == 2;
        }, 'invalid_domain', [ 'schemas', 'a~/b', 'columns', 'id' ] ],
        [ unused_unknown_key => sub {
            $_[0]{schemas}{'a~/b'} = {
                source_table => 'unused', fields => ['id'],
                columns => { id => { type => 'integer', description => 'ID' } },
                unexpected => 1
            };
            delete $_[0]{schemas}{'a~/b'}{fields} if $version == 2;
        }, 'unknown_domain_key', [ 'schemas', 'a~/b', 'unexpected' ] ],
      )
    {
        my ( $label, $mutate, $code, $path ) = @$case;
        my $doc = nested_doc(sub {
            $_[0]{schema_version} = $version;
            $_[0]{source}{fields} = ['id'] if $version == 1;
            $mutate->($_[0]);
        });
        my $result = Selecto::Domain->check($doc);
        is_deeply( signatures($result),
            [{ code => $code, path => [qw(writes relationships child domain), @$path] }],
            "schema $version nested $label has the exact admission finding" );
        ok( !eval { Selecto::Domain->parse($doc); 1 },
            "load refuses schema $version nested $label" );
    }
}

# A malformed v2 source and independent tenancy findings must coexist.
{
    my $doc = nested_doc(sub {
        $_[0]{source} = [];
        $_[0]{tenant} = { field => 'id' };
    });
    is_deeply( signatures(Selecto::Domain->check($doc)), [
        { code => 'invalid_domain', path => [qw(writes relationships child domain)] },
        { code => 'invalid_tenant_field', path => [qw(writes relationships child domain tenant field)] }
    ], 'source shape does not suppress the independent static tenant finding' );
}

# Row metadata needs only its local relation. It must not start another nested
# admission walk after the domain loader has already admitted those children.
{
    my $root = base_domain('Root');
    my $cur = $root;
    for my $depth (1 .. 7) {
        $cur->{writes}{unique_keys} = {};
        my $child = base_domain("Child$depth");
        $cur->{writes}{relationships}{child}{domain} = $child;
        $cur = $child;
    }
    my $original = \&Selecto::Domain::_parse;
    for my $mode (qw(check parse)) {
        my %visits;
        {
            no warnings 'redefine';
            local *Selecto::Domain::_parse = sub {
                my ( $class, $doc, %options ) = @_;
                ++$visits{$doc->{name}}
                  if ref($doc) eq 'HASH' && !$options{_schema_v2_admission};
                return $original->(@_);
            };
            my $value = Selecto::Domain->$mode($root);
            ok( $mode eq 'parse' || $value->{valid}, "$mode admits governed chain" );
        }
        is_deeply( \%visits, { map { $_ => 1 } ('Root', map { "Child$_" } 1 .. 7) },
            "$mode processes every domain exactly once, including governed row metadata" );
    }
}

# These formerly escaped the public load boundary as Perl dereference errors.
{
    for my $number (9_007_199_254_740_993, -9_007_199_254_740_993) {
        for my $root_version (1, 2) {
            my $doc = nested_doc(sub { $_[0]{extensions}{n} = $number });
            $doc->{schema_version} = $root_version;
            $doc->{source}{fields} = ['id'] if $root_version == 1;
            my @paths = $root_version == 2 ? ([]) : ();
            push @paths, [qw(writes relationships child domain)];
            is_deeply(signatures(Selecto::Domain->check($doc)),
                [map { +{code => 'domain_fingerprint_unrepresentable', path => $_} } @paths],
                'unrepresentable integer marks exactly its containing schema-2 domains');
            ok(!eval { Selecto::Domain->parse($doc); 1 },
                'load refuses an unrepresentable nested fingerprint body');
        }
    }
    my $doc = nested_doc(sub { $_[0]{extensions}{n} = 9_007_199_254_740_992 });
    ok(Selecto::Domain->check($doc)->{valid}, 'the exact integer boundary remains representable');
    my $fingerprint = Selecto::Domain::SchemaV2->fingerprint(
        $doc->{writes}{relationships}{child}{domain});
    $doc->{writes}{relationships}{child}{domain}{domain_fingerprint} = $fingerprint;
    ok(Selecto::Domain->check($doc)->{valid}, 'nested declared fingerprint uses the complete authored body');
    my $bad = nested_doc(sub { $_[0]{extensions}{n} = 9_007_199_254_740_993 });
    $bad->{tenant} = 5;
    ok(has_finding(Selecto::Domain->check($bad)->{errors}, 'invalid_tenant', ['tenant']),
        'JCS refusal does not suppress independent shape findings');
}

for my $version (1, 3, 1.5, '2') {
    for my $key (qw(fields columns)) {
        for my $bad ({}, [], 5, 'bad', JSON::PP::true) {
            next if ($key eq 'fields' && ref($bad) eq 'ARRAY')
              || ($key eq 'columns' && ref($bad) eq 'HASH');
            my $doc = base_domain('Malformed');
            $doc->{schema_version} = $version;
            $doc->{source}{fields} = ['id'];
            $doc->{source}{$key} = $bad;
            my $loaded = eval { Selecto::Domain->parse($doc) };
            my $error = $@;
            ok( !$loaded && Scalar::Util::blessed($error)
                  && $error->isa('Selecto::Error'),
                "malformed schema $version $key has a structured load refusal" );
        }
    }
}
for my $bad ([], 5, 'bad', JSON::PP::true) {
    my $doc = base_domain('MalformedAction');
    $doc->{actions}{submit} = $bad;
    my $loaded = eval { Selecto::Domain->parse($doc) };
    my $error = $@;
    ok( !$loaded && Scalar::Util::blessed($error)
          && $error->isa('Selecto::Error'),
        'malformed action has a structured load refusal' );
}

# Swapping containers at each authored depth must return a result, and load
# must either agree or throw its documented structured refusal.
{
    require Scalar::Util;
    my $json = JSON::PP->new->canonical->allow_nonref;
    my $root = base_domain('Root');
    my $cur = $root;
    for (1 .. 3) {
        my $child = base_domain("Child$_");
        $cur->{writes}{relationships}{child}{domain} = $child;
        $cur = $child;
    }
    my @paths;
    my $walk;
    $walk = sub {
        my ($node, $path) = @_;
        push @paths, $path;
        if (ref($node) eq 'HASH') {
            $walk->($node->{$_}, [@$path, $_]) for sort keys %$node;
        } elsif (ref($node) eq 'ARRAY') {
            $walk->($node->[$_], [@$path, $_]) for 0 .. $#$node;
        }
    };
    $walk->($root, []);
    undef $walk;
    my @bad;
    for my $path (@paths) {
        for my $swap ({}, [], undef, 5, 'bad', JSON::PP::true) {
            my $doc = $json->decode($json->encode($root));
            if (@$path) {
                my $holder = $doc;
                $holder = $holder->{$path->[$_]} for 0 .. $#$path - 1;
                $holder->{$path->[-1]} = $swap;
            } else { $doc = $swap }
            my $text = $json->encode($doc);
            my $result = eval { Selecto::Domain->check($text) };
            my $crash = $@;
            my $loaded = eval { Selecto::Domain->parse($text) };
            my $error = $@;
            push @bad, $path if $crash || !$result
              || (!!$loaded != !!$result->{valid})
              || ($error && !(Scalar::Util::blessed($error) && $error->isa('Selecto::Error')));
        }
    }
    is_deeply( \@bad, [], 'all container/scalar swaps at every nested path are total and load agrees' );
}

{
    my $doc = nested_doc(sub {
        $_[0]{schemas}{"s$_"} = [] for 1 .. 20_000;
    });
    my $start = cpu_time();
    my $result = Selecto::Domain->check($doc);
    is_deeply( signatures($result),
        [{ code => 'invalid_domain', path => [qw(writes relationships child domain)] }],
        '20k malformed nested registry entries refuse at the domain root' );
    cmp_ok(cpu_time() - $start, '<', 10, '20k invalid shapes stay bounded');
}

{
    my $build;
    $build = sub {
        my ($depth, $name) = @_;
        my $doc = base_domain($name);
        $doc->{writes}{relationships}{"b$_"}{domain} = $build->($depth - 1, "${name}_$_")
          for $depth ? (1 .. 3) : ();
        return $doc;
    };
    my $doc = $build->(6, 'Root');
    undef $build;
    my $started = cpu_time();
    ok(Selecto::Domain->check($doc)->{valid},
        '1093 valid nested domains do not consume one expression-sized copy budget');
    ok(eval { Selecto::Domain->parse($doc); 1 }, 'load admits the same 1093-domain tree');
    cmp_ok(cpu_time() - $started, '<', 15, 'large branching check and load remain bounded');
}

done_testing;
