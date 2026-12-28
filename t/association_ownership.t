use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Selecto;

# In Domain v3, an association marks ownership with `owned => true`.
# It is checked at load time at any depth, must match the parent primary key
# (and any scope columns), refuses through bridges, and changes the fingerprint.

my $T = JSON::PP::true;
my %LINE = ( id => 'integer', order_id => 'integer', body => 'string' );

sub relation {
    my ( $table, $fields, %rest ) = @_;
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %$fields ],
        columns      => {
            map { ( $_ => { type => $fields->{$_} } ) } keys %$fields,
        },
        %rest,
    };
}

sub many {
    my ( $to, $key, %rest ) = @_;
    my $on = delete $rest{on} // { id => $key };
    return {
        to          => $to,
        ( exists $rest{through} ? () : ( on => $on ) ),
        join        => 'left',
        cardinality => 'many',
        %rest,
    };
}

sub contract {
    my (%o) = @_;
    return {
        schema_version => 3,
        name           => 'Orders',
        domain_version => '1',
        source         => relation(
            orders => { id => 'integer', number => 'integer' },
            associations => { lines => many( lines => 'order_id', %{ $o{lines} // {} } ) },
            %{ $o{source} // {} },
        ),
        schemas => {
            lines => relation(
                lines => \%LINE,
                associations => { parts => many( parts => 'line_id', %{ $o{parts} // {} } ) },
                %{ $o{lines_schema} // {} },
            ),
            parts => relation( parts => { id => 'integer', line_id => 'integer' }, %{ $o{parts_schema} // {} } ),
        },
    };
}

sub parsed { return Selecto::Domain->parse( contract(@_) ) }

sub refusal {
    my ($code) = @_;
    return 'nothing' if eval { $code->(); 1 };
    return $@ unless blessed($@) && $@->isa('Selecto::Error');
    return $@->code;
}

{
    my $domain = parsed( lines => { owned => $T }, parts => { owned => $T } );
    is $domain->associations->{lines}->ownership, 'composition', 'owned => true sets ownership on association';
    ok $domain->_owns_child('lines') && $domain->_owns_child('lines.parts'), 'owned works at any depth';
    ok $domain->as_document->{source}{associations}{lines}{owned}, 'as_document keeps owned => true';
    my $again = Selecto::Domain->parse( $domain->contract_json );
    is $again->fingerprint, $domain->fingerprint, 'a round trip changes nothing';
    ok $again->_owns_child('lines.parts'), 'and it still owns nested children';
}

isnt parsed( lines => { owned => $T } )->fingerprint, parsed()->fingerprint, 'the fingerprint knows owned';
is parsed()->associations->{lines}->ownership, undef, 'unowned answers undef';
ok !parsed()->_owns_child('lines'), 'unowned is not owned';

# Refused when the domain loads, at any depth.
my %WRONG = (
    'a word'       => 'owned',
    'an empty str' => '',
    'null'         => undef,
    'a number'     => 1,
    'a list'       => [$T],
);
for my $what ( sort keys %WRONG ) {
    is( refusal( sub { parsed( lines => { owned => $WRONG{$what} } ) } ), 'invalid_domain', "$what is refused" );
    is( refusal( sub { parsed( parts => { owned => $WRONG{$what} } ) } ), 'invalid_domain', "$what is refused below" );
}
is( refusal( sub { parsed( lines => { owned => $T, on => { number => 'order_id' } } ) } ), 'invalid_domain', 'an owner key that is not the primary key' );
is( refusal( sub { parsed( parts => { owned => $T, on => { order_id => 'line_id' } } ) } ), 'invalid_domain', 'nor below' );
is( refusal( sub { parsed( lines => { owned => $T }, source => { primary_key => [qw(id number)] } ) } ), 'invalid_domain', 'a part of the primary key' );
{
    my $br = contract( lines => { owned => $T, through => { schema => 'order_lines', from => { id => 'order_id' }, to => { line_id => 'id' } } } );
    $br->{schemas}{order_lines} = relation( order_lines => { id => 'integer', order_id => 'integer', line_id => 'integer' } );
    is( refusal( sub { Selecto::Domain->parse($br) } ), 'invalid_domain', 'owned through a join table is refused' );
}
ok !Selecto::Domain->check( contract( lines => { owned => 'mine' } ) )->{valid}, 'the domain check finds it too';

# A primary key of several columns with tenant/site scopes: the join must match
# all of them via `on` + shared `rows` scopes.
{
    my $load = sub {
        my ( $association, %o ) = @_;
        my $doc = contract( lines => { owned => $T, %$association } );
        for my $rel ( $doc->{source}, $doc->{schemas}{lines} ) {
            for my $col (qw(tenant_id site_id)) {
                push @{ $rel->{field_order} }, $col;
                $rel->{columns}{$col} = { type => 'integer' };
            }
        }
        $doc->{source}{primary_key}  = $o{key} // [qw(tenant_id id)];
        $doc->{source}{rows}         = $o{parent_rows} // 'shared';
        $doc->{schemas}{lines}{rows} = $o{child_rows}  // 'shared';
        return Selecto::Domain->parse($doc);
    };
    my $t_rows  = { tenant => 'tenant_id' };
    my $ts_rows = { tenant => 'tenant_id', site => 'site_id' };
    ok $load->( {}, parent_rows => $t_rows, child_rows => $t_rows )->_owns_child('lines'),
      'matching tenant scope completes compound primary key';
    ok $load->( {}, parent_rows => $ts_rows, child_rows => $ts_rows, key => [qw(tenant_id site_id id)] )->_owns_child('lines'),
      'matching tenant + site scopes complete compound primary key';
    ok $load->( {}, parent_rows => $t_rows, child_rows => 'owned', key => 'id' )->_owns_child('lines'),
      'rows => owned child with single PK succeeds';
    is( refusal( sub { $load->( {}, parent_rows => $t_rows, child_rows => 'owned' ) } ), 'invalid_domain',
        'rows => owned child without scope column cannot match compound primary key' );
    is( refusal( sub { $load->( {}, parent_rows => $t_rows, child_rows => 'shared', key => 'id' ) } ), 'invalid_domain',
        'shared child cannot be owned by tenanted parent' );
    is( refusal( sub { $load->( {}, parent_rows => 'shared', child_rows => $t_rows, key => 'id' ) } ), 'invalid_domain',
        'tenanted child cannot be owned by shared parent' );
    is( refusal( sub { $load->( {}, parent_rows => $t_rows, child_rows => $t_rows, key => [qw(tenant_id site_id id)] ) } ), 'invalid_domain',
        'tenant alone does not cover site_id in 3-col compound primary key' );
    is( refusal( sub { $load->( { on => { number => 'order_id' } }, parent_rows => $t_rows, child_rows => $t_rows, key => 'id' ) } ), 'invalid_domain',
        'non-pk owner key is refused' );

    my $sql = Selecto::Engine->new(
        domain  => $load->( {}, parent_rows => $t_rows, child_rows => $t_rows ),
        adapter => Selecto->adapter( sqlite => ( dbh => bless( {}, 'NoDatabase' ) ) ),
        scope   => { tenant => 7 },
    );
    like $sql->compile( $sql->query->select( 'id', 'lines.id' ) )->sql,
      qr{LEFT JOIN lines .*\btenant_id = \w+\.tenant_id},
      'the join compares the tenant scope';
}

# Perl builder Selecto::Domain->new
my $built = Selecto::Domain->new(
    name         => 'Orders',
    rows         => 'shared',
    table        => 'orders',
    fields       => { id => 'integer', number => 'integer' },
    primary_key  => 'id',
    associations => {
        lines => {
            table       => 'lines',
            fields      => \%LINE,
            owner_key   => 'id',
            related_key => 'order_id',
            cardinality => 'many',
            owned       => $T,
            rows        => 'shared',
        },
    },
);
is $built->associations->{lines}->ownership, 'composition', 'Selecto::Domain->new takes owned => true';
ok $built->as_document->{source}{associations}{lines}{owned}, 'and writes owned => true into document';
is refusal( sub {
    Selecto::Domain->new(
        name         => 'Orders',
        rows         => 'shared',
        table        => 'orders',
        fields       => { id => 'integer', number => 'integer' },
        primary_key  => 'id',
        associations => {
            lines => {
                table       => 'lines',
                fields      => \%LINE,
                owner_key   => 'number',
                related_key => 'order_id',
                owned       => $T,
                rows        => 'shared',
            },
        },
    );
} ), 'invalid_domain', 'and checks the owner key';

done_testing;
