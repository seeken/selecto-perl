use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Selecto;

# A hidden_paths entry that names nothing (or names a bare root column instead
# of using hidden: true on the column) does not load, and check reports the entry.

sub relation {
    my ( $table, $columns, %more ) = @_;
    return {
        source_table => $table,
        rows         => 'shared',
        primary_key  => 'id',
        field_order  => [ sort keys %$columns ],
        columns      => {
            map { $_ => { type => $columns->{$_} } } keys %$columns,
        },
        %more,
    };
}

sub to {
    my ( $schema, $key ) = @_;
    return { to => $schema, on => { $key => 'id' }, join => 'left', cardinality => 'one' };
}

# buyer and seller both join customers; assignee.manager is two joins deep,
# and orders and customers refer to each other.
sub document {
    my ($change) = @_;
    my $doc = {
        schema_version => 3,
        name           => 'Orders',
        source         => relation(
            'orders',
            {
                id        => 'integer', total => 'integer', secret => 'string',
                buyer_id  => 'integer', seller_id => 'integer',
                worker_id => 'integer',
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
    my ( $doc, $path, $name ) = @_;
    subtest $name => sub {
        for my $strict ( 1, 0 ) {
            my $error =
              refusal( sub { Selecto::Domain->parse( dclone($doc), strict => $strict ) } );
            ok $error, "refused with strict $strict" or next;
            is $error->code, 'invalid_domain', 'with invalid_domain';
            is_deeply $error->details->{path}, $path, 'at the entry';
        }
        my $check = Selecto::Domain->check( dclone($doc) );
        ok !$check->{valid}, 'check refuses the domain too';
        is_deeply [ map { $_->{path} } @{ $check->{errors} } ], [$path],
          'and reports the entry';
    };
}

for my $entry (
    [ 'buyer.email',                  'a joined field' ],
    [ 'assignee.manager.pay',         'a field two joins away' ],
    [ 'buyer.last_order.buyer.email', 'relations that refer to each other' ],
  )
{
    my ( $path, $name ) = @$entry;
    my $doc = document( sub { $_[0]{hidden_paths} = [$path] } );
    for my $strict ( 1, 0 ) {
        my $domain = Selecto::Domain->parse( dclone($doc), strict => $strict );
        ok !$domain->field_is_public($path), "$name: $path is withheld (strict $strict)";
    }
    ok( Selecto::Domain->check($doc)->{valid}, "$name: check accepts $path" );
}

# Root columns use hidden => true on the column; bare column names are refused in hidden_paths.
{
    my $doc = document( sub { $_[0]{source}{columns}{secret}{hidden} = JSON::PP::true } );
    my $domain = Selecto::Domain->parse( dclone($doc) );
    ok !$domain->field_is_public('secret'), 'root column with hidden: true is withheld';
    ok( Selecto::Domain->check($doc)->{valid}, 'check accepts root column hidden: true' );
}

for my $entry (
    [ 'secret',                       'a bare root column in hidden_paths' ],
    [ 'assignee.manager.manager.pay', 'a cyclic repeated association step' ],
    [ 'customers.email',              'the id of a schema' ],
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
    refused_ok( document( sub { $_[0]{hidden_paths} = [ 'buyer.email', $path ] } ),
        [ 'hidden_paths', 1 ], $name );
}

refused_ok(
    document(
        sub {
            $_[0]{source}{columns}{secret}{synonyms} = ['Hidden'];
            $_[0]{hidden_paths} = ['Hidden'];
        }
    ),
    [ 'hidden_paths', 0 ], 'a synonym'
);

subtest 'one path or every path' => sub {
    my @paths  = qw(buyer.email seller.email buyer.last_order.buyer.email);
    my $domain = Selecto::Domain->parse( document( sub { $_[0]{hidden_paths} = ['buyer.email'] } ) );
    is_deeply [ map { $domain->field_is_public($_) ? 1 : 0 } @paths ], [ 0, 1, 1 ],
      'a top-level hidden_paths entry withholds the path it names';
    $domain = Selecto::Domain->parse(
        document( sub { $_[0]{schemas}{customers}{columns}{email}{hidden} = JSON::PP::true } ) );
    is_deeply [ map { $domain->field_is_public($_) ? 1 : 0 } @paths ], [ 0, 0, 0 ],
      'hidden: true on the schema column withholds it on every path';
};

# Legacy redact_fields key is refused as unknown_domain_key.
for my $place (
    [ 'top-level redact_fields', sub { $_[0]{redact_fields} = ['buyer.email'] } ],
    [ 'source.redact_fields',    sub { $_[0]{source}{redact_fields} = ['secret'] } ],
    [ 'schema redact_fields',    sub { $_[0]{schemas}{customers}{redact_fields} = ['email'] } ],
  )
{
    my $error = refusal( sub { Selecto::Domain->parse( document( $place->[1] ) ) } );
    ok $error, "$place->[0] is refused" or next;
    is $error->code, 'unknown_domain_key', "$place->[0] reports unknown_domain_key";
}

# A list that is not a list of valid path strings is refused.
refused_ok( document( sub { $_[0]{hidden_paths} = 'buyer.email' } ),
    ['hidden_paths'], 'one name in place of a list' );
refused_ok( document( sub { $_[0]{hidden_paths} = [undef] } ),
    [ 'hidden_paths', 0 ], 'an entry that is no name' );

subtest 'check reports every entry' => sub {
    my $check = Selecto::Domain->check(
        document(
            sub {
                $_[0]{hidden_paths} = [qw(customers.email buyer.email manager.pay secret)];
            }
        )
    );
    is_deeply [ map { $_->{pointer} } @{ $check->{errors} } ],
      [qw(/hidden_paths/0 /hidden_paths/2 /hidden_paths/3)],
      'each at its own place';
};

subtest 'computed columns' => sub {
    my $doc = document(
        sub {
            push @{ $_[0]{source}{field_order} }, 'double_total';
            $_[0]{source}{columns}{double_total} = {
                type     => 'integer',
                hidden   => JSON::PP::true,
                computed => { kind => 'expression', expression => [ 'field', 'total' ] }
            };
        }
    );
    my $domain = eval { Selecto::Domain->parse($doc) };
    ok $domain, 'a computed column with hidden: true loads' or return diag $@;
    ok !$domain->field_is_public('double_total'), 'and is withheld';
};

subtest 'overlays' => sub {
    my $base = document();
    my $join = {
        source => {
            columns      => { payer_id => { type => 'integer' } },
            field_order  => [qw(buyer_id id payer_id secret seller_id total worker_id)],
            associations => { payer => to( 'customers', 'payer_id' ) },
        },
    };
    my $domain = Selecto::Domain->compose( $base, $join, { hidden_paths => ['payer.email'] } );
    ok !$domain->field_is_public('payer.email'), 'an entry may name a join that an overlay adds';
    ok $domain->field_is_public('buyer.email'),  'and withholds that path only';

    $domain = Selecto::Domain->compose( $base, { hidden_paths => ['payer.email'] }, $join );
    ok !$domain->field_is_public('payer.email'), 'also when the join comes in a later overlay';

    my $error =
      refusal( sub { Selecto::Domain->compose( $base, { hidden_paths => ['customers.email'] } ) } );
    ok $error, 'an overlay entry that names nothing is refused' or return;
    is $error->code, 'query_field_not_found', 'with query_field_not_found';
};

subtest 'owned association child paths' => sub {
    my $doc = document(
        sub {
            my ($d) = @_;
            $d->{source}{associations}{lines} = {
                to          => 'lines',
                on          => { id => 'order_id' },
                join        => 'left',
                cardinality => 'many',
                owned       => JSON::PP::true,
            };
            $d->{schemas}{lines} = relation( 'lines', { id => 'integer', order_id => 'integer', note => 'string' } );
            $d->{hidden_paths}   = ['lines.note'];
        }
    );
    my $domain = eval { Selecto::Domain->parse($doc) };
    ok $domain, 'loads with hidden_paths on owned child path' or return diag $@;
    ok !$domain->field_is_public('lines.note'), 'owned child path is withheld';
    ok $domain->field_is_public('lines.id'),    'sibling child column stays public';
};

subtest 'Domain->new supports hidden_paths and rejects bare column names' => sub {
    my %short = (
        name   => 'People',
        table  => 'people',
        rows   => 'shared',
        fields => { id => 'integer', team_id => 'integer', ssn => 'string' },
        associations => {
            team => {
                table => 'teams', rows => 'shared',
                fields => { id => 'integer', secret => 'string' },
                owner_key => 'team_id', related_key => 'id',
            },
        },
    );
    my $ok = Selecto::Domain->new( %short, hidden_paths => ['team.secret'] );
    ok !$ok->field_is_public('team.secret'), 'Domain->new withholds dotted hidden_paths';
    my $err = refusal( sub { Selecto::Domain->new( %short, hidden_paths => ['ssn'] ) } );
    ok $err, 'Domain->new refuses bare root column in hidden_paths' or return;
    is $err->code, 'invalid_domain', 'with invalid_domain';
};

done_testing;
