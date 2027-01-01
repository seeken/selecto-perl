package Selecto::TenantLimits;

use 5.034;
use strict;
use warnings;
use Scalar::Util             qw(blessed);
use Selecto::Error           ();
use Selecto::Identifier      ();
use Selecto::Expression      ();
use Selecto::ValueExpression ();

# The tenants a query is limited to, and the one rule for what is nested in it
# or reached from it. Nothing else reads a tenant out of a predicate.
#
# A domain has a tenant column per role: 'tenant' (source.tenant_field) and, on
# a two-column domain, 'site' (a different writes.scope.tenant column).
#
# A limit is in normal form: one entry per tenant column that a condition names,
#
#   { domain => name, columns => [[name, role], ...], types => {name => type},
#     table => name, keys => [its primary key],
#     paired => both roles are declared, named => a tenant column is limited,
#     undeclared => there is none to limit,
#     entries => {name => {conditions => [...], sets => [[id, ...], ...]}} }
#
# An entry whose conditions are all eq or in has the id lists, one per condition.
# Lists with a single id in common settle an entry, whatever else names the
# column: every row that the domain reads has that id. Otherwise any other
# condition makes it undecidable, and so do lists with nothing in common: it has
# no sets, and whoever needs them refuses. An engine's tenant on a domain without a tenant column is an
# entry for the column ''.

my $NAMELESS = '';

# The limits on a domain: those a retarget carried over from the domain it
# started in, then its own. $tenant is a trusted engine tenant to count when the
# domain has no tenant column; $bound says that there is one, which then
# stands in for the tenant that an undeclared limit does not name.
sub of {
    my ( $class, $domain, $tenant, $bound ) = @_;
    my $own = $domain->_derived( tenant_limits => sub { [ _own($domain) ] } );
    my @limits = ( @{ $domain->{_tenant_carry} // [] }, @$own );
    @limits = grep { !$_->{undeclared} } @limits if $bound || defined $tenant;
    push @limits, _engine_limit( $domain, $tenant )
      if defined($tenant) && !defined( $domain->tenant_field );
    return @limits;
}

# The tables with a tenant that a domain declares, each with its tenant field:
# its own, those of its associations, and those of its schemas, which also tell
# about a bridge. The keys are bare names: see Selecto::Identifier::same_table.
sub tenant_tables {
    my ( $class, $domain ) = @_;
    return $domain->_derived(
        tenant_tables => sub {
            my %tables;
            my $contract = $domain->{contract};
            $contract = {} unless ref($contract) eq 'HASH';
            my $schemas = $contract->{schemas};
            for my $relation ( $contract->{source},
                ref($schemas) eq 'HASH' ? values(%$schemas) : () )
            {
                next unless ref($relation) eq 'HASH';
                my ( $table, $field ) =
                  @{$relation}{qw(source_table tenant_field)};
                $tables{ Selecto::Identifier::bare_table($table) } = $field
                  if defined($table) && defined($field) && !ref($field);
            }
            $tables{ Selecto::Identifier::bare_table( $domain->table ) } =
              $domain->tenant_field
              if defined $domain->tenant_field;
            return \%tables;
        }
    );
}

# The tenant columns of the join table of $association, which $root reaches from
# $parent (undef: from its own rows), as relations that on_relation takes. Only a
# declaration for that table tells them: a schema with a tenant_field, the domain
# itself, or the one that a retarget started in. Each names the tenant column of
# the same role in the relation before the table and in the one after it, if they
# have one: the three have to agree.
sub bridges {
    my ( $class, $root, $association, $parent ) = @_;
    my $table = $association->through->{table};
    my $tables =
      $root->_derived( bridge_tenants => sub { _bridge_tenants($root) } );
    my ( $found, $differ, $stored ) =
      @{ $tables->{ Selecto::Identifier::bare_table($table) } // return };
    my $family = $root->{_tenant_family};
    my $role = sub { $family && $_[0] eq $family->{site} ? 'site' : 'tenant' };
    my @before =
      $parent
      ? map { [ $_, $role->($_) ] }
      grep  { defined } $parent->target_tenant_field
      : _columns($root);
    my @after =
      map { [ $_, $role->($_) ] }
      grep { defined } $association->target_tenant_field;
    return map {
        my $field = $_;
        my ( $source, $target ) = map {
            my ($same) = grep { $_->[1] eq $role->($field) } @$_;
            $same ? $same->[0] : undef;
        } \@before, \@after;
        bless {
            name                => $table,
            fields              => { %$stored, $field => $found->{$field} },
            source_tenant_field => $source,
            target_tenant_field => $field,
            after               => $target,
            differ              => $differ
          },
          'Selecto::TenantLimits::Bridge';
    } sort keys %$found;
}

# Every table with a tenant, as {bare name => [{tenant field => its type}, names,
# {tenant column of the domain that it stores => its type}]}.
# The names are there where schemas write the table in more than one way, such as
# sales.orders and archive.orders, and do not declare the same tenant for it: then
# nothing tells which of them a bare name means.
sub _bridge_tenants {
    my ($domain) = @_;
    my ( %tables, %names, %stored );
    my $schemas = ( $domain->{contract} // {} )->{schemas};
    for my $relation ( ref($schemas) eq 'HASH' ? values(%$schemas) : () ) {
        next unless ref($relation) eq 'HASH';
        my ( $table, $field ) = @{$relation}{qw(source_table tenant_field)};
        next unless defined $table;
        $field = undef if ref($field);
        my $bare = Selecto::Identifier::bare_table($table);
        $names{$bare}{$table}{ $field // '' } = 1;
        next unless defined $field;
        my $columns = $relation->{columns} // {};
        my $type    = sub {
            my $column = $columns->{ $_[0] };
            return ref($column) eq 'HASH' ? $column->{type} : undef;
        };
        $tables{$bare}{$field} = $type->($field);
        my @key =
          map { ref($_) eq 'ARRAY' ? @$_ : $_ // () } $relation->{primary_key};
        for my $name ( grep { $columns->{$_} } _family_names($domain) ) {
            $stored{$bare}{$name} = $type->($name)
              unless @key == 1 && $key[0] eq $name;
        }
    }
    for my $limit (
        @{ $domain->{_tenant_carry} // [] },
        _limit( $domain, [ _columns($domain) ] )
      )
    {
        my $field = ( $limit->{columns}[0] // next )->[0];
        $tables{ Selecto::Identifier::bare_table( $limit->{table} ) }{$field}
          //= $limit->{types}{$field}
          unless $field eq $NAMELESS;
    }
    return {
        map {
            my $name = $_;
            my %said = map { ( join( "\0", sort keys %$_ ) => 1 ) }
              values %{ $names{$name} };
            (
                $name => [
                    $tables{$name},
                    keys(%said) > 1 ? [ sort keys %{ $names{$name} } ] : undef,
                    $stored{$name} // {}
                ]
            );
        } keys %tables
    };
}

sub _own {
    my ($domain) = @_;
    my $required = $domain->required_predicate // return;
    my @columns  = _columns($domain);
    my %column   = map { ( $_->[0] => 1 ) } @columns;
    my $limit    = _limit( $domain, \@columns );
    return {
        %$limit,
        named      => 1,
        undeclared => 1,
        joined     => (
            scalar grep { _joined_tenant( $domain, "$_" ) }
              Selecto::Expression->field_references($required)
        )
      }
      unless @columns;
    my @conditions = _conjuncts($required);
    for my $condition (@conditions) {
        my %fields = map { ( "$_" => 1 ) }
          Selecto::Expression->field_references($condition);
        $limit->{named} = 1
          if grep { $column{$_} || _joined_tenant( $domain, $_ ) } keys %fields;
    }
    for my $name ( keys %column ) {
        my $entry = _entry( $name, $limit->{types}{$name}, @conditions );
        $limit->{entries}{$name} = $entry if $entry;
    }
    return $limit;
}

# The entry that the conditions make for a column, if one names it.
sub _entry {
    my ( $name, $type, @conditions ) = @_;
    my ( @named, @sets, $open, $mixed );
    for my $condition (@conditions) {
        my %fields = map { ( "$_" => 1 ) }
          Selecto::Expression->field_references($condition);
        next unless $fields{$name};
        push @named, $condition;
        if ( my $ids = _ids( $condition, $name ) ) { push @sets, $ids }
        else {
            $open = 1;
            $mixed ||= keys(%fields) > 1 || !_simple($condition);
        }
    }
    return unless @named;
    my $common = @sets ? _common( \@sets, $type ) : {};
    $open = 1 if @sets && !%$common;
    if ( $open && keys(%$common) == 1 ) {
        my ($id) =
          grep { $common->{ __PACKAGE__->tenant_key( $_, $type ) } }
          @{ $sets[0] };
        return {
            conditions => [ Selecto::Expression->eq( $name, $id ) ],
            sets       => [ [$id] ]
        };
    }
    return {
        conditions => \@named,
        ( $open  ? ()             : ( sets => \@sets ) ),
        ( $mixed ? ( mixed => 1 ) : () )
    };
}

sub _limit {
    my ( $domain, $columns ) = @_;
    return {
        domain  => $domain->name,
        columns => $columns,
        types   => {
            map { ( $_->[0] => __PACKAGE__->field_type( $domain, $_->[0] ) ) }
              @$columns
        },
        paired  => _paired( $domain, $columns ),
        table   => $domain->table,
        keys    => $domain->primary_keys,
        entries => {},
    };
}

sub _engine_limit {
    my ( $domain, $tenant ) = @_;
    my ($column) = _columns($domain);
    my $name     = $column ? $column->[0] : $NAMELESS;
    my $field    = $column ? $name        : 'tenant';
    return {
        %{ _limit( $domain, [ [ $name, 'tenant' ] ] ) },
        named   => 1,
        entries => {
            $name => {
                conditions => [ Selecto::Expression->eq( $field, $tenant ) ],
                sets       => [ [$tenant] ]
            }
        }
    };
}

# The tenant columns of a domain as [name, role].
sub _columns {
    my ($domain) = @_;
    my $tenant   = $domain->tenant_field;
    my $family   = $domain->{_tenant_family};
    return
      defined($tenant)
      ? ( [ "$tenant", "$tenant" eq $family->{site} ? 'site' : 'tenant' ] )
      : ()
      if $family && !$family->{root};
    my @cols;
    my %seen;
    if ( defined $tenant ) {
        push @cols, [ "$tenant", 'tenant' ];
        $seen{"$tenant"} = 1;
    }
    if ( $family && ref( $family->{scopes} ) eq 'HASH' ) {
        for my $sname ( sort keys %{ $family->{scopes} } ) {
            next if $sname eq 'tenant';
            my $col = $family->{scopes}{$sname};
            next unless defined($col) && !$seen{"$col"}++;
            push @cols, [ "$col", $sname ];
        }
    }
    my $scope = ( $domain->_write_tenant_scope_view // {} )->{field};
    if ( defined($scope) && !$seen{"$scope"}++ ) {
        push @cols, [ "$scope", defined($tenant) ? 'site' : 'tenant' ];
    }
    return @cols;
}

# Whether the roles of a domain's columns are told apart.
sub _paired { return $_[0]{_tenant_family} || @{ $_[1] } > 1 ? 1 : 0 }

sub _joined_tenant {
    my ( $domain, $path ) = @_;
    return 0 if index( $path, '.' ) < 0;
    my $resolved = eval { $domain->resolve($path) } or return 0;
    my $tenant   = $resolved->{association}->target_tenant_field;
    return defined($tenant) && $tenant eq $resolved->{field} ? 1 : 0;
}

sub _conjuncts {
    my @pending = @_;
    my @conjuncts;
    while ( my $predicate = shift @pending ) {
        if ( $predicate->kind eq 'and' ) {
            unshift @pending, @{ $predicate->arguments->[0] // [] };
        }
        else { push @conjuncts, $predicate }
    }
    return @conjuncts;
}

# The ids a condition lists for a column, or undef when it is not eq or in.
sub _ids {
    my ( $condition, $name ) = @_;
    my $kind = $condition->kind;
    return unless $kind eq 'eq' || $kind eq 'in';
    my ( $left, $right ) = @{ $condition->arguments };
    return unless _is_field( $left, $name );
    my @ids;
    for my $value ( ref($right) eq 'ARRAY' ? @$right : $right ) {
        my $id = $value;
        if ( blessed($value) && $value->isa('Selecto::Expression') ) {
            return unless $value->kind eq 'literal';
            $id = $value->arguments->[0];
        }
        return if !defined($id) || ref($id);
        push @ids, $id;
    }
    return \@ids;
}

sub _is_field {
    my ( $value, $name ) = @_;
    return
         blessed($value)
      && $value->isa('Selecto::Expression')
      && $value->kind eq 'field'
      && ( !defined($name) || "$value->{arguments}[0]" eq $name );
}

# Whether a condition on one column is made of comparisons that mean the same
# on another column.
my %SIMPLE = map { ( $_ => 1 ) }
  qw(eq ne gt gte lt lte in not_in between is_null not_null);

sub _simple {
    my ($condition) = @_;
    my $kind        = $condition->kind;
    my @parts       = @{ $condition->arguments };
    return !grep { !_simple($_) } @{ $parts[0] // [] }
      if $kind eq 'and' || $kind eq 'or';
    return _simple( $parts[0] ) if $kind eq 'not';
    return 0 unless $SIMPLE{$kind} && _is_field( shift @parts );
    return !grep {
        ref($_)
          && !( blessed($_)
            && $_->isa('Selecto::Expression')
            && $_->kind eq 'literal' )
    } map { ref($_) eq 'ARRAY' ? @$_ : $_ } @parts;
}

# Whether the host limited the domain to a tenant, in a form that can be
# compared or not.
sub limits {
    my ( $class, $domain ) = @_;
    return ( grep { $_->{named} } $class->of($domain) ) ? 1 : 0;
}

# The same, counting a trusted engine tenant (see of), which is always a limit.
sub limited {
    my ( $class, $domain, %engine ) = @_;
    return $engine{bound} || $class->limits($domain) ? 1 : 0;
}

# The tenant columns by which a read of Selecto::NestedRows may stand beside another:
# [ column of $root, column of $source, whether both have one and the same tenant ].
# Those that $root is limited on, or its first if that is none or $source has none
# of them.
sub beside {
    my ( $class, $root, $source ) = @_;
    my $table = _table( $source->{domain} );
    my ( @pairs, %seen );
    for my $limit ( @{ $root->{limits} } ) {
        push @pairs, grep { !$seen{"@$_"}++ } _held( $limit, $table );
    }
    if ( !@pairs ) {
        my ($first) = _columns( $root->{domain} );
        my $limit = _limit( $root->{domain}, [$first] );
        $limit->{entries} = { $first->[0] => {} };
        @pairs            = _held( $limit, $table );
        @pairs = [ $table->{columns}[0][0], $first->[0] ] unless @pairs;
    }
    return map {
        my ( $own, $outer ) = @$_;
        my ( $left, $right ) =
          ( _one( $root, $outer ), _one( $source, $own ) );
        [
            $outer, $own,
            defined($left) && defined($right) && _same( $left, $right )
        ]
    } @pairs;
}

# Whether $field is a tenant column of the domain.
sub names {
    my ( $class, $domain, $field ) = @_;
    return
      defined($field) && scalar grep { $_->[0] eq $field } _columns($domain);
}

# Whether a read has one tenant in its column.
sub one { return defined _one( @_[ 1, 2 ] ) }

sub _one {
    my ( $read, $column ) = @_;
    my $table = _table( $read->{domain} );
    for my $limit ( @{ $read->{limits} } ) {
        my ($held) = grep { $_->[0] eq $column } _held( $limit, $table );
        my $name   = $held ? $held->[1] : $column;
        my $sets   = ( $limit->{entries}{$name} // next )->{sets} or next;
        my $type   = $limit->{types}{$name};
        my ( $key, @more ) = keys %{ _common( $sets, $type ) };
        return [ $key, $type, $sets->[0] ] if defined($key) && !@more;
    }
    return undef;
}

sub _same {
    my ( $left, $right ) = @_;
    return $left->[0] eq $right->[0]
      if _category( $left->[1] ) eq _category( $right->[1] );
    return scalar %{ _common( [ $left->[2], $right->[2] ], undef ) };
}

# Whether the host limited the domain to a tenant that every part of a statement
# is held to. A predicate on a table without a tenant says nothing of one, unless
# it names that of a joined relation.
sub binds {
    my ( $class, $domain ) = @_;
    return ( grep { $_->{named} && ( !$_->{undeclared} || $_->{joined} ) }
          $class->of($domain) ) ? 1 : 0;
}

# The tenant columns of a two-column domain that the host or the engine limits its
# reads on. Every table with a tenant that stores one is held to it, whichever of the
# two it declares; a column that nothing limits stays free.
sub held_columns {
    my ( $class, $domain, %engine ) = @_;
    my ( $tenant, $site ) = _family_names($domain) or return;
    my @limits = $class->of( $domain, @engine{qw(tenant bound)} );
    return grep {
        my $name = $_;
        $engine{bound} && $name eq $tenant
          || grep { $_->{entries}{$name} }
          @limits
    } ( $tenant, $site );
}

# The limits for the domain that a retarget of $domain compiles on. They still
# limit what it reaches and nests.
sub carried {
    my ( $class, $domain, @engine ) = @_;
    return [
        map {
            { %$_, named => 1 }
        } $class->of( $domain, @engine )
    ];
}

# Whether a nested query on the domain is held to the tenants around it.
sub tenanted {
    my @columns = _columns( $_[1] );
    return @columns ? 1 : 0;
}

# The host limited a read to a tenant on a domain that declares no tenant field.
sub undeclared {
    my ( $class, $domain ) = @_;
    return {
        %{ _limit( $domain, [] ) },
        named      => 1,
        undeclared => 1,
        given      => 1
    };
}

# Whether a query on the domain is held to a tenant: that of the engine, or a
# limit of the host on a tenant column. A condition on another column of a table
# without a tenant is none.
sub held {
    my ( $class, $domain, %engine ) = @_;
    return 1 if $engine{bound};
    return (
        grep {
            $_->{undeclared} ? $_->{given} || $_->{joined} : %{ $_->{entries} }
        } $class->of($domain)
    ) ? 1 : 0;
}

# Whether $association goes through a join table that the domain does not
# describe. Its rows may be those of any tenant, and nothing says so. $root
# reaches it from $parent (undef: from its own rows). That these are rows of a
# tenant says nothing about it: two tenants may have the same id, and one may link
# to the id of another. Scope keys that pair their tenant field do.
sub undescribed {
    my ( $class, $root, $association, $parent ) = @_;
    my $through = $association->through;
    my $tenant  = $parent ? $parent->target_tenant_field : $root->tenant_field;
    return 0
      if defined($tenant)
      && defined( $through->{through_scope_key} )
      && ( $through->{source_scope_key} // '' ) eq $tenant;
    my $table = $through->{table};
    return !grep { Selecto::Identifier::same_table( $_, $table ) }
      @{ $root->_derived( described_tables => \&_described_tables ) };
}

# The tables that a domain describes: its own, that of the domain that a retarget
# started in, those of its schemas and, without schemas, those that it joins.
sub _described_tables {
    my ($domain) = @_;
    my $schemas  = ( $domain->{contract} // {} )->{schemas};
    my @schemas  = ref($schemas) eq 'HASH' ? values(%$schemas) : ();
    return [
        grep { defined && !ref } $domain->table,
        ( map { $_->{table} } @{ $domain->{_tenant_carry} // [] } ),
        @schemas
        ? map { ref($_) eq 'HASH' ? $_->{source_table} : () } @schemas
        : map { $_->table } values %{ $domain->associations }
    ];
}

# The keys of the tenants a domain is limited to on its tenant field, if known.
sub listed {
    my ( $class, $domain ) = @_;
    my $field = $domain->tenant_field // return;
    my @entries =
      grep { defined } map { $_->{entries}{$field} } $class->of($domain);
    return if !@entries || grep { !$_->{sets} } @entries;
    return unless wantarray;
    my @keys = sort keys %{
        _common(
            [ map { @{ $_->{sets} } } @entries ],
            $class->field_type( $domain, $field )
        )
    };
    return @keys;
}

# The limited columns that a table is held to, as [its column, limited column].
# $table is {columns => [[name, role], ...], paired => ..., names => [every
# tenant column of its domain]}.
#
# Columns pair by role. A domain with one tenant column does not tell roles
# apart, so there the same name decides first. Where two two-column domains give
# one name different roles, nothing is decided, and the query is refused.
#
# A column is never held to a limit only because of its name.
sub _held {
    my ( $limit, $table ) = @_;
    my @held;
    for my $column ( @{ $table->{columns} } ) {
        my $name = _partner( $limit, $table, @$column ) // next;
        push @held, [ $column->[0], $name ] if $limit->{entries}{$name};
    }
    return @held;
}

# A field that a table does not declare a tenant, with the name of a limited
# column. A table that declares its tenant has told that the field is something
# else. One that declares none, or only a site where the limit has a tenant too,
# has not, and whoever reads it in a nested query is refused. @held is what the
# limit holds of the table, which has fields, its table name and primary keys.
#
# A primary key is no such field, unless the table is the limited one: the id of
# an order says nothing of the id of an organisation.
sub _untold {
    my ( $limit, $table, @held ) = @_;
    my ( %declared, %paired );
    $declared{ $_->[0] } = 1 for @{ $table->{columns} };
    $paired{ $_->[1] }   = 1 for @held;
    my $keys = $table->{keys};
    my ($name) = grep {
             $limit->{entries}{$_}
          && $table->{fields}{$_}
          && !$declared{$_}
          && !$paired{$_}
          && !(
               @$keys == 1
            && $keys->[0] eq $_
            && (
                %declared
                || !Selecto::Identifier::same_table(
                    $limit->{table}, $table->{table}
                )
            )
          )
    } map { $_->[0] }
      grep { !%declared || $_->[1] eq 'tenant' } @{ $limit->{columns} };
    return $name;
}

# $source is the domain that has the field, if it is not that of a relation. A
# site is never to be declared as a tenant_field (see docs/query-features.md).
sub _refuse_untold {
    my ( $limit, $name, $label, $source, @association ) = @_;
    my ($role) =
      map { $_->[1] } grep { $_->[0] eq $name } @{ $limit->{columns} };
    _refuse(
        'missing_tenant_scope',
        "$label has a field $name and does not declare its tenant, and the"
          . " query on $limit->{domain}, around this one or elsewhere in the"
          . ' statement, is limited '
          . (
            $role eq 'site'
            ? "on its writes.scope.tenant field of that name. Leave $name out"
              . (
                $source
                ? ', or declare it as writes.scope.tenant of the domain,'
                  . ' beside its tenant_field, and limit the domain on it with with_required_predicate'
                  . _replaced($source)
                : ''
              )
            : 'to a tenant on the field of that name. '
              . (
                $source
                ? 'Declare its tenant_field, and limit the domain on that with'
                  . ' with_required_predicate'
                  . _replaced($source)
                : 'Declare the tenant_field of the relation'
              )
              . ". If $name is something else, declare the field that is the"
              . " tenant, or leave $name out if every tenant may read all rows"
          ),
        $limit->{domain},
        $name,
        @association
    );
}

# What to add to the advice to call with_required_predicate on a domain that has
# a predicate, which that would drop.
sub _replaced {
    my ($domain) = @_;
    return
      defined( $domain->required_predicate )
      ? ', which replaces its present predicate: pass all(that one, the new one)'
      : '';
}

sub _partner {
    my ( $limit, $table, $name, $role ) = @_;
    for my $column ( @{ $limit->{columns} } ) {
        next unless $column->[0] eq $name;
        return $name
          unless $limit->{paired} && $table->{paired} && $role ne $column->[1];
        _refuse(
            'missing_tenant_scope',
            "the domain $limit->{domain} and the query it is compared with both"
              . " have the tenant column $name, one as its tenant_field and the"
              . ' other as its writes.scope.tenant field: declare it the same way'
              . ' in both',
            $limit->{domain},
            $name
        );
    }
    return if $table->{own} && $limit->{paired};
    my ($partner) = grep { $_->[1] eq $role } @{ $limit->{columns} };
    return
      if !$partner || grep { $_ eq $partner->[0] } @{ $table->{names} };
    return $partner->[0];
}

sub _table {
    my ( $domain, %more ) = @_;
    my @columns = _columns($domain);
    return {
        columns => \@columns,
        paired  => _paired( $domain, \@columns ),
        names   => [ ( map { $_->[0] } @columns ), _family_names($domain) ],
        fields  => $domain->fields,
        table   => $domain->table,
        keys    => $domain->primary_keys,
        %more
    };
}

# Whether a relation of a two-column domain may be read on the strength of the
# pair that joins it, when a limit has no entry for it. The rows before it are
# limited to the tenant, so it may where the limit names no site, as on the
# domain's own reads. A limit on sites alone says nothing of a tenant relation.
sub _by_pair {
    my ( $limit, $table ) = @_;
    my $column = $table->{columns}[0];
    return $table->{paired}
      && ( $column->[1] eq 'site'
        || !defined _partner( $limit, $table, @$column ) );
}

# Both tenant columns of the two-column domain that a relation belongs to.
sub _family_names {
    my ($domain) = @_;
    my $family = $domain && $domain->{_tenant_family} or return;
    return @{$family}{qw(tenant site)};
}

# The table an association of $root reaches, tenanted on $field. $own when it is
# held to the root's own limits: a two-column domain pairs its relations by name.
sub _related {
    my ( $root, $field, %more ) = @_;
    my $family = $root ? $root->{_tenant_family} : undef;
    return {
        columns => [
            [
                "$field",
                $family && "$field" eq $family->{site} ? 'site' : 'tenant'
            ]
        ],
        paired => $family ? 1 : 0,
        names  => [ "$field", _family_names($root) ],
        %more
    };
}

# A member reads its own relation, so the root's request scope does not reach it
# through any join. A declared member, and the target of a retarget, are given
# the conditions that limit $root, on their own tenant columns.
#
# An inline source (a CTE, lateral, subquery join, set operand or quantified
# subquery; inline => 1) is never given the tenant: it must already be limited on
# every tenant column that $root limits and it has too, to the same tenants or
# fewer. One that does not declare its tenant is refused where it has a field of
# that name (see _untold), unless the host limited it on that all the same.
#
# Either is refused when nothing of the limit applies to it, except: one confined
# to the same attached tenant prefix (schema-per-tenant; prefix => 1); the
# target of a retarget, which keeps only the targets of rows that were limited,
# where a two-column domain pairs the two by name (target => 1) and either $root
# is that domain or _by_pair holds; and, with early => 1 while the query is being
# built, whatever the compiler will refuse.
sub bind_source {
    my ( $class, $root, $source, %options ) = @_;
    my $table = _table( $source, %options{qw(own)} );
    return $source unless @{ $table->{columns} } || $options{inline};
    my $label  = $options{label} // 'query source';
    my $prefix = $options{prefix} ? $root->{_read_prefix} : undef;
    $prefix = defined( $source->{_read_prefix} )
      && "$source->{_read_prefix}" eq "$prefix"
      if defined $prefix;
    my @limits = $class->of( $root, @options{qw(tenant bound)} );
    @limits = ( _limit( $root, [ _columns($root) ] ) )
      if !@limits && defined($prefix) && !$prefix;
    my @conditions;

    for my $limit (@limits) {
        my @held = _held( $limit, $table );
        if ( $options{inline} && !$prefix ) {
            my $name = _untold( $limit, $table, @held );
            _refuse_untold( $limit, $name,
                "$label: the domain " . $source->name, $source )
              if defined($name) && !_within( $limit, $source, $name );
        }
        next unless @{ $table->{columns} };
        if ( !@held ) {
            next if $prefix || $options{early};
            next
              if $options{target}
              && $table->{paired}
              && ( $options{own}
                || _by_pair( $limit, $table ) );
            $class->refuse_unpaired( $limit, $table->{columns}[0][0],
                $options{target}
                ? "$label reads a tenant-scoped relation"
                : "$label reads the tenant-scoped domain " . $source->name );
        }
        if ( $options{inline} ) {
            _judge( $limit, $source, $label, @$_ ) for @held;
            next;
        }
        for my $pair (@held) {
            my ( $column, $limited ) = @$pair;
            my $entry = $limit->{entries}{$limited};
            _refuse_undecidable( $limit, $limited, $label ) if $entry->{mixed};
            push @conditions,
              map { _on( $_, $column ) } @{ $entry->{conditions} };
        }
    }
    return $source if !@conditions;

    # Conditions the source already requires (an earlier expansion) are not
    # repeated.
    require Selecto::SQL;
    my $existing = $source->required_predicate;
    my %present  = map { ( Selecto::SQL::_value_key($_) => 1 ) }
      _conjuncts( $existing // () );
    @conditions =
      grep { !$present{ Selecto::SQL::_value_key($_) }++ } @conditions;
    return $source unless @conditions;
    unshift @conditions, $existing if defined $existing;
    return $source->with_required_predicate(
          @conditions == 1
        ? $conditions[0]
        : Selecto::Expression->all(@conditions)
    );
}

# An inline source is limited on its $column to tenants that the query around it
# is limited to on $limited.
sub _judge {
    my ( $limit, $source, $label, $column, $limited ) = @_;
    my $name = $source->name;
    my $type = __PACKAGE__->field_type( $source, $column );
    my ($own) =
      grep { $_ } map { $_->{entries}{$column} } __PACKAGE__->of($source);
    _refuse(
        'missing_tenant_scope',
        "$label: the query on the domain $name is not limited on its tenant"
          . " field $column, and a query around it or elsewhere in the statement"
          . " is limited to a tenant. Limit it on $column: "
          . (
            defined( $source->tenant_field )
              && $column eq $source->tenant_field
            ? 'take it from an engine with that tenant, or pass'
            : 'pass'
          )
          . " the domain with_required_predicate on $column"
          . _replaced($source),
        $name, $column
    ) unless $own;
    my $sets = $limit->{entries}{$limited}{sets}
      // _refuse_undecidable( $limit, $limited, $label );
    _refuse(
        'missing_tenant_scope',
        "$label: the tenants that the query on the domain $name reads cannot be"
          . " told from its conditions on $column: limit $column with eq or in",
        $name,
        $column
    ) unless $own->{sets};
    my $outer_type = $limit->{types}{$limited} // $type;
    $type = $outer_type = undef
      if _category($type) ne _category($outer_type);
    my $admitted = _common( $sets, $type );
    return
      unless grep { !$admitted->{$_} }
      keys %{ _common( $own->{sets}, $type ) };
    _refuse(
        'mixed_tenant_scopes',
        $column eq $limited || $limited eq $NAMELESS
        ? "$label: the query on the domain $name reads another tenant on its"
          . " tenant field $column than a query around it or elsewhere in the"
          . ' statement, or more than that tenant'
        : "$label: the query on the domain $name is limited on $column, and the"
          . " query on $limit->{domain} around it or elsewhere in the statement on"
          . " $limited, but not to the same tenants",
        $name,
        $column
    );
}

# Whether a source is limited on a column that it does not declare a tenant, to
# tenants of the limit on the column of that name.
sub _within {
    my ( $limit, $source, $name ) = @_;
    my $type = __PACKAGE__->field_type( $source, $name );
    my $sets = $limit->{entries}{$name}{sets} // return 0;
    my $entry =
      _entry( $name, $type, _conjuncts( $source->required_predicate // () ) );
    return 0 unless $entry && $entry->{sets};
    my $admitted = _common( $sets, $type );
    return !grep { !$admitted->{$_} }
      keys %{ _common( $entry->{sets}, $type ) };
}

# The tenants that the eq and in conditions of a predicate on a column have in
# common, as they are spelled there, or undef without such a condition.
sub ids_on {
    my ( $class, $domain, $predicate, $column ) = @_;
    my @sets = grep { defined }
      map { _ids( $_, $column ) } _conjuncts( $predicate // () );
    return undef unless @sets;
    my $type   = $class->field_type( $domain, $column );
    my $common = _common( \@sets, $type );
    my %seen;
    return [
        grep {
            my $key = $class->tenant_key( $_, $type );
            $common->{$key} && !$seen{$key}++
        } @{ $sets[0] }
    ];
}

# The ids that every list has, by their key as values of $type.
# The values of $set that $other has too, compared as a column of $type does.
sub common {
    my ( $class, $set, $other, $type ) = @_;
    my $common = _common( [ $set, $other ], $type );
    return [ grep { $common->{ $class->tenant_key( $_, $type ) } } @$set ];
}

sub _common {
    my ( $sets,  $type ) = @_;
    my ( $first, @more ) = map {
        my $ids = $_;
        +{ map { ( __PACKAGE__->tenant_key( $_, $type ) => 1 ) } @$ids }
    } @$sets;
    for my $other (@more) {
        delete @$first{ grep { !$other->{$_} } keys %$first };
    }
    return $first;
}

# The two queries of a declared recursive source put their rows in one result, so
# a tenant that only one of them names, or another in each, limits nothing. Where
# the domain itself is limited, both are.
sub assert_both_arms {
    my ( $class, $domain, $label, @queries ) = @_;
    my @limits = $class->of($domain);
    for my $name ( map { $_->[0] } _columns($domain) ) {
        next if grep { $_->{entries}{$name} } @limits;
        my $type = $class->field_type( $domain, $name );
        my %said = map {
            my $entry =
              _entry( $name, $type, _conjuncts( $_->predicate // () ) );
            my $told =
              !$entry          ? 'nothing'
              : $entry->{sets} ? join( "\0",
                'ids', sort keys %{ _common( $entry->{sets}, $type ) } )
              : join(
                "\0",
                'conditions',
                map {
                    Selecto::QueryEnforcement::predicate_fingerprint_value($_)
                } @{ $entry->{conditions} }
              );
            ( $told => 1 );
        } @queries;
        _refuse(
            'missing_tenant_scope',
            "$label limits its base and its step to different tenants, or only"
              . " one of them to a tenant: write the same condition on $name in"
              . ' both, or in neither and give the engine the tenant',
            $domain->name,
            $name
        ) if keys(%said) > 1;
    }
    return;
}

# The limits on a relation that $root reaches, tenanted on $field, as
# [column, condition]. The relation is joined on its tenant from $paired, the
# tenant column of the relation before it, if that has one. @$around are the
# domains of the queries around this one. With preserved => 1 the join keeps rows
# that its pairs reject, so a pair limits nothing.
sub on_relation {
    my ( $class, $root, $around, $association, %options ) = @_;
    my $field  = $association->target_tenant_field;
    my $paired = $association->source_tenant_field;
    my @engine = @options{qw(tenant bound)};
    my $label  = 'relation ' . $association->name . ' is tenant-scoped';
    my $free   = !defined($paired) || $options{preserved};
    my @around = grep { $_->{named} }
      map { $class->of( $_, @engine ) } @$around;
    return () unless $free || @around;

    my ( @conditions, %seen, $refused, $source );
    my $add = sub {
        my ( $limit,  $pair )    = @_;
        my ( $column, $limited ) = @$pair;
        my $entry = $limit->{entries}{$limited};
        _refuse_undecidable( $limit, $limited, $label )
          unless $entry->{sets} || $_[2] && !$entry->{mixed};
        require Selecto::SQL;
        for my $condition ( @{ $entry->{conditions} } ) {
            my $moved = _on( $condition, $column );
            push @conditions, [ $column, $moved ]
              unless $seen{ Selecto::SQL::_value_key($moved) }++;
        }
    };

    if ($free) {
        my $table = _related( $root, $field, own => 1 );
        for my $limit ( $root ? $class->of( $root, @engine ) : () ) {
            next
              if !$limit->{named}
              && !defined( $root->tenant_field )
              && !$limit->{undeclared};
            my ($held) = _held( $limit, $table );
            if ($held) {
                $source //= $held->[1] unless $held->[1] eq $NAMELESS;
                $add->( $limit, $held, $options{preserved} );
            }
            elsif ( !defined( $root->{_read_prefix} ) || !$limit->{undeclared} )
            {
                $refused //= $limit;
            }
        }
    }
    $source = $paired if defined $paired;
    my $table = _related( $root, $field );
    for my $limit (@around) {
        if ( $limit->{undeclared} ) {
            $class->refuse_unpaired( $limit, $field, $label ) if $free;
            next;
        }
        my $carried;
        if ( defined $source ) {
            my ( $from, $to ) = map {
                my $joined = _related( $root, $_ );
                _partner( $limit, $joined, @{ $joined->{columns}[0] } );
            } $source, $field;
            _refuse(
                'missing_tenant_scope',
"$label on $field, but is reached from the tenant column $source,"
                  . " and the query on $limit->{domain} around it limits these"
                  . ' apart: join the relation in a query of its own that is'
                  . " limited on $field",
                $limit->{domain},
                $field,
                $association
            ) if ( $from // '-' ) ne ( $to // '-' );

            # The pair carries the limit on that column, if the query around has
            # such a column at all.
            $carried = !$free
              && ( !defined($to)
                || $limit->{entries}{$to}
                || _by_pair( $limit, $table ) );
        }
        my @held = _held( $limit, $table );
        $class->refuse_unpaired( $limit, $field, $label )
          unless @held || $carried;
        $add->( $limit, $_ )
          for grep { !( $carried && $_->[0] eq "$field" ) } @held;
    }
    $class->refuse_unpaired( $refused, $field, $label )
      if $refused && ( !@conditions || !$refused->{undeclared} );
    return @conditions;
}

# A relation that is joined without a pair on its tenant, against the limits of
# @$limited, domains elsewhere in the statement. Its own @$conditions (see
# on_relation) must keep it to those tenants. It is given none of them.
sub assert_admitted {
    my ( $class, $root, $association, $conditions, $limited, @engine ) = @_;
    my $field = $association->target_tenant_field;
    my $label = 'relation ' . $association->name . ' is tenant-scoped';
    my $table = _related( $root, $field );
    my @own   = grep { defined }
      map { _ids( $_->[1], $field ) } grep { $_->[0] eq "$field" } @$conditions;
    for my $limit ( map { $class->of( $_, @engine ) } @$limited ) {
        next unless $limit->{named};
        my ($held) = _held( $limit, $table );
        $class->refuse_unpaired( $limit, $field, $label ) unless $held;
        my $limited_on = $held->[1];
        my $sets       = $limit->{entries}{$limited_on}{sets}
          // _refuse_undecidable( $limit, $limited_on, $label );
        my $type     = $limit->{types}{$limited_on};
        my $admitted = _common( $sets, $type );
        next
          if @own && !grep { !$admitted->{$_} }
          keys %{ _common( \@own, $type ) };
        _refuse(
            'missing_tenant_scope',
            "$label on $field, and is not limited to the tenants that another"
              . " part of the statement, on $limit->{domain}, is limited to on"
              . " $limited_on: limit the query that reads it with its engine's"
              . ' tenant or with_required_predicate',
            $limit->{domain},
            $field,
            $association
        );
    }
    return;
}

# A relation that declares no tenant, in a query that the host nested in others
# or combined with them. A field with the name of a tenant column that one of
# those is limited on may be its tenant, and is never taken for it or passed over.
# @$beside are the other operands of a set operation. Where $root is limited on
# a column of that name itself, the relation is one that its own domain declares.
sub assert_declared {
    my ( $class, $root, $association, $around, $beside, %engine ) = @_;
    my $key   = $association->target_primary_key;
    my $table = {
        columns => [],
        fields  => $association->fields,
        table   => $association->table,
        keys    => [ ref($key) eq 'ARRAY' ? @$key : $key // () ]
    };
    my @own = @$beside && $root ? $class->of( $root, %engine ) : ();
    for my $source ( ( map { [$_] } @$around ), map { [ $_, 1 ] } @$beside ) {
        my ( $domain, $operand ) = @$source;
        for my $limit ( $class->of( $domain, %engine ) ) {
            my $name = _untold( $limit, $table ) // next;
            next if $operand && grep { $_->{entries}{$name} } @own;
            _refuse_untold( $limit, $name, 'relation ' . $association->name,
                undef, $association );
        }
    }
    return;
}

# Refuses a tenant-scoped relation or source that nothing of a limit applies to.
sub refuse_unpaired {
    my ( $class, $limit, $field, $label ) = @_;
    _refuse(
        'missing_tenant_scope',
        $label
          . (
            $limit->{undeclared}
            ? ", but the domain $limit->{domain} is limited and declares no"
              . ' tenant_field to limit it by: declare the tenant_field of that'
              . ' domain, or give its engine the tenant with'
              . ' scope => {tenant => ...}'
            : " on $field, but the query on $limit->{domain} has no limit that"
              . ' applies to it: limit '
              . join( ' and ', map { $_->[0] } @{ $limit->{columns} } )
              . " of $limit->{domain} with its engine's tenant or"
              . ' with_required_predicate, which replaces a predicate that the'
              . ' domain has (pass all of both), or leave this relation out'
          ),
        $limit->{domain},
        $field
    );
}

sub _refuse_undecidable {
    my ( $limit, $column, $label ) = @_;
    _refuse(
        'missing_tenant_scope',
        "$label, and the tenants that $limit->{domain} is limited to cannot be"
          . " told from its conditions on $column: limit $column with eq or in,"
          . ' apart from other conditions',
        $limit->{domain},
        $column
    );
}

sub _refuse {
    my ( $code, $message, $domain, $field, $association ) = @_;
    Selecto::Error->throw(
        $code, $message,
        {
            domain       => $domain,
            tenant_field => "$field",
            ( $association ? ( association => $association->name ) : () )
        }
    );
}

# A condition on one column, on another column.
sub _on {
    my ( $condition, $name ) = @_;
    my $kind = $condition->kind;
    return $name eq $condition->arguments->[0]
      ? $condition
      : Selecto::Expression->field($name)
      if $kind eq 'field';
    return $condition if $kind eq 'literal';
    return Selecto::Expression->new(
        $kind,
        map {
                blessed($_)
              ? _on( $_, $name )
              : ref($_) eq 'ARRAY'
              ? [ map { blessed($_) ? _on( $_, $name ) : $_ } @$_ ]
              : $_
        } @{ $condition->arguments }
    );
}

sub _category {
    my ($type) = @_;
    return '' unless defined $type;
    return 'uuid' if !ref($type) && lc($type) eq 'uuid';
    return Selecto::ValueExpression->category($type) // '';
}

sub field_type {
    my ( $class, $domain, $field ) = @_;
    my $resolved = eval { $domain->resolve("$field") };
    return $resolved ? $resolved->{type} : undef;
}

# A tenant value as its column's declared type compares it: 7 and "07" are one
# integer, 7 and "7.0" one decimal, and the letter case of a UUID does not
# count. Other types compare as text.
sub tenant_key {
    my ( $class, $value, $type ) = @_;
    my $category = Selecto::ValueExpression->category($type);
    if ( $category eq 'integer' || $category eq 'decimal' ) {
        my ( $sign, $whole, $fraction ) =
          "$value" =~ /\A\s*([+-]?)0*([0-9]+)(?:\.([0-9]*?)0*)?\s*\z/;
        if ( defined($whole)
            && ( $category eq 'decimal' || "$value" !~ /\./ ) )
        {
            my $number =
              length( $fraction // '' ) ? "$whole.$fraction" : $whole;
            return $sign eq '-' && $number ne '0' ? "-$number" : $number;
        }
    }
    if ( defined($type) && !ref($type) && lc($type) eq 'uuid' ) {
        my $hex = lc("$value");
        $hex =~ s/[{}-]//g;
        return join( '-', unpack( 'A8 A4 A4 A4 A12', $hex ) )
          if $hex =~ /\A[0-9a-f]{32}\z/;
    }
    return "$value";
}

# Whether two values name one tenant in a domain's field.
sub same_tenant {
    my ( $class, $domain, $field, $left, $right ) = @_;
    return 1 if "$left" eq "$right";
    my $type = $class->field_type( $domain, $field );
    return $class->tenant_key( $left, $type ) eq
      $class->tenant_key( $right, $type ) ? 1 : 0;
}

# A join table with a tenant, as the relation that it is.
package Selecto::TenantLimits::Bridge;

sub name                { return $_[0]{name} }
sub fields              { return $_[0]{fields} }
sub source_tenant_field { return $_[0]{source_tenant_field} }
sub target_tenant_field { return $_[0]{target_tenant_field} }

1;

__END__

=head1 NAME

Selecto::TenantLimits - the tenants a query is limited to

=head1 DESCRIPTION

Reduces the conditions on a domain's tenant columns to one entry for each
column, and checks or limits by them whatever is nested in a query or reached
from it. L<Selecto::Query/SET OPERATIONS> and F<docs/query-features.md> describe
the rules from the caller's side.

This module is an internal part of the L<Selecto> distribution. Its interface
may change without notice; applications should use the public entry points
listed in L<Selecto>.

=head1 SEE ALSO

L<Selecto>, L<Selecto::Engine>, L<Selecto::Domain>

=head1 AUTHOR

Chris Rohlfs <seeken@gmail.com>

=head1 COPYRIGHT AND LICENSE

This software is Copyright (c) 2026 by Chris Rohlfs.

This is free software, licensed under:

  The Artistic License 2.0 (GPL Compatible)

=cut
