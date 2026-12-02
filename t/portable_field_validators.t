use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto::Write::Operation;
use Selecto::Write::PortableCommand;
use Selecto::Domain;

sub domain {
    return {
        name   => 'Portable field rules',
        source => {
            source_table => 'items',
            primary_key  => 'id',
            fields       => [qw(id quantity name unused)],
            columns      => {
                id       => { type => 'integer' },
                quantity => { type => 'integer' },
                name     => { type => 'string' },
                unused   => { type => 'string' }
            },
            associations => {}
        },
        schemas => {},
        writes  => {
            operations => {
                map { $_ => { enabled => JSON::PP::true } }
                  qw(insert update delete)
            },
            fields => {
                map {
                    $_ => {
                        insertable => JSON::PP::true,
                        updatable  => JSON::PP::true
                    }
                } qw(quantity name unused)
            }
        }
    };
}

sub compile {
    my ( $raw, $values ) = @_;
    Selecto::Write::Operation->new($raw)->insert($values)->compile;
}

sub error {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    die "untyped $@" unless ref($@) eq 'Selecto::Error';
    $@;
}
for my $case (
    [
        'number',      'quantity', [ [ 'number', [ [ 'greater_than', 0 ] ] ] ],
        'quantity.gt', 0
    ],
    [
        'length', 'name', [ [ 'length', [ [ 'min', 2 ] ] ] ], 'name.length',
        'x'
    ],
    [
        'format', 'name', [ [ 'format', { source => '[A-Z]+', opts => '' } ] ],
        'name.pattern', 'x1'
    ],
    [
        'inclusion',                      'name',
        [ [ 'inclusion', ['allowed'] ] ], 'name.one_of',
        'other'
    ],
    [
        'exclusion',                      'name',
        [ [ 'exclusion', ['blocked'] ] ], 'name.not_one_of',
        'blocked'
    ],
  )
{
    my ( $kind, $field, $validators, $id, $bad ) = @$case;
    my $raw = domain();
    $raw->{writes}{fields}{$field}{validators} = $validators;
    my $op = Selecto::Write::Operation->new($raw)->insert( { $field => $bad } );
    ok(
        Selecto::Write::PortableCommand->requires_storage_candidate($op),
        "$kind alias requires a complete stored candidate"
    );
    my $compiled = $op->compile;
    isa_ok( $compiled->{command}, 'Selecto::Write::Command',
        "$kind compile retains intent for native admission" );
    my $normalized = Selecto::Domain::WriteContract->compile($raw);
    ok(
        exists( $normalized->{rules}{bindings}{$id} ),
        "$kind alias is in the canonical artifact"
    );
    ok(
        !exists( $normalized->{fields}{$field}{validators} ),
        "$kind has no separate legacy executor metadata"
    );
}
subtest 'explicit INPUT rules retain submission-time refusal' => sub {
    my $raw = domain();
    $raw->{writes}{fields}{quantity}{rules} =
      [ { gt => 0, stage => 'input', message => 'Use a positive value.' } ];
    my $err = error( sub { compile( $raw, { quantity => 0 } ) } );
    is( $err ? $err->code : 'ok',
        'data_rule_failed',
        'raw portable INPUT failure rejects during compilation' );
    is(
        $err->details->{outcomes}[0]{message},
        'Use a positive value.',
        'portable error retains authored message'
    );
    is( error( sub { compile( $raw, { quantity => 1 } ) } ),
        undef, 'valid raw INPUT compiles' );
    my $n = domain();
    $n->{writes}{fields}{name}{normalize} = [ 'trim', 'uppercase' ];
    $n->{writes}{fields}{name}{rules} =
      [ { pattern => '[A-Z]+', stage => 'candidate' } ];
    is(
        compile( $n, { name => ' ab ' } )->{command}->assignments->{name},
        ' ab ',
        'field pipeline remains candidate-stage intent during portable INPUT compilation'
    );
};
subtest 'unsupported declarations are refused even when unassigned' => sub {
    for my $declaration (
        { validators => [ [ 'confirmation', {} ] ] },
        { validators => ['unknown'] },
        { rules      => [ { gt => 0 }, { gt => 1 } ] }
      )
    {
        my $raw = domain();
        $raw->{writes}{fields}{unused} =
          { %{ $raw->{writes}{fields}{unused} }, %$declaration };
        my $err = error( sub { compile( $raw, { name => 'ordinary' } ) } );
        ok( $err,
            'unused unsupported declaration refuses at contract compilation' );
        my $delete =
          Selecto::Write::Operation->new($raw)->delete->filter( [ 'id', 1 ] );
        ok( error( sub { $delete->compile } ),
            'delete cannot hide an unsupported domain declaration' );
    }
    for my $writes (
        { validations => [] },
        { constraints => [] },
        { constraints => { unique => [ ['name'] ] } }
      )
    {
        my $raw = domain();
        @{ $raw->{writes} }{ keys %$writes } = values %$writes;
        ok( error( sub { compile( $raw, { name => 'ordinary' } ) } ),
            'dead write metadata refuses' );
    }
};
done_testing;
