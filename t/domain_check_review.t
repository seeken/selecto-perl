use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use JSON::PP         ();
use Encode           qw(encode_utf8);
use File::Temp       qw(tempdir);
use IPC::Open3;
use Symbol qw(gensym);
use Selecto::Domain;
use Selecto::Domain::Check;

my $json = Cpanel::JSON::XS->new->canonical;

sub document {
    return {
        schema_version => 3,
        name           => 'Items',
        source         => {
            source_table => 'items',
            rows         => 'shared',
            primary_key  => 'id',
            columns      => {
                id => {
                    type        => 'integer',
                    description => 'Identifier',
                },
                name => {
                    type        => 'string',
                    description => 'Name',
                },
            },
        },
    };
}

sub errors {
    [ map { +{ code => $_->{code}, path => $_->{path} } }
          @{ Selecto::Domain->check( $_[0] )->{errors} } ]
}

for my $write ( ['insert'], [ 'insert', 'update' ], [ 'insert', 'fill' ] ) {
    my $doc = document();
    $doc->{source}{columns}{name}{write}    = $write;
    $doc->{source}{columns}{name}{nullable} = JSON::PP::false;
    $doc->{writes}                          = { insert => {}, update => {} };
    my $text = $json->encode($doc);
    ok( Selecto::Domain->check($text)->{valid}, 'JSON false has native boolean truthiness' );
    ok( eval { Selecto::Domain->parse($text); 1 }, 'load accepts the same boolean flags' );
}

my $doc = document();
$doc->{annotations} = {
    custom => { integer => 42, fraction => 2.5 },
};
my $before      = $json->encode($doc);
my $fingerprint = Selecto::Domain->check($doc)->{fingerprint};
is( Selecto::Domain->parse($doc)->fingerprint,
    $fingerprint, 'check then first parse preserves identity' );
is( Selecto::Domain->parse($doc)->fingerprint,
    $fingerprint, 'second parse preserves identity' );
is( $json->encode($doc), $before, 'all caller scalar representations unchanged' );

for my $native ( "caf\xe9", "caf\x{e9}\x{1f600}" ) {
    $doc        = document();
    $doc->{label} = $native;
    my $text = $json->encode($doc);
    is( Selecto::Domain->parse($text)->label, $native, 'JSON argument is a character string' );
    is(
        Selecto::Domain->check($text)->{fingerprint},
        Selecto::Domain->parse($doc)->fingerprint,
        'character input agrees with hash'
    );
    my $bytes = encode_utf8($text);
    isnt( Selecto::Domain->parse($bytes)->label, $native, 'UTF-8 bytes are not decoded by library' );
}

is(
    Selecto::Domain->check('{"a": nesting}')->{errors}[0]{code},
    'invalid_domain',
    'quoted parser context cannot become a depth error'
);

for my $version ( 1, 2, 99, 'bogus', '+01', '1.0', 1.5, JSON::PP::true, '3' ) {
    $doc                   = document();
    $doc->{schema_version} = $version;
    ok( !eval { Selecto::Domain->parse($doc); 1 }, "unsupported schema version $version refuses on load" );
    ok( !Selecto::Domain->check($doc)->{valid},    "unsupported schema version $version refuses on check" );
}

$doc = document();
$doc->{source}{associations}{other} = {
    to          => 'absent',
    on          => { id => 'id' },
    cardinality => 'one',
    join        => 'left',
};
is_deeply(
    errors($doc),
    [ { code => 'association_target_not_found', path => [ 'source', 'associations', 'other', 'to' ] } ],
    'one missing target finding'
);

my $adapter = Selecto::Domain->check( document(), adapter_config => '{' );
is( $adapter->{adapter_errors}[0]{pointer},
    '', 'adapter parsing uses its separate configuration finding list' );

my $dir = tempdir( CLEANUP => 1 );

sub file {
    my ( $name, $bytes ) = @_;
    my $path = "$dir/$name";
    open my $fh, '>:raw', $path or die $!;
    print $fh $bytes;
    close $fh;
    return $path;
}

sub cli {
    my @args   = @_;
    my $stderr = gensym;
    my $pid =
      open3( undef, my $stdout, $stderr, $^X, '-Ilib', 'bin/selecto-domain', 'check', @args );
    my $out = do { local $/; <$stdout> };
    my $err = do { local $/; <$stderr> };
    waitpid( $pid, 0 );
    return ( $? >> 8, $out, $err );
}

my $unicode_file = file( encode_utf8("caf\xe9.json"), $json->utf8->encode( document() ) );
my ( $status, $out, $err ) = cli($unicode_file);
is( $status, 0, 'non-ASCII filename accepted' );
like( $out, qr/\Q@{[encode_utf8("caf\xe9.json")]}\E/, 'filename encoded once' );

my $invalid_utf8 = file( 'bytes.json', "\xff" );
( $status, $out, $err ) = cli( '--format', 'json', $invalid_utf8 );
is( $status, 2, 'undecodable UTF-8 is unreadable' );
my $result = JSON::PP->new->utf8->decode($out);
ok( $result->{unreadable} && $result->{file} eq $invalid_utf8,
    'single unreadable gives a defined object' );
like( $err, qr/bytes\.json/, 'unreadable message names the file' );

my $bad_file = file( 'bad.json', '{' );
( $status, $out, $err ) = cli( '--format', 'json', $bad_file, "$dir/absent.json" );
is( $status, 2, 'unreadable beats invalid' );
$result = JSON::PP->new->utf8->decode($out);
is( scalar(@$result), 2, 'multi-file array preserves unreadable positions' );
ok( !$result->[0]{valid} && $result->[1]{unreadable},
    'multi-file results retain input order' );

my $adapter_file = file( 'adapter.json', '{' );
( $status, $out, $err ) = cli( '--adapter-config', $adapter_file, $unicode_file );
is( $status, 2, 'malformed adapter configuration is usage/unreadable' );

$doc = document();
$doc->{"bad\nkey"} = 1;
my $control_file = file( "line\nname.json", $json->encode($doc) );
( $status, $out, $err ) = cli($control_file);
like( $out, qr/line\\u000aname/, 'text filename controls escaped' );
like( $out, qr!/bad\\u000akey!,  'text pointer controls escaped' );

for my $mutate (
    sub { $_[0]{source}{columns}{name}{computed} = { kind => undef } },
    sub {
        $_[0]{query_library}{segments}{filtered}{filters} = [ [ 'eq', undef, 1 ] ];
    },
    sub {
        $_[0]{source}{columns}{number} = {
            type        => 'integer',
            description => 'Number',
            computed    => { kind => 'expression', expression => [undef] },
        };
    }
  )
{
    $doc = document();
    $mutate->($doc);
    my @emitted;
    my $checked;
    {
        local $SIG{__WARN__} = sub { push @emitted, @_ };
        $checked = Selecto::Domain->check($doc);
    }
    ok( !$checked->{valid}, 'null declaration is refused' );
    is_deeply( \@emitted, [], 'null declaration emits no native warning' );
    ok(
        !grep( { grep { !defined($_) || ref($_) } @{ $_->{path} } }
            @{ $checked->{errors} } ),
        'all diagnostic path tokens remain strings or integers'
    );
}

my $collision = document();
$collision->{adapter_config} = 1;
my $separate = Selecto::Domain->check( $collision, adapter_config => '{' );
is_deeply [ map { $_->{pointer} } @{ $separate->{errors} } ],
  ['/adapter_config'],
  'submitted domain property stays in domain findings';
is_deeply [ map { $_->{pointer} } @{ $separate->{adapter_errors} } ], [''],
  'configuration findings cannot collide with domain paths';
ok !$separate->{valid} && !exists $separate->{fingerprint},
  'adapter refusal invalidates result';

for my $char ( 0x202a .. 0x202e, 0x2066 .. 0x2069, 0x200b, 0x00ad ) {
    my $path = file( Encode::encode_utf8( "format-" . chr($char) . ".json" ),
        JSON::PP->new->encode( document() ) );
    my $output = `$^X -Ilib bin/selecto-domain check "$path" 2>&1`;
    like $output, qr/\\u@{[sprintf('%04x', $char)]}/, 'format character escaped';
}

my $config_path = file( 'refused-adapter.json',
    '{"adapter":"sqlite","context":{"role":"reader"}}' );
my $domain_path = file( 'adapter-domain.json', JSON::PP->new->encode( document() ) );
my $refusal = `$^X -Ilib bin/selecto-domain check --adapter-config "$config_path" "$domain_path" 2>&1`;
is $? >> 8, 2, 'refused adapter exit remains 2';
like $refusal,
  qr/\[unsupported_feature\] /,
  'refused adapter prints its code and message';
unlike $refusal, qr/Cannot read/, 'well-formed refusal is not an IO error';

done_testing;
