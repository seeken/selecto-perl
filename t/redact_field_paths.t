use 5.034;
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use Selecto;

# A redact_fields entry that names nothing withholds nothing. Such a domain
# does not load, strict or not, and check reports the entry.

sub relation {
    my ( $table, $columns, %more ) = @_;
    return {
        source_table => $table,
        primary_key  => 'id',
        fields       => [ sort keys %$columns ],
        columns      => { map { $_ => { type => $columns->{$_} } } keys %$columns },
        associations => {},
        %more,
    };
}

sub to {
    my ( $queryable, $key ) = @_;
    return { queryable => $queryable, owner_key => $key, related_key => 'id' };
}

# buyer and seller both join customers; assignee.manager is two joins deep,
# and orders and customers refer to each other.
sub document {
    my ($change) = @_;
    my $doc = {
        schema_version => 1,
        name           => 'Orders',
        source         => relation(
            'orders',
            {
                id        => 'integer', total => 'integer', secret => 'string',
                buyer_id  => 'integer', seller_id => 'integer',
                worker_id => 'integer'
            },
            associations => {
                buyer    => to( 'customers', 'buyer_id' ),
                seller   => to( 'customers', 'seller_id' ),
                assignee => to( 'workers',   'worker_id' ),
            }
        ),
        schemas => {
            customers => relation(
                'customers',
                { id => 'integer', name => 'string', email => 'string', last_order_id => 'integer' },
                associations => { last_order => to( 'orders', 'last_order_id' ) }
            ),
            workers => relation(
                'workers',
                { id => 'integer', name => 'string', pay => 'integer', manager_id => 'integer' },
                associations => { manager => to( 'workers', 'manager_id' ) }
            ),
            orders => relation(
                'orders',
                { id => 'integer', total => 'integer', buyer_id => 'integer' },
                associations => { buyer => to( 'customers', 'buyer_id' ) }
            ),
        },
        joins => { map { $_ => { type => 'left' } } qw(buyer seller assignee) },
    };
    $change->($doc) if $change;
    return $doc;
}

sub refusal {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    my $error = $@;
    return ref($error) && $error->isa('Selecto::Error') ? $error : die $error;
}

sub refused_ok {
    my ( $doc, $path, $entry, $name ) = @_;
    subtest $name => sub {
        for my $strict ( 1, 0 ) {
            my $error =
              refusal( sub { Selecto::Domain->parse( dclone($doc), strict => $strict ) } );
            ok $error, "refused with strict $strict" or next;
            is $error->code, 'invalid_domain', 'with invalid_domain';
            is_deeply $error->details->{path}, $path, 'at the entry';
            next unless defined $entry;
            is $error->details->{entry}, $entry, 'the details name the entry';
            like $error->message, qr/\Q$entry\E/, 'the message names the entry';
        }
        my $check = Selecto::Domain->check( dclone($doc) );
        ok !$check->{valid}, 'check refuses the domain too';
        is_deeply [ map { $_->{path} } @{ $check->{errors} } ], [$path],
          'and reports the entry';
    };
}

for my $entry (
    [ 'buyer.email',              'a joined field' ],
    [ 'assignee.manager.pay',     'a field two joins away' ],
    [ 'assignee.manager.manager.pay', 'a relation that joins itself' ],
    [ 'buyer.last_order.buyer.email', 'relations that refer to each other' ],
    [ 'secret',                   'a root column' ],
  )
{
    my ( $path, $name ) = @$entry;
    my $doc = document( sub { $_[0]{redact_fields} = [$path] } );
    for my $strict ( 1, 0 ) {
        my $domain = Selecto::Domain->parse( dclone($doc), strict => $strict );
        ok !$domain->field_is_public($path), "$name: $path is withheld (strict $strict)";
    }
    ok( Selecto::Domain->check($doc)->{valid}, "$name: check accepts $path" );
}

for my $entry (
    [ 'customers.email',        'the id of a schema' ],
    [ 'workers.pay',            'the id of a schema that one association joins' ],
    [ 'manager.pay',            'a shortened path' ],
    [ 'assignee.workers.pay',   'a schema id inside a path' ],
    [ 'source.secret',          'the word source' ],
    [ 'buyer.emial',            'a misspelt column' ],
    [ 'byuer.email',            'a misspelt association' ],
    [ 'email',                  'a joined column without its path' ],
    [ 'secrte',                 'a misspelt root column' ],
    [ 'buyer',                  'an association without a column' ],
    [ 'buyer.',                 'a path without its column' ],
    [ '.secret',                'an empty first segment' ],
    [ '',                       'an empty name' ],
  )
{
    my ( $path, $name ) = @$entry;
    refused_ok( document( sub { $_[0]{redact_fields} = [ 'secret', $path ] } ),
        [ 'redact_fields', 1 ], $path, $name );
}

refused_ok(
    document(
        sub {
            $_[0]{source}{columns}{secret}{synonyms} = ['Hidden'];
            $_[0]{redact_fields} = ['Hidden'];
        }
    ),
    [ 'redact_fields', 0 ], 'Hidden', 'a synonym'
);

subtest 'one path or every path' => sub {
    my @paths  = qw(buyer.email seller.email buyer.last_order.buyer.email);
    my $domain = Selecto::Domain->parse( document( sub { $_[0]{redact_fields} = ['buyer.email'] } ) );
    is_deeply [ map { $domain->field_is_public($_) ? 1 : 0 } @paths ], [ 0, 1, 1 ],
      'a top-level entry withholds the path it names';
    $domain = Selecto::Domain->parse(
        document( sub { $_[0]{schemas}{customers}{redact_fields} = ['email'] } ) );
    is_deeply [ map { $domain->field_is_public($_) ? 1 : 0 } @paths ], [ 0, 0, 0 ],
      'the list of the schema withholds the column on every path';
};

# A relation's own list names its own columns.
refused_ok( document( sub { $_[0]{source}{redact_fields} = ['buyer.email'] } ),
    [ 'source', 'redact_fields', 0 ], 'buyer.email', 'a correct path in source.redact_fields' );
refused_ok( document( sub { $_[0]{source}{redact_fields} = ['secrte'] } ),
    [ 'source', 'redact_fields', 0 ], 'secrte', 'a misspelt column in source.redact_fields' );
refused_ok( document( sub { $_[0]{schemas}{customers}{redact_fields} = ['emial'] } ),
    [ 'schemas', 'customers', 'redact_fields', 0 ], 'emial', 'a misspelt column in the list of a schema' );
refused_ok( document( sub { $_[0]{schemas}{customers}{redact_fields} = ['last_order.total'] } ),
    [ 'schemas', 'customers', 'redact_fields', 0 ], 'last_order.total', 'a path in the list of a schema' );

# A list that is not one was ignored as a whole.
refused_ok( document( sub { $_[0]{redact_fields} = 'buyer.email' } ),
    ['redact_fields'], undef, 'one name in place of a list' );
refused_ok( document( sub { $_[0]{redact_fields} = [undef] } ),
    [ 'redact_fields', 0 ], undef, 'an entry that is no name' );

subtest 'check reports every entry' => sub {
    my $check = Selecto::Domain->check(
        document(
            sub {
                $_[0]{redact_fields} = [qw(customers.email buyer.email manager.pay)];
                $_[0]{source}{redact_fields} = ['nope'];
            }
        )
    );
    is_deeply [ map { $_->{pointer} } @{ $check->{errors} } ],
      [qw(/redact_fields/0 /redact_fields/2 /source/redact_fields/0)],
      'each at its own place';
};

subtest 'computed columns' => sub {
    my $doc = document(
        sub {
            push @{ $_[0]{source}{fields} }, 'double_total';
            $_[0]{source}{columns}{double_total} = {
                type     => 'integer',
                computed => { kind => 'expression', expression => [ 'field', 'total' ] }
            };
            $_[0]{redact_fields} = ['double_total'];
        }
    );
    my $domain = eval { Selecto::Domain->parse($doc) };
    ok $domain, 'a computed column is a root column' or return diag $@;
    ok !$domain->field_is_public('double_total'), 'and is withheld';
};

subtest 'overlays' => sub {
    my $base = document();
    my $join = {
        source => {
            columns      => { payer_id => { type => 'integer' } },
            associations => { payer => to( 'customers', 'id' ) },
        },
        joins => { payer => { type => 'left' } },
    };
    my $domain = Selecto::Domain->compose( $base, $join, { redact_fields => ['payer.email'] } );
    ok !$domain->field_is_public('payer.email'), 'an entry may name a join that an overlay adds';
    ok $domain->field_is_public('buyer.email'),  'and withholds that path only';

    $domain = Selecto::Domain->compose( $base, { redact_fields => ['payer.email'] }, $join );
    ok !$domain->field_is_public('payer.email'), 'also when the join comes in a later overlay';

    my $error =
      refusal( sub { Selecto::Domain->compose( $base, { redact_fields => ['customers.email'] } ) } );
    ok $error, 'an overlay entry that names nothing is refused' or return;
    is $error->code, 'invalid_domain', 'with invalid_domain';
    is $error->details->{entry}, 'customers.email', 'and named';
};

subtest 'a domain nested in a write relationship' => sub {
    my $nested = sub {
        my ($entry) = @_;
        return document(
            sub {
                my ($doc) = @_;
                $doc->{source}{associations}{lines} =
                  { queryable => 'lines', owner_key => 'id', related_key => 'order_id' };
                $doc->{joins}{lines} = { type => 'left' };
                my %columns = ( id => 'integer', order_id => 'integer', note => 'string' );
                $doc->{schemas}{lines} = relation( 'lines', \%columns );
                $doc->{writes} = {
                    relationships => {
                        lines => {
                            domain => {
                                schema_version => 1,
                                name           => 'Lines',
                                source         => relation( 'lines', \%columns ),
                                schemas        => {},
                                joins          => {},
                                redact_fields  => [$entry],
                            }
                        }
                    }
                };
            }
        );
    };
    my $error = refusal( sub { Selecto::Domain->parse( $nested->('note') ) } );
    ok !$error, 'loads with a column of its own' or diag $error->message;
    $error = refusal( sub { Selecto::Domain->parse( $nested->('lines.note') ) } );
    ok $error, 'is refused with an entry that names nothing' or return;
    is $error->code, 'invalid_domain', 'with invalid_domain';
    is_deeply $error->details->{path},
      [qw(writes relationships lines domain redact_fields 0)], 'at the entry';
};

subtest 'the short form keeps no column metadata' => sub {
    my %short = ( name => 'People', table => 'people', fields => { id => 'integer', ssn => 'string' } );
    ok eval { Selecto::Domain->new( %short, redact_fields => [] ); 1 }, 'an empty list says nothing';
    my %doc = ( name => 'People', source => { table => 'people', fields => $short{fields} } );
    for my $case (
        [ 'Domain->new', sub { Selecto::Domain->new( %short, redact_fields => ['ssn'] ) } ],
        [ 'parse', sub { Selecto::Domain->parse( { %doc, redact_fields => ['ssn'] } ) } ],
        [ 'parse, not strict', sub { Selecto::Domain->parse( { %doc, redact_fields => ['ssn'] }, strict => 0 ) } ],
        [ 'parse, not strict, in source', sub {
            Selecto::Domain->parse( { %doc, source => { %{ $doc{source} }, redact_fields => ['ssn'] } }, strict => 0 ) } ],
      )
    {
        my $error = refusal( $case->[1] );
        ok $error, "$case->[0] refuses redact_fields" or next;
        is $error->code, 'invalid_domain', 'with invalid_domain';
    }
};

done_testing;
