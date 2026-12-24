package TwoWorlds;

use 5.034;
use strict;
use warnings;
use JSON::PP     ();
use MIME::Base64 qw(encode_base64);
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::API::EngineHandler ();
use Selecto::API::Explorer      ();
use Selecto::API::RemoteQuery   ();
use Selecto::API::Spa           ();
use Selecto::BoundedQuery       ();
use Selecto::CannedPage         ();
use Selecto::CoDomain           ();
use Selecto::Domain             ();
use Selecto::Engine             ();
use Selecto::Expression         ();
use Selecto::Query              ();

# The parts of t/two_worlds.t: a small shop in several databases ("worlds") that
# differ only in rows or values that a caller may not see, the domains over it,
# random requests, and the whole answer to a request as text. A request is plain
# data, so it can be printed, repeated and made smaller.

my $E = 'Selecto::Expression';
my ( $T, $F ) = ( JSON::PP::true, JSON::PP::false );
my $json = JSON::PP->new->utf8->canonical->allow_nonref->allow_blessed->convert_blessed;

sub text_of { return $json->encode( $_[0] ) }

# --- Numbers that are the same wherever the test runs.

my $state = 1;
sub seed   { $state = $_[0]; return }
sub below  { $state = ( $state * 1103515245 + 12345 ) % 2**31; return int( $state / 65536 ) % $_[0] }
sub pick   { return $_[ below( scalar @_ ) ] }
sub chance { return below(100) < $_[0] }

# --- The tables. Products and orders have a tenant, products also a site; deals
# have a tenant; brands, buyers and fans belong to all; notes hang below a product
# and declare nothing, for they have no tenant column.

our %COLUMNS = (
    products => { id => 'integer', tenant_id => 'tenant', site_id => 'integer', name => 'string', status => 'string',
        brand_id => 'integer', main_order_id => 'integer', parent_id => 'integer', price => 'integer', secret => 'string' },
    orders => { id => 'integer', tenant_id => 'tenant', product_id => 'integer', buyer_id => 'integer', total => 'integer',
        kind => 'string', placed_on => 'date', secret => 'string' },
    deals  => { id => 'integer', tenant_id => 'tenant', brand_id => 'integer', price => 'integer', secret => 'string' },
    brands => { id => 'integer', name => 'string', kind => 'string', secret => 'string' },
    buyers => { id => 'integer', name => 'string', score => 'integer', secret => 'string' },
    fans   => { id => 'integer', brand_id => 'integer', buyer_id => 'integer' },
    notes  => { id => 'integer', product_id => 'integer', body => 'string' },
    tags   => { id => 'integer', name => 'string' },
    links  => { id => 'integer', product_id => 'integer', tag_id => 'integer', tenant_id => 'tenant' },
);
our @TABLES = sort keys %COLUMNS;
my %TENANT = map { ( $_ => 1 ) } qw(products orders deals);

sub table_name { return "tw_$_[0]" }

# Creates and fills one world. %o: text (the tenant is text), rows ({table => [row...]}).
sub fill {
    my ( $dbh, $kind, $rows, %o ) = @_;
    my $temporary = $kind =~ /\A(?:mysql|mariadb|sqlite)\z/ ? '' : 'TEMPORARY ';
    my %type = ( integer => 'INTEGER', string => 'VARCHAR(40)', date => 'DATE', tenant => $o{text} ? 'VARCHAR(40)' : 'INTEGER' );
    for my $table (@TABLES) {
        my $columns = $COLUMNS{$table};
        my $name    = table_name($table);
        $dbh->do("DROP TABLE IF EXISTS $name");
        $dbh->do( "CREATE ${temporary}TABLE $name (" . join( ', ', map { "$_ $type{ $columns->{$_} }" . ( $_ eq 'id' ? ' PRIMARY KEY' : '' ) } sort keys %$columns ) . ')' );
        for my $row ( @{ $rows->{$table} // [] } ) {
            my @names = sort keys %$row;
            $dbh->do( "INSERT INTO $name (" . join( ', ', @names ) . ') VALUES (' . join( ', ', ('?') x @names ) . ')', undef, @{$row}{@names} );
        }
    }
    return unless $kind eq 'sqlite' && $o{search};
    $dbh->do('DROP TABLE IF EXISTS tw_search');
    my $searched = table_name( $o{search} );
    $dbh->do("CREATE VIRTUAL TABLE tw_search USING fts5(name, content='$searched', content_rowid='id')");
    $dbh->do(q{INSERT INTO tw_search (tw_search) VALUES ('rebuild')});
    return;
}

my @WORDS = qw(own other Acme bolt nut);

# Rows that every world has: those of tenant $own and of nobody. Some of them
# refer to rows that only another tenant may have.
sub common_rows {
    my ($own) = @_;
    my @tenant = ( tenant_id => $own );
    my %rows   = (
        brands => [ map { { id => $_, name => $WORDS[$_], kind => 'open', secret => 'x' } } 1 .. 3 ],
        buyers => [ map { { id => $_, name => $WORDS[ $_ - 1 ], score => 10 * $_, secret => 'x' } } 1 .. 4 ],
        fans   => [ map { { id => $_, brand_id => 1 + $_ % 3, buyer_id => 1 + $_ % 4 } } 1 .. 5 ],
        tags   => [ map { { id => $_, name => $WORDS[$_] } } 1 .. 3 ],
    );
    $rows{products} = [
        map { { id => $_, @tenant, site_id => 5, name => $WORDS[ $_ % 5 ], status => $_ % 2 ? 'open' : 'closed', secret => 'x', price => 5 * $_,
                brand_id => $_ == 4 ? undef : 1 + $_ % 3, main_order_id => [ undef, 11, 51, 12, undef, 13 ]->[$_], parent_id => [ undef, undef, 1, 2, 53, 1 ]->[$_] } } 1 .. 5
    ];
    $rows{orders} = [
        map { { id => 10 + $_, @tenant, product_id => [ 1, 1, 2, 3, 52, 1 ]->[ $_ - 1 ], buyer_id => [ 1, 3, 1, undef, 2, 1 ]->[ $_ - 1 ],
                total => 10 * $_, kind => $_ % 2 ? 'web' : 'shop', placed_on => "2026-0$_-10", secret => 'x' } } 1 .. 6
    ];
    $rows{deals} = [ map { { id => $_, @tenant, brand_id => 1 + $_ % 2, price => $_, secret => 'x' } } 1 .. 3 ];
    $rows{notes} = [ map { { id => $_, product_id => 1 + $_ % 3, body => $WORDS[$_] } } 1 .. 4 ];
    $rows{links} = [ map { { id => $_, @tenant, product_id => $_, tag_id => 1 + $_ % 2 } } 1 .. 3 ];
    return \%rows;
}

# Rows that a caller limited to one tenant may not see, at random, of the @others.
sub hidden_rows {
    my (@others) = @_;
    my $some = sub { return map { $_[0] + $_ } grep { chance(65) } 1 .. $_[1] };
    my @products = map { { id => $_, tenant_id => pick(@others), site_id => pick( 5, 6 ), name => pick( @WORDS, 'secret' ), status => pick(qw(open closed)),
            brand_id => pick( 1 .. 3 ), main_order_id => pick( 11, 51, 52, undef ), parent_id => pick( 1, 51, undef ), price => 100 + below(900), secret => 'x' } } $some->( 50, 4 );
    return {
        products => \@products,
        notes    => [ map { { id => $_->{id}, product_id => $_->{id}, body => pick( @WORDS, 'secret' ) } } @products ],
        orders   => [ map { { id => $_, tenant_id => pick(@others), product_id => pick( 1, 2, 3, 5, 51, 52 ), buyer_id => pick( 1 .. 4, undef ),
                total => 1 + below(9999), kind => pick(qw(web shop)), placed_on => pick(qw(2025-12-31 2026-02-10 2027-01-01)), secret => 'x' } } $some->( 50, 7 ) ],
        deals => [ map { { id => $_, tenant_id => pick(@others), brand_id => pick( 1 .. 3 ), price => 1 + below(9999), secret => 'x' } } $some->( 50, 4 ) ],
        links => [ map { { id => $_, tenant_id => pick(@others), product_id => pick( 1 .. 5 ), tag_id => pick( 1 .. 3 ) } } $some->( 50, 4 ) ],
    };
}

# The references of each table: {column => table}.
my %REFERENCES = (
    products => { brand_id => 'brands', main_order_id => 'orders', parent_id => 'products' },
    orders   => { product_id => 'products', buyer_id => 'buyers' },
    deals    => { brand_id => 'brands' },
    notes    => { product_id => 'products' },
    links    => { product_id => 'products', tag_id => 'tags' },
);

# The rows of a world in which every reference stays within one tenant: one to a
# row of another tenant, or to a row that is not there, is empty. Rows that all
# worlds have (ids to 50) are the same in all of them.
sub with_right_references {
    my ($rows) = @_;
    my %tenant = map { my $table = $_; ( $table => { map { ( $_->{id} => $_->{tenant_id} // '' ) } @{ $rows->{$table} } } ) } @TABLES;
    my %right;
    for my $table (@TABLES) {
        my $to = $REFERENCES{$table} // {};
        for my $row ( @{ $rows->{$table} } ) {
            my %row = %$row;
            for my $column ( grep { defined $row{$_} } keys %$to ) {
                my $other = $tenant{ $to->{$column} }{ $row{$column} };
                $row{$column} = undef if !defined($other) || $row{id} <= 50 && $row{$column} > 50 || exists( $COLUMNS{$table}{tenant_id} ) && $TENANT{ $to->{$column} } && $other ne ( $row{tenant_id} // '' );
            }
            push @{ $right{$table} }, \%row;
        }
    }
    return \%right;
}

sub merged {
    my ( $rows, $more ) = @_;
    return { map { ( $_ => [ @{ $rows->{$_} // [] }, @{ $more->{$_} // [] } ] ) } @TABLES };
}

# --- The domains.

# Joins go from a table with a tenant to one with a tenant or a shared one, and
# from a shared table to shared ones alone.
my %LINKS = (
    products => {
        orders     => [qw(orders id product_id many)],
        main_order => [qw(orders main_order_id id one)],
        web_orders => [ qw(orders id product_id many), { where => { kind => 'web' } } ],
        dear_orders => [ qw(orders id product_id many), { conditions => [ { left => 'price', op => 'lt', right => 'total' } ] } ],
        brand      => [qw(brands brand_id id one)],
        parent     => [ qw(products parent_id id one), { source_scope_key => 'site_id', target_scope_key => 'site_id' } ],
        parts      => [qw(products id parent_id many)],
        notes      => [qw(notes id product_id many)],
        offers     => [qw(deals brand_id brand_id many)],
        buyers     => [ qw(buyers id id many), { through => { table => 'orders', owner_key => 'product_id', related_key => 'buyer_id' } } ],
        web_buyers => [ qw(buyers id id many), { through => { table => 'orders', owner_key => 'product_id', related_key => 'buyer_id', where => { kind => 'web' } } } ],
    },
    orders => { product => [qw(products product_id id one)], buyer => [qw(buyers buyer_id id one)] },
    brands => { fans   => [ qw(buyers id id many), { through => { table => 'fans', owner_key => 'brand_id', related_key => 'buyer_id' } } ] },
    buyers => { brands => [ qw(brands id id many), { through => { table => 'fans', owner_key => 'buyer_id', related_key => 'brand_id' } } ] },
    deals => { brand => [qw(brands brand_id id one)] },
    notes => {}, tags => {}, links => {}, fans => {},
);

# Joins from a shared table back to one with a tenant, which a domain should not
# have. They load, so what they show has to be right as well.
my %BACK = (
    brands => { products => [qw(products id brand_id many)], deals => [qw(deals id brand_id many)] },
    buyers => {
        orders   => [qw(orders id buyer_id many)],
        products => [ qw(products id id many), { through => { table => 'orders', owner_key => 'buyer_id', related_key => 'product_id' } } ],
    },
);
my %UNDECLARED = ( products => {
    tags => [ qw(tags id id many), { through => { table => 'links', owner_key => 'product_id', related_key => 'tag_id' } } ],
    own_links => [qw(links id product_id many)],
} );

sub links_of {
    my ( $table, $o ) = @_;
    my %links = ( %{ $LINKS{$table} }, $o->{back} ? %{ $BACK{$table} // {} } : (), $o->{undeclared} ? %{ $UNDECLARED{$table} // {} } : () );
    delete @links{ @{ $o->{without}{$table} // [] } };
    return \%links;
}

# %o: text (tenants are text), two (a site as well), search (the text index of
# SQLite, else a plain search), withheld (how "secret" is marked:
# hidden, internal or redacted where its table is declared; closed, with every role
# false; by_path or by_column, in the domain's own redact_fields or columns), without ({table => [links]}), back, undeclared.
sub contract {
    my ( $root, %o ) = @_;
    my $schemas = {};
    for my $table (@TABLES) {
        my %columns;
        for my $name ( sort keys %{ $COLUMNS{$table} } ) {
            next if $name eq 'secret' && !$o{withheld};
            next if $table eq 'links' && $name eq 'tenant_id';
            my $type = $COLUMNS{$table}{$name};
            $columns{$name} = { type => $type ne 'tenant' ? $type : $o{text} ? 'string' : 'integer' };
            $columns{$name}{nullable} = $T if $name =~ /_id\z/;
            $columns{$name}{ $o{withheld} } = $T if $name eq 'secret' && $o{withheld} =~ /\A(?:hidden|internal)\z/;
            $columns{$name}{$_} = $F for $name eq 'secret' && $o{withheld} eq 'closed' ? qw(selectable filterable sortable groupable aggregatable) : ();
        }
        my $links = links_of( $table, \%o );
        my %computed = $table eq 'products' && !( $o{without}{products} )
          ? ( sold => [ 'association_aggregate', 'orders', function => 'sum', field => 'total' ],
            best   => [ 'association_aggregate', 'buyers', function => 'max', field => 'score' ],
            wanted => [ 'association_exists', 'web_orders' ] )
          : $table eq 'brands' && !$o{without}{brands} ? (
            liked => [ 'association_aggregate', 'fans', function => 'max', field => 'score' ],
            $o{back} ? ( dealt => [ 'association_aggregate', 'deals', function => 'count', field => 'id' ] ) : (),
          )
          : ();
        %computed = () if $table ne $root;    # a joined one is refused
        for my $name ( sort keys %computed ) {
            my ( $kind, $association, %rest ) = @{ $computed{$name} };
            $columns{$name} = { type => $kind eq 'association_exists' ? 'boolean' : 'integer', computed => { kind => $kind, association => $association, %rest } };
        }
        $schemas->{$table} = {
            source_table => table_name($table), primary_key => 'id', fields => [ sort keys %columns ], columns => \%columns,
            ( $TENANT{$table} ? ( tenant_field => 'tenant_id' ) : () ),
            ( ( $o{withheld} // '' ) eq 'redacted' && $columns{secret} ? ( redact_fields => ['secret'] ) : () ),
            associations => { map {
                my ( $to, $owner, $related, $many, $rest ) = @{ $links->{$_} };
                my %rest = %{ $rest // {} };
                $rest{through} = { %{ $rest{through} }, table => table_name( $rest{through}{table} ) } if $rest{through};
                ( $_ => { queryable => $to, owner_key => $owner, related_key => $related, cardinality => $many, %rest } );
            } sort keys %$links },
        };
    }
    my $source = { %{ $schemas->{$root} } };

    # Nor is one of the root's own table computed where it is joined again.
    my $again = $schemas->{$root} = { %$source, columns => { %{ $source->{columns} } } };
    delete $again->{columns}{$_} for grep { $again->{columns}{$_}{computed} } keys %{ $again->{columns} };
    $again->{fields} = [ sort keys %{ $again->{columns} } ];
    my @first  = sort keys %{ $source->{associations} };
    my @paths  = targets( $root, \%o );
    my $public = sub { grep { $_ ne 'secret' } @{ $_[0]{fields} } };
    my %writes = $o{two} ? ( scope => { tenant => { field => 'site_id', satisfied_by => ['trusted_context'] } } ) : ();
    $source->{fts5_index} = { table => 'tw_search', key => 'id' } if ( $o{search} // '' ) eq 'sqlite' && $source->{columns}{name};
    my @near = grep { !$source->{associations}{$_}{through} } @first;
    my @secret = ( $o{withheld} // '' ) =~ /\Aby_/ ? grep { /secret\z/ } $source->{columns}{secret} ? 'secret' : (), map { $schemas->{ $_->{table} }{columns}{secret} ? "$_->{path}.secret" : () } paths( $root, 2, \%o ) : ();
    return {
        schema_version => 1, domain_version => '1', domain_fingerprint => "sha256:two-worlds-$root", name => "Shop $root",
        ( $o{withheld} // '' ) eq 'by_path' ? ( redact_fields => \@secret ) : (),
        ( $o{withheld} // '' ) eq 'by_column' ? ( columns => { map { ( $_ => { hidden => $T } ) } @secret } ) : (),
        source => $source, schemas => $schemas, joins => _joins( $root, 2, \%o ),
        retarget => { targets => { map { ( $_ => { label => $_ } ) } @paths } },
        query_library => {
            projections => { plain => { fields => [ grep { !$source->{columns}{$_}{computed} } $public->($source) ] }, whole => { fields => [ $public->($source) ] },
                map { ( "found_$_" => { fields => [ 'id', 'name', $_ eq 'none' ? () : "$_.id" ] } ) } $source->{columns}{name} ? ( 'none', @near ) : () },
            segments    => { map { ( "with_$_" => { filters => [ [ 'exists', $_ ] ] }, "named_$_" => { filters => [ [ 'gt', "$_.id", 1 ] ] } ) } @first },
        },
        ( $root eq 'products' && !$o{without}{products} ? ( query_members => _members() ) : () ),
        ( %writes ? ( writes => \%writes ) : () ),
        ( $o{search} && $source->{columns}{name} ? ( co_domains => { map { ( "with_$_" => { domain => $root, projection => "found_$_",
            search => { fields => ['name'], mode => 'prefix', configuration => 'simple' }, result => { value_field => 'id', label_field => 'name' } } ) } 'none', @near } ) : () ),
        ( $o{required_filters} ? ( required_filters => $o{required_filters} ) : () ),
    };
}

sub _members {
    my $spent = { source => 'orders', query => { select => [ 'product_id', { as => 'amount', aggregate => 'sum', field => 'total' } ], group_by => ['product_id'] } };
    return {
        ctes => {
            spent => { %$spent, join => { owner_key => 'id', related_key => 'product_id', type => 'left' } },
            tree  => {
                kind => 'recursive', source => 'products', max_depth => 5,
                base => { select => [ 'id', 'parent_id' ], filter => [ 'is_null', 'parent_id' ] }, step => { select => [ 'id', 'parent_id' ] },
                step_join => { owner_key => 'parent_id', related_key => 'id' }, join => { owner_key => 'id', related_key => 'parent_id', type => 'left' },
            },
        },
        subqueries => { spent_sub => { %$spent, on => [ { left => 'id', right => 'product_id' } ], type => 'left' } },
        laterals   => { latest => { source => 'orders', query => { select => ['total'], order_by => [ [ 'id', 'desc' ] ], limit => 1 },
                correlations => { product_id => 'id' }, join_type => 'left' } },
    };
}
my %MEMBER = ( spent => 'amount', tree => 'id', spent_sub => 'amount', latest => 'total' );

sub _joins {
    my ( $table, $depth, $o ) = @_;
    return {} unless $depth;
    my $links = links_of( $table, $o );
    return { map { ( $_ => { type => 'left', joins => _joins( $links->{$_}[0], $depth - 1, $o ) } ) } sort keys %$links };
}

# Every association path: {path, table, many, shared (it reaches no tenant), bridge
# (it goes through a join table with a tenant)}.
sub paths {
    my ( $table, $depth, $o, $from ) = @_;
    return () unless $depth;
    $from //= { path => '', many => 0, shared => 1, bridge => 0 };
    my $links = links_of( $table, $o );
    return map {
        my ( $to, undef, undef, $many, $rest ) = @{ $links->{$_} };
        my $at = {
            path => length $from->{path} ? "$from->{path}.$_" : $_, table => $to, many => $from->{many} || $many eq 'many' ? 1 : 0, direct => $many eq 'many' ? 1 : 0,
            bridge => $from->{bridge} || $rest->{through} && $TENANT{ $rest->{through}{table} } ? 1 : 0,
            shared => $from->{shared} && !$TENANT{$to} && !( $rest->{through} && $TENANT{ $rest->{through}{table} } ) ? 1 : 0,
        };
        ( $at, paths( $to, $depth - 1, $o, $at ) );
    } sort keys %$links;
}

# The paths that a query may be moved to: all of one step, and of two after a one.
sub targets {
    my ( $root, $o ) = @_;
    my $links = links_of( $root, $o );
    return map { $_->{path} } grep { $_->{path} !~ /\./ || $links->{ $_->{path} =~ s/\..*//r }[3] eq 'one' && $_->{path} !~ /\Aparent/ } paths( $root, 2, $o );
}

# --- Requests.

# What a scenario's requests can name: fields as {path, type, many, shared}, and paths.
sub vocabulary {
    my ( $root, $o ) = @_;
    my $contract = contract( $root, %$o );
    my @paths    = paths( $root, 2, $o );
    my @fields;
    for my $at ( { path => '', table => $root, many => 0, shared => 1, bridge => 0 }, @paths ) {
        my $relation = length $at->{path} ? $contract->{schemas}{ $at->{table} } : $contract->{source};
        for my $name ( @{ $relation->{fields} } ) {
            my $computed = $relation->{columns}{$name}{computed};
            push @fields, { %$at, path => length $at->{path} ? "$at->{path}.$name" : $name, name => $name, type => $relation->{columns}{$name}{type},
                computed => $computed ? 1 : 0, shared => $at->{shared} && !$computed ? 1 : 0, secret => $name eq 'secret' ? 1 : 0 };
        }
    }
    return { root => $root, fields => \@fields, paths => \@paths, targets => { map { ( $_ => 1 ) } targets( $root, $o ) }, o => $o, apart => $o->{apart},
        near => [ grep { !$contract->{source}{associations}{$_}{through} } sort keys %{ $contract->{source}{associations} } ], named => $contract->{source}{columns}{name} ? 1 : 0 };
}

my %VALUES = ( integer => [ 0, 1, 2, 5, 7, 8, 10, 30, 51, 500, 9999 ], string => [ @WORDS, qw(secret x web open a7 A7) ], date => [qw(2026-02-10 2026-04-01)], boolean => [ 0, 1 ] );

sub _field {
    my ( $words, $only ) = @_;
    my @fields = @{ $words->{fields} };
    @fields = grep { $_->{shared} } @fields if $words->{only_shared};
    @fields = grep { $only->($_) } @fields if $only;

    # A withheld field is one of many, so it is asked for on purpose.
    my $ask = $words->{o}{withheld} && chance(15);
    my @secret = grep { $_->{secret} } @fields;
    @fields = $ask && @secret ? @secret : grep { !$_->{secret} } @fields;
    return undef unless @fields;
    my @near = grep { $_->{path} !~ /\..*\./ } @fields;
    return pick( @near && chance(70) ? @near : @fields );
}
sub _path {
    my ( $words, $only ) = @_;
    my @paths = grep { ( !$words->{only_shared} || $_->{shared} ) && ( !$only || $only->($_) ) } @{ $words->{paths} };
    return @paths ? pick(@paths) : undef;
}

# A filter AST. $prefix takes the fields below a path, as "exists" does.
sub _filter {
    my ( $words, $depth, $under ) = @_;
    my $roll = below( $depth > 1 ? 6 : 10 );
    my $below = defined $under ? sub { $_[0]{path} =~ /\A\Q$under\E\.[^.]+\z/ } : undef;
    if ( $roll < 6 ) {
        my $field = _field( $words, $below ) // return [ 'gt', 'id', 0 ];
        my $name  = defined $under ? substr( $field->{path}, 1 + length $under ) : $field->{path};
        my $value = pick( @{ $VALUES{ $field->{type} } } );
        return [ pick(qw(is_null not_null)), $name ] if $roll == 0;
        return [ 'in', $name, [ $value, pick( @{ $VALUES{ $field->{type} } } ) ] ] if $roll == 1;
        return [ pick(qw(starts_with text_contains ends_with_ci)), $name, pick(qw(o s Ac)) ] if $roll == 2 && $field->{type} eq 'string';
        return [ 'eq', $name, $value ] if $field->{type} eq 'boolean';
        return [ pick(qw(eq ne gt gte lt lte)), $name, $value ];
    }
    return [ 'not', _filter( $words, $depth + 1, $under ) ] if $roll == 6;
    return [ pick(qw(and or)), [ map { _filter( $words, $depth + 1, $under ) } 1, 2 ] ] if $roll == 7 || defined $under;
    my $at = _path($words) // return [ 'gt', 'id', 0 ];
    return [ 'exists', $at->{path}, chance(50) ? _filter( $words, 2, $at->{path} ) : () ];
}

# A field to list, not computed, and a condition, for lists of plain rows.
sub field     { my ( $words, $bridge ) = @_; return _field( $words, sub { !$_[0]{computed} && $_[0]{bridge} == $bridge } )->{path} }
sub condition { my ($words) = @_; return [ pick(qw(gt lte)), _field( $words, sub { !$_[0]{computed} && !$_[0]{many} && $_[0]{type} eq 'integer' } )->{path}, pick( 1, 5, 20 ) ] }

# A filter of the Explorer or, $flat, of the remote query route: neither filters on
# a to-many relation.
sub _wire_filter {
    my ( $words, $flat, $depth ) = @_;
    return { pick(qw(any all)) => [ map { _wire_filter( $words, $flat, $depth + 1 ) } 1, 2 ] } if !$flat && $depth < 2 && chance(20);
    my $field = _field( $words, sub { $_[0]{path} !~ /\..*\./ && !$_[0]{many} } );
    my $value = pick( @{ $VALUES{ $field->{type} } } );
    return { field => $field->{path}, op => pick(qw(is_null not_null)) } if chance(15);
    return { field => $field->{path}, op => 'eq', value => $value ? $T : $F } if $field->{type} eq 'boolean';
    return { field => $field->{path}, op => pick(qw(eq ne gt gte lt lte)), value => $value };
}

# A request to an engine, in Perl: see _query for what becomes of each part.
sub native_request {
    my ( $words, $way ) = @_;
    local $words->{only_shared} = $words->{public} && chance(80);
    my %q = ( way => $way );
    if ( chance(10) and my $to = _path( $words, sub { $words->{targets}{ $_[0]{path} } } ) ) {
        $q{retarget} = $to->{path};
        $q{where}    = [ _filter( $words, 0 ) ] if chance(40);
        my $below = _field( $words, sub { $_[0]{path} =~ /\A\Q$to->{path}\E\./ } );
        $q{select} = [ map { substr $_, 1 + length $to->{path} } $below ? $below->{path} : "$to->{path}.id" ];
        unshift @{ $q{select} }, 'id' if $q{select}[0] ne 'id';
        return \%q;
    }
    my $grouped = chance(25);
    if ($grouped) {
        $q{group} = [ map { _field($words)->{path} } 1 .. pick( 1, 1, 2 ) ];
        $q{mode}  = pick(qw(rollup cube sets)) if chance(15);
        $q{select} = [ @{ $q{group} }, map { _aggregate($words) } 1 .. pick( 1, 2 ) ];
    }
    elsif ( chance(8) ) { $q{select} = [ map { _aggregate($words) } 1 .. pick( 1, 2 ) ] }
    else {
        $q{select} = [ 'id', map { _output($words) } 1 .. pick( 1, 1, 2, 3 ) ];
        $q{order}  = [ map { [ _field($words)->{path}, pick(qw(asc desc)) ] } 1 .. pick( 1, 2 ) ] if chance(35);
        @q{qw(limit offset)} = ( pick( 0, 1, 2, 3 ), pick( 0, 0, 1 ) ) if chance(20);
        if ( $words->{root} eq 'products' && !$words->{only_shared} && !$words->{o}{without} && chance(12) ) {
            $q{member} = pick( sort keys %MEMBER );
            push @{ $q{select} }, "$q{member}.$MEMBER{$q{member}}";
        }
        if ( chance(12) ) { $q{source} = _source($words); push @{ $q{select} }, 'extra.v' unless $q{source}{as} =~ /\A(?:union|except|any|all)/ }
    }
    $q{where} = [ map { _filter( $words, 0 ) } 1 .. pick( 1, 1, 2 ) ] if chance(55);
    $q{count} = 1 if chance(6) && !$grouped && !$q{source};
    return \%q;
}

sub _aggregate {
    my ($words) = @_;
    my $function = pick(qw(count count_field count_distinct sum avg min max));
    return ['count'] if $function eq 'count';
    my $field = _field( $words, $function =~ /sum|avg/ ? sub { $_[0]{type} eq 'integer' } : sub { $_[0]{type} ne 'boolean' } );
    return [ $function, $field->{path} ];
}

sub _output {
    my ($words) = @_;
    my $roll = below(16);
    return _field($words)->{path} if $roll < 8;
    if ( $roll < 12 and my $at = _path( $words, sub { $_[0]{direct} && $_[0]{path} !~ /\./ } ) ) {
        my $child = _field( $words, sub { $_[0]{path} =~ /\A\Q$at->{path}\E\.[^.]+\z/ && $_[0]{type} ne 'boolean' } ) // { name => 'id', type => 'integer' };
        return [ 'related_count', $at->{path}, 'id' ] if $roll == 8;
        return [ 'related_sum',   $at->{path}, $child->{type} eq 'integer' ? $child->{name} : 'id' ] if $roll == 9;
        return [ 'related_values', $at->{path}, $child->{name} ] if $roll == 10;
        my $inner = _path( $words, sub { $_[0]{direct} && $_[0]{path} =~ /\A\Q$at->{path}\E\.[^.]+\z/ } );
        return [ 'related_collection', $at->{path}, $child->{name}, chance(50) ? pick( 1, 2 ) : 0, $inner && chance(60) ? $inner->{path} : () ];
    }
    my $field = _field($words)->{path};
    return [ 'coalesce', $field, $field ] if $roll == 12;
    return [ 'case', _filter( $words, 1 ), $field ] if $roll == 13;
    return [ 'window', pick(qw(row_number count)), $field ] if $roll == 14;
    return [ 'field_of', $field ];
}

# A second source. "limited" says how the host limited it; "open" is not at all.
sub _source {
    my ($words) = @_;
    my %apart = map { ( $_ => 1 ) } @{ $words->{apart} // [] };
    my $table = pick( grep { !$apart{$_} } qw(orders orders products brands deals) );
    my $value = { orders => 'total', products => 'price', brands => 'name', deals => 'price' }->{$table};
    my $key   = { orders => 'product_id', products => 'id', brands => 'id', deals => 'brand_id' }->{$table};
    return {
        as => pick(qw(cte cte subquery recursive union except any all lateral)), table => $table, key => $key, value => $value,
        limited => pick(qw(engine engine engine engine predicate predicate open)), chance(40) ? ( where => _filter( vocabulary( $table, $words->{o} ), 1 ) ) : (),
    };
}

# --- Answers.

# A scenario: {domain, engine => sub { ($adapter, $domain) -> engine }, own (its
# tenant), words, adapters}. Returns the canonical text of the whole answer.
sub answer {
    my ( $scenario, $adapter, $q ) = @_;
    my $text = eval {
        my $engine = $scenario->{engine}->( $adapter, $scenario->{domain} );
        my $result = $q->{way} =~ /\A(?:all|public|stream|bounded|twice|export)\z/ ? _native( $scenario, $adapter, $engine, $q ) : _routed( $scenario, $engine, $q );
        text_of($result);
    };
    return $text if defined $text;
    my $error = $@;
    return 'refused ' . text_of( blessed($error) && $error->isa('Selecto::Error') ? [ $error->code, $error->message, $error->details ] : ["died: $error"] );
}

sub _predicate { return $E->from_filter_ast( $_[0] ) }

sub _expression {
    my ( $item, $n ) = @_;
    return $item unless ref $item;
    my ( $kind, @arguments ) = @$item;
    return $E->count->as("n$n") if $kind eq 'count';
    return $E->$kind(@arguments)->as("n$n") if $kind =~ /\A(?:count_\w+|sum|avg|min|max|related_count|related_sum|related_values|coalesce)\z/;
    return $E->field( $arguments[0] )->as("n$n") if $kind eq 'field_of';
    return $E->case( [ _predicate( $arguments[0] ), $arguments[1] ] )->as("n$n") if $kind eq 'case';
    return $E->window( $arguments[0], [], order_by => [ [ $arguments[1], 'asc' ], [ 'id', 'asc' ] ] )->as("n$n") if $kind eq 'window';
    my ( $path, $field, $limit, $inner ) = @arguments;
    return $E->related_collection( $path, [ $field, $inner ? { key => 'inner', expression => $E->related_collection( $inner, ['id'], order_by => [ [ 'id', 'asc' ] ] ) } : () ],
        order_by => [ [ $field, 'asc' ], [ 'id', 'asc' ] ], $limit ? ( limit => $limit ) : () )->as("n$n");
}

sub _query {
    my ( $scenario, $adapter, $engine, $q ) = @_;
    my $n     = 0;
    my $query = $engine->query;
    $query = $query->with_member( $q->{member} ) if $q->{member};
    my $source = $q->{source};
    my ( $domain, $child ) = $source ? _child( $scenario, $adapter, $source ) : ();
    if ( $source && $source->{as} =~ /\A(?:cte|subquery|lateral|recursive)\z/ ) {
        my @k = ( columns => [qw(k v)] );
        $query = $source->{as} eq 'cte' ? $query->with_cte( extra => $domain, $child, @k, join => { owner_key => 'id', related_key => 'k', type => 'left' } )
          : $source->{as} eq 'subquery' ? $query->subquery_join( extra => $domain, $child, @k, on => [ { left => 'id', right => 'k' } ], type => 'left' )
          : $source->{as} eq 'lateral' ? $query->lateral_join( extra => $domain, $child, @k, correlations => { $source->{key} => 'id' }, type => 'left' )
          : $query->with_recursive_cte( extra => $domain, $child, $child, @k, max_depth => 3, join => { owner_key => 'id', related_key => 'k', type => 'left' },
            recursive_join => { owner_key => 'id', related_key => 'k', type => 'inner' } );
    }
    $query = $query->where( map { _predicate($_) } $_ ) for @{ $q->{where} // [] };
    $query = $query->where( $source->{as} eq 'any' ? $E->compare_any( 'eq', 'id', $domain, $child ) : $E->compare_all( 'ne', 'id', $domain, $child ) )
      if $source && $source->{as} =~ /\A(?:any|all)\z/;
    $query = $query->retarget( $q->{retarget} ) if $q->{retarget};
    my @select = map { _expression( $_, ++$n ) } @{ $q->{select} };
    if ( $source && $source->{as} =~ /\A(?:union|except)\z/ ) { @select = ( $E->field('id')->as('k'), $E->field( $source->{value} eq 'name' ? 'name' : 'id' )->as('v') ) }
    $query = $query->select(@select);
    if ( $q->{group} ) {
        my @group = @{ $q->{group} };
        my $mode  = $q->{mode} // '';
        $query = $mode eq 'rollup' ? $query->group_by_rollup(@group) : $mode eq 'cube' ? $query->group_by_cube(@group)
          : $mode eq 'sets' ? $query->group_by_grouping_sets( [@group], [] ) : $query->group_by(@group);
    }
    if ( $source && $source->{as} =~ /\A(?:union|except)\z/ ) {
        $query = $source->{as} eq 'union' ? $query->union_all( $domain, $child ) : $query->except( $domain, $child );
        return $query;
    }
    $query = $query->order_by(@$_) for @{ $q->{order} // [] }, $q->{order} || $q->{limit} ? [ 'id', 'asc' ] : ();
    $query = $query->limit( $q->{limit} )->offset( $q->{offset} ) if defined $q->{limit};
    return $q->{count} ? $query->count_query( $E->count->as('n') ) : $query;
}

# The domain and query of a second source, limited by its host or not.
sub _child {
    my ( $scenario, $adapter, $source ) = @_;
    my $domain = $scenario->{children}{ $source->{table} };
    my $query  = Selecto::Query->new;
    if ( $source->{limited} eq 'engine' ) {
        $query = Selecto::Engine->new( domain => $domain, adapter => $adapter, scope => { tenant => $scenario->{own} } )->query;
    }
    elsif ( $source->{limited} eq 'predicate' && $TENANT{ $source->{table} } ) {
        $domain = $domain->with_required_predicate( $E->eq( 'tenant_id', $scenario->{own} ) );
    }
    $query = $query->where( _predicate( $source->{where} ) ) if $source->{where};
    return ( $domain, $query->select( $E->field( $source->{key} )->as('k') ) ) if $source->{as} =~ /\A(?:any|all)\z/;
    return ( $domain, $query->select( $E->field( $source->{key} )->as('k'), $E->field( $source->{value} )->as('v') ) );
}

sub _native {
    my ( $scenario, $adapter, $engine, $q ) = @_;
    my $query = _query( $scenario, $adapter, $engine, $q );
    $engine = $engine->assert_tenant_boundary( access => 'read' ) if $scenario->{public} || $q->{way} =~ /\A(?:public|bounded)\z/;
    my $result;
    if ( $q->{way} eq 'stream' ) {
        my $stream = $engine->stream($query);
        my @rows;
        while ( my $row = $stream->next ) { push @rows, $row }
        $stream->close;
        $result = { rows => \@rows };
    }
    elsif ( $q->{way} eq 'bounded' ) { $result = Selecto::BoundedQuery->all( $engine, $query, max_rows => 500 ) }
    else {
        $engine->all($query) if $q->{way} eq 'twice';
        $result = $engine->all( $query, $q->{way} eq 'export' ? ( canonical_values => 1 ) : () );
    }
    return { columns => $result->{columns}, rows => _rows( $result->{rows}, $q, scalar @{ $q->{order} // [] } ) };
}

# Rows in the order they came where the query says which that is, else sorted. Of
# a page without an order of all its rows only the number counts.
sub _rows {
    my ( $rows, $q, $ordered ) = @_;
    return $rows unless ref($rows) eq 'ARRAY';

    # The values of related rows come in no promised order.
    if ( grep { ref eq 'ARRAY' && $_->[0] eq 'related_values' } @{ $q->{select} // [] } ) {
        $rows = [ map { ref eq 'ARRAY' ? [ map { ref eq 'ARRAY' ? [ sort { text_of($a) cmp text_of($b) } @$_ ] : $_ } @$_ ] : $_ } @$rows ];
    }
    my $whole = $ordered && !$q->{many};
    return $rows if $whole;
    return scalar @$rows if $q->{many} && defined $q->{limit};
    return [ sort map { text_of($_) } @$rows ];
}

# How many to-many paths a request joins: each multiplies its rows.
sub width {
    my ( $words, $q ) = @_;
    my $text = text_of($q);
    return scalar grep { $_->{many} && $text =~ /"\Q$_->{path}\E\.\w/ } @{ $words->{paths} };
}

# Whether the rows of the request may repeat an id.
sub mark {
    my ( $words, $q ) = @_;
    my $text = text_of( { map { ( $_ => $q->{$_} ) } grep { !/\A(?:way|many)\z/ } keys %$q } );
    my %many = map { ( $_->{path} => 1 ) } grep { $_->{many} } @{ $words->{paths} };
    $q->{many} = ( $q->{member} || $q->{source} || $q->{retarget} || $q->{group} || grep { $text =~ /"\Q$_\E\.\w/ } keys %many ) ? 1 : 0;
    return $q;
}

# --- The routes, whose requests are JSON.

our @ROUTES = qw(query query query objects resource remote remote bounded_query explorer grouped pivot summary retargeted csv json spa spa spa_group spa_count spa_export canned canned nested lookup);

sub routed_request {
    my ( $words, $way ) = @_;
    local $words->{only_shared} = $words->{public} && chance(80);
    my %q = ( way => $way );
    return { %q, id => pick( 1 .. 5, 51 ), select => [ 'id', map { _field( $words, sub { !$_[0]{many} } )->{path} } 1 .. 2 ] } if $way eq 'resource';

    # The Explorers publish the fields of the root and one to-one step away.
    my $near = sub { return !$_[0]{many} && $_[0]{path} !~ /\..*\./ };
    return routed_request( $words, 'query' ) if $way eq 'lookup' && !$words->{named};
    if ( $way eq 'lookup' ) {
        return { way => $way, many => 1, co_domain => 'with_' . pick( 'none', $words->{only_shared} ? () : @{ $words->{near} } ), query => pick(qw(own other bolt secret)) };
    }
    if ( $way eq 'nested' ) {
        my $at     = _path( $words, sub { my ($at) = @_; return $at->{direct} && grep { $_ eq $at->{path} } @{ $words->{near} } } ) or return routed_request( $words, 'explorer' );
        my @fields = map { $_->{path} } grep { $_->{path} =~ /\A\Q$at->{path}\E\.[^.]+\z/ && !$_->{computed} && !$_->{secret} } @{ $words->{fields} };
        return { way => $way, many => 0, under => $at->{path}, select => [ 'id', [ @fields[ 0 .. ( $#fields > 2 ? 2 : $#fields ) ] ] ],
            chance(40) ? ( where => [ { field => 'id', op => pick(qw(gt lte)), value => pick( 1 .. 5 ) . '' } ] ) : () };
    }
    my $one  = sub { return _field( $words, sub { $near->( $_[0] ) && !$_[0]{secret} } )->{path} };
    if ( $way =~ /\Aspa/ ) {
        my %seen;
        $q{select} = [ grep { !$seen{$_}++ } 'id', map { $one->() } 1, 2 ];
        $q{group}  = [ _field( $words, sub { $near->( $_[0] ) && !$_[0]{secret} && !$_[0]{computed} } )->{path} ] if $way eq 'spa_group';
        $q{measure} = _field( $words, sub { $near->( $_[0] ) && $_[0]{type} eq 'integer' && !$_[0]{secret} && !$_[0]{computed} } )->{path};
        $q{order}  = [ [ $one->(), pick(qw(asc desc)) ] ] if chance(40);
        my $field = _field( $words, sub { $near->( $_[0] ) && !$_[0]{secret} && $_[0]{type} =~ /integer|string/ } );
        $q{filter} = [ $field->{path}, $field->{type} eq 'integer' ? 'greater_than' : 'equals', pick( @{ $VALUES{ $field->{type} } } ) ] if chance(60);
        return \%q;
    }
    if ( $way eq 'canned' ) {
        my %seen;
        $q{select} = [ grep { !$seen{$_}++ } 'id', map { $one->() } 1 .. pick( 1, 2 ) ];
        $q{facet}  = $one->() if chance(60);
        $q{where}  = [ _filter( $words, 0 ) ] if chance(40);
        return \%q;
    }
    if ( $way =~ /\A(?:grouped|pivot|retargeted|summary)\z/ ) {
        my $under;
        if ( $way eq 'retargeted' ) {
            my $to = _path( $words, sub { $_[0]{path} !~ /\./ } );
            $q{retarget} = $to->{path} if $to;
            $under = qr/\A\Q$to->{path}\E\.[^.]+\z/ if $to;
        }
        my $field = sub { my ($type) = @_; return ( _field( $words, sub { !$_[0]{computed} && ( $under ? $_[0]{path} =~ $under : $near->( $_[0] ) ) && ( !$type || $_[0]{type} eq $type ) } ) // return )->{path} };
        $q{group}  = [ grep { defined } map { $field->() } 1 .. ( $way eq 'pivot' ? 2 : pick( 1, 2 ) ) ] unless $way eq 'summary';
        if ( $q{group} ) { my %seen; $q{group} = [ grep { !$seen{$_}++ } @{ $q{group} } ] }
        $q{way} = $way = 'grouped' if $way eq 'pivot' && @{ $q{group} } < 2;
        $q{measures} = [ map { [ pick(qw(count sum max min count_distinct)), $field->('integer') // 'id' ] } 1 .. pick( 1, 2 ) ];
        $q{rollup}   = 1 if $way eq 'grouped' && chance(25);
    }
    else {
        my $wide = $way =~ /\A(?:query|objects|bounded_query)\z/;
        $q{select} = [ 'id', map { _field( $words, $wide ? undef : $near )->{path} } 1 .. pick( 1, 2 ) ];
        if ( $way ne 'remote' && chance(25) and my $child = _field( $words, sub { $_[0]{direct} && $_[0]{path} =~ /\A[^.]+\.[^.]+\z/ && !$_[0]{computed} } ) ) { push @{ $q{select} }, [ $child->{path} ] }
        if ( $wide && chance(10) ) { $q{projection} = pick(qw(plain whole)); delete $q{select} }
        $q{order} = [ [ _field( $words, $wide ? undef : $near )->{path}, pick(qw(asc desc)) ] ] if chance(40);
        @q{qw(limit offset)} = ( pick( 1, 2, 3 ), pick( 0, 0, 1 ) ) if chance(35);
        $q{exact} = 1 if $way eq 'explorer' && chance(50);
    }
    my $wire = $way !~ /\A(?:query|objects|bounded_query)\z/;
    $q{where} = [ map { $wire ? _wire_filter( $words, $way eq 'remote', 0 ) : _filter( $words, 0 ) } 1 .. pick( 1, 2 ) ] if chance(50);
    if ( chance(15) ) {
        my $at = _path( $words, sub { $_[0]{path} !~ /\./ } );
        $q{segment} = pick(qw(with_ named_)) . $at->{path} if $at;
    }
    my %seen;
    $q{select} = [ grep { !$seen{$_}++ } @{ $q{select} } ] if $q{select};
    return \%q;
}

my %LIMITS = ( clock => '2026-12-23T00:00:00Z', default_timezone => 'UTC' );

sub _routed {
    my ( $scenario, $engine, $q ) = @_;
    my $way = $q->{way};
    if ( $way eq 'canned' ) {
        my $dataset = Selecto::Query->new;
        $dataset = $dataset->where( _predicate($_) ) for @{ $q->{where} // [] };
        my $page = Selecto::CannedPage->new(
            id => 'page', domain => $scenario->{domain}, dataset => { query => $dataset, entity_key => ['id'] },
            views    => [ { id => 'list', kind => 'detail', query => Selecto::Query->new->select( @{ $q->{select} } )->order_by('id') } ],
            controls => [ $q->{facet} ? { id => 'pick', kind => 'facet', field => $q->{facet} } : () ],
        );
        my $result = $page->run( $engine, {} );
        delete $result->{elapsed_ms};
        return $result;
    }
    return _spa( $scenario, $engine, $q ) if $way =~ /\Aspa/;
    if ( $way eq 'lookup' ) {
        my $found = Selecto::CoDomain->lookup( source_domain => $scenario->{domain}, engine => $engine, co_domain => $q->{co_domain}, query => $q->{query} );
        return { %$found, results => _rows( $found->{results}, $q, 0 ) };
    }
    return _nested( $engine, $q ) if $way eq 'nested';
    my $handler = Selecto::API::EngineHandler->new( $way eq 'bounded_query' ? ( bounded_results => 1 ) : () );
    return $handler->resource( $engine, { id => $q->{id}, fields => join ',', @{ $q->{select} } } ) if $way eq 'resource';

    my %body;
    my $aliases = 0;
    if ( $q->{measures} ) {
        $body{select} = [ @{ $q->{group} // [] }, map { { aggregate => $_->[0], field => $_->[1], alias => 'n' . ++$aliases } } @{ $q->{measures} } ];
        $body{group_by} = $q->{group} if $q->{group};
        $body{rollup}   = $T if $q->{rollup};
        $body{pivot}    = { column => $q->{group}[-1] } if $way eq 'pivot';
        $body{retarget} = $q->{retarget} if $q->{retarget};
    }
    else {
        $body{projection} = $q->{projection} if $q->{projection};
        $body{select} = [ map { $way eq 'remote' && /\./ ? { field => $_, alias => s/\./_/gr } : $_ } @{ $q->{select} } ] if $q->{select};
        $body{order_by} = [ map { { field => $_->[0], direction => $_->[1] } } @{ $q->{order} // [] }, [ 'id', 'asc' ] ];
        $body{limit}  = $q->{limit}  if defined $q->{limit};
        $body{offset} = $q->{offset} if defined $q->{offset};
    }
    $body{filters}  = $q->{where} if $q->{where};
    $body{segments} = [ $q->{segment} ] if $q->{segment};
    my $ordered = @{ $q->{order} // [] };
    if ( $way =~ /\A(?:query|objects|bounded_query)\z/ ) {
        $body{row_format} = 'objects' if $way eq 'objects';
        my $result = $handler->query( $engine, \%body );
        $result->{rows} = _rows( $result->{rows}, $q, $ordered );
        return $result;
    }
    # One route object serves all requests, as in an application.
    state %route;
    my ( $route, $path, $format ) = @{ $route{ $way eq 'remote' ? 'remote' : 'explorer' } //= [
      $way eq 'remote'
      ? ( Selecto::API::RemoteQuery->new( base_path => '/r', %LIMITS{default_timezone} ), '/r/query', 'selecto.remote-query' )
      : ( Selecto::API::Explorer->new( base_path => '/r', id => 'r', publication => 'p', count_exact => 1, %LIMITS ), '/r/explorer-query', 'selecto.explorer-query' ) ] };
    $body{count} = 'exact' if $q->{exact};
    my $accept = { csv => 'text/csv', json => 'application/json' }->{$way};
    my $response = $route->request( $engine, { method => 'POST', path => $path, content_type => 'application/json', ( $accept ? ( accept => $accept ) : () ),
        body => { format => $format, format_version => 1, query => \%body } } );
    my $content = $way eq 'csv' && $response->{status} == 200 ? [ split /\r?\n/, $response->{body} ] : $json->decode( $response->{body} );
    if ( $response->{status} != 200 ) { return { refused => 1, status => $response->{status}, body => $content } }
    if ( ref($content) eq 'ARRAY' ) { return { rows => _rows( $content, $q, $ordered ) } }
    $content->{data}{rows} = _rows( $content->{data}{rows}, $q, $ordered || $q->{group} );
    return $content;
}

# Rows with their children: the route wants the context of its feature list back.
sub _nested {
    my ( $engine, $q ) = @_;
    my $route    = Selecto::API::Explorer->new( base_path => '/r', id => 'r', publication => 'p', publish_domain => 1, nested_detail => { collection => $q->{under} }, %LIMITS );
    my $features = $json->decode( $route->request( $engine, { method => 'GET', path => '/r/nested-detail-features' } )->{body} );
    return { refused => 1, status => 0, body => $features } if $features->{error};
    my $context = encode_base64( text_of( { profile => $features->{profile}, fingerprint => $features->{domain}{fingerprint}, publication => 'p', revision => $features->{revision} } ), '' );
    $context =~ tr{+/}{-_};
    my $response = $route->request( $engine, { method => 'POST', path => '/r/query', content_type => 'application/json', headers => { 'Selecto-Nested-Detail-Context' => $context =~ s/=+\z//r },
        raw_body => text_of( { format => 'selecto.remote-query', format_version => 1, query => { select => $q->{select}, order_by => [ { field => 'id', direction => 'asc' } ], $q->{where} ? ( filters => $q->{where} ) : () } } ) } );
    my $body = $json->decode( $response->{body} );
    return $response->{status} == 200 ? $body : { refused => 1, status => $response->{status}, body => $body };
}

sub _spa {
    my ( $scenario, $engine, $q ) = @_;
    my $words = $scenario->{words};
    my $id    = sub { return $_[0] =~ /\./ ? $_[0] : "source.$_[0]" };
    my %type  = ( integer => 'integer', string => 'text', date => 'date', boolean => 'boolean' );
    my @fields = map { { id => $id->( $_->{path} ), label => $_->{path}, type => $type{ $_->{type} }, ( map { ( $_ => $T ) } qw(selectable sortable groupable aggregatable) ),
            filterOperators => [ $_->{type} eq 'integer' ? qw(equals greater_than in) : 'equals' ], aggregateFunctions => [ $_->{type} eq 'integer' ? qw(count sum min max) : 'count' ] } }
      grep { !$_->{many} && !$_->{secret} && $_->{path} !~ /\..*\./ } @{ $words->{fields} };
    my $spa = Selecto::API::Spa->new( domains => [ { engine => $engine, descriptor => {
        schema => 'selecto.spa.domain-descriptor/v1', schemaVersion => 1, id => 'shop', name => 'Shop', source => 'shop', primaryKey => 'source.id', capabilities => ['export'], fields => \@fields } } ] );
    my $filters = { conjunction => 'and', items => [ $q->{filter} ? { field => $id->( $q->{filter}[0] ), operator => $q->{filter}[1], value => $q->{filter}[2] } : () ] };
    my $grouped = $q->{way} eq 'spa_group';
    my $view    = $grouped
      ? { groupBy => [ map { $id->($_) } @{ $q->{group} } ], aggregates => [ { field => $id->( $q->{measure} ), function => 'sum' } ] }
      : { selected => [ map { $id->($_) } @{ $q->{select} } ], $q->{order} ? ( orderBy => [ ( map { { field => $id->( $_->[0] ), direction => $_->[1] } } @{ $q->{order} } ), { field => 'source.id', direction => 'asc' } ] ) : () };
    my $path = { spa_count => 'query/count', spa_export => 'exports/json' }->{ $q->{way} } // 'query';
    my $response = $spa->request( { method => 'POST', path => "/api/selecto/$path", body => {
        schema => 'selecto.spa.query-request/v1', domainId => 'shop', view => $grouped ? 'aggregate' : 'detail', state => $view, filters => $filters, page => { number => 1, size => 30 } } } );
    my $answer = { status => $response->{status}, json => $response->{json} // $response->{body} };
    $answer->{refused} = 1 if $response->{status} != 200;
    return $answer;
}

1;
