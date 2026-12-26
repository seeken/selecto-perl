use 5.034;
use strict;
use warnings;
use Test::More;
use lib 't/lib';
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use Selecto;
use Selecto::Domain     ();
use Selecto::Engine     ();
use Selecto::Expression ();

# A tenant column that the settings for writes name is declared by the table as well, or
# the domain does not load. Reads go by what the table declares, and nothing is inferred.

my $x = 'Selecto::Expression';
sub relation {
    my ( $table, $columns, %rest ) = @_;
    return { source_table => $table, primary_key => 'id', fields => [@$columns], columns => { map { ( $_ => { type => $_ eq 'body' ? 'string' : 'integer' } ) } @$columns }, associations => {}, %rest };
}

# Orders of a tenant with their lines; %scope is the writes.scope.tenant of the root.
sub contract {
    my (%o) = @_;
    return { schema_version => 1, name => 'Orders',
        source  => relation( 'orders', [qw(id tenant_id site_id)], tenant_field => 'tenant_id', associations => { lines => { queryable => 'line', owner_key => 'id', related_key => 'order_id', cardinality => 'many' } } ),
        schemas => { line => relation( 'lines', [qw(id tenant_id site_id order_id body)], tenant_field => 'tenant_id' ) },
        joins   => { lines => { type => 'left' } },
        ( $o{writes} ? ( writes => $o{writes} ) : () ) };
}
sub child { my (%writes) = @_; return { schema_version => 1, name => 'Lines', schemas => {}, joins => {}, source => relation( 'lines', [qw(id tenant_id site_id order_id body)], tenant_field => 'tenant_id' ), %writes ? ( writes => \%writes ) : () } }
sub scope { return ( scope => { tenant => { field => $_[0], satisfied_by => ['trusted_context'] } } ) }

sub refusal {
    my ( $contract, @options ) = @_;
    return undef if eval { Selecto::Domain->parse( dclone($contract), @options ); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error : die $error;
}

# Each place that names a column: the contract that does so, the path of the setting, and
# the tables that have to declare it.
my %place = (
    'writes.scope.tenant' => {
        contract => contract( writes => { scope('tenant_id') } ),
        path     => [qw(writes scope tenant field)],
        tables   => { source => sub { $_[0]{source} } },
    },
    'the tenant_field of a relationship' => {
        contract => do { my $child = child(); contract( writes => { relationships => { lines => { ownership => 'owned', tenant_field => 'tenant_id', domain => $child } } } ) },
        path     => [qw(writes relationships lines tenant_field)],
        tables   => { 'schemas.line' => sub { $_[0]{schemas}{line} }, 'writes.relationships.lines.domain.source' => sub { $_[0]{writes}{relationships}{lines}{domain}{source} } },
    },
    'the source of its domain' => {
        contract => contract( writes => { relationships => { lines => { ownership => 'owned', domain => child() } } } ),
        path     => [qw(writes relationships lines domain source tenant_field)],
        tables   => { 'schemas.line' => sub { $_[0]{schemas}{line} } },
    },
    'the writes.scope.tenant of its domain' => {
        contract => contract( writes => { relationships => { lines => { ownership => 'owned', domain => child( scope('tenant_id') ) } } } ),
        path     => [qw(writes relationships lines domain writes scope tenant field)],
        tables   => { 'schemas.line' => sub { $_[0]{schemas}{line} }, 'writes.relationships.lines.domain.source' => sub { $_[0]{writes}{relationships}{lines}{domain}{source} } },
    },
);
for my $name ( sort keys %place ) {
    my ( $contract, $path, $tables ) = @{ $place{$name} }{qw(contract path tables)};
    is refusal($contract), undef, "$name: loads where the tables declare the column";
    for my $at ( sort keys %$tables ) {
        my $table = $tables->{$at};
        my %wrong = (
            missing   => [ sub { delete $_[0]{tenant_field} }, qq{"tenant_field": "tenant_id" to $at} ],
            different => [ sub { $_[0]{tenant_field} = 'site_id' }, qq{"tenant_field": "tenant_id" to $at, which has "site_id"} ],
            unlisted  => [ sub { delete $_[0]{tenant_field}; delete $_[0]{columns}{tenant_id}; @{ $_[0]{fields} } = grep { $_ ne 'tenant_id' } @{ $_[0]{fields} } },
                qq{"tenant_field": "tenant_id" to $at and the column "tenant_id" to $at.columns} ],
        );
        for my $how ( sort keys %wrong ) {
            next if $how eq 'different' && $at =~ /source\z/ && $name =~ /scope/;
            my $changed = dclone($contract);
            $wrong{$how}[0]->( $table->($changed) );
            for my $strict ( 1, 0 ) {
                my $error = refusal( $changed, strict => $strict );
                is $error && $error->code, 'invalid_tenant_field', "$name, $how on $at, strict $strict: refused" or next;
                like $error->message, qr/\Q$wrong{$how}[1]\E/, 'and the message says what to add';
                my ($found) = grep { my $at = "@{ $_->{path} }"; grep { $at eq $_ } "@$path", "@$path[ 0 .. 3 ] source tenant_field" } @{ $error->details->{errors} // [ $error->details ] };
                ok $found, 'with the path of the setting' or diag explain $error->details;
            }
            ok scalar( grep { $_->{code} eq 'invalid_tenant_field' } @{ Selecto::Domain->check($changed)->{errors} } ), "$name, $how on $at: the check of a document finds it too";
        }
    }
}

# The write contract reads writes.scopes as well.
my $scopes = contract( writes => { scopes => { tenant => { field => 'tenant_id' } } } );
is refusal($scopes), undef, 'writes.scopes: loads where the table declares the column';
delete $scopes->{source}{tenant_field};
like refusal($scopes)->message, qr/\Awrites\.scopes\.tenant\.field .*"tenant_field": "tenant_id" to source/, 'and is refused where it does not';

# Every definition of the table counts, however it writes the name.
my $again = contract( writes => { scope('tenant_id') } );
$again->{schemas}{earlier} = relation( 'public.orders', [qw(id tenant_id)] );
like refusal($again)->message, qr/"tenant_field": "tenant_id" to schemas\.earlier/, 'another schema over the table of the root';
$again->{schemas}{earlier}{tenant_field} = 'tenant_id';
is refusal($again), undef, 'which loads when it declares the column';

# Deeper, all in one message.
my $deep = contract( writes => { relationships => { lines => { ownership => 'owned', domain => child( relationships => { parts => { ownership => 'owned', tenant_field => 'tenant_id', domain => { schema_version => 1, name => 'Parts', schemas => {}, joins => {}, source => relation( 'parts', [qw(id tenant_id line_id)] ) } } } ) } } } );
$deep->{schemas}{part} = relation( 'parts', [qw(id tenant_id line_id)] );
my $all = refusal($deep);
like $all->message, qr/"tenant_id" to schemas\.part\b/, 'a relationship of a relationship';
like $all->message, qr/"tenant_id" to writes\.relationships\.lines\.domain\.writes\.relationships\.parts\.domain\.source/, 'and every line to add is said at once';

# A join table is limited by the schema that describes it, so it needs one.
my $over = contract( writes => { relationships => { marks => { ownership => 'owned', domain => { schema_version => 1, name => 'Marks', schemas => {}, joins => {}, source => relation( 'order_labels', [qw(id tenant_id order_id label_id)], tenant_field => 'tenant_id' ) } } } } );
$over->{schemas}{label} = relation( 'labels', [qw(id body)] );
$over->{source}{associations}{labels} = { queryable => 'label', owner_key => 'id', related_key => 'id', cardinality => 'many', through => { table => 'order_labels', owner_key => 'order_id', related_key => 'label_id' } };
my $bridge = refusal($over);
is $bridge && $bridge->code, 'invalid_tenant_field', 'a join table without a schema';
like $bridge->message, qr/a schema for the join table order_labels with "tenant_field": "tenant_id" to schemas/, 'and what to add';
$over->{schemas}{order_label} = relation( 'order_labels', [qw(id tenant_id order_id label_id)], tenant_field => 'tenant_id' );
is refusal($over), undef, 'with one it loads';

# A root with two columns declares both.
is refusal( contract( writes => { scope('site_id') } ) ), undef, 'a second column of the root for its writes';
my $self = contract( writes => { scope('site_id') } );
$self->{schemas}{earlier} = relation( 'orders', [qw(id tenant_id)], tenant_field => 'tenant_id' );
is refusal($self), undef, 'and another schema over its table may leave that column out';
delete $self->{source}{columns}{site_id};
@{ $self->{source}{fields} } = qw(id tenant_id);
is refusal($self)->code, 'invalid_tenant_field', 'but the root itself has to list it';
# So may the domain of a relationship, at every level: lines of a tenant and a site.
my $sited = sub { return contract( writes => { scope('site_id'), relationships => { lines => { ownership => 'owned', domain => child( scope('site_id') ), @_ } } } ) };
is refusal( $sited->() ), undef, 'a second column of a child for its writes';
is refusal( $sited->( tenant_field => 'tenant_id' ) ), undef, 'also when the relationship names the first';
is refusal( contract( writes => { relationships => { lines => { ownership => 'owned', domain => child( scope('site_id') ) } } } ) ), undef, 'and below a root with one column';
my $schema = $sited->();
delete $schema->{schemas}{line}{columns}{site_id};
$schema->{schemas}{line}{fields} = [qw(id tenant_id order_id body)];
is refusal($schema), undef, 'the schema of the association may leave it out';
delete $schema->{schemas}{line}{tenant_field};
like refusal($schema)->message, qr/Add "tenant_field": "tenant_id" to schemas\.line\z/, 'but declares the tenant_field of the child';
for my $case (
    [ 'a child without a tenant_field', qr/names the tenant column site_id.*"tenant_field": "site_id" to writes\.relationships\.lines\.domain\.source/,
        sub { delete $_[0]{writes}{relationships}{lines}{domain}{source}{tenant_field} } ],
    [ 'a second column that the child does not list', qr/the column "site_id" to writes\.relationships\.lines\.domain\.source\.columns/,
        sub { my $of = $_[0]{writes}{relationships}{lines}{domain}{source}; delete $of->{columns}{site_id}; $of->{fields} = [qw(id tenant_id order_id body)] } ],
    [ 'a relationship that names the second', qr/writes\.relationships\.lines\.tenant_field names the tenant column site_id/,
        sub { $_[0]{writes}{relationships}{lines}{tenant_field} = 'site_id' } ],
    [ 'a schema that declares the second', qr/"tenant_field": "tenant_id" to schemas\.line, which has "site_id"/,
        sub { $_[0]{schemas}{line}{tenant_field} = 'site_id' } ],
) {
    my ( $name, $message, $change ) = @$case;
    my $contract = $sited->();
    $change->($contract);
    my $error = refusal($contract);
    is $error && $error->code, 'invalid_tenant_field', "$name is refused";
    like $error && $error->message, $message, "$name: what the message says";
}

# A setting for a table that nothing describes, and the write block of an association,
# which only a load that is not strict accepts.
my $nowhere = contract( writes => { relationships => { extras => { ownership => 'owned', tenant_field => 'tenant_id' } } } );
for my $strict ( 1, 0 ) {
    my $error = refusal( $nowhere, strict => $strict );
    is $error && $error->code, 'invalid_tenant_field', "a relationship without a known table, strict $strict";
    like $error->message, qr/Add writes\.relationships\.extras\.domain with its source, or remove the setting/, 'and what to do';
}
for my $block ( [ { ownership => 'owned', tenant_field => 'tenant_id' }, 'tenant_field' ], [ { ownership => 'owned', domain => child() }, 'domain.source.tenant_field' ] ) {
    my $edge = contract();
    $edge->{source}{associations}{lines}{write} = $block->[0];
    is refusal( $edge, strict => 0 ), undef, "the write block of an association, $block->[1]: loads where the table declares the column";
    delete $edge->{schemas}{line}{tenant_field};
    like refusal( $edge, strict => 0 )->message, qr/\Asource\.associations\.lines\.write\.\Q$block->[1]\E .*"tenant_field": "tenant_id" to schemas\.line/, 'and is refused where it does not';
}

# Without a name in the settings for writes nothing is asked for.
my $shared = contract( writes => { relationships => { lines => { ownership => 'owned', domain => do { my $child = child(); delete $child->{source}{tenant_field}; $child } } } } );
delete $shared->{schemas}{line}{tenant_field};
is refusal($shared), undef, 'a table for which no tenant is named loads';

SKIP: {
    skip 'DBD::SQLite is not installed', 1 unless eval { require DBI; require DBD::SQLite; 1 };
    my $dbh = DBI->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 } );
    $dbh->do($_) for 'CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER)',
      'CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, site_id INTEGER, order_id INTEGER, body TEXT)',
      'INSERT INTO orders VALUES (1, 7, 1), (2, 8, 1)', q{INSERT INTO lines VALUES (1, 7, 1, 1, 'of 7'), (2, 8, 1, 1, 'of 8'), (3, 8, 1, 2, 'of 8')};
    my $plain;
    for my $name ( undef, sort keys %place ) {
        my $contract = $name ? $place{$name}{contract} : contract();
        my $engine   = Selecto::Engine->new( domain => Selecto::Domain->parse( dclone($contract) ), adapter => Selecto->adapter( sqlite => ( dbh => $dbh ) ), scope => { tenant => 7 } );
        my $label    = $name // 'no settings for writes';
        my $query    = $engine->query->select( 'id', 'lines.body' );
        is_deeply $engine->all($query)->{rows}, [ [ 1, 'of 7' ] ], "$label: reads are limited to the tenant";
        is_deeply $engine->all( $engine->query->where( $x->exists( 'lines', $x->eq( 'body', 'of 8' ) ) )->select('id') )->{rows}, [], "$label: and what they compare";
        $plain //= $engine->compile($query)->{sql};
        is $engine->compile($query)->{sql}, $plain, "$label: the same SQL";
    }
}

done_testing;
