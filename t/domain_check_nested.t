use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP    ();
use Time::HiRes qw(time);
use Selecto::Domain;
use Selecto::Domain::WriteContract;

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

    my $t0  = time;
    my $res = Selecto::Domain->check($root);
    my $dt  = time - $t0;
    ok( $res->{valid}, '15-level valid chain passes check' );
    is( scalar @{ $res->{warnings} },
        48, '15-level chain reports all 48 nested missing_field_description warnings' );
    cmp_ok( $dt, '<', 5,
        sprintf( '15-level chain completes linearly (%.3fs < 5s)', $dt ) );

    # Now inject an error at level 15
    $cur->{unexpected_deep_key} = 1;
    my @expected_path = ( ( qw(writes relationships child domain) ) x 15, 'unexpected_deep_key' );
    my $expected_ptr  = '/' . join( '/', @expected_path );
    my $t1            = time;
    my $bad_res       = Selecto::Domain->check($root);
    my $dt1           = time - $t1;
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
    my $t0   = time;
    my $res  = Selecto::Domain->check($tree);
    my $dt   = time - $t0;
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

done_testing;
