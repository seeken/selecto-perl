package Selecto::Write::Limits;

use 5.034;
use strict;
use warnings;
use JSON::PP              ();
use Selecto::Error        ();
use Selecto::Write::Scope ();

# The limits of a write that a domain states in more than one place, or in a place
# that a write did not read. A limit that cannot be told refuses the write.

my $JSON = JSON::PP->new->canonical->allow_nonref;

# The tenant scope that a write of a domain is held to. writes.scopes is another
# spelling of writes.scope. A domain that has both and does not say the same in them
# loads, and its writes are refused.
sub tenant_scope {
    my ( $class, $writes, %args ) = @_;
    return undef unless ref($writes) eq 'HASH';
    $class->refuse_two_scopes($writes);
    return Selecto::Write::Scope->parse_tenant(
        defined( $writes->{scope} ) ? $writes : { scope => $writes->{scopes} },
        %args );
}

sub refuse_two_scopes {
    my ( $class, $writes ) = @_;
    return unless ref($writes) eq 'HASH';
    my @given = grep { defined } @{$writes}{qw(scope scopes)};
    return if @given < 2 || _plain( $given[0] ) eq _plain( $given[1] );
    return Selecto::Error->throw(
        'conflicting_write_scope',
        'writes.scope and writes.scopes declare different limits',
        { path => [qw(writes scopes)] }
    );
}

# One text for equal declarations: true is 1 in a domain written in Perl.
sub _plain {
    my ($value) = @_;
    my $copy;
    $copy = sub {
        my ($given) = @_;
        return $given ? '1' : '0' if JSON::PP::is_bool($given);
        return { map { ( $_ => $copy->( $given->{$_} ) ) } keys %$given }
          if ref($given) eq 'HASH';
        return [ map { $copy->($_) } @$given ] if ref($given) eq 'ARRAY';
        return defined($given) ? "$given" : undef;
    };
    my $text = $JSON->encode( $copy->($value) );
    undef $copy;
    return $text;
}

# Whether the field lists of writes.operations let $operation assign $field. An
# upsert needs a field in its own list and in that of insert. A list that is not a
# list of names names nothing.
sub lists_field {
    my ( $class, $operations, $operation, $field ) = @_;
    return 1 unless ref($operations) eq 'HASH';
    for my $name ( $operation eq 'upsert' ? qw(insert upsert) : $operation ) {
        my $spec = $operations->{$name};
        next unless ref($spec) eq 'HASH' && defined $spec->{fields};
        return 0
          unless ref( $spec->{fields} ) eq 'ARRAY'
          && grep { defined && !ref && $_ eq $field } @{ $spec->{fields} };
    }
    return 1;
}

# Whether the column itself lets $operation assign it: "write" on the column may
# take away what writes.fields grants, and grants nothing.
sub column_allows {
    my ( $class, $columns, $operation, $field ) = @_;
    my $column = ref($columns) eq 'HASH' ? $columns->{$field} : undef;
    return 1 unless ref($column) eq 'HASH' && defined $column->{write};
    my $write = $column->{write};
    return _true($write) unless ref($write) eq 'HASH';
    my $flag = $write->{ $operation eq 'update' ? 'updatable' : 'insertable' };
    return !defined($flag) || _true($flag);
}

sub field_allowed {
    my ( $class, $writes, $columns, $operation, $field ) = @_;
    return $class->lists_field( $writes->{operations}, $operation, $field )
      && $class->column_allows( $columns, $operation, $field );
}

# The schema calls the row bound of an operation expected_cardinality. An operation
# that has "cardinality" states a limit that is not known.
sub refuse_other_cardinality {
    my ( $class, $writes, $operation ) = @_;
    my $spec = ref( $writes->{operations} ) eq 'HASH' ? $writes->{operations}{$operation} : undef;
    return unless ref($spec) eq 'HASH' && exists $spec->{cardinality};
    return Selecto::Error->throw(
        'invalid_domain',
        'a write operation takes expected_cardinality, not cardinality',
        {
            code => 'invalid_expected_cardinality',
            path => [ qw(writes operations), $operation, 'cardinality' ]
        }
    );
}

# "where" would limit the rows that a reference may name. The guard of a write
# compares the key and the tenant only, so a value for such a reference is refused.
sub refuse_conditional_reference {
    my ( $class, $field, $spec, %details ) = @_;
    return
      unless grep { ref($_) eq 'HASH' && defined $_->{where} } $spec,
      ref($spec) eq 'HASH' ? $spec->{references} : undef;
    return Selecto::Error->throw(
        'invalid_domain',
        'the where of a foreign key cannot be checked in a write',
        {
            %details,
            code  => 'foreign_key_condition_unsupported',
            field => $field,
            path  => [ qw(writes constraints foreign_keys), $field, 'where' ]
        }
    );
}

# Whether a write may use a relationship at all: it says so, or $modes names a way. One
# that is switched off writes nothing, whatever else it says.
sub writes_rows {
    my ( $class, $spec, $flag, $modes ) = @_;
    $flag //= \&_true;
    my $writable = $flag->( $spec->{writable} );
    return $flag->( $spec->{enabled} ) ? 1 : 0 if defined $spec->{enabled};
    return $writable || @{ $modes // [] } ? 1 : 0;
}

# What a relationship lets a nested write do with its rows, by name. Neither a false
# flag of its write map nor an allowed_ops list may leave an operation out. $flag
# reads one flag.
sub row_operations {
    my ( $class, $spec, $flag ) = @_;
    $flag //= \&_true;
    my $write  = ref( $spec->{write} ) eq 'HASH' ? $spec->{write} : {};
    my %flag   = map { defined( $write->{$_} ) ? ( $_ => $flag->( $write->{$_} ) ? 1 : 0 ) : () }
      qw(create update delete reorder link unlink);
    my $ops    = $spec->{allowed_ops};
    my %listed = map { ( $_ => 1 ) }
      grep { defined && !ref } ref($ops) eq 'ARRAY' ? @$ops : ();
    my %allowed;
    for my $pair ( [qw(create insert)], [qw(update update)], [qw(delete delete)] ) {
        my ( $name, $listed ) = @$pair;
        next if exists( $flag{$name} ) && !$flag{$name};
        $allowed{$name} = 1 if defined($ops) ? $listed{$listed} : $flag{$name};
    }
    $allowed{upsert} = 1
      if $listed{upsert} && !grep { exists( $flag{$_} ) && !$flag{$_} } qw(create update);
    for my $name (qw(reorder link unlink)) { $allowed{$name} = 1 if $flag{$name} }
    return \%allowed;
}

# The bounds of a nested write by its rows. max_rows counts all rows of a parent, so
# it can be told only where the write names them all ($all).
sub check_row_bounds {
    my ( $class, $spec, $entries, $all, $fail ) = @_;
    my $write = ref( $spec->{write} ) eq 'HASH' ? $spec->{write} : {};
    for my $bound ( [ max_mutations => $write->{max_mutations} ],
        [ max_rows => $spec->{max_rows} ] )
    {
        my ( $name, $maximum ) = @$bound;
        next unless defined $maximum;
        $fail->("nested relationship $name is invalid")
          if ref($maximum) || $maximum !~ /\A[1-9][0-9]*\z/;
        if ( $name eq 'max_rows' && !$all ) {
            $fail->('nested mutation cannot be checked against max_rows')
              if grep { $_->{operation} !~ /\A(?:update|delete|unlink)\z/ } @$entries;
            next;
        }
        $fail->( $name eq 'max_rows'
            ? 'nested mutation exceeds the declared max_rows'
            : 'nested mutation exceeds its declared bound',
            { maximum => $maximum, actual => scalar @$entries } )
          if @$entries > $maximum;
    }
    return;
}

sub _true {
    my ($value) = @_;
    return 0 unless defined $value;
    return $value ? 1 : 0 if JSON::PP::is_bool($value);
    return !ref($value) && "$value" =~ /\A(?:1|true)\z/ ? 1 : 0;
}

1;
