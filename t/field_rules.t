use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use FindBin  qw($Bin);
use Selecto::Domain;
use Selecto::Domain::DSL;
use Selecto::FieldRules;
use Selecto::DataRules;
use Selecto::Limits;

sub domain {
    my ( $writes, $actions, $top ) = @_;
    return {
        schema_version => 1,
        name           => 'Rules',
        source         => {
            source_table => 'rules',
            primary_key  => 'id',
            fields       =>
              [qw(id quantity reference email confirmation status tracking)],
            columns => {
                map {
                    $_ => { type => $_ eq 'id'
                          || $_ eq 'quantity' ? 'integer' : 'string' }
                } qw(id quantity reference email confirmation status tracking)
            },
            associations => {}
        },
        schemas => {},
        writes  => $writes  // {},
        actions => $actions // {},
        defined($top) ? ( rules => $top ) : ()
    };
}

sub evaluate {
    my ( $raw, $subject, %options ) = @_;
    return Selecto::Domain->parse( $raw, strict => 1 )->rules->evaluate(
        stage     => 'candidate',
        operation => 'insert',
        subject   => $subject,
        %options
    );
}

sub failcode {
    my ($r) = @_;
    my ($o) = grep { defined $_->{code} } @{ $r->{outcomes} };
    return $o ? $o->{code} : undef;
}
my $raw = domain(
    {
        fields => {
            quantity => {
                rules => [ { gt => 0, message => 'Use a positive quantity.' } ]
            }
        }
    }
);
my $d = Selecto::Domain->parse( $raw, strict => 1 );
my $r = $d->rules->evaluate(
    stage     => 'candidate',
    operation => 'insert',
    subject   => { quantity => 0 }
);
is_deeply(
    [ sort keys %$r ],
    [ sort qw(schema disposition values outcomes obligations) ],
    'only the portable result envelope'
);
is( $r->{disposition},             'failed',      'field rule is evaluated' );
is( $r->{outcomes}[0]{binding_id}, 'quantity.gt', 'stable check id' );
is(
    $r->{outcomes}[0]{message},
    'Use a positive quantity.',
    'authored message survives compilation'
);
is( $d->rules->explain->[0]{origin},
    'field rule', 'explain preserves nonsemantic origin' );
is( $d->rules->explain->[0]{host_requirements}[0],
    'complete_candidate', 'candidate requirement is visible' );
is( $raw->{writes}{fields}{quantity}{rules}[0]{gt},
    0, 'caller authoring is unchanged' );
my $alias = domain(
    {
        fields => {
            quantity =>
              { validators => [ [ 'number', [ [ 'greater_than', 0 ] ] ] ] }
        }
    }
);
my $canonical =
  domain( { fields => { quantity => { rules => [ { gt => 0 } ] } } } );
is(
    Selecto::Domain->parse($alias)->rules->fingerprint,
    Selecto::Domain->parse($canonical)->rules->fingerprint,
    'deprecated alias has identical fingerprint'
);
is(
    Selecto::Domain->parse($alias)->rules->explain->[0]{origin},
    'validator alias',
    'alias origin remains inspectable'
);
my $normalized = domain(
    {
        fields => {
            confirmation => {
                normalize => [ 'trim', 'lowercase' ],
                rules     => [ { equals_field => 'email' } ]
            },
            email => {
                normalize => [ 'trim', 'lowercase' ],
                rules     => [
                    {
                        pattern => '[a-z]+',
                        when    => { not_null => JSON::PP::true }
                    }
                ]
            }
        }
    }
);
is(
    evaluate( $normalized, { email => ' X ', confirmation => 'x' } )
      ->{disposition},
    'passed',
    'cross-field comparison sees all normalized locations'
);
my $once = domain(
    {
        fields => {
            reference => {
                normalize => [ 'trim', 'empty_to_null' ],
                rules     => [
                    { present => JSON::PP::true },
                    { id      => 'second', eq => undef }
                ]
            }
        }
    }
);
is( evaluate( $once, { reference => ' ' } )->{disposition},
    'passed', 'shared pipeline runs once and stops after empty_to_null' );
my $optional = domain(
    {
        fields => {
            email => {
                normalize => [ 'trim', 'lowercase' ],
                rules     => [
                    {
                        pattern => '[a-z]+',
                        when    => { not_null => JSON::PP::true }
                    }
                ]
            }
        }
    }
);

for my $subject ( {}, { email => undef } ) {
    is( evaluate( $optional, $subject )->{disposition},
        'passed',
        'missing/null skips pipeline; generated location binding still applies' );
}
is( failcode( evaluate( $optional, { email => 42 } ) ),
    'normalization_error', 'normalizer type failure uses normalization_error' );
my $shipping = domain(
    {
        fields => {
            tracking => {
                rules => [
                    {
                        nonblank => JSON::PP::true,
                        when     => { field => 'status', eq => 'shipped' }
                    }
                ]
            }
        }
    }
);
is( evaluate( $shipping, { status => 'draft' } )->{disposition},
    'not_applicable', 'other-field condition skips' );
is( failcode( evaluate( $shipping, { status => 'shipped' } ) ),
    'invalid_type', 'other-field condition catches missing required value' );
my $s = Selecto::Domain->parse($shipping)->rules;
is_deeply(
    $s->consumed_paths( 'candidate', 'insert' ),
    [ ['tracking'], ['status'], [ 'status', { complete => 1 } ] ],
    'path.test exposes absolute dependencies'
);
for my $value ( 1, '1.25', '-0.0001' ) {
    my $decimal = domain(
        { fields => { quantity => { rules => [ { type => 'decimal' } ] } } } );
    is( evaluate( $decimal, { quantity => $value } )->{disposition},
        'passed', 'exact decimal kind admitted' );
}
my $float = unpack( 'F', pack( 'F', 1.25 ) );
is(
    failcode(
        evaluate(
            domain(
                {
                    fields =>
                      { quantity => { rules => [ { type => 'decimal' } ] } }
                }
            ),
            { quantity => $float }
        )
    ),
    'invalid_type',
    'binary float rejected as decimal'
);
my $advisory = domain(
    {
        fields => {
            quantity => {
                rules =>
                  [ { gt => 0, enforcement => 'advisory' }, { lt => 10 } ]
            }
        }
    }
);
$r = evaluate( $advisory, { quantity => 0 } );
is( $r->{disposition},          'passed', 'advisory failure does not block' );
is( scalar @{ $r->{outcomes} }, 2,        'all outcomes retained' );
is( $r->{outcomes}[0]{disposition}, 'failed', 'advisory failure reported' );

for my $bad (
    [ { validations => [] }, qr/writes.validations.*field rules/ ],
    [ { constraints => [] }, qr/list writes.constraints.*field rules/ ],
    [ { constraints => { unknown => {} } }, qr/constraints\.unknown: this key of the write settings is not known/ ],
    [
        {
            fields =>
              { quantity => { validators => [ [ 'confirmation', {} ] ] } }
        },
        qr/equals_field/
    ],
    [
        {
            fields =>
              { quantity => { validators => [ [ 'required_if', {} ] ] } }
        },
        qr/when/
    ],
    [
        { fields => { quantity => { rules => [ { gt => 0 }, { gt => 1 } ] } } },
        qr/explicit id/
    ],
    [
        { fields => { quantity => { rules => [ { gt => 0, lt => 10 } ] } } },
        qr/exactly one check/
    ],
    [
        { fields => { quantity => { rules => [ { gt => $float } ] } } },
        qr/integer|exact/
    ],
  )
{
    eval { Selecto::Domain->parse( domain( $bad->[0] ) ) };
    like( "$@", $bad->[1],
        'domain load refuses unsupported declaration with replacement' );
}
my $dsl =
  Selecto::Domain::DSL->new->field_rule( quantity => gt => 0 )
  ->normalize_field( email => 'trim', 'lowercase' )
  ->input_rule( change => 'confirmation' => equals_field => 'email' )
  ->relationship_rule( items => count => { min => 1, max => 50 } );
is_deeply(
    $dsl->build->{writes}{fields}{quantity}{rules},
    [ { gt => 0 } ],
    'DSL uses natural named hash arguments'
);
subtest 'normalizer conflicts, deduplication and order independence' => sub {
    my ($lowered) = Selecto::FieldRules->lower(
        domain(
            {
                fields => {
                    reference => {
                        normalize => ['trim'],
                        rules     =>
                          [ { present => JSON::PP::true }, { type => 'text' } ]
                    }
                }
            }
        )
    );
    my $rules     = Selecto::DataRules->parse( $lowered->{rules} );
    my $calls     = 0;
    my $normalize = \&Selecto::DataRules::_normalize;
    {
        no warnings 'redefine';
        local *Selecto::DataRules::_normalize =
          sub { ++$calls; goto &$normalize };
        is(
            $rules->evaluate(
                stage     => 'candidate',
                operation => 'insert',
                subject   => { reference => ' x ' }
            )->{disposition},
            'passed',
            'both tests see normalized value'
        );
    }
    is( $calls, 1, 'shared location pipeline executes exactly once' );
    my $bad = $lowered->{rules};
    $bad->{normalizers}{other} = {
        version => 1,
        steps   => [ { op => 'text.lowercase', profile => 'ascii_v1' } ]
    };
    $bad->{bindings}{'reference.type'}{normalizer} =
      { id => 'other', version => 1 };
    eval { Selecto::DataRules->parse($bad) };
    is( $@->code, 'conflicting_normalizers',
        'conflicting pipelines fail at load' );
    my $explain = $d->rules->explain;
    $explain->[0]{test}{bound} = 99;
    is( $d->rules->explain->[0]{test}{bound},
        0, 'explain is an independent copy' );
    my $bare =
      domain( { fields => { reference => { normalize => ['trim'] } } } );
    is( evaluate( $bare, { reference => ' x ' } )->{values}{reference},
        'x', 'normalize-only location executes its tautological binding' );
    is( evaluate( $bare, {} )->{disposition},
        'passed', 'normalize-only binding preserves missingness' );
};
subtest 'path.test charges resources behind false and advisory branches' =>
  sub {
    my $raw = {
        schema      => 'selecto.data_rules.v1',
        definitions => {
            r => {
                version => 1,
                test    => {
                    op    => 'any',
                    rules => [
                        { op => 'presence.required' },
                        {
                            op   => 'path.test',
                            path => ['other'],
                            test => { op => 'number.gt', bound => '0' }
                        }
                    ]
                }
            }
        },
        normalizers => {},
        bindings    => {
            r => {
                subject     => { scope => 'candidate', path    => ['value'] },
                rule        => { id    => 'r',         version => 1 },
                enforcement => 'advisory',
                condition   => { op => 'presence.absent' }
            }
        }
    };
    my $r = Selecto::DataRules->parse($raw)->evaluate(
        stage   => 'candidate',
        subject => { value => 1, other => '9' x 1025 }
    );
    is( $r->{disposition}, 'error',
'false/advisory/successful sibling cannot hide related resource exhaustion'
    );
    is( $r->{outcomes}[0]{code},
        'evaluation_limit', 'resource error wins over logical codes' );
  };
subtest 'resource diagnostics identify an applicable stage binding' => sub {
    my $raw = domain(
        {
            fields => {
                quantity  => { rules => [ { gt => 0 } ] },
                reference =>
                  { rules => [ { eq => 'accepted', stage => 'evidence' } ] }
            }
        }
    );
    my $r = evaluate( $raw, { reference => 'x' x 4097 }, stage => 'evidence' );
    is( $r->{disposition}, 'error',
        'unavailable stage cannot conceal resource exhaustion' );
    is( $r->{outcomes}[0]{binding_id},
        'reference.eq', 'resource outcome identifies the evidence binding' );
};
subtest 'simple query constructors refuse ignored write declarations' => sub {
    eval {
        Selecto::Domain->new(
            name   => 'Simple',
            table  => 'items',
            fields => { id          => 'integer' },
            writes => { validations => [] }
        );
    };
    is( $@->code, 'invalid_field_rules',
        'native constructor cannot ignore declared policies' );
    eval {
        Selecto::Domain->parse(
            {
                name   => 'Simple',
                source => { table  => 'items', fields => { id => 'integer' } },
                writes => { fields => { id => { rules => [ { gt => 0 } ] } } }
            }
        );
    };
    like( "$@", qr/source.source_table/,
        'simple wire form names canonical authoring replacement' );
};
subtest 'compiled optional defaults have one canonical representation' => sub {
    my $raw = {
        schema      => 'selecto.data_rules.v1',
        definitions => {
            r => {
                version => 1,
                test    => { op => 'number.range', min => '0', max => '2' }
            }
        },
        normalizers => {},
        bindings    => {
            r => {
                subject => { scope => 'input', path    => ['quantity'] },
                rule    => { id    => 'r',     version => 1 }
            }
        }
    };
    my $implicit = Selecto::DataRules->parse($raw)->fingerprint;
    $raw->{definitions}{r}{test}{include_min} = JSON::PP::true;
    $raw->{definitions}{r}{test}{include_max} = JSON::PP::true;
    is( Selecto::DataRules->parse($raw)->fingerprint,
        $implicit,
        'range inclusion defaults are explicit in compiled semantics' );
    $raw->{definitions}{r}{test} = { op => 'text.length', min => 1 };
    $implicit                    = Selecto::DataRules->parse($raw)->fingerprint;
    $raw->{definitions}{r}{test}{unit} = 'unicode_scalar';
    is( Selecto::DataRules->parse($raw)->fingerprint,
        $implicit,
        'text length unit default is explicit in compiled semantics' );
};
subtest 'constraint maps require actual enforcement' => sub {
    my $raw = domain(
        { constraints => { optimistic_lock => { field => 'quantity' } } } );
    eval { Selecto::Domain->parse($raw) };
    like(
        "$@",
        qr/required writes.row_revision/,
        'bare optimistic lock names its enforced replacement'
    );
    $raw->{writes}{row_revision} =
      { column => 'quantity', required => JSON::PP::true };
    ok( Selecto::Domain->parse($raw),
'map optimistic_lock remains accepted beside the required real revision policy'
    );
    $raw->{writes}{row_revision}{required} = JSON::PP::false;
    eval { Selecto::Domain->parse($raw) };
    ok( $@,
        'optional revision cannot pretend to enforce a required optimistic lock'
    );
    eval {
        Selecto::Domain->parse(
            domain( { relationships => { items => { unique_by => ['id'] } } } ), strict => 1
        );
    };
    like(
        "$@",
        qr/relationship rules with unique_by/,
        'malformed relationship uniqueness refuses at domain load'
    );
};
my $fixture_root = $ENV{SELECTO_DATA_RULE_FIXTURES}
  // "$Bin/fixtures/data_rules";
if ( -f "$fixture_root/lowering.cases.json" ) {
    open my $fh, '<', "$fixture_root/lowering.cases.json" or die $!;
    my $cases = JSON::PP->new->decode( do { local $/; <$fh> } );
    for my $case ( @{ $cases->{cases} } ) {
        my ($lowered) = Selecto::FieldRules->lower( $case->{domain} );
        is(
            Selecto::DataRules->canonical_json( $lowered->{rules} ),
            $case->{canonical_json},
            "$case->{id} exact lowering bytes"
        );
        my $rules = Selecto::DataRules->parse( $lowered->{rules} );
        is( $rules->fingerprint, $case->{fingerprint},
            "$case->{id} exact fingerprint" );
        is(
            Selecto::DataRules->canonical_json( $rules->compiled ),
            $case->{compiled_json},
            "$case->{id} exact compiled bytes"
        );
    }
}
else { fail('protocol lowering goldens are available') }
done_testing;
