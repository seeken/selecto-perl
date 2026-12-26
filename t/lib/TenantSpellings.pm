package TenantSpellings;
use 5.034;
use strict;
use warnings;
use JSON::PP ();

# The cases of a fixture with other names for tenants 7 and 8: acme and ACME, acme with
# and without a blank, and uuids. The column takes the first two for one, where it can.
# untyped has the names of text, in a column whose type the domain does not know.

my %NAMES = (
    text  => { 7 => 'acme', 8 => 'ACME' },
    blank => { 7 => 'acme', 8 => 'acme ' },
    uuid  => { 7 => '0a7e0000-0000-4000-8000-00000000000a', 8 => '0a7e0000-0000-4000-8000-00000000000b' },
);
$NAMES{untyped} = $NAMES{text};
my $PADDED = 'VARCHAR(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci';
my %TYPES  = (
    text => {
        sqlite     => 'VARCHAR(20) COLLATE NOCASE',
        duckdb     => 'VARCHAR COLLATE NOCASE',
        postgresql => 'CITEXT',
        mysql      => 'VARCHAR(20)',
        mariadb    => 'VARCHAR(20)',
    },
    blank => {
        sqlite     => 'VARCHAR(20) COLLATE RTRIM',
        duckdb     => 'VARCHAR',
        postgresql => 'VARCHAR(20)',
        mysql      => $PADDED,
        mariadb    => $PADDED,
    },
    uuid => {
        sqlite     => 'CHAR(36)',
        duckdb     => 'UUID',
        postgresql => 'UUID',
        mysql      => 'CHAR(36)',
        mariadb    => 'UUID',
    },
);
$TYPES{untyped} = $TYPES{text};
my %BYTES = (
    sqlite     => 'CAST(%s AS BLOB)',
    duckdb     => 'encode(CAST(%s AS VARCHAR))',
    postgresql => q{convert_to(%s::text, 'UTF8')},
    mysql      => 'CAST(%s AS BINARY)',
    mariadb    => 'CAST(%s AS BINARY)',
);

sub names { return split / /, $ENV{TENANT_SPELLINGS} // 'integer text blank uuid untyped'; }

sub column_type {
    my ( $class, $kind, $type ) = @_;
    return 'VARCHAR(20)' if $type eq 'string';
    return $type =~ /\Atenant_(.+)/ ? $TYPES{$1}{$kind} : 'INTEGER';
}

# Whether the tenant column has one spelling for a uuid.
sub native_uuid { return $TYPES{uuid}{ $_[1] } eq 'UUID'; }

sub cases {
    my ( $class, $file, $spelling ) = @_;
    open my $fh, '<:raw', "t/fixtures/$file.json" or die $!;
    local $/;
    my $all = JSON::PP->new->utf8->decode(<$fh>);
    return $spelling eq 'integer' ? $all : _spelled( $all, $spelling, 0 );
}

sub _spelled {
    my ( $value, $spelling, $tenant ) = @_;
    return [ map { _spelled( $_, $spelling, $tenant ) } @$value ] if ref($value) eq 'ARRAY';
    if ( ref($value) eq 'HASH' ) {
        return {
            map {
                my $item = $value->{$_};
                ( $_ => $tenant && $_ eq 'type' && !ref($item) && $item eq 'integer'
                    ? ( { uuid => 'uuid', untyped => 'tenant_code' }->{$spelling} // 'string' )
                    : _spelled( $item, $spelling, $_ eq 'tenant_id' || $_ eq 'engine' ) )
            } keys %$value
        };
    }
    return $value if !$tenant || !defined($value) || ref($value);
    return "tenant_$spelling" if $value eq 'integer';
    return $NAMES{$spelling}{$value} // $value;
}

sub literal {
    my ( $class, $value ) = @_;
    return !defined($value) ? 'NULL' : $value =~ /\A-?[0-9]+\z/ ? $value : "'$value'";
}

# Counts the rows that refer to another tenant's, whose names are compared by their bytes.
sub leaks {
    my ( $class, $dbh, $kind, @queries ) = @_;
    my $rows = 0;
    for my $sql (@queries) {
        $sql =~ s/(\w+\.(?:tenant|site)_id) <> (\w+\.(?:tenant|site)_id)/sprintf( "$BYTES{$kind} <> $BYTES{$kind}", $1, $2 )/ge;
        $rows += $dbh->selectall_arrayref($sql)->[0][0];
    }
    return $rows;
}

# The code that a case has to end with in this runtime.
sub wanted {
    my ( $class, $case, $kind, $spelling ) = @_;
    my $codes = $case->{codes} // {};
    return $codes->{"perl/$kind/$spelling"} // $codes->{"perl/$kind"} // $codes->{perl} // $case->{code} // 'stored';
}

1;
