use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto::Write::Operation;
use Selecto::Write::PortableCommand;
use Selecto::Domain;
use Selecto::Domain::WriteContract;

# Domain v3 replaces legacy v1 `writes.fields.*.validators` with `source.rules`
# and column `normalize` / `rules`. Legacy v1 keys (`validators`, `validations`,
# `constraints`) are refused at load/compilation time.

sub domain {
    return {
        schema_version => 3,
        name           => 'Portable_field_rules',
        label          => 'Portable field rules',
        source         => {
            source_table => 'items',
            rows         => 'shared',
            primary_key  => 'id',
            field_order  => [qw(id quantity name unused)],
            columns      => {
                id => { type => 'integer' },
                quantity => {
                    type  => 'integer',
                    write => [qw(insert update)],
                },
                name => {
                    type  => 'string',
                    write => [qw(insert update)],
                },
                unused => {
                    type  => 'string',
                    write => [qw(insert update)],
                },
            },
        },
        writes => {
            insert => {},
            update => {},
            delete => {},
        },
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

subtest 'Domain v3 columns.*.rules compile cleanly' => sub {
    my $raw = domain();
    $raw->{source}{columns}{quantity}{rules} = [ { gt => 0, message => 'Use a positive value.' } ];
    $raw->{source}{columns}{name}{rules}     = [ { one_of => ['allowed'] }, { not_one_of => ['blocked'] } ];
    my $parsed = Selecto::Domain->parse($raw, strict => 1);
    ok( $parsed, 'Domain v3 with column rules parses cleanly' );
    my $compiled = compile( $raw, { quantity => 1, name => 'allowed' } );
    isa_ok( $compiled->{command}, 'Selecto::Write::Command', 'v3 column rules compile into portable command' );
};

subtest 'Domain v3 column normalize compiles cleanly on Domain->parse' => sub {
    my $raw = domain();
    $raw->{source}{columns}{name}{normalize} = [qw(trim uppercase)];
    my $parsed = Selecto::Domain->parse($raw, strict => 1);
    ok( $parsed, 'column normalize parses cleanly' );
    my $compiled = compile( $raw, { name => ' ab ' } );
    isa_ok( $compiled->{command}, 'Selecto::Write::Command', 'normalized field compiles cleanly' );
};

subtest 'legacy v1 validator and dead write declarations are refused' => sub {
    for my $bad_col (
        { validators => [ [ 'number', [ [ 'greater_than', 0 ] ] ] ] },
        { validators => ['unknown'] },
    ) {
        my $raw = domain();
        $raw->{source}{columns}{unused} = { %{ $raw->{source}{columns}{unused} }, %$bad_col };
        ok( error( sub { Selecto::Domain->parse($raw, strict => 1) } ), 'legacy column validators refused at load' );
        ok( error( sub { compile( $raw, { name => 'ordinary' } ) } ), 'legacy column validators refused at compile' );
        my $delete = Selecto::Write::Operation->new($raw)->delete->filter( [ 'id', 1 ] );
        ok( error( sub { $delete->compile } ), 'delete cannot hide an unsupported domain declaration' );
    }
    for my $writes (
        { validations => [] },
        { constraints => [] },
        { constraints => { unique => [ ['name'] ] } },
        { fields      => { name => { insertable => JSON::PP::true } } },
        { operations  => { insert => { enabled => JSON::PP::true } } },
    ) {
        my $raw = domain();
        @{ $raw->{writes} }{ keys %$writes } = values %$writes;
        ok( error( sub { Selecto::Domain->parse($raw, strict => 1) } ), 'legacy writes metadata refused at load' );
        ok( error( sub { compile( $raw, { name => 'ordinary' } ) } ), 'legacy writes metadata refused at compile' );
    }
};

done_testing;
