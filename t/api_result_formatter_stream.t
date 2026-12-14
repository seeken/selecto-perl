use 5.034;
use strict;
use warnings;
use utf8;

use Digest::SHA qw(sha256_hex);
use File::Temp  ();
use JSON::PP    ();
use Test::More;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Selecto::API::ResultFormatter ();
use Selecto::Limits               ();
use Selecto::OperationBudget      ();
use Selecto::XS                   ();

# The streaming CSV/TSV writer (stream_delimited, delimited_writer) must write
# encode_result's bytes exactly, under the same response budgets, in both the
# XS and the pure-Perl (SELECTO_PERL_NO_XS=1) modes. The file runs once in the
# current mode and, when XS is loaded, again in a pure-Perl child whose body
# digests must equal this process's.

my $MODE = Selecto::XS->available ? 'xs' : 'pure';
my $big  = Selecto::Limits->new(
    max_response_nodes => 10_000_000,
    max_response_bytes => 268_435_456,
);

# Independently authored synthetic cells covering every byte rule: RFC 4180
# quoting, canonical sorted-key JSON, formula leads after ASCII and Unicode
# White_Space (NBSP, NEL, U+1680, U+2000..U+200A, U+2028/9, U+202F, U+205F,
# U+3000), exact decimal text, 64-bit integers, booleans and Latin-1 strings.
my $latin1 = "caf\xe9 cr\xe8me";
utf8::downgrade($latin1);
my @cells = (
    [ 1, 'plain', '12.50', undef, '', 0 ],
    [ 2, 'a,b', '0.0001', { z => 1, a => [ JSON::PP::true, JSON::PP::false ] }, '=SUM(A1:A2)', -3 ],
    [ 3, "say \"hi\"", '-0.00', [ 1, 'two', { y => 'é', b => undef } ], '+1', 9_223_372_036_854_775_807 ],
    [ 4, "line\nbreak", '123456789012345678901234567890.123456789', { 'ключ' => 'значение', 'a' => '"q"' }, '-x', -9_223_372_036_854_775_807 ],
    [ 5, "cr\rret", '1e400', [], '@cmd', 18_446_744_073_709_551_615 ],
    [ 6, "tab\there", '3.14159265358979323846264338327950288', {}, "\tlead", JSON::PP::true ],
    [ 7, "東京 Renée", '100', { n => { m => { k => [ 'deep', 1 ] } } }, "\rlead", JSON::PP::false ],
    [ 8, $latin1, '7', undef, "\nlead", '0012' ],
    [ 9, ' spaced ', '8', undef, ' =1', '-0' ],
    [ 10, "\x{a0}nbsp", '9', undef, "\x{a0}=1", '+' ],
    [ 11, "\x{85}nel", '10', undef, "\x{85}+1", '=' ],
    [ 12, "\x{3000}ideo", '11', undef, "\x{3000}-1", '@' ],
    [ 13, 'u2028', '12', undef, "\x{2028}\x{2000}\x{200a}\@x", "\x{1680}=" ],
    [ 14, 'u202f', '13', undef, "\x{202f}\x{205f}=y", "\x{2029}+" ],
    [ 15, 'not ws', '14', undef, "\x{feff}=bom", "\x{200b}=zwsp" ],
    [ 16, 'float json', '15', { f => 1.5, g => [0.25] }, 'ok', 2.5 ],
    [ 17, "\x{1F600} emoji", '16', [ "\x{1F600}", { "\x{e9}" => 1, e => 2 } ], 'x', "a\"b,c" ],
    [ 18, "\x00nul\x1fctl", '17', { ctl => "\x01\x08\x0c" }, "\x0b=vt", "\x0c+ff" ],
);
my $core_bool = defined(&builtin::true) ? do { no warnings; builtin::true() } : 1;
push @cells, [ 19, 'core bool', '18', undef, 'b', $core_bool ];

my @columns = ( 'id', 'label', 'amount', 'meta', '=formula header', "naïve,col" );
my @rows    = map {
    my $template = $cells[ ( $_ - 1 ) % @cells ];
    [ $_, @{$template}[ 1 .. $#$template ] ];
} 1 .. 600;
my @hash_rows = map {
    my $row = $_;
    +{ map { $columns[$_] => $row->[$_] } 0 .. $#columns };
} @rows[ 0 .. 59 ];

# Rows the XS kernel encodes without handing any back (no floats inside
# nested JSON, no core booleans), to check its chunk sizing.
my @clean_rows = grep { !ref( $_->[3] ) || !( ref( $_->[3] ) eq 'HASH' && exists $_->[3]{f} ) } grep { $_->[2] ne '18' } @rows;

my %fixtures = (
    rich       => { columns => [@columns], rows => \@rows },
    clean      => { columns => [@columns], rows => \@clean_rows },
    hash_rows  => { columns => [@columns], rows => \@hash_rows },
    mixed_rows => { columns => [@columns], rows => [ @rows[ 0 .. 30 ], @hash_rows[ 0 .. 30 ], @rows[ 31 .. 40 ] ] },
    empty      => { columns => [@columns], rows => [] },
    no_columns => { columns => [], rows => [ [], [] ] },
    one_row    => { columns => ['v'], rows => [ ['=1'] ] },
    extra_keys => { columns => [@columns], rows => [ @rows[ 0 .. 9 ] ], page => { n => 1 }, ok => JSON::PP::true },
);

sub stream_chunks {
    my ( $format, $result, %options ) = @_;
    my @chunks;
    my $written = Selecto::API::ResultFormatter->stream_delimited(
        $format, $result,
        limits => $options{limits} // $big,
        sink   => sub { push @chunks, $_[0] },
        ( $options{chunk_bytes} ? ( chunk_bytes => $options{chunk_bytes} ) : () ),
    );
    return ( $written, @chunks );
}

sub error_code {
    my ($code) = @_;
    my $ok = eval { $code->(); 1 };
    return 'ok' if $ok;
    my $error = $@;
    return ref($error) && $error->can('code') ? $error->code : "$error";
}

my %digest;
for my $name ( sort keys %fixtures ) {
    my $result = $fixtures{$name};
    for my $format (qw(csv tsv)) {
        my $body = Selecto::API::ResultFormatter->encode_result( $format, $result, limits => $big );
        $digest{"$name/$format"} = sha256_hex($body);

        for my $chunk_bytes ( undef, 1, 7, 64, 1024, 65_536 ) {
            my $label = "$MODE $name $format chunk_bytes=" . ( $chunk_bytes // 'default' );
            my ( $written, @chunks ) = stream_chunks( $format, $result, chunk_bytes => $chunk_bytes );
            is( join( '', @chunks ), $body, "$label: streamed bytes equal encode_result" );
            is( $written, length($body), "$label: returns the byte count" );

            # Every chunk holds whole CRLF-terminated lines; the first holds
            # the header and the first row only.
            my @lines = map { "$_\r\n" } split /\r\n/, $body, -1;
            pop @lines;
            my $header_and_first = join '', @lines[ 0 .. ( @{ $result->{rows} } ? 1 : 0 ) ];
            is( $chunks[0], $header_and_first, "$label: first write is the header and first row" );
            my $size = $chunk_bytes // 65_536;
            my $whole = 1;
            for my $i ( 1 .. $#chunks ) {
                $whole = 0 unless $chunks[$i] =~ /\r\n\z/;
            }
            ok( $whole, "$label: chunks end on line boundaries" ) if @chunks > 1;
            if ( $MODE eq 'xs' && $name eq 'clean' ) {
                my $sized = 1;
                for my $i ( 1 .. $#chunks - 1 ) {
                    # Quoted cells hold lone CR or LF; lines end in CRLF.
                    my $cut = rindex( $chunks[$i], "\r\n", length( $chunks[$i] ) - 3 );
                    my $without_last = $cut < 0 ? '' : substr( $chunks[$i], 0, $cut + 2 );
                    $sized = 0 if length( $chunks[$i] ) < $size;
                    $sized = 0 if $size > 1 && length($without_last) >= $size;
                }
                ok( $sized, "$label: XS chunks fill to about chunk_bytes" );
            }
        }

        # The incremental writer: header, then row by row or a batch.
        my $writer = Selecto::API::ResultFormatter->delimited_writer( $format, $result->{columns}, limits => $big );
        my $one_by_one = $writer->header . join( '', map { $writer->row($_) } @{ $result->{rows} } );
        if ( $name eq 'extra_keys' ) {
            my $plain = Selecto::API::ResultFormatter->encode_result( $format,
                { columns => $result->{columns}, rows => $result->{rows} }, limits => $big );
            is( $one_by_one, $plain, "$MODE $name $format: writer header and rows" );
        }
        else {
            is( $one_by_one, $body, "$MODE $name $format: writer header and rows" );
        }
        my $batch_writer = Selecto::API::ResultFormatter->delimited_writer( $format, $result->{columns}, limits => $big );
        is( $batch_writer->header . $batch_writer->rows( $result->{rows} ),
            $one_by_one, "$MODE $name $format: writer batch" );
        is( $batch_writer->bytes, length($one_by_one), "$MODE $name $format: writer counts its bytes" );
    }
}

# Scalar-reference and filehandle sinks.
{
    my $body = Selecto::API::ResultFormatter->encode_result( 'csv', $fixtures{rich}, limits => $big );
    my $buffer = '';
    Selecto::API::ResultFormatter->stream_delimited( 'csv', $fixtures{rich}, limits => $big, sink => \$buffer );
    is( $buffer, $body, "$MODE scalar-reference sink" );
    my $file = File::Temp->new;
    binmode $file;
    Selecto::API::ResultFormatter->stream_delimited( 'csv', $fixtures{rich}, limits => $big, sink => $file, chunk_bytes => 100 );
    close $file;
    open my $in, '<:raw', $file->filename or die $!;
    my $read = do { local $/; <$in> };
    is( $read, $body, "$MODE filehandle sink" );
}

# Response budgets refuse at exactly encode_result's thresholds.
{
    my $result = { columns => [@columns], rows => [ @rows[ 0 .. 79 ] ] };
    my $minimum = sub {
        my ( $name, $low, $high ) = @_;
        while ( $low < $high ) {
            my $mid = int( ( $low + $high ) / 2 );
            my $limits = Selecto::Limits->new( max_response_nodes => 10_000_000, max_response_bytes => 268_435_456, $name => $mid );
            if ( error_code( sub { Selecto::API::ResultFormatter->encode_result( 'csv', $result, limits => $limits ) } ) eq 'ok' ) {
                $high = $mid;
            }
            else { $low = $mid + 1 }
        }
        return $low;
    };
    for my $case ( [ max_response_nodes => 1, 100_000 ], [ max_response_bytes => 1, 10_000_000 ], [ max_response_depth => 1, 64 ] ) {
        my ( $name, $low, $high ) = @$case;
        my $threshold = $minimum->( $name, $low, $high );
        for my $value ( $threshold - 1, $threshold ) {
            next if $value < 1;
            my $limits = Selecto::Limits->new( max_response_nodes => 10_000_000, max_response_bytes => 268_435_456, $name => $value );
            my $buffered = error_code( sub { Selecto::API::ResultFormatter->encode_result( 'csv', $result, limits => $limits ) } );
            for my $chunk_bytes ( 1, 512, 65_536 ) {
                my $streamed = error_code( sub { stream_chunks( 'csv', $result, limits => $limits, chunk_bytes => $chunk_bytes ) } );
                is( $streamed, $buffered, "$MODE $name=$value chunk_bytes=$chunk_bytes: stream agrees with encode_result ($buffered)" );
            }
            my $writer_code = error_code( sub {
                my $writer = Selecto::API::ResultFormatter->delimited_writer( 'csv', $result->{columns}, limits => $limits );
                $writer->header . join '', map { $writer->row($_) } @{ $result->{rows} };
            } );
            is( $writer_code, $buffered, "$MODE $name=$value: writer agrees with encode_result" );
        }
    }
    is( error_code( sub { Selecto::API::ResultFormatter->encode_result( 'csv', $result, limits => Selecto::Limits->new ) } ), 'ok',
        'the small fixture fits the default limits' );
}

# Admitting a tree in slices charges what one walk of the whole tree charges.
{
    my $result = { columns => [@columns], rows => [ @rows[ 0 .. 49 ] ], page => { n => 1 } };
    my %options = ( label => 'tabular result', bytes_limit => 'max_response_bytes' );
    my $whole = Selecto::OperationBudget->new( limits => $big );
    $whole->check_tree( $result, %options );
    my $sliced = Selecto::OperationBudget->new( limits => $big );
    $sliced->check_tree( { %$result, rows => [] }, %options );
    $sliced->check_tree( [ @{ $result->{rows} }[ 0 .. 9 ] ],  %options, depth => 1, root_charged => 1 );
    $sliced->check_tree( [ @{ $result->{rows} }[ 10 .. 49 ] ], %options, depth => 1, root_charged => 1 );
    is_deeply( [ $sliced->tree_remaining(%options) ], [ $whole->tree_remaining(%options) ],
        "$MODE sliced admission leaves the whole tree's counts" );
}

# Refusals of the request itself.
is( error_code( sub { Selecto::API::ResultFormatter->delimited_writer( 'xlsx', ['a'] ) } ),
    'invalid_response_format', 'writers encode only csv and tsv' );
is( error_code( sub { Selecto::API::ResultFormatter->delimited_writer( 'csv', [ ['a'] ] ) } ),
    'invalid_api_result', 'column names must be scalars' );
is( error_code( sub { Selecto::API::ResultFormatter->stream_delimited( 'csv', $fixtures{rich}, sink => 'nope' ) } ),
    'invalid_stream', 'a sink must be code, a scalar reference or a filehandle' );
is( error_code( sub { Selecto::API::ResultFormatter->stream_delimited( 'csv', $fixtures{rich}, sink => sub { }, chunk_bytes => 0 ) } ),
    'invalid_stream', 'chunk_bytes must be positive' );
is( error_code( sub { Selecto::API::ResultFormatter->stream_delimited( 'csv', { columns => ['a'] }, sink => sub { } ) } ),
    'invalid_api_result', 'a result needs columns and rows' );
is( error_code( sub { stream_chunks( 'csv', { columns => [ 'a', 'b' ], rows => [ [ 1, 2 ], [1] ] } ) } ),
    'invalid_api_result', 'a short row is refused' );
is( error_code( sub { stream_chunks( 'csv', { columns => ['a'], rows => [ \'x' ] } ) } ),
    error_code( sub { Selecto::API::ResultFormatter->encode_result( 'csv', { columns => ['a'], rows => [ \'x' ] } ) } ),
    'an unsupported row is refused as encode_result refuses it' );
{
    my $cycle = { columns => ['a'], rows => [] };
    push @{ $cycle->{rows} }, [ $cycle->{rows} ];
    is( error_code( sub { stream_chunks( 'csv', $cycle ) } ),
        error_code( sub { Selecto::API::ResultFormatter->encode_result( 'csv', $cycle, limits => $big ) } ),
        'a cycle is refused as encode_result refuses it' );
}

# The first write reaches the sink before the last: 50,000 rows.
{
    my @many = map { [ $_, "row $_", '1.25', { k => $_ }, '=x', -1 ] } 1 .. 50_000;
    my $result = { columns => [@columns], rows => \@many };
    my $body = Selecto::API::ResultFormatter->encode_result( 'csv', $result, limits => $big );
    my ( $first, $writes, $out ) = ( undef, 0, '' );
    my $started = clock_gettime(CLOCK_MONOTONIC);
    Selecto::API::ResultFormatter->stream_delimited( 'csv', $result, limits => $big,
        sink => sub { $first //= clock_gettime(CLOCK_MONOTONIC); $writes++; $out .= $_[0] } );
    my $finished = clock_gettime(CLOCK_MONOTONIC);
    is( $out, $body, "$MODE 50,000 rows stream byte-for-byte" );
    cmp_ok( $writes, '>', 2, "$MODE 50,000 rows arrive in several chunks" );
    cmp_ok( $first - $started, '<', $finished - $started, "$MODE first_byte < total" );
}

if ( $ENV{SELECTO_STREAM_DIGEST_FILE} ) {
    open my $out, '>', $ENV{SELECTO_STREAM_DIGEST_FILE} or die $!;
    print {$out} JSON::PP->new->canonical->encode( \%digest );
    close $out;
}
elsif ( $MODE eq 'xs' ) {
    # Re-run this file in pure-Perl mode; its bodies must be these bodies.
    my $digest_file = File::Temp->new;
    local $ENV{SELECTO_PERL_NO_XS}        = 1;
    local $ENV{SELECTO_STREAM_DIGEST_FILE} = $digest_file->filename;
    my @include = map { "-I$_" } grep { !ref($_) } @INC;
    open my $child, '-|', $^X, @include, $0 or die "cannot run the pure-Perl pass: $!";
    my $output = do { local $/; <$child> };
    close $child;
    is( $?, 0, 'the pure-Perl run passes' ) or diag $output;
    open my $in, '<', $digest_file->filename or die $!;
    my $pure = JSON::PP->new->decode( do { local $/; <$in> } );
    is_deeply( $pure, \%digest, 'pure-Perl and XS bodies are byte-for-byte equal' );
}

done_testing;
